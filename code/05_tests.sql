-- =====================================================================
-- 05_tests.sql : business-rule tests with expected vs actual results
-- Run on a fresh build: 01_schema -> 02_objects -> 03_seed_data -> 04_security -> 05_tests
-- Results are written to test_log; the summary is printed at the end.
--
-- The tests add their own TEST client and facility so the seed data used
-- by the dashboard is not changed. Expected amounts were calculated by hand:
--   flow per month = (1000 - 100) HCF x 748 / 1,000,000 = 0.6732 MG
--   BOD each month: samples 400 and 500 -> avg 450; TSS: 300 and 340 -> avg 320
--   January TSS second sample is a non-detect -> avg (300 + 0) / 2 = 150
--   Jan BOD line = 0.6732 x 8.34 x (450 - 250) x 0.38 = 426.70
--   Year total (BOD rate 0.38 -> 0.42 and TSS 0.30 -> 0.33 in July) = 6,757.56
-- =====================================================================
USE enviroflow;
SET SESSION sql_safe_updates = 0;   -- MySQL Workbench turns safe-update mode on by default

-- ---------------------------------------------------------------------
-- Guard: the tests change data, so they must run on a fresh build.
-- ---------------------------------------------------------------------
DROP PROCEDURE IF EXISTS t_require_fresh_build;
DELIMITER $$
CREATE PROCEDURE t_require_fresh_build()
BEGIN
    IF EXISTS (SELECT 1 FROM client WHERE client_name = 'TEST Client') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT =
            'Tests already ran on this database. Run 00_build_all.sql, then 04_security.sql, then 05_tests.sql again.';
    END IF;
END$$
DELIMITER ;
CALL t_require_fresh_build();
DROP PROCEDURE t_require_fresh_build;

-- ---------------------------------------------------------------------
-- Test harness
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS test_log;
CREATE TABLE test_log (
    test_id      VARCHAR(10),
    rule_id      VARCHAR(10),
    description  VARCHAR(200),
    expected     VARCHAR(200),
    actual       VARCHAR(255),
    passed       BOOLEAN,
    run_at       DATETIME DEFAULT CURRENT_TIMESTAMP
);

DROP PROCEDURE IF EXISTS t_expect_error;
DROP PROCEDURE IF EXISTS t_expect_ok;
DROP PROCEDURE IF EXISTS t_expect_value;

DELIMITER $$

-- Runs p_sql; passes if it fails with a message containing p_expected
CREATE PROCEDURE t_expect_error(p_id VARCHAR(10), p_rule VARCHAR(10), p_desc VARCHAR(200),
                                p_sql TEXT, p_expected VARCHAR(200))
BEGIN
    DECLARE v_msg VARCHAR(255) DEFAULT 'no error';
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;

    SET @t_sql = p_sql;
    PREPARE t_stmt FROM @t_sql;
    EXECUTE t_stmt;
    DEALLOCATE PREPARE t_stmt;

    INSERT INTO test_log (test_id, rule_id, description, expected, actual, passed)
    VALUES (p_id, p_rule, p_desc, CONCAT('error: ', p_expected), v_msg,
            v_msg LIKE CONCAT('%', p_expected, '%'));
END$$

-- Runs p_sql; passes if it succeeds
CREATE PROCEDURE t_expect_ok(p_id VARCHAR(10), p_rule VARCHAR(10), p_desc VARCHAR(200), p_sql TEXT)
BEGIN
    DECLARE v_msg VARCHAR(255) DEFAULT 'ok';
    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
        GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;

    SET @t_sql = p_sql;
    PREPARE t_stmt FROM @t_sql;
    EXECUTE t_stmt;
    DEALLOCATE PREPARE t_stmt;

    INSERT INTO test_log (test_id, rule_id, description, expected, actual, passed)
    VALUES (p_id, p_rule, p_desc, 'ok', v_msg, v_msg = 'ok');
END$$

-- Compares an expected value with a value the caller queried
CREATE PROCEDURE t_expect_value(p_id VARCHAR(10), p_rule VARCHAR(10), p_desc VARCHAR(200),
                                p_expected VARCHAR(200), p_actual VARCHAR(200))
BEGIN
    INSERT INTO test_log (test_id, rule_id, description, expected, actual, passed)
    VALUES (p_id, p_rule, p_desc, p_expected, COALESCE(p_actual, 'NULL'),
            p_expected = COALESCE(p_actual, 'NULL'));
END$$

DELIMITER ;

