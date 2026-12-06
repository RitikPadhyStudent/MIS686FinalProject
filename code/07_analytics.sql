-- =====================================================================
-- 07_analytics.sql - Enviro Flow analytical questions (MIS 686, Part 05)
-- Run after 00_build_all.sql and 04_security.sql.
--
-- Each question is saved as a view (v_q1_... to v_q8_...). The views
-- feed the dashboard. The read-only dashboard role (r_dashboard) gets
-- SELECT on these views only, never on the base tables, so the
-- dashboard never sees employee or personal data.
--
-- Measure rules used in every question:
--   * "Billed" = statements with status ISSUED. Drafts, statements in
--     review and SUPERSEDED (replaced) statements are left out, so a
--     revised bill is never counted twice.
--   * Years are calendar years (Jan 1 - Dec 31) of the service period.
--   * Money is in USD.
-- =====================================================================
USE enviroflow;

-- ---------------------------------------------------------------------
-- Q1. Which clients pay the most surcharge, and how do they rank?
-- Who asks: Enviro Flow account managers.
-- Decision: which clients to offer pretreatment / cost-reduction advice.
-- SQL: LEFT JOIN from the full client list (clients with no bill show
--      0), aggregation, RANK() window function, share of the year total.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_q1_client_ranking AS
WITH years AS (
    SELECT DISTINCT statement_year FROM statement
),
billed AS (
    SELECT f.client_id, s.statement_year, SUM(s.total_amount) AS billed_usd
      FROM statement s
      JOIN facility f ON f.facility_id = s.facility_id
     WHERE s.status = 'ISSUED'
     GROUP BY f.client_id, s.statement_year
)
SELECT y.statement_year,
       c.client_name,
       c.industry,
       COALESCE(b.billed_usd, 0)                                     AS billed_usd,
       RANK() OVER (PARTITION BY y.statement_year
                    ORDER BY COALESCE(b.billed_usd, 0) DESC)         AS rank_in_year,
       ROUND(100 * COALESCE(b.billed_usd, 0)
             / SUM(COALESCE(b.billed_usd, 0)) OVER (PARTITION BY y.statement_year), 1)
                                                                     AS share_of_year_pct
  FROM client c
 CROSS JOIN years y
  LEFT JOIN billed b ON b.client_id = c.client_id
                    AND b.statement_year = y.statement_year;

-- ---------------------------------------------------------------------
-- Q2. Which pollutant (BOD or TSS) drives the surcharge, by agency?
-- Who asks: Enviro Flow engineers.
-- Decision: which pollutant pretreatment advice should target first.
-- SQL: joins statement lines -> statements -> facility -> agency ->
--      parameter, aggregation, share within agency-year.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_q2_pollutant_share AS
SELECT s.statement_year,
       a.agency_name,
       p.parameter_code,
       ROUND(SUM(l.line_amount), 2)                                  AS billed_usd,
       ROUND(100 * SUM(l.line_amount)
             / SUM(SUM(l.line_amount)) OVER (PARTITION BY s.statement_year, a.agency_id), 1)
                                                                     AS share_pct,
       ROUND(SUM(l.flow_mg * 8.34 * GREATEST(l.avg_conc_mg_l - l.threshold_snapshot, 0)), 0)
                                                                     AS pounds_over_threshold
  FROM statement_line l
  JOIN statement s ON s.statement_id = l.statement_id
  JOIN facility  f ON f.facility_id  = s.facility_id
  JOIN agency    a ON a.agency_id    = f.agency_id
  JOIN parameter p ON p.parameter_id = l.parameter_id
 WHERE s.status = 'ISSUED'
 GROUP BY s.statement_year, a.agency_id, a.agency_name, p.parameter_code;

