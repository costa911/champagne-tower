-- =====================================================================
-- Champagne Tower: migration 10 - daily interest, added automatically
-- Case #3, session 8, 30 Dec 2026.
--
-- Interest for a day = savings at the end of the day before x rate / 365.
--
-- No scheduler needed: whenever someone opens the app, it adds every day
-- that's missing, oldest first, so each day earns on the one before it.
-- Each day has its own key, so it can never be added twice.
-- =====================================================================


-- 1. THE RATE, with history: each row applies from valid_from until the next one
alter table public.pots add constraint pots_id_household unique (id, household_id);

create table public.interest_rates (
    household_id  uuid not null references public.households(id),
    valid_from    date not null,
    annual_rate   numeric(6,3) not null check (annual_rate between 0 and 100),  -- percent; 0 = off
    pot_id        uuid not null,                                                -- where it goes
    created_by    uuid not null references auth.users(id),
    created_at    timestamptz not null default now(),
    primary key (household_id, valid_from),
    foreign key (pot_id, household_id) references public.pots (id, household_id)
);

create index idx_interest_rates_pot on public.interest_rates (pot_id);

alter table public.interest_rates enable row level security;

create policy "members read interest rates"
    on public.interest_rates for select to authenticated
    using (private.is_member(household_id));
create policy "members add interest rates"
    on public.interest_rates for insert to authenticated
    with check (private.is_member(household_id) and created_by = (select auth.uid()));
create policy "members change interest rates"
    on public.interest_rates for update to authenticated
    using (private.is_member(household_id))
    with check (private.is_member(household_id) and created_by = (select auth.uid()));

grant select, insert, update on public.interest_rates to authenticated;


-- 2. A NEW ENTRY TYPE
alter table public.entries drop constraint entries_entry_type_check;
alter table public.entries add constraint entries_entry_type_check
    check (entry_type in ('opening', 'pour', 'spend', 'transfer', 'correction', 'income', 'interest'));
alter table public.entries drop constraint entries_income_is_money_in;
alter table public.entries add constraint entries_income_is_money_in
    check (entry_type not in ('income', 'interest') or amount > 0);


-- 3. SET THE RATE. Days already added keep the rate they had.
create function public.set_interest(p_household_id uuid, p_rate numeric, p_pot_id uuid, p_from date)
returns void
language plpgsql
set search_path = ''
as $$
begin
    perform pg_advisory_xact_lock(hashtextextended(p_household_id::text, 0));
    if not exists (select 1 from public.pots where id = p_pot_id and household_id = p_household_id
                   and held_in = 'savings' and retired_at is null) then
        raise exception 'Pick an open savings pot.';
    end if;
    if p_from <= (select max(effective_date) from public.entries
                  where household_id = p_household_id and entry_type = 'interest') then
        raise exception 'ALREADY_ADDED';
    end if;
    insert into public.interest_rates (household_id, valid_from, annual_rate, pot_id, created_by)
    values (p_household_id, p_from, p_rate, p_pot_id, (select auth.uid()))
    on conflict (household_id, valid_from) do update
        set annual_rate = excluded.annual_rate, pot_id = excluded.pot_id, created_by = excluded.created_by;
end;
$$;


-- 4. ADD EVERY MISSING DAY up to today. Returns how many days it added.
create function public.add_interest(p_today date)
returns int
language plpgsql
set search_path = ''
as $$
declare
    home    record;
    rate    public.interest_rates;
    d       date;
    last_d  date := least(p_today, current_date + 1);  -- phones may be a day ahead of UTC, not more
    savings numeric;
    amount  numeric(12,2);
    target  uuid;
    added   int := 0;
begin
    for home in select h.id from public.households h loop       -- RLS: only your own
        -- quick exit without taking the lock when there's nothing to do
        select greatest(
                   (select min(r.valid_from) from public.interest_rates r where r.household_id = home.id),
                   (select max(e.effective_date) + 1 from public.entries e
                    where e.household_id = home.id and e.entry_type = 'interest')) into d;
        continue when d is null or d > last_d;
        perform pg_advisory_xact_lock(hashtextextended(home.id::text, 0));

        -- look again: another phone may have just added them
        select greatest(d, (select max(e.effective_date) + 1 from public.entries e
                            where e.household_id = home.id and e.entry_type = 'interest')) into d;

        while d <= last_d loop
            select * into rate from public.interest_rates r
            where r.household_id = home.id and r.valid_from <= d order by r.valid_from desc limit 1;

            select coalesce(sum(e.amount), 0) into savings
            from public.entries e join public.pots p on p.id = e.pot_id
            where e.household_id = home.id and p.held_in = 'savings' and e.effective_date < d;

            amount := round(savings * rate.annual_rate / 100 / 365, 2);
            if amount > 0 then
                -- if its pot was closed, use the overflow pot
                select p.id into target from public.pots p
                where p.household_id = home.id and p.retired_at is null
                  and (p.id = rate.pot_id or p.is_overflow)
                order by p.id = rate.pot_id desc limit 1;

                insert into public.entries (household_id, pot_id, entry_type, amount, effective_date,
                                            idempotency_key, note, created_by)
                values (home.id, target, 'interest', amount, d, 'interest-' || home.id || '-' || d,
                        rate.annual_rate || '% on ' || savings, (select auth.uid()));
                added := added + 1;
            end if;
            d := d + 1;
        end loop;
    end loop;
    return added;
end;
$$;

revoke all on function public.set_interest(uuid, numeric, uuid, date) from public, anon;
revoke all on function public.add_interest(date) from public, anon;
grant execute on function public.set_interest(uuid, numeric, uuid, date) to authenticated;
grant execute on function public.add_interest(date) to authenticated;


-- 5. HISTORY: interest as one line a month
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
       count(*) || case when count(*) = 1 then ' day' else ' days' end, 'The app',
       date_trunc('month', e.effective_date)::date, null, false, null, null
from public.entries e
join public.pots p         on p.id = e.pot_id
left join public.drawers d on d.id = p.drawer_id
where e.entry_type = 'interest'
group by e.household_id, date_trunc('month', e.effective_date), e.pot_id, p.name, d.name;
