-- =====================================================================
-- 07_analytics.sql : 8 analytical questions + dashboard views
-- Run after 01-04 (05 is optional; TEST data is excluded below).
--
-- Each question is one view (v_dash_*). The dashboard reads only these
-- views through the read-only ef_dashboard login.
--
-- Common definitions
--   "Current statement" = the newest revision of a facility-year that is not
--   SUPERSEDED (it may still be DRAFT or IN_REVIEW).
--   Concentration averages count non-detects as 0, like the statements do.
--   Rows from the test script (client 'TEST Client') are excluded.
--   All data is synthetic: patterns show how the analysis works, not facts
--   about real clients.
-- =====================================================================
USE enviroflow;

-- Shared building block: the current statement for each facility-year
CREATE OR REPLACE VIEW v_current_statement AS
SELECT s.*
  FROM statement s
 WHERE s.status <> 'SUPERSEDED'
   AND s.revision_no = (SELECT MAX(s2.revision_no) FROM statement s2
                         WHERE s2.facility_id = s.facility_id
                           AND s2.statement_year = s.statement_year
                           AND s2.status <> 'SUPERSEDED');


-- ---------------------------------------------------------------------
-- Q1. What does each client pay in surcharges per year, and how did it
--     change from 2024 to 2025?
-- Stakeholder: principal / account managers. Decision: which clients need a
--   cost-reduction conversation (pretreatment, process changes).
-- Measure: sum of current statement totals over the client's facilities;
--   YoY % = (this year - last year) / last year. Facility-years with no
--   statement count as 0 and are flagged in the missing column.
-- SQL: CTE + LEFT JOIN from every facility-year + LAG() window.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_dash_client_annual AS
WITH facility_years AS (          -- facility-years that owe a statement:
    SELECT facility_id, YEAR(flow_month) AS statement_year      -- 11+ months of data
      FROM monthly_flow                                         -- (a facility that closed
     GROUP BY facility_id, YEAR(flow_month)                     -- mid-year owes none)
    HAVING COUNT(*) >= 11
),
by_client AS (
    SELECT c.client_name, c.industry, fy.statement_year,
           SUM(COALESCE(cs.total_amount, 0))  AS surcharge_usd,
           SUM(cs.statement_id IS NULL)        AS facilities_missing_statement
      FROM facility_years fy
      JOIN facility f ON f.facility_id = fy.facility_id
      JOIN client c   ON c.client_id   = f.client_id
      LEFT JOIN v_current_statement cs
             ON cs.facility_id = fy.facility_id AND cs.statement_year = fy.statement_year
     WHERE c.client_name <> 'TEST Client'
     GROUP BY c.client_name, c.industry, fy.statement_year
)
SELECT client_name, industry, statement_year, surcharge_usd, facilities_missing_statement,
       LAG(surcharge_usd) OVER (PARTITION BY client_name ORDER BY statement_year) AS prior_year_usd,
       ROUND(100 * (surcharge_usd - LAG(surcharge_usd) OVER (PARTITION BY client_name ORDER BY statement_year))
             / NULLIF(LAG(surcharge_usd) OVER (PARTITION BY client_name ORDER BY statement_year), 0), 1) AS yoy_change_pct
  FROM by_client;


-- ---------------------------------------------------------------------
-- Q2. Which pollutant (BOD or TSS) drives the surcharge in each industry?
-- Stakeholder: project engineers. Decision: which treatment to recommend
--   (BOD = organic load, e.g. biological pretreatment; TSS = solids,
--   e.g. screening or settling).
-- Measure: share of current-statement line amounts by parameter, per
--   industry and year.
-- SQL: joins + conditional aggregation (pivot).
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_dash_pollutant_share AS
SELECT c.industry,
       cs.statement_year,
       ROUND(SUM(CASE WHEN p.parameter_code = 'BOD' THEN l.line_amount ELSE 0 END), 2) AS bod_usd,
       ROUND(SUM(CASE WHEN p.parameter_code = 'TSS' THEN l.line_amount ELSE 0 END), 2) AS tss_usd,
       ROUND(100 * SUM(CASE WHEN p.parameter_code = 'BOD' THEN l.line_amount ELSE 0 END)
             / NULLIF(SUM(l.line_amount), 0), 1)                                        AS bod_share_pct
  FROM v_current_statement cs
  JOIN statement_line l ON l.statement_id = cs.statement_id
  JOIN parameter p      ON p.parameter_id = l.parameter_id
  JOIN facility f       ON f.facility_id  = cs.facility_id
  JOIN client c         ON c.client_id    = f.client_id
 WHERE c.client_name <> 'TEST Client'
 GROUP BY c.industry, cs.statement_year;