-- ---------------------------------------------------------------------
-- Q3. How did each facility's surcharge change from 2024 to 2025?
-- Who asks: Enviro Flow managers and clients.
-- Decision: which facilities are getting worse and need a site visit.
-- SQL: conditional aggregation (pivot by year) over the full facility
--      list, so a facility with no 2025 bill shows NULL, not missing.
--      Change % is only computed when both years are billed.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_q3_year_over_year AS
SELECT c.client_name,
       f.facility_name,
       SUM(CASE WHEN s.statement_year = 2024 THEN s.total_amount END) AS billed_2024_usd,
       SUM(CASE WHEN s.statement_year = 2025 THEN s.total_amount END) AS billed_2025_usd,
       ROUND(100 * (SUM(CASE WHEN s.statement_year = 2025 THEN s.total_amount END)
                  - SUM(CASE WHEN s.statement_year = 2024 THEN s.total_amount END))
                 / SUM(CASE WHEN s.statement_year = 2024 THEN s.total_amount END), 1)
                                                                     AS change_pct,
       CASE
         WHEN SUM(CASE WHEN s.statement_year = 2025 THEN 1 END) IS NULL
           THEN 'No 2025 bill issued yet'
         ELSE 'Both years billed'
       END                                                           AS note
  FROM facility f
  JOIN client c ON c.client_id = f.client_id
  LEFT JOIN statement s ON s.facility_id = f.facility_id
                       AND s.status = 'ISSUED'
 GROUP BY c.client_name, f.facility_id, f.facility_name;

-- ---------------------------------------------------------------------
-- Q4. Which facility-months are missing required lab samples?
-- Who asks: Enviro Flow analysts.
-- Decision: which clients to call to collect missing samples before the
--           year-end statement (BR-17 blocks review below 90%).
-- SQL: recursive CTE builds a month calendar, cross join with active
--      facilities and both pollutants, LEFT JOIN accepted samples, so
--      months with zero samples are shown (not silently dropped).
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_q4_missing_samples AS
WITH RECURSIVE months AS (
    SELECT DATE('2024-01-01') AS month_start
    UNION ALL
    SELECT month_start + INTERVAL 1 MONTH FROM months
     WHERE month_start < '2025-12-01'
),
expected AS (
    SELECT f.facility_id, f.facility_name, f.samples_per_month,
           p.parameter_id, p.parameter_code, m.month_start
      FROM facility f
     CROSS JOIN parameter p
     CROSS JOIN months m
     WHERE f.status = 'ACTIVE'
),
received AS (
    SELECT facility_id, parameter_id,
           DATE_FORMAT(collected_at, '%Y-%m-01') AS month_start,
           COUNT(*) AS accepted_samples
      FROM lab_result
     WHERE qa_status = 'ACCEPTED'
     GROUP BY facility_id, parameter_id, DATE_FORMAT(collected_at, '%Y-%m-01')
)
SELECT c.client_name,
       e.facility_name,
       e.month_start,
       e.parameter_code,
       e.samples_per_month                      AS required_samples,
       COALESCE(r.accepted_samples, 0)          AS accepted_samples,
       e.samples_per_month - COALESCE(r.accepted_samples, 0) AS missing_samples
  FROM expected e
  JOIN facility f ON f.facility_id = e.facility_id
  JOIN client   c ON c.client_id   = f.client_id
  LEFT JOIN received r ON r.facility_id  = e.facility_id
                      AND r.parameter_id = e.parameter_id
                      AND r.month_start  = e.month_start
 WHERE COALESCE(r.accepted_samples, 0) < e.samples_per_month;

-- ---------------------------------------------------------------------
-- Q5. Are statements issued on time?
-- Who asks: Enviro Flow managers.
-- Decision: whether the team needs more staff or earlier data deadlines
--           in January-February.
-- SQL: uses the first issued version of each bill (revision 0, which
--      may now be SUPERSEDED), CASE buckets, days early/late with
--      DATEDIFF, open bills past due counted as "Not issued, overdue".
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_q5_on_time AS
WITH first_version AS (
    SELECT s.statement_year, s.due_date, s.issued_at,
           CASE
             WHEN s.issued_at IS NULL AND s.due_date < CURRENT_DATE THEN 'Not issued, overdue'
             WHEN s.issued_at IS NULL                               THEN 'Not issued, not yet due'
             WHEN DATE(s.issued_at) <= s.due_date                   THEN 'On time'
             ELSE 'Late'
           END AS timeliness
      FROM statement s
     WHERE s.revision_no = 0
)
SELECT statement_year,
       timeliness,
       COUNT(*)                                             AS statements,
       ROUND(AVG(DATEDIFF(DATE(issued_at), due_date)), 1)   AS avg_days_after_due
  FROM first_version
 GROUP BY statement_year, timeliness;

