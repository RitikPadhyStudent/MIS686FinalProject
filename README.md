# MIS686 Final Project — Team ##

## Project Structure

```
.
├── README.md
├── report/
│   └── Final_Report.pdf
├── design/
│   ├── EER_diagram.png
│   ├── data_dictionary.xlsx
│   └── business_rule_matrix.xlsx
├── code/
│   ├── Team##_Project.ipynb        (from shared Colab)
│   │   — or —
│   └── your own .sql / .py files, numbered in execution order
│       (e.g. 01_create_schema.sql, 02_load_data.sql, 03_queries.sql)
├── dashboard/
│   ├── dashboard.html              (final export)
│   │   — or —
│   └── dashboard source + .env.example (no real passwords)
├── evidence/                       (screenshots, outputs)
└── presentation/
```

## Team Members

- 

## How to Run

1. Run the files in `code/` in numbered order (or open the notebook in Colab).
2. For the dashboard: copy `dashboard/.env.example` to `dashboard/.env` and fill in your credentials.

## Code

`code/` holds the SQL scripts, numbered in execution order: `00_build_all.sql` (one-shot build of `01`–`03`), `01_schema.sql`, `02_objects.sql`, `03_seed_data.sql`, `04_security.sql`, `05_tests.sql`, and `07_analytics.sql` (analytical views Q1–Q8 that feed the dashboard).

## Dashboard

`dashboard/Enviroflow_Dashboard.ipynb` connects to the `enviroflow` database as the read-only `ef_dashboard` user, charts the Q1–Q8 views from `code/07_analytics.sql`, and builds the HTML dashboard. Credentials come from Colab Secrets or environment variables (`DB_HOST`, `DB_USER`, `DB_PASSWORD`). See `dashboard/.env.example`.

## Reference Material

`reference/` holds supporting material from the teammate-uploaded Enviro Flow Surcharge Compliance Database build (MySQL 8):

| Folder | Contents |
| --- | --- |
| `reference/scripts/` | `06_security_tests.sh` (role permission tests), `make_seed.py` (generates `03_seed_data.sql`), `make_eer.py` (renders the EER diagram via Graphviz) |
| `reference/design/` | `DESIGN.md`, `EER_diagram.png`, `EER_diagram.svg` |
| `reference/results/` | Test, security-grant and seed-consistency outputs |
| `reference/docs/` | Original project README |
