-- =====================================================================
-- Champagne Tower: migration 11 - confirm each bank transfer, move money
-- between pots, and a daily interest report
-- Case #3, session 9, 31 Dec 2026.
--
-- Why:
--   * The bank caps each transfer, so one pour reaches the savings account in
--     several trips. Until the last one, the pots hold more than the account.
--     Now each trip is confirmed, and the app knows both numbers:
--         in the account = in the pots - still to move
--   * Interest is earned on what's IN THE ACCOUNT, so it uses that number.
--   * A pot can leave a shared drawer (Glasses) and take its savings along.
--
-- Nothing already saved is changed: this adds one table and one column, and
-- replaces one function (add_interest) and one view (history).
-- =====================================================================


-- 1. THE MOST THE BANK MOVES IN ONE GO. Editable in the app; null = no limit.
alter table public.households
    add column transfer_limit numeric(12,2) default 1200 check (transfer_limit > 0);

create policy "members change own household"
    on public.households for update to authenticated
    using (private.is_member(id))
    with check (private.is_member(id));
grant update (transfer_limit) on public.households to authenticated;   -- this column only


-- 2. ONE ROW PER CONFIRMED TRANSFER. Append-only: Undo adds the opposite row.
create table public.bank_transfers (
    id               uuid primary key default gen_random_uuid(),
    household_id     uuid not null references public.households(id),
    amount           numeric(12,2) not null check (amount <> 0),
    moved_on         date not null,
    reverses_id      uuid unique,                -- can be undone once, never twice
    idempotency_key  text not null unique,       -- a double tap can't confirm twice
    created_by       uuid not null references auth.users(id),
    created_at       timestamptz not null default now(),
    unique (id, household_id),
    foreign key (reverses_id, household_id) references public.bank_transfers (id, household_id),
    check ((amount < 0) = (reverses_id is not null))
);

create index idx_bank_transfers_household on public.bank_transfers (household_id, moved_on);

alter table public.bank_transfers enable row level security;

create policy "members read bank transfers"
    on public.bank_transfers for select to authenticated
    using (private.is_member(household_id));
create policy "members add bank transfers"
    on public.bank_transfers for insert to authenticated
    with check (private.is_member(household_id) and created_by = (select auth.uid()));

grant select, insert on public.bank_transfers to authenticated;


-- 3. THE TWO NUMBERS. Worked out for the household, not per pour, so removing
--    and re-entering a pour keeps the transfers you already made.
create view public.savings_status
with (security_invoker = true)
as
select h.id as household_id, h.transfer_limit,
       x.in_pots, x.poured - x.moved as to_move,
       x.in_pots - (x.poured - x.moved) as in_account
from public.households h
cross join lateral (
    select coalesce((select sum(e.amount) from public.entries e join public.pots p on p.id = e.pot_id
                     where e.household_id = h.id and p.held_in = 'savings'), 0) as in_pots,
           coalesce((select sum(e.amount) from public.entries e join public.pots p on p.id = e.pot_id
                     where e.household_id = h.id and p.held_in = 'savings' and e.pour_id is not null), 0) as poured,
           coalesce((select sum(t.amount) from public.bank_transfers t where t.household_id = h.id), 0) as moved
) x;

grant select on public.savings_status to authenticated;


-- 4. CONFIRM a transfer
create function public.confirm_transfer(p_household_id uuid, p_amount numeric, p_moved_on date, p_key text)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
    new_id uuid;
    due    numeric;
begin
    perform pg_advisory_xact_lock(hashtextextended(p_household_id::text, 0));

    select id into new_id from public.bank_transfers
    where idempotency_key = p_key and household_id = p_household_id;
    if found then return new_id; end if;        -- same tap twice: already done

    if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then
        raise exception 'The amount must be more than zero, in whole cents.';
    end if;
    if p_moved_on > current_date + 1 then       -- +1 because the server runs on UTC
        raise exception 'The date is in the future.';
    end if;
    select to_move into due from public.savings_status where household_id = p_household_id;
    if due is null then raise exception 'Household not found.'; end if;
    if p_amount > due then raise exception 'TOO_MUCH'; end if;

    insert into public.bank_transfers (household_id, amount, moved_on, idempotency_key, created_by)
    values (p_household_id, p_amount, p_moved_on, p_key, (select auth.uid()))
    returning id into new_id;
    return new_id;
end;
$$;


