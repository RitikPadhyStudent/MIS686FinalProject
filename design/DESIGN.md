# Design

The design uses 13 MySQL 8.0 tables, organized around three connected processes:

1. **Setup (P1):** agencies, rates, clients, facilities
2. **Data intake (P2):** lab results and monthly water use
3. **Statements (P3):** build, review, approve, issue, revise

![EER diagram](../design/EER_diagram.png)

**Reading the diagram.** Crow's-foot ends show cardinality and optionality: `||` one and only one, `o|` zero or one, `|<` one or many, `o<` zero or many. `LAB_RESULT` and `STATEMENT_LINE` are associative entities. `ENGINEER` is a disjoint, partial subtype of `EMPLOYEE`: only engineers hold a PE license, and only engineers approve statements. `STATEMENT` has a self-relationship for revisions.

## Relational schema

| Table | Primary key | Foreign keys | Other key constraints |
| --- | --- | --- | --- |
| agency | agency_id | — | UNIQUE agency_name; CHECK due_days 1–365 |
| parameter | parameter_id | — | UNIQUE parameter_code; CHECK max_hold_hours > 0 |
| surcharge_rate | rate_id | agency_id, parameter_id | UNIQUE (agency, parameter, effective_from); CHECK starts on the 1st; CHECK dates and values |
| client | client_id | — | UNIQUE client_name |
| facility | facility_id | client_id, agency_id | UNIQUE permit_number; UNIQUE (client, facility_name); CHECK samples_per_month 1–31; CHECK status |
| employee | employee_id | — | UNIQUE email; UNIQUE db_username; UNIQUE (employee_id, job_role); CHECK job_role |
| engineer (subtype) | employee_id | (employee_id, job_role) → employee | CHECK job_role = 'ENGINEER'; UNIQUE pe_license_no |
| lab | lab_id | — | UNIQUE lab_name, cert_number |
| lab_result | result_id | lab_id, facility_id, parameter_id, entered_by → employee | UNIQUE (lab, report no, version, facility, parameter, collected_at); CHECK collected ≤ analyzed ≤ received; CHECK value ≥ 0; CHECK qa_status |
| monthly_flow | flow_id | facility_id, entered_by → employee | UNIQUE (facility, month); CHECK 1st of month; CHECK 0 ≤ deduct ≤ supply |
| statement | statement_id | facility_id, revises_statement_id → statement, prepared_by → employee, approved_by → engineer | UNIQUE (facility, year, revision); UNIQUE (facility, year, open_flag); UNIQUE (facility, year, issued_flag); CHECK status, revision chain, preparer ≠ approver |
| statement_line | line_id | statement_id (CASCADE), parameter_id, rate_id | UNIQUE (statement, month, parameter); CHECK values ≥ 0 |
| statement_status_history | history_id | statement_id, changed_by → employee | — |

**Delete and update behavior.** Every foreign key is `RESTRICT`. Deleting a client, facility, lab, rate or employee would erase compliance and billing history, so records are retired with a status column instead. The only exception is `statement_line → statement` (`ON DELETE CASCADE`): lines are part of their statement, and triggers block deleting the lines of a statement that is no longer a draft.

**Additional index.** `ix_result_fac_param_date` on `lab_result (facility_id, parameter_id, collected_at)` serves the monthly lookups in statement generation, the readiness view and the analytics. With the index, `EXPLAIN` shows a range read of about 2 rows. Without it, about 635.

## Data dictionary (key attributes)

| Table.Attribute | Type | Null? | Constraint | Meaning |
| --- | --- | --- | --- | --- |
| agency.due_days | INT | No | CHECK 1–365 | Days after year end that the statement is due |
| parameter.max_hold_hours | INT | No | CHECK > 0 | Longest allowed time from collection to analysis (BOD 48, TSS 168) |
| surcharge_rate.effective_from / effective_to | DATE | No / Yes | Starts on the 1st; no overlaps (trigger) | Period the rate applies; NULL end = current |
| surcharge_rate.rate_per_lb | DECIMAL(8,4) | No | CHECK > 0 | USD per pound above the threshold |
| surcharge_rate.threshold_mg_l | DECIMAL(8,2) | No | CHECK ≥ 0 | Concentration allowed before charges start |
| facility.permit_expires | DATE | No | — | Samples collected after this date are refused |
| facility.samples_per_month | INT | No | CHECK 1–31 | Required samples per parameter |
| employee.db_username | VARCHAR(32) | Yes | UNIQUE | MySQL login linked to this employee |
| engineer.pe_license_expires | DATE | No | Subtype row only for engineers | Approvals are refused after this date |
| lab.cert_expires | DATE | No | — | Results analyzed after this date are rejected |
| lab_result.report_version | INT | No | CHECK ≥ 1 | 1 = original report; each amendment adds 1 |
| lab_result.result_mg_l | DECIMAL(10,2) | Yes | CHECK ≥ 0 | NULL = not detected (counted as 0) |
| lab_result.qa_status | VARCHAR(20) | No | 4 values | ACCEPTED, REJECTED_HOLD_TIME, REJECTED_CERT, SUPERSEDED |
| monthly_flow.supply_hcf / deduct_hcf | DECIMAL(10,2) | No | 0 ≤ deduct ≤ supply | Water bought, and water that never reaches the sewer (1 HCF = 748 gal) |
| statement.status | VARCHAR(12) | No | 5 values; transitions by trigger | DRAFT, IN_REVIEW, APPROVED, ISSUED, SUPERSEDED |
| statement.open_flag / issued_flag | TINYINT (generated) | Yes | In UNIQUE keys | At most one working copy and one issued copy per facility and year |
| statement_line.rate_snapshot / threshold_snapshot | DECIMAL | No | Never updated | Rate used at generation; later rate changes don't affect it |
| statement_line.line_amount | DECIMAL(12,2) | No | CHECK ≥ 0 | Result of `fn_surcharge_amount` for one month and parameter |

