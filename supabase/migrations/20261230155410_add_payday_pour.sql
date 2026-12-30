-- =====================================================================
-- Champagne Tower: migration 6 - the payday pour
-- Case #3, session 8, 30 Dec 2026.
--
-- What it does: takes the money that arrived and shares it across the pots.
--   1. Higher bands drink first: Must, Dated, Should, Lifestyle, Wish.
--   2. If a band can't be filled, its pots share pro-rata by what they need.
--   3. A pot at its ceiling takes nothing; its share flows down.
--   4. Whatever is left goes to the overflow pot.
--   5. Shares always add up to the money poured, to the cent.
--
-- A second salary for the same month carries on where the first stopped.
-- Preview and pour use the SAME function, so what you see is what you get.
-- =====================================================================


-- 1. ONE ROW PER POUR
create table public.pours (
    id               uuid primary key default gen_random_uuid(),
    household_id     uuid not null references public.households(id),
    amount           numeric(12,2) not null check (amount > 0),
    received_on      date not null,
    for_month        date not null check (extract(day from for_month) = 1),
    note             text,
    idempotency_key  text not null unique,     -- a double tap can't pour twice
    created_by       uuid not null references auth.users(id),
    created_at       timestamptz not null default now(),
    unique (id, household_id)
);

comment on column public.pours.for_month is
    'The budget month this money pays for (always the 1st). Late-December pay is for January.';

create index idx_pours_household_month on public.pours (household_id, for_month);

alter table public.pours enable row level security;

create policy "members read pours"
    on public.pours for select to authenticated
    using (private.is_member(household_id));
create policy "members add pours"
    on public.pours for insert to authenticated
    with check (private.is_member(household_id)
                and created_by = (select auth.uid()));

grant select, insert on public.pours to authenticated;   -- append-only, like entries


-- 2. EVERY 'pour' ENTRY POINTS AT ITS POUR, in the same household
alter table public.entries
    add column pour_id uuid,
    add constraint entries_pour_same_household
        foreign key (pour_id, household_id) references public.pours (id, household_id),
    add constraint entries_pour_link
        check ((entry_type = 'pour') = (pour_id is not null));

create index idx_entries_pour on public.entries (pour_id);


-- 3. THE MATHS: who gets what. Reads only, saves nothing.
create function public.preview_pour(p_household_id uuid, p_amount numeric, p_month date)
returns table (pot_id uuid, pot_name text, drawer_name text, sort_order int, band text,
               held_in text, need numeric, already numeric, gets numeric)
