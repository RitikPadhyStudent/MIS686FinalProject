# Enviro Flow Surcharge Compliance Database - MIS 686 Final Team Project

Team: Ritik Padhy, Krish Shah, Sami Tsipena, Pal Patel
Course: MIS 686 Enterprise Database Management, San Diego State University, Fall 2026

A MySQL database that turns industrial clients' lab results and water bills into yearly sewer surcharge statements, with data-quality checks, engineer approval, revisions and a full audit trail. All data is synthetic.

## Environment

| Item | Value |
| --- | --- |
| DBMS | MySQL 8.4 on AWS RDS (tested on MySQL 8.4.11 on RDS and MySQL 8.0 locally) |
| Client | MySQL Workbench 8.x |
| Dashboard | Python in Google Colab (class template): pandas, plotly, pymysql |
| RDS setting needed | Parameter group with `log_bin_trust_function_creators = 1` (needed for the functions, procedures and triggers) |

## Folder layout

| Folder | Contents |
| --- | --- |
| `code/` | SQL scripts in run order, `06_security_tests.sh` (optional login tests), `make_seed.py` (made the seed data), `AWS_DEPLOYMENT.md` |
| `dashboard/` | `Enviroflow_Dashboard.ipynb` (Colab notebook), `dashboard.html` (exported dashboard), `.env.example` |
| `design/` | EER diagram, data dictionary, business-rule matrix |
| `evidence/` | Screenshots from AWS (build, security, analytics, tests, EXPLAIN, dashboard before and after refresh) and text outputs in `results/` |
| `presentation/` | Slides for the client review |
| `report/` | Final report |

## Setup, in order

1. **Create the database on AWS RDS** following the class checklist (MySQL, Free tier, public access, inbound rule on port 3306, custom parameter group attached). Details: `code/AWS_DEPLOYMENT.md`.
2. **Connect with MySQL Workbench** as `admin` to the RDS endpoint.
3. **Run the scripts in `code/` in this order:**

| Order | File | What it does | Check |
| --- | --- | --- | --- |
| 1 | `00_build_all.sql` | Tables, constraints, index, functions, procedures, triggers, view and synthetic data (same as 01 + 02 + 03) | All steps green; consistency checks all 0 |
| 2 | `04_security.sql` | 4 roles and 4 users (analyst, engineer, admin, read-only dashboard) | Copy the 4 generated passwords privately. They show only once |
| 3 | `07_analytics.sql` | 9 dashboard views (`v_dash_*`) for the 8 questions + headline numbers, read access for the dashboard user | Verification checks all show `matches = 1` |
| 4 | `05_tests.sql` (run last) | 35 business-rule tests, rollback demo, EXPLAIN with and without the index | 35 passed, 0 failed |

`05_tests.sql` adds TEST rows and changes some statuses. The analytics views leave TEST rows out. To get a clean database again, rerun steps 1 to 3 (this also makes new passwords).

## Connection settings

No passwords are stored in any file. MySQL generates them in `04_security.sql`.

- In **Colab**, add these as Secrets (key icon on the left) and turn on notebook access:
  `DB_HOST` = RDS endpoint, `DB_USER` = `ef_dashboard`, `DB_PASSWORD` = the dashboard password from `04_security.sql`.
- Outside Colab, set the same names as environment variables. See `dashboard/.env.example`.

## How to start the dashboard

1. Open `dashboard/Enviroflow_Dashboard.ipynb` in Google Colab (File > Upload notebook).
2. Add the 3 Secrets above.
3. Runtime > Run all. The last cell shows the dashboard and saves `dashboard.html`.

The notebook connects as `ef_dashboard`, which can only read the `v_dash_*` views and `v_statement_readiness`. It cannot read base tables or change any data.

**Refresh demo:** note "Statements past due" (3 on a fresh build), then in Workbench as admin run:

```sql
USE enviroflow;
CALL sp_change_statement_status(24, 'APPROVED', 4);
CALL sp_change_statement_status(24, 'ISSUED', 1);
```

Run the notebook again: statements past due drops from 3 to 2. Screenshots: `evidence/05_dashboard_before_refresh.png` and `evidence/07_dashboard_after_refresh.png`. The `dashboard.html` in this folder was exported after the refresh.

## Analytical questions (code/07_analytics.sql)

| View | Question |
| --- | --- |
| `v_dash_kpis` | Headline numbers: surcharge by year, overdue statements, on-time %, lab rejection % |
| `v_dash_client_annual` | Q1 Surcharge by client and year, with year-over-year change |
| `v_dash_pollutant_share` | Q2 BOD vs TSS share of the surcharge by industry |
| `v_dash_bod_trend` | Q3 Rolling 3-month BOD by facility |
| `v_dash_sampling_compliance` | Q4 Sampling compliance by facility (months with zero samples included) |
| `v_dash_lab_quality` | Q5 Rejected lab results by lab and reason |
| `v_dash_lab_turnaround` | Q6 Lab turnaround time (average, 90th percentile, max) |
| `v_dash_statement_timeliness` | Q7 Statements issued on time, late or overdue |
| `v_dash_rate_change_impact` | Q8 Cost of the 2025 rate increases per client |

## Known issues and limits

- One sampling point and one permit per facility.
- Agency rate changes are assumed to start on the 1st of a month.
- The build (admin) login may act for any employee. Named staff logins can only act as their own employee record.
- The dashboard is a static HTML export. It shows new data after the notebook is run again.
- Colab's dark theme makes some table rows hard to read inside the notebook. The exported `dashboard.html` displays normally.
- Rerunning `04_security.sql` creates new passwords, so the Colab Secret must be updated.
- Delete the RDS instance when the course ends to avoid charges.