## Statement lifecycle

```
DRAFT ──submit──▶ IN_REVIEW ──PE approves──▶ APPROVED ──sent──▶ ISSUED ──revision issued──▶ SUPERSEDED
  ▲                   │
  └──returned─────────┘
```

Any other status change is rejected by a trigger. Every change is logged with who made it and when. `ISSUED` and `SUPERSEDED` rows are read-only. A correction is a new revision, and issuing it supersedes the original in the same transaction.

## Design decisions

| ID | Decision | Alternative | Chosen approach | Tradeoff |
| --- | --- | --- | --- | --- |
| D-1 | Storing rates | One current rate, read when a statement is shown | Rate history plus a rate snapshot on each line | Issued statements never change. Costs deliberate redundancy and an overlap trigger |
| D-2 | Amended lab reports | UPDATE values in place | New rows with report_version + 1; old rows marked SUPERSEDED | Full history. Queries must filter on qa_status = 'ACCEPTED' |
| D-3 | Mid-year rate changes | Prorate by days | Rates start on the 1st; each month is charged at its own rate | Simple and exact. Assumes rate changes fall on month boundaries |
| D-4 | Permit and sampling point | Separate PERMIT and MONITORING_POINT tables | Stored on FACILITY; one sampling point per facility | Fewer tables and joins. Multiple connections are out of scope |
| D-5 | One active statement | Check inside procedures only | Generated columns in UNIQUE keys | Holds on every write path. Relies on MySQL allowing multiple NULLs in a UNIQUE index |
| D-6 | Engineer data | Nullable license column on EMPLOYEE | ENGINEER subtype with a composite FK on (employee_id, job_role) | No NULL columns, and approvers are guaranteed to be engineers. Costs one join |

## Business-rule matrix

| Rule | Statement | Enforcement | Test |
| --- | --- | --- | --- |
| BR-01 | Facilities are deactivated, never deleted | FK RESTRICT + status | T-01 |
| BR-02 | Only engineers have a PE license record | Subtype FK + CHECK | T-02 |
| BR-03 | One flow row per facility-month; 0 ≤ deduct ≤ supply | UNIQUE + CHECK | T-03 |
| BR-04 | The same result cannot be loaded twice | sp_add_lab_result + UNIQUE | T-04 |
| BR-05 | Amendments supersede older versions, in order | sp_add_lab_result | T-05a/b |
| BR-06 | Lab certification valid on the analysis date | sp_add_lab_result | T-06 |
| BR-07 | Holding time not exceeded | sp_add_lab_result | T-07a/b (boundary) |
| BR-08 | Collected ≤ analyzed ≤ received | CHECK + sp_add_lab_result | T-08 |
| BR-09 | Facility active and permit valid on the collection date | sp_add_lab_result | T-09 |
| BR-10 | Non-detects count as zero | sp_generate_statement | T-10 |
| BR-11 | Statements only for completed years | sp_generate_statement | T-11 |
| BR-12 | 12 months of flow required | sp_generate_statement | T-12 |
| BR-13 | One rate per month; no overlaps | Trigger + procedure check | T-13 |
| BR-14 | Surcharge formula | fn_surcharge_amount | T-14 (hand calc) |
| BR-15 | Each month charged at its own rate | CHECK + one line per month | T-15 (hand calc) |
| BR-16 | Lines keep the rate used | Snapshot columns | T-16 |
| BR-17 | ≥ 90% of required samples before review | Procedures | T-17 |
| BR-18 | Only an engineer with a current license approves | FK to engineer + procedure | T-18a/b |
| BR-19 | Preparer cannot approve | CHECK + procedure | T-19 |
| BR-20 | Allowed transitions only; each logged | Triggers | T-20a/b |
| BR-21 | Issued is read-only; corrections are revisions | Triggers + procedures + UNIQUE flags | T-21a–c, T-22a–d (rollback) |
| BR-22 | Due date and overdue flag | Procedure + view | T-23 |
| — | Repeated actions are safe | Procedure design | T-24a/b |
