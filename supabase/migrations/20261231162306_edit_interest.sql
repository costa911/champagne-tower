-- =====================================================================
-- Champagne Tower: migration 12 - correct a day's interest
-- Case #3, session 9, 31 Dec 2026.
--
-- The app works interest out; the bank decides what it really paid. When they
-- differ, type the real amount for that day.
--
-- The log stays append-only: the worked-out amount is kept, and the difference
-- is added as a correction on the same day, in the same pot.
--     what the day earned = worked out + its corrections
-- =====================================================================


-- 1. A CORRECTION CAN POINT AT THE INTEREST IT ADJUSTS, in the same household
alter table public.entries
    add column adjusts_entry_id uuid,
    add constraint entries_adjusts_same_household
        foreign key (adjusts_entry_id, household_id) references public.entries (id, household_id),
    add constraint entries_adjusts_is_correction
        check (adjusts_entry_id is null or (entry_type = 'correction' and reverses_entry_id is null and pour_id is null));

create index idx_entries_adjusts on public.entries (adjusts_entry_id) where adjusts_entry_id is not null;


-- 2. SET what a day really earned. Setting the same amount twice changes nothing.
create function public.set_day_interest(p_household_id uuid, p_day date, p_amount numeric)
returns void
language plpgsql
set search_path = ''
as $$
declare
    base    public.entries;
    current numeric;
begin
    perform pg_advisory_xact_lock(hashtextextended(p_household_id::text, 0));
    if p_amount is null or p_amount < 0 or p_amount <> round(p_amount, 2) then
        raise exception 'The amount must be zero or more, in whole cents.';
    end if;

    select * into base from public.entries
    where household_id = p_household_id and entry_type = 'interest' and effective_date = p_day;
    if not found then raise exception 'No interest on that day.'; end if;
    if exists (select 1 from public.pots where id = base.pot_id and retired_at is not null) then
        raise exception 'POT_CLOSED';           -- the difference would drop out of the totals
    end if;

    select base.amount + coalesce(sum(e.amount), 0) into current
    from public.entries e where e.adjusts_entry_id = base.id;
    if p_amount = current then return; end if;

    insert into public.entries (household_id, pot_id, entry_type, amount, effective_date,
                                adjusts_entry_id, idempotency_key, note, created_by)
    values (base.household_id, base.pot_id, 'correction', p_amount - current, base.effective_date,
            base.id, 'interest-edit-' || gen_random_uuid(),
            'Interest changed from ' || current || ' to ' || p_amount, (select auth.uid()));
end;
$$;

revoke all on function public.set_day_interest(uuid, date, numeric) from public, anon;
grant execute on function public.set_day_interest(uuid, date, numeric) to authenticated;


-- 3. THE DAILY REPORT: what the day really earned, and what the app worked out.
--    For a corrected day the rate is the one that amount implies.
create or replace view public.interest_by_day
with (security_invoker = true)
as
select x.household_id, x.day, x.interest,
       case when x.interest = x.worked_out or coalesce(x.balance, 0) <= 0 then x.set_rate
            else round(x.interest * 365 * 100 / x.balance, 3) end as annual_rate,
       x.balance, x.worked_out
from (
    select e.household_id, e.effective_date as day,
           (e.amount + coalesce((select sum(a.amount) from public.entries a where a.adjusts_entry_id = e.id), 0))::numeric(12,2) as interest,
           e.amount as worked_out,
           substring(e.note from '^([0-9.]+)% on ')::numeric           as set_rate,
           substring(e.note from '% on (-?[0-9]+\.?[0-9]*)$')::numeric as balance
    from public.entries e
    where e.entry_type = 'interest'
) x;


-- 4. HISTORY: the monthly interest line includes corrections. Nothing else changes.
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
) t on true
union all
select e.household_id, md5(e.household_id::text || date_trunc('month', e.effective_date)::date || e.pot_id)::uuid,
       'interest', max(e.effective_date), max(e.created_at),
       sum(e.amount), e.pot_id, p.name, d.name, null,
       count(*) filter (where e.entry_type = 'interest')
           || case when count(*) filter (where e.entry_type = 'interest') = 1 then ' day' else ' days' end, 'The app',
       date_trunc('month', e.effective_date)::date, null, false, null, null
from public.entries e
join public.pots p         on p.id = e.pot_id
left join public.drawers d on d.id = p.drawer_id
where e.entry_type = 'interest' or e.adjusts_entry_id is not null
group by e.household_id, date_trunc('month', e.effective_date), e.pot_id, p.name, d.name
union all
select i.household_id, i.id, 'move', i.effective_date, i.created_at,
       i.amount, i.pot_id, pf.name || ' → ' || pt.name, null, null,
       null, m.display_name, null, null, false, null, null
from public.entries i
join public.entries o   on o.idempotency_key = 'move-out-' || substr(i.idempotency_key, 9)
                       and o.household_id = i.household_id
join public.pots pf     on pf.id = o.pot_id
join public.pots pt     on pt.id = i.pot_id
left join public.household_members m on m.household_id = i.household_id and m.user_id = i.created_by
where i.entry_type = 'transfer' and i.idempotency_key like 'move-in-%';
