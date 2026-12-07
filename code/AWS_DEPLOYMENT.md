# AWS deployment and dashboard checklist

Follow the professor's **AWS RDS (MySQL) Setup checklist** (Steps 1–6) and use the names it gives: `term-project-parameter-group`, `term-project-db`, master user `admin`, `term-project-security-group`. This page adds only what is specific to our project.

## 1. Choices to make while following the professor's checklist

- **Engine version: choose MySQL 8.0.x, with parameter group family `mysql8.0`.** The checklist allows either 8.0 or 8.4, as long as the family matches the engine. Our scripts were tested end to end on MySQL 8.0, so 8.0 is the safe choice. They should also run on 8.4, but that hasn't been tested.
- **Step 2:** `log_bin_trust_function_creators = 1` is required for our 2 functions, 3 procedures and 6 triggers. Make sure the group is attached in Step 3 under *Additional configuration*. If you skip it, the build stops with *Error 1419 … binary logging is enabled*.
- **Step 4:** the checklist opens port 3306 to `0.0.0.0/0` for the class project. That also lets the Colab dashboard reach the database, so no extra rule is needed.
- **Passwords:** the `admin` password and the 4 passwords printed by `04_security.sql` are shared privately within the team only. Never put them in the report, slides, GitHub or screenshots (crop them out).

**Screenshots for the report:** the database status *Available*, the parameter group showing `log_bin_trust_function_creators = 1`, and the successful Workbench connection.

## 2. Build the database on RDS

Open the **AWS Term Project** connection from the checklist's Step 5 (Hostname = endpoint, Port 3306, Username `admin`). Then run, in this order:

| Order | File | Check |
| --- | --- | --- |
| 1 | `code/00_build_all.sql` | Consistency checks all 0 |
| 2 | `code/04_security.sql` | Copy the 4 generated passwords somewhere private |
| 3 | `code/07_analytics.sql` | The verification checks at the end all show `matches = 1` |
| 4 | `code/05_tests.sql` (optional, for evidence) | 35 passed, 0 failed |

Run 05 last, or on a separate copy. It adds TEST rows (the analytics views exclude them) and changes some statuses. To get a clean database back, rerun steps 1–3.

**Screenshots:** the Workbench connection to RDS; the schema tree showing tables, views and procedures; the test summary.

## 3. Dashboard (Google Colab)

The dashboard is the Colab notebook in `dashboard/Enviroflow_Dashboard.ipynb`. It connects as the read-only `ef_dashboard` user and reads the `v_dash_*` views.

1. Open the notebook in Colab.
2. Add three Colab Secrets: `DB_HOST` (RDS endpoint), `DB_USER` = `ef_dashboard`, `DB_PASSWORD` (printed by `04_security.sql`).
3. Run all cells. To show a refresh, change data in Workbench, then run the cells again.

**Screenshots:** each dashboard section, and before/after the refresh demo (see `evidence/`).

## 4. AWS users (optional, matches the sample report)

The sample report also created IAM users in the AWS console. If the class asks for it:
- IAM → User groups → `mis686-final-group`
- `mis686-database-admin`: RDS full access (plus CloudWatch read)
- `mis686-database-read`: RDS read-only

Those are AWS console users. Our database roles (`04_security.sql`) control what each person can do *inside* MySQL. Mention both in the report.

## 5. After grading

Delete `term-project-db` when the instructor says, so you aren't charged.

## Note on foreign keys and table order

The professor's notes describe two ways to avoid foreign-key errors while creating tables: turn off `FOREIGN_KEY_CHECKS`, or add foreign keys with `ALTER TABLE` afterward. **Our scripts don't need either.** `01_schema.sql` creates every parent table before its children (agency, parameter and client before facility; facility before lab_result, and so on), and the full build runs without errors. The seed data is loaded through the stored procedures in the right order, so foreign-key checks stay **on** the whole time and every row is validated. If a teammate ever gets *Error 1215/1824 (cannot add foreign key)*, it means a file was run out of order or only partly. Rerun `00_build_all.sql`.
