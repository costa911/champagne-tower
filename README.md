# 🥂 Champagne Tower

A shared household budgeting app that fills savings pots by priority,
like pouring champagne into a tower of glasses.

## How it works

- Income is poured top-down through five bands:
  **Must → Dated → Should → Lifestyle → Wish**.
- Each glass (pot) has a size (monthly need), a floor (guaranteed splash)
  and a cap (full glass). Leftovers flow into an overflow pot.
- When income runs short, the bottom glasses go short first.
- Balances are calculated from an append-only log of entries, never typed.

## Status

🚧 Early development (v1).

## Stack

| Layer | Tech |
|---|---|
| Front end | HTML, CSS, JavaScript (no build step), PWA |
| Hosting | GitHub Pages |
| Database, logins, storage | Supabase (Postgres, Auth, Row Level Security) |
| Receipt reading (v2) | Tesseract.js |
| Automation | GitHub Actions |
| Analytics (later) | DuckDB, dbt Core, Evidence |

## Roadmap

- **v1:** shared login, pots with live balances, manual expenses, payday pour
- **v2:** receipt photos and text extraction
- **v3:** auto-routing receipts to pots
- **v4:** item-level price tracking per shop

## Privacy

This public repo is the community edition: an example household with
synthetic data only. Real household data is never committed.

## Disclaimer

Use at your own risk. This is a personal project, not financial advice.

## Licence

MIT. See [LICENSE](LICENSE).
