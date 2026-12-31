-- =====================================================================
-- Champagne Tower: RLS isolation test
-- Proves household A cannot see or touch household B's money.
--
-- HOW TO RUN: paste the whole file into the Supabase SQL Editor, click Run.
-- PASS = a table of 61 rows, all PASS.   FAIL = a red error naming the test.
--
-- SAFE TO RE-RUN: everything happens between BEGIN and ROLLBACK, so the
-- fake users, households, drawers, pots, shops and spends are never saved.
-- =====================================================================

begin;

create temp table test_results (
    test_no int, test text, expected text, actual text, result text
) on commit drop;
grant select, insert on test_results to authenticated, anon;

do $$
declare
    user_a  uuid := gen_random_uuid();
    user_b  uuid := gen_random_uuid();
    house_a uuid := gen_random_uuid();
    house_b uuid := gen_random_uuid();
    pot_a   uuid := gen_random_uuid();
    pot_b   uuid := gen_random_uuid();
    shop_a  uuid := gen_random_uuid();
    shop_b  uuid := gen_random_uuid();
    draw_a  uuid := gen_random_uuid();
    draw_b  uuid := gen_random_uuid();
    pot_new uuid := gen_random_uuid();
    pour_a  uuid := gen_random_uuid();
    plan    jsonb;
    spend_a uuid;
    spend_b uuid := gen_random_uuid();
    before  numeric;
    pot_c   uuid;
    move_a  uuid;
    n       int;
    got     text;
    failed  text;
