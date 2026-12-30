-- =====================================================================
-- Champagne Tower: migration 8 - income for one pot, and the full pour split
-- Case #3, session 8, 30 Dec 2026.
--
-- Why:
--   * Some money belongs to ONE pot (rent received, a refund, a gift). It must
--     not be poured down the tower like a salary.
--   * History should show where the WHOLE salary went, not only the savings part.
-- =====================================================================


-- 1. A NEW ENTRY TYPE: income = money in, for one pot
alter table public.entries drop constraint entries_entry_type_check;
alter table public.entries add constraint entries_entry_type_check
    check (entry_type in ('opening', 'pour', 'spend', 'transfer', 'correction', 'income'));
alter table public.entries add constraint entries_income_is_money_in
    check (entry_type <> 'income' or amount > 0);


-- 2. REMOVE now works for income too
create or replace function public.remove_spend(p_entry_id uuid)
returns void
language plpgsql
set search_path = ''
as $$
declare
    old public.entries;
begin
    select * into old from public.entries where id = p_entry_id and entry_type in ('spend', 'income');
    if not found then raise exception 'Entry not found.'; end if;
    perform pg_advisory_xact_lock(hashtextextended(old.household_id::text, 0));

    if exists (select 1 from public.entries where reverses_entry_id = old.id) then
        return;                                 -- already removed: nothing to do
    end if;
    if exists (select 1 from public.pots where id = old.pot_id and retired_at is not null) then
        raise exception 'That pot is closed, so this can''t be removed.';
    end if;

    insert into public.entries (household_id, pot_id, entry_type, amount, effective_date, receipt_id,
                                shop_id, reverses_entry_id, idempotency_key, note, created_by)
    values (old.household_id, old.pot_id, 'correction', -old.amount, old.effective_date, old.receipt_id,
            old.shop_id, old.id, 'remove-' || old.id, 'Removed', (select auth.uid()));
end;
$$;


-- 3. LOG a spend or an income. A Change may also switch one into the other.
drop function public.log_spend(uuid, uuid, numeric, date, text, text, text, uuid);

create function public.log_spend(p_household_id uuid, p_pot_id uuid, p_amount numeric, p_date date,
                                 p_shop text, p_note text, p_key text, p_replaces uuid default null,
                                 p_kind text default 'spend')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
    new_entry uuid;
    shop      uuid;
    shop_name text := nullif(btrim(p_shop), '');
begin
    perform pg_advisory_xact_lock(hashtextextended(p_household_id::text, 0));

    select id into new_entry from public.entries
    where idempotency_key = p_key and household_id = p_household_id;
    if found then return new_entry; end if;     -- same tap twice: already done

    if p_kind is null or p_kind not in ('spend', 'income') then
        raise exception 'Choose spend or income.';
    end if;
    if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then
        raise exception 'The amount must be more than zero, in whole cents.';
    end if;
    if p_date > current_date + 1 then           -- +1 because the server runs on UTC
        raise exception 'The date is in the future.';
    end if;
    if not exists (select 1 from public.pots where id = p_pot_id and household_id = p_household_id
                   and held_in = 'savings' and retired_at is null) then
        raise exception 'Pick an open savings pot.';
    end if;

    if p_replaces is not null then
        if exists (select 1 from public.entries where reverses_entry_id = p_replaces) then
            raise exception 'ALREADY_CHANGED';
        end if;
        perform public.remove_spend(p_replaces);
    end if;

    if shop_name is not null and p_kind = 'spend' then   -- "lidl" and "Lidl" are the same shop
        select id into shop from public.shops
        where household_id = p_household_id and lower(name) = lower(shop_name) and branch is null
        order by created_at limit 1;
        if shop is null then
            insert into public.shops (household_id, name) values (p_household_id, shop_name)
            returning id into shop;
        end if;
    end if;

    insert into public.entries (household_id, pot_id, entry_type, amount, effective_date, shop_id,
                                note, idempotency_key, created_by, replaces_entry_id)
    values (p_household_id, p_pot_id, p_kind,
            case when p_kind = 'spend' then -p_amount else p_amount end, p_date, shop,
            nullif(btrim(p_note), ''), p_key, (select auth.uid()), p_replaces)
    returning id into new_entry;
    return new_entry;
end;
$$;

revoke all on function public.log_spend(uuid, uuid, numeric, date, text, text, text, uuid, text) from public, anon;
grant execute on function public.log_spend(uuid, uuid, numeric, date, text, text, text, uuid, text) to authenticated;


-- 4. HISTORY: income lines, and what each pour kept OUT of savings
create or replace view public.history
with (security_invoker = true)
as
select e.household_id, e.id, e.entry_type as kind, e.effective_date as happened_on, e.created_at,
       abs(e.amount) as amount, e.pot_id, p.name as pot_name, d.name as drawer_name, s.name as shop_name,
       e.note, m.display_name as who, null::date as for_month, null::numeric as to_savings,
       e.replaces_entry_id is not null as changed, r.created_at as removed_at,
       null::jsonb as kept_out
from public.entries e
join public.pots p                      on p.id = e.pot_id
left join public.drawers d              on d.id = p.drawer_id
left join public.shops s                on s.id = e.shop_id
left join public.entries r              on r.reverses_entry_id = e.id
left join public.household_members m    on m.household_id = e.household_id and m.user_id = e.created_by
where e.entry_type in ('spend', 'income')
  and not exists (select 1 from public.entries n where n.replaces_entry_id = e.id)
union all
select po.household_id, po.id, 'pour', po.received_on, po.created_at,
       po.amount, null, null, null, null,
       po.note, m.display_name, po.for_month, t.to_savings,
       false, t.removed_at, t.kept_out
from public.pours po
left join public.household_members m    on m.household_id = po.household_id and m.user_id = po.created_by
left join lateral (
    select sum(e.amount) filter (where e.entry_type = 'pour' and p.held_in = 'savings') as to_savings,
           max(e.created_at) filter (where e.entry_type = 'correction') as removed_at,
           jsonb_agg(jsonb_build_object('pot', p.name, 'held_in', p.held_in, 'amount', e.amount)
                     order by e.amount desc, p.name)
               filter (where e.entry_type = 'pour' and p.held_in <> 'savings') as kept_out
    from public.entries e join public.pots p on p.id = e.pot_id
    where e.pour_id = po.id
) t on true;


-- 5. SPENDING: a removed income must not look like a spend
create or replace view public.spending_by_month
with (security_invoker = true)
as
select e.household_id, e.pot_id, date_trunc('month', e.effective_date)::date as month,
       -sum(e.amount) as spent
from public.entries e
left join public.entries o on o.id = e.reverses_entry_id
where e.entry_type = 'spend'
   or (e.entry_type = 'correction' and o.entry_type = 'spend')
group by e.household_id, e.pot_id, date_trunc('month', e.effective_date);