-- ---------------------------------------------------------------------
-- Test fixture: one client, one facility, 2025 flow and results
-- ---------------------------------------------------------------------
INSERT INTO client (client_name, industry) VALUES ('TEST Client', 'Test');
SET @c = LAST_INSERT_ID();
INSERT INTO facility (client_id, agency_id, facility_name, permit_number, permit_expires, samples_per_month)
VALUES (@c, 1, 'TEST Facility', 'TEST-0001', '2027-12-31', 2);
SET @f = LAST_INSERT_ID();

INSERT INTO monthly_flow (facility_id, flow_month, supply_hcf, deduct_hcf, entered_by)
WITH RECURSIVE m AS (
    SELECT DATE('2025-01-01') AS d
    UNION ALL SELECT d + INTERVAL 1 MONTH FROM m WHERE d < '2025-12-01'
)
SELECT @f, d, 1000, 100, 1 FROM m;

DROP PROCEDURE IF EXISTS t_load_fixture;
DELIMITER $$
CREATE PROCEDURE t_load_fixture()
BEGIN
    DECLARE i INT DEFAULT 1;
    DECLARE d1 DATETIME;
    DECLARE d2 DATETIME;
    WHILE i <= 12 DO
        SET d1 = MAKEDATE(2025, 1) + INTERVAL (i - 1) MONTH + INTERVAL 4 DAY + INTERVAL 8 HOUR;
        SET d2 = d1 + INTERVAL 14 DAY;
        CALL sp_add_lab_result(1, CONCAT('TEST-', i, 'A'), 1, DATE(d1) + INTERVAL 5 DAY, 1, @f, 'BOD',
                               d1, d1 + INTERVAL 12 HOUR, 400, @qa);
        CALL sp_add_lab_result(1, CONCAT('TEST-', i, 'A'), 1, DATE(d1) + INTERVAL 5 DAY, 1, @f, 'TSS',
                               d1, d1 + INTERVAL 12 HOUR, 300, @qa);
        CALL sp_add_lab_result(1, CONCAT('TEST-', i, 'B'), 1, DATE(d2) + INTERVAL 5 DAY, 1, @f, 'BOD',
                               d2, d2 + INTERVAL 12 HOUR, 500, @qa);
        CALL sp_add_lab_result(1, CONCAT('TEST-', i, 'B'), 1, DATE(d2) + INTERVAL 5 DAY, 1, @f, 'TSS',
                               d2, d2 + INTERVAL 12 HOUR, IF(i = 1, NULL, 340), @qa);   -- Jan: non-detect
        SET i = i + 1;
    END WHILE;
END$$
DELIMITER ;
CALL t_load_fixture();
DROP PROCEDURE t_load_fixture;

-- Handy ids from the seed data
SET @st_oceanside = (SELECT s.statement_id FROM statement s JOIN facility f USING (facility_id)
                     WHERE f.facility_name = 'Oceanside Laundry' AND s.statement_year = 2025);
SET @st_chula     = (SELECT s.statement_id FROM statement s JOIN facility f USING (facility_id)
                     WHERE f.facility_name = 'Chula Vista Plant' AND s.statement_year = 2025);
SET @fac_barrio   = (SELECT facility_id FROM facility WHERE facility_name = 'Barrio Plant');
SET @fac_closed   = (SELECT facility_id FROM facility WHERE facility_name = 'San Marcos Kitchen');

-- =====================================================================
-- Schema rules
-- =====================================================================
CALL t_expect_error('T-01', 'BR-01', 'Delete a facility that has results',
     'DELETE FROM facility WHERE facility_id = 1', 'foreign key constraint fails');

CALL t_expect_error('T-02', 'BR-02', 'Give an analyst (employee 1) an engineer subtype row',
     "INSERT INTO engineer (employee_id, pe_license_no, pe_license_expires) VALUES (1, 'PE-TEST', '2030-01-01')",
     'fk_eng_emp');

CALL t_expect_error('T-03', 'BR-03', 'Deduct water larger than supply',
     "INSERT INTO monthly_flow (facility_id, flow_month, supply_hcf, deduct_hcf, entered_by) VALUES (@f, '2026-01-01', 100, 200, 1)",
     'ck_flow_val');

-- =====================================================================
-- Lab result intake (sp_add_lab_result), using 2026 dates so the
-- 2025 fixture statement is not affected
-- =====================================================================
CALL t_expect_error('T-04', 'BR-04', 'Load the same result twice',
     "CALL sp_add_lab_result(1, 'TEST-1A', 1, '2025-01-10', 1, @f, 'BOD', '2025-01-05 08:00', '2025-01-05 20:00', 400, @qa)",
     'BR-04');