-- ---------------------------------------------------------------------
-- Q3. Which facilities' BOD strength is trending up?
-- Stakeholder: project engineers. Decision: which clients to warn before
--   next year's statement grows.
-- Measure: monthly average accepted BOD (mg/L); 3-month rolling average =
--   mean of that month and the 2 before it. Trend = rolling average in
--   Dec 2025 vs Dec 2024.
-- SQL: aggregation CTE + AVG() OVER (ROWS 2 PRECEDING) window.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_dash_bod_trend AS
WITH monthly AS (
    SELECT r.facility_id,
           DATE_FORMAT(r.collected_at, '%Y-%m-01') AS month_start,
           AVG(COALESCE(r.result_mg_l, 0))        AS avg_bod_mg_l
      FROM lab_result r
      JOIN parameter p ON p.parameter_id = r.parameter_id
     WHERE p.parameter_code = 'BOD' AND r.qa_status = 'ACCEPTED'
     GROUP BY r.facility_id, DATE_FORMAT(r.collected_at, '%Y-%m-01')
)
SELECT f.facility_name,
       c.client_name,
       CAST(m.month_start AS DATE) AS month_start,
       ROUND(m.avg_bod_mg_l, 1)    AS avg_bod_mg_l,
       ROUND(AVG(m.avg_bod_mg_l) OVER (PARTITION BY m.facility_id ORDER BY m.month_start
                                       ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 1) AS rolling_3m_bod_mg_l
  FROM monthly m
  JOIN facility f ON f.facility_id = m.facility_id
  JOIN client c   ON c.client_id   = f.client_id
 WHERE c.client_name <> 'TEST Client';


-- ---------------------------------------------------------------------
-- Q4. Are facilities collecting the samples their permit requires?
-- Stakeholder: compliance analysts. Decision: which clients to call this
--   month so a statement is not blocked at year end (BR-17).
-- Measure: a facility-month is compliant when BOTH parameters have at least
--   samples_per_month ACCEPTED results. Compliance % = compliant months /
--   months the facility was active. Months with zero samples count as
--   non-compliant (they are not dropped).
-- SQL: recursive calendar CTE x facilities, LEFT JOIN to results, COALESCE.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_dash_sampling_compliance AS
WITH RECURSIVE calendar AS (
    SELECT DATE('2024-01-01') AS month_start
    UNION ALL
    SELECT month_start + INTERVAL 1 MONTH FROM calendar WHERE month_start < '2025-12-01'
),
facility_months AS (
    SELECT f.facility_id, f.samples_per_month, cal.month_start
      FROM facility f
     CROSS JOIN calendar cal
     WHERE cal.month_start <= f.permit_expires
),
counts AS (
    SELECT r.facility_id, p.parameter_code,
           DATE_FORMAT(r.collected_at, '%Y-%m-01') AS month_start,
           COUNT(*) AS accepted
      FROM lab_result r
      JOIN parameter p ON p.parameter_id = r.parameter_id
     WHERE r.qa_status = 'ACCEPTED'
     GROUP BY r.facility_id, p.parameter_code, DATE_FORMAT(r.collected_at, '%Y-%m-01')
),
monthly AS (
    SELECT fm.facility_id, fm.month_start, fm.samples_per_month,
           COALESCE(b.accepted, 0) AS bod_accepted,
           COALESCE(t.accepted, 0) AS tss_accepted
      FROM facility_months fm
      LEFT JOIN counts b ON b.facility_id = fm.facility_id AND b.parameter_code = 'BOD'
                        AND b.month_start = fm.month_start
      LEFT JOIN counts t ON t.facility_id = fm.facility_id AND t.parameter_code = 'TSS'
                        AND t.month_start = fm.month_start
)
SELECT f.facility_name, c.client_name,
       YEAR(m.month_start) AS statement_year,
       COUNT(*)                                                             AS months_active,
       SUM(m.bod_accepted >= m.samples_per_month AND m.tss_accepted >= m.samples_per_month) AS months_compliant,
       ROUND(100 * SUM(m.bod_accepted >= m.samples_per_month AND m.tss_accepted >= m.samples_per_month)
             / COUNT(*), 1)                                                 AS compliance_pct
  FROM monthly m
  JOIN facility f ON f.facility_id = m.facility_id
  JOIN client c   ON c.client_id   = f.client_id
 WHERE c.client_name <> 'TEST Client'
 GROUP BY f.facility_name, c.client_name, YEAR(m.month_start);


-- ---------------------------------------------------------------------
-- Q5. Which labs produce results we cannot use, and why?
-- Stakeholder: principal. Decision: which labs to recommend to clients.
-- Measure: share of a lab's original results (version 1) rejected for
--   holding time or certification. Superseded rows are excluded so an
--   amendment is not counted twice.
-- SQL: join + conditional aggregation.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_dash_lab_quality AS
SELECT l.lab_name,
       COUNT(*)                                    AS results,
       SUM(r.qa_status = 'ACCEPTED')               AS accepted,
       SUM(r.qa_status = 'REJECTED_HOLD_TIME')     AS rejected_hold_time,
       SUM(r.qa_status = 'REJECTED_CERT')          AS rejected_cert,
       ROUND(100 * SUM(r.qa_status LIKE 'REJECTED%') / COUNT(*), 2) AS rejection_pct
  FROM lab_result r
  JOIN lab l       ON l.lab_id = r.lab_id
  JOIN facility f  ON f.facility_id = r.facility_id
  JOIN client c    ON c.client_id = f.client_id
 WHERE r.qa_status <> 'SUPERSEDED'
   AND c.client_name <> 'TEST Client'
 GROUP BY l.lab_name;


-- ---------------------------------------------------------------------
-- Q6. How fast does each lab return results?
-- Stakeholder: compliance analysts. Decision: which labs delay month-end
--   data and need a reminder.
-- Measure: days from sample collection to report received (original
--   reports only); average, 90th percentile and max per lab; ranked fastest
--   first.
-- SQL: CTE with PERCENT_RANK() window, then aggregation + RANK().
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_dash_lab_turnaround AS
WITH tat AS (
    SELECT r.lab_id,
           DATEDIFF(r.received_date, DATE(r.collected_at)) AS days_to_report,
           PERCENT_RANK() OVER (PARTITION BY r.lab_id
                                ORDER BY DATEDIFF(r.received_date, DATE(r.collected_at))) AS pr
      FROM lab_result r
      JOIN facility f ON f.facility_id = r.facility_id
      JOIN client c   ON c.client_id   = f.client_id
     WHERE r.report_version = 1 AND c.client_name <> 'TEST Client'
)
SELECT l.lab_name,
       COUNT(*)                                  AS results,
       ROUND(AVG(t.days_to_report), 1)           AS avg_days,
       MIN(CASE WHEN t.pr >= 0.9 THEN t.days_to_report END) AS p90_days,
       MAX(t.days_to_report)                     AS max_days,
       RANK() OVER (ORDER BY AVG(t.days_to_report)) AS speed_rank
  FROM tat t
  JOIN lab l ON l.lab_id = t.lab_id
 GROUP BY l.lab_name;


-- ---------------------------------------------------------------------
-- Q7. Are statements reaching the agency on time?
-- Stakeholder: principal. Decision: staffing in January-March and which
--   statements to escalate now.
-- Measure: per facility-year with complete-year data, the first issue
--   (revision 0) vs its due date. Not issued and past due = overdue.
--   Facility-years with no statement at all are included (not dropped).
-- SQL: CTE of every facility-year + LEFT JOIN + CASE.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_dash_statement_timeliness AS
WITH facility_years AS (
    SELECT DISTINCT mf.facility_id, YEAR(mf.flow_month) AS statement_year
      FROM monthly_flow mf
)
SELECT f.facility_name, c.client_name, a.agency_name, fy.statement_year,
       MAKEDATE(fy.statement_year + 1, 1) + INTERVAL a.due_days - 1 DAY AS due_date,
       DATE(s0.issued_at)                                               AS first_issued,
       CASE
           WHEN s0.issued_at IS NOT NULL
                AND DATE(s0.issued_at) <= MAKEDATE(fy.statement_year + 1, 1) + INTERVAL a.due_days - 1 DAY
                THEN 'On time'
           WHEN s0.issued_at IS NOT NULL THEN 'Late'
           WHEN CURDATE() > MAKEDATE(fy.statement_year + 1, 1) + INTERVAL a.due_days - 1 DAY
                THEN 'Overdue'
           ELSE 'Not yet due'
       END AS timeliness,
       DATEDIFF(COALESCE(DATE(s0.issued_at), CURDATE()),
                MAKEDATE(fy.statement_year + 1, 1) + INTERVAL a.due_days - 1 DAY) AS days_past_due
  FROM facility_years fy
  JOIN facility f ON f.facility_id = fy.facility_id
  JOIN client c   ON c.client_id   = f.client_id
  JOIN agency a   ON a.agency_id   = f.agency_id
  LEFT JOIN statement s0
         ON s0.facility_id = fy.facility_id AND s0.statement_year = fy.statement_year
        AND s0.revision_no = 0
 WHERE c.client_name <> 'TEST Client'
   AND fy.statement_year < YEAR(CURDATE())
   -- full-year facilities only (a facility that closed mid-year owes no statement);
   -- 11+ months keeps Barrio Plant 2025, whose November water bill is missing
   AND (SELECT COUNT(*) FROM monthly_flow x
         WHERE x.facility_id = fy.facility_id AND YEAR(x.flow_month) = fy.statement_year) >= 11;


-- ---------------------------------------------------------------------
-- Q8. How much did the 2025 rate increases cost each client?
-- Stakeholder: account managers. Decision: explain cost increases to
--   clients and budget for next year.
-- Measure: each 2025 current-statement line re-priced with fn_surcharge_amount
--   at the rate in effect on 2024-12-01 (before any change), compared with the
--   actual line amount. Same flow and concentrations, so the difference is the
--   rate change alone.
-- SQL: join to the prior rate + stored function + aggregation.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_dash_rate_change_impact AS
SELECT c.client_name, c.industry,
       ROUND(SUM(l.line_amount), 2)                                         AS actual_2025_usd,
       ROUND(SUM(fn_surcharge_amount(l.flow_mg, l.avg_conc_mg_l,
                                     old.threshold_mg_l, old.rate_per_lb)), 2) AS at_2024_rates_usd,
       ROUND(SUM(l.line_amount)
             - SUM(fn_surcharge_amount(l.flow_mg, l.avg_conc_mg_l,
                                       old.threshold_mg_l, old.rate_per_lb)), 2) AS rate_change_cost_usd
  FROM v_current_statement cs
  JOIN statement_line l ON l.statement_id = cs.statement_id
  JOIN facility f       ON f.facility_id  = cs.facility_id
  JOIN client c         ON c.client_id    = f.client_id
  JOIN surcharge_rate old
    ON old.agency_id = f.agency_id AND old.parameter_id = l.parameter_id
   AND old.effective_from <= '2024-12-01'
   AND (old.effective_to IS NULL OR old.effective_to > '2024-12-01')
 WHERE cs.statement_year = 2025
   AND c.client_name <> 'TEST Client'
 GROUP BY c.client_name, c.industry;


-- ---------------------------------------------------------------------
-- Headline numbers for the dashboard
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_dash_kpis AS
SELECT
    (SELECT ROUND(SUM(surcharge_usd), 2) FROM v_dash_client_annual WHERE statement_year = 2025) AS surcharge_2025_usd,
    (SELECT ROUND(SUM(surcharge_usd), 2) FROM v_dash_client_annual WHERE statement_year = 2024) AS surcharge_2024_usd,
    (SELECT COUNT(*) FROM v_dash_statement_timeliness WHERE timeliness = 'Overdue')             AS statements_overdue,
    (SELECT ROUND(100 * SUM(timeliness = 'On time') / COUNT(*), 1)
       FROM v_dash_statement_timeliness WHERE timeliness IN ('On time', 'Late'))                AS on_time_pct,
    (SELECT ROUND(100 * SUM(rejected_hold_time + rejected_cert) / SUM(results), 2)
       FROM v_dash_lab_quality)                                                              AS rejection_pct,
    NOW() AS refreshed_at;


-- ---------------------------------------------------------------------
-- Dashboard access: the read-only role sees these views and nothing else
-- ---------------------------------------------------------------------
GRANT SELECT ON enviroflow.v_dash_client_annual        TO 'r_dashboard';
GRANT SELECT ON enviroflow.v_dash_pollutant_share      TO 'r_dashboard';
GRANT SELECT ON enviroflow.v_dash_bod_trend            TO 'r_dashboard';
GRANT SELECT ON enviroflow.v_dash_sampling_compliance  TO 'r_dashboard';
GRANT SELECT ON enviroflow.v_dash_lab_quality          TO 'r_dashboard';
GRANT SELECT ON enviroflow.v_dash_lab_turnaround       TO 'r_dashboard';
GRANT SELECT ON enviroflow.v_dash_statement_timeliness TO 'r_dashboard';
GRANT SELECT ON enviroflow.v_dash_rate_change_impact   TO 'r_dashboard';
GRANT SELECT ON enviroflow.v_dash_kpis                 TO 'r_dashboard';


-- =====================================================================
-- The 8 questions (what the dashboard shows)
-- =====================================================================
-- Q1
SELECT * FROM v_dash_client_annual ORDER BY statement_year DESC, surcharge_usd DESC;
-- Q2
SELECT * FROM v_dash_pollutant_share WHERE statement_year = 2025 ORDER BY bod_share_pct DESC;
-- Q3: largest rise in rolling BOD, Dec 2024 -> Dec 2025
SELECT a.facility_name, a.rolling_3m_bod_mg_l AS dec_2024, b.rolling_3m_bod_mg_l AS dec_2025,
       ROUND(100 * (b.rolling_3m_bod_mg_l - a.rolling_3m_bod_mg_l) / a.rolling_3m_bod_mg_l, 1) AS change_pct
  FROM v_dash_bod_trend a
  JOIN v_dash_bod_trend b ON b.facility_name = a.facility_name AND b.month_start = '2025-12-01'
 WHERE a.month_start = '2024-12-01'
 ORDER BY change_pct DESC;
-- Q4
SELECT * FROM v_dash_sampling_compliance WHERE statement_year = 2025 ORDER BY compliance_pct, facility_name;
-- Q5
SELECT * FROM v_dash_lab_quality ORDER BY rejection_pct DESC;
-- Q6
SELECT * FROM v_dash_lab_turnaround ORDER BY speed_rank;
-- Q7
SELECT statement_year, timeliness, COUNT(*) AS statements
  FROM v_dash_statement_timeliness GROUP BY statement_year, timeliness ORDER BY statement_year, timeliness;
-- Q8
SELECT * FROM v_dash_rate_change_impact ORDER BY rate_change_cost_usd DESC;
-- Headline
SELECT * FROM v_dash_kpis;

-- =====================================================================
-- Verification: each check computes a number two different ways.
-- "matches" must be 1 on every row.
-- =====================================================================
SELECT check_name, via_view, direct, ROUND(via_view, 2) = ROUND(direct, 2) AS matches FROM (
SELECT 'Q1 total 2025 = sum of current statements (computed directly)' AS check_name,
       (SELECT SUM(surcharge_usd) FROM v_dash_client_annual WHERE statement_year = 2025) AS via_view,
       (SELECT SUM(s.total_amount) FROM statement s JOIN facility f USING (facility_id)
          JOIN client c USING (client_id)
         WHERE s.statement_year = 2025 AND s.status <> 'SUPERSEDED' AND c.client_name <> 'TEST Client') AS direct,
       NULL AS matches
UNION ALL
SELECT 'Q2 BOD + TSS dollars 2025 = Q1 total 2025',
       (SELECT SUM(bod_usd + tss_usd) FROM v_dash_pollutant_share WHERE statement_year = 2025),
       (SELECT SUM(surcharge_usd) FROM v_dash_client_annual WHERE statement_year = 2025), NULL
UNION ALL
SELECT 'Q5 lab result counts = all non-superseded results',
       (SELECT SUM(results) FROM v_dash_lab_quality),
       (SELECT COUNT(*) FROM lab_result r JOIN facility f USING (facility_id) JOIN client c USING (client_id)
         WHERE r.qa_status <> 'SUPERSEDED' AND c.client_name <> 'TEST Client'), NULL
UNION ALL
SELECT 'Q8 actual 2025 = Q1 total 2025',
       (SELECT SUM(actual_2025_usd) FROM v_dash_rate_change_impact),
       (SELECT SUM(surcharge_usd) FROM v_dash_client_annual WHERE statement_year = 2025), NULL
UNION ALL
SELECT 'Q4 Oceanside 2025 compliant months (by hand: 1 sample/month vs 2 required = 0)',
       (SELECT months_compliant FROM v_dash_sampling_compliance
         WHERE facility_name = 'Oceanside Laundry' AND statement_year = 2025),
       0, NULL
) AS checks;
