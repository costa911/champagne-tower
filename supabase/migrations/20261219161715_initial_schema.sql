-- =====================================================================
-- Champagne Tower: v1 initial schema (migration 1)
-- Target: Supabase (PostgreSQL). Case #3, session 3, 19 Dec 2026.
--
-- Two layers:
--   1. Money layer   : households, pots, pot settings, entries (the log)
--   2. Receipt layer : shops, receipts, receipt_items (raw "shoebox"),
--                      products + product_aliases (clean "cabinet")
--
-- Golden rules
--   * Balances are CALCULATED from entries, never typed or stored.
--   * entries is append-only: corrections are new rows, never edits.
--   * Money is numeric(12,2), never float (floats drift: 0.1 + 0.2 != 0.3).
--   * Sign convention: + money INTO a pot, - money OUT of a pot.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 1. HOUSEHOLD + USERS
-- ---------------------------------------------------------------------

create table households (
    id          uuid primary key default gen_random_uuid(),
    name        text not null,
    currency    char(3) not null default 'EUR',
    created_at  timestamptz not null default now()
);

-- Links Supabase logins (auth.users) to a household. You + your wife = 2 rows.
create table household_members (
    household_id  uuid not null references households(id),
    user_id       uuid not null references auth.users(id),
    display_name  text not null,
    joined_at     timestamptz not null default now(),
    primary key (household_id, user_id)
);


-- ---------------------------------------------------------------------
-- 2. POTS (the champagne glasses)
-- ---------------------------------------------------------------------

create table pots (
    id            uuid primary key default gen_random_uuid(),
    household_id  uuid not null references households(id),
    name          text not null,
    is_overflow   boolean not null default false,  -- bottom glass (e.g. South Africa 2028)
    created_at    timestamptz not null default now(),
    retired_at    timestamptz,                     -- retire, never delete
    unique (household_id, name)
);

-- Pot settings with history (SCD Type 2).
-- When a need/cap/band changes, close the old row (valid_to) and add a new one.
-- So "what was this glass's size in March?" is always answerable.
create table pot_settings (
    id            uuid primary key default gen_random_uuid(),
    pot_id        uuid not null references pots(id),
    band          text not null check (band in ('Must','Dated','Should','Lifestyle','Wish')),
    monthly_need  numeric(12,2) not null check (monthly_need >= 0),  -- glass size
    floor_amount  numeric(12,2) not null default 0 check (floor_amount >= 0),  -- guaranteed splash
    cap_amount    numeric(12,2) check (cap_amount >= 0),             -- full glass; null = no cap
    valid_from    date not null,
    valid_to      date,                                              -- null = current row
    check (floor_amount <= monthly_need),
    check (valid_to is null or valid_to > valid_from)
);

-- Only one current settings row per pot.
create unique index one_current_setting_per_pot
    on pot_settings (pot_id) where valid_to is null;


-- ---------------------------------------------------------------------
-- 3. SHOPS, PRODUCTS (the clean "cabinet")
-- ---------------------------------------------------------------------

create table shops (
    id            uuid primary key default gen_random_uuid(),
    household_id  uuid not null references households(id),
    name          text not null,          -- e.g. 'Lidl', 'Eurospin'
    branch        text,                   -- e.g. 'Mosta' (optional)
    created_at    timestamptz not null default now(),
    unique (household_id, name, branch)
);

create table products (
    id            uuid primary key default gen_random_uuid(),
    household_id  uuid not null references households(id),
    name          text not null,          -- canonical name, e.g. 'Cornflakes'
    base_unit     text not null check (base_unit in ('kg','L','item')),
    default_pot_id uuid references pots(id),  -- seeds auto-routing later (v3)
    created_at    timestamptz not null default now(),
    unique (household_id, name)
);

-- Entity resolution: many printed names -> one product.
-- shop_id is optional because 'CORNFLKS 500G' may only mean cornflakes at one shop.
create table product_aliases (
    id            uuid primary key default gen_random_uuid(),
    household_id  uuid not null references households(id),
    shop_id       uuid references shops(id),
    raw_text      text not null,          -- exactly as printed, upper-cased
    product_id    uuid not null references products(id),
    created_at    timestamptz not null default now(),
    unique (household_id, shop_id, raw_text)
);


-- ---------------------------------------------------------------------
-- 4. RECEIPTS + LINES (the raw "shoebox")
-- ---------------------------------------------------------------------

