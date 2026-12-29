-- =====================================================================
-- Champagne Tower: migration 5 - targets you can edit from the app
-- Case #3, session 7, 29 Dec 2026.
--
-- Why: a glass needs a size to look "full" against, and that goal changes
-- over time, so it lives in the database, not in the code.
--
-- Target is NOT the same as ceiling:
--   * target_amount            = how full the glass LOOKS. Money keeps going in.
--   * pot_settings.cap_amount  = the pour STOPS there and flows down the tower.
-- =====================================================================

alter table public.drawers
    add column target_amount numeric(12,2) check (target_amount > 0);
alter table public.pots
    add column target_amount numeric(12,2) check (target_amount > 0);

comment on column public.drawers.target_amount is
    'Goal for the whole drawer; sets how full its glass looks. Null = no target.';
comment on column public.pots.target_amount is
    'Optional goal for one pot. Null = no target. Does not stop the pour.';

-- No new locks needed: the policies and grants on drawers and pots already
-- let household members, and nobody else, change these rows.
