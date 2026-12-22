-- =====================================================================
-- Champagne Tower: migration 3 - optional shop on manual spends
-- Case #3, session 5, 22 Dec 2026.
--
-- Why: only receipts recorded the shop, so a spend typed in by hand could
-- not count towards "top shop" in the reviews.
--
-- Where the shop lives, so there is only ever one answer:
--   * spend WITH a receipt    -> receipts.shop_id  (entries.shop_id stays empty)
--   * spend WITHOUT a receipt -> entries.shop_id   (optional)
-- =====================================================================


-- 1. THE COLUMN. Nullable = optional.
alter table public.entries
    add column shop_id uuid references public.shops(id);

comment on column public.entries.shop_id is
    'Optional shop for manual spends. Receipt spends use receipts.shop_id.';


-- 2. THE RULE. A shop only makes sense on a manual spend (or its correction).
alter table public.entries
    add constraint entries_shop_manual_only
    check (
        shop_id is null
        or (receipt_id is null and entry_type in ('spend', 'correction'))
    );


-- 3. THE LOCK. Same checks as migration 2, plus the last one:
--    if a shop is given, it must belong to the same household.
alter policy "members add entries"
    on public.entries
    with check (
        private.is_member(household_id)
        and created_by = (select auth.uid())
        and exists (select 1 from public.pots p
                    where p.id = entries.pot_id
                      and p.household_id = entries.household_id)
        and (
            entries.shop_id is null
            or exists (select 1 from public.shops s
                       where s.id = entries.shop_id
                         and s.household_id = entries.household_id)
        )
    );
