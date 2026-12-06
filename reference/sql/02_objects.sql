-- =====================================================================
-- 02_objects.sql : function, procedures, triggers, view
-- Every error uses SQLSTATE 45000 and starts with the rule it enforces.
-- =====================================================================
USE enviroflow;

DROP FUNCTION  IF EXISTS fn_surcharge_amount;
DROP FUNCTION  IF EXISTS fn_caller_is;
DROP PROCEDURE IF EXISTS sp_add_lab_result;
DROP PROCEDURE IF EXISTS sp_generate_statement;
DROP PROCEDURE IF EXISTS sp_change_statement_status;
DROP TRIGGER   IF EXISTS trg_rate_no_overlap;
DROP TRIGGER   IF EXISTS trg_statement_before_update;
DROP TRIGGER   IF EXISTS trg_statement_after_insert;
DROP TRIGGER   IF EXISTS trg_statement_after_update;
DROP TRIGGER   IF EXISTS trg_line_before_update;
DROP TRIGGER   IF EXISTS trg_line_before_delete;
DROP VIEW      IF EXISTS v_statement_readiness;

DELIMITER $$

-- ---------------------------------------------------------------------
-- FUNCTION fn_surcharge_amount  (BR-14)
-- Surcharge for one month and one parameter:
--   pounds above threshold = flow (MG) x 8.34 x (concentration - threshold)
--   amount                 = pounds x rate per pound
-- Used by sp_generate_statement and by the analytics queries.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_surcharge_amount(
    p_flow_mg     DECIMAL(12,4),
    p_avg_conc    DECIMAL(10,2),
    p_threshold   DECIMAL(8,2),
    p_rate_per_lb DECIMAL(8,4)
) RETURNS DECIMAL(12,2)
DETERMINISTIC
NO SQL
BEGIN
    IF p_flow_mg IS NULL OR p_avg_conc IS NULL OR p_threshold IS NULL OR p_rate_per_lb IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-14: surcharge inputs cannot be NULL';
    END IF;
    IF p_flow_mg < 0 OR p_avg_conc < 0 OR p_threshold < 0 OR p_rate_per_lb <= 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-14: surcharge inputs cannot be negative';
    END IF;

    RETURN ROUND(p_flow_mg * 8.34 * GREATEST(p_avg_conc - p_threshold, 0) * p_rate_per_lb, 2);
END$$


-- ---------------------------------------------------------------------
-- FUNCTION fn_caller_is  (security)
-- TRUE if the person logged in to MySQL may act as employee p_employee_id.
--   * Staff logins are linked to one employee (employee.db_username):
--     they may only act as themselves.
--   * Logins not linked to any employee are the DBA/build account,
--     which owns the database anyway (used by the seed and test scripts).
-- USER() is the login that called the procedure, even though procedures
-- run with the definer's rights.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_caller_is(p_employee_id INT) RETURNS BOOLEAN
NOT DETERMINISTIC
READS SQL DATA
BEGIN
    DECLARE v_linked_id INT;

    SELECT employee_id INTO v_linked_id
      FROM employee
     WHERE db_username = SUBSTRING_INDEX(USER(), '@', 1);

    RETURN v_linked_id IS NULL OR v_linked_id = p_employee_id;
END$$


