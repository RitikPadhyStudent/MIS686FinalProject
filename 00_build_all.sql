-- =====================================================================
-- 00_build_all.sql : builds the whole database in one run
-- (01_schema + 02_objects + 03_seed_data). Then run 04_security.sql and 05_tests.sql.
-- =====================================================================

-- =====================================================================
-- Enviro Flow Surcharge Compliance Database
-- 01_schema.sql : tables, keys and constraints
-- DBMS: MySQL 8.0
-- Run order: 01_schema -> 02_objects -> 03_seed_data -> 04_security -> 05_tests
--
-- Delete/update behavior: every foreign key is RESTRICT, on purpose. Deleting a
-- client, facility, lab, rate or employee would orphan or erase compliance and
-- billing history; records are retired with a status column instead. Surrogate
-- keys never change, so ON UPDATE is RESTRICT too. The one exception is
-- statement_line -> statement (ON DELETE CASCADE): lines are part of their
-- statement, and triggers stop lines of a non-draft statement being deleted.
-- =====================================================================

DROP DATABASE IF EXISTS enviroflow;
CREATE DATABASE enviroflow CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE enviroflow;

-- ---------------------------------------------------------------------
-- Reference tables
-- ---------------------------------------------------------------------

CREATE TABLE agency (
    agency_id      INT AUTO_INCREMENT PRIMARY KEY,
    agency_name    VARCHAR(100) NOT NULL UNIQUE,
    due_days       INT NOT NULL DEFAULT 60,            -- statement due N days after year end
    CONSTRAINT ck_agency_due CHECK (due_days BETWEEN 1 AND 365)
);

-- Only parameters the agencies charge for (BOD, TSS) belong in this table.
CREATE TABLE parameter (
    parameter_id    INT AUTO_INCREMENT PRIMARY KEY,
    parameter_code  VARCHAR(10) NOT NULL UNIQUE,       -- BOD, TSS
    parameter_name  VARCHAR(60) NOT NULL,
    max_hold_hours  INT NOT NULL,                      -- max time from collection to analysis
    CONSTRAINT ck_param_hold CHECK (max_hold_hours > 0)
);