begin
    -- SETUP (as admin): two users, two households, one pot and one shop each
    insert into auth.users (id, email) values
        (user_a, 'rls-test-a-' || user_a || '@example.com'),
        (user_b, 'rls-test-b-' || user_b || '@example.com');
    insert into public.households (id, name) values
        (house_a, 'TEST Household A'), (house_b, 'TEST Household B');
    insert into public.household_members (household_id, user_id, display_name) values
        (house_a, user_a, 'Tester A'), (house_b, user_b, 'Tester B');
    insert into public.pots (id, household_id, name, is_overflow) values
        (pot_a, house_a, 'A groceries', true), (pot_b, house_b, 'B groceries', true);
    insert into public.pours (id, household_id, amount, received_on, for_month, idempotency_key, created_by) values
        (pour_a, house_a, 100, current_date, date '2000-01-01', gen_random_uuid()::text, user_a),
        (gen_random_uuid(), house_b, 100, current_date, date '2000-01-01', gen_random_uuid()::text, user_b);
    insert into public.shops (id, household_id, name) values
        (shop_a, house_a, 'A shop'), (shop_b, house_b, 'B shop');
    insert into public.drawers (id, household_id, name) values
        (draw_a, house_a, 'A drawer'), (draw_b, house_b, 'B drawer');

    insert into public.entries (id, household_id, pot_id, entry_type, amount,
                                effective_date, idempotency_key, created_by) values
        (spend_b, house_b, pot_b, 'spend', -5, current_date, gen_random_uuid()::text, user_b),
        (gen_random_uuid(), house_b, pot_b, 'interest', 2, date '2000-01-05', gen_random_uuid()::text, user_b);

    -- BECOME TESTER A
    perform set_config('request.jwt.claims',
        json_build_object('sub', user_a, 'role', 'authenticated')::text, true);
    perform set_config('role', 'authenticated', true);

    -- 1-4: SPY
    select count(*) into n from public.pots where id = pot_a;
    insert into test_results values (1, 'A sees own pot', '1', n::text, null);

    select count(*) into n from public.pots where household_id <> house_a;
    insert into test_results values (2, 'A sees no other pots', '0', n::text, null);

    select count(*) into n from public.households where id <> house_a;
    insert into test_results values (3, 'A sees no other households', '0', n::text, null);

    select count(*) into n from public.pot_balances where household_id <> house_a;
    insert into test_results values (4, 'A sees no other balances', '0', n::text, null);

    -- 5: CONTROL. A genuine spend must work, or the refusals below prove nothing.
    begin
        insert into public.entries (household_id, pot_id, entry_type, amount,
                                    effective_date, idempotency_key, created_by)
        values (house_a, pot_a, 'spend', -10, current_date, gen_random_uuid()::text, user_a);
        got := 'allowed';
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (5, 'A logs own spend', 'allowed', got, null);

    -- 6: ATTACK. Spend from B's pot.
    begin
        insert into public.entries (household_id, pot_id, entry_type, amount,
                                    effective_date, idempotency_key, created_by)
        values (house_b, pot_b, 'spend', -30, current_date, gen_random_uuid()::text, user_a);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%row-level security%' then 'blocked by RLS' else sqlerrm end;
    end;
    insert into test_results values (6, 'A spends from B''s pot', 'blocked by RLS', got, null);

    -- 7: FORGERY. Own household, own pot, but signed as B.
    begin
        insert into public.entries (household_id, pot_id, entry_type, amount,
                                    effective_date, idempotency_key, created_by)
        values (house_a, pot_a, 'spend', -10, current_date, gen_random_uuid()::text, user_b);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%row-level security%' then 'blocked by RLS' else sqlerrm end;
    end;
    insert into test_results values (7, 'A logs a spend as someone else', 'blocked by RLS', got, null);

    -- 8: REWRITE HISTORY. The log is append-only.
    begin
        update public.entries set amount = -1 where household_id = house_a;
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like 'permission denied%' then 'blocked by grants' else sqlerrm end;
    end;
    insert into test_results values (8, 'A edits an existing entry', 'blocked by grants', got, null);

    -- 10: CONTROL for the shop checks. Own spend at own shop must work.
    begin
        insert into public.entries (household_id, pot_id, entry_type, amount,
                                    effective_date, idempotency_key, created_by, shop_id)
        values (house_a, pot_a, 'spend', -10, current_date, gen_random_uuid()::text, user_a, shop_a);
        got := 'allowed';
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (10, 'A logs a spend at own shop', 'allowed', got, null);

    -- 11: ATTACK. Own pot, but pointing at B's shop.
    begin
        insert into public.entries (household_id, pot_id, entry_type, amount,
                                    effective_date, idempotency_key, created_by, shop_id)
        values (house_a, pot_a, 'spend', -10, current_date, gen_random_uuid()::text, user_a, shop_b);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%row-level security%' then 'blocked by RLS' else sqlerrm end;
    end;
    insert into test_results values (11, 'A logs a spend at B''s shop', 'blocked by RLS', got, null);

    -- 12: NONSENSE. A payday pour has no shop.
    begin
        insert into public.entries (household_id, pot_id, entry_type, amount,
                                    effective_date, idempotency_key, created_by, shop_id, pour_id)
        values (house_a, pot_a, 'pour', 100, current_date, gen_random_uuid()::text, user_a, shop_a, pour_a);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%entries_shop_manual_only%' then 'blocked by rule' else sqlerrm end;
    end;
    insert into test_results values (12, 'A puts a shop on a payday pour', 'blocked by rule', got, null);

    -- 13: SPY on drawers and their totals.
    select (select count(*) from public.drawers where household_id <> house_a)
         + (select count(*) from public.drawer_balances where household_id <> house_a) into n;
    insert into test_results values (13, 'A sees no other drawers', '0', n::text, null);

    -- 14: CONTROL. A new pot in A's own drawer must work.
    begin
        insert into public.pots (id, household_id, name, drawer_id)
        values (pot_new, house_a, 'A chess', draw_a);
        got := 'allowed';
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (14, 'A adds a pot to own drawer', 'allowed', got, null);

    -- 15: ATTACK. A's pot in B's drawer.
    begin
        update public.pots set drawer_id = draw_b where id = pot_a;
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%pots_drawer_same_household%' then 'blocked by rule' else sqlerrm end;
    end;
    insert into test_results values (15, 'A puts a pot in B''s drawer', 'blocked by rule', got, null);

    -- 16: LOST MONEY. pot_a is not at zero after tests 5 and 10.
    begin
        update public.pots set retired_at = now() where id = pot_a;
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%before retiring%' then 'blocked by rule' else sqlerrm end;
    end;
    insert into test_results values (16, 'A retires a pot that is not empty', 'blocked by rule', got, null);

    -- 17: CONTROL. Retiring an empty pot must work.
    begin
        update public.pots set retired_at = now() where id = pot_new;
        get diagnostics n = row_count;
        got := case when n = 1 then 'allowed' else 'no row changed' end;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (17, 'A retires an empty pot', 'allowed', got, null);

    -- 18: CONTROL. A changes the target on A's own drawer.
    begin
        update public.drawers set target_amount = 500 where id = draw_a;
        get diagnostics n = row_count;
        got := n || ' changed';
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (18, 'A edits own target', '1 changed', got, null);

    -- 19: ATTACK. A tries B's drawer. RLS hides the row, so nothing changes.
    begin
        update public.drawers set target_amount = 1 where id = draw_b;
        get diagnostics n = row_count;
        got := n || ' changed';
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (19, 'A edits B''s target', '0 changed', got, null);

    -- 20: SPY on salaries.
    select count(*) into n from public.pours where household_id <> house_a;
    insert into test_results values (20, 'A sees no other pours', '0', n::text, null);

    -- 21: CONTROL. A previews and pours into A's own pots.
    begin
        select jsonb_object_agg(v.pot_id, v.gets) into plan
        from public.preview_pour(house_a, 50, date '2000-02-01') v where v.gets > 0;
        perform public.pour_payday(house_a, 50, current_date, date '2000-02-01',
                                   gen_random_uuid()::text, plan);
        got := 'allowed';
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (21, 'A pours a salary', 'allowed', got, null);

    -- 22: ATTACK. A pours into B's household. A can't see B's pots, so it stops.
    begin
        perform public.pour_payday(house_b, 50, current_date, date '2000-02-01',
                                   gen_random_uuid()::text, jsonb_build_object(pot_b, 50));
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%exactly one overflow pot%' then 'blocked' else sqlerrm end;
    end;
    insert into test_results values (22, 'A pours into B''s pots', 'blocked', got, null);

    -- 23: ATTACK. Skip the function and write B's pour directly.
    begin
        insert into public.pours (household_id, amount, received_on, for_month, idempotency_key, created_by)
        values (house_b, 50, current_date, date '2000-02-01', gen_random_uuid()::text, user_a);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%row-level security%' then 'blocked by RLS' else sqlerrm end;
    end;
    insert into test_results values (23, 'A writes a pour for B', 'blocked by RLS', got, null);

    -- 25: SPY on history and spending.
    select (select count(*) from public.history where household_id <> house_a)
         + (select count(*) from public.spending_by_month where household_id <> house_a) into n;
    insert into test_results values (25, 'A sees no other history', '0', n::text, null);

    -- 26: CONTROL. Log, change, then remove (twice). The balance must end where it began.
    select balance into before from public.pot_balances where pot_id = pot_a;
    begin
        spend_a := public.log_spend(house_a, pot_a, 12.34, current_date, 'a SHOP', null, gen_random_uuid()::text);
        spend_a := public.log_spend(house_a, pot_a, 20, current_date, 'A shop', null, gen_random_uuid()::text, spend_a);
        select before - balance into got from public.pot_balances where pot_id = pot_a;
        insert into test_results values (26, 'A changes a spend to 20', '20.00', got, null);
        perform public.remove_spend(spend_a);
        perform public.remove_spend(spend_a);
        select before - balance into got from public.pot_balances where pot_id = pot_a;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (27, 'A removes it, balance restored', '0.00', got, null);

    -- 28: ATTACK. A removes B's spend.
    begin
        perform public.remove_spend(spend_b);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%not found%' then 'blocked' else sqlerrm end;
    end;
    insert into test_results values (28, 'A removes B''s spend', 'blocked', got, null);

    -- 29: ATTACK. A's own correction, but pointing at B's spend.
    begin
        insert into public.entries (household_id, pot_id, entry_type, amount, effective_date,
                                    reverses_entry_id, idempotency_key, created_by)
        values (house_a, pot_a, 'correction', 5, current_date, spend_b, gen_random_uuid()::text, user_a);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%entries_reverses_same_household%' then 'blocked by rule' else sqlerrm end;
    end;
    insert into test_results values (29, 'A reverses B''s spend directly', 'blocked by rule', got, null);

    -- 30: CONTROL. Removing the pour from test 21 takes its 50 back out.
    begin
        perform public.remove_pour(id) from public.pours where for_month = date '2000-02-01';
        select before - balance into got from public.pot_balances where pot_id = pot_a;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (30, 'A removes a pour of 50', '50.00', got, null);

    -- 32-33: CONTROL. A spend turned into income, then removed.
    select balance into before from public.pot_balances where pot_id = pot_a;
    begin
        spend_a := public.log_spend(house_a, pot_a, 10, current_date, null, null, gen_random_uuid()::text);
        spend_a := public.log_spend(house_a, pot_a, 10, current_date, null, null, gen_random_uuid()::text,
                                    spend_a, 'income');
        select balance - before into got from public.pot_balances where pot_id = pot_a;
        insert into test_results values (32, 'A turns a spend into income of 10', '10.00', got, null);
        perform public.remove_spend(spend_a);
        select balance - before into got from public.pot_balances where pot_id = pot_a;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (33, 'A removes the income', '0.00', got, null);

    -- 34: NONSENSE. Income can't take money out.
    begin
        insert into public.entries (household_id, pot_id, entry_type, amount,
                                    effective_date, idempotency_key, created_by)
        values (house_a, pot_a, 'income', -5, current_date, gen_random_uuid()::text, user_a);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%entries_income_is_money_in%' then 'blocked by rule' else sqlerrm end;
    end;
    insert into test_results values (34, 'A logs negative income', 'blocked by rule', got, null);

    -- 35: ATTACK. A adds income to B's pot.
    begin
        perform public.log_spend(house_b, pot_b, 5, current_date, null, null, gen_random_uuid()::text, null, 'income');
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%open savings pot%' then 'blocked' else sqlerrm end;
    end;
    insert into test_results values (35, 'A adds income to B''s pot', 'blocked', got, null);

    -- 36-38: CONTROL. Add a pot, put 7 in it, close it into pot_a, open it again.
    begin
        pot_c := public.save_pot(house_a, null, 'A tennis', 'A new drawer', 'Wish', 40, null, 'savings');
        perform public.save_pot(house_a, pot_c, 'A tennis', 'A new drawer', 'Must', 45, 100, 'savings');
        select monthly_need::text || ' ' || band into got from public.pot_settings
        where pot_id = pot_c and valid_to is null;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (36, 'A adds and changes a pot', '45.00 Must', got, null);

    begin
        select balance into before from public.pot_balances where pot_id = pot_a;
        perform public.log_spend(house_a, pot_c, 7, current_date, null, null, gen_random_uuid()::text, null, 'income');
        perform public.close_pot(pot_c, pot_a);
        select balance - before into got from public.pot_balances where pot_id = pot_a;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (37, 'A closes it, its 7 moves over', '7.00', got, null);

    begin
        got := case when public.save_pot(house_a, null, 'a TENNIS', 'A drawer', 'Wish', 0, null, 'savings') = pot_c
                    then 'same pot' else 'a different pot' end;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (38, 'A opens it again by name', 'same pot', got, null);

    -- 39-40: ATTACK. A changes and closes B's pot.
    begin
        perform public.save_pot(house_b, pot_b, 'Hacked', 'B drawer', 'Wish', 0, null, 'savings');
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%Pot not found%' then 'blocked' else sqlerrm end;
    end;
    insert into test_results values (39, 'A changes B''s pot', 'blocked', got, null);
    begin
        perform public.close_pot(pot_b, pot_a);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%Pot not found%' then 'blocked' else sqlerrm end;
    end;
    insert into test_results values (40, 'A closes B''s pot', 'blocked', got, null);

    -- 41: ATTACK. A adds a pot to B's household.
    begin
        perform public.save_pot(house_b, null, 'Planted', 'Planted drawer', 'Wish', 0, null, 'savings');
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%row-level security%' then 'blocked by RLS' else sqlerrm end;
    end;
    insert into test_results values (41, 'A adds a pot to B''s household', 'blocked by RLS', got, null);

    -- 42-43: CONTROL. 36.5% a year on 1,000 is exactly 1.00 a day (then on 1,001: 1.00).
    begin
        select 1000 - coalesce(sum(e.amount), 0) into before from public.entries e
        join public.pots p on p.id = e.pot_id
        where e.household_id = house_a and p.held_in = 'savings';
        insert into public.entries (household_id, pot_id, entry_type, amount, effective_date, idempotency_key, created_by)
        values (house_a, pot_a, 'transfer', before, date '2000-01-01', gen_random_uuid()::text, user_a);
        perform public.set_interest(house_a, 36.5, pot_a, current_date + 1);
        n := public.add_interest(current_date + 1);
        select n || ' day, ' || sum(amount) into got from public.entries
        where household_id = house_a and entry_type = 'interest';
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (42, 'A earns a day of interest', '1 day, 1.00', got, null);
    begin
        got := public.add_interest(current_date + 1)::text;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (43, 'Same day is not added twice', '0', got, null);

    -- 58-59: CONTROL. The bank paid 0.90, not 1.00: correct it (twice), then put it back.
    begin
        select balance into before from public.pot_balances where pot_id = pot_a;
        perform public.set_day_interest(house_a, current_date + 1, 0.90);
        perform public.set_day_interest(house_a, current_date + 1, 0.90);
        select i.interest || ', pot ' || (b.balance - before) into got
        from public.interest_by_day i, public.pot_balances b
        where i.household_id = house_a and i.day = current_date + 1 and b.pot_id = pot_a;
        insert into test_results values (58, 'A corrects a day to 0.90', '0.90, pot -0.10', got, null);
        perform public.set_day_interest(house_a, current_date + 1, 1.00);
        select balance - before into got from public.pot_balances where pot_id = pot_a;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (59, 'A puts it back', '0.00', got, null);

    -- 60: ATTACK. A corrects B's interest. A can't see it, so it stops.
    begin
        perform public.set_day_interest(house_b, date '2000-01-05', 0);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%No interest on that day%' then 'blocked' else sqlerrm end;
    end;
    insert into test_results values (60, 'A corrects B''s interest', 'blocked', got, null);

    -- 44: ATTACK. A sets B's rate.
    begin
        perform public.set_interest(house_b, 5, pot_b, current_date + 1);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%open savings pot%' then 'blocked' else sqlerrm end;
    end;
    insert into test_results values (44, 'A sets B''s interest', 'blocked', got, null);

    -- 45: ATTACK. A's rate, paid into B's pot, written directly.
    begin
        insert into public.interest_rates (household_id, valid_from, annual_rate, pot_id, created_by)
        values (house_a, current_date + 9, 5, pot_b, user_a);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%interest_rates_pot_id_household_id_fkey%' then 'blocked by rule' else sqlerrm end;
    end;
    insert into test_results values (45, 'A sends interest to B''s pot', 'blocked by rule', got, null);

    -- 47-49: CONTROL. A pours 30, confirms 20 of it (twice, same tap), then undoes it.
    begin
        select jsonb_object_agg(v.pot_id, v.gets) into plan
        from public.preview_pour(house_a, 30, date '2000-03-01') v where v.gets > 0;
        select to_move into before from public.savings_status where household_id = house_a;
        perform public.pour_payday(house_a, 30, current_date, date '2000-03-01', gen_random_uuid()::text, plan);
        select to_move - before into got from public.savings_status where household_id = house_a;
        insert into test_results values (47, 'A''s pour is waiting to be moved', '30.00', got, null);
        select to_move into before from public.savings_status where household_id = house_a;
        move_a := public.confirm_transfer(house_a, 20, current_date, 'test-' || house_a);
        move_a := public.confirm_transfer(house_a, 20, current_date, 'test-' || house_a);
        select before - to_move into got from public.savings_status where household_id = house_a;
        insert into test_results values (48, 'A confirms 20, counted once', '20.00', got, null);
        perform public.undo_transfer(move_a);
        perform public.undo_transfer(move_a);
        select before - to_move into got from public.savings_status where household_id = house_a;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (49, 'A undoes it once', '0.00', got, null);

    -- 50: SPY on transfers, account totals and interest.
    select (select count(*) from public.bank_transfers where household_id <> house_a)
         + (select count(*) from public.savings_status where household_id <> house_a)
         + (select count(*) from public.interest_by_day where household_id <> house_a) into n;
    insert into test_results values (50, 'A sees no other transfers or interest', '0', n::text, null);

    -- 51: ATTACK. A confirms a transfer for B.
    begin
        perform public.confirm_transfer(house_b, 5, current_date, gen_random_uuid()::text);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%Household not found%' then 'blocked' else sqlerrm end;
    end;
    insert into test_results values (51, 'A confirms B''s transfer', 'blocked', got, null);

    -- 52: ATTACK. Skip the function and write B's transfer directly.
    begin
        insert into public.bank_transfers (household_id, amount, moved_on, idempotency_key, created_by)
        values (house_b, 5, current_date, gen_random_uuid()::text, user_a);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%row-level security%' then 'blocked by RLS' else sqlerrm end;
    end;
    insert into test_results values (52, 'A writes a transfer for B', 'blocked by RLS', got, null);

    -- 53: ATTACK. A changes B's limit. RLS hides the row.
    begin
        update public.households set transfer_limit = 1 where id = house_b;
        get diagnostics n = row_count;
        got := n || ' changed';
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (53, 'A edits B''s transfer limit', '0 changed', got, null);

    -- 54: ONLY the limit can be edited, not the rest of the household.
    begin
        update public.households set name = 'Hacked' where id = house_a;
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like 'permission denied%' then 'blocked by grants' else sqlerrm end;
    end;
    insert into test_results values (54, 'A renames the household', 'blocked by grants', got, null);

    -- 55: CONTROL. A moves 3 between own pots.
    begin
        select balance into before from public.pot_balances where pot_id = pot_c;
        perform public.move_money(house_a, pot_a, pot_c, 3, current_date, gen_random_uuid()::text);
        select balance - before into got from public.pot_balances where pot_id = pot_c;
    exception when others then got := sqlerrm;
    end;
    insert into test_results values (55, 'A moves 3 between own pots', '3.00', got, null);

    -- 56: ATTACK. A pulls money out of B's pot.
    begin
        perform public.move_money(house_a, pot_b, pot_a, 1, current_date, gen_random_uuid()::text);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%open savings pots%' then 'blocked' else sqlerrm end;
    end;
    insert into test_results values (56, 'A moves money out of B''s pot', 'blocked', got, null);

    -- 9: STRANGER (last, because it logs A out). Not logged in at all.
    perform set_config('request.jwt.claims', '{"role":"anon"}', true);
    perform set_config('role', 'anon', true);
    begin
        select count(*) into n from public.pots;
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like 'permission denied%' then 'blocked by grants' else sqlerrm end;
    end;
    insert into test_results values (9, 'Stranger reads pots', 'blocked by grants', got, null);

    -- 24: STRANGER calls the pour maths.
    begin
        perform * from public.preview_pour(house_a, 50, date '2000-02-01');
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like 'permission denied%' then 'blocked by grants' else sqlerrm end;
    end;
    insert into test_results values (24, 'Stranger previews a pour', 'blocked by grants', got, null);

    -- 31: STRANGER reads the history.
    begin
        select count(*) into n from public.history;
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like 'permission denied%' then 'blocked by grants' else sqlerrm end;
    end;
    insert into test_results values (31, 'Stranger reads history', 'blocked by grants', got, null);

    -- 46: STRANGER adds interest.
    begin
        perform public.add_interest(current_date);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like 'permission denied%' then 'blocked by grants' else sqlerrm end;
    end;
    insert into test_results values (46, 'Stranger adds interest', 'blocked by grants', got, null);

    -- 57: STRANGER confirms a transfer.
    begin
        perform public.confirm_transfer(house_a, 1, current_date, gen_random_uuid()::text);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like 'permission denied%' then 'blocked by grants' else sqlerrm end;
    end;
    insert into test_results values (57, 'Stranger confirms a transfer', 'blocked by grants', got, null);

    -- 61: STRANGER corrects interest.
    begin
        perform public.set_day_interest(house_a, current_date + 1, 0);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like 'permission denied%' then 'blocked by grants' else sqlerrm end;
    end;
    insert into test_results values (61, 'Stranger corrects interest', 'blocked by grants', got, null);

    -- BACK TO ADMIN, then mark the results
    perform set_config('role', 'none', true);
    update test_results
       set result = case when actual = expected then 'PASS' else 'FAIL' end;

    select string_agg(format('#%s %s (expected %s, got %s)', test_no, test, expected, actual),
                      '; ' order by test_no)
      into failed from test_results where result = 'FAIL';
    if failed is not null then
        raise exception 'RLS TEST FAILED: %', failed;
    end if;
end $$;

select * from test_results order by test_no;

rollback;