create table receipts (
    id            uuid primary key default gen_random_uuid(),
    household_id  uuid not null references households(id),
    shop_id       uuid not null references shops(id),   -- shop is mandatory
    purchased_at  timestamptz not null,
    total_amount  numeric(12,2) not null check (total_amount >= 0),
    image_path    text,                   -- Supabase Storage path (v2)
    ocr_text      text,                   -- full raw OCR output (v2)
    created_by    uuid not null references auth.users(id),
    created_at    timestamptz not null default now()
);

create table receipt_items (
    id            uuid primary key default gen_random_uuid(),
    receipt_id    uuid not null references receipts(id),
    line_no       int  not null,
    raw_text      text not null,          -- as printed
    price_paid    numeric(12,2) not null, -- line total (can be negative for discounts)
    quantity      numeric(12,3),          -- 0.500 for 500 g; null if unknown yet
    unit          text check (unit in ('kg','L','item')),
    product_id    uuid references products(id),  -- NULL until mapped
    pot_id        uuid references pots(id),      -- which pot paid for this line (splits)
    unique (receipt_id, line_no)
);


-- ---------------------------------------------------------------------
-- 5. ENTRIES: the append-only money log
-- ---------------------------------------------------------------------

create table entries (
    id                 uuid primary key default gen_random_uuid(),
    household_id       uuid not null references households(id),
    pot_id             uuid not null references pots(id),
    entry_type         text not null check (entry_type in
                         ('opening','pour','spend','transfer','correction')),
    amount             numeric(12,2) not null check (amount <> 0),  -- + in, - out
    effective_date     date not null,
    receipt_id         uuid references receipts(id),   -- set for receipt spends
    reverses_entry_id  uuid references entries(id),    -- for corrections
    idempotency_key    text not null unique,           -- stops double-taps creating duplicates
    note               text,
    created_by         uuid not null references auth.users(id),
    created_at         timestamptz not null default now(),
    -- sign must match the type
    check (entry_type not in ('pour','opening') or amount > 0),
    check (entry_type <> 'spend' or amount < 0)
);

-- A split receipt = several 'spend' entries sharing one receipt_id.


-- ---------------------------------------------------------------------
-- 6. VIEWS: calculated, never stored
-- ---------------------------------------------------------------------

-- Live pot balances.
create view pot_balances
with (security_invoker = true)   -- respect the caller's RLS, not the owner's
as
select p.household_id,
       p.id   as pot_id,
       p.name as pot_name,
       coalesce(sum(e.amount), 0) as balance
from pots p
left join entries e on e.pot_id = p.id
where p.retired_at is null
group by p.household_id, p.id, p.name;

-- Weighted price per base unit, by product and shop.
-- SUM(paid)/SUM(qty), NOT AVG(price_per_kg).
create view product_prices_by_shop
with (security_invoker = true)
as
select r.household_id,
       pr.name  as product,
       pr.base_unit,
       s.name   as shop,
       count(*) as purchases,
       sum(ri.price_paid) / nullif(sum(ri.quantity), 0) as price_per_unit,
       max(r.purchased_at) as last_bought
from receipt_items ri
join receipts r  on r.id  = ri.receipt_id
join shops s     on s.id  = r.shop_id
join products pr on pr.id = ri.product_id
where ri.quantity is not null
  and ri.unit = pr.base_unit          -- only compare like with like
group by r.household_id, pr.name, pr.base_unit, s.name;


-- ---------------------------------------------------------------------
-- 7. SECURITY: Row Level Security ON for every table
-- ---------------------------------------------------------------------
-- With RLS on and NO policies yet, nobody can read or write anything.
-- That's the safe default. The "members of my household only" policies
-- come in migration 2.

alter table households        enable row level security;
alter table household_members enable row level security;
alter table pots              enable row level security;
alter table pot_settings      enable row level security;
alter table shops             enable row level security;
alter table products          enable row level security;
alter table product_aliases   enable row level security;
alter table receipts          enable row level security;
alter table receipt_items     enable row level security;
alter table entries           enable row level security;


-- ---------------------------------------------------------------------
-- 8. GRANTS: what logged-in users may even attempt
-- ---------------------------------------------------------------------
-- Auto-grant is OFF in this project, so we grant table by table.
-- Grants decide WHICH ACTIONS are allowed; RLS (migration 2) decides
-- WHICH ROWS. Both must say yes. The anon role (not logged in) gets nothing.

grant select                 on households, household_members to authenticated;
grant select, insert, update on pots, pot_settings             to authenticated;
grant select, insert, update on shops, products, product_aliases to authenticated;
grant select, insert, update on receipts, receipt_items         to authenticated;

-- Append-only log: no update, no delete. Corrections are new rows.
grant select, insert         on entries                        to authenticated;

grant select on pot_balances, product_prices_by_shop to authenticated;