CALL sp_add_lab_result(1, 'TEST-AMD', 1, '2026-01-12', 1, @f, 'BOD', '2026-01-06 08:00', '2026-01-06 12:00', 300, @qa);
CALL sp_add_lab_result(1, 'TEST-AMD', 2, '2026-01-20', 1, @f, 'BOD', '2026-01-06 08:00', '2026-01-06 12:00', 360, @qa);
CALL t_expect_value('T-05a', 'BR-05', 'Amended report supersedes version 1 (v1 status, v2 status)',
     'SUPERSEDED,ACCEPTED',
     (SELECT GROUP_CONCAT(qa_status ORDER BY report_version) FROM lab_result
      WHERE lab_report_no = 'TEST-AMD'));

CALL t_expect_error('T-05b', 'BR-05', 'Skip from version 2 to version 4',
     "CALL sp_add_lab_result(1, 'TEST-AMD', 4, '2026-01-25', 1, @f, 'BOD', '2026-01-06 08:00', '2026-01-06 12:00', 360, @qa)",
     'BR-05');

CALL sp_add_lab_result(2, 'TEST-CERT', 1, '2026-01-15', 1, @f, 'TSS', '2026-01-08 08:00', '2026-01-08 12:00', 300, @qa);
CALL t_expect_value('T-06', 'BR-06', 'Result from a lab whose certification expired', 'REJECTED_CERT', @qa);

CALL sp_add_lab_result(1, 'TEST-HOLD', 1, '2026-01-20', 1, @f, 'BOD', '2026-01-10 08:00', '2026-01-12 08:00', 300, @qa);
CALL t_expect_value('T-07a', 'BR-07', 'BOD analyzed at exactly 48 hours (boundary)', 'ACCEPTED', @qa);

CALL sp_add_lab_result(1, 'TEST-HOLD', 1, '2026-01-20', 1, @f, 'BOD', '2026-01-11 08:00', '2026-01-13 08:01', 300, @qa);
CALL t_expect_value('T-07b', 'BR-07', 'BOD analyzed at 48 hours 1 minute', 'REJECTED_HOLD_TIME', @qa);

CALL t_expect_error('T-08', 'BR-08', 'Analysis time before collection time',
     "CALL sp_add_lab_result(1, 'TEST-DATE', 1, '2026-01-20', 1, @f, 'BOD', '2026-01-10 08:00', '2026-01-09 08:00', 300, @qa)",
     'BR-08');

CALL t_expect_error('T-09', 'BR-09', 'Sample from a closed facility after its permit expired',
     "CALL sp_add_lab_result(1, 'TEST-PERMIT', 1, '2025-08-20', 1, @fac_closed, 'BOD', '2025-08-10 08:00', '2025-08-10 12:00', 300, @qa)",
     'BR-09');

-- =====================================================================
-- Statement generation (sp_generate_statement) and calculation
-- Prepared by engineer 4 so that T-19 can test self-approval
-- =====================================================================
CALL sp_generate_statement(@f, 2025, 4, NULL, @st_test);

CALL t_expect_value('T-10', 'BR-10', 'January TSS average counts the non-detect as zero', '150.00',
     (SELECT avg_conc_mg_l FROM statement_line l JOIN parameter p USING (parameter_id)
      WHERE l.statement_id = @st_test AND l.flow_month = '2025-01-01' AND p.parameter_code = 'TSS'));

CALL t_expect_error('T-11', 'BR-11', 'Statement for the current (incomplete) year',
     'CALL sp_generate_statement(@f, YEAR(CURDATE()), 1, NULL, @s)', 'BR-11');

CALL t_expect_error('T-12', 'BR-12', 'Statement with a missing month of flow (Barrio Plant 2025)',
     'CALL sp_generate_statement(@fac_barrio, 2025, 1, NULL, @s)', '11 of 12 months');

CALL t_expect_error('T-13', 'BR-13', 'Insert a rate that overlaps an existing period',
     "INSERT INTO surcharge_rate (agency_id, parameter_id, effective_from, rate_per_lb, threshold_mg_l) VALUES (1, 1, '2025-03-01', 0.50, 250)",
     'BR-13');

