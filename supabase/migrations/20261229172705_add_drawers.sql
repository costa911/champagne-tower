-- =====================================================================
-- Champagne Tower: migration 4 - drawers, and where each pot's money sits
-- Case #3, session 7, 29 Dec 2026.
--
-- Why:
--   * About 50 pots is too many to scan. Drawers group them ("Kids"), and
--     each pot inside keeps its own size, band and history.
--   * Only some pots sit in the savings account, so the monthly check
--     must know which ones to add up.
--
-- A drawer is a label for viewing. It never changes the pouring order.
-- =====================================================================


-- 1. THE DRAWERS
create table public.drawers (
    id              uuid primary key default gen_random_uuid(),
    household_id    uuid not null references public.households(id),
    name            text not null,
    sort_order      int  not null default 0,
    shares_balance  boolean not null default false,
    created_at      timestamptz not null default now(),
    unique (household_id, name),
    unique (id, household_id)          -- lets pots prove "same household" below
);

comment on column public.drawers.shares_balance is
    'true = the pots inside share one balance (Emergency). Show the drawer total, not each pot.';


-- 2. TWO NEW FACTS ABOUT EACH POT
alter table public.pots
    add column drawer_id uuid,
    add column held_in   text not null default 'savings'
        check (held_in in ('savings', 'liquid', 'outside'));

comment on column public.pots.held_in is
    'savings = in the savings account; liquid = day-to-day money; outside = paid from another account or cash.';

-- A pot can only go in a drawer of its own household.
alter table public.pots
    add constraint pots_drawer_same_household
    foreign key (drawer_id, household_id)
    references public.drawers (id, household_id);

create index idx_pots_drawer on public.pots (drawer_id);


-- 3. THE LOCK. Same house rule as every other table.
alter table public.drawers enable row level security;

create policy "members read drawers"
    on public.drawers for select to authenticated
    using (private.is_member(household_id));
create policy "members add drawers"
    on public.drawers for insert to authenticated
    with check (private.is_member(household_id));
create policy "members change drawers"
    on public.drawers for update to authenticated
    using (private.is_member(household_id))
    with check (private.is_member(household_id));

grant select, insert, update on public.drawers to authenticated;


-- 4. RETIRING A POT (e.g. a child stops chess). Balances skip retired pots,
--    so any money left inside would vanish from the totals. Move it first.
create function private.pot_must_be_empty_to_retire()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
    left_over numeric(12,2);
begin
    select coalesce(sum(e.amount), 0) into left_over
    from public.entries e
    where e.pot_id = new.id;

    if left_over <> 0 then
        raise exception 'Pot "%" still holds %. Move it to another pot before retiring.',
            new.name, left_over;
    end if;
    return new;
end;
$$;

create trigger pots_retire_only_when_empty
    before update of retired_at on public.pots
    for each row
    when (old.retired_at is null and new.retired_at is not null)
    execute function private.pot_must_be_empty_to_retire();


-- 5. DRAWER TOTALS: calculated, never stored
create view public.drawer_balances
with (security_invoker = true)
as
select d.household_id,
       d.id                        as drawer_id,
       d.name                      as drawer_name,
       d.sort_order,
       d.shares_balance,
       count(b.pot_id)             as pots,
       coalesce(sum(b.balance), 0) as balance
from public.drawers d
left join public.pots p         on p.drawer_id = d.id
left join public.pot_balances b on b.pot_id = p.id
group by d.household_id, d.id, d.name, d.sort_order, d.shares_balance;

grant select on public.drawer_balances to authenticated;