language plpgsql
stable
set search_path = ''
as $$
begin
    if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then
        raise exception 'The amount must be more than zero, in whole cents.';
    end if;
    if (select count(*) from public.pots p
        where p.household_id = p_household_id and p.is_overflow and p.retired_at is null) <> 1 then
        raise exception 'There must be exactly one overflow pot.';
    end if;

    return query
    with poured as (          -- what each pot already got for this month
        select e.pot_id, sum(e.amount) as amount
        from public.entries e
        join public.pours po on po.id = e.pour_id
        where po.household_id = p_household_id and po.for_month = p_month
        group by e.pot_id
    ),
    glass as (                -- each pot, and the balance its ceiling looks at
        select p.id, p.name, p.is_overflow, p.held_in, d.name as drawer, d.sort_order as ord,
               s.band, coalesce(s.monthly_need, 0) as need, coalesce(s.floor_amount, 0) as floor_amount,
               case when p.held_in = 'savings' then s.cap_amount end as cap,
               coalesce(po.amount, 0) as already,
               case when d.shares_balance
                    then sum(b.balance) over (partition by p.drawer_id)
                    else b.balance end as balance
        from public.pots p
        join public.pot_balances b       on b.pot_id = p.id
        left join public.drawers d       on d.id = p.drawer_id
        left join public.pot_settings s  on s.pot_id = p.id and s.valid_to is null
        left join poured po              on po.pot_id = p.id
        where p.household_id = p_household_id and p.retired_at is null
    ),
    room as (                 -- space left this month, never above the ceiling
        select g.*, greatest(0, least(g.need - g.already,
                                      coalesce(g.cap - g.balance, g.need))) as space
        from glass g
    ),
    sips as (                 -- floors for everyone first, then the rest
        select r.id, 1 as round_no, r.band, least(r.space, greatest(0, r.floor_amount - r.already)) as want
        from room r
        union all
        select r.id, 2, r.band, r.space - least(r.space, greatest(0, r.floor_amount - r.already))
        from room r
    ),
    tiers as (
        select s.round_no, s.band, sum(s.want) as total,
               row_number() over (order by s.round_no, array_position(
                   array['Must','Dated','Should','Lifestyle','Wish'], s.band)) as tier
        from sips s where s.want > 0
        group by s.round_no, s.band
    ),
    flow as (                 -- money reaching each tier = amount - tiers above
        select t.*, greatest(0, least(t.total,
                   p_amount - coalesce(sum(t.total) over (order by t.tier
                       rows between unbounded preceding and 1 preceding), 0))) as fill
        from tiers t
    ),
    shares as (               -- pro-rata, rounded DOWN to the cent
        select s.id, f.tier, f.fill,
               trunc(s.want * f.fill / f.total, 2) as share,
               row_number() over (partition by f.tier
                   order by s.want * f.fill / f.total - trunc(s.want * f.fill / f.total, 2) desc, s.id) as place
        from sips s join flow f on f.round_no = s.round_no and f.band = s.band
        where s.want > 0
    ),
    exact as (                -- hand the few leftover cents to the largest remainders
        select sh.id, sh.share + case when sh.place <= 100 * (sh.fill
                   - sum(sh.share) over (partition by sh.tier)) then 0.01 else 0 end as share
        from shares sh
    ),
    got as (select x.id, sum(x.share) as share from exact x group by x.id)
    select r.id, r.name, r.drawer, r.ord, r.band, r.held_in, r.need, r.already,
           (coalesce(g.share, 0)
             + case when r.is_overflow
                    then p_amount - coalesce((select sum(share) from got), 0) else 0 end)::numeric(12,2)
    from room r left join got g on g.id = r.id
    order by r.ord, r.name;
end;
$$;


-- 4. THE POUR: all of it or none of it.
--    p_expected = the preview the person approved, {"pot id": amount}. If a
--    balance changed since, stop and show a fresh preview instead.
create function public.pour_payday(p_household_id uuid, p_amount numeric, p_received_on date,
                                   p_month date, p_key text, p_expected jsonb, p_note text default null)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
    new_pour uuid;
    plan     jsonb;
begin
    -- one pour at a time per household
    perform pg_advisory_xact_lock(hashtextextended(p_household_id::text, 0));

    select id into new_pour from public.pours
    where idempotency_key = p_key and household_id = p_household_id;
    if found then return new_pour; end if;          -- same tap twice: already done

    select jsonb_object_agg(v.pot_id, v.gets) into plan
    from public.preview_pour(p_household_id, p_amount, p_month) v where v.gets > 0;

    if plan is distinct from p_expected then
        raise exception 'STALE_PREVIEW' using hint = 'Balances changed. Preview again.';
    end if;

    insert into public.pours (household_id, amount, received_on, for_month, note, idempotency_key, created_by)
    values (p_household_id, p_amount, p_received_on, p_month, p_note, p_key, (select auth.uid()))
    returning id into new_pour;

    insert into public.entries (household_id, pot_id, entry_type, amount, effective_date,
                                idempotency_key, created_by, pour_id)
    select p_household_id, x.key::uuid, 'pour', x.value::numeric, p_received_on,
           'pour-' || new_pour || '-' || x.key, (select auth.uid()), new_pour
    from jsonb_each_text(plan) x;

    if (select sum(e.amount) from public.entries e where e.pour_id = new_pour) <> p_amount then
        raise exception 'The shares do not add up to the amount. Nothing was poured.';
    end if;
    return new_pour;
end;
$$;

revoke all on function public.preview_pour(uuid, numeric, date) from public, anon;
revoke all on function public.pour_payday(uuid, numeric, date, date, text, jsonb, text) from public, anon;
grant execute on function public.preview_pour(uuid, numeric, date) to authenticated;
grant execute on function public.pour_payday(uuid, numeric, date, date, text, jsonb, text) to authenticated;
