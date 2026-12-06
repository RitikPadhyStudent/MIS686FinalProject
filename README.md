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

## Reference Material

`reference/` holds the teammate-uploaded Enviro Flow Surcharge Compliance Database build (MySQL 8), organized by type:

| Folder | Contents |
| --- | --- |
| `reference/sql/` | `00_build_all.sql` (one-shot build) and `01`–`05` scripts: schema, objects, seed data, security, tests |
| `reference/scripts/` | `06_security_tests.sh` (role permission tests), `make_seed.py` (regenerates `../sql/03_seed_data.sql`), `make_eer.py` (renders the EER diagram via Graphviz) |
| `reference/design/` | `DESIGN.md`, `EER_diagram.png`, `EER_diagram.svg` |
| `reference/results/` | Test, security-grant and seed-consistency outputs |
| `reference/docs/` | Original project README |
