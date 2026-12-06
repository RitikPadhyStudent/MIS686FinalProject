# Enviro Flow Surcharge Compliance Database

A MySQL 8 database that turns industrial clients' lab results and water bills into annual **sewer surcharge statements**, with data-quality checks, engineer approval, revisions and a full audit trail.

Built for MIS 686 (Enterprise Database Management) at San Diego State University. The organization is Enviro Flow, an environmental and civil engineering consulting firm. **All data is synthetic** and every client, permit and rate is fictional.

![EER diagram](design/EER_diagram.png)

## The problem

Sanitation agencies charge industrial users (breweries, food processors, dairies, laundries) a surcharge when their wastewater is stronger than household sewage. Enviro Flow calculates the charge for its clients once a year:

```
charge per month = flow (million gallons) × 8.34 × (avg concentration − threshold) × rate per lb
```

Doing this by hand goes wrong in predictable ways, and the database is built to stop each one:

| Challenge | What the database does |
| --- | --- |
| Lab results analyzed too late, or by a lab whose certification lapsed | Rejects them automatically (holding-time and certification checks) |
| Labs send corrected reports | Loads them as a new version; the old value is marked superseded, never deleted |
| Agencies change rates mid-year | Keeps a rate history and copies the rate onto every statement line |
| Someone edits a statement after it was sent | Issued statements are read-only; corrections create a numbered revision |
| Missing samples or water bills found too late | A readiness view flags incomplete data and overdue statements |

## What's inside

- **13 tables**: 10 entities, 2 associative entities, and an `ENGINEER` subtype of `EMPLOYEE` (only licensed engineers can approve).
- **3 stored procedures**: add a lab result, generate a statement (one transaction), and move a statement through review, approval and issue.
- **2 functions**: the surcharge formula, and a check that a login only acts as its own employee.
- **6 triggers**: valid status transitions, read-only issued statements, no overlapping rates, and an audit trail.
- **1 view**: data readiness and overdue status per facility and year.
- **1 extra index**, justified with `EXPLAIN` (about 2 rows read instead of about 635).
- **4 roles** (analyst, engineer, admin, read-only dashboard). Staff can change data only through procedures.
- **52 automated tests** (35 business-rule tests + 17 permission tests), including boundary cases, hand-calculated totals and a rollback demonstration.

Every custom error names the business rule it enforces, for example `BR-17: BOD has 12 accepted samples; 22 required (90%)`.

## Quick start

Requirements: MySQL Server 8.0 and MySQL Workbench (or the `mysql` client).

**MySQL Workbench**

1. Connect as an admin user (for example `root`).
2. **File > Open SQL Script**, choose `sql/00_build_all.sql`, then **Execute All**.
3. Run `sql/04_security.sql`. It creates the roles and users and shows each generated password **once**.
4. Run `sql/05_tests.sql`. The second-to-last result tab is the PASS/FAIL report.

**Command line**

```bash
mysql -u root -p < sql/00_build_all.sql
mysql -u root -p < sql/04_security.sql
mysql -u root -p -t < sql/05_tests.sql
```

Permission tests (passwords come from environment variables, never from files):

```bash
cp .env.example .env        # fill in the passwords printed by 04_security.sql
set -a; source .env; set +a
bash scripts/06_security_tests.sh
```

## Try it

```sql
USE enviroflow;

-- Which statements need attention?
SELECT facility_name, statement_year, completeness_pct, statement_status, is_overdue
  FROM v_statement_readiness ORDER BY statement_year, facility_name;

-- An engineer approves a statement and an analyst issues it
CALL sp_change_statement_status(24, 'APPROVED', 4);
CALL sp_change_statement_status(24, 'ISSUED', 1);
SELECT * FROM statement_status_history WHERE statement_id = 24;

-- The database refuses rule violations
UPDATE statement SET total_amount = 0 WHERE statement_id = 24;   -- BR-21: issued is read-only
CALL sp_change_statement_status(22, 'IN_REVIEW', 2);            -- BR-17: too few samples
```

## Repository layout

| Path | Contents |
| --- | --- |
| `sql/00_build_all.sql` | One-click build (01 + 02 + 03) |
| `sql/01_schema.sql` | Tables, keys, constraints, index |
| `sql/02_objects.sql` | Functions, procedures, triggers, view |
| `sql/03_seed_data.sql` | Synthetic data, Jan 2024 to Dec 2025, loaded through the procedures |
| `sql/04_security.sql` | Roles, users, privileges |
| `sql/05_tests.sql` | Business-rule tests, rollback demo, EXPLAIN |
| `scripts/make_seed.py` | Regenerates the seed data (deterministic) |
| `scripts/06_security_tests.sh` | Permitted and denied actions per role |
| `design/` | EER diagram and the script that draws it |
| `docs/DESIGN.md` | Schema, data dictionary, design decisions, business-rule matrix |
| `evidence/` | Captured test output |
| `dashboard/` | Analytics dashboard (in progress) |

## Design highlights

- **History is never overwritten.** Rates are effective-dated and snapshotted onto each statement line, amended lab results supersede old ones instead of replacing them, and every status change is logged.
- **Rules are enforced in the database, not just the app.** Declarative constraints come first. Triggers cover rules that must hold on every write path. Procedures hold multi-step workflows inside transactions.
- **Defensive and repeatable.** Every procedure validates inputs and locks rows before writing, and rolls back completely on error. Repeating an action (rebuilding a draft, issuing twice) is safe.
- **Ready for real data.** Results are stored one row per sample and parameter, so new pollutants need no schema change.

See [docs/DESIGN.md](docs/DESIGN.md) for the full design.

## Known limitations

- One sampling point and one permit per facility.
- Agency rate changes are assumed to start on the 1st of a month.
- A login not linked to an employee (the DBA/build account) may act for any employee. It already owns the database.

## Team

MIS 686 Final Team Project, Fall 2026, San Diego State University.