-- ---------------------------------------------------------------------
-- PROCEDURE sp_add_lab_result  (process P2: BR-04 to BR-09)
-- Records one lab result, decides its QA status, and marks the same
-- result in older versions of the report as SUPERSEDED.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_add_lab_result(
    IN  p_lab_id          INT,
    IN  p_lab_report_no   VARCHAR(30),
    IN  p_report_version  INT,
    IN  p_received_date   DATE,
    IN  p_employee_id     INT,
    IN  p_facility_id     INT,
    IN  p_parameter_code  VARCHAR(10),
    IN  p_collected_at    DATETIME,
    IN  p_analyzed_at     DATETIME,
    IN  p_result_mg_l     DECIMAL(10,2),     -- NULL means not detected
    OUT p_qa_status       VARCHAR(20)
)
BEGIN
    DECLARE v_parameter_id  INT;
    DECLARE v_max_hold      INT;
    DECLARE v_cert_expires  DATE;
    DECLARE v_max_version   INT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    -- 1. Input checks
    IF p_lab_id IS NULL OR p_lab_report_no IS NULL OR p_report_version IS NULL
       OR p_received_date IS NULL OR p_employee_id IS NULL OR p_facility_id IS NULL
       OR p_parameter_code IS NULL OR p_collected_at IS NULL OR p_analyzed_at IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'INPUT: only the result value may be NULL';
    END IF;

    IF p_result_mg_l < 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'INPUT: result cannot be negative';
    END IF;

    -- BR-08: collected <= analyzed <= received
    IF p_analyzed_at < p_collected_at OR DATE(p_analyzed_at) > p_received_date THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-08: dates must run collected <= analyzed <= received';
    END IF;

    IF NOT fn_caller_is(p_employee_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'ACCESS: you can only act as your own employee record';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM employee
                   WHERE employee_id = p_employee_id AND status = 'ACTIVE'
                     AND job_role IN ('ANALYST', 'ENGINEER')) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'ACCESS: employee is not an active analyst or engineer';
    END IF;

    SELECT parameter_id, max_hold_hours INTO v_parameter_id, v_max_hold
      FROM parameter WHERE parameter_code = p_parameter_code;

    IF v_parameter_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'INPUT: unknown parameter code';
    END IF;

    SELECT cert_expires INTO v_cert_expires FROM lab WHERE lab_id = p_lab_id;

    IF v_cert_expires IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'INPUT: unknown lab';
    END IF;

    -- BR-09: facility active and permit valid on the collection date
    IF NOT EXISTS (SELECT 1 FROM facility
                   WHERE facility_id = p_facility_id AND status = 'ACTIVE'
                     AND permit_expires >= DATE(p_collected_at)) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-09: facility is inactive or its permit had expired on the collection date';
    END IF;

    -- 2. Decide QA status (BR-06, BR-07)
    IF DATE(p_analyzed_at) > v_cert_expires THEN
        SET p_qa_status = 'REJECTED_CERT';
    ELSEIF TIMESTAMPDIFF(MINUTE, p_collected_at, p_analyzed_at) > v_max_hold * 60 THEN
        SET p_qa_status = 'REJECTED_HOLD_TIME';
    ELSE
        SET p_qa_status = 'ACCEPTED';
    END IF;

    START TRANSACTION;

    -- BR-05: versions arrive in order (v1, then v2, ...), checked under lock
    SELECT MAX(report_version) INTO v_max_version
      FROM lab_result
     WHERE lab_id = p_lab_id AND lab_report_no = p_lab_report_no
     FOR UPDATE;

    IF p_report_version > COALESCE(v_max_version, 0) + 1 OR p_report_version < COALESCE(v_max_version, 1) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-05: report versions must be loaded in order';
    END IF;

    -- BR-04: the same result cannot be loaded twice (UNIQUE key is the backstop)
    IF EXISTS (SELECT 1 FROM lab_result
               WHERE lab_id = p_lab_id AND lab_report_no = p_lab_report_no
                 AND report_version = p_report_version AND facility_id = p_facility_id
                 AND parameter_id = v_parameter_id AND collected_at = p_collected_at) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-04: this result is already loaded';
    END IF;

    -- BR-05: older versions of the same result are superseded
    UPDATE lab_result
       SET qa_status = 'SUPERSEDED'
     WHERE lab_id = p_lab_id AND lab_report_no = p_lab_report_no
       AND report_version < p_report_version
       AND facility_id = p_facility_id AND parameter_id = v_parameter_id
       AND collected_at = p_collected_at;

    INSERT INTO lab_result (lab_id, lab_report_no, report_version, facility_id, parameter_id,
                            collected_at, analyzed_at, received_date, result_mg_l,
                            qa_status, entered_by)
    VALUES (p_lab_id, p_lab_report_no, p_report_version, p_facility_id, v_parameter_id,
            p_collected_at, p_analyzed_at, p_received_date, p_result_mg_l,
            p_qa_status, p_employee_id);

    COMMIT;
END$$