-- 5. UNDO a transfer confirmed by mistake
create function public.undo_transfer(p_transfer_id uuid)
returns void
language plpgsql
set search_path = ''
as $$
declare
    old public.bank_transfers;
begin
    select * into old from public.bank_transfers where id = p_transfer_id and reverses_id is null;
    if not found then raise exception 'Transfer not found.'; end if;
    perform pg_advisory_xact_lock(hashtextextended(old.household_id::text, 0));
    if exists (select 1 from public.bank_transfers where reverses_id = old.id) then
        return;                                 -- already undone
    end if;
    insert into public.bank_transfers (household_id, amount, moved_on, reverses_id, idempotency_key, created_by)
    values (old.household_id, -old.amount, old.moved_on, old.id, 'undo-' || old.id, (select auth.uid()));
end;
$$;


-- 6. MOVE MONEY from one savings pot to another. The total never changes.
create function public.move_money(p_household_id uuid, p_from uuid, p_to uuid, p_amount numeric,
                                  p_date date, p_key text)
returns void
language plpgsql
set search_path = ''
as $$
declare
    held numeric;
begin
    perform pg_advisory_xact_lock(hashtextextended(p_household_id::text, 0));
    if exists (select 1 from public.entries where household_id = p_household_id
               and idempotency_key = 'move-in-' || p_key) then
        return;                                 -- same tap twice: already done
    end if;

    if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then
        raise exception 'The amount must be more than zero, in whole cents.';
    end if;
    if p_date > current_date + 1 then
        raise exception 'The date is in the future.';
    end if;
    if p_from = p_to or (select count(*) from public.pots where id in (p_from, p_to)
                         and household_id = p_household_id and held_in = 'savings' and retired_at is null) <> 2 then
        raise exception 'Pick two different open savings pots.';
    end if;

    -- a shared drawer has one balance, so look at the whole drawer
    select sum(b.balance) into held
    from public.pots f
    left join public.drawers d on d.id = f.drawer_id
    join public.pots p on p.id = f.id or (d.shares_balance and p.drawer_id = d.id and p.held_in = 'savings')
    join public.pot_balances b on b.pot_id = p.id
    where f.id = p_from;
    if p_amount > held then raise exception 'NOT_ENOUGH'; end if;

    insert into public.entries (household_id, pot_id, entry_type, amount, effective_date,
                                idempotency_key, note, created_by)
    values (p_household_id, p_from, 'transfer', -p_amount, p_date, 'move-out-' || p_key, 'Moved', (select auth.uid())),
           (p_household_id, p_to,   'transfer',  p_amount, p_date, 'move-in-'  || p_key, 'Moved', (select auth.uid()));
end;
$$;


-- 7. INTEREST on what was in the account, not on money still on its way.
--    Same as migration 10 apart from how "savings" is worked out.
create or replace function public.add_interest(p_today date)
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

            -- pots without any pours, plus the transfers that really arrived
            select coalesce(sum(e.amount), 0) into savings
            from public.entries e join public.pots p on p.id = e.pot_id
            where e.household_id = home.id and p.held_in = 'savings' and e.pour_id is null
              and e.effective_date < d;
            savings := savings + coalesce((select sum(t.amount) from public.bank_transfers t
                                           where t.household_id = home.id and t.moved_on < d), 0);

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


-- 8. THE DAILY REPORT. Rate and balance come from the note add_interest wrote,
--    so the report shows what was really used that day.
create view public.interest_by_day
with (security_invoker = true)
as
select e.household_id, e.effective_date as day, e.amount as interest,
       substring(e.note from '^([0-9.]+)% on ')::numeric      as annual_rate,
       substring(e.note from '% on (-?[0-9]+\.?[0-9]*)$')::numeric as balance
from public.entries e
where e.entry_type = 'interest';

grant select on public.interest_by_day to authenticated;


-- 9. HISTORY: moves between pots get a line too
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


-- 10. WHO MAY CALL THEM: logged-in members only
revoke all on function public.confirm_transfer(uuid, numeric, date, text) from public, anon;
revoke all on function public.undo_transfer(uuid) from public, anon;
revoke all on function public.move_money(uuid, uuid, uuid, numeric, date, text) from public, anon;
grant execute on function public.confirm_transfer(uuid, numeric, date, text) to authenticated;
grant execute on function public.undo_transfer(uuid) to authenticated;
grant execute on function public.move_money(uuid, uuid, uuid, numeric, date, text) to authenticated;