-- ---------------------------------------------------------------------
-- Q6. Which labs cause the most rejected or corrected results?
-- Who asks: Enviro Flow engineers.
-- Decision: which lab to stop using or to warn clients about.
-- SQL: aggregation with conditional counts per QA status, rejection
--      rate, LEFT JOIN so a lab with no results still shows.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_q6_lab_quality AS
SELECT l.lab_name,
       l.cert_expires,
       COUNT(r.result_id)                                   AS total_results,
       SUM(r.qa_status = 'ACCEPTED')                        AS accepted,
       SUM(r.qa_status = 'REJECTED_HOLD_TIME')              AS rejected_hold_time,
       SUM(r.qa_status = 'REJECTED_CERT')                   AS rejected_cert,
       SUM(r.qa_status = 'SUPERSEDED')                      AS corrected_later,
       ROUND(100 * SUM(r.qa_status IN ('REJECTED_HOLD_TIME', 'REJECTED_CERT'))
             / NULLIF(COUNT(r.result_id), 0), 2)            AS rejection_rate_pct
  FROM lab l
  LEFT JOIN lab_result r ON r.lab_id = l.lab_id
 GROUP BY l.lab_id, l.lab_name, l.cert_expires;

-- ---------------------------------------------------------------------
-- Q7. How much did agency rate increases add to client bills?
-- Who asks: Enviro Flow managers and clients.
-- Decision: how to explain bill increases and budget for next year.
-- SQL: each statement line is re-priced at the agency's first (2024)
--      rate using the stored snapshots; the difference is the cost of
--      the rate change. Correlated subquery finds the first rate.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_q7_rate_change_impact AS
WITH priced AS (
    SELECT s.statement_year,
           a.agency_name,
           p.parameter_code,
           l.line_amount,
           l.rate_snapshot,
           (SELECT r0.rate_per_lb
              FROM surcharge_rate r0
             WHERE r0.agency_id    = f.agency_id
               AND r0.parameter_id = l.parameter_id
             ORDER BY r0.effective_from
             LIMIT 1)                                       AS first_rate
      FROM statement_line l
      JOIN statement s ON s.statement_id = l.statement_id
      JOIN facility  f ON f.facility_id  = s.facility_id
      JOIN agency    a ON a.agency_id    = f.agency_id
      JOIN parameter p ON p.parameter_id = l.parameter_id
     WHERE s.status = 'ISSUED'
)
SELECT statement_year,
       agency_name,
       parameter_code,
       ROUND(SUM(line_amount), 2)                                   AS billed_usd,
       ROUND(SUM(line_amount * first_rate / rate_snapshot), 2)      AS at_2024_rate_usd,
       ROUND(SUM(line_amount) - SUM(line_amount * first_rate / rate_snapshot), 2)
                                                                    AS added_by_rate_change_usd
  FROM priced
 GROUP BY statement_year, agency_name, parameter_code;

-- ---------------------------------------------------------------------
-- Q8. Which bills had to be revised, and by how much?
-- Who asks: Enviro Flow managers (quality and client trust).
-- Decision: whether lab-correction rules or review steps need changing.
-- SQL: self-join of statement (revision -> the version it replaced).
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_q8_revisions AS
SELECT c.client_name,
       f.facility_name,
       rev.statement_year,
       rev.revision_no,
       rev.revision_reason,
       orig.total_amount                                   AS original_usd,
       rev.total_amount                                    AS revised_usd,
       rev.total_amount - orig.total_amount                AS difference_usd,
       ROUND(100 * (rev.total_amount - orig.total_amount) / orig.total_amount, 1)
                                                           AS difference_pct,
       DATEDIFF(rev.issued_at, orig.issued_at)             AS days_between_issues
  FROM statement rev
  JOIN statement orig ON orig.statement_id = rev.revises_statement_id
  JOIN facility  f    ON f.facility_id     = rev.facility_id
  JOIN client    c    ON c.client_id       = f.client_id;

