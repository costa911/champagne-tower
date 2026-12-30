-- =====================================================================
-- Champagne Tower: migration 7 - log a spend, and a history you can fix
-- Case #3, session 8, 30 Dec 2026.
--
-- The log stays append-only. Nothing is ever edited or deleted:
--   * Remove = add the opposite entry (like a refund on a bank statement).
--   * Change = remove the old spend and add the right one, in one step.
-- The app shows the tidy result; the full trail stays in entries.
-- =====================================================================


-- 1. LINKS BETWEEN ENTRIES, always inside one household
alter table public.entries
    add column replaces_entry_id uuid,          -- set on the new spend after a Change
    add constraint entries_id_household unique (id, household_id),
    add constraint entries_reverses_same_household
        foreign key (reverses_entry_id, household_id) references public.entries (id, household_id),
    add constraint entries_replaces_same_household
        foreign key (replaces_entry_id, household_id) references public.entries (id, household_id);

-- An entry can be reversed once and replaced once, never twice.
create unique index one_reversal_per_entry on public.entries (reverses_entry_id)
    where reverses_entry_id is not null;
create unique index one_replacement_per_entry on public.entries (replaces_entry_id)
    where replaces_entry_id is not null;

-- Cancelling a pour adds corrections that belong to that pour. preview_pour adds
-- up everything per pour, so a cancelled pour counts as zero and can be redone.
alter table public.entries drop constraint entries_pour_link;
alter table public.entries add constraint entries_pour_link check (
    (entry_type <> 'pour' or pour_id is not null)
    and (pour_id is null or entry_type in ('pour', 'correction'))
);


-- 2. REMOVE A SPEND
create function public.remove_spend(p_entry_id uuid)
returns void
language plpgsql
set search_path = ''
as $$
declare
    old public.entries;
begin
    select * into old from public.entries where id = p_entry_id and entry_type = 'spend';
    if not found then raise exception 'Spend not found.'; end if;
    perform pg_advisory_xact_lock(hashtextextended(old.household_id::text, 0));

    if exists (select 1 from public.entries where reverses_entry_id = old.id) then
        return;                                 -- already removed: nothing to do
    end if;
    if exists (select 1 from public.pots where id = old.pot_id and retired_at is not null) then
        raise exception 'That pot is closed, so the money has nowhere to go back to.';
    end if;

    -- same date and shop as the original, so monthly and shop totals come right too
    insert into public.entries (household_id, pot_id, entry_type, amount, effective_date, receipt_id,
                                shop_id, reverses_entry_id, idempotency_key, note, created_by)
    values (old.household_id, old.pot_id, 'correction', -old.amount, old.effective_date, old.receipt_id,
            old.shop_id, old.id, 'remove-' || old.id, 'Removed', (select auth.uid()));
end;
$$;


-- 3. LOG A SPEND. With p_replaces it is a Change: old one out, new one in.
create function public.log_spend(p_household_id uuid, p_pot_id uuid, p_amount numeric, p_date date,
                                 p_shop text, p_note text, p_key text, p_replaces uuid default null)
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

    if shop_name is not null then               -- "lidl" and "Lidl" are the same shop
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
    values (p_household_id, p_pot_id, 'spend', -p_amount, p_date, shop,
            nullif(btrim(p_note), ''), p_key, (select auth.uid()), p_replaces)
    returning id into new_entry;
    return new_entry;
end;
$$;


-- 4. REMOVE A POUR: every share goes back, all or nothing
create function public.remove_pour(p_pour_id uuid)
returns void
language plpgsql
set search_path = ''
as $$
declare
    old public.pours;
begin
    select * into old from public.pours where id = p_pour_id;
    if not found then raise exception 'Pour not found.'; end if;
    perform pg_advisory_xact_lock(hashtextextended(old.household_id::text, 0));

    if exists (select 1 from public.entries where pour_id = old.id and entry_type = 'correction') then
        return;                                 -- already removed
    end if;
    if exists (select 1 from public.entries e join public.pots p on p.id = e.pot_id
               where e.pour_id = old.id and p.retired_at is not null) then
        raise exception 'A pot in this pour is closed, so it can''t be removed.';
    end if;

    insert into public.entries (household_id, pot_id, entry_type, amount, effective_date, pour_id,
                                reverses_entry_id, idempotency_key, note, created_by)
    select e.household_id, e.pot_id, 'correction', -e.amount, e.effective_date, e.pour_id,
           e.id, 'remove-' || e.id, 'Pour removed', (select auth.uid())
    from public.entries e
    where e.pour_id = old.id and e.entry_type = 'pour';
end;
$$;


-- 5. HISTORY: one tidy line per spend and per pour
create view public.history
with (security_invoker = true)
as
select e.household_id, e.id, 'spend'::text as kind, e.effective_date as happened_on, e.created_at,
       -e.amount as amount, e.pot_id, p.name as pot_name, d.name as drawer_name, s.name as shop_name,
       e.note, m.display_name as who, null::date as for_month, null::numeric as to_savings,
       e.replaces_entry_id is not null as changed, r.created_at as removed_at
from public.entries e
join public.pots p                      on p.id = e.pot_id
left join public.drawers d              on d.id = p.drawer_id
left join public.shops s                on s.id = e.shop_id
left join public.entries r              on r.reverses_entry_id = e.id
left join public.household_members m    on m.household_id = e.household_id and m.user_id = e.created_by
where e.entry_type = 'spend'
  and not exists (select 1 from public.entries n where n.replaces_entry_id = e.id)
union all
select po.household_id, po.id, 'pour', po.received_on, po.created_at,
       po.amount, null, null, null, null,
       po.note, m.display_name, po.for_month, t.to_savings,
       false, t.removed_at
from public.pours po
left join public.household_members m    on m.household_id = po.household_id and m.user_id = po.created_by
left join lateral (
    select sum(e.amount) filter (where e.entry_type = 'pour' and p.held_in = 'savings') as to_savings,
           max(e.created_at) filter (where e.entry_type = 'correction') as removed_at
    from public.entries e join public.pots p on p.id = e.pot_id
    where e.pour_id = po.id
) t on true;


-- 6. SPENDING per pot per calendar month, removed spends excluded
create view public.spending_by_month
with (security_invoker = true)
as
select e.household_id, e.pot_id, date_trunc('month', e.effective_date)::date as month,
       -sum(e.amount) as spent
from public.entries e
where e.pour_id is null
  and (e.entry_type = 'spend' or (e.entry_type = 'correction' and e.reverses_entry_id is not null))
group by e.household_id, e.pot_id, date_trunc('month', e.effective_date);

grant select on public.history, public.spending_by_month to authenticated;

revoke all on function public.remove_spend(uuid) from public, anon;
revoke all on function public.remove_pour(uuid) from public, anon;
revoke all on function public.log_spend(uuid, uuid, numeric, date, text, text, text, uuid) from public, anon;
grant execute on function public.remove_spend(uuid) to authenticated;
grant execute on function public.remove_pour(uuid) to authenticated;
grant execute on function public.log_spend(uuid, uuid, numeric, date, text, text, text, uuid) to authenticated;
