-- =====================================================================
-- Champagne Tower: migration 2 - Row Level Security policies
-- Case #3, session 3, 19 Dec 2026.
--
-- Rule of the house: a logged-in user can only see and change rows that
-- belong to a household they are a member of.
--
-- Grants (migration 1) decide WHICH ACTIONS are allowed.
-- Policies (this file) decide WHICH ROWS those actions can touch.
--
-- Policy anatomy:
--   USING (...)      = which existing rows you can see / target
--   WITH CHECK (...) = what a new or changed row must look like to be saved
-- =====================================================================


-- ---------------------------------------------------------------------
-- 1. HELPER: "is the current user a member of this household?"
-- ---------------------------------------------------------------------
-- Lives in a private schema so the public API can't call it directly.
-- SECURITY DEFINER lets it read household_members without itself being
-- blocked by RLS (otherwise the members policy would loop on itself).
-- search_path = '' stops anyone hijacking it with look-alike tables.

create schema if not exists private;

create or replace function private.is_member(hid uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1
        from public.household_members m
        where m.household_id = hid
          and m.user_id = (select auth.uid())
    );
$$;

revoke all on function private.is_member(uuid) from public;
grant usage on schema private to authenticated;
grant execute on function private.is_member(uuid) to authenticated;


-- ---------------------------------------------------------------------
-- 2. HOUSEHOLDS + MEMBERS (read-only from the app)
-- ---------------------------------------------------------------------
-- Households and memberships are created once, by you, in the SQL editor.

create policy "members read own household"
    on public.households for select
    to authenticated
    using (private.is_member(id));

create policy "members read own household's members"
    on public.household_members for select
    to authenticated
    using (private.is_member(household_id));


-- ---------------------------------------------------------------------
-- 3. TABLES WITH A household_id COLUMN
-- ---------------------------------------------------------------------

-- pots
create policy "members read pots"
    on public.pots for select to authenticated
    using (private.is_member(household_id));
create policy "members add pots"
    on public.pots for insert to authenticated
    with check (private.is_member(household_id));
create policy "members change pots"
    on public.pots for update to authenticated
    using (private.is_member(household_id))
    with check (private.is_member(household_id));   -- can't move a pot to another household

-- shops
create policy "members read shops"
    on public.shops for select to authenticated
    using (private.is_member(household_id));
create policy "members add shops"
    on public.shops for insert to authenticated
    with check (private.is_member(household_id));
create policy "members change shops"
    on public.shops for update to authenticated
    using (private.is_member(household_id))
    with check (private.is_member(household_id));

-- products
create policy "members read products"
    on public.products for select to authenticated
    using (private.is_member(household_id));
create policy "members add products"
    on public.products for insert to authenticated
    with check (private.is_member(household_id));
create policy "members change products"
    on public.products for update to authenticated
    using (private.is_member(household_id))
    with check (private.is_member(household_id));

-- product_aliases
create policy "members read aliases"
    on public.product_aliases for select to authenticated
    using (private.is_member(household_id));
create policy "members add aliases"
    on public.product_aliases for insert to authenticated
    with check (private.is_member(household_id));
create policy "members change aliases"
    on public.product_aliases for update to authenticated
    using (private.is_member(household_id))
    with check (private.is_member(household_id));

-- receipts: also must be logged as yourself, at one of your own shops
create policy "members read receipts"
    on public.receipts for select to authenticated
    using (private.is_member(household_id));
create policy "members add receipts"
    on public.receipts for insert to authenticated
    with check (
        private.is_member(household_id)
        and created_by = (select auth.uid())
        and exists (select 1 from public.shops s
                    where s.id = shop_id and s.household_id = receipts.household_id)
    );
create policy "members change receipts"
    on public.receipts for update to authenticated
    using (private.is_member(household_id))
    with check (private.is_member(household_id));

-- entries (append-only: grants already block update/delete)
-- New entries must be logged as yourself, into a pot of the same household.
create policy "members read entries"
    on public.entries for select to authenticated
    using (private.is_member(household_id));
create policy "members add entries"
    on public.entries for insert to authenticated
    with check (
        private.is_member(household_id)
        and created_by = (select auth.uid())
        and exists (select 1 from public.pots p
                    where p.id = pot_id and p.household_id = entries.household_id)
    );


-- ---------------------------------------------------------------------
-- 4. CHILD TABLES (no household_id, so check through the parent)
-- ---------------------------------------------------------------------

-- pot_settings -> pots
create policy "members read pot settings"
    on public.pot_settings for select to authenticated
    using (exists (select 1 from public.pots p
                   where p.id = pot_id and private.is_member(p.household_id)));
create policy "members add pot settings"
    on public.pot_settings for insert to authenticated
    with check (exists (select 1 from public.pots p
                        where p.id = pot_id and private.is_member(p.household_id)));
create policy "members change pot settings"
    on public.pot_settings for update to authenticated
    using (exists (select 1 from public.pots p
                   where p.id = pot_id and private.is_member(p.household_id)))
    with check (exists (select 1 from public.pots p
                        where p.id = pot_id and private.is_member(p.household_id)));

-- receipt_items -> receipts
create policy "members read receipt items"
    on public.receipt_items for select to authenticated
    using (exists (select 1 from public.receipts r
                   where r.id = receipt_id and private.is_member(r.household_id)));
create policy "members add receipt items"
    on public.receipt_items for insert to authenticated
    with check (exists (select 1 from public.receipts r
                        where r.id = receipt_id and private.is_member(r.household_id)));
create policy "members change receipt items"
    on public.receipt_items for update to authenticated
    using (exists (select 1 from public.receipts r
                   where r.id = receipt_id and private.is_member(r.household_id)))
    with check (exists (select 1 from public.receipts r
                        where r.id = receipt_id and private.is_member(r.household_id)));


-- ---------------------------------------------------------------------
-- 5. SPEED: indexes for the columns every policy checks
-- ---------------------------------------------------------------------
-- Policies run on every query, so their lookups must be fast.

create index if not exists idx_household_members_user on public.household_members (user_id);
create index if not exists idx_pots_household          on public.pots (household_id);
create index if not exists idx_entries_household       on public.entries (household_id);
create index if not exists idx_entries_pot             on public.entries (pot_id);
create index if not exists idx_receipts_household      on public.receipts (household_id);
create index if not exists idx_receipt_items_receipt   on public.receipt_items (receipt_id);
create index if not exists idx_pot_settings_pot        on public.pot_settings (pot_id);