-- ---------------------------------------------------------------------
-- Dashboard access: read-only role sees only these views.
-- ---------------------------------------------------------------------
GRANT SELECT ON enviroflow.v_q1_client_ranking     TO r_dashboard;
GRANT SELECT ON enviroflow.v_q2_pollutant_share    TO r_dashboard;
GRANT SELECT ON enviroflow.v_q3_year_over_year     TO r_dashboard;
GRANT SELECT ON enviroflow.v_q4_missing_samples    TO r_dashboard;
GRANT SELECT ON enviroflow.v_q5_on_time            TO r_dashboard;
GRANT SELECT ON enviroflow.v_q6_lab_quality        TO r_dashboard;
GRANT SELECT ON enviroflow.v_q7_rate_change_impact TO r_dashboard;
GRANT SELECT ON enviroflow.v_q8_revisions          TO r_dashboard;

-- =====================================================================
-- Verification: each check should return PASS.
-- =====================================================================
SELECT 'V1 Q1 total = issued statement total' AS check_name,
       IF((SELECT ROUND(SUM(billed_usd), 2) FROM v_q1_client_ranking)
        = (SELECT ROUND(SUM(total_amount), 2) FROM statement WHERE status = 'ISSUED'),
          'PASS', 'FAIL') AS result
UNION ALL
SELECT 'V2 Q2 total (lines) = Q1 total (headers)',
       IF((SELECT ROUND(SUM(billed_usd), 2) FROM v_q2_pollutant_share)
        = (SELECT ROUND(SUM(billed_usd), 2) FROM v_q1_client_ranking),
          'PASS', 'FAIL')
UNION ALL
SELECT 'V3 Q3 2025 column = issued 2025 total',
       IF((SELECT ROUND(SUM(billed_2025_usd), 2) FROM v_q3_year_over_year)
        = (SELECT ROUND(SUM(total_amount), 2) FROM statement
            WHERE status = 'ISSUED' AND statement_year = 2025),
          'PASS', 'FAIL')
UNION ALL
SELECT 'V4 Q4 every active facility-year in Q4 is below 100% in readiness view',
       IF(NOT EXISTS (
            SELECT 1 FROM v_q4_missing_samples q
              JOIN v_statement_readiness v
                ON v.facility_name = q.facility_name
               AND v.statement_year = YEAR(q.month_start)
             WHERE v.completeness_pct = 100),
          'PASS', 'FAIL')
UNION ALL
SELECT 'V5 Q5 counts = one first-version statement each',
       IF((SELECT SUM(statements) FROM v_q5_on_time)
        = (SELECT COUNT(*) FROM statement WHERE revision_no = 0),
          'PASS', 'FAIL')
UNION ALL
SELECT 'V6 Q6 result count = lab_result rows',
       IF((SELECT SUM(total_results) FROM v_q6_lab_quality)
        = (SELECT COUNT(*) FROM lab_result),
          'PASS', 'FAIL')
UNION ALL
SELECT 'V7 Q7 no change where rate never changed (North County TSS)',
       IF((SELECT SUM(ABS(added_by_rate_change_usd)) FROM v_q7_rate_change_impact
            WHERE agency_name = 'North County Sanitation Agency'
              AND parameter_code = 'TSS') = 0,
          'PASS', 'FAIL')
UNION ALL
SELECT 'V8 Q8 rows = statements with revision_no > 0',
       IF((SELECT COUNT(*) FROM v_q8_revisions)
        = (SELECT COUNT(*) FROM statement WHERE revision_no > 0),
          'PASS', 'FAIL');