-- Rate history. A new row is added when an agency changes its rate;
-- old rows are never edited. Rates always start on the 1st of a month.
CREATE TABLE surcharge_rate (
    rate_id         INT AUTO_INCREMENT PRIMARY KEY,
    agency_id       INT NOT NULL,
    parameter_id    INT NOT NULL,
    effective_from  DATE NOT NULL,
    effective_to    DATE NULL,                         -- NULL = still in effect
    rate_per_lb     DECIMAL(8,4) NOT NULL,             -- USD per pound above threshold
    threshold_mg_l  DECIMAL(8,2) NOT NULL,             -- concentration allowed before charges
    CONSTRAINT fk_rate_agency FOREIGN KEY (agency_id)    REFERENCES agency(agency_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_rate_param  FOREIGN KEY (parameter_id) REFERENCES parameter(parameter_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT uq_rate_start  UNIQUE (agency_id, parameter_id, effective_from),
    CONSTRAINT ck_rate_month  CHECK (DAY(effective_from) = 1),
    CONSTRAINT ck_rate_dates  CHECK (effective_to IS NULL OR effective_to > effective_from),
    CONSTRAINT ck_rate_values CHECK (rate_per_lb > 0 AND threshold_mg_l >= 0)
);

-- ---------------------------------------------------------------------
-- Clients, facilities, staff, labs
-- ---------------------------------------------------------------------

CREATE TABLE client (
    client_id    INT AUTO_INCREMENT PRIMARY KEY,
    client_name  VARCHAR(100) NOT NULL UNIQUE,
    industry     VARCHAR(40)  NOT NULL
);

CREATE TABLE facility (
    facility_id        INT AUTO_INCREMENT PRIMARY KEY,
    client_id          INT NOT NULL,
    agency_id          INT NOT NULL,
    facility_name      VARCHAR(100) NOT NULL,
    permit_number      VARCHAR(30)  NOT NULL UNIQUE,
    permit_expires     DATE NOT NULL,
    samples_per_month  INT NOT NULL,                   -- required by the permit
    status             VARCHAR(10) NOT NULL DEFAULT 'ACTIVE',
    CONSTRAINT fk_fac_client FOREIGN KEY (client_id) REFERENCES client(client_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_fac_agency FOREIGN KEY (agency_id) REFERENCES agency(agency_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT uq_fac_name   UNIQUE (client_id, facility_name),
    CONSTRAINT ck_fac_samples CHECK (samples_per_month BETWEEN 1 AND 31),
    CONSTRAINT ck_fac_status  CHECK (status IN ('ACTIVE', 'INACTIVE'))
);

CREATE TABLE employee (
    employee_id         INT AUTO_INCREMENT PRIMARY KEY,
    full_name           VARCHAR(100) NOT NULL,
    email               VARCHAR(120) NOT NULL UNIQUE,
    job_role            VARCHAR(10)  NOT NULL,         -- subtype discriminator
    db_username         VARCHAR(32)  NULL UNIQUE,      -- MySQL login of this person (if any)
    status              VARCHAR(10)  NOT NULL DEFAULT 'ACTIVE',
    CONSTRAINT uq_emp_role   UNIQUE (employee_id, job_role),   -- lets the subtype FK check the role
    CONSTRAINT ck_emp_role   CHECK (job_role IN ('ANALYST', 'ENGINEER', 'MANAGER')),
    CONSTRAINT ck_emp_status CHECK (status IN ('ACTIVE', 'INACTIVE'))
);

-- Subtype of EMPLOYEE: only engineers hold a PE license.
-- The (employee_id, job_role) foreign key plus the CHECK means a row here can
-- only belong to an employee whose job_role is ENGINEER (disjoint subtype).
CREATE TABLE engineer (
    employee_id         INT PRIMARY KEY,
    job_role            VARCHAR(10) NOT NULL DEFAULT 'ENGINEER',
    pe_license_no       VARCHAR(20) NOT NULL UNIQUE,
    pe_license_expires  DATE NOT NULL,
    CONSTRAINT fk_eng_emp FOREIGN KEY (employee_id, job_role)
        REFERENCES employee (employee_id, job_role) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT ck_eng_is_engineer CHECK (job_role = 'ENGINEER')
);

CREATE TABLE lab (
    lab_id        INT AUTO_INCREMENT PRIMARY KEY,
    lab_name      VARCHAR(100) NOT NULL UNIQUE,
    cert_number   VARCHAR(20)  NOT NULL UNIQUE,
    cert_expires  DATE NOT NULL                        -- results analyzed after this are rejected
);

-- ---------------------------------------------------------------------
-- Lab data (process P2)
-- ---------------------------------------------------------------------

-- One row per result. An amended lab report is loaded as new rows with
-- report_version + 1; the older rows are marked SUPERSEDED, never deleted.
CREATE TABLE lab_result (
    result_id       INT AUTO_INCREMENT PRIMARY KEY,
    lab_id          INT NOT NULL,
    lab_report_no   VARCHAR(30) NOT NULL,
    report_version  INT NOT NULL DEFAULT 1,
    facility_id     INT NOT NULL,
    parameter_id    INT NOT NULL,
    collected_at    DATETIME NOT NULL,
    analyzed_at     DATETIME NOT NULL,
    received_date   DATE NOT NULL,
    result_mg_l     DECIMAL(10,2) NULL,                -- NULL when not detected
    qa_status       VARCHAR(20) NOT NULL,
    entered_by      INT NOT NULL,
    CONSTRAINT fk_res_lab    FOREIGN KEY (lab_id)       REFERENCES lab(lab_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_res_fac    FOREIGN KEY (facility_id)  REFERENCES facility(facility_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_res_param  FOREIGN KEY (parameter_id) REFERENCES parameter(parameter_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_res_emp    FOREIGN KEY (entered_by)   REFERENCES employee(employee_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT uq_res        UNIQUE (lab_id, lab_report_no, report_version,
                                     facility_id, parameter_id, collected_at),
    CONSTRAINT ck_res_ver    CHECK (report_version >= 1),
    CONSTRAINT ck_res_time   CHECK (analyzed_at >= collected_at AND received_date >= DATE(analyzed_at)),
    CONSTRAINT ck_res_value  CHECK (result_mg_l IS NULL OR result_mg_l >= 0),
    CONSTRAINT ck_res_qa     CHECK (qa_status IN ('ACCEPTED', 'REJECTED_HOLD_TIME',
                                                  'REJECTED_CERT', 'SUPERSEDED'))
);

-- Monthly water use reported by the client (from water bills).
-- Discharge = supply - deduct (water that never reaches the sewer).
CREATE TABLE monthly_flow (
    flow_id      INT AUTO_INCREMENT PRIMARY KEY,
    facility_id  INT NOT NULL,
    flow_month   DATE NOT NULL,                        -- always the 1st of the month
    supply_hcf   DECIMAL(10,2) NOT NULL,               -- 1 HCF = 748 gallons
    deduct_hcf   DECIMAL(10,2) NOT NULL DEFAULT 0,
    entered_by   INT NOT NULL,
    CONSTRAINT fk_flow_fac FOREIGN KEY (facility_id) REFERENCES facility(facility_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_flow_emp FOREIGN KEY (entered_by)  REFERENCES employee(employee_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT uq_flow     UNIQUE (facility_id, flow_month),
    CONSTRAINT ck_flow_day CHECK (DAY(flow_month) = 1),
    CONSTRAINT ck_flow_val CHECK (supply_hcf >= 0 AND deduct_hcf >= 0 AND deduct_hcf <= supply_hcf)
);

-- ---------------------------------------------------------------------
-- Statements (process P3)
-- ---------------------------------------------------------------------

CREATE TABLE statement (
    statement_id          INT AUTO_INCREMENT PRIMARY KEY,
    facility_id           INT NOT NULL,
    statement_year        INT NOT NULL,
    revision_no           INT NOT NULL DEFAULT 0,
    revises_statement_id  INT NULL,
    revision_reason       VARCHAR(255) NULL,
    status                VARCHAR(12) NOT NULL DEFAULT 'DRAFT',
    due_date              DATE NOT NULL,
    total_amount          DECIMAL(12,2) NOT NULL DEFAULT 0,
    prepared_by           INT NOT NULL,
    approved_by           INT NULL,
    issued_at             DATETIME NULL,
    -- Helper columns: NULL rows are ignored by UNIQUE, so these allow
    -- at most one working copy and at most one issued copy per facility-year.
    open_flag    TINYINT GENERATED ALWAYS AS
                     (IF(status IN ('DRAFT', 'IN_REVIEW', 'APPROVED'), 1, NULL)) STORED,
    issued_flag  TINYINT GENERATED ALWAYS AS
                     (IF(status = 'ISSUED', 1, NULL)) STORED,
    CONSTRAINT fk_st_fac   FOREIGN KEY (facility_id)          REFERENCES facility(facility_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_st_prev  FOREIGN KEY (revises_statement_id) REFERENCES statement(statement_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_st_prep  FOREIGN KEY (prepared_by)          REFERENCES employee(employee_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_st_appr  FOREIGN KEY (approved_by)          REFERENCES engineer(employee_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT uq_st_rev    UNIQUE (facility_id, statement_year, revision_no),
    CONSTRAINT uq_st_open   UNIQUE (facility_id, statement_year, open_flag),
    CONSTRAINT uq_st_issued UNIQUE (facility_id, statement_year, issued_flag),
    CONSTRAINT ck_st_status CHECK (status IN ('DRAFT', 'IN_REVIEW', 'APPROVED', 'ISSUED', 'SUPERSEDED')),
    CONSTRAINT ck_st_rev    CHECK ((revision_no = 0 AND revises_statement_id IS NULL)
                                OR (revision_no > 0 AND revises_statement_id IS NOT NULL
                                    AND revision_reason IS NOT NULL)),
    CONSTRAINT ck_st_selfok CHECK (approved_by IS NULL OR approved_by <> prepared_by),
    CONSTRAINT ck_st_total  CHECK (total_amount >= 0)
);

-- One line per month per parameter. Rate and threshold are copied (snapshot)
-- so later rate changes never change an existing statement.
CREATE TABLE statement_line (
    line_id             INT AUTO_INCREMENT PRIMARY KEY,
    statement_id        INT NOT NULL,
    flow_month          DATE NOT NULL,
    parameter_id        INT NOT NULL,
    rate_id             INT NOT NULL,
    flow_mg             DECIMAL(12,4) NOT NULL,        -- million gallons discharged
    avg_conc_mg_l       DECIMAL(10,2) NOT NULL,
    samples_used        INT NOT NULL,
    threshold_snapshot  DECIMAL(8,2) NOT NULL,
    rate_snapshot       DECIMAL(8,4) NOT NULL,
    line_amount         DECIMAL(12,2) NOT NULL,
    CONSTRAINT fk_line_st    FOREIGN KEY (statement_id) REFERENCES statement(statement_id)
                             ON UPDATE RESTRICT ON DELETE CASCADE,   -- lines belong to their statement
    CONSTRAINT fk_line_param FOREIGN KEY (parameter_id) REFERENCES parameter(parameter_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_line_rate  FOREIGN KEY (rate_id)      REFERENCES surcharge_rate(rate_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT uq_line       UNIQUE (statement_id, flow_month, parameter_id),
    CONSTRAINT ck_line_vals  CHECK (flow_mg >= 0 AND avg_conc_mg_l >= 0
                                    AND samples_used > 0 AND line_amount >= 0)
);

-- Audit trail. Rows are written only by triggers.
CREATE TABLE statement_status_history (
    history_id    INT AUTO_INCREMENT PRIMARY KEY,
    statement_id  INT NOT NULL,
    old_status    VARCHAR(12) NULL,
    new_status    VARCHAR(12) NOT NULL,
    changed_by    INT NULL,                            -- employee, from @app_employee_id
    db_user       VARCHAR(100) NOT NULL,
    changed_at    DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_hist_st  FOREIGN KEY (statement_id) REFERENCES statement(statement_id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    CONSTRAINT fk_hist_emp FOREIGN KEY (changed_by)   REFERENCES employee(employee_id) ON UPDATE RESTRICT ON DELETE RESTRICT
);

-- ---------------------------------------------------------------------
-- Additional index: monthly lookups of results by facility and parameter
-- (used by sp_generate_statement, the readiness view and analytics).
-- ---------------------------------------------------------------------
CREATE INDEX ix_result_fac_param_date ON lab_result (facility_id, parameter_id, collected_at);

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

-- =====================================================================
-- 03_seed_data.sql : synthetic data, Jan 2024 - Dec 2025 (generated by make_seed.py)
-- All organizations, people, permits and rates are fictional.
-- =====================================================================
USE enviroflow;
SET SESSION sql_safe_updates = 0;   -- MySQL Workbench turns safe-update mode on by default
SET @app_employee_id = NULL;

-- Reference data
INSERT INTO agency (agency_name, due_days) VALUES
  ('Metro Wastewater District', 60),
  ('North County Sanitation Agency', 45);
INSERT INTO parameter (parameter_code, parameter_name, max_hold_hours) VALUES
  ('BOD', 'Biochemical oxygen demand', 48),
  ('TSS', 'Total suspended solids', 168);
INSERT INTO surcharge_rate (agency_id, parameter_id, effective_from, effective_to, rate_per_lb, threshold_mg_l) VALUES
  (1, 1, '2024-01-01', '2025-07-01', 0.3800, 250),
  (1, 1, '2025-07-01', NULL, 0.4200, 250),
  (1, 2, '2024-01-01', '2025-07-01', 0.3000, 250),
  (1, 2, '2025-07-01', NULL, 0.3300, 250),
  (2, 1, '2024-01-01', '2025-01-01', 0.4500, 300),
  (2, 1, '2025-01-01', NULL, 0.4800, 300),
  (2, 2, '2024-01-01', NULL, 0.2800, 300);
INSERT INTO client (client_name, industry) VALUES
  ('Harbor Point Brewing', 'Brewery'),
  ('Mesa Ridge Brewing', 'Brewery'),
  ('Coastline Foods', 'Food processing'),
  ('Sunrise Tortilla Co.', 'Food processing'),
  ('Bayview Dairy', 'Dairy'),
  ('Golden Valley Creamery', 'Dairy'),
  ('CleanCycle Laundry', 'Commercial laundry'),
  ('Pacific Linen Services', 'Commercial laundry'),
  ('Old Town Bakery', 'Bakery'),
  ('Tri-City Meats', 'Meat processing');
INSERT INTO facility (client_id, agency_id, facility_name, permit_number, permit_expires, samples_per_month, status) VALUES
  (1, 1, 'Main Brewery', 'MWD-IW-1001', '2027-12-31', 2, 'ACTIVE'),
  (1, 1, 'Taproom Kitchen', 'MWD-IW-1002', '2027-12-31', 2, 'ACTIVE'),
  (2, 2, 'Production Plant', 'NCSA-IW-2001', '2028-06-30', 2, 'ACTIVE'),
  (3, 1, 'Otay Processing', 'MWD-IW-1003', '2027-06-30', 3, 'ACTIVE'),
  (4, 1, 'Barrio Plant', 'MWD-IW-1004', '2026-12-31', 2, 'ACTIVE'),
  (5, 2, 'Escondido Plant', 'NCSA-IW-2002', '2028-06-30', 3, 'ACTIVE'),
  (6, 2, 'Vista Creamery', 'NCSA-IW-2003', '2027-12-31', 2, 'ACTIVE'),
  (7, 1, 'Kearny Mesa Laundry', 'MWD-IW-1005', '2027-12-31', 2, 'ACTIVE'),
  (8, 2, 'Oceanside Laundry', 'NCSA-IW-2004', '2027-12-31', 2, 'ACTIVE'),
  (9, 1, 'Old Town Bakery', 'MWD-IW-1006', '2026-12-31', 2, 'ACTIVE'),
  (10, 1, 'Chula Vista Plant', 'MWD-IW-1007', '2027-06-30', 2, 'ACTIVE'),
  (3, 2, 'San Marcos Kitchen', 'NCSA-IW-2005', '2025-06-30', 2, 'ACTIVE');
INSERT INTO employee (full_name, email, job_role) VALUES
  ('Maria Lopez', 'mlopez@enviroflow.example', 'ANALYST'),
  ('Kevin Tran', 'ktran@enviroflow.example', 'ANALYST'),
  ('Priya Shah', 'pshah@enviroflow.example', 'ANALYST'),
  ('Daniel Reyes, PE', 'dreyes@enviroflow.example', 'ENGINEER'),
  ('Laura Chen, PE', 'lchen@enviroflow.example', 'ENGINEER'),
  ('Tom Walsh, PE', 'twalsh@enviroflow.example', 'ENGINEER'),
  ('Nadia Haddad', 'nhaddad@enviroflow.example', 'MANAGER');
-- Engineer subtype rows (PE license)
INSERT INTO engineer (employee_id, pe_license_no, pe_license_expires) VALUES
  (4, 'PE-C70548', '2028-06-30'),
  (5, 'PE-C70685', '2027-09-30'),
  (6, 'PE-C70822', '2025-03-31');
INSERT INTO lab (lab_name, cert_number, cert_expires) VALUES
  ('Coastal Environmental Labs', 'ELAP-2841', '2027-06-30'),
  ('Pacific Analytical', 'ELAP-1977', '2025-04-30'),
  ('Inland Water Testing', 'ELAP-3302', '2027-12-31');

-- Monthly water use
INSERT INTO monthly_flow (facility_id, flow_month, supply_hcf, deduct_hcf, entered_by) VALUES
  (1, '2024-01-01', 2168.82, 244.15, 2),
  (1, '2024-02-01', 2034.09, 246.75, 1),
  (1, '2024-03-01', 2325.32, 272.18, 1),
  (1, '2024-04-01', 2225.83, 234.87, 1),
  (1, '2024-05-01', 2600.48, 346.89, 2),
  (1, '2024-06-01', 2599.01, 335.01, 3),
  (1, '2024-07-01', 2891.45, 300.12, 2),
  (1, '2024-08-01', 2957.24, 345.97, 1),
  (1, '2024-09-01', 2825.06, 294.90, 2),
  (1, '2024-10-01', 2338.19, 240.36, 3),
  (1, '2024-11-01', 2339.55, 246.72, 2),
  (1, '2024-12-01', 2266.26, 277.66, 3),
  (1, '2025-01-01', 2162.15, 247.46, 3),
  (1, '2025-02-01', 2309.54, 243.56, 1),
  (1, '2025-03-01', 2432.45, 260.67, 2),
  (1, '2025-04-01', 2556.48, 273.66, 2),
  (1, '2025-05-01', 2619.46, 332.27, 2),
  (1, '2025-06-01', 2575.50, 271.63, 1),
  (1, '2025-07-01', 3096.85, 418.34, 3),
  (1, '2025-08-01', 2887.40, 301.42, 3),
  (1, '2025-09-01', 2693.67, 330.63, 2),
  (1, '2025-10-01', 2619.96, 269.15, 2),
  (1, '2025-11-01', 2343.51, 307.45, 1),
  (1, '2025-12-01', 2373.46, 245.21, 3),
  (2, '2024-01-01', 401.66, 0.00, 1),
  (2, '2024-02-01', 396.87, 0.00, 3),
  (2, '2024-03-01', 450.21, 0.00, 1),
  (2, '2024-04-01', 485.66, 0.00, 3),
  (2, '2024-05-01', 455.29, 0.00, 1),
  (2, '2024-06-01', 507.60, 0.00, 3),
  (2, '2024-07-01', 533.85, 0.00, 3),
  (2, '2024-08-01', 551.27, 0.00, 2),
  (2, '2024-09-01', 468.69, 0.00, 3),
  (2, '2024-10-01', 433.86, 0.00, 3),
  (2, '2024-11-01', 443.16, 0.00, 1),
  (2, '2024-12-01', 435.49, 0.00, 2),
  (2, '2025-01-01', 422.07, 0.00, 3),
  (2, '2025-02-01', 414.56, 0.00, 1),
  (2, '2025-03-01', 427.89, 0.00, 1),
  (2, '2025-04-01', 455.77, 0.00, 3),
  (2, '2025-05-01', 488.15, 0.00, 3),
  (2, '2025-06-01', 559.09, 0.00, 1),
  (2, '2025-07-01', 559.08, 0.00, 3),
  (2, '2025-08-01', 533.64, 0.00, 3),
  (2, '2025-09-01', 500.81, 0.00, 2),
  (2, '2025-10-01', 504.47, 0.00, 3),
  (2, '2025-11-01', 443.29, 0.00, 3),
  (2, '2025-12-01', 446.46, 0.00, 3),
  (3, '2024-01-01', 2644.32, 417.13, 1),
  (3, '2024-02-01', 2570.32, 420.05, 3),
  (3, '2024-03-01', 2882.18, 459.60, 2),
  (3, '2024-04-01', 3230.78, 524.53, 2),
  (3, '2024-05-01', 3285.15, 477.48, 2),
  (3, '2024-06-01', 3459.05, 459.06, 1),
  (3, '2024-07-01', 3634.94, 581.13, 3),
  (3, '2024-08-01', 3539.52, 481.27, 1),
  (3, '2024-09-01', 3137.22, 437.54, 2),
  (3, '2024-10-01', 3330.80, 456.29, 3),
  (3, '2024-11-01', 2984.74, 414.65, 1),
  (3, '2024-12-01', 2896.04, 474.25, 1),
  (3, '2025-01-01', 3092.28, 425.91, 1),
  (3, '2025-02-01', 2596.09, 424.12, 2),
  (3, '2025-03-01', 3017.17, 394.28, 1),
  (3, '2025-04-01', 3081.82, 521.54, 1),
  (3, '2025-05-01', 3118.45, 408.85, 3),
  (3, '2025-06-01', 3348.14, 512.33, 2),
  (3, '2025-07-01', 3643.25, 482.78, 1),
  (3, '2025-08-01', 3624.73, 466.31, 3),
  (3, '2025-09-01', 3669.49, 604.11, 2),
  (3, '2025-10-01', 3206.11, 512.42, 1),
  (3, '2025-11-01', 3033.02, 433.40, 2),
  (3, '2025-12-01', 3013.23, 511.00, 2),
  (4, '2024-01-01', 4343.68, 322.33, 2),
  (4, '2024-02-01', 4627.26, 366.46, 2),
  (4, '2024-03-01', 5053.95, 372.91, 1),
  (4, '2024-04-01', 5209.06, 458.78, 3),
  (4, '2024-05-01', 5885.29, 424.22, 3),
  (4, '2024-06-01', 5546.46, 411.83, 3),
  (4, '2024-07-01', 5655.56, 413.82, 1),
  (4, '2024-08-01', 6043.89, 494.25, 3),
  (4, '2024-09-01', 5318.62, 433.13, 2),
  (4, '2024-10-01', 5343.38, 433.14, 2),
  (4, '2024-11-01', 4771.46, 430.04, 3),
  (4, '2024-12-01', 4877.97, 337.47, 2),
  (4, '2025-01-01', 5168.32, 360.78, 2),
  (4, '2025-02-01', 4890.90, 384.89, 1),
  (4, '2025-03-01', 4700.68, 380.19, 2),
  (4, '2025-04-01', 5252.52, 470.27, 3),
  (4, '2025-05-01', 5781.79, 502.47, 1),
  (4, '2025-06-01', 6462.40, 582.33, 3),
  (4, '2025-07-01', 5907.25, 537.95, 1),
  (4, '2025-08-01', 6424.31, 558.79, 1),
  (4, '2025-09-01', 5510.87, 445.62, 2),
  (4, '2025-10-01', 5481.22, 498.34, 1),
  (4, '2025-11-01', 4820.45, 423.56, 2),
  (4, '2025-12-01', 4578.59, 391.39, 2),
  (5, '2024-01-01', 1388.01, 0.00, 2),
  (5, '2024-02-01', 1410.17, 0.00, 1),
  (5, '2024-03-01', 1629.02, 0.00, 3),
  (5, '2024-04-01', 1481.86, 0.00, 1),
  (5, '2024-05-01', 1787.17, 0.00, 3),
  (5, '2024-06-01', 1888.01, 0.00, 1),
  (5, '2024-07-01', 1943.91, 0.00, 3),
  (5, '2024-08-01', 2010.35, 0.00, 3),
  (5, '2024-09-01', 1620.41, 0.00, 1),
  (5, '2024-10-01', 1660.05, 0.00, 2),
  (5, '2024-11-01', 1546.04, 0.00, 2),
  (5, '2024-12-01', 1356.78, 0.00, 1),
  (5, '2025-01-01', 1498.72, 0.00, 2),
  (5, '2025-02-01', 1559.73, 0.00, 3),
  (5, '2025-03-01', 1560.90, 0.00, 1),
  (5, '2025-04-01', 1629.54, 0.00, 2),
  (5, '2025-05-01', 1632.28, 0.00, 1),
  (5, '2025-06-01', 1906.30, 0.00, 1),
  (5, '2025-07-01', 1979.62, 0.00, 1),
  (5, '2025-08-01', 1902.52, 0.00, 2),
  (5, '2025-09-01', 1717.80, 0.00, 1),
  (5, '2025-10-01', 1734.04, 0.00, 2),
  (5, '2025-12-01', 1456.56, 0.00, 1),
  (6, '2024-01-01', 3698.13, 339.46, 2),
  (6, '2024-02-01', 3755.26, 388.49, 1),
  (6, '2024-03-01', 4195.93, 450.98, 1),
  (6, '2024-04-01', 4413.76, 402.60, 2),
  (6, '2024-05-01', 4588.94, 496.20, 2),
  (6, '2024-06-01', 4948.77, 528.92, 3),
  (6, '2024-07-01', 5062.02, 511.50, 3),
  (6, '2024-08-01', 4660.92, 478.49, 2),
  (6, '2024-09-01', 4662.93, 455.51, 1),
  (6, '2024-10-01', 4056.28, 417.99, 1),
  (6, '2024-11-01', 4131.87, 372.72, 1),
  (6, '2024-12-01', 3897.87, 376.80, 2),
  (6, '2025-01-01', 3611.61, 318.06, 1),
  (6, '2025-02-01', 3860.65, 416.66, 3),
  (6, '2025-03-01', 4312.96, 425.50, 1),
  (6, '2025-04-01', 4057.75, 431.66, 3),
  (6, '2025-05-01', 4507.70, 451.74, 3),
  (6, '2025-06-01', 4409.51, 480.93, 3),
  (6, '2025-07-01', 4719.88, 472.28, 1),
  (6, '2025-08-01', 4820.72, 416.90, 2),
  (6, '2025-09-01', 4647.94, 444.70, 3),
  (6, '2025-10-01', 3981.91, 386.88, 2),
  (6, '2025-11-01', 3705.68, 315.91, 1),
  (6, '2025-12-01', 3833.66, 369.11, 2),
  (7, '2024-01-01', 2036.85, 95.15, 2),
  (7, '2024-02-01', 2042.42, 107.62, 1),
  (7, '2024-03-01', 2096.54, 107.14, 2),
  (7, '2024-04-01', 2322.84, 129.58, 1),
  (7, '2024-05-01', 2371.87, 131.47, 3),
  (7, '2024-06-01', 2625.18, 120.71, 1),
  (7, '2024-07-01', 2508.40, 135.77, 1),
  (7, '2024-08-01', 2446.60, 131.57, 1),
  (7, '2024-09-01', 2283.35, 104.28, 1),
  (7, '2024-10-01', 2210.16, 96.12, 3),
  (7, '2024-11-01', 2097.92, 110.08, 3),
  (7, '2024-12-01', 2091.67, 108.86, 2),
  (7, '2025-01-01', 2171.90, 101.05, 1),
  (7, '2025-02-01', 1890.45, 86.06, 1),
  (7, '2025-03-01', 1982.05, 100.30, 3),
  (7, '2025-04-01', 2118.14, 115.50, 2),
  (7, '2025-05-01', 2311.38, 119.41, 2),
  (7, '2025-06-01', 2687.78, 121.25, 1),
  (7, '2025-07-01', 2564.17, 114.45, 3),
  (7, '2025-08-01', 2729.47, 137.90, 1),
  (7, '2025-09-01', 2322.65, 116.25, 1),
  (7, '2025-10-01', 2146.65, 93.77, 1),
  (7, '2025-11-01', 2200.09, 121.78, 1),
  (7, '2025-12-01', 1941.06, 89.45, 2),
  (8, '2024-01-01', 3438.45, 0.00, 3),
  (8, '2024-02-01', 3245.13, 0.00, 3),
  (8, '2024-03-01', 3542.53, 0.00, 1),
  (8, '2024-04-01', 3771.71, 0.00, 1),
  (8, '2024-05-01', 4029.36, 0.00, 2),
  (8, '2024-06-01', 4234.63, 0.00, 2),
  (8, '2024-07-01', 4426.49, 0.00, 2),
  (8, '2024-08-01', 4002.90, 0.00, 3),
  (8, '2024-09-01', 3690.21, 0.00, 1),
  (8, '2024-10-01', 3653.19, 0.00, 2),
  (8, '2024-11-01', 3611.47, 0.00, 2),
  (8, '2024-12-01', 3375.30, 0.00, 2),
  (8, '2025-01-01', 3256.84, 0.00, 1),
  (8, '2025-02-01', 3062.12, 0.00, 3),
  (8, '2025-03-01', 3283.64, 0.00, 3),
  (8, '2025-04-01', 3564.45, 0.00, 3),
  (8, '2025-05-01', 3696.20, 0.00, 3),
  (8, '2025-06-01', 3989.77, 0.00, 1),
  (8, '2025-07-01', 4358.39, 0.00, 1),
  (8, '2025-08-01', 4618.25, 0.00, 3),
  (8, '2025-09-01', 4167.03, 0.00, 1),
  (8, '2025-10-01', 3747.52, 0.00, 1),
  (8, '2025-11-01', 3586.53, 0.00, 3),
  (8, '2025-12-01', 3289.82, 0.00, 1),
  (9, '2024-01-01', 2532.79, 0.00, 2),
  (9, '2024-02-01', 2396.59, 0.00, 1),
  (9, '2024-03-01', 2813.45, 0.00, 2),
  (9, '2024-04-01', 2789.56, 0.00, 3),
  (9, '2024-05-01', 3270.22, 0.00, 2),
  (9, '2024-06-01', 3284.99, 0.00, 3),
  (9, '2024-07-01', 3688.77, 0.00, 1),
  (9, '2024-08-01', 3224.42, 0.00, 2),
  (9, '2024-09-01', 2941.66, 0.00, 1),
  (9, '2024-10-01', 2927.20, 0.00, 1),
  (9, '2024-11-01', 2713.46, 0.00, 1),
  (9, '2024-12-01', 2786.27, 0.00, 1),
  (9, '2025-01-01', 2877.42, 0.00, 1),
  (9, '2025-02-01', 2751.31, 0.00, 2),
  (9, '2025-03-01', 2988.14, 0.00, 3),
  (9, '2025-04-01', 3131.78, 0.00, 2),
  (9, '2025-05-01', 3012.97, 0.00, 1),
  (9, '2025-06-01', 3525.36, 0.00, 2),
  (9, '2025-07-01', 3472.61, 0.00, 2),
  (9, '2025-08-01', 3774.95, 0.00, 1),
  (9, '2025-09-01', 3347.27, 0.00, 2),
  (9, '2025-10-01', 2833.56, 0.00, 3),
  (9, '2025-11-01', 2626.90, 0.00, 2),
  (9, '2025-12-01', 2606.63, 0.00, 2),
  (10, '2024-01-01', 637.25, 0.00, 3),
  (10, '2024-02-01', 659.85, 0.00, 3),
  (10, '2024-03-01', 648.59, 0.00, 3),
  (10, '2024-04-01', 717.64, 0.00, 2),
  (10, '2024-05-01', 767.40, 0.00, 3),
  (10, '2024-06-01', 724.14, 0.00, 2),
  (10, '2024-07-01', 892.04, 0.00, 2),
  (10, '2024-08-01', 845.29, 0.00, 3),
  (10, '2024-09-01', 772.20, 0.00, 3),
  (10, '2024-10-01', 721.62, 0.00, 1),
  (10, '2024-11-01', 677.84, 0.00, 2),
  (10, '2024-12-01', 656.38, 0.00, 1),
  (10, '2025-01-01', 613.45, 0.00, 2),
  (10, '2025-02-01', 596.67, 0.00, 1),
  (10, '2025-03-01', 734.02, 0.00, 3),
  (10, '2025-04-01', 760.13, 0.00, 3),
  (10, '2025-05-01', 728.95, 0.00, 1),
  (10, '2025-06-01', 864.23, 0.00, 3),
  (10, '2025-07-01', 879.22, 0.00, 2),
  (10, '2025-08-01', 796.56, 0.00, 2),
  (10, '2025-09-01', 762.33, 0.00, 1),
  (10, '2025-10-01', 724.54, 0.00, 3),
  (10, '2025-11-01', 670.05, 0.00, 3),
  (10, '2025-12-01', 639.26, 0.00, 1),
  (11, '2024-01-01', 2981.55, 154.06, 1),
  (11, '2024-02-01', 2942.13, 188.50, 2),
  (11, '2024-03-01', 3307.77, 189.17, 1),
  (11, '2024-04-01', 3140.71, 199.79, 1),
  (11, '2024-05-01', 3674.93, 201.64, 3),
  (11, '2024-06-01', 3567.63, 199.47, 3),
  (11, '2024-07-01', 3807.13, 255.01, 1),
  (11, '2024-08-01', 4173.47, 239.56, 1),
  (11, '2024-09-01', 3387.15, 180.68, 1),
  (11, '2024-10-01', 3245.67, 219.82, 3),
  (11, '2024-11-01', 3383.52, 216.60, 3),
  (11, '2024-12-01', 2869.60, 167.76, 1),
  (11, '2025-01-01', 3027.19, 154.74, 1),
  (11, '2025-02-01', 2938.81, 185.26, 3),
  (11, '2025-03-01', 2991.54, 180.11, 3),
  (11, '2025-04-01', 3352.38, 180.57, 2),
  (11, '2025-05-01', 3754.23, 218.34, 1),
  (11, '2025-06-01', 3634.84, 186.46, 1),
  (11, '2025-07-01', 4119.64, 230.46, 3),
  (11, '2025-08-01', 4306.05, 222.71, 1),
  (11, '2025-09-01', 3688.92, 193.47, 3),
  (11, '2025-10-01', 3459.31, 226.02, 1),
  (11, '2025-11-01', 3037.48, 202.04, 3),
  (11, '2025-12-01', 2998.85, 163.11, 3),
  (12, '2024-01-01', 1124.22, 0.00, 1),
  (12, '2024-02-01', 1112.71, 0.00, 3),
  (12, '2024-03-01', 1076.87, 0.00, 1),
  (12, '2024-04-01', 1233.19, 0.00, 2),
  (12, '2024-05-01', 1166.31, 0.00, 3),
  (12, '2024-06-01', 1317.55, 0.00, 2),
  (12, '2024-07-01', 1307.77, 0.00, 2),
  (12, '2024-08-01', 1516.47, 0.00, 2),
  (12, '2024-09-01', 1308.60, 0.00, 1),
  (12, '2024-10-01', 1220.15, 0.00, 3),
  (12, '2024-11-01', 1180.67, 0.00, 2),
  (12, '2024-12-01', 1109.71, 0.00, 1),
  (12, '2025-01-01', 1155.00, 0.00, 2),
  (12, '2025-02-01', 1064.24, 0.00, 1),
  (12, '2025-03-01', 1188.61, 0.00, 1),
  (12, '2025-04-01', 1282.09, 0.00, 3),
  (12, '2025-05-01', 1265.74, 0.00, 1),
  (12, '2025-06-01', 1480.98, 0.00, 3);

-- 2024 lab results (QA status decided by sp_add_lab_result)
SET TIMESTAMP = 1736931600;  -- 2025-01-15 09:00
CALL sp_add_lab_result(1, 'CEL-24001', 1, '2024-01-14', 3, 1, 'BOD', '2024-01-05 08:15', '2024-01-06 12:25', 2036.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24001', 1, '2024-01-14', 3, 1, 'TSS', '2024-01-05 08:15', '2024-01-07 09:37', 659.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24002', 1, '2024-01-31', 1, 1, 'BOD', '2024-01-24 09:30', '2024-01-24 16:10', 1891.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24002', 1, '2024-01-31', 1, 1, 'TSS', '2024-01-24 09:30', '2024-01-24 17:09', 681.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24003', 1, '2024-02-13', 1, 1, 'BOD', '2024-02-08 08:15', '2024-02-09 12:53', 2148.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24003', 1, '2024-02-13', 1, 1, 'TSS', '2024-02-08 08:15', '2024-02-10 09:13', 505.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24004', 1, '2024-02-24', 1, 1, 'BOD', '2024-02-15 08:30', '2024-02-15 21:25', 1608.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24004', 1, '2024-02-24', 1, 1, 'TSS', '2024-02-15 08:30', '2024-02-16 10:56', 677.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24005', 1, '2024-03-19', 1, 1, 'BOD', '2024-03-11 08:30', '2024-03-12 09:48', 1954.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24005', 1, '2024-03-19', 1, 1, 'TSS', '2024-03-11 08:30', '2024-03-13 02:11', 700.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24006', 1, '2024-03-27', 1, 1, 'BOD', '2024-03-16 09:15', '2024-03-17 08:02', 1449.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24006', 1, '2024-03-27', 1, 1, 'TSS', '2024-03-16 09:15', '2024-03-19 01:52', 658.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24007', 1, '2024-04-08', 3, 1, 'BOD', '2024-04-04 08:00', '2024-04-04 15:27', 1541.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24007', 1, '2024-04-08', 3, 1, 'TSS', '2024-04-04 08:00', '2024-04-05 09:44', 658.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24008', 1, '2024-05-04', 1, 1, 'BOD', '2024-04-24 08:00', '2024-04-24 20:18', 1595.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24008', 1, '2024-05-04', 1, 1, 'TSS', '2024-04-24 08:00', '2024-04-26 19:34', 784.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24009', 1, '2024-05-07', 2, 1, 'BOD', '2024-05-03 09:00', '2024-05-03 17:00', 2056.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24009', 1, '2024-05-07', 2, 1, 'TSS', '2024-05-03 09:00', '2024-05-03 16:16', 534.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24010', 1, '2024-05-19', 1, 1, 'BOD', '2024-05-15 08:15', '2024-05-16 11:51', 1591.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24010', 1, '2024-05-19', 1, 1, 'TSS', '2024-05-15 08:15', '2024-05-16 04:17', 660.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24011', 1, '2024-06-21', 2, 1, 'BOD', '2024-06-16 09:15', '2024-06-16 15:50', 1703.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24011', 1, '2024-06-21', 2, 1, 'TSS', '2024-06-16 09:15', '2024-06-18 19:15', 584.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24012', 1, '2024-07-02', 2, 1, 'BOD', '2024-06-25 07:15', '2024-06-26 11:21', 2239.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24012', 1, '2024-07-02', 2, 1, 'TSS', '2024-06-25 07:15', '2024-06-27 19:58', 507.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24013', 1, '2024-07-14', 1, 1, 'BOD', '2024-07-08 09:15', '2024-07-09 12:12', 1546.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24013', 1, '2024-07-14', 1, 1, 'TSS', '2024-07-08 09:15', '2024-07-10 06:51', 621.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24014', 1, '2024-07-18', 3, 1, 'BOD', '2024-07-13 08:00', '2024-07-14 11:41', 2033.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24014', 1, '2024-07-18', 3, 1, 'TSS', '2024-07-13 08:00', '2024-07-15 22:21', 583.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24015', 1, '2024-08-12', 2, 1, 'BOD', '2024-08-05 08:00', '2024-08-05 18:07', 2331.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24015', 1, '2024-08-12', 2, 1, 'TSS', '2024-08-05 08:00', '2024-08-08 01:46', 807.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24016', 1, '2024-08-19', 1, 1, 'BOD', '2024-08-11 08:15', '2024-08-13 16:21', 2185.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24016', 1, '2024-08-19', 1, 1, 'TSS', '2024-08-11 08:15', '2024-08-13 11:40', 643.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24017', 1, '2024-09-18', 1, 1, 'BOD', '2024-09-11 09:00', '2024-09-11 18:23', 1955.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24017', 1, '2024-09-18', 1, 1, 'TSS', '2024-09-11 09:00', '2024-09-12 01:04', 795.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24018', 1, '2024-09-22', 3, 1, 'BOD', '2024-09-18 09:15', '2024-09-19 07:32', 1713.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24018', 1, '2024-09-22', 3, 1, 'TSS', '2024-09-18 09:15', '2024-09-19 12:24', 527.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24019', 1, '2024-10-30', 2, 1, 'BOD', '2024-10-19 07:00', '2024-10-20 12:19', 1700.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24019', 1, '2024-10-30', 2, 1, 'TSS', '2024-10-19 07:00', '2024-10-21 15:51', 522.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24020', 1, '2024-11-01', 3, 1, 'BOD', '2024-10-25 08:15', '2024-10-25 14:02', 2084.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24020', 1, '2024-11-01', 3, 1, 'TSS', '2024-10-25 08:15', '2024-10-27 12:04', 780.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24021', 1, '2024-11-11', 1, 1, 'BOD', '2024-11-06 08:00', '2024-11-07 08:29', 1650.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24021', 1, '2024-11-11', 1, 1, 'TSS', '2024-11-06 08:00', '2024-11-08 01:20', 613.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24022', 1, '2024-11-16', 3, 1, 'BOD', '2024-11-10 08:00', '2024-11-11 04:09', 2008.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24022', 1, '2024-11-16', 3, 1, 'TSS', '2024-11-10 08:00', '2024-11-10 17:22', 610.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24023', 1, '2024-12-14', 2, 1, 'BOD', '2024-12-05 08:15', '2024-12-06 09:52', 1661.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24023', 1, '2024-12-14', 2, 1, 'TSS', '2024-12-05 08:15', '2024-12-05 20:26', 574.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24024', 1, '2024-12-30', 2, 1, 'BOD', '2024-12-19 08:30', '2024-12-19 15:43', 1768.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24024', 1, '2024-12-30', 2, 1, 'TSS', '2024-12-19 08:30', '2024-12-20 07:06', 500.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24049', 1, '2024-01-14', 1, 2, 'BOD', '2024-01-10 09:00', '2024-01-10 15:57', 540.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24049', 1, '2024-01-14', 1, 2, 'TSS', '2024-01-10 09:00', '2024-01-11 08:59', 395.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24050', 1, '2024-01-31', 1, 2, 'BOD', '2024-01-24 09:00', '2024-01-25 07:56', 717.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24050', 1, '2024-01-31', 1, 2, 'TSS', '2024-01-24 09:00', '2024-01-25 18:42', 374.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24051', 1, '2024-02-28', 1, 2, 'BOD', '2024-02-21 09:15', '2024-02-22 12:03', 797.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24051', 1, '2024-02-28', 1, 2, 'TSS', '2024-02-21 09:15', '2024-02-24 00:07', 310.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24052', 1, '2024-03-06', 2, 2, 'BOD', '2024-02-25 08:30', '2024-02-25 23:08', 563.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24052', 1, '2024-03-06', 2, 2, 'TSS', '2024-02-25 08:30', '2024-02-26 21:40', 349.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24053', 1, '2024-03-29', 3, 2, 'BOD', '2024-03-17 09:15', '2024-03-18 12:35', 528.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24053', 1, '2024-03-29', 3, 2, 'TSS', '2024-03-17 09:15', '2024-03-20 07:26', 454.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24054', 1, '2024-03-22', 2, 2, 'BOD', '2024-03-18 08:30', '2024-03-18 22:49', 615.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24054', 1, '2024-03-22', 2, 2, 'TSS', '2024-03-18 08:30', '2024-03-19 02:51', 382.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24055', 1, '2024-04-23', 3, 2, 'BOD', '2024-04-11 09:15', '2024-04-12 09:20', 826.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24055', 1, '2024-04-23', 3, 2, 'TSS', '2024-04-11 09:15', '2024-04-13 03:30', 468.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24056', 1, '2024-04-30', 1, 2, 'BOD', '2024-04-23 09:00', '2024-04-24 11:03', 612.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24056', 1, '2024-04-30', 1, 2, 'TSS', '2024-04-23 09:00', '2024-04-24 20:53', 343.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24057', 1, '2024-05-15', 3, 2, 'BOD', '2024-05-10 09:15', '2024-05-10 17:32', 823.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24057', 1, '2024-05-15', 3, 2, 'TSS', '2024-05-10 09:15', '2024-05-11 09:37', 313.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24058', 1, '2024-05-21', 3, 2, 'BOD', '2024-05-13 08:00', '2024-05-14 06:33', 587.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24058', 1, '2024-05-21', 3, 2, 'TSS', '2024-05-13 08:00', '2024-05-14 14:35', 355.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24059', 1, '2024-06-13', 3, 2, 'BOD', '2024-06-03 09:15', '2024-06-03 15:24', 789.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24059', 1, '2024-06-13', 3, 2, 'TSS', '2024-06-03 09:15', '2024-06-04 06:27', 392.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24060', 1, '2024-06-24', 3, 2, 'BOD', '2024-06-14 08:15', '2024-06-14 12:41', 867.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24060', 1, '2024-06-24', 3, 2, 'TSS', '2024-06-14 08:15', '2024-06-15 00:14', 393.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24061', 1, '2024-07-25', 1, 2, 'BOD', '2024-07-18 09:30', '2024-07-19 03:43', 707.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24061', 1, '2024-07-25', 1, 2, 'TSS', '2024-07-18 09:30', '2024-07-18 16:33', 399.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24062', 1, '2024-07-31', 2, 2, 'BOD', '2024-07-22 07:00', '2024-07-22 17:03', 836.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24062', 1, '2024-07-31', 2, 2, 'TSS', '2024-07-22 07:00', '2024-07-24 00:39', 368.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24063', 1, '2024-08-11', 2, 2, 'BOD', '2024-08-04 07:00', '2024-08-05 03:37', 842.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24063', 1, '2024-08-11', 2, 2, 'TSS', '2024-08-04 07:00', '2024-08-07 06:45', 440.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24064', 1, '2024-08-23', 2, 2, 'BOD', '2024-08-13 08:15', '2024-08-14 11:16', 569.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24064', 1, '2024-08-23', 2, 2, 'TSS', '2024-08-13 08:15', '2024-08-13 17:15', 485.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24065', 1, '2024-09-17', 3, 2, 'BOD', '2024-09-06 08:30', '2024-09-07 06:40', 571.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24065', 1, '2024-09-17', 3, 2, 'TSS', '2024-09-06 08:30', '2024-09-08 00:27', 437.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24066', 1, '2024-09-30', 2, 2, 'BOD', '2024-09-23 09:30', '2024-09-24 04:18', 853.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24066', 1, '2024-09-30', 2, 2, 'TSS', '2024-09-23 09:30', '2024-09-25 19:30', 464.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24067', 1, '2024-10-22', 3, 2, 'BOD', '2024-10-12 08:15', '2024-10-13 01:19', 558.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24067', 1, '2024-10-22', 3, 2, 'TSS', '2024-10-12 08:15', '2024-10-14 02:35', 432.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24068', 1, '2024-11-01', 3, 2, 'BOD', '2024-10-24 08:15', '2024-10-24 17:32', 699.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24068', 1, '2024-11-01', 3, 2, 'TSS', '2024-10-24 08:15', '2024-10-25 15:53', 304.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24069', 1, '2024-11-08', 1, 2, 'BOD', '2024-11-04 07:00', '2024-11-04 12:13', 761.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24069', 1, '2024-11-08', 1, 2, 'TSS', '2024-11-04 07:00', '2024-11-04 21:45', 325.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24070', 1, '2024-11-16', 1, 2, 'BOD', '2024-11-09 09:00', '2024-11-10 13:10', 837.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24070', 1, '2024-11-16', 1, 2, 'TSS', '2024-11-09 09:00', '2024-11-11 08:23', 456.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24071', 1, '2024-12-28', 3, 2, 'BOD', '2024-12-19 08:15', '2024-12-20 06:28', 630.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24071', 1, '2024-12-28', 3, 2, 'TSS', '2024-12-19 08:15', '2024-12-19 18:10', 429.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24072', 1, '2024-12-28', 2, 2, 'BOD', '2024-12-23 08:15', '2024-12-24 03:32', 558.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24072', 1, '2024-12-28', 2, 2, 'TSS', '2024-12-23 08:15', '2024-12-25 20:53', 402.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7001', 1, '2024-01-26', 1, 3, 'BOD', '2024-01-16 07:30', '2024-01-16 19:01', 2490.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7001', 1, '2024-01-26', 1, 3, 'TSS', '2024-01-16 07:30', '2024-01-17 01:58', 913.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7002', 1, '2024-02-03', 2, 3, 'BOD', '2024-01-22 09:30', '2024-01-23 09:30', 2253.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7002', 1, '2024-02-03', 2, 3, 'TSS', '2024-01-22 09:30', '2024-01-24 18:41', 630.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7003', 1, '2024-02-16', 1, 3, 'BOD', '2024-02-06 08:15', '2024-02-07 07:07', 2199.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7003', 1, '2024-02-16', 1, 3, 'TSS', '2024-02-06 08:15', '2024-02-08 12:06', 641.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7004', 1, '2024-02-14', 1, 3, 'BOD', '2024-02-10 09:15', '2024-02-10 21:30', 1971.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7004', 1, '2024-02-14', 1, 3, 'TSS', '2024-02-10 09:15', '2024-02-11 10:27', 797.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7005', 1, '2024-03-24', 3, 3, 'BOD', '2024-03-15 07:00', '2024-03-15 11:05', 2143.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7005', 1, '2024-03-24', 3, 3, 'TSS', '2024-03-15 07:00', '2024-03-17 20:29', 910.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7006', 1, '2024-03-26', 3, 3, 'BOD', '2024-03-17 07:30', '2024-03-17 22:06', 1744.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7006', 1, '2024-03-26', 3, 3, 'TSS', '2024-03-17 07:30', '2024-03-19 05:12', 814.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7007', 1, '2024-04-07', 1, 3, 'BOD', '2024-04-03 08:15', '2024-04-04 08:02', 2852.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7007', 1, '2024-04-07', 1, 3, 'TSS', '2024-04-03 08:15', '2024-04-04 01:50', 778.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7008', 1, '2024-05-06', 2, 3, 'BOD', '2024-04-24 08:15', '2024-04-26 13:49', 2057.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7008', 1, '2024-05-06', 2, 3, 'TSS', '2024-04-24 08:15', '2024-04-26 13:41', 927.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7009', 1, '2024-05-14', 3, 3, 'BOD', '2024-05-05 08:30', '2024-05-05 20:05', 1750.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7009', 1, '2024-05-14', 3, 3, 'TSS', '2024-05-05 08:30', '2024-05-06 04:36', 986.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7010', 1, '2024-06-01', 1, 3, 'BOD', '2024-05-24 07:00', '2024-05-24 17:22', 1754.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7010', 1, '2024-06-01', 1, 3, 'TSS', '2024-05-24 07:00', '2024-05-25 05:00', 657.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7011', 1, '2024-06-24', 3, 3, 'BOD', '2024-06-14 09:00', '2024-06-15 05:05', 2695.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7011', 1, '2024-06-24', 3, 3, 'TSS', '2024-06-14 09:00', '2024-06-15 00:24', 887.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7012', 1, '2024-07-02', 2, 3, 'BOD', '2024-06-21 08:15', '2024-06-21 13:34', 2333.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7012', 1, '2024-07-02', 2, 3, 'TSS', '2024-06-21 08:15', '2024-06-22 12:20', 844.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7013', 1, '2024-07-17', 2, 3, 'BOD', '2024-07-08 09:30', '2024-07-09 01:59', 2165.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7013', 1, '2024-07-17', 2, 3, 'TSS', '2024-07-08 09:30', '2024-07-09 02:03', 690.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7014', 1, '2024-07-13', 3, 3, 'BOD', '2024-07-09 08:30', '2024-07-10 01:02', 2879.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7014', 1, '2024-07-13', 3, 3, 'TSS', '2024-07-09 08:30', '2024-07-10 16:52', 964.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7015', 1, '2024-08-28', 3, 3, 'BOD', '2024-08-19 09:30', '2024-08-20 01:38', 2018.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7015', 1, '2024-08-28', 3, 3, 'TSS', '2024-08-19 09:30', '2024-08-22 01:24', 1028.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7016', 1, '2024-09-05', 2, 3, 'BOD', '2024-08-26 08:15', '2024-08-27 13:31', 1886.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7016', 1, '2024-09-05', 2, 3, 'TSS', '2024-08-26 08:15', '2024-08-27 01:24', 853.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7017', 1, '2024-09-13', 3, 3, 'BOD', '2024-09-03 09:30', '2024-09-03 18:31', 2803.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7017', 1, '2024-09-13', 3, 3, 'TSS', '2024-09-03 09:30', '2024-09-05 16:36', 759.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7018', 1, '2024-10-01', 3, 3, 'BOD', '2024-09-23 07:15', '2024-09-23 18:28', 1881.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7018', 1, '2024-10-01', 3, 3, 'TSS', '2024-09-23 07:15', '2024-09-25 06:15', 633.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7019', 1, '2024-10-13', 1, 3, 'BOD', '2024-10-04 08:00', '2024-10-04 18:11', 1767.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7019', 1, '2024-10-13', 1, 3, 'TSS', '2024-10-04 08:00', '2024-10-06 00:18', 914.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7020', 1, '2024-10-27', 3, 3, 'BOD', '2024-10-17 07:15', '2024-10-17 13:16', 2207.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7020', 1, '2024-10-27', 3, 3, 'TSS', '2024-10-17 07:15', '2024-10-20 04:41', 705.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7021', 1, '2024-11-23', 2, 3, 'BOD', '2024-11-18 09:30', '2024-11-19 07:41', 2801.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7021', 1, '2024-11-23', 2, 3, 'TSS', '2024-11-18 09:30', '2024-11-19 22:31', 645.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7022', 1, '2024-12-01', 1, 3, 'BOD', '2024-11-21 07:15', '2024-11-22 08:17', 2157.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7022', 1, '2024-12-01', 1, 3, 'TSS', '2024-11-21 07:15', '2024-11-24 02:43', 647.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7023', 1, '2024-12-11', 3, 3, 'BOD', '2024-12-05 08:15', '2024-12-06 04:23', 2330.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7023', 1, '2024-12-11', 3, 3, 'TSS', '2024-12-05 08:15', '2024-12-06 07:39', 786.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7024', 1, '2024-12-31', 3, 3, 'BOD', '2024-12-21 07:30', '2024-12-21 14:43', 2784.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7024', 1, '2024-12-31', 3, 3, 'TSS', '2024-12-21 07:30', '2024-12-22 16:26', 615.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24097', 1, '2024-01-11', 1, 4, 'BOD', '2024-01-03 09:15', '2024-01-04 12:42', 1175.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24097', 1, '2024-01-11', 1, 4, 'TSS', '2024-01-03 09:15', '2024-01-06 03:32', 804.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24098', 1, '2024-01-16', 3, 4, 'BOD', '2024-01-09 07:30', '2024-01-09 17:48', 1526.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24098', 1, '2024-01-16', 3, 4, 'TSS', '2024-01-09 07:30', '2024-01-11 03:35', 1051.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24099', 1, '2024-01-21', 3, 4, 'BOD', '2024-01-11 08:15', '2024-01-12 10:55', 1268.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24099', 1, '2024-01-21', 3, 4, 'TSS', '2024-01-11 08:15', '2024-01-13 04:23', 962.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24100', 1, '2024-02-13', 3, 4, 'BOD', '2024-02-06 07:15', '2024-02-07 12:10', 1124.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24100', 1, '2024-02-13', 3, 4, 'TSS', '2024-02-06 07:15', '2024-02-08 20:20', 1066.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24101', 1, '2024-02-19', 2, 4, 'BOD', '2024-02-13 07:30', '2024-02-13 16:48', 1087.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24101', 1, '2024-02-19', 2, 4, 'TSS', '2024-02-13 07:30', '2024-02-13 18:35', 848.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24102', 1, '2024-03-01', 2, 4, 'BOD', '2024-02-18 09:15', '2024-02-20 19:56', 1273.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24102', 1, '2024-03-01', 2, 4, 'TSS', '2024-02-18 09:15', '2024-02-20 02:07', 1047.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24103', 1, '2024-03-28', 1, 4, 'BOD', '2024-03-22 09:30', '2024-03-23 01:01', 1070.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24103', 1, '2024-03-28', 1, 4, 'TSS', '2024-03-22 09:30', '2024-03-22 20:34', 972.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24104', 1, '2024-03-27', 3, 4, 'BOD', '2024-03-23 08:00', '2024-03-23 14:26', 1055.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24104', 1, '2024-03-27', 3, 4, 'TSS', '2024-03-23 08:00', '2024-03-23 17:18', 1014.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24105', 1, '2024-04-06', 1, 4, 'BOD', '2024-03-26 07:15', '2024-03-26 17:37', 1530.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24105', 1, '2024-04-06', 1, 4, 'TSS', '2024-03-26 07:15', '2024-03-29 05:20', 965.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24106', 1, '2024-04-11', 2, 4, 'BOD', '2024-04-04 07:30', '2024-04-05 03:17', 1304.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24106', 1, '2024-04-11', 2, 4, 'TSS', '2024-04-04 07:30', '2024-04-07 00:53', 1116.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24107', 1, '2024-04-18', 3, 4, 'BOD', '2024-04-13 08:30', '2024-04-14 14:05', 1466.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24107', 1, '2024-04-18', 3, 4, 'TSS', '2024-04-13 08:30', '2024-04-15 04:14', 1121.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24108', 1, '2024-05-06', 3, 4, 'BOD', '2024-04-26 08:00', '2024-04-26 13:54', 1085.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24108', 1, '2024-05-06', 3, 4, 'TSS', '2024-04-26 08:00', '2024-04-29 00:08', 733.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24109', 1, '2024-05-09', 2, 4, 'BOD', '2024-05-04 07:30', '2024-05-05 04:07', 1414.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24109', 1, '2024-05-09', 2, 4, 'TSS', '2024-05-04 07:30', '2024-05-05 07:16', 987.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24110', 1, '2024-05-25', 2, 4, 'BOD', '2024-05-14 07:15', '2024-05-14 21:31', 1589.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24110', 1, '2024-05-25', 2, 4, 'TSS', '2024-05-14 07:15', '2024-05-15 02:43', 963.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24111', 1, '2024-06-01', 1, 4, 'BOD', '2024-05-25 09:00', '2024-05-26 14:06', 1481.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24111', 1, '2024-06-01', 1, 4, 'TSS', '2024-05-25 09:00', '2024-05-26 21:00', 757.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24112', 1, '2024-06-14', 1, 4, 'BOD', '2024-06-10 09:15', '2024-06-10 19:41', 1052.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24112', 1, '2024-06-14', 1, 4, 'TSS', '2024-06-10 09:15', '2024-06-10 23:04', 772.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24113', 1, '2024-06-25', 3, 4, 'BOD', '2024-06-15 08:00', '2024-06-15 17:16', 1223.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24113', 1, '2024-06-25', 3, 4, 'TSS', '2024-06-15 08:00', '2024-06-16 10:38', 847.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24114', 1, '2024-06-25', 1, 4, 'BOD', '2024-06-18 09:15', '2024-06-19 08:06', 1180.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24114', 1, '2024-06-25', 1, 4, 'TSS', '2024-06-18 09:15', '2024-06-18 22:12', 1016.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24115', 1, '2024-07-12', 3, 4, 'BOD', '2024-07-08 08:30', '2024-07-09 02:00', 1471.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24115', 1, '2024-07-12', 3, 4, 'TSS', '2024-07-08 08:30', '2024-07-08 14:45', 990.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24116', 1, '2024-07-22', 1, 4, 'BOD', '2024-07-12 09:15', '2024-07-13 06:18', 1618.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24116', 1, '2024-07-22', 1, 4, 'TSS', '2024-07-12 09:15', '2024-07-15 03:16', 973.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24117', 1, '2024-07-18', 3, 4, 'BOD', '2024-07-13 09:15', '2024-07-14 00:50', 1310.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24117', 1, '2024-07-18', 3, 4, 'TSS', '2024-07-13 09:15', '2024-07-14 04:47', 720.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24118', 1, '2024-08-19', 1, 4, 'BOD', '2024-08-09 07:15', '2024-08-10 04:56', 1246.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24118', 1, '2024-08-19', 1, 4, 'TSS', '2024-08-09 07:15', '2024-08-10 13:14', 744.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24119', 1, '2024-08-19', 3, 4, 'BOD', '2024-08-14 09:30', '2024-08-15 03:17', 1468.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24119', 1, '2024-08-19', 3, 4, 'TSS', '2024-08-14 09:30', '2024-08-15 18:57', 902.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24120', 1, '2024-08-25', 2, 4, 'BOD', '2024-08-15 08:30', '2024-08-16 10:48', 1112.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24120', 1, '2024-08-25', 2, 4, 'TSS', '2024-08-15 08:30', '2024-08-16 17:49', 759.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24121', 1, '2024-09-22', 1, 4, 'BOD', '2024-09-12 08:00', '2024-09-13 00:50', 1574.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24121', 1, '2024-09-22', 1, 4, 'TSS', '2024-09-12 08:00', '2024-09-13 05:51', 732.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24122', 1, '2024-09-24', 1, 4, 'BOD', '2024-09-19 08:30', '2024-09-20 09:45', 1604.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24122', 1, '2024-09-24', 1, 4, 'TSS', '2024-09-19 08:30', '2024-09-20 08:07', 788.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24123', 1, '2024-09-28', 2, 4, 'BOD', '2024-09-21 08:00', '2024-09-22 09:03', 1085.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24123', 1, '2024-09-28', 2, 4, 'TSS', '2024-09-21 08:00', '2024-09-21 23:13', 915.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24124', 1, '2024-10-19', 2, 4, 'BOD', '2024-10-11 09:15', '2024-10-11 22:27', 1628.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24124', 1, '2024-10-19', 2, 4, 'TSS', '2024-10-11 09:15', '2024-10-13 04:29', 693.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24125', 1, '2024-10-25', 1, 4, 'BOD', '2024-10-17 09:00', '2024-10-18 04:02', 1571.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24125', 1, '2024-10-25', 1, 4, 'TSS', '2024-10-17 09:00', '2024-10-18 04:19', 711.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24126', 1, '2024-10-30', 1, 4, 'BOD', '2024-10-25 07:15', '2024-10-26 05:59', 1356.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24126', 1, '2024-10-30', 1, 4, 'TSS', '2024-10-25 07:15', '2024-10-27 11:05', 1072.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24127', 1, '2024-11-13', 2, 4, 'BOD', '2024-11-08 07:30', '2024-11-09 02:30', 1234.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24127', 1, '2024-11-13', 2, 4, 'TSS', '2024-11-08 07:30', '2024-11-10 05:10', 1061.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24128', 1, '2024-11-24', 2, 4, 'BOD', '2024-11-13 08:15', '2024-11-13 14:11', 1169.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24128', 1, '2024-11-24', 2, 4, 'TSS', '2024-11-13 08:15', '2024-11-16 06:40', 762.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24129', 1, '2024-11-28', 1, 4, 'BOD', '2024-11-17 09:30', '2024-11-17 18:16', 1581.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24129', 1, '2024-11-28', 1, 4, 'TSS', '2024-11-17 09:30', '2024-11-19 14:52', 890.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24130', 1, '2024-12-15', 2, 4, 'BOD', '2024-12-05 07:15', '2024-12-06 03:33', 1127.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24130', 1, '2024-12-15', 2, 4, 'TSS', '2024-12-05 07:15', '2024-12-07 05:54', 742.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24131', 1, '2024-12-17', 1, 4, 'BOD', '2024-12-07 09:30', '2024-12-08 04:04', 1296.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24131', 1, '2024-12-17', 1, 4, 'TSS', '2024-12-07 09:30', '2024-12-09 16:49', 687.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24132', 1, '2025-01-02', 3, 4, 'BOD', '2024-12-25 09:00', '2024-12-25 18:26', 1028.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24132', 1, '2025-01-02', 3, 4, 'TSS', '2024-12-25 09:00', '2024-12-26 15:14', 815.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24169', 1, '2024-01-29', 2, 5, 'BOD', '2024-01-17 08:30', '2024-01-18 03:00', 764.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24169', 1, '2024-01-29', 2, 5, 'TSS', '2024-01-17 08:30', '2024-01-19 03:20', 839.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24170', 1, '2024-01-27', 2, 5, 'BOD', '2024-01-22 07:30', '2024-01-23 05:02', 1044.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24170', 1, '2024-01-27', 2, 5, 'TSS', '2024-01-22 07:30', '2024-01-24 20:15', 551.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24171', 1, '2024-02-21', 3, 5, 'BOD', '2024-02-10 07:00', '2024-02-11 06:40', 901.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24171', 1, '2024-02-21', 3, 5, 'TSS', '2024-02-10 07:00', '2024-02-12 01:05', 729.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24172', 1, '2024-02-28', 1, 5, 'BOD', '2024-02-19 09:00', '2024-02-20 04:25', 756.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24172', 1, '2024-02-28', 1, 5, 'TSS', '2024-02-19 09:00', '2024-02-20 16:38', 566.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24173', 1, '2024-03-12', 1, 5, 'BOD', '2024-03-03 08:30', '2024-03-04 07:26', 1165.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24173', 1, '2024-03-12', 1, 5, 'TSS', '2024-03-03 08:30', '2024-03-04 13:42', 822.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24174', 1, '2024-03-12', 3, 5, 'BOD', '2024-03-08 09:30', '2024-03-09 05:54', 1026.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24174', 1, '2024-03-12', 3, 5, 'TSS', '2024-03-08 09:30', '2024-03-09 13:49', 809.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24175', 1, '2024-04-21', 1, 5, 'BOD', '2024-04-11 09:30', '2024-04-12 10:28', 712.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24175', 1, '2024-04-21', 1, 5, 'TSS', '2024-04-11 09:30', '2024-04-11 16:23', 599.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24176', 1, '2024-05-06', 2, 5, 'BOD', '2024-04-26 08:30', '2024-04-27 12:59', 1145.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24176', 1, '2024-05-06', 2, 5, 'TSS', '2024-04-26 08:30', '2024-04-28 12:25', 586.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24177', 1, '2024-05-13', 3, 5, 'BOD', '2024-05-03 09:00', '2024-05-03 15:25', 1041.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24177', 1, '2024-05-13', 3, 5, 'TSS', '2024-05-03 09:00', '2024-05-03 18:55', 722.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24178', 1, '2024-05-27', 1, 5, 'BOD', '2024-05-19 08:30', '2024-05-20 13:37', 723.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24178', 1, '2024-05-27', 1, 5, 'TSS', '2024-05-19 08:30', '2024-05-21 16:00', 561.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24179', 1, '2024-06-28', 1, 5, 'BOD', '2024-06-18 09:00', '2024-06-19 04:05', 919.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24179', 1, '2024-06-28', 1, 5, 'TSS', '2024-06-18 09:00', '2024-06-20 23:42', 657.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24180', 1, '2024-06-29', 1, 5, 'BOD', '2024-06-24 07:30', '2024-06-25 11:59', 984.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24180', 1, '2024-06-29', 1, 5, 'TSS', '2024-06-24 07:30', '2024-06-25 20:54', 703.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24181', 1, '2024-07-20', 1, 5, 'BOD', '2024-07-12 09:30', '2024-07-13 09:25', 1158.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24181', 1, '2024-07-20', 1, 5, 'TSS', '2024-07-12 09:30', '2024-07-14 15:21', 684.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24182', 1, '2024-07-31', 1, 5, 'BOD', '2024-07-25 09:15', '2024-07-25 18:02', 892.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24182', 1, '2024-07-31', 1, 5, 'TSS', '2024-07-25 09:15', '2024-07-26 02:07', 797.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24183', 1, '2024-08-16', 2, 5, 'BOD', '2024-08-08 07:15', '2024-08-08 12:34', 1030.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24183', 1, '2024-08-16', 2, 5, 'TSS', '2024-08-08 07:15', '2024-08-10 22:21', 579.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24184', 1, '2024-08-31', 2, 5, 'BOD', '2024-08-23 09:30', '2024-08-23 22:52', 894.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24184', 1, '2024-08-31', 2, 5, 'TSS', '2024-08-23 09:30', '2024-08-25 09:56', 563.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24185', 1, '2024-09-16', 3, 5, 'BOD', '2024-09-07 07:30', '2024-09-08 00:09', 873.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24185', 1, '2024-09-16', 3, 5, 'TSS', '2024-09-07 07:30', '2024-09-08 08:44', 870.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24186', 1, '2024-09-26', 1, 5, 'BOD', '2024-09-15 09:30', '2024-09-16 15:23', 962.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24186', 1, '2024-09-26', 1, 5, 'TSS', '2024-09-15 09:30', '2024-09-18 07:48', 536.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24187', 1, '2024-10-20', 3, 5, 'BOD', '2024-10-15 09:30', '2024-10-16 08:33', 1041.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24187', 1, '2024-10-20', 3, 5, 'TSS', '2024-10-15 09:30', '2024-10-16 05:51', 553.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24188', 1, '2024-10-25', 3, 5, 'BOD', '2024-10-19 09:15', '2024-10-19 22:54', 835.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24188', 1, '2024-10-25', 3, 5, 'TSS', '2024-10-19 09:15', '2024-10-20 05:53', 554.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24189', 1, '2024-11-19', 1, 5, 'BOD', '2024-11-07 08:30', '2024-11-08 11:17', 1128.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24189', 1, '2024-11-19', 1, 5, 'TSS', '2024-11-07 08:30', '2024-11-09 10:39', 758.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24190', 1, '2024-12-03', 1, 5, 'BOD', '2024-11-24 07:30', '2024-11-25 04:36', 1137.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24190', 1, '2024-12-03', 1, 5, 'TSS', '2024-11-24 07:30', '2024-11-26 04:35', 707.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24191', 1, '2024-12-17', 2, 5, 'BOD', '2024-12-07 07:15', '2024-12-07 16:40', 779.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24191', 1, '2024-12-17', 2, 5, 'TSS', '2024-12-07 07:15', '2024-12-08 16:17', 573.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24192', 1, '2024-12-23', 1, 5, 'BOD', '2024-12-11 08:15', '2024-12-11 22:11', 734.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24192', 1, '2024-12-23', 1, 5, 'TSS', '2024-12-11 08:15', '2024-12-13 07:52', 535.4, @qa);
CALL sp_add_lab_result(2, 'PA-51001', 1, '2024-01-16', 2, 6, 'BOD', '2024-01-06 07:00', '2024-01-06 17:30', 1609.7, @qa);
CALL sp_add_lab_result(2, 'PA-51001', 1, '2024-01-16', 2, 6, 'TSS', '2024-01-06 07:00', '2024-01-08 03:51', 678.5, @qa);
CALL sp_add_lab_result(2, 'PA-51002', 1, '2024-01-21', 1, 6, 'BOD', '2024-01-09 07:30', '2024-01-09 21:30', 1487.2, @qa);
CALL sp_add_lab_result(2, 'PA-51002', 1, '2024-01-21', 1, 6, 'TSS', '2024-01-09 07:30', '2024-01-11 15:12', 542.3, @qa);
CALL sp_add_lab_result(2, 'PA-51003', 1, '2024-02-02', 1, 6, 'BOD', '2024-01-26 09:00', '2024-01-27 05:07', 1987.8, @qa);
CALL sp_add_lab_result(2, 'PA-51003', 1, '2024-02-02', 1, 6, 'TSS', '2024-01-26 09:00', '2024-01-29 03:55', 650.4, @qa);
CALL sp_add_lab_result(2, 'PA-51004', 1, '2024-02-10', 2, 6, 'BOD', '2024-02-03 07:00', '2024-02-04 12:39', 1999.7, @qa);
CALL sp_add_lab_result(2, 'PA-51004', 1, '2024-02-10', 2, 6, 'TSS', '2024-02-03 07:00', '2024-02-03 22:39', 727.5, @qa);
CALL sp_add_lab_result(2, 'PA-51005', 1, '2024-02-14', 1, 6, 'BOD', '2024-02-07 09:00', '2024-02-08 12:59', 1611.0, @qa);
CALL sp_add_lab_result(2, 'PA-51005', 1, '2024-02-14', 1, 6, 'TSS', '2024-02-07 09:00', '2024-02-09 01:23', 725.8, @qa);
CALL sp_add_lab_result(2, 'PA-51006', 1, '2024-02-26', 1, 6, 'BOD', '2024-02-14 08:00', '2024-02-15 07:00', 1611.0, @qa);
CALL sp_add_lab_result(2, 'PA-51006', 1, '2024-02-26', 1, 6, 'TSS', '2024-02-14 08:00', '2024-02-16 08:18', 665.0, @qa);
CALL sp_add_lab_result(2, 'PA-51007', 1, '2024-03-11', 1, 6, 'BOD', '2024-03-06 07:30', '2024-03-06 19:08', 2091.0, @qa);
CALL sp_add_lab_result(2, 'PA-51007', 1, '2024-03-11', 1, 6, 'TSS', '2024-03-06 07:30', '2024-03-08 22:28', 682.0, @qa);
CALL sp_add_lab_result(2, 'PA-51008', 1, '2024-03-27', 2, 6, 'BOD', '2024-03-16 09:00', '2024-03-18 11:53', 2098.1, @qa);
CALL sp_add_lab_result(2, 'PA-51008', 1, '2024-03-27', 2, 6, 'TSS', '2024-03-16 09:00', '2024-03-16 16:25', 530.2, @qa);
CALL sp_add_lab_result(2, 'PA-51009', 1, '2024-03-29', 2, 6, 'BOD', '2024-03-22 09:15', '2024-03-23 03:26', 1565.2, @qa);
CALL sp_add_lab_result(2, 'PA-51009', 1, '2024-03-29', 2, 6, 'TSS', '2024-03-22 09:15', '2024-03-23 01:46', 692.8, @qa);
CALL sp_add_lab_result(2, 'PA-51010', 1, '2024-04-15', 1, 6, 'BOD', '2024-04-11 08:15', '2024-04-11 16:38', 1743.3, @qa);
CALL sp_add_lab_result(2, 'PA-51010', 1, '2024-04-15', 1, 6, 'TSS', '2024-04-11 08:15', '2024-04-12 19:09', 639.8, @qa);
CALL sp_add_lab_result(2, 'PA-51011', 1, '2024-04-23', 1, 6, 'BOD', '2024-04-12 08:30', '2024-04-13 06:34', 1953.5, @qa);
CALL sp_add_lab_result(2, 'PA-51011', 1, '2024-04-23', 1, 6, 'TSS', '2024-04-12 08:30', '2024-04-12 15:26', 459.0, @qa);
CALL sp_add_lab_result(2, 'PA-51012', 1, '2024-05-05', 3, 6, 'BOD', '2024-04-25 07:15', '2024-04-25 23:20', 1767.7, @qa);
CALL sp_add_lab_result(2, 'PA-51012', 1, '2024-05-05', 3, 6, 'TSS', '2024-04-25 07:15', '2024-04-25 15:08', 718.1, @qa);
CALL sp_add_lab_result(2, 'PA-51013', 1, '2024-05-17', 2, 6, 'BOD', '2024-05-08 07:00', '2024-05-09 01:47', 2014.1, @qa);
CALL sp_add_lab_result(2, 'PA-51013', 1, '2024-05-17', 2, 6, 'TSS', '2024-05-08 07:00', '2024-05-09 22:03', 513.2, @qa);
CALL sp_add_lab_result(2, 'PA-51014', 1, '2024-05-22', 1, 6, 'BOD', '2024-05-16 07:30', '2024-05-17 13:08', 1603.0, @qa);
CALL sp_add_lab_result(2, 'PA-51014', 1, '2024-05-22', 1, 6, 'TSS', '2024-05-16 07:30', '2024-05-19 00:14', 629.6, @qa);
CALL sp_add_lab_result(2, 'PA-51015', 1, '2024-05-31', 2, 6, 'BOD', '2024-05-25 09:15', '2024-05-26 06:32', 1302.9, @qa);
CALL sp_add_lab_result(2, 'PA-51015', 1, '2024-05-31', 2, 6, 'TSS', '2024-05-25 09:15', '2024-05-25 22:26', 590.9, @qa);
CALL sp_add_lab_result(2, 'PA-51016', 1, '2024-06-27', 1, 6, 'BOD', '2024-06-17 09:00', '2024-06-17 20:14', 1942.9, @qa);
CALL sp_add_lab_result(2, 'PA-51016', 1, '2024-06-27', 1, 6, 'TSS', '2024-06-17 09:00', '2024-06-17 20:10', 746.4, @qa);
CALL sp_add_lab_result(2, 'PA-51017', 1, '2024-06-28', 1, 6, 'BOD', '2024-06-20 09:15', '2024-06-20 19:31', 1557.9, @qa);
CALL sp_add_lab_result(2, 'PA-51017', 1, '2024-06-28', 1, 6, 'TSS', '2024-06-20 09:15', '2024-06-22 18:21', 573.1, @qa);
CALL sp_add_lab_result(2, 'PA-51018', 1, '2024-07-05', 1, 6, 'BOD', '2024-06-25 08:15', '2024-06-25 13:15', 2027.9, @qa);
CALL sp_add_lab_result(2, 'PA-51018', 1, '2024-07-05', 1, 6, 'TSS', '2024-06-25 08:15', '2024-06-27 04:09', 528.0, @qa);
CALL sp_add_lab_result(2, 'PA-51019', 1, '2024-07-19', 3, 6, 'BOD', '2024-07-10 08:30', '2024-07-10 20:39', 1522.9, @qa);
CALL sp_add_lab_result(2, 'PA-51019', 1, '2024-07-19', 3, 6, 'TSS', '2024-07-10 08:30', '2024-07-10 21:27', 653.8, @qa);
CALL sp_add_lab_result(2, 'PA-51020', 1, '2024-07-22', 1, 6, 'BOD', '2024-07-12 09:15', '2024-07-12 16:18', 1330.1, @qa);
CALL sp_add_lab_result(2, 'PA-51020', 1, '2024-07-22', 1, 6, 'TSS', '2024-07-12 09:15', '2024-07-13 08:52', 662.5, @qa);
CALL sp_add_lab_result(2, 'PA-51021', 1, '2024-07-30', 1, 6, 'BOD', '2024-07-25 07:00', '2024-07-26 07:59', 1997.8, @qa);
CALL sp_add_lab_result(2, 'PA-51021', 1, '2024-07-30', 1, 6, 'TSS', '2024-07-25 07:00', '2024-07-27 04:24', 472.3, @qa);
CALL sp_add_lab_result(2, 'PA-51022', 1, '2024-08-19', 3, 6, 'BOD', '2024-08-08 08:00', '2024-08-09 13:35', 1954.0, @qa);
CALL sp_add_lab_result(2, 'PA-51022', 1, '2024-08-19', 3, 6, 'TSS', '2024-08-08 08:00', '2024-08-10 09:58', 736.2, @qa);
CALL sp_add_lab_result(2, 'PA-51023', 1, '2024-08-29', 3, 6, 'BOD', '2024-08-18 07:30', '2024-08-18 20:10', 1624.0, @qa);
CALL sp_add_lab_result(2, 'PA-51023', 1, '2024-08-29', 3, 6, 'TSS', '2024-08-18 07:30', '2024-08-20 18:27', 657.2, @qa);
CALL sp_add_lab_result(2, 'PA-51024', 1, '2024-08-29', 2, 6, 'BOD', '2024-08-20 08:00', '2024-08-21 12:53', 1514.4, @qa);
CALL sp_add_lab_result(2, 'PA-51024', 1, '2024-08-29', 2, 6, 'TSS', '2024-08-20 08:00', '2024-08-21 08:17', 768.9, @qa);
CALL sp_add_lab_result(2, 'PA-51025', 1, '2024-09-28', 3, 6, 'BOD', '2024-09-17 08:30', '2024-09-17 12:31', 1437.6, @qa);
CALL sp_add_lab_result(2, 'PA-51025', 1, '2024-09-28', 3, 6, 'TSS', '2024-09-17 08:30', '2024-09-18 00:09', 720.9, @qa);
CALL sp_add_lab_result(2, 'PA-51026', 1, '2024-09-28', 1, 6, 'BOD', '2024-09-23 08:30', '2024-09-24 12:31', 1703.6, @qa);
CALL sp_add_lab_result(2, 'PA-51026', 1, '2024-09-28', 1, 6, 'TSS', '2024-09-23 08:30', '2024-09-23 16:54', 616.5, @qa);
CALL sp_add_lab_result(2, 'PA-51027', 1, '2024-10-06', 2, 6, 'BOD', '2024-09-24 09:15', '2024-09-25 12:01', 1971.6, @qa);
CALL sp_add_lab_result(2, 'PA-51027', 1, '2024-10-06', 2, 6, 'TSS', '2024-09-24 09:15', '2024-09-27 07:39', 529.3, @qa);
CALL sp_add_lab_result(2, 'PA-51028', 1, '2024-10-19', 1, 6, 'BOD', '2024-10-09 08:00', '2024-10-09 22:32', 1700.6, @qa);
CALL sp_add_lab_result(2, 'PA-51028', 1, '2024-10-19', 1, 6, 'TSS', '2024-10-09 08:00', '2024-10-10 01:21', 645.8, @qa);
CALL sp_add_lab_result(2, 'PA-51029', 1, '2024-10-16', 3, 6, 'BOD', '2024-10-12 08:30', '2024-10-13 04:10', 1813.8, @qa);
CALL sp_add_lab_result(2, 'PA-51029', 1, '2024-10-16', 3, 6, 'TSS', '2024-10-12 08:30', '2024-10-12 23:00', 716.8, @qa);
CALL sp_add_lab_result(2, 'PA-51030', 1, '2024-10-27', 1, 6, 'BOD', '2024-10-16 09:15', '2024-10-17 12:20', 1288.8, @qa);
CALL sp_add_lab_result(2, 'PA-51030', 1, '2024-10-27', 1, 6, 'TSS', '2024-10-16 09:15', '2024-10-18 23:15', 673.7, @qa);
CALL sp_add_lab_result(2, 'PA-51031', 1, '2024-11-24', 3, 6, 'BOD', '2024-11-14 08:30', '2024-11-15 02:13', 1629.8, @qa);
CALL sp_add_lab_result(2, 'PA-51031', 1, '2024-11-24', 3, 6, 'TSS', '2024-11-14 08:30', '2024-11-14 22:52', 570.6, @qa);
CALL sp_add_lab_result(2, 'PA-51032', 1, '2024-11-28', 1, 6, 'BOD', '2024-11-17 07:15', '2024-11-18 07:51', 1962.1, @qa);
CALL sp_add_lab_result(2, 'PA-51032', 1, '2024-11-28', 1, 6, 'TSS', '2024-11-17 07:15', '2024-11-18 13:41', 713.8, @qa);
CALL sp_add_lab_result(2, 'PA-51033', 1, '2024-11-27', 1, 6, 'BOD', '2024-11-18 09:30', '2024-11-18 22:50', 1353.3, @qa);
CALL sp_add_lab_result(2, 'PA-51033', 1, '2024-11-27', 1, 6, 'TSS', '2024-11-18 09:30', '2024-11-19 14:51', 517.0, @qa);
CALL sp_add_lab_result(2, 'PA-51034', 1, '2024-12-13', 1, 6, 'BOD', '2024-12-03 08:30', '2024-12-04 04:32', 1575.6, @qa);
CALL sp_add_lab_result(2, 'PA-51034', 1, '2024-12-13', 1, 6, 'TSS', '2024-12-03 08:30', '2024-12-05 05:56', 508.4, @qa);
CALL sp_add_lab_result(2, 'PA-51035', 1, '2024-12-11', 3, 6, 'BOD', '2024-12-05 08:15', '2024-12-06 10:00', 1547.8, @qa);
CALL sp_add_lab_result(2, 'PA-51035', 1, '2024-12-11', 3, 6, 'TSS', '2024-12-05 08:15', '2024-12-06 12:04', 660.6, @qa);
CALL sp_add_lab_result(2, 'PA-51036', 1, '2024-12-18', 3, 6, 'BOD', '2024-12-12 08:30', '2024-12-13 08:06', 1584.7, @qa);
CALL sp_add_lab_result(2, 'PA-51036', 1, '2024-12-18', 3, 6, 'TSS', '2024-12-12 08:30', '2024-12-14 08:34', 712.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7049', 1, '2024-01-16', 3, 7, 'BOD', '2024-01-11 09:00', '2024-01-11 20:49', 1416.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7049', 1, '2024-01-16', 3, 7, 'TSS', '2024-01-11 09:00', '2024-01-13 11:26', 624.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7050', 1, '2024-01-30', 2, 7, 'BOD', '2024-01-17 09:30', '2024-01-18 03:34', 1540.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7050', 1, '2024-01-30', 2, 7, 'TSS', '2024-01-17 09:30', '2024-01-20 02:57', 438.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7051', 1, '2024-02-19', 1, 7, 'BOD', '2024-02-14 08:15', '2024-02-15 13:02', 1120.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7051', 1, '2024-02-19', 1, 7, 'TSS', '2024-02-14 08:15', '2024-02-15 14:03', 471.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7052', 1, '2024-02-29', 3, 7, 'BOD', '2024-02-18 09:30', '2024-02-18 16:11', 1516.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7052', 1, '2024-02-29', 3, 7, 'TSS', '2024-02-18 09:30', '2024-02-19 22:26', 522.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7053', 1, '2024-03-26', 1, 7, 'BOD', '2024-03-15 09:15', '2024-03-16 03:28', 1731.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7053', 1, '2024-03-26', 1, 7, 'TSS', '2024-03-15 09:15', '2024-03-17 22:18', 407.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7054', 1, '2024-03-31', 2, 7, 'BOD', '2024-03-24 09:30', '2024-03-26 19:13', 1508.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7054', 1, '2024-03-31', 2, 7, 'TSS', '2024-03-24 09:30', '2024-03-27 04:13', 525.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7055', 1, '2024-04-09', 2, 7, 'BOD', '2024-04-04 09:15', '2024-04-05 12:44', 1673.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7055', 1, '2024-04-09', 2, 7, 'TSS', '2024-04-04 09:15', '2024-04-05 11:26', 561.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7056', 1, '2024-04-15', 3, 7, 'BOD', '2024-04-09 07:15', '2024-04-09 18:20', 1143.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7056', 1, '2024-04-15', 3, 7, 'TSS', '2024-04-09 07:15', '2024-04-10 03:32', 615.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7057', 1, '2024-05-18', 1, 7, 'BOD', '2024-05-06 07:00', '2024-05-06 12:16', 1607.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7057', 1, '2024-05-18', 1, 7, 'TSS', '2024-05-06 07:00', '2024-05-08 05:52', 422.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7058', 1, '2024-05-12', 3, 7, 'BOD', '2024-05-07 07:15', '2024-05-08 10:39', 1558.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7058', 1, '2024-05-12', 3, 7, 'TSS', '2024-05-07 07:15', '2024-05-08 23:36', 565.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7059', 1, '2024-06-12', 3, 7, 'BOD', '2024-06-04 09:00', '2024-06-04 15:14', 1620.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7059', 1, '2024-06-12', 3, 7, 'TSS', '2024-06-04 09:00', '2024-06-07 05:02', 545.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7060', 1, '2024-07-01', 3, 7, 'BOD', '2024-06-24 09:00', '2024-06-24 13:48', 1284.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7060', 1, '2024-07-01', 3, 7, 'TSS', '2024-06-24 09:00', '2024-06-26 23:15', 632.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7061', 1, '2024-07-26', 1, 7, 'BOD', '2024-07-15 09:30', '2024-07-16 15:04', 1494.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7061', 1, '2024-07-26', 1, 7, 'TSS', '2024-07-15 09:30', '2024-07-16 13:11', 640.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7062', 1, '2024-08-05', 3, 7, 'BOD', '2024-07-24 09:15', '2024-07-25 01:01', 1440.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7062', 1, '2024-08-05', 3, 7, 'TSS', '2024-07-24 09:15', '2024-07-26 13:46', 633.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7063', 1, '2024-08-18', 2, 7, 'BOD', '2024-08-12 08:15', '2024-08-13 01:54', 1665.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7063', 1, '2024-08-18', 2, 7, 'TSS', '2024-08-12 08:15', '2024-08-14 19:19', 615.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7064', 1, '2024-09-02', 2, 7, 'BOD', '2024-08-24 09:15', '2024-08-24 17:51', 1128.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7064', 1, '2024-09-02', 2, 7, 'TSS', '2024-08-24 09:15', '2024-08-27 05:44', 513.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7065', 1, '2024-09-12', 3, 7, 'BOD', '2024-09-04 09:15', '2024-09-05 00:12', 1504.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7065', 1, '2024-09-12', 3, 7, 'TSS', '2024-09-04 09:15', '2024-09-06 12:41', 514.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7066', 1, '2024-09-27', 3, 7, 'BOD', '2024-09-21 08:30', '2024-09-22 02:56', 1121.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7066', 1, '2024-09-27', 3, 7, 'TSS', '2024-09-21 08:30', '2024-09-22 10:07', 398.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7067', 1, '2024-10-22', 3, 7, 'BOD', '2024-10-11 08:30', '2024-10-12 09:13', 1345.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7067', 1, '2024-10-22', 3, 7, 'TSS', '2024-10-11 08:30', '2024-10-14 00:46', 631.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7068', 1, '2024-10-23', 1, 7, 'BOD', '2024-10-15 08:15', '2024-10-15 16:09', 1486.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7068', 1, '2024-10-23', 1, 7, 'TSS', '2024-10-15 08:15', '2024-10-15 18:11', 497.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7069', 1, '2024-11-20', 2, 7, 'BOD', '2024-11-14 09:30', '2024-11-15 02:40', 1701.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7069', 1, '2024-11-20', 2, 7, 'TSS', '2024-11-14 09:30', '2024-11-14 17:27', 411.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7070', 1, '2024-12-02', 1, 7, 'BOD', '2024-11-22 07:15', '2024-11-23 10:20', 1147.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7070', 1, '2024-12-02', 1, 7, 'TSS', '2024-11-22 07:15', '2024-11-23 12:18', 603.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7071', 1, '2024-12-20', 2, 7, 'BOD', '2024-12-11 09:15', '2024-12-12 03:32', 1459.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7071', 1, '2024-12-20', 2, 7, 'TSS', '2024-12-11 09:15', '2024-12-13 15:59', 587.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7072', 1, '2024-12-27', 3, 7, 'BOD', '2024-12-18 07:30', '2024-12-19 00:58', 1215.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7072', 1, '2024-12-27', 3, 7, 'TSS', '2024-12-18 07:30', '2024-12-18 16:59', 454.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7097', 1, '2024-01-25', 3, 8, 'BOD', '2024-01-14 09:30', '2024-01-15 04:26', 479.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7097', 1, '2024-01-25', 3, 8, 'TSS', '2024-01-14 09:30', '2024-01-14 21:48', 348.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7098', 1, '2024-01-27', 2, 8, 'BOD', '2024-01-16 07:30', '2024-01-17 06:11', 501.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7098', 1, '2024-01-27', 2, 8, 'TSS', '2024-01-16 07:30', '2024-01-18 10:11', 304.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7099', 1, '2024-02-21', 1, 8, 'BOD', '2024-02-11 08:15', '2024-02-12 05:17', 389.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7099', 1, '2024-02-21', 1, 8, 'TSS', '2024-02-11 08:15', '2024-02-12 13:49', 367.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7100', 1, '2024-03-09', 1, 8, 'BOD', '2024-02-26 07:30', '2024-02-26 18:57', 436.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7100', 1, '2024-03-09', 1, 8, 'TSS', '2024-02-26 07:30', '2024-02-29 00:27', 358.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7101', 1, '2024-03-19', 1, 8, 'BOD', '2024-03-09 08:15', '2024-03-10 00:34', 363.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7101', 1, '2024-03-19', 1, 8, 'TSS', '2024-03-09 08:15', '2024-03-11 08:37', 313.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7102', 1, '2024-03-27', 3, 8, 'BOD', '2024-03-19 09:00', '2024-03-19 19:51', 458.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7102', 1, '2024-03-27', 3, 8, 'TSS', '2024-03-19 09:00', '2024-03-20 11:10', 373.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7103', 1, '2024-04-16', 2, 8, 'BOD', '2024-04-08 09:15', '2024-04-09 03:15', 429.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7103', 1, '2024-04-16', 2, 8, 'TSS', '2024-04-08 09:15', '2024-04-10 16:52', 325.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7104', 1, '2024-04-21', 3, 8, 'BOD', '2024-04-15 08:00', '2024-04-15 22:13', 354.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7104', 1, '2024-04-21', 3, 8, 'TSS', '2024-04-15 08:00', '2024-04-16 14:56', 329.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7105', 1, '2024-05-17', 1, 8, 'BOD', '2024-05-09 07:00', '2024-05-10 09:41', 320.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7105', 1, '2024-05-17', 1, 8, 'TSS', '2024-05-09 07:00', '2024-05-11 07:12', 250.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7106', 1, '2024-05-25', 1, 8, 'BOD', '2024-05-14 07:00', '2024-05-16 08:13', 442.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7106', 1, '2024-05-25', 1, 8, 'TSS', '2024-05-14 07:00', '2024-05-17 00:48', 298.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7107', 1, '2024-06-17', 2, 8, 'BOD', '2024-06-06 09:00', '2024-06-07 06:24', 510.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7107', 1, '2024-06-17', 2, 8, 'TSS', '2024-06-06 09:00', '2024-06-07 17:05', 313.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7108', 1, '2024-06-20', 1, 8, 'BOD', '2024-06-10 09:30', '2024-06-11 05:51', 465.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7108', 1, '2024-06-20', 1, 8, 'TSS', '2024-06-10 09:30', '2024-06-12 09:20', 369.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7109', 1, '2024-07-22', 1, 8, 'BOD', '2024-07-16 08:00', '2024-07-16 20:08', 354.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7109', 1, '2024-07-22', 1, 8, 'TSS', '2024-07-16 08:00', '2024-07-18 17:36', 315.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7110', 1, '2024-07-31', 2, 8, 'BOD', '2024-07-21 07:00', '2024-07-21 16:59', 447.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7110', 1, '2024-07-31', 2, 8, 'TSS', '2024-07-21 07:00', '2024-07-22 00:17', 341.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7111', 1, '2024-08-13', 1, 8, 'BOD', '2024-08-08 08:15', '2024-08-08 17:25', 355.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7111', 1, '2024-08-13', 1, 8, 'TSS', '2024-08-08 08:15', '2024-08-09 20:47', 403.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7112', 1, '2024-08-18', 2, 8, 'BOD', '2024-08-10 08:00', '2024-08-10 21:15', 459.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7112', 1, '2024-08-18', 2, 8, 'TSS', '2024-08-10 08:00', '2024-08-12 20:31', 258.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7113', 1, '2024-09-11', 1, 8, 'BOD', '2024-09-04 07:15', '2024-09-05 03:03', 359.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7113', 1, '2024-09-11', 1, 8, 'TSS', '2024-09-04 07:15', '2024-09-06 18:07', 320.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7114', 1, '2024-09-25', 2, 8, 'BOD', '2024-09-16 08:30', '2024-09-17 08:18', 357.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7114', 1, '2024-09-25', 2, 8, 'TSS', '2024-09-16 08:30', '2024-09-18 07:59', 323.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7115', 1, '2024-10-17', 3, 8, 'BOD', '2024-10-09 08:30', '2024-10-09 14:37', 379.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7115', 1, '2024-10-17', 3, 8, 'TSS', '2024-10-09 08:30', '2024-10-11 11:04', 261.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7116', 1, '2024-10-24', 1, 8, 'BOD', '2024-10-19 08:00', '2024-10-20 05:17', 523.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7116', 1, '2024-10-24', 1, 8, 'TSS', '2024-10-19 08:00', '2024-10-20 07:49', 322.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7117', 1, '2024-11-21', 1, 8, 'BOD', '2024-11-14 09:30', '2024-11-15 08:24', 402.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7117', 1, '2024-11-21', 1, 8, 'TSS', '2024-11-14 09:30', '2024-11-16 03:04', 294.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7118', 1, '2024-11-21', 1, 8, 'BOD', '2024-11-17 08:30', '2024-11-17 23:44', 468.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7118', 1, '2024-11-21', 1, 8, 'TSS', '2024-11-17 08:30', '2024-11-17 16:43', 298.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7119', 1, '2024-12-16', 3, 8, 'BOD', '2024-12-05 07:00', '2024-12-05 23:28', 345.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7119', 1, '2024-12-16', 3, 8, 'TSS', '2024-12-05 07:00', '2024-12-08 03:52', 249.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7120', 1, '2024-12-17', 2, 8, 'BOD', '2024-12-10 09:30', '2024-12-11 03:21', 346.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7120', 1, '2024-12-17', 2, 8, 'TSS', '2024-12-10 09:30', '2024-12-13 03:10', NULL, @qa);
CALL sp_add_lab_result(1, 'CEL-24240', 1, '2024-01-13', 3, 9, 'BOD', '2024-01-05 09:15', '2024-01-05 14:16', 301.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24240', 1, '2024-01-13', 3, 9, 'TSS', '2024-01-05 09:15', '2024-01-06 08:55', 242.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24241', 1, '2024-01-26', 1, 9, 'BOD', '2024-01-16 09:30', '2024-01-16 16:24', 407.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24241', 1, '2024-01-26', 1, 9, 'TSS', '2024-01-16 09:30', '2024-01-19 09:08', 289.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24242', 1, '2024-02-14', 2, 9, 'BOD', '2024-02-03 07:15', '2024-02-03 14:07', 315.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24242', 1, '2024-02-14', 2, 9, 'TSS', '2024-02-03 07:15', '2024-02-05 06:10', 366.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24243', 1, '2024-02-19', 3, 9, 'BOD', '2024-02-10 09:00', '2024-02-11 01:51', 370.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24243', 1, '2024-02-19', 3, 9, 'TSS', '2024-02-10 09:00', '2024-02-12 05:29', 319.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24244', 1, '2024-03-11', 3, 9, 'BOD', '2024-03-04 08:00', '2024-03-04 22:34', 370.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24244', 1, '2024-03-11', 3, 9, 'TSS', '2024-03-04 08:00', '2024-03-06 04:00', 340.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24245', 1, '2024-03-21', 2, 9, 'BOD', '2024-03-10 08:00', '2024-03-11 07:59', 311.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24245', 1, '2024-03-21', 2, 9, 'TSS', '2024-03-10 08:00', '2024-03-12 17:32', 230.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24246', 1, '2024-04-21', 2, 9, 'BOD', '2024-04-15 09:15', '2024-04-16 00:15', 449.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24246', 1, '2024-04-21', 2, 9, 'TSS', '2024-04-15 09:15', '2024-04-17 06:18', 338.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24247', 1, '2024-04-30', 3, 9, 'BOD', '2024-04-24 09:00', '2024-04-24 20:20', 474.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24247', 1, '2024-04-30', 3, 9, 'TSS', '2024-04-24 09:00', '2024-04-26 15:13', NULL, @qa);
CALL sp_add_lab_result(1, 'CEL-24248', 1, '2024-05-18', 3, 9, 'BOD', '2024-05-13 08:15', '2024-05-14 00:26', 384.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24248', 1, '2024-05-18', 3, 9, 'TSS', '2024-05-13 08:15', '2024-05-15 20:56', 267.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24249', 1, '2024-06-02', 1, 9, 'BOD', '2024-05-23 09:30', '2024-05-24 10:24', 357.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24249', 1, '2024-06-02', 1, 9, 'TSS', '2024-05-23 09:30', '2024-05-23 21:55', 332.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24250', 1, '2024-06-11', 2, 9, 'BOD', '2024-06-08 07:30', '2024-06-08 13:55', 379.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24250', 1, '2024-06-11', 2, 9, 'TSS', '2024-06-08 07:30', '2024-06-08 17:15', 374.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24251', 1, '2024-06-22', 2, 9, 'BOD', '2024-06-12 08:00', '2024-06-13 02:42', 314.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24251', 1, '2024-06-22', 2, 9, 'TSS', '2024-06-12 08:00', '2024-06-14 16:57', 290.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24252', 1, '2024-07-23', 3, 9, 'BOD', '2024-07-15 07:00', '2024-07-15 22:50', 324.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24252', 1, '2024-07-23', 3, 9, 'TSS', '2024-07-15 07:00', '2024-07-16 00:44', 342.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24253', 1, '2024-07-25', 3, 9, 'BOD', '2024-07-19 07:30', '2024-07-19 17:48', 397.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24253', 1, '2024-07-25', 3, 9, 'TSS', '2024-07-19 07:30', '2024-07-20 16:16', 319.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24254', 1, '2024-08-24', 2, 9, 'BOD', '2024-08-15 08:15', '2024-08-16 07:44', 330.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24254', 1, '2024-08-24', 2, 9, 'TSS', '2024-08-15 08:15', '2024-08-16 02:18', 368.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24255', 1, '2024-08-22', 3, 9, 'BOD', '2024-08-17 09:30', '2024-08-18 03:12', 306.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24255', 1, '2024-08-22', 3, 9, 'TSS', '2024-08-17 09:30', '2024-08-19 18:11', 353.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24256', 1, '2024-09-14', 2, 9, 'BOD', '2024-09-04 09:30', '2024-09-04 23:56', 343.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24256', 1, '2024-09-14', 2, 9, 'TSS', '2024-09-04 09:30', '2024-09-07 05:35', 316.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24257', 1, '2024-09-17', 1, 9, 'BOD', '2024-09-10 09:00', '2024-09-11 13:52', 426.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24257', 1, '2024-09-17', 1, 9, 'TSS', '2024-09-10 09:00', '2024-09-12 00:55', 343.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24258', 1, '2024-10-11', 3, 9, 'BOD', '2024-10-03 08:00', '2024-10-03 20:06', 456.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24258', 1, '2024-10-11', 3, 9, 'TSS', '2024-10-03 08:00', '2024-10-03 19:06', NULL, @qa);
CALL sp_add_lab_result(1, 'CEL-24259', 1, '2024-10-14', 3, 9, 'BOD', '2024-10-08 07:30', '2024-10-08 12:31', 473.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24259', 1, '2024-10-14', 3, 9, 'TSS', '2024-10-08 07:30', '2024-10-10 23:56', 231.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24260', 1, '2024-11-14', 2, 9, 'BOD', '2024-11-04 08:00', '2024-11-04 16:24', 349.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24260', 1, '2024-11-14', 2, 9, 'TSS', '2024-11-04 08:00', '2024-11-06 07:57', 328.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24261', 1, '2024-11-21', 2, 9, 'BOD', '2024-11-14 08:15', '2024-11-15 04:57', 404.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24261', 1, '2024-11-21', 2, 9, 'TSS', '2024-11-14 08:15', '2024-11-14 23:57', 270.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24262', 1, '2024-12-28', 3, 9, 'BOD', '2024-12-16 09:15', '2024-12-17 02:18', 440.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24262', 1, '2024-12-28', 3, 9, 'TSS', '2024-12-16 09:15', '2024-12-19 08:23', 258.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24263', 1, '2024-12-28', 3, 9, 'BOD', '2024-12-23 09:15', '2024-12-24 10:15', 297.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24263', 1, '2024-12-28', 3, 9, 'TSS', '2024-12-23 09:15', '2024-12-25 22:33', 255.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7145', 1, '2024-01-25', 2, 10, 'BOD', '2024-01-15 09:00', '2024-01-15 23:54', 610.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7145', 1, '2024-01-25', 2, 10, 'TSS', '2024-01-15 09:00', '2024-01-17 14:36', 383.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7146', 1, '2024-01-25', 2, 10, 'BOD', '2024-01-18 08:15', '2024-01-19 00:58', 913.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7146', 1, '2024-01-25', 2, 10, 'TSS', '2024-01-18 08:15', '2024-01-20 20:21', 526.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7147', 1, '2024-02-09', 2, 10, 'BOD', '2024-02-03 08:15', '2024-02-03 16:00', 736.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7147', 1, '2024-02-09', 2, 10, 'TSS', '2024-02-03 08:15', '2024-02-03 22:59', 359.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7148', 1, '2024-02-19', 1, 10, 'BOD', '2024-02-09 09:00', '2024-02-10 14:03', 937.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7148', 1, '2024-02-19', 1, 10, 'TSS', '2024-02-09 09:00', '2024-02-10 12:33', 351.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7149', 1, '2024-03-20', 2, 10, 'BOD', '2024-03-13 07:15', '2024-03-14 00:19', 928.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7149', 1, '2024-03-20', 2, 10, 'TSS', '2024-03-13 07:15', '2024-03-14 07:11', 485.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7150', 1, '2024-03-24', 3, 10, 'BOD', '2024-03-16 07:30', '2024-03-16 18:00', 745.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7150', 1, '2024-03-24', 3, 10, 'TSS', '2024-03-16 07:30', '2024-03-18 11:05', 344.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7151', 1, '2024-04-17', 2, 10, 'BOD', '2024-04-06 07:30', '2024-04-07 03:32', 640.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7151', 1, '2024-04-17', 2, 10, 'TSS', '2024-04-06 07:30', '2024-04-08 06:35', 532.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7152', 1, '2024-04-17', 1, 10, 'BOD', '2024-04-11 08:00', '2024-04-12 12:08', 891.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7152', 1, '2024-04-17', 1, 10, 'TSS', '2024-04-11 08:00', '2024-04-11 21:05', 432.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7153', 1, '2024-05-11', 1, 10, 'BOD', '2024-05-06 09:00', '2024-05-07 01:49', 741.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7153', 1, '2024-05-11', 1, 10, 'TSS', '2024-05-06 09:00', '2024-05-07 10:02', 462.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7154', 1, '2024-05-21', 3, 10, 'BOD', '2024-05-17 09:15', '2024-05-18 06:54', 858.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7154', 1, '2024-05-21', 3, 10, 'TSS', '2024-05-17 09:15', '2024-05-18 10:05', 556.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7155', 1, '2024-06-22', 3, 10, 'BOD', '2024-06-15 07:00', '2024-06-15 12:56', 662.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7155', 1, '2024-06-22', 3, 10, 'TSS', '2024-06-15 07:00', '2024-06-17 03:06', 478.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7156', 1, '2024-06-25', 3, 10, 'BOD', '2024-06-20 08:00', '2024-06-22 11:39', 642.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7156', 1, '2024-06-25', 3, 10, 'TSS', '2024-06-20 08:00', '2024-06-21 05:11', 486.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7157', 1, '2024-07-16', 1, 10, 'BOD', '2024-07-10 07:30', '2024-07-10 21:09', 657.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7157', 1, '2024-07-16', 1, 10, 'TSS', '2024-07-10 07:30', '2024-07-11 14:59', 513.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7158', 1, '2024-07-26', 3, 10, 'BOD', '2024-07-16 08:15', '2024-07-17 12:27', 983.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7158', 1, '2024-07-26', 3, 10, 'TSS', '2024-07-16 08:15', '2024-07-18 09:54', 494.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7159', 1, '2024-08-11', 3, 10, 'BOD', '2024-08-05 09:00', '2024-08-05 21:04', 734.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7159', 1, '2024-08-11', 3, 10, 'TSS', '2024-08-05 09:00', '2024-08-05 18:42', 383.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7160', 1, '2024-08-25', 2, 10, 'BOD', '2024-08-21 09:30', '2024-08-22 00:11', 1026.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7160', 1, '2024-08-25', 2, 10, 'TSS', '2024-08-21 09:30', '2024-08-22 16:43', 379.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7161', 1, '2024-09-23', 3, 10, 'BOD', '2024-09-13 08:00', '2024-09-13 13:18', 688.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7161', 1, '2024-09-23', 3, 10, 'TSS', '2024-09-13 08:00', '2024-09-14 09:59', 350.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7162', 1, '2024-09-23', 3, 10, 'BOD', '2024-09-14 07:00', '2024-09-14 11:05', 868.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7162', 1, '2024-09-23', 3, 10, 'TSS', '2024-09-14 07:00', '2024-09-17 00:18', 353.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7163', 1, '2024-10-18', 2, 10, 'BOD', '2024-10-09 09:30', '2024-10-10 12:07', 770.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7163', 1, '2024-10-18', 2, 10, 'TSS', '2024-10-09 09:30', '2024-10-11 09:12', 554.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7164', 1, '2024-11-03', 2, 10, 'BOD', '2024-10-26 08:15', '2024-10-26 12:44', 835.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7164', 1, '2024-11-03', 2, 10, 'TSS', '2024-10-26 08:15', '2024-10-29 06:37', 415.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7165', 1, '2024-11-28', 3, 10, 'BOD', '2024-11-19 09:00', '2024-11-20 02:21', 616.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7165', 1, '2024-11-28', 3, 10, 'TSS', '2024-11-19 09:00', '2024-11-20 09:39', 528.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7166', 1, '2024-11-28', 1, 10, 'BOD', '2024-11-24 07:15', '2024-11-24 14:32', 654.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7166', 1, '2024-11-28', 1, 10, 'TSS', '2024-11-24 07:15', '2024-11-25 22:10', 514.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7167', 1, '2024-12-12', 2, 10, 'BOD', '2024-12-07 09:00', '2024-12-08 13:59', 937.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7167', 1, '2024-12-12', 2, 10, 'TSS', '2024-12-07 09:00', '2024-12-09 16:10', 362.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7168', 1, '2025-01-02', 2, 10, 'BOD', '2024-12-25 07:30', '2024-12-26 11:54', 796.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7168', 1, '2025-01-02', 2, 10, 'TSS', '2024-12-25 07:30', '2024-12-25 20:40', 468.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24276', 1, '2024-01-08', 2, 11, 'BOD', '2024-01-03 09:00', '2024-01-04 08:03', 1957.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24276', 1, '2024-01-08', 2, 11, 'TSS', '2024-01-03 09:00', '2024-01-05 01:26', 1111.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24277', 1, '2024-01-10', 3, 11, 'BOD', '2024-01-06 08:30', '2024-01-06 16:08', 1511.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24277', 1, '2024-01-10', 3, 11, 'TSS', '2024-01-06 08:30', '2024-01-06 23:47', 824.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24278', 1, '2024-02-13', 3, 11, 'BOD', '2024-02-08 09:15', '2024-02-09 01:18', 1341.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24278', 1, '2024-02-13', 3, 11, 'TSS', '2024-02-08 09:15', '2024-02-08 22:05', 1336.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24279', 1, '2024-02-22', 2, 11, 'BOD', '2024-02-11 08:30', '2024-02-12 05:13', 1619.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24279', 1, '2024-02-22', 2, 11, 'TSS', '2024-02-11 08:30', '2024-02-14 05:57', 1244.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24280', 1, '2024-03-17', 3, 11, 'BOD', '2024-03-05 07:15', '2024-03-06 12:52', 1795.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24280', 1, '2024-03-17', 3, 11, 'TSS', '2024-03-05 07:15', '2024-03-07 10:36', 998.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24281', 1, '2024-03-20', 3, 11, 'BOD', '2024-03-10 07:30', '2024-03-10 17:32', 1649.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24281', 1, '2024-03-20', 3, 11, 'TSS', '2024-03-10 07:30', '2024-03-11 15:58', 905.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24282', 1, '2024-04-10', 3, 11, 'BOD', '2024-04-06 09:15', '2024-04-06 22:58', 1287.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24282', 1, '2024-04-10', 3, 11, 'TSS', '2024-04-06 09:15', '2024-04-07 03:26', 1226.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24283', 1, '2024-04-20', 2, 11, 'BOD', '2024-04-14 09:15', '2024-04-14 22:30', 1629.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24283', 1, '2024-04-20', 2, 11, 'TSS', '2024-04-14 09:15', '2024-04-16 08:35', 1071.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24284', 1, '2024-05-11', 3, 11, 'BOD', '2024-05-05 08:30', '2024-05-06 09:45', 1422.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24284', 1, '2024-05-11', 3, 11, 'TSS', '2024-05-05 08:30', '2024-05-07 00:21', 836.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24285', 1, '2024-05-25', 1, 11, 'BOD', '2024-05-16 09:00', '2024-05-17 03:59', 1579.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24285', 1, '2024-05-25', 1, 11, 'TSS', '2024-05-16 09:00', '2024-05-17 03:40', 992.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24286', 1, '2024-06-13', 2, 11, 'BOD', '2024-06-04 09:30', '2024-06-04 16:57', 1874.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24286', 1, '2024-06-13', 2, 11, 'TSS', '2024-06-04 09:30', '2024-06-06 15:31', 1008.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24287', 1, '2024-06-27', 2, 11, 'BOD', '2024-06-18 08:15', '2024-06-19 00:29', 1700.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24287', 1, '2024-06-27', 2, 11, 'TSS', '2024-06-18 08:15', '2024-06-19 11:19', 909.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24288', 1, '2024-07-28', 2, 11, 'BOD', '2024-07-18 09:00', '2024-07-18 16:12', 1503.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24288', 1, '2024-07-28', 2, 11, 'TSS', '2024-07-18 09:00', '2024-07-20 16:48', 1401.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24289', 1, '2024-08-01', 3, 11, 'BOD', '2024-07-22 08:30', '2024-07-23 11:04', 1525.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24289', 1, '2024-08-01', 3, 11, 'TSS', '2024-07-22 08:30', '2024-07-25 03:21', 931.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24290', 1, '2024-08-12', 2, 11, 'BOD', '2024-08-08 07:30', '2024-08-09 05:12', 1996.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24290', 1, '2024-08-12', 2, 11, 'TSS', '2024-08-08 07:30', '2024-08-09 14:03', 940.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24291', 1, '2024-08-15', 3, 11, 'BOD', '2024-08-10 07:30', '2024-08-11 07:59', 1771.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24291', 1, '2024-08-15', 3, 11, 'TSS', '2024-08-10 07:30', '2024-08-10 20:28', 985.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24292', 1, '2024-09-25', 3, 11, 'BOD', '2024-09-16 08:00', '2024-09-17 08:41', 1706.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24292', 1, '2024-09-25', 3, 11, 'TSS', '2024-09-16 08:00', '2024-09-17 08:30', 1063.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24293', 1, '2024-10-03', 2, 11, 'BOD', '2024-09-24 08:00', '2024-09-24 12:02', 2009.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24293', 1, '2024-10-03', 2, 11, 'TSS', '2024-09-24 08:00', '2024-09-26 02:37', 970.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24294', 1, '2024-10-27', 3, 11, 'BOD', '2024-10-16 09:15', '2024-10-17 07:16', 1857.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24294', 1, '2024-10-27', 3, 11, 'TSS', '2024-10-16 09:15', '2024-10-18 12:46', 872.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24295', 1, '2024-10-31', 3, 11, 'BOD', '2024-10-24 07:00', '2024-10-24 14:25', 1427.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24295', 1, '2024-10-31', 3, 11, 'TSS', '2024-10-24 07:00', '2024-10-26 13:25', 1234.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24296', 1, '2024-11-21', 1, 11, 'BOD', '2024-11-12 07:00', '2024-11-13 04:56', 1743.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24296', 1, '2024-11-21', 1, 11, 'TSS', '2024-11-12 07:00', '2024-11-14 18:50', 1187.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24297', 1, '2024-11-30', 3, 11, 'BOD', '2024-11-19 08:15', '2024-11-20 01:17', 1480.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24297', 1, '2024-11-30', 3, 11, 'TSS', '2024-11-19 08:15', '2024-11-20 14:45', 847.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24298', 1, '2024-12-18', 1, 11, 'BOD', '2024-12-06 09:00', '2024-12-06 15:34', 1540.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24298', 1, '2024-12-18', 1, 11, 'TSS', '2024-12-06 09:00', '2024-12-08 23:18', 1052.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24299', 1, '2024-12-15', 1, 11, 'BOD', '2024-12-09 09:30', '2024-12-10 12:43', 1559.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24299', 1, '2024-12-15', 1, 11, 'TSS', '2024-12-09 09:30', '2024-12-11 21:58', 1056.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7193', 1, '2024-01-29', 1, 12, 'BOD', '2024-01-17 07:15', '2024-01-17 12:45', 750.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7193', 1, '2024-01-29', 1, 12, 'TSS', '2024-01-17 07:15', '2024-01-20 01:22', 438.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7194', 1, '2024-01-30', 1, 12, 'BOD', '2024-01-20 09:15', '2024-01-20 13:39', 899.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7194', 1, '2024-01-30', 1, 12, 'TSS', '2024-01-20 09:15', '2024-01-20 20:40', 395.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7195', 1, '2024-02-14', 2, 12, 'BOD', '2024-02-04 08:15', '2024-02-05 10:51', 702.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7195', 1, '2024-02-14', 2, 12, 'TSS', '2024-02-04 08:15', '2024-02-07 05:32', 512.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7196', 1, '2024-02-22', 2, 12, 'BOD', '2024-02-11 07:00', '2024-02-11 13:21', 889.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7196', 1, '2024-02-22', 2, 12, 'TSS', '2024-02-11 07:00', '2024-02-13 06:54', 481.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7197', 1, '2024-03-15', 3, 12, 'BOD', '2024-03-05 07:00', '2024-03-06 11:28', 1070.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7197', 1, '2024-03-15', 3, 12, 'TSS', '2024-03-05 07:00', '2024-03-06 16:54', 504.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7198', 1, '2024-03-16', 3, 12, 'BOD', '2024-03-06 07:00', '2024-03-06 13:09', 842.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7198', 1, '2024-03-16', 3, 12, 'TSS', '2024-03-06 07:00', '2024-03-08 21:31', 382.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7199', 1, '2024-04-19', 1, 12, 'BOD', '2024-04-11 08:00', '2024-04-12 06:54', 1015.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7199', 1, '2024-04-19', 1, 12, 'TSS', '2024-04-11 08:00', '2024-04-12 02:42', 435.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7200', 1, '2024-05-06', 3, 12, 'BOD', '2024-04-25 09:30', '2024-04-25 18:49', 861.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7200', 1, '2024-05-06', 3, 12, 'TSS', '2024-04-25 09:30', '2024-04-27 05:30', 612.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7201', 1, '2024-05-31', 2, 12, 'BOD', '2024-05-21 09:15', '2024-05-21 17:33', 999.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7201', 1, '2024-05-31', 2, 12, 'TSS', '2024-05-21 09:15', '2024-05-22 17:35', 496.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7202', 1, '2024-06-05', 2, 12, 'BOD', '2024-05-25 08:15', '2024-05-25 20:42', 939.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7202', 1, '2024-06-05', 2, 12, 'TSS', '2024-05-25 08:15', '2024-05-28 03:59', 402.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7203', 1, '2024-06-15', 2, 12, 'BOD', '2024-06-09 08:30', '2024-06-10 03:32', 1099.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7203', 1, '2024-06-15', 2, 12, 'TSS', '2024-06-09 08:30', '2024-06-11 03:30', 439.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7204', 1, '2024-06-24', 1, 12, 'BOD', '2024-06-17 08:00', '2024-06-17 17:42', 1022.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7204', 1, '2024-06-24', 1, 12, 'TSS', '2024-06-17 08:00', '2024-06-18 19:24', 462.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7205', 1, '2024-07-22', 1, 12, 'BOD', '2024-07-17 07:30', '2024-07-17 21:15', 780.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7205', 1, '2024-07-22', 1, 12, 'TSS', '2024-07-17 07:30', '2024-07-19 08:59', 604.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7206', 1, '2024-07-26', 3, 12, 'BOD', '2024-07-18 08:15', '2024-07-18 19:12', 1074.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7206', 1, '2024-07-26', 3, 12, 'TSS', '2024-07-18 08:15', '2024-07-20 01:31', 630.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7207', 1, '2024-08-27', 3, 12, 'BOD', '2024-08-16 09:00', '2024-08-17 02:25', 923.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7207', 1, '2024-08-27', 3, 12, 'TSS', '2024-08-16 09:00', '2024-08-18 03:48', 533.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7208', 1, '2024-08-30', 3, 12, 'BOD', '2024-08-24 07:15', '2024-08-25 04:02', 1129.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7208', 1, '2024-08-30', 3, 12, 'TSS', '2024-08-24 07:15', '2024-08-25 13:06', 415.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7209', 1, '2024-09-07', 3, 12, 'BOD', '2024-09-03 07:30', '2024-09-03 20:29', 1105.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7209', 1, '2024-09-07', 3, 12, 'TSS', '2024-09-03 07:30', '2024-09-04 17:18', 491.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7210', 1, '2024-09-28', 3, 12, 'BOD', '2024-09-17 09:15', '2024-09-19 16:15', 897.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7210', 1, '2024-09-28', 3, 12, 'TSS', '2024-09-17 09:15', '2024-09-20 00:38', 558.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7211', 1, '2024-10-17', 3, 12, 'BOD', '2024-10-10 09:30', '2024-10-10 20:51', 921.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7211', 1, '2024-10-17', 3, 12, 'TSS', '2024-10-10 09:30', '2024-10-13 01:11', 514.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7212', 1, '2024-10-30', 3, 12, 'BOD', '2024-10-24 08:00', '2024-10-24 19:51', 1009.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7212', 1, '2024-10-30', 3, 12, 'TSS', '2024-10-24 08:00', '2024-10-26 00:21', 547.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7213', 1, '2024-11-14', 3, 12, 'BOD', '2024-11-03 08:00', '2024-11-04 12:36', 905.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7213', 1, '2024-11-14', 3, 12, 'TSS', '2024-11-03 08:00', '2024-11-04 21:40', 372.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7214', 1, '2024-12-03', 2, 12, 'BOD', '2024-11-22 08:00', '2024-11-23 12:51', 720.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7214', 1, '2024-12-03', 2, 12, 'TSS', '2024-11-22 08:00', '2024-11-24 06:15', 511.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7215', 1, '2024-12-15', 1, 12, 'BOD', '2024-12-04 08:15', '2024-12-05 09:16', 696.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7215', 1, '2024-12-15', 1, 12, 'TSS', '2024-12-04 08:15', '2024-12-06 02:44', 532.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7216', 1, '2024-12-22', 2, 12, 'BOD', '2024-12-11 09:15', '2024-12-12 06:28', 692.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7216', 1, '2024-12-22', 2, 12, 'TSS', '2024-12-11 09:15', '2024-12-14 02:15', 395.7, @qa);

-- 2024 statements: built and issued Jan-Mar 2025
SET TIMESTAMP = 1737540000;  -- 2025-01-22 10:00
CALL sp_generate_statement(1, 2024, 2, NULL, @st_1_2024);
SET TIMESTAMP = 1737885600;  -- 2025-01-26 10:00
CALL sp_change_statement_status(@st_1_2024, 'IN_REVIEW', 2);
SET TIMESTAMP = 1738317600;  -- 2025-01-31 10:00
CALL sp_change_statement_status(@st_1_2024, 'APPROVED', 5);
SET TIMESTAMP = 1738576800;  -- 2025-02-03 10:00
CALL sp_change_statement_status(@st_1_2024, 'ISSUED', 2);
SET TIMESTAMP = 1737626400;  -- 2025-01-23 10:00
CALL sp_generate_statement(2, 2024, 3, NULL, @st_2_2024);
SET TIMESTAMP = 1737972000;  -- 2025-01-27 10:00
CALL sp_change_statement_status(@st_2_2024, 'IN_REVIEW', 3);
SET TIMESTAMP = 1738404000;  -- 2025-02-01 10:00
CALL sp_change_statement_status(@st_2_2024, 'APPROVED', 6);
SET TIMESTAMP = 1738663200;  -- 2025-02-04 10:00
CALL sp_change_statement_status(@st_2_2024, 'ISSUED', 3);
SET TIMESTAMP = 1737712800;  -- 2025-01-24 10:00
CALL sp_generate_statement(3, 2024, 1, NULL, @st_3_2024);
SET TIMESTAMP = 1738058400;  -- 2025-01-28 10:00
CALL sp_change_statement_status(@st_3_2024, 'IN_REVIEW', 1);
SET TIMESTAMP = 1738490400;  -- 2025-02-02 10:00
CALL sp_change_statement_status(@st_3_2024, 'APPROVED', 5);
SET TIMESTAMP = 1738749600;  -- 2025-02-05 10:00
CALL sp_change_statement_status(@st_3_2024, 'ISSUED', 1);
SET TIMESTAMP = 1737799200;  -- 2025-01-25 10:00
CALL sp_generate_statement(4, 2024, 2, NULL, @st_4_2024);
SET TIMESTAMP = 1738144800;  -- 2025-01-29 10:00
CALL sp_change_statement_status(@st_4_2024, 'IN_REVIEW', 2);
SET TIMESTAMP = 1738576800;  -- 2025-02-03 10:00
CALL sp_change_statement_status(@st_4_2024, 'APPROVED', 4);
SET TIMESTAMP = 1738836000;  -- 2025-02-06 10:00
CALL sp_change_statement_status(@st_4_2024, 'ISSUED', 2);
SET TIMESTAMP = 1737885600;  -- 2025-01-26 10:00
CALL sp_generate_statement(5, 2024, 3, NULL, @st_5_2024);
SET TIMESTAMP = 1738231200;  -- 2025-01-30 10:00
CALL sp_change_statement_status(@st_5_2024, 'IN_REVIEW', 3);
SET TIMESTAMP = 1738663200;  -- 2025-02-04 10:00
CALL sp_change_statement_status(@st_5_2024, 'APPROVED', 5);
SET TIMESTAMP = 1738922400;  -- 2025-02-07 10:00
CALL sp_change_statement_status(@st_5_2024, 'ISSUED', 3);
SET TIMESTAMP = 1737972000;  -- 2025-01-27 10:00
CALL sp_generate_statement(6, 2024, 1, NULL, @st_6_2024);
SET TIMESTAMP = 1738317600;  -- 2025-01-31 10:00
CALL sp_change_statement_status(@st_6_2024, 'IN_REVIEW', 1);
SET TIMESTAMP = 1738749600;  -- 2025-02-05 10:00
CALL sp_change_statement_status(@st_6_2024, 'APPROVED', 4);
SET TIMESTAMP = 1741600800;  -- 2025-03-10 10:00
CALL sp_change_statement_status(@st_6_2024, 'ISSUED', 1);
SET TIMESTAMP = 1738058400;  -- 2025-01-28 10:00
CALL sp_generate_statement(7, 2024, 2, NULL, @st_7_2024);
SET TIMESTAMP = 1738404000;  -- 2025-02-01 10:00
CALL sp_change_statement_status(@st_7_2024, 'IN_REVIEW', 2);
SET TIMESTAMP = 1738836000;  -- 2025-02-06 10:00
CALL sp_change_statement_status(@st_7_2024, 'APPROVED', 6);
SET TIMESTAMP = 1739095200;  -- 2025-02-09 10:00
CALL sp_change_statement_status(@st_7_2024, 'ISSUED', 2);
SET TIMESTAMP = 1738144800;  -- 2025-01-29 10:00
CALL sp_generate_statement(8, 2024, 3, NULL, @st_8_2024);
SET TIMESTAMP = 1738490400;  -- 2025-02-02 10:00
CALL sp_change_statement_status(@st_8_2024, 'IN_REVIEW', 3);
SET TIMESTAMP = 1738922400;  -- 2025-02-07 10:00
CALL sp_change_statement_status(@st_8_2024, 'APPROVED', 4);
SET TIMESTAMP = 1739181600;  -- 2025-02-10 10:00
CALL sp_change_statement_status(@st_8_2024, 'ISSUED', 3);
SET TIMESTAMP = 1738231200;  -- 2025-01-30 10:00
CALL sp_generate_statement(9, 2024, 1, NULL, @st_9_2024);
SET TIMESTAMP = 1738576800;  -- 2025-02-03 10:00
CALL sp_change_statement_status(@st_9_2024, 'IN_REVIEW', 1);
SET TIMESTAMP = 1739008800;  -- 2025-02-08 10:00
CALL sp_change_statement_status(@st_9_2024, 'APPROVED', 5);
SET TIMESTAMP = 1739268000;  -- 2025-02-11 10:00
CALL sp_change_statement_status(@st_9_2024, 'ISSUED', 1);
SET TIMESTAMP = 1738317600;  -- 2025-01-31 10:00
CALL sp_generate_statement(10, 2024, 2, NULL, @st_10_2024);
SET TIMESTAMP = 1738663200;  -- 2025-02-04 10:00
CALL sp_change_statement_status(@st_10_2024, 'IN_REVIEW', 2);
SET TIMESTAMP = 1739095200;  -- 2025-02-09 10:00
CALL sp_change_statement_status(@st_10_2024, 'APPROVED', 4);
SET TIMESTAMP = 1741946400;  -- 2025-03-14 10:00
CALL sp_change_statement_status(@st_10_2024, 'ISSUED', 2);
SET TIMESTAMP = 1738404000;  -- 2025-02-01 10:00
CALL sp_generate_statement(11, 2024, 3, NULL, @st_11_2024);
SET TIMESTAMP = 1738749600;  -- 2025-02-05 10:00
CALL sp_change_statement_status(@st_11_2024, 'IN_REVIEW', 3);
SET TIMESTAMP = 1739181600;  -- 2025-02-10 10:00
CALL sp_change_statement_status(@st_11_2024, 'APPROVED', 5);
SET TIMESTAMP = 1739440800;  -- 2025-02-13 10:00
CALL sp_change_statement_status(@st_11_2024, 'ISSUED', 3);
SET TIMESTAMP = 1738490400;  -- 2025-02-02 10:00
CALL sp_generate_statement(12, 2024, 1, NULL, @st_12_2024);
SET TIMESTAMP = 1738836000;  -- 2025-02-06 10:00
CALL sp_change_statement_status(@st_12_2024, 'IN_REVIEW', 1);
SET TIMESTAMP = 1739268000;  -- 2025-02-11 10:00
CALL sp_change_statement_status(@st_12_2024, 'APPROVED', 4);
SET TIMESTAMP = 1739527200;  -- 2025-02-14 10:00
CALL sp_change_statement_status(@st_12_2024, 'ISSUED', 1);

-- 2025 lab results, and amended 2024 reports received after the 2024 statements were issued
SET TIMESTAMP = 1768035600;  -- 2026-01-10 09:00
CALL sp_add_lab_result(1, 'CEL-24025', 1, '2025-01-28', 1, 1, 'BOD', '2025-01-19 07:00', '2025-01-19 12:17', 2487.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24025', 1, '2025-01-28', 1, 1, 'TSS', '2025-01-19 07:00', '2025-01-21 01:39', 529.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24026', 1, '2025-02-01', 1, 1, 'BOD', '2025-01-25 09:00', '2025-01-27 19:00', 1665.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24026', 1, '2025-02-01', 1, 1, 'TSS', '2025-01-25 09:00', '2025-01-25 20:28', 622.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24027', 1, '2025-02-19', 1, 1, 'BOD', '2025-02-10 07:30', '2025-02-10 18:05', 1871.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24027', 1, '2025-02-19', 1, 1, 'TSS', '2025-02-10 07:30', '2025-02-12 00:36', 577.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24028', 1, '2025-03-09', 3, 1, 'BOD', '2025-02-24 07:00', '2025-02-25 08:06', 1932.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24028', 1, '2025-03-09', 3, 1, 'TSS', '2025-02-24 07:00', '2025-02-27 01:01', 654.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24029', 1, '2025-03-31', 1, 1, 'BOD', '2025-03-23 07:00', '2025-03-24 10:38', 1783.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24029', 1, '2025-03-31', 1, 1, 'TSS', '2025-03-23 07:00', '2025-03-26 03:18', 780.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24030', 1, '2025-04-04', 2, 1, 'BOD', '2025-03-26 08:00', '2025-03-27 08:03', 1823.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24030', 1, '2025-04-04', 2, 1, 'TSS', '2025-03-26 08:00', '2025-03-27 11:52', 711.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24031', 1, '2025-04-11', 1, 1, 'BOD', '2025-04-04 08:15', '2025-04-05 00:20', 1650.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24031', 1, '2025-04-11', 1, 1, 'TSS', '2025-04-04 08:15', '2025-04-04 21:54', 693.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24032', 1, '2025-04-28', 3, 1, 'BOD', '2025-04-20 08:15', '2025-04-20 16:33', 1710.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24032', 1, '2025-04-28', 3, 1, 'TSS', '2025-04-20 08:15', '2025-04-21 13:55', 863.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24033', 1, '2025-05-20', 1, 1, 'BOD', '2025-05-13 07:15', '2025-05-13 20:58', 2180.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24033', 1, '2025-05-20', 1, 1, 'TSS', '2025-05-13 07:15', '2025-05-14 23:36', 882.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24034', 1, '2025-05-26', 3, 1, 'BOD', '2025-05-15 09:15', '2025-05-15 19:15', 2242.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24034', 1, '2025-05-26', 3, 1, 'TSS', '2025-05-15 09:15', '2025-05-17 01:29', 777.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24035', 1, '2025-06-15', 3, 1, 'BOD', '2025-06-09 09:30', '2025-06-09 18:27', 2597.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24035', 1, '2025-06-15', 3, 1, 'TSS', '2025-06-09 09:30', '2025-06-10 17:35', 679.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24036', 1, '2025-06-30', 1, 1, 'BOD', '2025-06-21 08:15', '2025-06-22 12:57', 2027.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24036', 1, '2025-06-30', 1, 1, 'TSS', '2025-06-21 08:15', '2025-06-22 06:42', 876.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24037', 1, '2025-07-18', 2, 1, 'BOD', '2025-07-15 08:30', '2025-07-15 18:19', 2162.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24037', 1, '2025-07-18', 2, 1, 'TSS', '2025-07-15 08:30', '2025-07-15 23:54', 591.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24038', 1, '2025-07-30', 2, 1, 'BOD', '2025-07-19 09:15', '2025-07-20 08:29', 1710.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24038', 1, '2025-07-30', 2, 1, 'TSS', '2025-07-19 09:15', '2025-07-22 00:37', 908.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24039', 1, '2025-08-18', 3, 1, 'BOD', '2025-08-08 08:30', '2025-08-09 01:27', 2360.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24039', 1, '2025-08-18', 3, 1, 'TSS', '2025-08-08 08:30', '2025-08-11 03:45', 595.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24040', 1, '2025-09-03', 2, 1, 'BOD', '2025-08-24 09:00', '2025-08-24 20:59', 2179.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24040', 1, '2025-09-03', 2, 1, 'TSS', '2025-08-24 09:00', '2025-08-25 03:58', 660.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24041', 1, '2025-09-27', 1, 1, 'BOD', '2025-09-16 08:30', '2025-09-16 22:21', 2551.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24041', 1, '2025-09-27', 1, 1, 'TSS', '2025-09-16 08:30', '2025-09-18 22:28', 828.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24042', 1, '2025-10-05', 3, 1, 'BOD', '2025-09-24 07:00', '2025-09-24 19:30', 2230.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24042', 1, '2025-10-05', 3, 1, 'TSS', '2025-09-24 07:00', '2025-09-25 07:19', 775.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24043', 1, '2025-10-15', 2, 1, 'BOD', '2025-10-06 09:15', '2025-10-07 12:03', 2332.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24043', 1, '2025-10-15', 2, 1, 'TSS', '2025-10-06 09:15', '2025-10-07 00:33', 762.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24044', 1, '2025-10-29', 2, 1, 'BOD', '2025-10-23 07:30', '2025-10-23 23:21', 2295.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24044', 1, '2025-10-29', 2, 1, 'TSS', '2025-10-23 07:30', '2025-10-26 02:21', 700.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24045', 1, '2025-11-15', 2, 1, 'BOD', '2025-11-04 07:30', '2025-11-05 05:32', 1834.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24045', 1, '2025-11-15', 2, 1, 'TSS', '2025-11-04 07:30', '2025-11-05 06:53', 622.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24046', 1, '2025-11-28', 2, 1, 'BOD', '2025-11-19 09:30', '2025-11-20 02:57', 2259.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24046', 1, '2025-11-28', 2, 1, 'TSS', '2025-11-19 09:30', '2025-11-22 02:37', 825.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24047', 1, '2025-12-13', 2, 1, 'BOD', '2025-12-04 08:15', '2025-12-05 06:32', 2352.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24047', 1, '2025-12-13', 2, 1, 'TSS', '2025-12-04 08:15', '2025-12-05 23:45', 673.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24048', 1, '2025-12-20', 3, 1, 'BOD', '2025-12-12 08:15', '2025-12-13 12:15', 2187.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24048', 1, '2025-12-20', 3, 1, 'TSS', '2025-12-12 08:15', '2025-12-14 10:19', 851.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24073', 1, '2025-01-24', 1, 2, 'BOD', '2025-01-14 09:00', '2025-01-14 16:07', 701.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24073', 1, '2025-01-24', 1, 2, 'TSS', '2025-01-14 09:00', '2025-01-16 19:41', 458.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24074', 1, '2025-01-20', 1, 2, 'BOD', '2025-01-16 07:15', '2025-01-17 10:11', 684.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24074', 1, '2025-01-20', 1, 2, 'TSS', '2025-01-16 07:15', '2025-01-16 21:58', 366.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24075', 1, '2025-02-18', 2, 2, 'BOD', '2025-02-12 07:15', '2025-02-12 18:46', 890.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24075', 1, '2025-02-18', 2, 2, 'TSS', '2025-02-12 07:15', '2025-02-13 18:01', 459.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24076', 1, '2025-03-02', 3, 2, 'BOD', '2025-02-22 09:00', '2025-02-23 11:40', 863.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24076', 1, '2025-03-02', 3, 2, 'TSS', '2025-02-22 09:00', '2025-02-23 16:54', 439.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24077', 1, '2025-03-15', 2, 2, 'BOD', '2025-03-05 08:15', '2025-03-05 19:12', 630.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24077', 1, '2025-03-15', 2, 2, 'TSS', '2025-03-05 08:15', '2025-03-06 03:06', 387.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24078', 1, '2025-03-23', 1, 2, 'BOD', '2025-03-11 07:00', '2025-03-13 17:05', 707.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24078', 1, '2025-03-23', 1, 2, 'TSS', '2025-03-11 07:00', '2025-03-12 10:38', 496.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24079', 1, '2025-04-13', 3, 2, 'BOD', '2025-04-05 08:15', '2025-04-05 16:50', 648.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24079', 1, '2025-04-13', 3, 2, 'TSS', '2025-04-05 08:15', '2025-04-06 22:30', 442.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24080', 1, '2025-04-19', 3, 2, 'BOD', '2025-04-09 08:15', '2025-04-09 17:50', 642.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24080', 1, '2025-04-19', 3, 2, 'TSS', '2025-04-09 08:15', '2025-04-10 03:13', 371.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24081', 1, '2025-05-09', 2, 2, 'BOD', '2025-05-03 08:00', '2025-05-04 07:05', 923.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24081', 1, '2025-05-09', 2, 2, 'TSS', '2025-05-03 08:00', '2025-05-04 22:29', 336.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24082', 1, '2025-06-02', 2, 2, 'BOD', '2025-05-25 09:15', '2025-05-26 07:32', 591.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24082', 1, '2025-06-02', 2, 2, 'TSS', '2025-05-25 09:15', '2025-05-25 16:10', 487.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24083', 1, '2025-06-16', 1, 2, 'BOD', '2025-06-12 08:00', '2025-06-12 23:59', 586.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24083', 1, '2025-06-16', 1, 2, 'TSS', '2025-06-12 08:00', '2025-06-12 22:29', 337.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24084', 1, '2025-07-04', 3, 2, 'BOD', '2025-06-25 07:15', '2025-06-26 10:49', 808.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24084', 1, '2025-07-04', 3, 2, 'TSS', '2025-06-25 07:15', '2025-06-27 19:03', 454.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24085', 1, '2025-07-11', 1, 2, 'BOD', '2025-07-03 08:15', '2025-07-04 00:56', 858.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24085', 1, '2025-07-11', 1, 2, 'TSS', '2025-07-03 08:15', '2025-07-05 01:06', 491.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24086', 1, '2025-08-07', 1, 2, 'BOD', '2025-07-26 08:15', '2025-07-26 19:34', 592.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24086', 1, '2025-08-07', 1, 2, 'TSS', '2025-07-26 08:15', '2025-07-29 03:37', 355.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24087', 1, '2025-08-26', 3, 2, 'BOD', '2025-08-18 07:15', '2025-08-18 22:17', 799.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24087', 1, '2025-08-26', 3, 2, 'TSS', '2025-08-18 07:15', '2025-08-18 16:31', 339.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24088', 1, '2025-09-01', 3, 2, 'BOD', '2025-08-24 08:00', '2025-08-25 06:23', 840.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24088', 1, '2025-09-01', 3, 2, 'TSS', '2025-08-24 08:00', '2025-08-25 00:39', 464.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24089', 1, '2025-09-25', 3, 2, 'BOD', '2025-09-18 08:30', '2025-09-18 23:00', 688.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24089', 1, '2025-09-25', 3, 2, 'TSS', '2025-09-18 08:30', '2025-09-20 19:23', 449.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24090', 1, '2025-10-05', 1, 2, 'BOD', '2025-09-26 07:30', '2025-09-27 03:53', 832.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24090', 1, '2025-10-05', 1, 2, 'TSS', '2025-09-26 07:30', '2025-09-28 12:39', 345.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24091', 1, '2025-11-02', 3, 2, 'BOD', '2025-10-21 09:30', '2025-10-22 08:02', 599.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24091', 1, '2025-11-02', 3, 2, 'TSS', '2025-10-21 09:30', '2025-10-23 09:01', 480.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24092', 1, '2025-10-30', 1, 2, 'BOD', '2025-10-24 08:15', '2025-10-25 05:23', 767.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24092', 1, '2025-10-30', 1, 2, 'TSS', '2025-10-24 08:15', '2025-10-24 19:17', 436.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24093', 1, '2025-11-16', 3, 2, 'BOD', '2025-11-09 09:30', '2025-11-10 00:44', 851.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24093', 1, '2025-11-16', 3, 2, 'TSS', '2025-11-09 09:30', '2025-11-11 22:40', 353.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24094', 1, '2025-12-01', 2, 2, 'BOD', '2025-11-26 08:00', '2025-11-26 14:05', 761.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24094', 1, '2025-12-01', 2, 2, 'TSS', '2025-11-26 08:00', '2025-11-28 14:27', 379.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24095', 1, '2025-12-11', 1, 2, 'BOD', '2025-12-05 09:00', '2025-12-06 00:22', 574.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24095', 1, '2025-12-11', 1, 2, 'TSS', '2025-12-05 09:00', '2025-12-08 00:15', 486.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24096', 1, '2025-12-11', 2, 2, 'BOD', '2025-12-06 08:00', '2025-12-07 02:06', 862.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24096', 1, '2025-12-11', 2, 2, 'TSS', '2025-12-06 08:00', '2025-12-06 22:08', 311.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7025', 1, '2025-01-12', 3, 3, 'BOD', '2025-01-07 08:30', '2025-01-08 01:34', 2177.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7025', 1, '2025-01-12', 3, 3, 'TSS', '2025-01-07 08:30', '2025-01-09 14:37', 764.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7026', 1, '2025-01-26', 3, 3, 'BOD', '2025-01-21 08:00', '2025-01-22 11:59', 2282.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7026', 1, '2025-01-26', 3, 3, 'TSS', '2025-01-21 08:00', '2025-01-23 08:23', 678.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7027', 1, '2025-02-17', 3, 3, 'BOD', '2025-02-09 08:00', '2025-02-10 05:25', 1884.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7027', 1, '2025-02-17', 3, 3, 'TSS', '2025-02-09 08:00', '2025-02-10 09:56', 768.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7028', 1, '2025-03-09', 3, 3, 'BOD', '2025-02-24 08:15', '2025-02-25 00:44', 2434.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7028', 1, '2025-03-09', 3, 3, 'TSS', '2025-02-24 08:15', '2025-02-27 03:11', 911.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7029', 1, '2025-03-22', 3, 3, 'BOD', '2025-03-16 09:30', '2025-03-16 15:14', 2228.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7029', 1, '2025-03-22', 3, 3, 'TSS', '2025-03-16 09:30', '2025-03-19 07:02', 732.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7030', 1, '2025-03-28', 1, 3, 'BOD', '2025-03-18 09:00', '2025-03-18 16:04', 1726.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7030', 1, '2025-03-28', 1, 3, 'TSS', '2025-03-18 09:00', '2025-03-19 12:03', 835.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7031', 1, '2025-04-21', 1, 3, 'BOD', '2025-04-09 08:00', '2025-04-09 18:11', 2686.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7031', 1, '2025-04-21', 1, 3, 'TSS', '2025-04-09 08:00', '2025-04-11 13:22', 693.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7032', 1, '2025-04-25', 2, 3, 'BOD', '2025-04-14 09:15', '2025-04-15 00:11', 2423.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7032', 1, '2025-04-25', 2, 3, 'TSS', '2025-04-14 09:15', '2025-04-16 07:15', 873.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7033', 1, '2025-05-18', 3, 3, 'BOD', '2025-05-10 07:15', '2025-05-11 00:50', 1912.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7033', 1, '2025-05-18', 3, 3, 'TSS', '2025-05-10 07:15', '2025-05-12 13:19', 814.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7034', 1, '2025-06-03', 2, 3, 'BOD', '2025-05-25 07:00', '2025-05-25 21:21', 2150.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7034', 1, '2025-06-03', 2, 3, 'TSS', '2025-05-25 07:00', '2025-05-25 14:31', 752.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7035', 1, '2025-06-19', 2, 3, 'BOD', '2025-06-10 07:30', '2025-06-11 06:44', 2170.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7035', 1, '2025-06-19', 2, 3, 'TSS', '2025-06-10 07:30', '2025-06-12 03:18', 905.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7036', 1, '2025-06-22', 2, 3, 'BOD', '2025-06-15 09:30', '2025-06-16 13:58', 2148.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7036', 1, '2025-06-22', 2, 3, 'TSS', '2025-06-15 09:30', '2025-06-16 20:05', 899.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7037', 1, '2025-07-18', 1, 3, 'BOD', '2025-07-11 07:30', '2025-07-11 14:37', 2937.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7037', 1, '2025-07-18', 1, 3, 'TSS', '2025-07-11 07:30', '2025-07-13 19:53', 1025.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7038', 1, '2025-07-17', 1, 3, 'BOD', '2025-07-12 07:00', '2025-07-12 20:14', 1872.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7038', 1, '2025-07-17', 1, 3, 'TSS', '2025-07-12 07:00', '2025-07-14 22:00', 986.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7039', 1, '2025-08-17', 3, 3, 'BOD', '2025-08-05 09:30', '2025-08-05 19:27', 1941.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7039', 1, '2025-08-17', 3, 3, 'TSS', '2025-08-05 09:30', '2025-08-08 07:21', 734.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7040', 1, '2025-08-21', 2, 3, 'BOD', '2025-08-17 09:15', '2025-08-17 16:25', 2405.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7040', 1, '2025-08-21', 2, 3, 'TSS', '2025-08-17 09:15', '2025-08-18 23:12', 886.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7041', 1, '2025-09-23', 3, 3, 'BOD', '2025-09-13 09:30', '2025-09-14 13:04', 2350.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7041', 1, '2025-09-23', 3, 3, 'TSS', '2025-09-13 09:30', '2025-09-14 23:28', 634.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7042', 1, '2025-10-06', 3, 3, 'BOD', '2025-09-25 07:15', '2025-09-27 13:09', 2724.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7042', 1, '2025-10-06', 3, 3, 'TSS', '2025-09-25 07:15', '2025-09-27 12:01', 622.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7043', 1, '2025-10-23', 3, 3, 'BOD', '2025-10-12 07:15', '2025-10-12 12:21', 1943.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7043', 1, '2025-10-23', 3, 3, 'TSS', '2025-10-12 07:15', '2025-10-14 17:50', 998.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7044', 1, '2025-10-30', 1, 3, 'BOD', '2025-10-20 09:30', '2025-10-20 15:22', 1915.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7044', 1, '2025-10-30', 1, 3, 'TSS', '2025-10-20 09:30', '2025-10-21 14:00', 924.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7045', 1, '2025-11-26', 3, 3, 'BOD', '2025-11-14 08:00', '2025-11-15 07:21', 2619.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7045', 1, '2025-11-26', 3, 3, 'TSS', '2025-11-14 08:00', '2025-11-16 20:00', 788.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7046', 1, '2025-11-30', 2, 3, 'BOD', '2025-11-24 09:30', '2025-11-24 20:30', 2637.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7046', 1, '2025-11-30', 2, 3, 'TSS', '2025-11-24 09:30', '2025-11-26 11:00', 930.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7047', 1, '2025-12-20', 1, 3, 'BOD', '2025-12-16 07:15', '2025-12-16 11:57', 2830.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7047', 1, '2025-12-20', 1, 3, 'TSS', '2025-12-16 07:15', '2025-12-17 21:22', 970.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7048', 1, '2025-12-28', 3, 3, 'BOD', '2025-12-21 08:30', '2025-12-22 00:02', 2145.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7048', 1, '2025-12-28', 3, 3, 'TSS', '2025-12-21 08:30', '2025-12-22 18:12', 835.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24133', 1, '2025-01-11', 2, 4, 'BOD', '2025-01-05 09:15', '2025-01-06 00:10', 1208.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24133', 1, '2025-01-11', 2, 4, 'TSS', '2025-01-05 09:15', '2025-01-05 23:49', 1018.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24134', 1, '2025-01-24', 3, 4, 'BOD', '2025-01-20 08:00', '2025-01-20 20:45', 1035.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24134', 1, '2025-01-24', 3, 4, 'TSS', '2025-01-20 08:00', '2025-01-21 01:40', 1040.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24135', 1, '2025-02-02', 1, 4, 'BOD', '2025-01-24 07:15', '2025-01-25 11:44', 1377.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24135', 1, '2025-02-02', 1, 4, 'TSS', '2025-01-24 07:15', '2025-01-26 19:38', 754.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24136', 1, '2025-02-14', 2, 4, 'BOD', '2025-02-03 08:30', '2025-02-04 07:17', 1397.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24136', 1, '2025-02-14', 2, 4, 'TSS', '2025-02-03 08:30', '2025-02-03 20:38', 927.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24137', 1, '2025-02-23', 3, 4, 'BOD', '2025-02-12 09:00', '2025-02-12 19:14', 1487.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24137', 1, '2025-02-23', 3, 4, 'TSS', '2025-02-12 09:00', '2025-02-14 09:44', 784.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24138', 1, '2025-02-23', 3, 4, 'BOD', '2025-02-18 09:00', '2025-02-18 17:43', 1128.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24138', 1, '2025-02-23', 3, 4, 'TSS', '2025-02-18 09:00', '2025-02-19 15:27', 885.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24139', 1, '2025-03-22', 2, 4, 'BOD', '2025-03-11 08:00', '2025-03-11 16:48', 1309.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24139', 1, '2025-03-22', 2, 4, 'TSS', '2025-03-11 08:00', '2025-03-13 11:11', 953.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24140', 1, '2025-03-24', 2, 4, 'BOD', '2025-03-19 08:30', '2025-03-20 06:51', 1385.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24140', 1, '2025-03-24', 2, 4, 'TSS', '2025-03-19 08:30', '2025-03-19 15:23', 1040.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24141', 1, '2025-04-02', 3, 4, 'BOD', '2025-03-26 07:30', '2025-03-27 07:30', 1068.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24141', 1, '2025-04-02', 3, 4, 'TSS', '2025-03-26 07:30', '2025-03-28 23:28', 913.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24142', 1, '2025-04-18', 1, 4, 'BOD', '2025-04-08 07:30', '2025-04-09 07:22', 975.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24142', 1, '2025-04-18', 1, 4, 'TSS', '2025-04-08 07:30', '2025-04-11 04:34', 752.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24143', 1, '2025-04-20', 3, 4, 'BOD', '2025-04-09 08:15', '2025-04-10 08:00', 1517.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24143', 1, '2025-04-20', 3, 4, 'TSS', '2025-04-09 08:15', '2025-04-10 12:17', 933.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24144', 1, '2025-04-25', 2, 4, 'BOD', '2025-04-15 07:30', '2025-04-15 11:56', 1455.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24144', 1, '2025-04-25', 2, 4, 'TSS', '2025-04-15 07:30', '2025-04-17 11:18', 983.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24145', 1, '2025-05-13', 1, 4, 'BOD', '2025-05-04 08:00', '2025-05-05 02:40', 1408.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24145', 1, '2025-05-13', 1, 4, 'TSS', '2025-05-04 08:00', '2025-05-07 00:26', 1068.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24146', 1, '2025-05-26', 3, 4, 'BOD', '2025-05-15 09:30', '2025-05-16 11:35', 1002.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24146', 1, '2025-05-26', 3, 4, 'TSS', '2025-05-15 09:30', '2025-05-18 03:49', 982.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24147', 1, '2025-05-22', 3, 4, 'BOD', '2025-05-16 08:00', '2025-05-16 14:22', 1321.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24147', 1, '2025-05-22', 3, 4, 'TSS', '2025-05-16 08:00', '2025-05-17 22:36', 941.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24148', 1, '2025-06-07', 3, 4, 'BOD', '2025-06-03 09:00', '2025-06-04 13:25', 1080.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24148', 1, '2025-06-07', 3, 4, 'TSS', '2025-06-03 09:00', '2025-06-04 18:58', 939.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24149', 1, '2025-06-17', 3, 4, 'BOD', '2025-06-08 08:00', '2025-06-08 15:44', 1345.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24149', 1, '2025-06-17', 3, 4, 'TSS', '2025-06-08 08:00', '2025-06-10 03:06', 956.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24150', 1, '2025-06-30', 1, 4, 'BOD', '2025-06-24 08:15', '2025-06-24 16:22', 1628.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24150', 1, '2025-06-30', 1, 4, 'TSS', '2025-06-24 08:15', '2025-06-26 11:50', 718.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24151', 1, '2025-07-12', 1, 4, 'BOD', '2025-07-04 09:00', '2025-07-04 21:38', 1295.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24151', 1, '2025-07-12', 1, 4, 'TSS', '2025-07-04 09:00', '2025-07-04 20:10', 893.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24152', 1, '2025-07-15', 2, 4, 'BOD', '2025-07-06 08:15', '2025-07-06 21:28', 1089.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24152', 1, '2025-07-15', 2, 4, 'TSS', '2025-07-06 08:15', '2025-07-08 17:21', 771.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24153', 1, '2025-07-20', 2, 4, 'BOD', '2025-07-12 09:00', '2025-07-12 13:48', 1282.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24153', 1, '2025-07-20', 2, 4, 'TSS', '2025-07-12 09:00', '2025-07-14 19:59', 1024.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24154', 1, '2025-08-07', 1, 4, 'BOD', '2025-08-03 08:00', '2025-08-03 22:26', 1493.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24154', 1, '2025-08-07', 1, 4, 'TSS', '2025-08-03 08:00', '2025-08-04 19:59', 719.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24155', 1, '2025-08-24', 3, 4, 'BOD', '2025-08-16 08:15', '2025-08-17 06:33', 1524.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24155', 1, '2025-08-24', 3, 4, 'TSS', '2025-08-16 08:15', '2025-08-18 04:54', 1072.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24156', 1, '2025-08-30', 2, 4, 'BOD', '2025-08-25 09:30', '2025-08-27 12:43', 1116.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24156', 1, '2025-08-30', 2, 4, 'TSS', '2025-08-25 09:30', '2025-08-26 20:21', 1117.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24157', 1, '2025-09-15', 2, 4, 'BOD', '2025-09-04 08:30', '2025-09-04 20:27', 1207.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24157', 1, '2025-09-15', 2, 4, 'TSS', '2025-09-04 08:30', '2025-09-05 04:07', 984.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24158', 1, '2025-09-19', 2, 4, 'BOD', '2025-09-08 07:15', '2025-09-08 14:24', 1007.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24158', 1, '2025-09-19', 2, 4, 'TSS', '2025-09-08 07:15', '2025-09-10 14:00', 905.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24159', 1, '2025-09-14', 1, 4, 'BOD', '2025-09-09 08:00', '2025-09-09 15:50', 1098.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24159', 1, '2025-09-14', 1, 4, 'TSS', '2025-09-09 08:00', '2025-09-09 20:20', 1090.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24160', 1, '2025-10-13', 1, 4, 'BOD', '2025-10-04 08:30', '2025-10-05 12:52', 1330.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24160', 1, '2025-10-13', 1, 4, 'TSS', '2025-10-04 08:30', '2025-10-05 20:23', 748.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24161', 1, '2025-10-14', 2, 4, 'BOD', '2025-10-06 09:15', '2025-10-07 04:10', 981.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24161', 1, '2025-10-14', 2, 4, 'TSS', '2025-10-06 09:15', '2025-10-08 12:29', 892.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24162', 1, '2025-11-02', 3, 4, 'BOD', '2025-10-26 08:30', '2025-10-27 13:52', 1296.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24162', 1, '2025-11-02', 3, 4, 'TSS', '2025-10-26 08:30', '2025-10-27 00:29', 1042.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24163', 1, '2025-11-18', 3, 4, 'BOD', '2025-11-11 07:30', '2025-11-12 10:03', 1339.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24163', 1, '2025-11-18', 3, 4, 'TSS', '2025-11-11 07:30', '2025-11-13 08:25', 832.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24164', 1, '2025-11-21', 3, 4, 'BOD', '2025-11-12 07:00', '2025-11-12 22:41', 1501.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24164', 1, '2025-11-21', 3, 4, 'TSS', '2025-11-12 07:00', '2025-11-15 04:23', 920.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24165', 1, '2025-12-04', 1, 4, 'BOD', '2025-11-25 09:00', '2025-11-26 01:36', 1120.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24165', 1, '2025-12-04', 1, 4, 'TSS', '2025-11-25 09:00', '2025-11-25 22:57', 1027.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24166', 1, '2025-12-18', 1, 4, 'BOD', '2025-12-09 09:15', '2025-12-10 01:28', 1475.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24166', 1, '2025-12-18', 1, 4, 'TSS', '2025-12-09 09:15', '2025-12-12 03:17', 933.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24167', 1, '2025-12-23', 3, 4, 'BOD', '2025-12-15 09:30', '2025-12-16 12:20', 1094.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24167', 1, '2025-12-23', 3, 4, 'TSS', '2025-12-15 09:30', '2025-12-18 04:27', 1044.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24168', 1, '2026-01-05', 2, 4, 'BOD', '2025-12-26 09:15', '2025-12-26 14:10', 1356.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24168', 1, '2026-01-05', 2, 4, 'TSS', '2025-12-26 09:15', '2025-12-27 14:57', 768.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24193', 1, '2025-01-18', 1, 5, 'BOD', '2025-01-08 08:30', '2025-01-09 00:19', 787.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24193', 1, '2025-01-18', 1, 5, 'TSS', '2025-01-08 08:30', '2025-01-09 08:14', 709.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24194', 1, '2025-01-21', 2, 5, 'BOD', '2025-01-14 07:30', '2025-01-14 23:20', 1084.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24194', 1, '2025-01-21', 2, 5, 'TSS', '2025-01-14 07:30', '2025-01-15 03:14', 693.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24195', 1, '2025-02-13', 1, 5, 'BOD', '2025-02-04 09:00', '2025-02-04 22:05', 935.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24195', 1, '2025-02-13', 1, 5, 'TSS', '2025-02-04 09:00', '2025-02-04 17:30', 750.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24196', 1, '2025-02-13', 3, 5, 'BOD', '2025-02-06 07:15', '2025-02-07 11:10', 861.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24196', 1, '2025-02-13', 3, 5, 'TSS', '2025-02-06 07:15', '2025-02-07 11:37', 677.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24197', 1, '2025-03-16', 2, 5, 'BOD', '2025-03-06 09:15', '2025-03-07 12:19', 872.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24197', 1, '2025-03-16', 2, 5, 'TSS', '2025-03-06 09:15', '2025-03-08 09:37', 625.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24198', 1, '2025-03-17', 1, 5, 'BOD', '2025-03-08 08:15', '2025-03-10 14:22', 728.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24198', 1, '2025-03-17', 1, 5, 'TSS', '2025-03-08 08:15', '2025-03-10 15:31', 764.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24199', 1, '2025-04-22', 2, 5, 'BOD', '2025-04-15 09:30', '2025-04-16 08:42', 1044.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24199', 1, '2025-04-22', 2, 5, 'TSS', '2025-04-15 09:30', '2025-04-16 12:19', 697.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24200', 1, '2025-05-08', 2, 5, 'BOD', '2025-04-26 09:30', '2025-04-26 14:22', 1014.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24200', 1, '2025-05-08', 2, 5, 'TSS', '2025-04-26 09:30', '2025-04-28 14:43', 655.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24201', 1, '2025-05-23', 2, 5, 'BOD', '2025-05-14 08:15', '2025-05-14 14:47', 736.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24201', 1, '2025-05-23', 2, 5, 'TSS', '2025-05-14 08:15', '2025-05-14 16:21', 528.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24202', 1, '2025-05-29', 2, 5, 'BOD', '2025-05-26 07:30', '2025-05-26 21:17', 846.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24202', 1, '2025-05-29', 2, 5, 'TSS', '2025-05-26 07:30', '2025-05-26 19:44', 736.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24203', 1, '2025-06-21', 3, 5, 'BOD', '2025-06-08 07:30', '2025-06-08 18:21', 701.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24203', 1, '2025-06-21', 3, 5, 'TSS', '2025-06-08 07:30', '2025-06-11 05:00', 790.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24204', 1, '2025-06-15', 2, 5, 'BOD', '2025-06-09 08:30', '2025-06-10 03:07', 970.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24204', 1, '2025-06-15', 2, 5, 'TSS', '2025-06-09 08:30', '2025-06-10 05:02', 784.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24205', 1, '2025-07-18', 3, 5, 'BOD', '2025-07-07 08:30', '2025-07-08 05:07', 857.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24205', 1, '2025-07-18', 3, 5, 'TSS', '2025-07-07 08:30', '2025-07-08 23:00', 822.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24206', 1, '2025-08-01', 3, 5, 'BOD', '2025-07-23 08:15', '2025-07-24 07:53', 878.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24206', 1, '2025-08-01', 3, 5, 'TSS', '2025-07-23 08:15', '2025-07-24 13:11', 562.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24207', 1, '2025-08-12', 3, 5, 'BOD', '2025-08-05 07:00', '2025-08-05 22:36', 1056.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24207', 1, '2025-08-12', 3, 5, 'TSS', '2025-08-05 07:00', '2025-08-06 01:11', 622.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24208', 1, '2025-08-26', 3, 5, 'BOD', '2025-08-21 09:15', '2025-08-22 11:04', 1064.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24208', 1, '2025-08-26', 3, 5, 'TSS', '2025-08-21 09:15', '2025-08-22 23:20', 526.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24209', 1, '2025-09-16', 2, 5, 'BOD', '2025-09-11 09:00', '2025-09-12 00:59', 1048.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24209', 1, '2025-09-16', 2, 5, 'TSS', '2025-09-11 09:00', '2025-09-13 14:09', 847.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24210', 1, '2025-09-22', 2, 5, 'BOD', '2025-09-17 07:15', '2025-09-18 08:34', 1010.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24210', 1, '2025-09-22', 2, 5, 'TSS', '2025-09-17 07:15', '2025-09-17 20:19', 717.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24211', 1, '2025-10-14', 3, 5, 'BOD', '2025-10-09 07:15', '2025-10-09 22:55', 853.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24211', 1, '2025-10-14', 3, 5, 'TSS', '2025-10-09 07:15', '2025-10-10 17:18', 748.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24212', 1, '2025-10-22', 1, 5, 'BOD', '2025-10-12 07:15', '2025-10-12 16:31', 1001.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24212', 1, '2025-10-22', 1, 5, 'TSS', '2025-10-12 07:15', '2025-10-14 05:29', 808.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24213', 1, '2025-11-29', 2, 5, 'BOD', '2025-11-17 08:00', '2025-11-18 10:26', 925.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24213', 1, '2025-11-29', 2, 5, 'TSS', '2025-11-17 08:00', '2025-11-19 09:33', 640.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24214', 1, '2025-11-30', 3, 5, 'BOD', '2025-11-21 07:15', '2025-11-22 04:00', 1055.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24214', 1, '2025-11-30', 3, 5, 'TSS', '2025-11-21 07:15', '2025-11-23 21:58', 786.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24215', 1, '2025-12-16', 1, 5, 'BOD', '2025-12-06 07:15', '2025-12-07 10:08', 909.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24215', 1, '2025-12-16', 1, 5, 'TSS', '2025-12-06 07:15', '2025-12-07 11:50', 824.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24216', 1, '2025-12-19', 3, 5, 'BOD', '2025-12-13 09:30', '2025-12-14 00:22', 967.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24216', 1, '2025-12-19', 3, 5, 'TSS', '2025-12-13 09:30', '2025-12-15 00:33', 627.7, @qa);
CALL sp_add_lab_result(2, 'PA-51037', 1, '2025-01-10', 2, 6, 'BOD', '2025-01-04 08:30', '2025-01-04 18:43', 1560.2, @qa);
CALL sp_add_lab_result(2, 'PA-51037', 1, '2025-01-10', 2, 6, 'TSS', '2025-01-04 08:30', '2025-01-05 06:21', 618.0, @qa);
CALL sp_add_lab_result(2, 'PA-51038', 1, '2025-01-15', 2, 6, 'BOD', '2025-01-08 09:15', '2025-01-09 07:13', 1422.8, @qa);
CALL sp_add_lab_result(2, 'PA-51038', 1, '2025-01-15', 2, 6, 'TSS', '2025-01-08 09:15', '2025-01-10 19:43', 543.3, @qa);
CALL sp_add_lab_result(2, 'PA-51039', 1, '2025-01-14', 2, 6, 'BOD', '2025-01-09 08:15', '2025-01-10 11:05', 1392.7, @qa);
CALL sp_add_lab_result(2, 'PA-51039', 1, '2025-01-14', 2, 6, 'TSS', '2025-01-09 08:15', '2025-01-11 00:53', 564.0, @qa);
CALL sp_add_lab_result(2, 'PA-51040', 1, '2025-02-17', 2, 6, 'BOD', '2025-02-10 07:30', '2025-02-11 07:41', 1441.7, @qa);
CALL sp_add_lab_result(2, 'PA-51040', 1, '2025-02-17', 2, 6, 'TSS', '2025-02-10 07:30', '2025-02-13 06:03', 530.4, @qa);
CALL sp_add_lab_result(2, 'PA-51041', 1, '2025-02-18', 2, 6, 'BOD', '2025-02-11 08:15', '2025-02-11 19:31', 1454.7, @qa);
CALL sp_add_lab_result(2, 'PA-51041', 1, '2025-02-18', 2, 6, 'TSS', '2025-02-11 08:15', '2025-02-13 08:15', 649.9, @qa);
CALL sp_add_lab_result(2, 'PA-51042', 1, '2025-03-04', 3, 6, 'BOD', '2025-02-26 08:00', '2025-02-27 01:38', 1905.4, @qa);
CALL sp_add_lab_result(2, 'PA-51042', 1, '2025-03-04', 3, 6, 'TSS', '2025-02-26 08:00', '2025-02-26 18:31', 610.2, @qa);
CALL sp_add_lab_result(2, 'PA-51043', 1, '2025-03-16', 2, 6, 'BOD', '2025-03-07 07:30', '2025-03-08 12:39', 1424.7, @qa);
CALL sp_add_lab_result(2, 'PA-51043', 1, '2025-03-16', 2, 6, 'TSS', '2025-03-07 07:30', '2025-03-07 14:23', 612.3, @qa);
CALL sp_add_lab_result(2, 'PA-51044', 1, '2025-03-22', 1, 6, 'BOD', '2025-03-15 09:30', '2025-03-16 06:20', 1566.0, @qa);
CALL sp_add_lab_result(2, 'PA-51044', 1, '2025-03-22', 1, 6, 'TSS', '2025-03-15 09:30', '2025-03-16 05:54', 555.3, @qa);
CALL sp_add_lab_result(2, 'PA-51045', 1, '2025-03-25', 2, 6, 'BOD', '2025-03-20 08:00', '2025-03-21 07:31', 1582.7, @qa);
CALL sp_add_lab_result(2, 'PA-51045', 1, '2025-03-25', 2, 6, 'TSS', '2025-03-20 08:00', '2025-03-22 07:43', 567.5, @qa);
CALL sp_add_lab_result(2, 'PA-51046', 1, '2025-04-10', 3, 6, 'BOD', '2025-04-03 07:30', '2025-04-04 07:46', 1605.7, @qa);
CALL sp_add_lab_result(2, 'PA-51046', 1, '2025-04-10', 3, 6, 'TSS', '2025-04-03 07:30', '2025-04-06 01:18', 665.3, @qa);
CALL sp_add_lab_result(2, 'PA-51047', 1, '2025-04-14', 2, 6, 'BOD', '2025-04-09 09:00', '2025-04-10 11:53', 1366.0, @qa);
CALL sp_add_lab_result(2, 'PA-51047', 1, '2025-04-14', 2, 6, 'TSS', '2025-04-09 09:00', '2025-04-10 12:53', 488.0, @qa);
CALL sp_add_lab_result(2, 'PA-51048', 1, '2025-04-23', 1, 6, 'BOD', '2025-04-18 07:00', '2025-04-18 18:37', 1942.5, @qa);
CALL sp_add_lab_result(2, 'PA-51048', 1, '2025-04-23', 1, 6, 'TSS', '2025-04-18 07:00', '2025-04-18 23:55', 578.4, @qa);
CALL sp_add_lab_result(2, 'PA-51049', 1, '2025-05-07', 2, 6, 'BOD', '2025-05-03 08:00', '2025-05-03 17:32', 1928.9, @qa);
CALL sp_add_lab_result(2, 'PA-51049', 1, '2025-05-07', 2, 6, 'TSS', '2025-05-03 08:00', '2025-05-03 22:29', 615.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24217', 1, '2025-05-15', 2, 6, 'BOD', '2025-05-05 07:30', '2025-05-06 09:09', 1304.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24217', 1, '2025-05-15', 2, 6, 'TSS', '2025-05-05 07:30', '2025-05-06 11:33', 561.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24218', 1, '2025-05-25', 1, 6, 'BOD', '2025-05-16 08:15', '2025-05-16 18:56', 1894.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24218', 1, '2025-05-25', 1, 6, 'TSS', '2025-05-16 08:15', '2025-05-17 16:22', 453.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24219', 1, '2025-06-23', 2, 6, 'BOD', '2025-06-14 07:30', '2025-06-15 12:06', 1880.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24219', 1, '2025-06-23', 2, 6, 'TSS', '2025-06-14 07:30', '2025-06-16 06:43', 586.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24220', 1, '2025-06-25', 3, 6, 'BOD', '2025-06-19 07:30', '2025-06-20 12:26', 2026.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24220', 1, '2025-06-25', 3, 6, 'TSS', '2025-06-19 07:30', '2025-06-20 23:49', 479.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24221', 1, '2025-07-04', 1, 6, 'BOD', '2025-06-26 08:00', '2025-06-26 12:43', 1719.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24221', 1, '2025-07-04', 1, 6, 'TSS', '2025-06-26 08:00', '2025-06-26 18:09', 631.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24222', 1, '2025-07-15', 1, 6, 'BOD', '2025-07-06 09:30', '2025-07-07 01:16', 1312.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24222', 1, '2025-07-15', 1, 6, 'TSS', '2025-07-06 09:30', '2025-07-07 06:46', 744.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24223', 1, '2025-07-13', 3, 6, 'BOD', '2025-07-07 07:15', '2025-07-09 16:12', 2007.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24223', 1, '2025-07-13', 3, 6, 'TSS', '2025-07-07 07:15', '2025-07-10 05:54', 737.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24224', 1, '2025-07-31', 1, 6, 'BOD', '2025-07-20 07:00', '2025-07-21 07:32', 1763.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24224', 1, '2025-07-31', 1, 6, 'TSS', '2025-07-20 07:00', '2025-07-21 15:08', 493.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24225', 1, '2025-08-15', 2, 6, 'BOD', '2025-08-09 09:00', '2025-08-09 19:33', 2086.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24225', 1, '2025-08-15', 2, 6, 'TSS', '2025-08-09 09:00', '2025-08-11 04:30', 624.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24226', 1, '2025-08-27', 3, 6, 'BOD', '2025-08-23 08:00', '2025-08-24 06:15', 1989.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24226', 1, '2025-08-27', 3, 6, 'TSS', '2025-08-23 08:00', '2025-08-24 14:37', 466.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24227', 1, '2025-08-30', 1, 6, 'BOD', '2025-08-25 07:15', '2025-08-26 10:45', 1958.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24227', 1, '2025-08-30', 1, 6, 'TSS', '2025-08-25 07:15', '2025-08-27 15:48', 649.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24228', 1, '2025-09-13', 1, 6, 'BOD', '2025-09-04 07:15', '2025-09-04 23:37', 1601.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24228', 1, '2025-09-13', 1, 6, 'TSS', '2025-09-04 07:15', '2025-09-06 00:03', 569.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24229', 1, '2025-09-12', 1, 6, 'BOD', '2025-09-05 07:15', '2025-09-05 15:00', 1608.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24229', 1, '2025-09-12', 1, 6, 'TSS', '2025-09-05 07:15', '2025-09-07 07:04', 588.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24230', 1, '2025-09-29', 2, 6, 'BOD', '2025-09-24 07:00', '2025-09-24 21:16', 1380.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24230', 1, '2025-09-29', 2, 6, 'TSS', '2025-09-24 07:00', '2025-09-25 09:19', 704.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24231', 1, '2025-10-11', 2, 6, 'BOD', '2025-10-03 07:30', '2025-10-03 12:59', 1399.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24231', 1, '2025-10-11', 2, 6, 'TSS', '2025-10-03 07:30', '2025-10-03 20:02', 645.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24232', 1, '2025-10-22', 1, 6, 'BOD', '2025-10-10 09:30', '2025-10-11 13:27', 1694.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24232', 1, '2025-10-22', 1, 6, 'TSS', '2025-10-10 09:30', '2025-10-13 00:57', 455.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24233', 1, '2025-10-18', 2, 6, 'BOD', '2025-10-12 08:30', '2025-10-12 21:27', 1485.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24233', 1, '2025-10-18', 2, 6, 'TSS', '2025-10-12 08:30', '2025-10-13 00:45', 636.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24234', 1, '2025-11-14', 2, 6, 'BOD', '2025-11-05 08:15', '2025-11-06 09:28', 1442.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24234', 1, '2025-11-14', 2, 6, 'TSS', '2025-11-05 08:15', '2025-11-07 18:33', 649.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24235', 1, '2025-11-22', 2, 6, 'BOD', '2025-11-13 07:15', '2025-11-13 23:50', 1845.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24235', 1, '2025-11-22', 2, 6, 'TSS', '2025-11-13 07:15', '2025-11-15 05:00', 596.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24236', 1, '2025-11-25', 2, 6, 'BOD', '2025-11-17 09:15', '2025-11-17 18:21', 1379.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24236', 1, '2025-11-25', 2, 6, 'TSS', '2025-11-17 09:15', '2025-11-18 08:23', 592.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24237', 1, '2025-12-20', 1, 6, 'BOD', '2025-12-13 08:00', '2025-12-14 07:24', 1852.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24237', 1, '2025-12-20', 1, 6, 'TSS', '2025-12-13 08:00', '2025-12-15 08:29', 520.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24238', 1, '2025-12-25', 1, 6, 'BOD', '2025-12-19 07:00', '2025-12-19 16:03', 1502.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24238', 1, '2025-12-25', 1, 6, 'TSS', '2025-12-19 07:00', '2025-12-20 21:21', 543.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24239', 1, '2025-12-29', 2, 6, 'BOD', '2025-12-22 08:00', '2025-12-23 07:04', 1958.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24239', 1, '2025-12-29', 2, 6, 'TSS', '2025-12-22 08:00', '2025-12-24 12:26', 550.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7073', 1, '2025-01-25', 2, 7, 'BOD', '2025-01-13 09:00', '2025-01-13 19:17', 1133.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7073', 1, '2025-01-25', 2, 7, 'TSS', '2025-01-13 09:00', '2025-01-15 10:52', 560.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7074', 1, '2025-01-26', 1, 7, 'BOD', '2025-01-19 08:30', '2025-01-19 16:16', 1261.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7074', 1, '2025-01-26', 1, 7, 'TSS', '2025-01-19 08:30', '2025-01-21 08:50', 484.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7075', 1, '2025-02-12', 3, 7, 'BOD', '2025-02-06 07:00', '2025-02-06 18:27', 1696.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7075', 1, '2025-02-12', 3, 7, 'TSS', '2025-02-06 07:00', '2025-02-07 04:19', 635.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7076', 1, '2025-03-06', 2, 7, 'BOD', '2025-02-23 07:30', '2025-02-24 04:59', 1149.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7076', 1, '2025-03-06', 2, 7, 'TSS', '2025-02-23 07:30', '2025-02-25 20:33', 391.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7077', 1, '2025-03-26', 1, 7, 'BOD', '2025-03-16 09:00', '2025-03-16 21:33', 1584.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7077', 1, '2025-03-26', 1, 7, 'TSS', '2025-03-16 09:00', '2025-03-18 06:14', 474.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7078', 1, '2025-04-06', 3, 7, 'BOD', '2025-03-25 09:30', '2025-03-25 22:01', 1195.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7078', 1, '2025-04-06', 3, 7, 'TSS', '2025-03-25 09:30', '2025-03-27 00:05', 407.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7079', 1, '2025-04-20', 3, 7, 'BOD', '2025-04-09 08:00', '2025-04-09 19:51', 1314.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7079', 1, '2025-04-20', 3, 7, 'TSS', '2025-04-09 08:00', '2025-04-10 16:32', 519.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7080', 1, '2025-05-03', 3, 7, 'BOD', '2025-04-26 09:30', '2025-04-27 14:09', 1220.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7080', 1, '2025-05-03', 3, 7, 'TSS', '2025-04-26 09:30', '2025-04-27 05:28', 428.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7081', 1, '2025-05-10', 2, 7, 'BOD', '2025-05-06 09:30', '2025-05-06 13:58', 1448.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7081', 1, '2025-05-10', 2, 7, 'TSS', '2025-05-06 09:30', '2025-05-07 09:55', 649.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7082', 1, '2025-05-15', 3, 7, 'BOD', '2025-05-07 08:15', '2025-05-07 13:30', 1208.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7082', 1, '2025-05-15', 3, 7, 'TSS', '2025-05-07 08:15', '2025-05-09 08:55', 447.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7083', 1, '2025-06-14', 3, 7, 'BOD', '2025-06-07 07:00', '2025-06-07 12:59', 1624.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7083', 1, '2025-06-14', 3, 7, 'TSS', '2025-06-07 07:00', '2025-06-08 00:51', 560.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7084', 1, '2025-07-08', 2, 7, 'BOD', '2025-06-26 09:15', '2025-06-28 11:43', 1626.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7084', 1, '2025-07-08', 2, 7, 'TSS', '2025-06-26 09:15', '2025-06-26 19:29', 559.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7085', 1, '2025-07-15', 2, 7, 'BOD', '2025-07-04 08:00', '2025-07-05 04:56', 1358.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7085', 1, '2025-07-15', 2, 7, 'TSS', '2025-07-04 08:00', '2025-07-07 04:55', 518.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7086', 1, '2025-08-01', 1, 7, 'BOD', '2025-07-25 09:30', '2025-07-26 11:43', 1319.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7086', 1, '2025-08-01', 1, 7, 'TSS', '2025-07-25 09:30', '2025-07-27 11:15', 638.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7087', 1, '2025-08-13', 3, 7, 'BOD', '2025-08-07 07:15', '2025-08-08 04:19', 1818.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7087', 1, '2025-08-13', 3, 7, 'TSS', '2025-08-07 07:15', '2025-08-08 14:16', 492.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7088', 1, '2025-09-06', 2, 7, 'BOD', '2025-08-26 08:00', '2025-08-27 05:29', 1233.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7088', 1, '2025-09-06', 2, 7, 'TSS', '2025-08-26 08:00', '2025-08-27 13:19', 592.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7089', 1, '2025-09-12', 3, 7, 'BOD', '2025-09-04 08:30', '2025-09-05 14:17', 1756.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7089', 1, '2025-09-12', 3, 7, 'TSS', '2025-09-04 08:30', '2025-09-07 00:55', 447.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7090', 1, '2025-09-30', 1, 7, 'BOD', '2025-09-20 07:15', '2025-09-21 06:13', 1736.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7090', 1, '2025-09-30', 1, 7, 'TSS', '2025-09-20 07:15', '2025-09-23 01:33', 445.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7091', 1, '2025-10-23', 1, 7, 'BOD', '2025-10-12 09:00', '2025-10-13 00:40', 1766.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7091', 1, '2025-10-23', 1, 7, 'TSS', '2025-10-12 09:00', '2025-10-13 00:37', 404.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7092', 1, '2025-11-03', 2, 7, 'BOD', '2025-10-24 09:15', '2025-10-25 06:47', 1078.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7092', 1, '2025-11-03', 2, 7, 'TSS', '2025-10-24 09:15', '2025-10-26 10:11', 545.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7093', 1, '2025-12-04', 2, 7, 'BOD', '2025-11-24 09:30', '2025-11-24 21:54', 1632.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7093', 1, '2025-12-04', 2, 7, 'TSS', '2025-11-24 09:30', '2025-11-26 17:42', 426.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7094', 1, '2025-12-01', 3, 7, 'BOD', '2025-11-26 08:30', '2025-11-26 22:28', 1724.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7094', 1, '2025-12-01', 3, 7, 'TSS', '2025-11-26 08:30', '2025-11-27 23:17', 595.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7095', 1, '2025-12-22', 3, 7, 'BOD', '2025-12-18 07:30', '2025-12-19 09:35', 1221.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7095', 1, '2025-12-22', 3, 7, 'TSS', '2025-12-18 07:30', '2025-12-18 15:22', 497.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7096', 1, '2025-12-26', 3, 7, 'BOD', '2025-12-21 07:30', '2025-12-22 05:39', 1249.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7096', 1, '2025-12-26', 3, 7, 'TSS', '2025-12-21 07:30', '2025-12-23 13:57', 562.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7121', 1, '2025-01-11', 2, 8, 'BOD', '2025-01-03 07:30', '2025-01-04 08:26', 431.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7121', 1, '2025-01-11', 2, 8, 'TSS', '2025-01-03 07:30', '2025-01-04 06:41', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7122', 1, '2025-02-01', 2, 8, 'BOD', '2025-01-23 08:00', '2025-01-23 20:00', 483.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7122', 1, '2025-02-01', 2, 8, 'TSS', '2025-01-23 08:00', '2025-01-25 03:41', 315.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7123', 1, '2025-02-18', 1, 8, 'BOD', '2025-02-08 08:30', '2025-02-09 10:35', 353.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7123', 1, '2025-02-18', 1, 8, 'TSS', '2025-02-08 08:30', '2025-02-10 20:58', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7124', 1, '2025-02-20', 1, 8, 'BOD', '2025-02-14 07:30', '2025-02-16 14:01', 336.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7124', 1, '2025-02-20', 1, 8, 'TSS', '2025-02-14 07:30', '2025-02-16 23:35', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7125', 1, '2025-03-15', 3, 8, 'BOD', '2025-03-06 07:00', '2025-03-07 11:41', 404.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7125', 1, '2025-03-15', 3, 8, 'TSS', '2025-03-06 07:00', '2025-03-06 18:52', 303.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7126', 1, '2025-03-29', 1, 8, 'BOD', '2025-03-23 07:15', '2025-03-23 19:12', 481.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7126', 1, '2025-03-29', 1, 8, 'TSS', '2025-03-23 07:15', '2025-03-24 12:40', 300.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7127', 1, '2025-04-25', 3, 8, 'BOD', '2025-04-16 09:30', '2025-04-17 02:41', 540.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7127', 1, '2025-04-25', 3, 8, 'TSS', '2025-04-16 09:30', '2025-04-18 06:09', 274.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7128', 1, '2025-04-25', 1, 8, 'BOD', '2025-04-17 09:30', '2025-04-18 10:56', 507.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7128', 1, '2025-04-25', 1, 8, 'TSS', '2025-04-17 09:30', '2025-04-18 10:23', 367.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7129', 1, '2025-05-28', 3, 8, 'BOD', '2025-05-19 07:15', '2025-05-20 11:13', 428.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7129', 1, '2025-05-28', 3, 8, 'TSS', '2025-05-19 07:15', '2025-05-19 14:25', 433.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7130', 1, '2025-06-02', 2, 8, 'BOD', '2025-05-24 09:00', '2025-05-25 00:01', 500.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7130', 1, '2025-06-02', 2, 8, 'TSS', '2025-05-24 09:00', '2025-05-24 20:03', 267.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7131', 1, '2025-06-13', 3, 8, 'BOD', '2025-06-06 09:30', '2025-06-07 02:25', 409.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7131', 1, '2025-06-13', 3, 8, 'TSS', '2025-06-06 09:30', '2025-06-07 11:00', 406.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7132', 1, '2025-07-03', 3, 8, 'BOD', '2025-06-22 09:15', '2025-06-22 16:46', 498.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7132', 1, '2025-07-03', 3, 8, 'TSS', '2025-06-22 09:15', '2025-06-24 07:08', 313.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7133', 1, '2025-07-14', 1, 8, 'BOD', '2025-07-05 08:30', '2025-07-06 13:26', 473.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7133', 1, '2025-07-14', 1, 8, 'TSS', '2025-07-05 08:30', '2025-07-08 06:16', 281.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7134', 1, '2025-07-30', 1, 8, 'BOD', '2025-07-20 09:30', '2025-07-20 19:40', 465.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7134', 1, '2025-07-30', 1, 8, 'TSS', '2025-07-20 09:30', '2025-07-23 06:09', 303.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7135', 1, '2025-08-19', 2, 8, 'BOD', '2025-08-10 09:30', '2025-08-11 07:28', 392.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7135', 1, '2025-08-19', 2, 8, 'TSS', '2025-08-10 09:30', '2025-08-12 12:11', 286.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7136', 1, '2025-08-28', 2, 8, 'BOD', '2025-08-19 09:00', '2025-08-19 14:56', 401.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7136', 1, '2025-08-28', 2, 8, 'TSS', '2025-08-19 09:00', '2025-08-19 16:00', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7137', 1, '2025-09-30', 1, 8, 'BOD', '2025-09-18 07:00', '2025-09-18 20:09', 469.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7137', 1, '2025-09-30', 1, 8, 'TSS', '2025-09-18 07:00', '2025-09-20 18:52', 410.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7138', 1, '2025-10-03', 2, 8, 'BOD', '2025-09-22 08:30', '2025-09-23 09:32', 540.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7138', 1, '2025-10-03', 2, 8, 'TSS', '2025-09-22 08:30', '2025-09-25 07:28', 412.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7139', 1, '2025-10-16', 3, 8, 'BOD', '2025-10-04 09:30', '2025-10-05 02:09', 470.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7139', 1, '2025-10-16', 3, 8, 'TSS', '2025-10-04 09:30', '2025-10-06 06:34', 368.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7140', 1, '2025-11-04', 1, 8, 'BOD', '2025-10-25 07:00', '2025-10-25 13:56', 483.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7140', 1, '2025-11-04', 1, 8, 'TSS', '2025-10-25 07:00', '2025-10-26 23:07', 329.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7141', 1, '2025-11-29', 2, 8, 'BOD', '2025-11-18 07:15', '2025-11-19 05:33', 372.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7141', 1, '2025-11-29', 2, 8, 'TSS', '2025-11-18 07:15', '2025-11-20 21:46', 369.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7142', 1, '2025-12-08', 3, 8, 'BOD', '2025-11-26 07:00', '2025-11-27 08:34', 378.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7142', 1, '2025-12-08', 3, 8, 'TSS', '2025-11-26 07:00', '2025-11-28 07:41', 307.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7143', 1, '2025-12-23', 1, 8, 'BOD', '2025-12-12 08:30', '2025-12-12 19:15', 382.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7143', 1, '2025-12-23', 1, 8, 'TSS', '2025-12-12 08:30', '2025-12-13 15:35', 390.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7144', 1, '2026-01-03', 3, 8, 'BOD', '2025-12-23 08:15', '2025-12-23 14:57', 374.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7144', 1, '2026-01-03', 3, 8, 'TSS', '2025-12-23 08:15', '2025-12-25 12:38', 300.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24264', 1, '2025-01-26', 3, 9, 'BOD', '2025-01-21 08:00', '2025-01-22 04:29', 408.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24264', 1, '2025-01-26', 3, 9, 'TSS', '2025-01-21 08:00', '2025-01-22 04:32', 232.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24265', 1, '2025-03-01', 3, 9, 'BOD', '2025-02-22 07:00', '2025-02-22 12:18', 330.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24265', 1, '2025-03-01', 3, 9, 'TSS', '2025-02-22 07:00', '2025-02-24 04:41', 237.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24266', 1, '2025-03-15', 3, 9, 'BOD', '2025-03-03 09:30', '2025-03-04 03:26', 432.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24266', 1, '2025-03-15', 3, 9, 'TSS', '2025-03-03 09:30', '2025-03-05 08:17', 369.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24267', 1, '2025-04-18', 3, 9, 'BOD', '2025-04-10 07:15', '2025-04-10 18:31', 387.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24267', 1, '2025-04-18', 3, 9, 'TSS', '2025-04-10 07:15', '2025-04-11 05:44', 388.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24268', 1, '2025-05-24', 1, 9, 'BOD', '2025-05-15 07:00', '2025-05-16 07:39', 378.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24268', 1, '2025-05-24', 1, 9, 'TSS', '2025-05-15 07:00', '2025-05-16 13:02', 331.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24269', 1, '2025-06-26', 3, 9, 'BOD', '2025-06-20 09:15', '2025-06-21 04:13', 401.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24269', 1, '2025-06-26', 3, 9, 'TSS', '2025-06-20 09:15', '2025-06-20 18:40', 355.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24270', 1, '2025-08-05', 1, 9, 'BOD', '2025-07-26 09:15', '2025-07-26 19:48', 372.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24270', 1, '2025-08-05', 1, 9, 'TSS', '2025-07-26 09:15', '2025-07-28 17:31', 300.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24271', 1, '2025-08-31', 1, 9, 'BOD', '2025-08-25 07:30', '2025-08-26 00:27', 443.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24271', 1, '2025-08-31', 1, 9, 'TSS', '2025-08-25 07:30', '2025-08-27 06:25', 275.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24272', 1, '2025-09-25', 2, 9, 'BOD', '2025-09-17 09:00', '2025-09-17 19:27', 371.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24272', 1, '2025-09-25', 2, 9, 'TSS', '2025-09-17 09:00', '2025-09-17 21:22', 278.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24273', 1, '2025-10-26', 3, 9, 'BOD', '2025-10-16 09:00', '2025-10-17 04:50', 355.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24273', 1, '2025-10-26', 3, 9, 'TSS', '2025-10-16 09:00', '2025-10-18 03:12', 338.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24274', 1, '2025-11-19', 1, 9, 'BOD', '2025-11-08 09:00', '2025-11-09 00:39', 342.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24274', 1, '2025-11-19', 1, 9, 'TSS', '2025-11-08 09:00', '2025-11-10 03:38', 335.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24275', 1, '2025-12-16', 2, 9, 'BOD', '2025-12-08 08:15', '2025-12-08 21:23', 342.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24275', 1, '2025-12-16', 2, 9, 'TSS', '2025-12-08 08:15', '2025-12-10 09:52', 343.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7169', 1, '2025-01-24', 2, 10, 'BOD', '2025-01-12 07:00', '2025-01-13 00:27', 861.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7169', 1, '2025-01-24', 2, 10, 'TSS', '2025-01-12 07:00', '2025-01-15 06:57', 335.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7170', 1, '2025-02-01', 3, 10, 'BOD', '2025-01-25 07:30', '2025-01-26 13:05', 871.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7170', 1, '2025-02-01', 3, 10, 'TSS', '2025-01-25 07:30', '2025-01-25 15:10', 388.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7171', 1, '2025-02-25', 3, 10, 'BOD', '2025-02-19 08:30', '2025-02-19 14:42', 599.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7171', 1, '2025-02-25', 3, 10, 'TSS', '2025-02-19 08:30', '2025-02-21 02:54', 513.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7172', 1, '2025-03-05', 1, 10, 'BOD', '2025-02-23 09:15', '2025-02-24 03:29', 820.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7172', 1, '2025-03-05', 1, 10, 'TSS', '2025-02-23 09:15', '2025-02-26 08:36', 428.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7173', 1, '2025-03-12', 3, 10, 'BOD', '2025-03-05 07:30', '2025-03-05 15:09', 622.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7173', 1, '2025-03-12', 3, 10, 'TSS', '2025-03-05 07:30', '2025-03-07 02:09', 391.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7174', 1, '2025-03-19', 1, 10, 'BOD', '2025-03-08 07:00', '2025-03-09 08:20', 627.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7174', 1, '2025-03-19', 1, 10, 'TSS', '2025-03-08 07:00', '2025-03-08 17:01', 483.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7175', 1, '2025-04-15', 1, 10, 'BOD', '2025-04-09 09:30', '2025-04-09 20:21', 637.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7175', 1, '2025-04-15', 1, 10, 'TSS', '2025-04-09 09:30', '2025-04-09 19:55', 327.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7176', 1, '2025-05-05', 1, 10, 'BOD', '2025-04-24 08:30', '2025-04-24 16:32', 914.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7176', 1, '2025-05-05', 1, 10, 'TSS', '2025-04-24 08:30', '2025-04-26 17:29', 524.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7177', 1, '2025-05-18', 2, 10, 'BOD', '2025-05-12 07:00', '2025-05-12 13:58', 737.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7177', 1, '2025-05-18', 2, 10, 'TSS', '2025-05-12 07:00', '2025-05-14 22:44', 522.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7178', 1, '2025-05-31', 2, 10, 'BOD', '2025-05-23 09:00', '2025-05-23 16:35', 807.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7178', 1, '2025-05-31', 2, 10, 'TSS', '2025-05-23 09:00', '2025-05-26 04:41', 341.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7179', 1, '2025-06-09', 1, 10, 'BOD', '2025-06-06 09:30', '2025-06-06 16:42', 753.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7179', 1, '2025-06-09', 1, 10, 'TSS', '2025-06-06 09:30', '2025-06-06 15:38', 542.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7180', 1, '2025-06-13', 1, 10, 'BOD', '2025-06-08 07:15', '2025-06-08 23:02', 734.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7180', 1, '2025-06-13', 1, 10, 'TSS', '2025-06-08 07:15', '2025-06-08 19:50', 491.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7181', 1, '2025-07-15', 1, 10, 'BOD', '2025-07-06 07:15', '2025-07-07 03:17', 966.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7181', 1, '2025-07-15', 1, 10, 'TSS', '2025-07-06 07:15', '2025-07-07 15:30', 408.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7182', 1, '2025-08-05', 2, 10, 'BOD', '2025-07-26 09:15', '2025-07-27 03:58', 641.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7182', 1, '2025-08-05', 2, 10, 'TSS', '2025-07-26 09:15', '2025-07-29 08:52', 454.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7183', 1, '2025-08-07', 2, 10, 'BOD', '2025-08-03 08:15', '2025-08-04 01:18', 825.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7183', 1, '2025-08-07', 2, 10, 'TSS', '2025-08-03 08:15', '2025-08-04 10:58', 419.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7184', 1, '2025-08-13', 3, 10, 'BOD', '2025-08-10 08:00', '2025-08-10 12:01', 811.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7184', 1, '2025-08-13', 3, 10, 'TSS', '2025-08-10 08:00', '2025-08-10 23:21', 421.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7185', 1, '2025-09-13', 1, 10, 'BOD', '2025-09-04 09:00', '2025-09-05 08:06', 654.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7185', 1, '2025-09-13', 1, 10, 'TSS', '2025-09-04 09:00', '2025-09-06 02:08', 364.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7186', 1, '2025-10-05', 2, 10, 'BOD', '2025-09-24 08:30', '2025-09-24 13:20', 596.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7186', 1, '2025-10-05', 2, 10, 'TSS', '2025-09-24 08:30', '2025-09-26 20:15', 350.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7187', 1, '2025-10-24', 1, 10, 'BOD', '2025-10-13 07:15', '2025-10-14 05:27', 767.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7187', 1, '2025-10-24', 1, 10, 'TSS', '2025-10-13 07:15', '2025-10-14 08:46', 444.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7188', 1, '2025-10-25', 2, 10, 'BOD', '2025-10-14 08:15', '2025-10-15 07:12', 936.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7188', 1, '2025-10-25', 2, 10, 'TSS', '2025-10-14 08:15', '2025-10-15 18:35', 397.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7189', 1, '2025-11-15', 2, 10, 'BOD', '2025-11-06 09:30', '2025-11-07 13:43', 928.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7189', 1, '2025-11-15', 2, 10, 'TSS', '2025-11-06 09:30', '2025-11-06 20:34', 334.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7190', 1, '2025-11-28', 1, 10, 'BOD', '2025-11-24 08:30', '2025-11-25 10:26', 595.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7190', 1, '2025-11-28', 1, 10, 'TSS', '2025-11-24 08:30', '2025-11-25 09:01', 443.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7191', 1, '2025-12-13', 3, 10, 'BOD', '2025-12-03 08:00', '2025-12-04 09:59', 657.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7191', 1, '2025-12-13', 3, 10, 'TSS', '2025-12-03 08:00', '2025-12-04 03:24', 388.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7192', 1, '2025-12-15', 3, 10, 'BOD', '2025-12-12 07:00', '2025-12-12 22:28', 627.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7192', 1, '2025-12-15', 3, 10, 'TSS', '2025-12-12 07:00', '2025-12-12 22:03', 502.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24300', 1, '2025-01-18', 2, 11, 'BOD', '2025-01-06 09:15', '2025-01-06 18:43', 1940.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24300', 1, '2025-01-18', 2, 11, 'TSS', '2025-01-06 09:15', '2025-01-08 06:08', 1053.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24301', 1, '2025-02-01', 2, 11, 'BOD', '2025-01-26 08:30', '2025-01-27 13:35', 1319.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24301', 1, '2025-02-01', 2, 11, 'TSS', '2025-01-26 08:30', '2025-01-27 00:54', 1249.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24302', 1, '2025-02-18', 3, 11, 'BOD', '2025-02-07 07:00', '2025-02-07 17:09', 1737.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24302', 1, '2025-02-18', 3, 11, 'TSS', '2025-02-07 07:00', '2025-02-09 00:09', 939.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24303', 1, '2025-02-19', 2, 11, 'BOD', '2025-02-10 08:30', '2025-02-11 00:53', 1937.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24303', 1, '2025-02-19', 2, 11, 'TSS', '2025-02-10 08:30', '2025-02-12 14:54', 861.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24304', 1, '2025-03-18', 1, 11, 'BOD', '2025-03-10 07:30', '2025-03-11 11:04', 1239.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24304', 1, '2025-03-18', 1, 11, 'TSS', '2025-03-10 07:30', '2025-03-12 15:24', 1047.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24305', 1, '2025-03-29', 3, 11, 'BOD', '2025-03-20 07:15', '2025-03-21 07:09', 1736.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24305', 1, '2025-03-29', 3, 11, 'TSS', '2025-03-20 07:15', '2025-03-22 08:49', 1005.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24306', 1, '2025-04-20', 1, 11, 'BOD', '2025-04-15 08:15', '2025-04-16 06:45', 1674.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24306', 1, '2025-04-20', 1, 11, 'TSS', '2025-04-15 08:15', '2025-04-17 01:23', 1332.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24307', 1, '2025-05-03', 1, 11, 'BOD', '2025-04-21 07:15', '2025-04-21 19:40', 1680.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24307', 1, '2025-05-03', 1, 11, 'TSS', '2025-04-21 07:15', '2025-04-23 23:56', 995.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24308', 1, '2025-05-18', 2, 11, 'BOD', '2025-05-12 09:15', '2025-05-13 06:38', 1528.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24308', 1, '2025-05-18', 2, 11, 'TSS', '2025-05-12 09:15', '2025-05-15 04:56', 990.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24309', 1, '2025-05-30', 2, 11, 'BOD', '2025-05-19 08:30', '2025-05-19 13:21', 1880.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24309', 1, '2025-05-30', 2, 11, 'TSS', '2025-05-19 08:30', '2025-05-20 19:19', 1391.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24310', 1, '2025-06-15', 1, 11, 'BOD', '2025-06-04 07:30', '2025-06-05 06:59', 1860.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24310', 1, '2025-06-15', 1, 11, 'TSS', '2025-06-04 07:30', '2025-06-06 09:46', 1078.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24311', 1, '2025-06-17', 2, 11, 'BOD', '2025-06-10 09:30', '2025-06-11 01:04', 1877.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24311', 1, '2025-06-17', 2, 11, 'TSS', '2025-06-10 09:30', '2025-06-12 11:14', 1175.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24312', 1, '2025-07-18', 3, 11, 'BOD', '2025-07-08 08:15', '2025-07-09 03:28', 1523.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24312', 1, '2025-07-18', 3, 11, 'TSS', '2025-07-08 08:15', '2025-07-09 07:07', 1180.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24313', 1, '2025-08-01', 2, 11, 'BOD', '2025-07-25 08:00', '2025-07-25 15:26', 1828.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24313', 1, '2025-08-01', 2, 11, 'TSS', '2025-07-25 08:00', '2025-07-26 00:09', 1241.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24314', 1, '2025-08-26', 3, 11, 'BOD', '2025-08-21 09:30', '2025-08-22 08:45', 1381.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24314', 1, '2025-08-26', 3, 11, 'TSS', '2025-08-21 09:30', '2025-08-23 10:04', 1120.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24315', 1, '2025-08-31', 2, 11, 'BOD', '2025-08-26 08:30', '2025-08-26 20:00', 1404.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24315', 1, '2025-08-31', 2, 11, 'TSS', '2025-08-26 08:30', '2025-08-27 07:57', 933.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24316', 1, '2025-09-28', 2, 11, 'BOD', '2025-09-16 07:30', '2025-09-16 13:38', 1822.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24316', 1, '2025-09-28', 2, 11, 'TSS', '2025-09-16 07:30', '2025-09-18 14:09', 1276.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24317', 1, '2025-09-30', 1, 11, 'BOD', '2025-09-20 08:00', '2025-09-20 14:16', 1702.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24317', 1, '2025-09-30', 1, 11, 'TSS', '2025-09-20 08:00', '2025-09-21 05:26', 1046.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24318', 1, '2025-10-16', 3, 11, 'BOD', '2025-10-07 07:00', '2025-10-08 11:37', 1418.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24318', 1, '2025-10-16', 3, 11, 'TSS', '2025-10-07 07:00', '2025-10-07 16:42', 1244.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24319', 1, '2025-10-17', 3, 11, 'BOD', '2025-10-13 09:15', '2025-10-13 18:57', 1608.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24319', 1, '2025-10-17', 3, 11, 'TSS', '2025-10-13 09:15', '2025-10-14 11:17', 1272.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24320', 1, '2025-11-23', 1, 11, 'BOD', '2025-11-14 09:00', '2025-11-15 12:26', 1770.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24320', 1, '2025-11-23', 1, 11, 'TSS', '2025-11-14 09:00', '2025-11-15 23:22', 981.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24321', 1, '2025-11-22', 2, 11, 'BOD', '2025-11-18 07:00', '2025-11-19 08:57', 1639.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24321', 1, '2025-11-22', 2, 11, 'TSS', '2025-11-18 07:00', '2025-11-19 18:31', 1103.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24322', 1, '2025-12-09', 1, 11, 'BOD', '2025-12-03 07:15', '2025-12-03 11:57', 1773.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24322', 1, '2025-12-09', 1, 11, 'TSS', '2025-12-03 07:15', '2025-12-05 17:18', 1119.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24323', 1, '2025-12-13', 3, 11, 'BOD', '2025-12-09 07:30', '2025-12-10 04:40', 1846.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24323', 1, '2025-12-13', 3, 11, 'TSS', '2025-12-09 07:30', '2025-12-10 04:21', 838.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7217', 1, '2025-01-16', 2, 12, 'BOD', '2025-01-06 07:30', '2025-01-06 19:42', 797.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7217', 1, '2025-01-16', 2, 12, 'TSS', '2025-01-06 07:30', '2025-01-08 05:14', 582.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7218', 1, '2025-02-01', 2, 12, 'BOD', '2025-01-19 08:30', '2025-01-19 18:13', 666.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7218', 1, '2025-02-01', 2, 12, 'TSS', '2025-01-19 08:30', '2025-01-22 02:13', 556.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7219', 1, '2025-02-27', 1, 12, 'BOD', '2025-02-17 09:00', '2025-02-17 23:51', 919.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7219', 1, '2025-02-27', 1, 12, 'TSS', '2025-02-17 09:00', '2025-02-19 05:12', 370.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7220', 1, '2025-02-27', 3, 12, 'BOD', '2025-02-19 07:30', '2025-02-19 13:44', 705.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7220', 1, '2025-02-27', 3, 12, 'TSS', '2025-02-19 07:30', '2025-02-19 20:54', 554.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7221', 1, '2025-03-15', 1, 12, 'BOD', '2025-03-10 09:30', '2025-03-10 19:08', 871.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7221', 1, '2025-03-15', 1, 12, 'TSS', '2025-03-10 09:30', '2025-03-11 21:44', 403.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7222', 1, '2025-03-23', 2, 12, 'BOD', '2025-03-17 08:30', '2025-03-17 20:29', 837.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7222', 1, '2025-03-23', 2, 12, 'TSS', '2025-03-17 08:30', '2025-03-19 00:54', 580.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7223', 1, '2025-04-11', 1, 12, 'BOD', '2025-04-03 08:00', '2025-04-03 12:27', 995.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7223', 1, '2025-04-11', 1, 12, 'TSS', '2025-04-03 08:00', '2025-04-04 05:36', 523.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7224', 1, '2025-05-05', 3, 12, 'BOD', '2025-04-24 09:15', '2025-04-25 03:24', 739.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7224', 1, '2025-05-05', 3, 12, 'TSS', '2025-04-24 09:15', '2025-04-27 05:24', 509.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7225', 1, '2025-05-18', 3, 12, 'BOD', '2025-05-12 08:30', '2025-05-12 20:50', 873.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7225', 1, '2025-05-18', 3, 12, 'TSS', '2025-05-12 08:30', '2025-05-13 07:50', 407.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7226', 1, '2025-05-19', 3, 12, 'BOD', '2025-05-14 08:00', '2025-05-14 16:51', 1097.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7226', 1, '2025-05-19', 3, 12, 'TSS', '2025-05-14 08:00', '2025-05-15 12:07', 477.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7227', 1, '2025-06-09', 3, 12, 'BOD', '2025-06-03 08:30', '2025-06-03 19:38', 817.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7227', 1, '2025-06-09', 3, 12, 'TSS', '2025-06-03 08:30', '2025-06-05 02:59', 621.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7228', 1, '2025-06-16', 3, 12, 'BOD', '2025-06-10 08:00', '2025-06-10 14:09', 890.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7228', 1, '2025-06-16', 3, 12, 'TSS', '2025-06-10 08:00', '2025-06-11 06:45', 583.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24007', 2, '2025-04-18', 1, 1, 'BOD', '2024-04-04 08:00', '2024-04-04 15:27', 2081.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24017', 2, '2025-04-18', 1, 1, 'BOD', '2024-09-11 09:00', '2024-09-11 18:23', 2640.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7007', 2, '2025-04-18', 1, 3, 'BOD', '2024-04-03 08:15', '2024-04-04 08:02', 3851.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7017', 2, '2025-04-18', 1, 3, 'BOD', '2024-09-03 09:30', '2024-09-03 18:31', 3784.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24139', 2, '2025-04-25', 1, 4, 'BOD', '2025-03-11 08:00', '2025-03-11 16:48', 1047.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7173', 2, '2025-04-25', 1, 10, 'BOD', '2025-03-05 07:30', '2025-03-05 15:09', 497.6, @qa);

-- Revisions of two 2024 statements after the amended reports
SET TIMESTAMP = 1746439200;  -- 2025-05-05 10:00
CALL sp_generate_statement(1, 2024, 1, 'Lab issued amended BOD report', @st_1_2024);
SET TIMESTAMP = 1746525600;  -- 2025-05-06 10:00
CALL sp_change_statement_status(@st_1_2024, 'IN_REVIEW', 1);
SET TIMESTAMP = 1746784800;  -- 2025-05-09 10:00
CALL sp_change_statement_status(@st_1_2024, 'APPROVED', 4);
SET TIMESTAMP = 1747044000;  -- 2025-05-12 10:00
CALL sp_change_statement_status(@st_1_2024, 'ISSUED', 1);
SET TIMESTAMP = 1746439200;  -- 2025-05-05 10:00
CALL sp_generate_statement(3, 2024, 3, 'Lab issued amended BOD report', @st_3_2024);
SET TIMESTAMP = 1746525600;  -- 2025-05-06 10:00
CALL sp_change_statement_status(@st_3_2024, 'IN_REVIEW', 3);
SET TIMESTAMP = 1746784800;  -- 2025-05-09 10:00
CALL sp_change_statement_status(@st_3_2024, 'APPROVED', 5);
SET TIMESTAMP = 1747044000;  -- 2025-05-12 10:00
CALL sp_change_statement_status(@st_3_2024, 'ISSUED', 3);

-- 2025 statements, Jan-Mar 2026
SET TIMESTAMP = 1768903200;  -- 2026-01-20 10:00
CALL sp_generate_statement(1, 2025, 3, NULL, @st_1_2025);
SET TIMESTAMP = 1769335200;  -- 2026-01-25 10:00
CALL sp_change_statement_status(@st_1_2025, 'IN_REVIEW', 3);
SET TIMESTAMP = 1769767200;  -- 2026-01-30 10:00
CALL sp_change_statement_status(@st_1_2025, 'APPROVED', 4);
SET TIMESTAMP = 1770026400;  -- 2026-02-02 10:00
CALL sp_change_statement_status(@st_1_2025, 'ISSUED', 3);
SET TIMESTAMP = 1768989600;  -- 2026-01-21 10:00
CALL sp_generate_statement(2, 2025, 1, NULL, @st_2_2025);
SET TIMESTAMP = 1769421600;  -- 2026-01-26 10:00
CALL sp_change_statement_status(@st_2_2025, 'IN_REVIEW', 1);
SET TIMESTAMP = 1769853600;  -- 2026-01-31 10:00
CALL sp_change_statement_status(@st_2_2025, 'APPROVED', 5);
SET TIMESTAMP = 1772272800;  -- 2026-02-28 10:00
CALL sp_change_statement_status(@st_2_2025, 'ISSUED', 1);
SET TIMESTAMP = 1769076000;  -- 2026-01-22 10:00
CALL sp_generate_statement(3, 2025, 2, NULL, @st_3_2025);
SET TIMESTAMP = 1769508000;  -- 2026-01-27 10:00
CALL sp_change_statement_status(@st_3_2025, 'IN_REVIEW', 2);
SET TIMESTAMP = 1769940000;  -- 2026-02-01 10:00
CALL sp_change_statement_status(@st_3_2025, 'APPROVED', 4);
SET TIMESTAMP = 1770199200;  -- 2026-02-04 10:00
CALL sp_change_statement_status(@st_3_2025, 'ISSUED', 2);
SET TIMESTAMP = 1769162400;  -- 2026-01-23 10:00
CALL sp_generate_statement(4, 2025, 3, NULL, @st_4_2025);
SET TIMESTAMP = 1769594400;  -- 2026-01-28 10:00
CALL sp_change_statement_status(@st_4_2025, 'IN_REVIEW', 3);
SET TIMESTAMP = 1770026400;  -- 2026-02-02 10:00
CALL sp_change_statement_status(@st_4_2025, 'APPROVED', 5);
SET TIMESTAMP = 1770285600;  -- 2026-02-05 10:00
CALL sp_change_statement_status(@st_4_2025, 'ISSUED', 3);
-- facility 5 (Barrio Plant): November 2025 flow is missing, so no statement can be built (BR-12)
SET TIMESTAMP = 1769335200;  -- 2026-01-25 10:00
CALL sp_generate_statement(6, 2025, 2, NULL, @st_6_2025);
SET TIMESTAMP = 1769767200;  -- 2026-01-30 10:00
CALL sp_change_statement_status(@st_6_2025, 'IN_REVIEW', 2);
SET TIMESTAMP = 1770199200;  -- 2026-02-04 10:00
CALL sp_change_statement_status(@st_6_2025, 'APPROVED', 5);
SET TIMESTAMP = 1770458400;  -- 2026-02-07 10:00
CALL sp_change_statement_status(@st_6_2025, 'ISSUED', 2);
SET TIMESTAMP = 1769421600;  -- 2026-01-26 10:00
CALL sp_generate_statement(7, 2025, 3, NULL, @st_7_2025);
SET TIMESTAMP = 1769853600;  -- 2026-01-31 10:00
CALL sp_change_statement_status(@st_7_2025, 'IN_REVIEW', 3);
SET TIMESTAMP = 1770285600;  -- 2026-02-05 10:00
CALL sp_change_statement_status(@st_7_2025, 'APPROVED', 4);
SET TIMESTAMP = 1770544800;  -- 2026-02-08 10:00
CALL sp_change_statement_status(@st_7_2025, 'ISSUED', 3);
SET TIMESTAMP = 1769508000;  -- 2026-01-27 10:00
CALL sp_generate_statement(8, 2025, 1, NULL, @st_8_2025);
SET TIMESTAMP = 1769940000;  -- 2026-02-01 10:00
CALL sp_change_statement_status(@st_8_2025, 'IN_REVIEW', 1);
SET TIMESTAMP = 1770372000;  -- 2026-02-06 10:00
CALL sp_change_statement_status(@st_8_2025, 'APPROVED', 5);
SET TIMESTAMP = 1772791200;  -- 2026-03-06 10:00
CALL sp_change_statement_status(@st_8_2025, 'ISSUED', 1);
-- facility 9 (Oceanside Laundry): built, but too few samples to submit for review (BR-17)
SET TIMESTAMP = 1769594400;  -- 2026-01-28 10:00
CALL sp_generate_statement(9, 2025, 2, NULL, @st_9_2025);
SET TIMESTAMP = 1769680800;  -- 2026-01-29 10:00
CALL sp_generate_statement(10, 2025, 3, NULL, @st_10_2025);
SET TIMESTAMP = 1770112800;  -- 2026-02-03 10:00
CALL sp_change_statement_status(@st_10_2025, 'IN_REVIEW', 3);
SET TIMESTAMP = 1770544800;  -- 2026-02-08 10:00
CALL sp_change_statement_status(@st_10_2025, 'APPROVED', 5);
SET TIMESTAMP = 1770804000;  -- 2026-02-11 10:00
CALL sp_change_statement_status(@st_10_2025, 'ISSUED', 3);
-- facility 11 (Chula Vista Plant): submitted, still waiting for engineer review
SET TIMESTAMP = 1769767200;  -- 2026-01-30 10:00
CALL sp_generate_statement(11, 2025, 1, NULL, @st_11_2025);
SET TIMESTAMP = 1770199200;  -- 2026-02-04 10:00
CALL sp_change_statement_status(@st_11_2025, 'IN_REVIEW', 1);

-- Facility 12 (San Marcos Kitchen) closed in mid-2025
UPDATE facility SET status = 'INACTIVE' WHERE facility_id = 12;
SET TIMESTAMP = DEFAULT;
SET @app_employee_id = NULL;

-- =====================================================================
-- Data consistency checks (each value should be 0)
-- =====================================================================
SELECT 'results analyzed before collection'      AS check_name, COUNT(*) AS problems FROM lab_result WHERE analyzed_at < collected_at
UNION ALL
SELECT 'results received before analysis',  COUNT(*) FROM lab_result WHERE received_date < DATE(analyzed_at)
UNION ALL
SELECT 'deduct greater than supply',        COUNT(*) FROM monthly_flow WHERE deduct_hcf > supply_hcf
UNION ALL
SELECT 'results after permit expiry',       COUNT(*) FROM lab_result r JOIN facility f USING (facility_id) WHERE DATE(r.collected_at) > f.permit_expires
UNION ALL
SELECT 'accepted results from lapsed lab',  COUNT(*) FROM lab_result r JOIN lab l USING (lab_id) WHERE r.qa_status = 'ACCEPTED' AND DATE(r.analyzed_at) > l.cert_expires
UNION ALL
SELECT 'statement total <> sum of lines',   COUNT(*) FROM statement s WHERE s.total_amount <> (SELECT COALESCE(SUM(line_amount), 0) FROM statement_line l WHERE l.statement_id = s.statement_id)
UNION ALL
SELECT 'approved by the preparer',          COUNT(*) FROM statement WHERE approved_by = prepared_by
UNION ALL
SELECT 'more than one issued per year',     COUNT(*) FROM (SELECT facility_id, statement_year FROM statement WHERE status = 'ISSUED' GROUP BY 1, 2 HAVING COUNT(*) > 1) x;

-- Row counts
SELECT 'lab_result' AS table_name, COUNT(*) AS row_count FROM lab_result
UNION ALL SELECT 'monthly_flow', COUNT(*) FROM monthly_flow
UNION ALL SELECT 'statement', COUNT(*) FROM statement
UNION ALL SELECT 'statement_line', COUNT(*) FROM statement_line
UNION ALL SELECT 'statement_status_history', COUNT(*) FROM statement_status_history;
