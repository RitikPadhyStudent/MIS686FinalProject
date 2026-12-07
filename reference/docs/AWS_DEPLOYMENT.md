# AWS deployment and dashboard checklist

Follow the professor's **AWS RDS (MySQL) Setup checklist** (Steps 1–6) and use the names it gives: `term-project-parameter-group`, `term-project-db`, master user `admin`, `term-project-security-group`. This page adds only what is specific to our project.

## 1. Choices to make while following the professor's checklist

- **Engine version: choose MySQL 8.0.x, with parameter group family `mysql8.0`.** The checklist allows either 8.0 or 8.4, as long as the family matches the engine. Our scripts were tested end to end on MySQL 8.0, so 8.0 is the safe choice. They should also run on 8.4, but that hasn't been tested.
- **Step 2:** `log_bin_trust_function_creators = 1` is required for our 2 functions, 3 procedures and 6 triggers. Make sure the group is attached in Step 3 under *Additional configuration*. If you skip it, the build stops with *Error 1419 … binary logging is enabled*.
- **Step 4:** the checklist opens port 3306 to `0.0.0.0/0` for the class project. That also lets QuickSight reach the database, so no extra rule is needed for the dashboard.
- **Passwords:** the `admin` password and the 4 passwords printed by `04_security.sql` are shared privately within the team only. Never put them in the report, slides, GitHub or screenshots (crop them out).

**Screenshots for the report:** the database status *Available*, the parameter group showing `log_bin_trust_function_creators = 1`, and the successful Workbench connection.

## 2. Build the database on RDS

Open the **AWS Term Project** connection from the checklist's Step 5 (Hostname = endpoint, Port 3306, Username `admin`). Then run, in this order:

| Order | File | Check |
| --- | --- | --- |
| 1 | `sql/00_build_all.sql` | Consistency checks all 0 |
| 2 | `sql/04_security.sql` | Copy the 4 generated passwords somewhere private |
| 3 | `sql/07_analytics.sql` | The verification checks at the end all show `matches = 1` |
| 4 | `sql/05_tests.sql` (optional, for evidence) | 35 passed, 0 failed |

Run 05 last, or on a separate copy. It adds TEST rows (the analytics views exclude them) and changes some statuses. To get a clean database back, rerun steps 1–3.

**Screenshots:** the Workbench connection to RDS; the schema tree showing tables, views and procedures; the test summary.

## 3. Amazon QuickSight dashboard

1. Open **QuickSight** in the **same region** as the database and sign up if needed. Standard edition is enough for a public RDS instance.
2. **Network access:** the checklist's inbound rule (`0.0.0.0/0` on port 3306) already lets QuickSight connect. If the team restricts that rule later, add the QuickSight IP range for your region instead (listed in the AWS QuickSight docs).
3. QuickSight → **Datasets → New dataset → MySQL** (or RDS):
   - Server = the `term-project-db` endpoint, Port = 3306, Database = `enviroflow`
   - Username = **`ef_dashboard`**, Password = the one printed by `04_security.sql`
   - This login is **read-only and can only see the `v_dash_*` views**. The brief requires this (a restricted account).
4. Add one dataset per view:

| View | Question | Suggested visual |
| --- | --- | --- |
| `v_dash_kpis` | Headline numbers | KPI tiles: 2025 surcharge vs 2024, overdue statements, on-time %, QA rejection % |
| `v_dash_client_annual` | Q1 surcharge by client and year | Clustered bar, client × year |
| `v_dash_pollutant_share` | Q2 BOD vs TSS by industry | 100% stacked bar |
| `v_dash_bod_trend` | Q3 BOD trend | Line chart, rolling 3-month BOD by month (filter to 3–4 facilities) |
| `v_dash_sampling_compliance` | Q4 sampling compliance | Table or horizontal bar of compliance % (2025) |
| `v_dash_lab_quality` | Q5 lab rejection rate | Bar chart |
| `v_dash_lab_turnaround` | Q6 lab speed | Table (avg, 90th percentile, max days) |
| `v_dash_statement_timeliness` | Q7 on-time statements | Bar by year and timeliness, plus a table of overdue items |
| `v_dash_rate_change_impact` | Q8 cost of rate increases | Bar chart of rate_change_cost_usd by client |

5. **Choose "Directly query your data", not SPICE.** The brief requires showing that a data change appears after a refresh. With direct query, QuickSight reads the database every time.
6. Publish the analysis as a dashboard. Give each visual a title that states the question, with units (USD, mg/L, %, days) and the year.

**Refresh demo (required by the brief):**
1. Show the overdue count and the Chula Vista Plant 2025 status (IN_REVIEW).
2. In Workbench (as admin), run:
   ```sql
   CALL sp_change_statement_status(24, 'APPROVED', 4);
   CALL sp_change_statement_status(24, 'ISSUED', 1);
   ```
3. Refresh the dashboard. **Statements overdue drops from 3 to 2** and Chula Vista moves to "Late".

**Screenshots:** the QuickSight data source (showing user ef_dashboard), each dashboard section, and before/after the refresh demo.

## 4. AWS users (optional, matches the sample report)

The sample report also created IAM users in the AWS console. If the class asks for it:
- IAM → User groups → `mis686-final-group`
- `mis686-database-admin`: RDS full access (plus CloudWatch read)
- `mis686-database-read`: RDS read-only

Those are AWS console users. Our database roles (`04_security.sql`) control what each person can do *inside* MySQL. Mention both in the report.

## 5. After grading

Delete `term-project-db` (and cancel QuickSight if you signed up) when the instructor says, so you aren't charged.

## Note on foreign keys and table order

The professor's notes describe two ways to avoid foreign-key errors while creating tables: turn off `FOREIGN_KEY_CHECKS`, or add foreign keys with `ALTER TABLE` afterward. **Our scripts don't need either.** `01_schema.sql` creates every parent table before its children (agency, parameter and client before facility; facility before lab_result, and so on), and the full build runs without errors. The seed data is loaded through the stored procedures in the right order, so foreign-key checks stay **on** the whole time and every row is validated. If a teammate ever gets *Error 1215/1824 (cannot add foreign key)*, it means a file was run out of order or only partly. Rerun `00_build_all.sql`.
