-- =====================================================================
-- Champagne Tower: RLS isolation test
-- Proves household A cannot see or touch household B's money.
--
-- HOW TO RUN: paste the whole file into the Supabase SQL Editor, click Run.
-- PASS = a table of 12 rows, all PASS.   FAIL = a red error naming the test.
--
-- SAFE TO RE-RUN: everything happens between BEGIN and ROLLBACK, so the
-- fake users, households, pots, shops and spends are never saved.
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
    insert into public.pots (id, household_id, name) values
        (pot_a, house_a, 'A groceries'), (pot_b, house_b, 'B groceries');
    insert into public.shops (id, household_id, name) values
        (shop_a, house_a, 'A shop'), (shop_b, house_b, 'B shop');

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
                                    effective_date, idempotency_key, created_by, shop_id)
        values (house_a, pot_a, 'pour', 100, current_date, gen_random_uuid()::text, user_a, shop_a);
        got := 'allowed';
    exception when others then
        got := case when sqlerrm like '%entries_shop_manual_only%' then 'blocked by rule' else sqlerrm end;
    end;
    insert into test_results values (12, 'A puts a shop on a payday pour', 'blocked by rule', got, null);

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