CALL t_expect_value('T-14', 'BR-14', 'January BOD line = 0.6732 x 8.34 x 200 x 0.38', '426.70',
     (SELECT line_amount FROM statement_line l JOIN parameter p USING (parameter_id)
      WHERE l.statement_id = @st_test AND l.flow_month = '2025-01-01' AND p.parameter_code = 'BOD'));

CALL t_expect_value('T-15', 'BR-15', 'Year total with July rate change matches hand calculation', '6757.56',
     (SELECT total_amount FROM statement WHERE statement_id = @st_test));

CALL t_expect_value('T-15b', 'BR-15', 'July BOD line uses the new rate (0.42)', '0.4200',
     (SELECT rate_snapshot FROM statement_line l JOIN parameter p USING (parameter_id)
      WHERE l.statement_id = @st_test AND l.flow_month = '2025-07-01' AND p.parameter_code = 'BOD'));

-- Rebuilding a draft is safe: same lines, same total
CALL sp_generate_statement(@f, 2025, 4, NULL, @st_test);
CALL t_expect_value('T-24a', 'Idempotent', 'Rebuilding a draft gives the same 24 lines and total',
     '24 / 6757.56',
     (SELECT CONCAT(COUNT(*), ' / ', MAX(s.total_amount)) FROM statement_line l
      JOIN statement s USING (statement_id) WHERE l.statement_id = @st_test));

-- =====================================================================
-- Lifecycle and approvals (sp_change_statement_status + triggers)
-- =====================================================================
CALL t_expect_error('T-17', 'BR-17', 'Submit Oceanside 2025 with half the required samples',
     "CALL sp_change_statement_status(@st_oceanside, 'IN_REVIEW', 1)", 'BR-17');

CALL t_expect_error('T-18a', 'BR-18', 'Analyst tries to approve',
     "CALL sp_change_statement_status(@st_chula, 'APPROVED', 2)", 'BR-18');

CALL t_expect_error('T-18b', 'BR-18', 'Engineer with an expired PE license tries to approve',
     "CALL sp_change_statement_status(@st_chula, 'APPROVED', 6)", 'has expired');

CALL sp_change_statement_status(@st_test, 'IN_REVIEW', 4);

CALL t_expect_error('T-19', 'BR-19', 'Preparer approves their own statement',
     "CALL sp_change_statement_status(@st_test, 'APPROVED', 4)", 'BR-19');

CALL t_expect_error('T-20a', 'BR-20', 'Direct UPDATE skips review (DRAFT -> ISSUED)',
     "UPDATE statement SET status = 'ISSUED', issued_at = NOW() WHERE statement_id = @st_oceanside",
     'BR-20');

CALL sp_change_statement_status(@st_test, 'APPROVED', 5);
CALL sp_change_statement_status(@st_test, 'ISSUED', 4);

CALL t_expect_value('T-20b', 'BR-20', 'History has one row per change (created, review, approved, issued)',
     'DRAFT,IN_REVIEW,APPROVED,ISSUED',
     (SELECT GROUP_CONCAT(new_status ORDER BY history_id) FROM statement_status_history
      WHERE statement_id = @st_test));

SET @hist_before = (SELECT COUNT(*) FROM statement_status_history WHERE statement_id = @st_test);
CALL sp_change_statement_status(@st_test, 'ISSUED', 4);
CALL t_expect_value('T-24b', 'Idempotent', 'Issuing twice changes nothing (history count)',
     @hist_before, (SELECT COUNT(*) FROM statement_status_history WHERE statement_id = @st_test));

CALL t_expect_error('T-21a', 'BR-21', 'Edit the total of an issued statement',
     'UPDATE statement SET total_amount = 1 WHERE statement_id = @st_test', 'BR-21');

CALL t_expect_error('T-21b', 'BR-21', 'Delete a line of an issued statement',
     'DELETE FROM statement_line WHERE statement_id = @st_test LIMIT 1', 'BR-21');

-- BR-16: change a rate value directly (admin only, as a test) and confirm the
-- issued statement keeps its snapshot; then restore the rate.
UPDATE surcharge_rate SET rate_per_lb = 9.9999 WHERE agency_id = 1 AND parameter_id = 1 AND effective_from = '2024-01-01';
CALL t_expect_value('T-16', 'BR-16', 'Issued total unchanged after a rate value changes', '6757.56',
     (SELECT total_amount FROM statement WHERE statement_id = @st_test));
UPDATE surcharge_rate SET rate_per_lb = 0.3800 WHERE agency_id = 1 AND parameter_id = 1 AND effective_from = '2024-01-01';