-- ---------------------------------------------------------------------
-- PROCEDURE sp_generate_statement  (process P3: BR-10, BR-12, BR-14 to BR-16, BR-21, BR-22)
-- Builds the annual statement for one facility: one line per month per parameter.
--   * No statement yet          -> creates revision 0
--   * Open DRAFT exists         -> rebuilds its lines (safe to run twice)
--   * IN_REVIEW / APPROVED      -> rejected (return it to DRAFT first)
--   * ISSUED exists             -> creates revision n+1 (reason required)
-- All writes happen in one transaction.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_generate_statement(
    IN  p_facility_id      INT,
    IN  p_year             INT,
    IN  p_employee_id      INT,
    IN  p_revision_reason  VARCHAR(255),
    OUT p_statement_id     INT
)
BEGIN
    DECLARE v_agency_id      INT;
    DECLARE v_due_days       INT;
    DECLARE v_year_start     DATE;
    DECLARE v_open_id        INT;
    DECLARE v_open_status    VARCHAR(12);
    DECLARE v_issued_id      INT;
    DECLARE v_issued_rev     INT;
    DECLARE v_flow_months    INT;
    DECLARE v_missing_month  DATE;
    DECLARE v_missing_param  VARCHAR(10);
    DECLARE v_msg            VARCHAR(255);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    -- 1. Input checks
    IF p_facility_id IS NULL OR p_year IS NULL OR p_employee_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'INPUT: facility, year and employee are required';
    END IF;

    IF p_year >= YEAR(CURDATE()) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-11: a statement can only be built for a completed year';
    END IF;

    IF NOT fn_caller_is(p_employee_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'ACCESS: you can only act as your own employee record';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM employee
                   WHERE employee_id = p_employee_id AND status = 'ACTIVE'
                     AND job_role IN ('ANALYST', 'ENGINEER')) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'ACCESS: employee is not an active analyst or engineer';
    END IF;

    SELECT f.agency_id, a.due_days
      INTO v_agency_id, v_due_days
      FROM facility f
      JOIN agency a ON a.agency_id = f.agency_id
     WHERE f.facility_id = p_facility_id;

    IF v_agency_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'INPUT: unknown facility';
    END IF;

    SET v_year_start = MAKEDATE(p_year, 1);

    START TRANSACTION;

    -- 2. Find existing statements for this facility-year (locked)
    SELECT statement_id, status INTO v_open_id, v_open_status
      FROM statement
     WHERE facility_id = p_facility_id AND statement_year = p_year
       AND status IN ('DRAFT', 'IN_REVIEW', 'APPROVED')
     FOR UPDATE;

    SELECT statement_id, revision_no INTO v_issued_id, v_issued_rev
      FROM statement
     WHERE facility_id = p_facility_id AND statement_year = p_year AND status = 'ISSUED'
     FOR UPDATE;

    IF v_open_status IN ('IN_REVIEW', 'APPROVED') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-20: statement is in review or approved; return it to DRAFT before rebuilding';
    END IF;

    IF v_open_id IS NULL AND v_issued_id IS NOT NULL AND p_revision_reason IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-21: an issued statement exists; a revision reason is required';
    END IF;

    -- 3. Data checks: all 12 months of flow (BR-12)
    SELECT COUNT(*) INTO v_flow_months
      FROM monthly_flow
     WHERE facility_id = p_facility_id
       AND flow_month BETWEEN v_year_start AND MAKEDATE(p_year, 1) + INTERVAL 11 MONTH;

    IF v_flow_months < 12 THEN
        SET v_msg = CONCAT('BR-12: only ', v_flow_months, ' of 12 months of flow data for ', p_year);
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;

    -- Every month needs at least one accepted sample per parameter
    SELECT mf.flow_month, p.parameter_code
      INTO v_missing_month, v_missing_param
      FROM monthly_flow mf
     CROSS JOIN parameter p
     WHERE mf.facility_id = p_facility_id
       AND YEAR(mf.flow_month) = p_year
       AND NOT EXISTS (SELECT 1 FROM lab_result r
                       WHERE r.facility_id  = p_facility_id
                         AND r.parameter_id = p.parameter_id
                         AND r.qa_status    = 'ACCEPTED'
                         AND r.collected_at >= mf.flow_month
                         AND r.collected_at <  mf.flow_month + INTERVAL 1 MONTH)
     ORDER BY mf.flow_month, p.parameter_code
     LIMIT 1;

    IF v_missing_month IS NOT NULL THEN
        SET v_msg = CONCAT('BR-17: no accepted ', v_missing_param, ' sample for ',
                           DATE_FORMAT(v_missing_month, '%Y-%m'));
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;

    -- Every month needs a rate in effect (BR-13)
    SET v_missing_month = NULL;
    SET v_missing_param = NULL;

    SELECT mf.flow_month, p.parameter_code
      INTO v_missing_month, v_missing_param
      FROM monthly_flow mf
     CROSS JOIN parameter p
     WHERE mf.facility_id = p_facility_id
       AND YEAR(mf.flow_month) = p_year
       AND NOT EXISTS (SELECT 1 FROM surcharge_rate sr
                       WHERE sr.agency_id    = v_agency_id
                         AND sr.parameter_id = p.parameter_id
                         AND sr.effective_from <= mf.flow_month
                         AND (sr.effective_to IS NULL OR sr.effective_to > mf.flow_month))
     ORDER BY mf.flow_month, p.parameter_code
     LIMIT 1;

    IF v_missing_month IS NOT NULL THEN
        SET v_msg = CONCAT('BR-13: no ', v_missing_param, ' rate in effect for ',
                           DATE_FORMAT(v_missing_month, '%Y-%m'));
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;

    -- 4. Header: reuse the open draft, or create a new statement / revision
    IF v_open_id IS NOT NULL THEN
        SET p_statement_id = v_open_id;
        DELETE FROM statement_line WHERE statement_id = p_statement_id;
    ELSE
        INSERT INTO statement (facility_id, statement_year, revision_no, revises_statement_id,
                               revision_reason, status, due_date, prepared_by)
        VALUES (p_facility_id, p_year,
                IF(v_issued_id IS NULL, 0, v_issued_rev + 1),
                v_issued_id,
                IF(v_issued_id IS NULL, NULL, p_revision_reason),
                'DRAFT',
                MAKEDATE(p_year + 1, 1) + INTERVAL v_due_days - 1 DAY,
                p_employee_id);
        SET p_statement_id = LAST_INSERT_ID();
    END IF;

    -- 5. Lines: one per month per parameter, rate and threshold copied (BR-16)
    --    Non-detects count as zero (BR-10).
    INSERT INTO statement_line (statement_id, flow_month, parameter_id, rate_id, flow_mg,
                                avg_conc_mg_l, samples_used, threshold_snapshot,
                                rate_snapshot, line_amount)
    SELECT p_statement_id,
           m.flow_month,
           m.parameter_id,
           sr.rate_id,
           m.flow_mg,
           m.avg_conc,
           m.samples_used,
           sr.threshold_mg_l,
           sr.rate_per_lb,
           fn_surcharge_amount(m.flow_mg, m.avg_conc, sr.threshold_mg_l, sr.rate_per_lb)
      FROM (
            SELECT mf.flow_month,
                   p.parameter_id,
                   ROUND((mf.supply_hcf - mf.deduct_hcf) * 748 / 1000000, 4) AS flow_mg,
                   ROUND(AVG(COALESCE(r.result_mg_l, 0)), 2)                 AS avg_conc,
                   COUNT(*)                                                  AS samples_used
              FROM monthly_flow mf
             CROSS JOIN parameter p
              JOIN lab_result r
                ON r.facility_id  = mf.facility_id
               AND r.parameter_id = p.parameter_id
               AND r.qa_status    = 'ACCEPTED'
               AND r.collected_at >= mf.flow_month
               AND r.collected_at <  mf.flow_month + INTERVAL 1 MONTH
             WHERE mf.facility_id = p_facility_id
               AND YEAR(mf.flow_month) = p_year
             GROUP BY mf.flow_month, p.parameter_id, mf.supply_hcf, mf.deduct_hcf
           ) AS m
      JOIN surcharge_rate sr
        ON sr.agency_id    = v_agency_id
       AND sr.parameter_id = m.parameter_id
       AND sr.effective_from <= m.flow_month
       AND (sr.effective_to IS NULL OR sr.effective_to > m.flow_month);

    UPDATE statement
       SET total_amount = (SELECT COALESCE(SUM(line_amount), 0)
                             FROM statement_line WHERE statement_id = p_statement_id)
     WHERE statement_id = p_statement_id;

    COMMIT;
