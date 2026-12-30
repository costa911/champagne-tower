-- =====================================================================
-- Champagne Tower: migration 9 - add, change and close pots from the app
-- Case #3, session 8, 30 Dec 2026.
--
-- A pot is never deleted, or its history would go with it. It is CLOSED:
-- hidden everywhere, takes no more money, past spends stay in History.
-- Adding a pot with a closed pot's name opens the old one again.
-- =====================================================================


-- 1. ADD (p_pot_id is null) OR CHANGE a pot
create function public.save_pot(p_household_id uuid, p_pot_id uuid, p_name text, p_drawer text,
                                p_band text, p_need numeric, p_cap numeric, p_held_in text)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
    pot         public.pots;
    now_set     public.pot_settings;
    drawer      public.drawers;
    old_shared  boolean;
    clean_name  text := nullif(btrim(p_name), '');
    drawer_name text := nullif(btrim(p_drawer), '');
    held        numeric;
begin
    perform pg_advisory_xact_lock(hashtextextended(p_household_id::text, 0));
    if clean_name is null or drawer_name is null then
        raise exception 'A pot needs a name and a drawer.';
    end if;

    if p_pot_id is not null then
        select * into pot from public.pots
        where id = p_pot_id and household_id = p_household_id and retired_at is null;
        if not found then raise exception 'Pot not found.'; end if;
    end if;

    -- one pot per name; a new pot may reuse the name of a closed one
    if exists (select 1 from public.pots where household_id = p_household_id
               and lower(name) = lower(clean_name) and id is distinct from pot.id
               and (retired_at is null or p_pot_id is not null)) then
        raise exception 'NAME_TAKEN';
    end if;

    select * into drawer from public.drawers
    where household_id = p_household_id and lower(name) = lower(drawer_name);
    if not found then
        insert into public.drawers (household_id, name, sort_order)
        select p_household_id, drawer_name, coalesce(max(sort_order), 0) + 1
        from public.drawers where household_id = p_household_id
        returning * into drawer;
    end if;

    if p_pot_id is null then
        select * into pot from public.pots
        where household_id = p_household_id and lower(name) = lower(clean_name) and retired_at is not null
        order by retired_at desc limit 1;
        if found then
            update public.pots set name = clean_name, drawer_id = drawer.id, held_in = p_held_in,
                                   retired_at = null where id = pot.id;
        else
            insert into public.pots (household_id, name, drawer_id, held_in)
            values (p_household_id, clean_name, drawer.id, p_held_in) returning * into pot;
        end if;
    else
        select coalesce(sum(amount), 0) into held from public.entries where pot_id = pot.id;
        select shares_balance into old_shared from public.drawers where id = pot.drawer_id;
        if held <> 0 and pot.held_in <> p_held_in then
            raise exception 'POT_NOT_EMPTY';    -- the money would drop out of the totals
        end if;
        if held <> 0 and pot.drawer_id is distinct from drawer.id
           and (coalesce(old_shared, false) or drawer.shares_balance) then
            raise exception 'POT_NOT_EMPTY';    -- its share belongs to the drawer
        end if;
        update public.pots set name = clean_name, drawer_id = drawer.id, held_in = p_held_in
        where id = pot.id;
    end if;

    -- settings keep their history: close the old row, open a new one.
    -- A second change on the same day just updates today's row.
    select * into now_set from public.pot_settings where pot_id = pot.id and valid_to is null;
    if not found then
        insert into public.pot_settings (pot_id, band, monthly_need, cap_amount, valid_from)
        values (pot.id, p_band, p_need, p_cap, current_date);
    elsif (now_set.band, now_set.monthly_need, now_set.cap_amount)
          is distinct from (p_band, p_need, p_cap) then
        if now_set.valid_from >= current_date then
            update public.pot_settings set band = p_band, monthly_need = p_need, cap_amount = p_cap,
                   floor_amount = least(floor_amount, p_need) where id = now_set.id;
        else
            update public.pot_settings set valid_to = current_date where id = now_set.id;
            insert into public.pot_settings (pot_id, band, monthly_need, floor_amount, cap_amount, valid_from)
            values (pot.id, p_band, p_need, least(now_set.floor_amount, p_need), p_cap, current_date);
        end if;
    end if;
    return pot.id;
end;
$$;


-- 2. CLOSE a pot. Money left inside moves to p_move_to, so the total never changes.
create function public.close_pot(p_pot_id uuid, p_move_to uuid default null)
returns void
language plpgsql
set search_path = ''
as $$
declare
    pot  public.pots;
    held numeric;
    tag  text := gen_random_uuid()::text;
begin
    select * into pot from public.pots where id = p_pot_id;
    if not found then raise exception 'Pot not found.'; end if;
    perform pg_advisory_xact_lock(hashtextextended(pot.household_id::text, 0));

    select * into pot from public.pots where id = p_pot_id;   -- fresh, now we hold the lock
    if pot.retired_at is not null then return; end if;        -- already closed
    if pot.is_overflow then
        raise exception 'This pot catches the leftovers, so it has to stay open.';
    end if;
    if pot.name like '% fund' and exists (select 1 from public.drawers
                                          where id = pot.drawer_id and shares_balance) then
        raise exception 'This pot holds the drawer''s shared money, so it has to stay open.';
    end if;

    select coalesce(sum(amount), 0) into held from public.entries where pot_id = pot.id;
    if held <> 0 and pot.held_in = 'savings' then
        if p_move_to is null or p_move_to = pot.id or not exists (
            select 1 from public.pots where id = p_move_to and household_id = pot.household_id
            and held_in = 'savings' and retired_at is null) then
            raise exception 'POT_NOT_EMPTY';
        end if;
        insert into public.entries (household_id, pot_id, entry_type, amount, effective_date,
                                    idempotency_key, note, created_by)
        values (pot.household_id, pot.id, 'transfer', -held, current_date,
                'close-out-' || tag, 'Pot closed', (select auth.uid())),
               (pot.household_id, p_move_to, 'transfer', held, current_date,
                'close-in-' || tag, 'From closed pot: ' || pot.name, (select auth.uid()));
    elsif held <> 0 then      -- day-to-day and bills: the app never held this money
        insert into public.entries (household_id, pot_id, entry_type, amount, effective_date,
                                    idempotency_key, note, created_by)
        values (pot.household_id, pot.id, 'correction', -held, current_date,
                'close-out-' || tag, 'Pot closed', (select auth.uid()));
    end if;

    update public.pots set retired_at = now() where id = pot.id;
end;
$$;

revoke all on function public.save_pot(uuid, uuid, text, text, text, numeric, numeric, text) from public, anon;
revoke all on function public.close_pot(uuid, uuid) from public, anon;
grant execute on function public.save_pot(uuid, uuid, text, text, text, numeric, numeric, text) to authenticated;
grant execute on function public.close_pot(uuid, uuid) to authenticated;