-- =====================================================================
-- Revision and ROLLBACK demonstration
-- A lab amends the February BOD result (400 -> 600). A revision is built
-- and submitted. Someone then tries to issue it without approval.
-- sp_change_statement_status first marks the original SUPERSEDED, then the
-- trigger rejects IN_REVIEW -> ISSUED. The whole transaction must roll back.
-- =====================================================================
CALL sp_add_lab_result(1, 'TEST-2A', 2, '2025-03-01', 1, @f, 'BOD', '2025-02-05 08:00', '2025-02-05 20:00', 600, @qa);

CALL t_expect_error('T-21c', 'BR-21', 'Rebuild an issued statement without a revision reason',
     'CALL sp_generate_statement(@f, 2025, 1, NULL, @s)', 'revision reason is required');

CALL sp_generate_statement(@f, 2025, 1, 'Lab amended February BOD report', @st_rev);
CALL t_expect_value('T-22a', 'BR-21', 'Revision 1 total = 6757.56 + 213.35 (Feb BOD 450 -> 550 avg)', '6970.91',
     (SELECT total_amount FROM statement WHERE statement_id = @st_rev));

CALL sp_change_statement_status(@st_rev, 'IN_REVIEW', 1);

-- Before
SET @before = (SELECT CONCAT((SELECT status FROM statement WHERE statement_id = @st_test), ' / ',
                             (SELECT status FROM statement WHERE statement_id = @st_rev), ' / ',
                             (SELECT COUNT(*) FROM statement_status_history)));

CALL t_expect_error('T-22b', 'Rollback', 'Issue the revision without approval (fails after the first UPDATE)',
     "CALL sp_change_statement_status(@st_rev, 'ISSUED', 1)", 'BR-20');

-- After: must equal before (original still ISSUED, revision still IN_REVIEW, no new history)
CALL t_expect_value('T-22c', 'Rollback', 'State after the failed call equals state before',
     @before,
     (SELECT CONCAT((SELECT status FROM statement WHERE statement_id = @st_test), ' / ',
                    (SELECT status FROM statement WHERE statement_id = @st_rev), ' / ',
                    (SELECT COUNT(*) FROM statement_status_history))));

-- The correct path works: approve, then issue; the original becomes SUPERSEDED
CALL sp_change_statement_status(@st_rev, 'APPROVED', 5);
CALL sp_change_statement_status(@st_rev, 'ISSUED', 1);
CALL t_expect_value('T-22d', 'BR-21', 'After a proper issue: original SUPERSEDED, revision ISSUED',
     'SUPERSEDED / ISSUED',
     (SELECT CONCAT((SELECT status FROM statement WHERE statement_id = @st_test), ' / ',
                    (SELECT status FROM statement WHERE statement_id = @st_rev))));

-- =====================================================================
-- View
-- =====================================================================
CALL t_expect_value('T-23', 'BR-22', 'Barrio Plant 2025 (never started) shows as overdue', '1',
     (SELECT is_overdue FROM v_statement_readiness
      WHERE facility_name = 'Barrio Plant' AND statement_year = 2025));

-- =====================================================================
-- Results
-- =====================================================================
SELECT test_id, rule_id, description, expected, actual,
       IF(passed, 'PASS', 'FAIL') AS result
  FROM test_log
 ORDER BY run_at, test_id;

SELECT SUM(passed) AS passed, SUM(NOT passed) AS failed, COUNT(*) AS total FROM test_log;

-- =====================================================================
-- Index evidence: EXPLAIN with and without ix_result_fac_param_date
-- Query: accepted BOD results for one facility in one month (used by
-- sp_generate_statement, the readiness view and the analytics).
-- =====================================================================
EXPLAIN
SELECT COUNT(*), AVG(result_mg_l)
  FROM lab_result
 WHERE facility_id = 1 AND parameter_id = 1 AND qa_status = 'ACCEPTED'
   AND collected_at >= '2025-03-01' AND collected_at < '2025-04-01';

EXPLAIN
SELECT COUNT(*), AVG(result_mg_l)
  FROM lab_result IGNORE INDEX (ix_result_fac_param_date)
 WHERE facility_id = 1 AND parameter_id = 1 AND qa_status = 'ACCEPTED'
   AND collected_at >= '2025-03-01' AND collected_at < '2025-04-01';

-- Remove the test helpers (test_log is kept as evidence)
DROP PROCEDURE t_expect_error;
DROP PROCEDURE t_expect_ok;
DROP PROCEDURE t_expect_value;