END$$


-- ---------------------------------------------------------------------
-- PROCEDURE sp_change_statement_status  (BR-17 to BR-21)
-- The only way staff move a statement through its lifecycle.
-- Role checks live here; the allowed transitions live in the trigger.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_change_statement_status(
    IN p_statement_id  INT,
    IN p_new_status    VARCHAR(12),
    IN p_employee_id   INT
)
BEGIN
    DECLARE v_status        VARCHAR(12);
    DECLARE v_facility_id   INT;
    DECLARE v_year          INT;
    DECLARE v_prepared_by   INT;
    DECLARE v_revises_id    INT;
    DECLARE v_role          VARCHAR(10);
    DECLARE v_pe_expires    DATE;
    DECLARE v_required      INT;
    DECLARE v_short_param   VARCHAR(10);
    DECLARE v_short_count   INT;
    DECLARE v_msg           VARCHAR(255);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET @app_employee_id = NULL;
        RESIGNAL;
    END;

    IF p_statement_id IS NULL OR p_new_status IS NULL OR p_employee_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'INPUT: statement, new status and employee are required';
    END IF;

    IF NOT fn_caller_is(p_employee_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'ACCESS: you can only act as your own employee record';
    END IF;

    SELECT e.job_role, g.pe_license_expires INTO v_role, v_pe_expires
      FROM employee e
      LEFT JOIN engineer g ON g.employee_id = e.employee_id
     WHERE e.employee_id = p_employee_id AND e.status = 'ACTIVE';

    IF v_role IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'ACCESS: unknown or inactive employee';
    END IF;

    START TRANSACTION;

    SELECT s.status, s.facility_id, s.statement_year, s.prepared_by, s.revises_statement_id,
           f.samples_per_month
      INTO v_status, v_facility_id, v_year, v_prepared_by, v_revises_id, v_required
      FROM statement s
      JOIN facility f ON f.facility_id = s.facility_id
     WHERE s.statement_id = p_statement_id
     FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'INPUT: unknown statement';
    END IF;

    -- Repeating the same action is a no-op, not an error
    IF v_status = p_new_status THEN
        COMMIT;
    ELSE
        -- Role rules
        IF p_new_status IN ('APPROVED', 'DRAFT') AND v_role <> 'ENGINEER' THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-18: only an engineer can approve or return a statement';
        END IF;

        IF p_new_status IN ('IN_REVIEW', 'ISSUED') AND v_role NOT IN ('ANALYST', 'ENGINEER') THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'ACCESS: only analysts and engineers can submit or issue';
        END IF;

        -- BR-17: at least 90% of required samples, per parameter, before review
        IF p_new_status = 'IN_REVIEW' THEN
            SELECT p.parameter_code, COUNT(r.result_id)
              INTO v_short_param, v_short_count
              FROM parameter p
              LEFT JOIN lab_result r
                ON r.parameter_id = p.parameter_id
               AND r.facility_id  = v_facility_id
               AND r.qa_status    = 'ACCEPTED'
               AND YEAR(r.collected_at) = v_year
             GROUP BY p.parameter_code
            HAVING COUNT(r.result_id) < CEIL(v_required * 12 * 0.9)
             ORDER BY p.parameter_code
             LIMIT 1;

            IF v_short_param IS NOT NULL THEN
                SET v_msg = CONCAT('BR-17: ', v_short_param, ' has ', v_short_count, ' accepted samples; ',
                                   CEIL(v_required * 12 * 0.9), ' required (90%)');
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
            END IF;
        END IF;

        -- BR-18 / BR-19: approval by a different engineer with a current PE license
        IF p_new_status = 'APPROVED' THEN
            IF v_pe_expires IS NULL OR v_pe_expires < CURDATE() THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-18: engineer PE license is missing or has expired';
            END IF;
            IF p_employee_id = v_prepared_by THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-19: the preparer cannot approve their own statement';
            END IF;
        END IF;

        -- BR-21: issuing a revision supersedes the previously issued statement
        IF p_new_status = 'ISSUED' AND v_revises_id IS NOT NULL THEN
            SET @app_employee_id = p_employee_id;
            UPDATE statement SET status = 'SUPERSEDED'
             WHERE statement_id = v_revises_id AND status = 'ISSUED';
        END IF;

        -- The status change itself (transition rules checked by trigger)
        SET @app_employee_id = p_employee_id;
        UPDATE statement
           SET status      = p_new_status,
               approved_by = CASE WHEN p_new_status = 'APPROVED' THEN p_employee_id
                                  WHEN p_new_status = 'DRAFT'    THEN NULL
                                  ELSE approved_by END,
               issued_at   = CASE WHEN p_new_status = 'ISSUED' THEN NOW() ELSE issued_at END
         WHERE statement_id = p_statement_id;

        COMMIT;
    END IF;

    SET @app_employee_id = NULL;
END$$


-- ---------------------------------------------------------------------
-- TRIGGER trg_rate_no_overlap  (BR-13)
-- New rate rows may not overlap an existing period for the same agency + parameter.
-- Rates are insert-only (no UPDATE grant), so INSERT is the only write path.
-- ---------------------------------------------------------------------
CREATE TRIGGER trg_rate_no_overlap
BEFORE INSERT ON surcharge_rate
FOR EACH ROW
BEGIN
    IF EXISTS (SELECT 1 FROM surcharge_rate
               WHERE agency_id    = NEW.agency_id
                 AND parameter_id = NEW.parameter_id
                 AND effective_from < COALESCE(NEW.effective_to, '9999-12-31')
                 AND COALESCE(effective_to, '9999-12-31') > NEW.effective_from) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-13: rate period overlaps an existing rate; close the old rate first';
    END IF;
END$$


-- ---------------------------------------------------------------------
-- TRIGGER trg_statement_before_update  (BR-20, BR-21)
-- Applies to every write path, including direct UPDATEs.
-- ---------------------------------------------------------------------
CREATE TRIGGER trg_statement_before_update
BEFORE UPDATE ON statement
FOR EACH ROW
BEGIN
    DECLARE v_msg VARCHAR(255);

    -- BR-21: issued and superseded statements are read-only,
    -- except the single step ISSUED -> SUPERSEDED.
    IF OLD.status = 'SUPERSEDED'
       OR (OLD.status = 'ISSUED' AND NEW.status <> 'SUPERSEDED') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-21: issued statements cannot be changed; create a revision';
    END IF;

    -- BR-20: allowed transitions only
    IF NEW.status <> OLD.status AND NOT (
           (OLD.status = 'DRAFT'     AND NEW.status = 'IN_REVIEW')
        OR (OLD.status = 'IN_REVIEW' AND NEW.status IN ('APPROVED', 'DRAFT'))
        OR (OLD.status = 'APPROVED'  AND NEW.status = 'ISSUED')
        OR (OLD.status = 'ISSUED'    AND NEW.status = 'SUPERSEDED')
    ) THEN
        SET v_msg = CONCAT('BR-20: status change ', OLD.status, ' -> ', NEW.status, ' is not allowed');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;

    -- Amounts can only change while the statement is a draft
    IF OLD.status <> 'DRAFT' AND NEW.total_amount <> OLD.total_amount THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-21: amounts can only change while the statement is a DRAFT';
    END IF;
END$$


-- History rows (BR-20): one for creation, one for each status change
CREATE TRIGGER trg_statement_after_insert
AFTER INSERT ON statement
FOR EACH ROW
BEGIN
    INSERT INTO statement_status_history (statement_id, old_status, new_status, changed_by, db_user)
    VALUES (NEW.statement_id, NULL, NEW.status, NEW.prepared_by, CURRENT_USER());
END$$

CREATE TRIGGER trg_statement_after_update
AFTER UPDATE ON statement
FOR EACH ROW
BEGIN
    IF NEW.status <> OLD.status THEN
        INSERT INTO statement_status_history (statement_id, old_status, new_status, changed_by, db_user)
        VALUES (NEW.statement_id, OLD.status, NEW.status, @app_employee_id, CURRENT_USER());
    END IF;
END$$


-- Lines can only be changed or removed while their statement is a DRAFT (BR-21)
CREATE TRIGGER trg_line_before_update
BEFORE UPDATE ON statement_line
FOR EACH ROW
BEGIN
    IF (SELECT status FROM statement WHERE statement_id = OLD.statement_id) <> 'DRAFT' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-21: lines of a non-draft statement cannot be changed';
    END IF;
END$$

CREATE TRIGGER trg_line_before_delete
BEFORE DELETE ON statement_line
FOR EACH ROW
BEGIN
    IF (SELECT status FROM statement WHERE statement_id = OLD.statement_id) <> 'DRAFT' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'BR-21: lines of a non-draft statement cannot be deleted';
    END IF;
END$$

DELIMITER ;


-- ---------------------------------------------------------------------
-- VIEW v_statement_readiness  (BR-17, BR-22)
-- For each active facility and each year with flow data: is the data
-- complete, what is the statement status, and is it overdue?
-- ---------------------------------------------------------------------
CREATE VIEW v_statement_readiness AS
WITH years AS (
    SELECT DISTINCT facility_id, YEAR(flow_month) AS statement_year
      FROM monthly_flow
),
flow AS (
    SELECT facility_id, YEAR(flow_month) AS statement_year, COUNT(*) AS flow_months
      FROM monthly_flow
     GROUP BY facility_id, YEAR(flow_month)
),
samples AS (
    SELECT r.facility_id,
           YEAR(r.collected_at) AS statement_year,
           SUM(p.parameter_code = 'BOD') AS bod_samples,
           SUM(p.parameter_code = 'TSS') AS tss_samples
      FROM lab_result r
      JOIN parameter p ON p.parameter_id = r.parameter_id
     WHERE r.qa_status = 'ACCEPTED'
     GROUP BY r.facility_id, YEAR(r.collected_at)
),
latest AS (           -- newest non-superseded revision per facility-year
    SELECT facility_id, statement_year, status, due_date, revision_no,
           ROW_NUMBER() OVER (PARTITION BY facility_id, statement_year
                              ORDER BY revision_no DESC) AS rn
      FROM statement
     WHERE status <> 'SUPERSEDED'
),
current_statement AS (
    SELECT * FROM latest WHERE rn = 1
)
SELECT c.client_name,
       f.facility_name,
       y.statement_year,
       COALESCE(fl.flow_months, 0)                     AS flow_months,
       f.samples_per_month * 12                        AS required_per_parameter,
       COALESCE(s.bod_samples, 0)                      AS bod_samples,
       COALESCE(s.tss_samples, 0)                      AS tss_samples,
       ROUND(100 * LEAST(COALESCE(s.bod_samples, 0), COALESCE(s.tss_samples, 0))
             / (f.samples_per_month * 12), 1)          AS completeness_pct,
       COALESCE(cs.status, 'NOT STARTED')              AS statement_status,
       cs.revision_no,
       COALESCE(cs.due_date,
                MAKEDATE(y.statement_year + 1, 1) + INTERVAL a.due_days - 1 DAY) AS due_date,
       (COALESCE(cs.status, '') <> 'ISSUED'
        AND CURDATE() > COALESCE(cs.due_date,
                MAKEDATE(y.statement_year + 1, 1) + INTERVAL a.due_days - 1 DAY)) AS is_overdue
  FROM years y
  JOIN facility f   ON f.facility_id = y.facility_id
  JOIN client c     ON c.client_id   = f.client_id
  JOIN agency a     ON a.agency_id   = f.agency_id
  LEFT JOIN flow fl ON fl.facility_id = y.facility_id AND fl.statement_year = y.statement_year
  LEFT JOIN samples s ON s.facility_id = y.facility_id AND s.statement_year = y.statement_year
  LEFT JOIN current_statement cs
         ON cs.facility_id = y.facility_id AND cs.statement_year = y.statement_year
 WHERE f.status = 'ACTIVE';
