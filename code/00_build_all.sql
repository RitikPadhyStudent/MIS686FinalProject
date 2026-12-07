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
  (1, '2024-04-01', 2263.76, 293.98, 1),
  (1, '2024-05-01', 2543.59, 345.22, 1),
  (1, '2024-06-01', 2623.45, 283.00, 3),
  (1, '2024-07-01', 2981.10, 323.05, 1),
  (1, '2024-08-01', 3043.07, 317.11, 1),
  (1, '2024-09-01', 2506.07, 329.65, 1),
  (1, '2024-10-01', 2400.65, 306.18, 3),
  (1, '2024-11-01', 2191.85, 265.96, 2),
  (1, '2024-12-01', 2250.84, 233.74, 1),
  (1, '2025-01-01', 2136.38, 255.45, 2),
  (1, '2025-02-01', 2178.55, 235.05, 2),
  (1, '2025-03-01', 2347.89, 311.70, 1),
  (1, '2025-04-01', 2475.11, 276.74, 1),
  (1, '2025-05-01', 2446.20, 330.56, 3),
  (1, '2025-06-01', 2831.45, 353.38, 3),
  (1, '2025-07-01', 2874.68, 387.56, 1),
  (1, '2025-08-01', 2887.40, 301.42, 3),
  (1, '2025-09-01', 2633.43, 290.23, 2),
  (1, '2025-10-01', 2478.01, 265.56, 2),
  (1, '2025-11-01', 2328.79, 269.23, 2),
  (1, '2025-12-01', 2241.73, 252.11, 2),
  (2, '2024-01-01', 396.90, 0.00, 2),
  (2, '2024-02-01', 390.27, 0.00, 2),
  (2, '2024-03-01', 420.46, 0.00, 1),
  (2, '2024-04-01', 439.45, 0.00, 1),
  (2, '2024-05-01', 455.15, 0.00, 2),
  (2, '2024-06-01', 524.78, 0.00, 2),
  (2, '2024-07-01', 553.86, 0.00, 1),
  (2, '2024-08-01', 537.10, 0.00, 2),
  (2, '2024-09-01', 498.10, 0.00, 3),
  (2, '2024-10-01', 478.87, 0.00, 2),
  (2, '2024-11-01', 441.94, 0.00, 3),
  (2, '2024-12-01', 402.30, 0.00, 3),
  (2, '2025-01-01', 391.78, 0.00, 3),
  (2, '2025-02-01', 415.33, 0.00, 2),
  (2, '2025-03-01', 423.51, 0.00, 1),
  (2, '2025-04-01', 499.02, 0.00, 2),
  (2, '2025-05-01', 448.35, 0.00, 3),
  (2, '2025-06-01', 503.07, 0.00, 2),
  (2, '2025-07-01', 545.90, 0.00, 2),
  (2, '2025-08-01', 581.65, 0.00, 1),
  (2, '2025-09-01', 529.12, 0.00, 3),
  (2, '2025-10-01', 485.63, 0.00, 3),
  (2, '2025-11-01', 457.08, 0.00, 3),
  (2, '2025-12-01', 445.85, 0.00, 3),
  (3, '2024-01-01', 2642.24, 386.31, 3),
  (3, '2024-02-01', 2552.56, 373.78, 3),
  (3, '2024-03-01', 2895.25, 427.35, 1),
  (3, '2024-04-01', 3093.89, 489.84, 2),
  (3, '2024-05-01', 3038.52, 522.53, 2),
  (3, '2024-06-01', 3329.05, 534.68, 1),
  (3, '2024-07-01', 3807.35, 626.89, 1),
  (3, '2024-08-01', 3602.31, 514.44, 2),
  (3, '2024-09-01', 3615.93, 585.81, 1),
  (3, '2024-10-01', 3006.73, 484.02, 2),
  (3, '2024-11-01', 3153.22, 528.94, 1),
  (3, '2024-12-01', 3022.33, 494.82, 1),
  (3, '2025-01-01', 2954.49, 470.32, 3),
  (3, '2025-02-01', 3001.04, 495.36, 1),
  (3, '2025-03-01', 3205.51, 506.46, 1),
  (3, '2025-04-01', 3147.23, 468.55, 3),
  (3, '2025-05-01', 3235.91, 547.62, 1),
  (3, '2025-06-01', 3335.59, 434.81, 1),
  (3, '2025-07-01', 3699.45, 596.47, 1),
  (3, '2025-08-01', 3790.72, 525.59, 1),
  (3, '2025-09-01', 3335.04, 475.85, 2),
  (3, '2025-10-01', 3402.89, 496.43, 1),
  (3, '2025-11-01', 2815.28, 478.44, 1),
  (3, '2025-12-01', 3108.10, 456.33, 3),
  (4, '2024-01-01', 4652.16, 403.04, 2),
  (4, '2024-02-01', 4811.39, 353.21, 1),
  (4, '2024-03-01', 5089.49, 415.71, 2),
  (4, '2024-04-01', 5508.04, 437.76, 3),
  (4, '2024-05-01', 5785.25, 485.42, 1),
  (4, '2024-06-01', 5373.38, 389.91, 2),
  (4, '2024-07-01', 6423.50, 577.67, 3),
  (4, '2024-08-01', 6164.60, 537.38, 3),
  (4, '2024-09-01', 6162.17, 534.51, 2),
  (4, '2024-10-01', 4922.10, 341.41, 3),
  (4, '2024-11-01', 4899.20, 429.27, 2),
  (4, '2024-12-01', 4647.50, 422.26, 1),
  (4, '2025-01-01', 4450.57, 391.01, 1),
  (4, '2025-02-01', 4414.46, 366.62, 3),
  (4, '2025-03-01', 4739.26, 363.60, 3),
  (4, '2025-04-01', 5245.94, 447.75, 1),
  (4, '2025-05-01', 5244.55, 421.20, 3),
  (4, '2025-06-01', 6069.06, 545.43, 2),
  (4, '2025-07-01', 6324.44, 569.76, 1),
  (4, '2025-08-01', 6933.32, 497.86, 1),
  (4, '2025-09-01', 6131.25, 539.69, 2),
  (4, '2025-10-01', 5490.02, 452.64, 3),
  (4, '2025-11-01', 5022.68, 397.15, 3),
  (4, '2025-12-01', 5115.80, 399.55, 3),
  (5, '2024-01-01', 1354.40, 0.00, 1),
  (5, '2024-02-01', 1505.47, 0.00, 3),
  (5, '2024-03-01', 1627.82, 0.00, 3),
  (5, '2024-04-01', 1663.78, 0.00, 2),
  (5, '2024-05-01', 1759.35, 0.00, 2),
  (5, '2024-06-01', 1813.69, 0.00, 3),
  (5, '2024-07-01', 1950.87, 0.00, 3),
  (5, '2024-08-01', 1917.70, 0.00, 3),
  (5, '2024-09-01', 1730.86, 0.00, 2),
  (5, '2024-10-01', 1600.02, 0.00, 2),
  (5, '2024-11-01', 1532.43, 0.00, 2),
  (5, '2024-12-01', 1487.85, 0.00, 1),
  (5, '2025-01-01', 1552.38, 0.00, 2),
  (5, '2025-02-01', 1384.69, 0.00, 1),
  (5, '2025-03-01', 1592.97, 0.00, 3),
  (5, '2025-04-01', 1558.56, 0.00, 1),
  (5, '2025-05-01', 1717.92, 0.00, 3),
  (5, '2025-06-01', 1769.09, 0.00, 1),
  (5, '2025-07-01', 2088.90, 0.00, 3),
  (5, '2025-08-01', 2053.64, 0.00, 3),
  (5, '2025-09-01', 1736.17, 0.00, 2),
  (5, '2025-10-01', 1632.37, 0.00, 1),
  (5, '2025-12-01', 1458.60, 0.00, 2),
  (6, '2024-01-01', 3515.63, 326.12, 1),
  (6, '2024-02-01', 3555.68, 370.21, 2),
  (6, '2024-03-01', 3820.24, 434.22, 3),
  (6, '2024-04-01', 4162.82, 388.34, 2),
  (6, '2024-05-01', 4624.33, 410.47, 2),
  (6, '2024-06-01', 4786.85, 479.95, 3),
  (6, '2024-07-01', 5198.54, 466.59, 2),
  (6, '2024-08-01', 4543.27, 448.21, 2),
  (6, '2024-09-01', 4535.18, 478.48, 2),
  (6, '2024-10-01', 3961.78, 406.71, 2),
  (6, '2024-11-01', 4027.07, 393.39, 1),
  (6, '2024-12-01', 3658.61, 377.01, 1),
  (6, '2025-01-01', 4031.84, 363.70, 1),
  (6, '2025-02-01', 3885.04, 330.69, 1),
  (6, '2025-03-01', 4249.50, 400.40, 1),
  (6, '2025-04-01', 4394.25, 475.85, 2),
  (6, '2025-05-01', 4472.71, 491.26, 3),
  (6, '2025-06-01', 4428.91, 480.04, 3),
  (6, '2025-07-01', 4754.23, 422.45, 3),
  (6, '2025-08-01', 5264.82, 527.15, 1),
  (6, '2025-09-01', 4928.63, 559.16, 1),
  (6, '2025-10-01', 4401.32, 374.35, 2),
  (6, '2025-11-01', 3834.33, 429.95, 3),
  (6, '2025-12-01', 4081.31, 353.65, 2),
  (7, '2024-01-01', 2123.91, 113.73, 2),
  (7, '2024-02-01', 1931.11, 99.52, 2),
  (7, '2024-03-01', 1978.26, 93.16, 3),
  (7, '2024-04-01', 2339.06, 113.73, 2),
  (7, '2024-05-01', 2294.00, 130.28, 3),
  (7, '2024-06-01', 2592.72, 118.36, 3),
  (7, '2024-07-01', 2420.39, 136.36, 3),
  (7, '2024-08-01', 2804.84, 146.97, 2),
  (7, '2024-09-01', 2528.32, 111.77, 1),
  (7, '2024-10-01', 2369.54, 119.88, 1),
  (7, '2024-11-01', 1943.85, 108.52, 3),
  (7, '2024-12-01', 1901.97, 97.55, 2),
  (7, '2025-01-01', 2077.62, 102.29, 3),
  (7, '2025-02-01', 2128.13, 113.47, 2),
  (7, '2025-03-01', 2031.26, 103.40, 2),
  (7, '2025-04-01', 2194.57, 126.17, 3),
  (7, '2025-05-01', 2235.90, 117.26, 2),
  (7, '2025-06-01', 2451.24, 112.71, 1),
  (7, '2025-07-01', 2714.39, 130.51, 2),
  (7, '2025-08-01', 2676.61, 131.53, 2),
  (7, '2025-09-01', 2529.58, 134.73, 1),
  (7, '2025-10-01', 2190.84, 98.49, 3),
  (7, '2025-11-01', 2155.15, 99.47, 1),
  (7, '2025-12-01', 1952.17, 89.24, 1),
  (8, '2024-01-01', 3019.10, 0.00, 1),
  (8, '2024-02-01', 3000.06, 0.00, 3),
  (8, '2024-03-01', 3448.22, 0.00, 2),
  (8, '2024-04-01', 3671.17, 0.00, 1),
  (8, '2024-05-01', 3698.86, 0.00, 2),
  (8, '2024-06-01', 3921.93, 0.00, 2),
  (8, '2024-07-01', 4230.24, 0.00, 3),
  (8, '2024-08-01', 4097.17, 0.00, 3),
  (8, '2024-09-01', 4227.55, 0.00, 1),
  (8, '2024-10-01', 3856.54, 0.00, 2),
  (8, '2024-11-01', 3169.36, 0.00, 1),
  (8, '2024-12-01', 3436.82, 0.00, 2),
  (8, '2025-01-01', 3534.24, 0.00, 1),
  (8, '2025-02-01', 3167.20, 0.00, 2),
  (8, '2025-03-01', 3390.96, 0.00, 2),
  (8, '2025-04-01', 3681.58, 0.00, 1),
  (8, '2025-05-01', 3799.64, 0.00, 1),
  (8, '2025-06-01', 4475.68, 0.00, 3),
  (8, '2025-07-01', 4359.35, 0.00, 1),
  (8, '2025-08-01', 4175.01, 0.00, 2),
  (8, '2025-09-01', 4281.04, 0.00, 3),
  (8, '2025-10-01', 3561.04, 0.00, 1),
  (8, '2025-11-01', 3659.57, 0.00, 3),
  (8, '2025-12-01', 3430.58, 0.00, 3),
  (9, '2024-01-01', 2807.48, 0.00, 1),
  (9, '2024-02-01', 2595.08, 0.00, 1),
  (9, '2024-03-01', 2858.37, 0.00, 3),
  (9, '2024-04-01', 2764.89, 0.00, 1),
  (9, '2024-05-01', 3030.34, 0.00, 3),
  (9, '2024-06-01', 3127.37, 0.00, 2),
  (9, '2024-07-01', 3504.50, 0.00, 3),
  (9, '2024-08-01', 3428.24, 0.00, 1),
  (9, '2024-09-01', 3384.12, 0.00, 3),
  (9, '2024-10-01', 2934.85, 0.00, 3),
  (9, '2024-11-01', 2808.82, 0.00, 1),
  (9, '2024-12-01', 2456.74, 0.00, 2),
  (9, '2025-01-01', 2593.81, 0.00, 2),
  (9, '2025-02-01', 2741.33, 0.00, 1),
  (9, '2025-03-01', 2827.66, 0.00, 2),
  (9, '2025-04-01', 3098.59, 0.00, 3),
  (9, '2025-05-01', 3054.61, 0.00, 1),
  (9, '2025-06-01', 3295.00, 0.00, 1),
  (9, '2025-07-01', 3690.55, 0.00, 3),
  (9, '2025-08-01', 3834.77, 0.00, 3),
  (9, '2025-09-01', 3447.51, 0.00, 3),
  (9, '2025-10-01', 3191.80, 0.00, 3),
  (9, '2025-11-01', 2663.27, 0.00, 3),
  (9, '2025-12-01', 2893.78, 0.00, 3),
  (10, '2024-01-01', 657.23, 0.00, 1),
  (10, '2024-02-01', 660.78, 0.00, 1),
  (10, '2024-03-01', 638.62, 0.00, 2),
  (10, '2024-04-01', 679.65, 0.00, 1),
  (10, '2024-05-01', 772.71, 0.00, 2),
  (10, '2024-06-01', 804.19, 0.00, 2),
  (10, '2024-07-01', 852.26, 0.00, 2),
  (10, '2024-08-01', 898.82, 0.00, 1),
  (10, '2024-09-01', 734.44, 0.00, 3),
  (10, '2024-10-01', 706.41, 0.00, 2),
  (10, '2024-11-01', 691.43, 0.00, 3),
  (10, '2024-12-01', 634.67, 0.00, 3),
  (10, '2025-01-01', 700.78, 0.00, 2),
  (10, '2025-02-01', 638.47, 0.00, 3),
  (10, '2025-03-01', 675.12, 0.00, 2),
  (10, '2025-04-01', 774.92, 0.00, 3),
  (10, '2025-05-01', 808.93, 0.00, 3),
  (10, '2025-06-01', 836.30, 0.00, 3),
  (10, '2025-07-01', 832.26, 0.00, 3),
  (10, '2025-08-01', 877.45, 0.00, 3),
  (10, '2025-09-01', 750.52, 0.00, 1),
  (10, '2025-10-01', 701.97, 0.00, 3),
  (10, '2025-11-01', 659.53, 0.00, 1),
  (10, '2025-12-01', 709.90, 0.00, 3),
  (11, '2024-01-01', 2795.47, 174.75, 3),
  (11, '2024-02-01', 3049.83, 187.76, 1),
  (11, '2024-03-01', 3041.83, 191.82, 3),
  (11, '2024-04-01', 3376.41, 181.85, 2),
  (11, '2024-05-01', 3263.51, 182.00, 3),
  (11, '2024-06-01', 3640.08, 205.96, 2),
  (11, '2024-07-01', 3841.79, 208.53, 3),
  (11, '2024-08-01', 3940.36, 250.79, 3),
  (11, '2024-09-01', 3779.20, 214.85, 1),
  (11, '2024-10-01', 3216.37, 168.78, 2),
  (11, '2024-11-01', 2949.20, 155.43, 3),
  (11, '2024-12-01', 2903.37, 193.99, 1),
  (11, '2025-01-01', 3039.09, 170.94, 1),
  (11, '2025-02-01', 2942.14, 174.99, 2),
  (11, '2025-03-01', 3225.65, 217.49, 3),
  (11, '2025-04-01', 3478.09, 197.07, 1),
  (11, '2025-05-01', 3431.62, 232.09, 1),
  (11, '2025-06-01', 3840.78, 257.93, 1),
  (11, '2025-07-01', 4000.00, 213.19, 1),
  (11, '2025-08-01', 4045.57, 238.19, 1),
  (11, '2025-09-01', 3792.28, 250.53, 1),
  (11, '2025-10-01', 3623.59, 218.15, 3),
  (11, '2025-11-01', 3361.38, 206.94, 1),
  (11, '2025-12-01', 3160.68, 186.39, 3),
  (12, '2024-01-01', 1099.89, 0.00, 1),
  (12, '2024-02-01', 1124.38, 0.00, 1),
  (12, '2024-03-01', 1133.57, 0.00, 2),
  (12, '2024-04-01', 1116.65, 0.00, 3),
  (12, '2024-05-01', 1192.30, 0.00, 2),
  (12, '2024-06-01', 1412.35, 0.00, 1),
  (12, '2024-07-01', 1315.48, 0.00, 1),
  (12, '2024-08-01', 1532.51, 0.00, 2),
  (12, '2024-09-01', 1259.35, 0.00, 2),
  (12, '2024-10-01', 1226.32, 0.00, 1),
  (12, '2024-11-01', 1083.25, 0.00, 2),
  (12, '2024-12-01', 1136.84, 0.00, 1),
  (12, '2025-01-01', 1143.17, 0.00, 2),
  (12, '2025-02-01', 1091.42, 0.00, 1),
  (12, '2025-03-01', 1104.68, 0.00, 2),
  (12, '2025-04-01', 1169.57, 0.00, 1),
  (12, '2025-05-01', 1236.08, 0.00, 3),
  (12, '2025-06-01', 1480.92, 0.00, 3);

-- 2024 lab results (QA status decided by sp_add_lab_result)
SET TIMESTAMP = 1736931600;  -- 2025-01-15 09:00
CALL sp_add_lab_result(1, 'CEL-24001', 1, '2024-01-11', 3, 1, 'BOD', '2024-01-05 08:15', '2024-01-06 12:25', 2036.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24001', 1, '2024-01-11', 3, 1, 'TSS', '2024-01-05 08:15', '2024-01-07 09:37', 659.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24002', 1, '2024-01-28', 1, 1, 'BOD', '2024-01-24 09:30', '2024-01-24 16:10', 1891.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24002', 1, '2024-01-28', 1, 1, 'TSS', '2024-01-24 09:30', '2024-01-24 17:09', 681.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24003', 1, '2024-02-12', 1, 1, 'BOD', '2024-02-08 08:15', '2024-02-09 12:53', 2148.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24003', 1, '2024-02-12', 1, 1, 'TSS', '2024-02-08 08:15', '2024-02-10 09:13', 505.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24004', 1, '2024-02-20', 1, 1, 'BOD', '2024-02-15 08:30', '2024-02-15 21:25', 1608.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24004', 1, '2024-02-20', 1, 1, 'TSS', '2024-02-15 08:30', '2024-02-16 10:56', 677.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24005', 1, '2024-03-19', 3, 1, 'BOD', '2024-03-11 08:30', '2024-03-12 09:48', 1591.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24005', 1, '2024-03-19', 3, 1, 'TSS', '2024-03-11 08:30', '2024-03-13 02:11', 508.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24006', 1, '2024-03-22', 3, 1, 'BOD', '2024-03-16 07:30', '2024-03-17 08:37', 1956.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24006', 1, '2024-03-22', 3, 1, 'TSS', '2024-03-16 07:30', '2024-03-18 13:13', 495.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24007', 1, '2024-04-08', 2, 1, 'BOD', '2024-04-04 07:00', '2024-04-05 06:36', 1735.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24007', 1, '2024-04-08', 2, 1, 'TSS', '2024-04-04 07:00', '2024-04-06 08:39', 530.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24008', 1, '2024-04-24', 2, 1, 'BOD', '2024-04-20 07:00', '2024-04-21 00:40', 1949.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24008', 1, '2024-04-24', 2, 1, 'TSS', '2024-04-20 07:00', '2024-04-22 05:04', 591.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24009', 1, '2024-05-13', 1, 1, 'BOD', '2024-05-06 07:30', '2024-05-06 17:50', 1444.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24009', 1, '2024-05-13', 1, 1, 'TSS', '2024-05-06 07:30', '2024-05-08 20:37', 517.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24010', 1, '2024-05-19', 1, 1, 'BOD', '2024-05-12 09:00', '2024-05-12 16:25', 1880.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24010', 1, '2024-05-19', 1, 1, 'TSS', '2024-05-12 09:00', '2024-05-14 19:12', 527.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24011', 1, '2024-06-18', 1, 1, 'BOD', '2024-06-10 08:00', '2024-06-11 07:25', 2243.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24011', 1, '2024-06-18', 1, 1, 'TSS', '2024-06-10 08:00', '2024-06-13 02:41', 700.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24012', 1, '2024-06-28', 3, 1, 'BOD', '2024-06-23 09:30', '2024-06-25 13:07', 1932.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24012', 1, '2024-06-28', 3, 1, 'TSS', '2024-06-23 09:30', '2024-06-25 03:08', 645.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24013', 1, '2024-07-16', 1, 1, 'BOD', '2024-07-12 09:00', '2024-07-13 09:43', 2093.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24013', 1, '2024-07-16', 1, 1, 'TSS', '2024-07-12 09:00', '2024-07-13 12:58', 590.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24014', 1, '2024-07-16', 3, 1, 'BOD', '2024-07-13 09:00', '2024-07-13 14:59', 1869.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24014', 1, '2024-07-16', 3, 1, 'TSS', '2024-07-13 09:00', '2024-07-14 10:17', 619.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24015', 1, '2024-08-10', 1, 1, 'BOD', '2024-08-07 09:15', '2024-08-08 00:04', 1737.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24015', 1, '2024-08-10', 1, 1, 'TSS', '2024-08-07 09:15', '2024-08-08 02:44', 649.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24016', 1, '2024-09-01', 3, 1, 'BOD', '2024-08-26 07:30', '2024-08-27 12:38', 1836.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24016', 1, '2024-09-01', 3, 1, 'TSS', '2024-08-26 07:30', '2024-08-28 23:45', 540.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24017', 1, '2024-09-24', 1, 1, 'BOD', '2024-09-18 08:00', '2024-09-19 12:23', 1691.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24017', 1, '2024-09-24', 1, 1, 'TSS', '2024-09-18 08:00', '2024-09-18 18:22', 703.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24018', 1, '2024-10-05', 3, 1, 'BOD', '2024-09-26 07:30', '2024-09-26 15:28', 1605.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24018', 1, '2024-10-05', 3, 1, 'TSS', '2024-09-26 07:30', '2024-09-29 02:35', 797.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24019', 1, '2024-10-08', 1, 1, 'BOD', '2024-10-04 07:15', '2024-10-05 06:26', 1977.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24019', 1, '2024-10-08', 1, 1, 'TSS', '2024-10-04 07:15', '2024-10-06 19:47', 749.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24020', 1, '2024-10-18', 2, 1, 'BOD', '2024-10-11 07:30', '2024-10-12 07:32', 2292.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24020', 1, '2024-10-18', 2, 1, 'TSS', '2024-10-11 07:30', '2024-10-14 06:18', 525.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24021', 1, '2024-11-11', 2, 1, 'BOD', '2024-11-07 09:30', '2024-11-08 12:44', 2217.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24021', 1, '2024-11-11', 2, 1, 'TSS', '2024-11-07 09:30', '2024-11-09 04:47', 562.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24022', 1, '2024-11-26', 1, 1, 'BOD', '2024-11-20 07:30', '2024-11-21 08:54', 1777.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24022', 1, '2024-11-26', 1, 1, 'TSS', '2024-11-20 07:30', '2024-11-21 06:01', 601.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24023', 1, '2024-12-19', 2, 1, 'BOD', '2024-12-15 09:30', '2024-12-15 18:22', 1899.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24023', 1, '2024-12-19', 2, 1, 'TSS', '2024-12-15 09:30', '2024-12-17 12:15', 573.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24024', 1, '2024-12-29', 2, 1, 'BOD', '2024-12-23 07:30', '2024-12-23 21:08', 1748.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24024', 1, '2024-12-29', 2, 1, 'TSS', '2024-12-23 07:30', '2024-12-25 18:52', 660.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24049', 1, '2024-01-17', 3, 2, 'BOD', '2024-01-09 08:30', '2024-01-09 20:56', 561.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24049', 1, '2024-01-17', 3, 2, 'TSS', '2024-01-09 08:30', '2024-01-11 00:24', 412.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24050', 1, '2024-01-26', 3, 2, 'BOD', '2024-01-21 08:30', '2024-01-22 03:06', 619.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24050', 1, '2024-01-26', 3, 2, 'TSS', '2024-01-21 08:30', '2024-01-23 20:41', 367.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24051', 1, '2024-02-12', 3, 2, 'BOD', '2024-02-07 08:15', '2024-02-08 10:17', 596.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24051', 1, '2024-02-12', 3, 2, 'TSS', '2024-02-07 08:15', '2024-02-09 21:09', 372.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24052', 1, '2024-03-01', 1, 2, 'BOD', '2024-02-23 08:15', '2024-02-24 05:04', 727.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24052', 1, '2024-03-01', 1, 2, 'TSS', '2024-02-23 08:15', '2024-02-24 15:44', 412.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24053', 1, '2024-03-18', 3, 2, 'BOD', '2024-03-11 09:00', '2024-03-12 11:29', 831.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24053', 1, '2024-03-18', 3, 2, 'TSS', '2024-03-11 09:00', '2024-03-14 08:41', 404.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24054', 1, '2024-03-20', 2, 2, 'BOD', '2024-03-15 08:30', '2024-03-16 10:52', 638.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24054', 1, '2024-03-20', 2, 2, 'TSS', '2024-03-15 08:30', '2024-03-18 06:22', 442.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24055', 1, '2024-04-15', 2, 2, 'BOD', '2024-04-12 07:15', '2024-04-13 06:41', 610.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24055', 1, '2024-04-15', 2, 2, 'TSS', '2024-04-12 07:15', '2024-04-13 23:34', 344.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24056', 1, '2024-04-29', 1, 2, 'BOD', '2024-04-26 07:30', '2024-04-27 05:05', 573.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24056', 1, '2024-04-29', 1, 2, 'TSS', '2024-04-26 07:30', '2024-04-26 19:58', 392.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24057', 1, '2024-05-29', 3, 2, 'BOD', '2024-05-22 08:00', '2024-05-23 01:32', 739.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24057', 1, '2024-05-29', 3, 2, 'TSS', '2024-05-22 08:00', '2024-05-23 09:03', 388.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24058', 1, '2024-05-31', 3, 2, 'BOD', '2024-05-25 08:00', '2024-05-25 14:09', 781.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24058', 1, '2024-05-31', 3, 2, 'TSS', '2024-05-25 08:00', '2024-05-26 05:12', 388.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24059', 1, '2024-06-12', 3, 2, 'BOD', '2024-06-03 08:00', '2024-06-03 20:27', 537.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24059', 1, '2024-06-12', 3, 2, 'TSS', '2024-06-03 08:00', '2024-06-06 03:44', 393.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24060', 1, '2024-06-30', 3, 2, 'BOD', '2024-06-26 07:30', '2024-06-27 13:18', 842.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24060', 1, '2024-06-30', 3, 2, 'TSS', '2024-06-26 07:30', '2024-06-28 12:46', 380.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24061', 1, '2024-07-17', 3, 2, 'BOD', '2024-07-10 09:30', '2024-07-10 20:36', 836.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24061', 1, '2024-07-17', 3, 2, 'TSS', '2024-07-10 09:30', '2024-07-12 07:23', 447.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24062', 1, '2024-07-22', 3, 2, 'BOD', '2024-07-15 08:15', '2024-07-15 13:08', 568.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24062', 1, '2024-07-22', 3, 2, 'TSS', '2024-07-15 08:15', '2024-07-17 08:26', 307.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24063', 1, '2024-08-11', 3, 2, 'BOD', '2024-08-04 07:15', '2024-08-04 13:19', 601.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24063', 1, '2024-08-11', 3, 2, 'TSS', '2024-08-04 07:15', '2024-08-07 05:56', 296.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24064', 1, '2024-08-29', 3, 2, 'BOD', '2024-08-23 07:30', '2024-08-24 12:07', 726.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24064', 1, '2024-08-29', 3, 2, 'TSS', '2024-08-23 07:30', '2024-08-24 12:03', 375.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24065', 1, '2024-09-12', 3, 2, 'BOD', '2024-09-07 09:15', '2024-09-08 02:52', 675.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24065', 1, '2024-09-12', 3, 2, 'TSS', '2024-09-07 09:15', '2024-09-10 02:43', 330.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24066', 1, '2024-09-18', 1, 2, 'BOD', '2024-09-12 08:30', '2024-09-12 23:13', 845.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24066', 1, '2024-09-18', 1, 2, 'TSS', '2024-09-12 08:30', '2024-09-13 14:46', 352.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24067', 1, '2024-10-23', 3, 2, 'BOD', '2024-10-16 07:15', '2024-10-16 14:11', 719.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24067', 1, '2024-10-23', 3, 2, 'TSS', '2024-10-16 07:15', '2024-10-18 19:18', 302.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24068', 1, '2024-10-24', 3, 2, 'BOD', '2024-10-20 07:30', '2024-10-22 10:53', 624.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24068', 1, '2024-10-24', 3, 2, 'TSS', '2024-10-20 07:30', '2024-10-20 13:34', 407.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24069', 1, '2024-11-13', 2, 2, 'BOD', '2024-11-08 08:30', '2024-11-09 06:40', 807.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24069', 1, '2024-11-13', 2, 2, 'TSS', '2024-11-08 08:30', '2024-11-11 02:32', 361.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24070', 1, '2024-11-30', 2, 2, 'BOD', '2024-11-22 09:30', '2024-11-23 10:45', 764.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24070', 1, '2024-11-30', 2, 2, 'TSS', '2024-11-22 09:30', '2024-11-25 00:27', 294.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24071', 1, '2024-12-15', 2, 2, 'BOD', '2024-12-11 07:15', '2024-12-12 02:32', 558.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24071', 1, '2024-12-15', 2, 2, 'TSS', '2024-12-11 07:15', '2024-12-13 19:53', 402.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24072', 1, '2024-12-22', 1, 2, 'BOD', '2024-12-16 09:30', '2024-12-17 06:28', 667.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24072', 1, '2024-12-22', 1, 2, 'TSS', '2024-12-16 09:30', '2024-12-18 12:15', 429.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7001', 1, '2024-01-26', 2, 3, 'BOD', '2024-01-12 07:30', '2024-01-12 22:18', 1868.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7001', 1, '2024-01-26', 2, 3, 'TSS', '2024-01-12 07:30', '2024-01-13 02:49', 803.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7002', 1, '2024-01-22', 3, 3, 'BOD', '2024-01-14 07:30', '2024-01-15 13:06', 2600.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7002', 1, '2024-01-22', 3, 3, 'TSS', '2024-01-14 07:30', '2024-01-16 20:16', 750.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7003', 1, '2024-02-22', 2, 3, 'BOD', '2024-02-07 08:15', '2024-02-07 12:21', 2809.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7003', 1, '2024-02-22', 2, 3, 'TSS', '2024-02-07 08:15', '2024-02-08 11:44', 821.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7004', 1, '2024-03-04', 2, 3, 'BOD', '2024-02-25 07:15', '2024-02-25 17:38', 2108.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7004', 1, '2024-03-04', 2, 3, 'TSS', '2024-02-25 07:15', '2024-02-27 00:16', 868.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7005', 1, '2024-03-12', 3, 3, 'BOD', '2024-03-03 08:30', '2024-03-03 20:27', 2425.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7005', 1, '2024-03-12', 3, 3, 'TSS', '2024-03-03 08:30', '2024-03-05 15:05', 869.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7006', 1, '2024-03-21', 2, 3, 'BOD', '2024-03-08 08:00', '2024-03-09 02:08', 2659.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7006', 1, '2024-03-21', 2, 3, 'TSS', '2024-03-08 08:00', '2024-03-08 15:53', 898.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7007', 1, '2024-04-14', 2, 3, 'BOD', '2024-04-08 08:00', '2024-04-09 13:29', 2275.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7007', 1, '2024-04-14', 2, 3, 'TSS', '2024-04-08 08:00', '2024-04-09 19:22', 607.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7008', 1, '2024-04-28', 2, 3, 'BOD', '2024-04-17 08:30', '2024-04-17 20:00', 2366.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7008', 1, '2024-04-28', 2, 3, 'TSS', '2024-04-17 08:30', '2024-04-19 20:36', 758.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7009', 1, '2024-05-28', 3, 3, 'BOD', '2024-05-12 07:00', '2024-05-13 02:25', 2770.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7009', 1, '2024-05-28', 3, 3, 'TSS', '2024-05-12 07:00', '2024-05-14 18:39', 976.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7010', 1, '2024-06-02', 1, 3, 'BOD', '2024-05-25 09:15', '2024-05-27 20:40', 2789.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7010', 1, '2024-06-02', 1, 3, 'TSS', '2024-05-25 09:15', '2024-05-27 11:31', 686.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7011', 1, '2024-06-17', 1, 3, 'BOD', '2024-06-07 07:15', '2024-06-08 05:19', 2883.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7011', 1, '2024-06-17', 1, 3, 'TSS', '2024-06-07 07:15', '2024-06-07 19:35', 841.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7012', 1, '2024-06-27', 3, 3, 'BOD', '2024-06-10 09:00', '2024-06-10 13:45', 2263.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7012', 1, '2024-06-27', 3, 3, 'TSS', '2024-06-10 09:00', '2024-06-13 04:09', 681.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7013', 1, '2024-07-25', 1, 3, 'BOD', '2024-07-13 08:15', '2024-07-14 14:05', 2866.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7013', 1, '2024-07-25', 1, 3, 'TSS', '2024-07-13 08:15', '2024-07-14 12:48', 624.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7014', 1, '2024-08-01', 1, 3, 'BOD', '2024-07-22 07:30', '2024-07-23 01:48', 2450.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7014', 1, '2024-08-01', 1, 3, 'TSS', '2024-07-22 07:30', '2024-07-22 16:47', 753.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7015', 1, '2024-08-18', 3, 3, 'BOD', '2024-08-11 08:30', '2024-08-12 06:25', 2888.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7015', 1, '2024-08-18', 3, 3, 'TSS', '2024-08-11 08:30', '2024-08-14 00:25', 967.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7016', 1, '2024-08-31', 2, 3, 'BOD', '2024-08-15 07:00', '2024-08-16 10:54', 2523.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7016', 1, '2024-08-31', 2, 3, 'TSS', '2024-08-15 07:00', '2024-08-15 19:56', 884.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7017', 1, '2024-09-23', 3, 3, 'BOD', '2024-09-09 09:15', '2024-09-10 01:34', 2192.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7017', 1, '2024-09-23', 3, 3, 'TSS', '2024-09-09 09:15', '2024-09-10 09:10', 973.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7018', 1, '2024-09-20', 3, 3, 'BOD', '2024-09-10 08:00', '2024-09-11 09:23', 1755.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7018', 1, '2024-09-20', 3, 3, 'TSS', '2024-09-10 08:00', '2024-09-12 01:55', 1004.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7019', 1, '2024-10-19', 3, 3, 'BOD', '2024-10-11 09:00', '2024-10-11 19:46', 1973.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7019', 1, '2024-10-19', 3, 3, 'TSS', '2024-10-11 09:00', '2024-10-12 07:42', 643.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7020', 1, '2024-10-19', 3, 3, 'BOD', '2024-10-14 09:00', '2024-10-14 14:20', 2069.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7020', 1, '2024-10-19', 3, 3, 'TSS', '2024-10-14 09:00', '2024-10-15 20:35', 697.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7021', 1, '2024-11-21', 2, 3, 'BOD', '2024-11-11 07:00', '2024-11-11 20:45', 2373.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7021', 1, '2024-11-21', 2, 3, 'TSS', '2024-11-11 07:00', '2024-11-13 13:06', 759.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7022', 1, '2024-11-19', 3, 3, 'BOD', '2024-11-12 08:30', '2024-11-13 03:41', 2373.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7022', 1, '2024-11-19', 3, 3, 'TSS', '2024-11-12 08:30', '2024-11-13 07:15', 882.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7023', 1, '2024-12-22', 2, 3, 'BOD', '2024-12-06 07:15', '2024-12-07 08:17', 2049.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7023', 1, '2024-12-22', 2, 3, 'TSS', '2024-12-06 07:15', '2024-12-09 02:43', 655.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7024', 1, '2024-12-26', 3, 3, 'BOD', '2024-12-17 07:30', '2024-12-18 10:55', 2347.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7024', 1, '2024-12-26', 3, 3, 'TSS', '2024-12-17 07:30', '2024-12-19 09:39', 755.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24097', 1, '2024-01-29', 2, 4, 'BOD', '2024-01-21 09:15', '2024-01-21 21:44', 1436.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24097', 1, '2024-01-29', 2, 4, 'TSS', '2024-01-21 09:15', '2024-01-23 17:53', 700.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24098', 1, '2024-01-27', 3, 4, 'BOD', '2024-01-22 09:00', '2024-01-23 00:40', 1589.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24098', 1, '2024-01-27', 3, 4, 'TSS', '2024-01-22 09:00', '2024-01-24 04:19', 876.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24099', 1, '2024-01-30', 2, 4, 'BOD', '2024-01-24 08:00', '2024-01-25 12:20', 1167.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24099', 1, '2024-01-30', 2, 4, 'TSS', '2024-01-24 08:00', '2024-01-25 00:44', 1026.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24100', 1, '2024-02-09', 3, 4, 'BOD', '2024-02-04 09:15', '2024-02-04 18:43', 1533.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24100', 1, '2024-02-09', 3, 4, 'TSS', '2024-02-04 09:15', '2024-02-05 09:42', 1066.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24101', 1, '2024-02-17', 1, 4, 'BOD', '2024-02-11 07:15', '2024-02-13 18:01', 1398.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24101', 1, '2024-02-17', 1, 4, 'TSS', '2024-02-11 07:15', '2024-02-11 21:28', 896.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24102', 1, '2024-02-22', 3, 4, 'BOD', '2024-02-15 09:15', '2024-02-16 00:57', 1099.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24102', 1, '2024-02-22', 3, 4, 'TSS', '2024-02-15 09:15', '2024-02-15 23:28', 815.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24103', 1, '2024-03-20', 3, 4, 'BOD', '2024-03-13 07:15', '2024-03-13 16:07', 1064.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24103', 1, '2024-03-20', 3, 4, 'TSS', '2024-03-13 07:15', '2024-03-16 04:32', 749.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24104', 1, '2024-03-18', 2, 4, 'BOD', '2024-03-15 07:30', '2024-03-16 07:20', 1110.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24104', 1, '2024-03-18', 2, 4, 'TSS', '2024-03-15 07:30', '2024-03-16 02:59', 760.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24105', 1, '2024-03-21', 2, 4, 'BOD', '2024-03-18 09:15', '2024-03-19 07:53', 1308.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24105', 1, '2024-03-21', 2, 4, 'TSS', '2024-03-18 09:15', '2024-03-19 13:49', 891.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24106', 1, '2024-04-15', 1, 4, 'BOD', '2024-04-08 09:30', '2024-04-09 09:51', 988.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24106', 1, '2024-04-15', 1, 4, 'TSS', '2024-04-08 09:30', '2024-04-10 12:59', 776.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24107', 1, '2024-04-12', 1, 4, 'BOD', '2024-04-09 07:30', '2024-04-10 05:28', 1516.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24107', 1, '2024-04-12', 1, 4, 'TSS', '2024-04-09 07:30', '2024-04-10 19:11', 813.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24108', 1, '2024-04-16', 2, 4, 'BOD', '2024-04-10 08:15', '2024-04-11 05:06', 1285.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24108', 1, '2024-04-16', 2, 4, 'TSS', '2024-04-10 08:15', '2024-04-13 01:11', 1062.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24109', 1, '2024-05-12', 1, 4, 'BOD', '2024-05-06 09:00', '2024-05-07 08:27', 1386.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24109', 1, '2024-05-12', 1, 4, 'TSS', '2024-05-06 09:00', '2024-05-09 07:46', 843.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24110', 1, '2024-05-15', 3, 4, 'BOD', '2024-05-07 09:00', '2024-05-08 02:10', 1177.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24110', 1, '2024-05-15', 3, 4, 'TSS', '2024-05-07 09:00', '2024-05-10 07:45', 1126.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24111', 1, '2024-05-28', 1, 4, 'BOD', '2024-05-19 08:00', '2024-05-20 07:39', 1247.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24111', 1, '2024-05-28', 1, 4, 'TSS', '2024-05-19 08:00', '2024-05-22 07:30', 1059.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24112', 1, '2024-06-14', 3, 4, 'BOD', '2024-06-07 08:30', '2024-06-08 14:09', 1231.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24112', 1, '2024-06-14', 3, 4, 'TSS', '2024-06-07 08:30', '2024-06-08 01:43', 702.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24113', 1, '2024-06-11', 2, 4, 'BOD', '2024-06-08 07:30', '2024-06-09 04:07', 1429.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24113', 1, '2024-06-11', 2, 4, 'TSS', '2024-06-08 07:30', '2024-06-09 07:16', 997.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24114', 1, '2024-06-21', 2, 4, 'BOD', '2024-06-14 07:15', '2024-06-14 21:31', 1304.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24114', 1, '2024-06-21', 2, 4, 'TSS', '2024-06-14 07:15', '2024-06-15 02:43', 713.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24115', 1, '2024-07-14', 2, 4, 'BOD', '2024-07-09 07:00', '2024-07-09 16:38', 1587.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24115', 1, '2024-07-14', 2, 4, 'TSS', '2024-07-09 07:00', '2024-07-10 02:20', 1137.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24116', 1, '2024-07-20', 1, 4, 'BOD', '2024-07-17 07:15', '2024-07-18 11:15', 1161.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24116', 1, '2024-07-20', 1, 4, 'TSS', '2024-07-17 07:15', '2024-07-18 18:25', 1150.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24117', 1, '2024-07-24', 2, 4, 'BOD', '2024-07-20 07:00', '2024-07-20 18:35', 1069.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24117', 1, '2024-07-24', 2, 4, 'TSS', '2024-07-20 07:00', '2024-07-21 09:09', 933.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24118', 1, '2024-08-09', 2, 4, 'BOD', '2024-08-06 09:30', '2024-08-07 04:13', 1007.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24118', 1, '2024-08-09', 2, 4, 'TSS', '2024-08-06 09:30', '2024-08-07 10:11', 980.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24119', 1, '2024-08-20', 3, 4, 'BOD', '2024-08-14 07:00', '2024-08-15 08:54', 1469.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24119', 1, '2024-08-20', 3, 4, 'TSS', '2024-08-14 07:00', '2024-08-15 10:14', 756.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24120', 1, '2024-09-01', 3, 4, 'BOD', '2024-08-26 07:30', '2024-08-27 09:57', 1443.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24120', 1, '2024-09-01', 3, 4, 'TSS', '2024-08-26 07:30', '2024-08-28 06:41', 1116.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24121', 1, '2024-09-07', 3, 4, 'BOD', '2024-09-04 09:15', '2024-09-05 00:50', 1295.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24121', 1, '2024-09-07', 3, 4, 'TSS', '2024-09-04 09:15', '2024-09-05 04:47', 712.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24122', 1, '2024-09-14', 2, 4, 'BOD', '2024-09-09 08:30', '2024-09-10 03:25', 1254.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24122', 1, '2024-09-14', 2, 4, 'TSS', '2024-09-09 08:30', '2024-09-11 09:46', 896.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24123', 1, '2024-09-25', 3, 4, 'BOD', '2024-09-22 08:00', '2024-09-23 13:09', 1072.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24123', 1, '2024-09-25', 3, 4, 'TSS', '2024-09-22 08:00', '2024-09-23 13:53', 1017.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24124', 1, '2024-10-23', 1, 4, 'BOD', '2024-10-16 09:15', '2024-10-17 06:08', 1243.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24124', 1, '2024-10-23', 1, 4, 'TSS', '2024-10-16 09:15', '2024-10-17 21:48', 1111.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24125', 1, '2024-10-23', 2, 4, 'BOD', '2024-10-17 08:00', '2024-10-17 16:17', 1349.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24125', 1, '2024-10-23', 2, 4, 'TSS', '2024-10-17 08:00', '2024-10-19 11:03', 809.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24126', 1, '2024-10-30', 1, 4, 'BOD', '2024-10-24 07:15', '2024-10-25 04:09', 1555.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24126', 1, '2024-10-30', 1, 4, 'TSS', '2024-10-24 07:15', '2024-10-24 18:01', 723.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24127', 1, '2024-11-13', 1, 4, 'BOD', '2024-11-06 08:00', '2024-11-07 09:03', 1098.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24127', 1, '2024-11-13', 1, 4, 'TSS', '2024-11-06 08:00', '2024-11-06 23:13', 1094.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24128', 1, '2024-11-15', 3, 4, 'BOD', '2024-11-09 08:30', '2024-11-09 14:09', 1431.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24128', 1, '2024-11-15', 3, 4, 'TSS', '2024-11-09 08:30', '2024-11-10 23:15', 782.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24129', 1, '2024-11-18', 1, 4, 'BOD', '2024-11-10 08:15', '2024-11-10 21:50', 1358.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24129', 1, '2024-11-18', 1, 4, 'TSS', '2024-11-10 08:15', '2024-11-12 14:57', 1115.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24130', 1, '2024-12-14', 3, 4, 'BOD', '2024-12-09 08:15', '2024-12-09 14:12', 1237.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24130', 1, '2024-12-14', 3, 4, 'TSS', '2024-12-09 08:15', '2024-12-12 05:44', 951.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24131', 1, '2024-12-18', 3, 4, 'BOD', '2024-12-13 09:30', '2024-12-13 14:44', 1006.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24131', 1, '2024-12-18', 3, 4, 'TSS', '2024-12-13 09:30', '2024-12-16 01:03', 1102.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24132', 1, '2024-12-27', 3, 4, 'BOD', '2024-12-21 09:00', '2024-12-22 01:04', 1178.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24132', 1, '2024-12-27', 3, 4, 'TSS', '2024-12-21 09:00', '2024-12-22 02:45', 1060.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24169', 1, '2024-01-09', 3, 5, 'BOD', '2024-01-03 07:15', '2024-01-03 23:28', 881.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24169', 1, '2024-01-09', 3, 5, 'TSS', '2024-01-03 07:15', '2024-01-06 05:39', 590.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24170', 1, '2024-01-24', 3, 5, 'BOD', '2024-01-19 09:30', '2024-01-20 11:01', 814.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24170', 1, '2024-01-24', 3, 5, 'TSS', '2024-01-19 09:30', '2024-01-20 20:23', 816.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24171', 1, '2024-02-08', 2, 5, 'BOD', '2024-02-05 09:30', '2024-02-05 19:03', 1091.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24171', 1, '2024-02-08', 2, 5, 'TSS', '2024-02-05 09:30', '2024-02-05 22:26', 587.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24172', 1, '2024-02-18', 3, 5, 'BOD', '2024-02-15 09:30', '2024-02-16 09:59', 1143.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24172', 1, '2024-02-18', 3, 5, 'TSS', '2024-02-15 09:30', '2024-02-16 02:03', 605.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24173', 1, '2024-03-12', 1, 5, 'BOD', '2024-03-05 09:00', '2024-03-05 23:17', 721.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24173', 1, '2024-03-12', 1, 5, 'TSS', '2024-03-05 09:00', '2024-03-07 22:19', 649.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24174', 1, '2024-03-21', 3, 5, 'BOD', '2024-03-16 09:00', '2024-03-17 04:08', 814.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24174', 1, '2024-03-21', 3, 5, 'TSS', '2024-03-16 09:00', '2024-03-18 12:56', 827.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24175', 1, '2024-04-11', 3, 5, 'BOD', '2024-04-08 08:30', '2024-04-08 23:04', 1074.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24175', 1, '2024-04-11', 3, 5, 'TSS', '2024-04-08 08:30', '2024-04-09 20:54', 794.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24176', 1, '2024-05-03', 2, 5, 'BOD', '2024-04-25 08:30', '2024-04-25 19:14', 1076.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24176', 1, '2024-05-03', 2, 5, 'TSS', '2024-04-25 08:30', '2024-04-27 03:19', 571.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24177', 1, '2024-05-20', 1, 5, 'BOD', '2024-05-15 09:00', '2024-05-16 08:02', 961.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24177', 1, '2024-05-20', 1, 5, 'TSS', '2024-05-15 09:00', '2024-05-15 21:33', 854.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24178', 1, '2024-05-29', 3, 5, 'BOD', '2024-05-24 09:00', '2024-05-24 14:42', 924.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24178', 1, '2024-05-29', 3, 5, 'TSS', '2024-05-24 09:00', '2024-05-24 17:36', 747.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24179', 1, '2024-06-19', 3, 5, 'BOD', '2024-06-15 08:00', '2024-06-15 23:21', 1183.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24179', 1, '2024-06-19', 3, 5, 'TSS', '2024-06-15 08:00', '2024-06-16 22:56', 876.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24180', 1, '2024-06-28', 1, 5, 'BOD', '2024-06-23 07:00', '2024-06-24 05:56', 1195.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24180', 1, '2024-06-28', 1, 5, 'TSS', '2024-06-23 07:00', '2024-06-24 12:12', 843.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24181', 1, '2024-07-11', 2, 5, 'BOD', '2024-07-07 09:00', '2024-07-08 06:35', 986.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24181', 1, '2024-07-11', 2, 5, 'TSS', '2024-07-07 09:00', '2024-07-09 21:45', 543.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24182', 1, '2024-07-19', 1, 5, 'BOD', '2024-07-13 09:30', '2024-07-14 07:16', 731.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24182', 1, '2024-07-19', 1, 5, 'TSS', '2024-07-13 09:30', '2024-07-14 17:12', 615.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24183', 1, '2024-08-21', 3, 5, 'BOD', '2024-08-15 08:30', '2024-08-15 21:59', 1173.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24183', 1, '2024-08-21', 3, 5, 'TSS', '2024-08-15 08:30', '2024-08-17 13:38', 784.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24184', 1, '2024-08-30', 3, 5, 'BOD', '2024-08-25 09:00', '2024-08-25 17:54', 1064.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24184', 1, '2024-08-30', 3, 5, 'TSS', '2024-08-25 09:00', '2024-08-25 17:54', 738.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24185', 1, '2024-09-13', 2, 5, 'BOD', '2024-09-09 07:15', '2024-09-09 13:40', 994.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24185', 1, '2024-09-13', 2, 5, 'TSS', '2024-09-09 07:15', '2024-09-09 22:45', 611.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24186', 1, '2024-09-28', 3, 5, 'BOD', '2024-09-25 09:00', '2024-09-26 11:20', 890.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24186', 1, '2024-09-28', 3, 5, 'TSS', '2024-09-25 09:00', '2024-09-26 15:07', 542.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24187', 1, '2024-10-19', 3, 5, 'BOD', '2024-10-16 09:00', '2024-10-17 02:55', 1041.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24187', 1, '2024-10-19', 3, 5, 'TSS', '2024-10-16 09:00', '2024-10-17 22:13', 783.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24188', 1, '2024-11-02', 1, 5, 'BOD', '2024-10-25 09:15', '2024-10-26 09:10', 822.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24188', 1, '2024-11-02', 1, 5, 'TSS', '2024-10-25 09:15', '2024-10-27 15:06', 815.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24189', 1, '2024-11-15', 3, 5, 'BOD', '2024-11-08 09:00', '2024-11-09 00:38', 1046.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24189', 1, '2024-11-15', 3, 5, 'TSS', '2024-11-08 09:00', '2024-11-09 00:48', 599.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24190', 1, '2024-11-26', 2, 5, 'BOD', '2024-11-21 07:15', '2024-11-22 11:21', 870.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24190', 1, '2024-11-26', 2, 5, 'TSS', '2024-11-21 07:15', '2024-11-23 08:31', 860.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24191', 1, '2024-12-15', 2, 5, 'BOD', '2024-12-11 09:30', '2024-12-12 15:01', 857.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24191', 1, '2024-12-15', 2, 5, 'TSS', '2024-12-11 09:30', '2024-12-12 15:19', 540.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24192', 1, '2024-12-27', 3, 5, 'BOD', '2024-12-19 07:15', '2024-12-21 10:44', 932.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24192', 1, '2024-12-27', 3, 5, 'TSS', '2024-12-19 07:15', '2024-12-19 23:03', 619.5, @qa);
CALL sp_add_lab_result(2, 'PA-51001', 1, '2024-01-26', 1, 6, 'BOD', '2024-01-17 09:30', '2024-01-17 14:35', 1625.1, @qa);
CALL sp_add_lab_result(2, 'PA-51001', 1, '2024-01-26', 1, 6, 'TSS', '2024-01-17 09:30', '2024-01-18 05:00', 709.3, @qa);
CALL sp_add_lab_result(2, 'PA-51002', 1, '2024-02-04', 1, 6, 'BOD', '2024-01-23 07:00', '2024-01-24 02:38', 1885.7, @qa);
CALL sp_add_lab_result(2, 'PA-51002', 1, '2024-02-04', 1, 6, 'TSS', '2024-01-23 07:00', '2024-01-24 05:45', 562.1, @qa);
CALL sp_add_lab_result(2, 'PA-51003', 1, '2024-02-07', 1, 6, 'BOD', '2024-01-25 08:00', '2024-01-26 03:19', 1776.3, @qa);
CALL sp_add_lab_result(2, 'PA-51003', 1, '2024-02-07', 1, 6, 'TSS', '2024-01-25 08:00', '2024-01-28 06:02', 656.8, @qa);
CALL sp_add_lab_result(2, 'PA-51004', 1, '2024-02-17', 2, 6, 'BOD', '2024-02-10 07:30', '2024-02-10 23:36', 1802.8, @qa);
CALL sp_add_lab_result(2, 'PA-51004', 1, '2024-02-17', 2, 6, 'TSS', '2024-02-10 07:30', '2024-02-10 22:57', 584.8, @qa);
CALL sp_add_lab_result(2, 'PA-51005', 1, '2024-02-26', 3, 6, 'BOD', '2024-02-14 08:30', '2024-02-15 13:00', 1483.5, @qa);
CALL sp_add_lab_result(2, 'PA-51005', 1, '2024-02-26', 3, 6, 'TSS', '2024-02-14 08:30', '2024-02-16 09:02', 469.4, @qa);
CALL sp_add_lab_result(2, 'PA-51006', 1, '2024-03-02', 1, 6, 'BOD', '2024-02-24 08:00', '2024-02-24 15:44', 1572.2, @qa);
CALL sp_add_lab_result(2, 'PA-51006', 1, '2024-03-02', 1, 6, 'TSS', '2024-02-24 08:00', '2024-02-24 21:34', 537.3, @qa);
CALL sp_add_lab_result(2, 'PA-51007', 1, '2024-03-12', 3, 6, 'BOD', '2024-03-03 08:15', '2024-03-04 01:16', 1809.8, @qa);
CALL sp_add_lab_result(2, 'PA-51007', 1, '2024-03-12', 3, 6, 'TSS', '2024-03-03 08:15', '2024-03-06 02:23', 562.4, @qa);
CALL sp_add_lab_result(2, 'PA-51008', 1, '2024-03-25', 3, 6, 'BOD', '2024-03-19 07:30', '2024-03-20 10:47', 1977.9, @qa);
CALL sp_add_lab_result(2, 'PA-51008', 1, '2024-03-25', 3, 6, 'TSS', '2024-03-19 07:30', '2024-03-19 20:44', 521.2, @qa);
CALL sp_add_lab_result(2, 'PA-51009', 1, '2024-03-31', 1, 6, 'BOD', '2024-03-22 07:15', '2024-03-23 07:56', 1392.5, @qa);
CALL sp_add_lab_result(2, 'PA-51009', 1, '2024-03-31', 1, 6, 'TSS', '2024-03-22 07:15', '2024-03-23 08:51', 505.6, @qa);
CALL sp_add_lab_result(2, 'PA-51010', 1, '2024-04-16', 1, 6, 'BOD', '2024-04-03 07:30', '2024-04-03 23:11', 1347.8, @qa);
CALL sp_add_lab_result(2, 'PA-51010', 1, '2024-04-16', 1, 6, 'TSS', '2024-04-03 07:30', '2024-04-06 06:15', 608.5, @qa);
CALL sp_add_lab_result(2, 'PA-51011', 1, '2024-04-28', 3, 6, 'BOD', '2024-04-22 07:30', '2024-04-22 11:42', 2113.8, @qa);
CALL sp_add_lab_result(2, 'PA-51011', 1, '2024-04-28', 3, 6, 'TSS', '2024-04-22 07:30', '2024-04-22 22:55', 493.9, @qa);
CALL sp_add_lab_result(2, 'PA-51012', 1, '2024-05-05', 2, 6, 'BOD', '2024-04-26 07:15', '2024-04-26 12:59', 1717.9, @qa);
CALL sp_add_lab_result(2, 'PA-51012', 1, '2024-05-05', 2, 6, 'TSS', '2024-04-26 07:15', '2024-04-27 21:04', 489.8, @qa);
CALL sp_add_lab_result(2, 'PA-51013', 1, '2024-05-13', 1, 6, 'BOD', '2024-05-03 09:30', '2024-05-04 06:10', 1933.0, @qa);
CALL sp_add_lab_result(2, 'PA-51013', 1, '2024-05-13', 1, 6, 'TSS', '2024-05-03 09:30', '2024-05-04 22:27', 504.6, @qa);
CALL sp_add_lab_result(2, 'PA-51014', 1, '2024-05-14', 1, 6, 'BOD', '2024-05-04 09:00', '2024-05-04 23:49', 1744.8, @qa);
CALL sp_add_lab_result(2, 'PA-51014', 1, '2024-05-14', 1, 6, 'TSS', '2024-05-04 09:00', '2024-05-05 00:24', 465.4, @qa);
CALL sp_add_lab_result(2, 'PA-51015', 1, '2024-05-23', 2, 6, 'BOD', '2024-05-16 07:30', '2024-05-16 11:50', 1760.2, @qa);
CALL sp_add_lab_result(2, 'PA-51015', 1, '2024-05-23', 2, 6, 'TSS', '2024-05-16 07:30', '2024-05-18 17:11', 751.7, @qa);
CALL sp_add_lab_result(2, 'PA-51016', 1, '2024-06-18', 3, 6, 'BOD', '2024-06-08 07:15', '2024-06-09 13:10', 1497.5, @qa);
CALL sp_add_lab_result(2, 'PA-51016', 1, '2024-06-18', 3, 6, 'TSS', '2024-06-08 07:15', '2024-06-10 04:04', 585.4, @qa);
CALL sp_add_lab_result(2, 'PA-51017', 1, '2024-06-15', 1, 6, 'BOD', '2024-06-09 08:15', '2024-06-09 16:38', 1774.7, @qa);
CALL sp_add_lab_result(2, 'PA-51017', 1, '2024-06-15', 1, 6, 'TSS', '2024-06-09 08:15', '2024-06-10 19:09', 651.3, @qa);
CALL sp_add_lab_result(2, 'PA-51018', 1, '2024-07-01', 1, 6, 'BOD', '2024-06-23 08:30', '2024-06-23 12:52', 1323.8, @qa);
CALL sp_add_lab_result(2, 'PA-51018', 1, '2024-07-01', 1, 6, 'TSS', '2024-06-23 08:30', '2024-06-24 20:09', 695.8, @qa);
CALL sp_add_lab_result(2, 'PA-51019', 1, '2024-07-17', 1, 6, 'BOD', '2024-07-03 09:15', '2024-07-04 04:19', 1921.0, @qa);
CALL sp_add_lab_result(2, 'PA-51019', 1, '2024-07-17', 1, 6, 'TSS', '2024-07-03 09:15', '2024-07-06 02:13', 698.4, @qa);
CALL sp_add_lab_result(2, 'PA-51020', 1, '2024-07-27', 1, 6, 'BOD', '2024-07-17 07:30', '2024-07-18 12:30', 1927.8, @qa);
CALL sp_add_lab_result(2, 'PA-51020', 1, '2024-07-27', 1, 6, 'TSS', '2024-07-17 07:30', '2024-07-19 21:43', 506.7, @qa);
CALL sp_add_lab_result(2, 'PA-51021', 1, '2024-08-03', 1, 6, 'BOD', '2024-07-21 08:00', '2024-07-22 03:09', 1890.1, @qa);
CALL sp_add_lab_result(2, 'PA-51021', 1, '2024-08-03', 1, 6, 'TSS', '2024-07-21 08:00', '2024-07-23 22:33', 495.7, @qa);
CALL sp_add_lab_result(2, 'PA-51022', 1, '2024-08-25', 3, 6, 'BOD', '2024-08-15 09:30', '2024-08-16 00:57', 1382.0, @qa);
CALL sp_add_lab_result(2, 'PA-51022', 1, '2024-08-25', 3, 6, 'TSS', '2024-08-15 09:30', '2024-08-15 23:34', 614.3, @qa);
CALL sp_add_lab_result(2, 'PA-51023', 1, '2024-08-31', 1, 6, 'BOD', '2024-08-21 08:00', '2024-08-21 18:16', 1576.2, @qa);
CALL sp_add_lab_result(2, 'PA-51023', 1, '2024-08-31', 1, 6, 'TSS', '2024-08-21 08:00', '2024-08-23 17:06', 579.8, @qa);
CALL sp_add_lab_result(2, 'PA-51024', 1, '2024-09-02', 3, 6, 'BOD', '2024-08-26 08:15', '2024-08-28 15:34', 1513.6, @qa);
CALL sp_add_lab_result(2, 'PA-51024', 1, '2024-09-02', 3, 6, 'TSS', '2024-08-26 08:15', '2024-08-27 11:58', 502.3, @qa);
CALL sp_add_lab_result(2, 'PA-51025', 1, '2024-09-23', 3, 6, 'BOD', '2024-09-13 07:15', '2024-09-14 02:24', 1400.1, @qa);
CALL sp_add_lab_result(2, 'PA-51025', 1, '2024-09-23', 3, 6, 'TSS', '2024-09-13 07:15', '2024-09-15 22:54', 520.6, @qa);
CALL sp_add_lab_result(2, 'PA-51026', 1, '2024-09-20', 1, 6, 'BOD', '2024-09-15 08:00', '2024-09-15 23:48', 1294.6, @qa);
CALL sp_add_lab_result(2, 'PA-51026', 1, '2024-09-20', 1, 6, 'TSS', '2024-09-15 08:00', '2024-09-15 16:49', 735.0, @qa);
CALL sp_add_lab_result(2, 'PA-51027', 1, '2024-10-04', 1, 6, 'BOD', '2024-09-25 07:15', '2024-09-26 02:46', 1322.5, @qa);
CALL sp_add_lab_result(2, 'PA-51027', 1, '2024-10-04', 1, 6, 'TSS', '2024-09-25 07:15', '2024-09-27 04:54', 696.8, @qa);
CALL sp_add_lab_result(2, 'PA-51028', 1, '2024-10-21', 3, 6, 'BOD', '2024-10-08 08:00', '2024-10-09 13:35', 1902.7, @qa);
CALL sp_add_lab_result(2, 'PA-51028', 1, '2024-10-21', 3, 6, 'TSS', '2024-10-08 08:00', '2024-10-10 09:58', 716.9, @qa);
CALL sp_add_lab_result(2, 'PA-51029', 1, '2024-10-31', 3, 6, 'BOD', '2024-10-18 07:30', '2024-10-18 20:10', 1581.4, @qa);
CALL sp_add_lab_result(2, 'PA-51029', 1, '2024-10-31', 3, 6, 'TSS', '2024-10-18 07:30', '2024-10-20 18:27', 640.0, @qa);
CALL sp_add_lab_result(2, 'PA-51030', 1, '2024-10-31', 2, 6, 'BOD', '2024-10-20 08:00', '2024-10-21 12:53', 1474.7, @qa);
CALL sp_add_lab_result(2, 'PA-51030', 1, '2024-10-31', 2, 6, 'TSS', '2024-10-20 08:00', '2024-10-21 08:17', 748.7, @qa);
CALL sp_add_lab_result(2, 'PA-51031', 1, '2024-11-30', 3, 6, 'BOD', '2024-11-17 08:30', '2024-11-17 12:31', 1405.7, @qa);
CALL sp_add_lab_result(2, 'PA-51031', 1, '2024-11-30', 3, 6, 'TSS', '2024-11-17 08:30', '2024-11-18 00:09', 704.9, @qa);
CALL sp_add_lab_result(2, 'PA-51032', 1, '2024-11-30', 1, 6, 'BOD', '2024-11-23 08:30', '2024-11-24 12:31', 1665.8, @qa);
CALL sp_add_lab_result(2, 'PA-51032', 1, '2024-11-30', 1, 6, 'TSS', '2024-11-23 08:30', '2024-11-23 16:54', 602.8, @qa);
CALL sp_add_lab_result(2, 'PA-51033', 1, '2024-12-08', 2, 6, 'BOD', '2024-11-24 09:15', '2024-11-25 12:01', 1927.9, @qa);
CALL sp_add_lab_result(2, 'PA-51033', 1, '2024-12-08', 2, 6, 'TSS', '2024-11-24 09:15', '2024-11-27 07:39', 517.5, @qa);
CALL sp_add_lab_result(2, 'PA-51034', 1, '2024-12-21', 1, 6, 'BOD', '2024-12-09 08:00', '2024-12-09 22:32', 1675.2, @qa);
CALL sp_add_lab_result(2, 'PA-51034', 1, '2024-12-21', 1, 6, 'TSS', '2024-12-09 08:00', '2024-12-10 01:21', 636.2, @qa);
CALL sp_add_lab_result(2, 'PA-51035', 1, '2024-12-18', 3, 6, 'BOD', '2024-12-12 08:30', '2024-12-13 04:10', 1786.7, @qa);
CALL sp_add_lab_result(2, 'PA-51035', 1, '2024-12-18', 3, 6, 'TSS', '2024-12-12 08:30', '2024-12-12 23:00', 706.1, @qa);
CALL sp_add_lab_result(2, 'PA-51036', 1, '2024-12-29', 1, 6, 'BOD', '2024-12-16 09:15', '2024-12-17 12:20', 1269.5, @qa);
CALL sp_add_lab_result(2, 'PA-51036', 1, '2024-12-29', 1, 6, 'TSS', '2024-12-16 09:15', '2024-12-18 23:15', 663.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7049', 1, '2024-01-26', 2, 7, 'BOD', '2024-01-22 07:15', '2024-01-22 11:50', 1080.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7049', 1, '2024-01-26', 2, 7, 'TSS', '2024-01-22 07:15', '2024-01-22 13:48', 639.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7050', 1, '2024-02-09', 2, 7, 'BOD', '2024-01-24 08:00', '2024-01-25 13:34', 1566.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7050', 1, '2024-02-09', 2, 7, 'TSS', '2024-01-24 08:00', '2024-01-25 06:55', 430.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7051', 1, '2024-02-20', 1, 7, 'BOD', '2024-02-11 09:30', '2024-02-12 02:21', 1436.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7051', 1, '2024-02-20', 1, 7, 'TSS', '2024-02-11 09:30', '2024-02-13 10:44', 471.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7052', 1, '2024-03-10', 2, 7, 'BOD', '2024-02-26 09:15', '2024-02-27 00:32', 1705.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7052', 1, '2024-03-10', 2, 7, 'TSS', '2024-02-26 09:15', '2024-02-27 20:02', 581.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7053', 1, '2024-03-16', 3, 7, 'BOD', '2024-03-07 08:15', '2024-03-08 02:32', 1092.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7053', 1, '2024-03-16', 3, 7, 'TSS', '2024-03-07 08:15', '2024-03-09 22:36', 564.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7054', 1, '2024-04-02', 1, 7, 'BOD', '2024-03-26 07:15', '2024-03-28 13:47', 1551.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7054', 1, '2024-04-02', 1, 7, 'TSS', '2024-03-26 07:15', '2024-03-27 08:06', 568.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7055', 1, '2024-04-24', 3, 7, 'BOD', '2024-04-15 09:15', '2024-04-15 20:33', 1366.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7055', 1, '2024-04-24', 3, 7, 'TSS', '2024-04-15 09:15', '2024-04-16 15:07', 451.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7056', 1, '2024-05-10', 3, 7, 'BOD', '2024-04-22 09:00', '2024-04-23 03:24', 1565.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7056', 1, '2024-05-10', 3, 7, 'TSS', '2024-04-22 09:00', '2024-04-25 04:48', 633.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7057', 1, '2024-05-18', 2, 7, 'BOD', '2024-05-09 07:15', '2024-05-10 09:10', 1734.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7057', 1, '2024-05-18', 2, 7, 'TSS', '2024-05-09 07:15', '2024-05-11 10:05', 646.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7058', 1, '2024-05-24', 2, 7, 'BOD', '2024-05-12 08:15', '2024-05-13 10:38', 1482.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7058', 1, '2024-05-24', 2, 7, 'TSS', '2024-05-12 08:15', '2024-05-15 05:11', 426.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7059', 1, '2024-06-29', 3, 7, 'BOD', '2024-06-16 07:30', '2024-06-16 23:41', 1446.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7059', 1, '2024-06-29', 3, 7, 'TSS', '2024-06-16 07:30', '2024-06-17 20:09', 534.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7060', 1, '2024-07-03', 2, 7, 'BOD', '2024-06-19 07:15', '2024-06-20 05:04', 1732.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7060', 1, '2024-07-03', 2, 7, 'TSS', '2024-06-19 07:15', '2024-06-21 08:32', 496.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7061', 1, '2024-07-11', 2, 7, 'BOD', '2024-07-04 09:15', '2024-07-05 13:10', 1561.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7061', 1, '2024-07-11', 2, 7, 'TSS', '2024-07-04 09:15', '2024-07-06 22:01', 544.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7062', 1, '2024-08-08', 1, 7, 'BOD', '2024-07-26 08:00', '2024-07-27 11:33', 1294.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7062', 1, '2024-08-08', 1, 7, 'TSS', '2024-07-26 08:00', '2024-07-26 16:13', 667.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7063', 1, '2024-08-25', 2, 7, 'BOD', '2024-08-09 08:00', '2024-08-09 17:37', 1705.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7063', 1, '2024-08-25', 2, 7, 'TSS', '2024-08-09 08:00', '2024-08-10 00:59', 578.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7064', 1, '2024-08-18', 2, 7, 'BOD', '2024-08-13 07:30', '2024-08-13 15:11', 1623.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7064', 1, '2024-08-18', 2, 7, 'TSS', '2024-08-13 07:30', '2024-08-14 02:19', 590.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7065', 1, '2024-09-25', 1, 7, 'BOD', '2024-09-09 09:30', '2024-09-10 09:20', 1677.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7065', 1, '2024-09-25', 1, 7, 'TSS', '2024-09-09 09:30', '2024-09-11 14:18', 635.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7066', 1, '2024-09-25', 3, 7, 'BOD', '2024-09-17 09:00', '2024-09-17 14:34', 1127.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7066', 1, '2024-09-25', 3, 7, 'TSS', '2024-09-17 09:00', '2024-09-19 17:30', 643.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7067', 1, '2024-10-28', 3, 7, 'BOD', '2024-10-20 09:00', '2024-10-20 13:48', 1265.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7067', 1, '2024-10-28', 3, 7, 'TSS', '2024-10-20 09:00', '2024-10-22 23:15', 623.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7068', 1, '2024-11-10', 2, 7, 'BOD', '2024-10-26 08:00', '2024-10-27 08:09', 1560.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7068', 1, '2024-11-10', 2, 7, 'TSS', '2024-10-26 08:00', '2024-10-26 17:57', 647.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7069', 1, '2024-11-20', 3, 7, 'BOD', '2024-11-07 09:15', '2024-11-08 01:01', 1392.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7069', 1, '2024-11-20', 3, 7, 'TSS', '2024-11-07 09:15', '2024-11-09 13:46', 612.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7070', 1, '2024-11-23', 1, 7, 'BOD', '2024-11-08 07:00', '2024-11-09 06:32', 1299.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7070', 1, '2024-11-23', 1, 7, 'TSS', '2024-11-08 07:00', '2024-11-08 19:58', 522.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7071', 1, '2024-12-22', 3, 7, 'BOD', '2024-12-15 07:30', '2024-12-16 12:07', 1325.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7071', 1, '2024-12-22', 3, 7, 'TSS', '2024-12-15 07:30', '2024-12-16 04:43', 509.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7072', 1, '2025-01-04', 1, 7, 'BOD', '2024-12-24 07:30', '2024-12-24 17:54', 1328.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7072', 1, '2025-01-04', 1, 7, 'TSS', '2024-12-24 07:30', '2024-12-26 03:11', 562.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7097', 1, '2024-01-20', 1, 8, 'BOD', '2024-01-04 08:30', '2024-01-05 14:17', 348.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7097', 1, '2024-01-20', 1, 8, 'TSS', '2024-01-04 08:30', '2024-01-07 00:55', 360.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7098', 1, '2024-01-29', 1, 8, 'BOD', '2024-01-20 08:30', '2024-01-21 05:08', 475.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7098', 1, '2024-01-29', 1, 8, 'TSS', '2024-01-20 08:30', '2024-01-23 02:49', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7099', 1, '2024-02-14', 2, 8, 'BOD', '2024-02-09 08:15', '2024-02-09 16:02', 418.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7099', 1, '2024-02-14', 2, 8, 'TSS', '2024-02-09 08:15', '2024-02-10 22:17', 331.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7100', 1, '2024-03-10', 3, 8, 'BOD', '2024-02-22 09:15', '2024-02-24 16:27', 425.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7100', 1, '2024-03-10', 3, 8, 'TSS', '2024-02-22 09:15', '2024-02-25 05:54', 266.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7101', 1, '2024-03-19', 3, 8, 'BOD', '2024-03-07 08:15', '2024-03-08 08:45', 499.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7101', 1, '2024-03-19', 3, 8, 'TSS', '2024-03-07 08:15', '2024-03-08 15:33', 401.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7102', 1, '2024-04-01', 3, 8, 'BOD', '2024-03-20 07:30', '2024-03-20 17:42', 512.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7102', 1, '2024-04-01', 3, 8, 'TSS', '2024-03-20 07:30', '2024-03-21 13:57', 367.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7103', 1, '2024-04-30', 1, 8, 'BOD', '2024-04-15 07:30', '2024-04-16 12:00', 461.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7103', 1, '2024-04-30', 1, 8, 'TSS', '2024-04-15 07:30', '2024-04-18 04:45', 368.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7104', 1, '2024-05-01', 2, 8, 'BOD', '2024-04-16 08:30', '2024-04-17 05:44', 479.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7104', 1, '2024-05-01', 2, 8, 'TSS', '2024-04-16 08:30', '2024-04-18 21:51', 347.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7105', 1, '2024-05-22', 3, 8, 'BOD', '2024-05-06 08:30', '2024-05-07 05:13', 363.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7105', 1, '2024-05-22', 3, 8, 'TSS', '2024-05-06 08:30', '2024-05-07 02:18', 284.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7106', 1, '2024-06-06', 3, 8, 'BOD', '2024-05-25 08:15', '2024-05-25 22:01', 455.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7106', 1, '2024-06-06', 3, 8, 'TSS', '2024-05-25 08:15', '2024-05-26 18:12', 276.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7107', 1, '2024-06-24', 3, 8, 'BOD', '2024-06-15 09:00', '2024-06-15 18:49', 521.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7107', 1, '2024-06-24', 3, 8, 'TSS', '2024-06-15 09:00', '2024-06-16 16:48', 293.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7108', 1, '2024-06-29', 2, 8, 'BOD', '2024-06-16 08:30', '2024-06-17 13:52', 343.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7108', 1, '2024-06-29', 2, 8, 'TSS', '2024-06-16 08:30', '2024-06-18 14:16', 286.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7109', 1, '2024-07-25', 3, 8, 'BOD', '2024-07-10 08:15', '2024-07-11 09:15', 377.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7109', 1, '2024-07-25', 3, 8, 'TSS', '2024-07-10 08:15', '2024-07-12 10:52', 299.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7110', 1, '2024-07-28', 2, 8, 'BOD', '2024-07-13 08:30', '2024-07-13 16:01', 495.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7110', 1, '2024-07-28', 2, 8, 'TSS', '2024-07-13 08:30', '2024-07-15 11:33', 392.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7111', 1, '2024-08-15', 2, 8, 'BOD', '2024-08-05 09:00', '2024-08-06 01:18', 414.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7111', 1, '2024-08-15', 2, 8, 'TSS', '2024-08-05 09:00', '2024-08-07 01:33', 330.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7112', 1, '2024-08-21', 2, 8, 'BOD', '2024-08-09 07:00', '2024-08-09 15:53', 504.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7112', 1, '2024-08-21', 2, 8, 'TSS', '2024-08-09 07:00', '2024-08-10 21:47', 361.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7113', 1, '2024-09-12', 1, 8, 'BOD', '2024-09-05 08:00', '2024-09-05 12:19', 380.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7113', 1, '2024-09-12', 1, 8, 'TSS', '2024-09-05 08:00', '2024-09-05 14:35', 383.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7114', 1, '2024-10-05', 1, 8, 'BOD', '2024-09-23 07:00', '2024-09-23 11:32', 446.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7114', 1, '2024-10-05', 1, 8, 'TSS', '2024-09-23 07:00', '2024-09-26 00:48', 300.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7115', 1, '2024-10-20', 2, 8, 'BOD', '2024-10-06 09:00', '2024-10-07 06:24', 483.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7115', 1, '2024-10-20', 2, 8, 'TSS', '2024-10-06 09:00', '2024-10-07 17:05', 412.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7116', 1, '2024-10-27', 3, 8, 'BOD', '2024-10-10 08:15', '2024-10-11 11:53', 449.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7116', 1, '2024-10-27', 3, 8, 'TSS', '2024-10-10 08:15', '2024-10-12 08:07', 410.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7117', 1, '2024-11-19', 2, 8, 'BOD', '2024-11-09 08:30', '2024-11-10 11:59', 468.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7117', 1, '2024-11-19', 2, 8, 'TSS', '2024-11-09 08:30', '2024-11-10 16:12', 335.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7118', 1, '2024-11-22', 1, 8, 'BOD', '2024-11-13 08:30', '2024-11-13 16:09', 348.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7118', 1, '2024-11-22', 1, 8, 'TSS', '2024-11-13 08:30', '2024-11-14 01:25', 310.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7119', 1, '2025-01-03', 3, 8, 'BOD', '2024-12-22 07:00', '2024-12-22 18:49', 453.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7119', 1, '2025-01-03', 3, 8, 'TSS', '2024-12-22 07:00', '2024-12-23 02:08', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7120', 1, '2025-01-03', 1, 8, 'BOD', '2024-12-24 08:15', '2024-12-24 17:11', 354.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7120', 1, '2025-01-03', 1, 8, 'TSS', '2024-12-24 08:15', '2024-12-25 08:56', 307.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24240', 1, '2024-01-09', 2, 9, 'BOD', '2024-01-05 07:30', '2024-01-06 11:35', 390.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24240', 1, '2024-01-09', 2, 9, 'TSS', '2024-01-05 07:30', '2024-01-06 07:30', 293.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24241', 1, '2024-01-23', 2, 9, 'BOD', '2024-01-19 08:00', '2024-01-20 12:37', 306.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24241', 1, '2024-01-23', 2, 9, 'TSS', '2024-01-19 08:00', '2024-01-21 05:37', NULL, @qa);
CALL sp_add_lab_result(1, 'CEL-24242', 1, '2024-02-11', 2, 9, 'BOD', '2024-02-04 08:30', '2024-02-05 09:32', 452.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24242', 1, '2024-02-11', 2, 9, 'TSS', '2024-02-04 08:30', '2024-02-07 07:28', 347.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24243', 1, '2024-02-22', 3, 9, 'BOD', '2024-02-18 08:00', '2024-02-18 21:56', 437.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24243', 1, '2024-02-22', 3, 9, 'TSS', '2024-02-18 08:00', '2024-02-20 23:05', 338.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24244', 1, '2024-03-18', 2, 9, 'BOD', '2024-03-14 07:30', '2024-03-15 11:54', 380.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24244', 1, '2024-03-18', 2, 9, 'TSS', '2024-03-14 07:30', '2024-03-15 03:07', 287.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24245', 1, '2024-03-30', 2, 9, 'BOD', '2024-03-23 09:00', '2024-03-24 04:56', 421.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24245', 1, '2024-03-30', 2, 9, 'TSS', '2024-03-23 09:00', '2024-03-25 18:51', 274.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24246', 1, '2024-04-13', 3, 9, 'BOD', '2024-04-06 07:00', '2024-04-07 08:34', 329.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24246', 1, '2024-04-13', 3, 9, 'TSS', '2024-04-06 07:00', '2024-04-08 07:41', 269.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24247', 1, '2024-04-20', 3, 9, 'BOD', '2024-04-13 08:30', '2024-04-14 00:06', 409.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24247', 1, '2024-04-20', 3, 9, 'TSS', '2024-04-13 08:30', '2024-04-16 07:00', 309.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24248', 1, '2024-05-17', 1, 9, 'BOD', '2024-05-13 07:15', '2024-05-13 22:14', 359.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24248', 1, '2024-05-17', 1, 9, 'TSS', '2024-05-13 07:15', '2024-05-15 22:09', 266.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24249', 1, '2024-05-26', 2, 9, 'BOD', '2024-05-21 09:30', '2024-05-21 21:11', 300.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24249', 1, '2024-05-26', 2, 9, 'TSS', '2024-05-21 09:30', '2024-05-21 21:55', 288.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24250', 1, '2024-06-11', 1, 9, 'BOD', '2024-06-07 08:30', '2024-06-08 14:15', 334.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24250', 1, '2024-06-11', 1, 9, 'TSS', '2024-06-07 08:30', '2024-06-09 10:02', 323.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24251', 1, '2024-06-27', 1, 9, 'BOD', '2024-06-23 08:00', '2024-06-24 02:54', 298.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24251', 1, '2024-06-27', 1, 9, 'TSS', '2024-06-23 08:00', '2024-06-23 21:00', 232.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24252', 1, '2024-07-13', 2, 9, 'BOD', '2024-07-09 07:15', '2024-07-09 17:36', 389.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24252', 1, '2024-07-13', 2, 9, 'TSS', '2024-07-09 07:15', '2024-07-11 20:57', 320.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24253', 1, '2024-07-22', 1, 9, 'BOD', '2024-07-15 09:00', '2024-07-16 13:22', 472.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24253', 1, '2024-07-22', 1, 9, 'TSS', '2024-07-15 09:00', '2024-07-17 02:46', 237.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24254', 1, '2024-08-11', 3, 9, 'BOD', '2024-08-04 07:15', '2024-08-05 06:56', 327.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24254', 1, '2024-08-11', 3, 9, 'TSS', '2024-08-04 07:15', '2024-08-07 06:07', 291.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24255', 1, '2024-08-22', 3, 9, 'BOD', '2024-08-17 09:15', '2024-08-17 17:15', 406.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24255', 1, '2024-08-22', 3, 9, 'TSS', '2024-08-17 09:15', '2024-08-17 18:22', 272.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24256', 1, '2024-09-19', 1, 9, 'BOD', '2024-09-13 07:30', '2024-09-14 10:16', 387.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24256', 1, '2024-09-19', 1, 9, 'TSS', '2024-09-13 07:30', '2024-09-15 22:28', 295.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24257', 1, '2024-09-22', 2, 9, 'BOD', '2024-09-16 09:30', '2024-09-16 15:53', 305.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24257', 1, '2024-09-22', 2, 9, 'TSS', '2024-09-16 09:30', '2024-09-17 23:48', 361.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24258', 1, '2024-10-17', 3, 9, 'BOD', '2024-10-12 08:30', '2024-10-13 10:02', 337.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24258', 1, '2024-10-17', 3, 9, 'TSS', '2024-10-12 08:30', '2024-10-12 14:39', 314.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24259', 1, '2024-10-19', 3, 9, 'BOD', '2024-10-14 08:00', '2024-10-14 16:59', 443.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24259', 1, '2024-10-19', 3, 9, 'TSS', '2024-10-14 08:00', '2024-10-15 14:18', 233.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24260', 1, '2024-11-08', 2, 9, 'BOD', '2024-11-05 07:15', '2024-11-06 02:46', 374.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24260', 1, '2024-11-08', 2, 9, 'TSS', '2024-11-05 07:15', '2024-11-06 19:42', 233.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24261', 1, '2024-11-28', 2, 9, 'BOD', '2024-11-21 08:00', '2024-11-22 05:15', 469.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24261', 1, '2024-11-28', 2, 9, 'TSS', '2024-11-21 08:00', '2024-11-23 13:48', NULL, @qa);
CALL sp_add_lab_result(1, 'CEL-24262', 1, '2024-12-16', 2, 9, 'BOD', '2024-12-08 09:15', '2024-12-08 17:29', 394.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24262', 1, '2024-12-16', 2, 9, 'TSS', '2024-12-08 09:15', '2024-12-10 14:55', 298.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24263', 1, '2024-12-22', 2, 9, 'BOD', '2024-12-18 09:00', '2024-12-19 02:53', 419.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24263', 1, '2024-12-22', 2, 9, 'TSS', '2024-12-18 09:00', '2024-12-20 04:50', 310.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7145', 1, '2024-01-15', 3, 10, 'BOD', '2024-01-10 08:15', '2024-01-10 18:44', 983.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7145', 1, '2024-01-15', 3, 10, 'TSS', '2024-01-10 08:15', '2024-01-11 06:48', 480.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7146', 1, '2024-01-24', 3, 10, 'BOD', '2024-01-14 08:15', '2024-01-14 13:22', 621.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7146', 1, '2024-01-24', 3, 10, 'TSS', '2024-01-14 08:15', '2024-01-15 05:38', 422.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7147', 1, '2024-02-16', 3, 10, 'BOD', '2024-02-10 08:30', '2024-02-11 05:58', 956.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7147', 1, '2024-02-16', 3, 10, 'TSS', '2024-02-10 08:30', '2024-02-12 04:31', 442.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7148', 1, '2024-02-24', 2, 10, 'BOD', '2024-02-12 08:00', '2024-02-12 22:36', 872.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7148', 1, '2024-02-24', 2, 10, 'TSS', '2024-02-12 08:00', '2024-02-14 09:33', 517.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7149', 1, '2024-03-23', 3, 10, 'BOD', '2024-03-13 08:15', '2024-03-14 04:08', 835.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7149', 1, '2024-03-23', 3, 10, 'TSS', '2024-03-13 08:15', '2024-03-15 21:10', 489.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7150', 1, '2024-03-24', 2, 10, 'BOD', '2024-03-16 08:30', '2024-03-17 06:13', 726.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7150', 1, '2024-03-24', 2, 10, 'TSS', '2024-03-16 08:30', '2024-03-17 04:50', 472.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7151', 1, '2024-04-22', 3, 10, 'BOD', '2024-04-06 08:15', '2024-04-06 12:34', 774.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7151', 1, '2024-04-22', 3, 10, 'TSS', '2024-04-06 08:15', '2024-04-08 10:35', 483.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7152', 1, '2024-05-01', 2, 10, 'BOD', '2024-04-21 08:30', '2024-04-23 12:27', 949.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7152', 1, '2024-05-01', 2, 10, 'TSS', '2024-04-21 08:30', '2024-04-22 04:15', 390.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7153', 1, '2024-05-20', 3, 10, 'BOD', '2024-05-08 09:00', '2024-05-09 00:39', 704.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7153', 1, '2024-05-20', 3, 10, 'TSS', '2024-05-08 09:00', '2024-05-10 03:38', 492.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7154', 1, '2024-05-24', 2, 10, 'BOD', '2024-05-13 07:00', '2024-05-13 12:50', 668.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7154', 1, '2024-05-24', 2, 10, 'TSS', '2024-05-13 07:00', '2024-05-15 06:23', 442.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7155', 1, '2024-06-23', 2, 10, 'BOD', '2024-06-13 09:00', '2024-06-13 19:30', 897.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7155', 1, '2024-06-23', 2, 10, 'TSS', '2024-06-13 09:00', '2024-06-14 13:16', 479.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7156', 1, '2024-07-12', 1, 10, 'BOD', '2024-06-26 08:30', '2024-06-27 10:21', 760.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7156', 1, '2024-07-12', 1, 10, 'TSS', '2024-06-26 08:30', '2024-06-27 18:12', 354.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7157', 1, '2024-07-25', 1, 10, 'BOD', '2024-07-10 07:15', '2024-07-11 11:49', 624.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7157', 1, '2024-07-25', 1, 10, 'TSS', '2024-07-10 07:15', '2024-07-10 15:25', 548.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7158', 1, '2024-07-30', 2, 10, 'BOD', '2024-07-18 08:15', '2024-07-18 16:00', 706.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7158', 1, '2024-07-30', 2, 10, 'TSS', '2024-07-18 08:15', '2024-07-18 22:59', 387.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7159', 1, '2024-08-15', 1, 10, 'BOD', '2024-08-06 08:30', '2024-08-06 23:05', 662.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7159', 1, '2024-08-15', 1, 10, 'TSS', '2024-08-06 08:30', '2024-08-07 19:57', 378.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7160', 1, '2024-08-18', 3, 10, 'BOD', '2024-08-09 09:15', '2024-08-09 21:36', 795.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7160', 1, '2024-08-18', 3, 10, 'TSS', '2024-08-09 09:15', '2024-08-10 18:01', 542.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7161', 1, '2024-09-24', 3, 10, 'BOD', '2024-09-13 08:15', '2024-09-14 06:12', 949.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7161', 1, '2024-09-24', 3, 10, 'TSS', '2024-09-13 08:15', '2024-09-14 23:34', 558.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7162', 1, '2024-09-24', 3, 10, 'BOD', '2024-09-17 08:00', '2024-09-17 20:48', 818.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7162', 1, '2024-09-24', 3, 10, 'TSS', '2024-09-17 08:00', '2024-09-20 05:23', 418.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7163', 1, '2024-10-27', 1, 10, 'BOD', '2024-10-15 07:00', '2024-10-16 04:48', 653.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7163', 1, '2024-10-27', 1, 10, 'TSS', '2024-10-15 07:00', '2024-10-17 21:53', 459.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7164', 1, '2024-10-29', 2, 10, 'BOD', '2024-10-16 07:00', '2024-10-16 23:03', 875.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7164', 1, '2024-10-29', 2, 10, 'TSS', '2024-10-16 07:00', '2024-10-18 06:30', 449.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7165', 1, '2024-11-16', 2, 10, 'BOD', '2024-11-06 09:30', '2024-11-07 10:56', 929.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7165', 1, '2024-11-16', 2, 10, 'TSS', '2024-11-06 09:30', '2024-11-08 03:47', 486.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7166', 1, '2024-11-21', 2, 10, 'BOD', '2024-11-13 07:30', '2024-11-13 12:22', 796.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7166', 1, '2024-11-21', 2, 10, 'TSS', '2024-11-13 07:30', '2024-11-14 02:23', 468.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7167', 1, '2024-12-19', 1, 10, 'BOD', '2024-12-05 09:00', '2024-12-06 10:36', 788.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7167', 1, '2024-12-19', 1, 10, 'TSS', '2024-12-05 09:00', '2024-12-05 23:21', 433.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7168', 1, '2024-12-14', 3, 10, 'BOD', '2024-12-10 09:00', '2024-12-10 21:11', 623.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7168', 1, '2024-12-14', 3, 10, 'TSS', '2024-12-10 09:00', '2024-12-10 21:47', 472.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24276', 1, '2024-01-18', 2, 11, 'BOD', '2024-01-11 07:00', '2024-01-12 10:45', 1675.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24276', 1, '2024-01-18', 2, 11, 'TSS', '2024-01-11 07:00', '2024-01-13 05:42', 1253.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24277', 1, '2024-02-03', 1, 11, 'BOD', '2024-01-26 08:30', '2024-01-28 12:22', 1965.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24277', 1, '2024-02-03', 1, 11, 'TSS', '2024-01-26 08:30', '2024-01-27 03:41', 1153.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24278', 1, '2024-02-20', 3, 11, 'BOD', '2024-02-13 07:00', '2024-02-13 11:38', 1800.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24278', 1, '2024-02-20', 3, 11, 'TSS', '2024-02-13 07:00', '2024-02-14 07:46', 1036.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24279', 1, '2024-02-22', 1, 11, 'BOD', '2024-02-16 07:30', '2024-02-16 17:27', 1350.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24279', 1, '2024-02-22', 1, 11, 'TSS', '2024-02-16 07:30', '2024-02-18 01:54', 887.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24280', 1, '2024-03-11', 3, 11, 'BOD', '2024-03-07 08:30', '2024-03-07 19:11', 1238.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24280', 1, '2024-03-11', 3, 11, 'TSS', '2024-03-07 08:30', '2024-03-08 08:29', 1105.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24281', 1, '2024-03-19', 2, 11, 'BOD', '2024-03-15 09:30', '2024-03-16 11:26', 1282.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24281', 1, '2024-03-19', 2, 11, 'TSS', '2024-03-15 09:30', '2024-03-16 03:09', 1268.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24282', 1, '2024-04-23', 2, 11, 'BOD', '2024-04-15 08:00', '2024-04-15 21:58', 1952.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24282', 1, '2024-04-23', 2, 11, 'TSS', '2024-04-15 08:00', '2024-04-18 04:25', 1301.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24283', 1, '2024-04-30', 2, 11, 'BOD', '2024-04-26 08:00', '2024-04-26 23:48', 1550.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24283', 1, '2024-04-30', 2, 11, 'TSS', '2024-04-26 08:00', '2024-04-28 18:06', 1049.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24284', 1, '2024-05-23', 3, 11, 'BOD', '2024-05-18 07:15', '2024-05-18 19:40', 1744.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24284', 1, '2024-05-23', 3, 11, 'TSS', '2024-05-18 07:15', '2024-05-19 18:44', 1032.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24285', 1, '2024-05-31', 1, 11, 'BOD', '2024-05-26 09:00', '2024-05-27 06:58', 1423.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24285', 1, '2024-05-31', 1, 11, 'TSS', '2024-05-26 09:00', '2024-05-29 04:28', 1037.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24286', 1, '2024-06-16', 1, 11, 'BOD', '2024-06-09 08:00', '2024-06-10 06:29', 1824.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24286', 1, '2024-06-16', 1, 11, 'TSS', '2024-06-09 08:00', '2024-06-09 17:57', 992.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24287', 1, '2024-06-21', 1, 11, 'BOD', '2024-06-17 09:00', '2024-06-17 13:34', 1421.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24287', 1, '2024-06-21', 1, 11, 'TSS', '2024-06-17 09:00', '2024-06-17 17:01', 1268.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24288', 1, '2024-07-09', 3, 11, 'BOD', '2024-07-07 07:30', '2024-07-07 22:58', 1357.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24288', 1, '2024-07-09', 3, 11, 'TSS', '2024-07-07 07:30', '2024-07-07 22:33', 1329.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24289', 1, '2024-07-25', 3, 11, 'BOD', '2024-07-21 08:15', '2024-07-22 01:52', 1312.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24289', 1, '2024-07-25', 3, 11, 'TSS', '2024-07-21 08:15', '2024-07-21 16:42', 1201.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24290', 1, '2024-08-09', 1, 11, 'BOD', '2024-08-04 09:15', '2024-08-04 21:36', 1351.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24290', 1, '2024-08-09', 1, 11, 'TSS', '2024-08-04 09:15', '2024-08-06 10:00', 929.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24291', 1, '2024-08-18', 3, 11, 'BOD', '2024-08-14 08:00', '2024-08-14 15:43', 1466.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24291', 1, '2024-08-18', 3, 11, 'TSS', '2024-08-14 08:00', '2024-08-16 04:25', 999.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24292', 1, '2024-09-22', 1, 11, 'BOD', '2024-09-14 09:00', '2024-09-14 18:24', 1803.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24292', 1, '2024-09-22', 1, 11, 'TSS', '2024-09-14 09:00', '2024-09-17 07:19', 1080.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24293', 1, '2024-10-01', 1, 11, 'BOD', '2024-09-25 08:15', '2024-09-26 02:50', 1903.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24293', 1, '2024-10-01', 1, 11, 'TSS', '2024-09-25 08:15', '2024-09-27 19:22', 1029.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24294', 1, '2024-10-17', 1, 11, 'BOD', '2024-10-11 08:30', '2024-10-12 01:12', 1657.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24294', 1, '2024-10-17', 1, 11, 'TSS', '2024-10-11 08:30', '2024-10-13 01:53', 937.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24295', 1, '2024-10-28', 3, 11, 'BOD', '2024-10-24 08:15', '2024-10-25 12:03', 1659.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24295', 1, '2024-10-28', 3, 11, 'TSS', '2024-10-24 08:15', '2024-10-25 16:28', 936.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24296', 1, '2024-11-19', 2, 11, 'BOD', '2024-11-14 08:00', '2024-11-15 09:45', 1770.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24296', 1, '2024-11-19', 2, 11, 'TSS', '2024-11-14 08:00', '2024-11-14 16:51', 1117.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24297', 1, '2024-11-22', 2, 11, 'BOD', '2024-11-15 08:15', '2024-11-16 08:01', 1788.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24297', 1, '2024-11-22', 2, 11, 'TSS', '2024-11-15 08:15', '2024-11-16 07:26', 858.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24298', 1, '2024-12-22', 1, 11, 'BOD', '2024-12-14 07:15', '2024-12-14 18:07', 1491.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24298', 1, '2024-12-22', 1, 11, 'TSS', '2024-12-14 07:15', '2024-12-16 19:13', 959.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24299', 1, '2024-12-29', 2, 11, 'BOD', '2024-12-26 08:30', '2024-12-27 08:52', 1641.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24299', 1, '2024-12-29', 2, 11, 'TSS', '2024-12-26 08:30', '2024-12-26 21:06', 919.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7193', 1, '2024-01-18', 1, 12, 'BOD', '2024-01-04 08:30', '2024-01-04 19:44', 988.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7193', 1, '2024-01-18', 1, 12, 'TSS', '2024-01-04 08:30', '2024-01-07 03:52', 553.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7194', 1, '2024-02-03', 1, 12, 'BOD', '2024-01-24 08:30', '2024-01-25 12:41', 761.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7194', 1, '2024-02-03', 1, 12, 'TSS', '2024-01-24 08:30', '2024-01-25 14:29', 373.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7195', 1, '2024-02-25', 3, 12, 'BOD', '2024-02-18 09:00', '2024-02-19 03:35', 846.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7195', 1, '2024-02-25', 3, 12, 'TSS', '2024-02-18 09:00', '2024-02-21 01:21', 603.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7196', 1, '2024-03-11', 1, 12, 'BOD', '2024-02-26 09:00', '2024-02-28 13:15', 745.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7196', 1, '2024-03-11', 1, 12, 'TSS', '2024-02-26 09:00', '2024-02-27 10:47', 446.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7197', 1, '2024-03-31', 2, 12, 'BOD', '2024-03-24 07:15', '2024-03-24 19:22', 1076.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7197', 1, '2024-03-31', 2, 12, 'TSS', '2024-03-24 07:15', '2024-03-25 10:31', 519.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7198', 1, '2024-04-03', 1, 12, 'BOD', '2024-03-25 07:30', '2024-03-26 02:06', 1072.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7198', 1, '2024-04-03', 1, 12, 'TSS', '2024-03-25 07:30', '2024-03-27 17:50', 405.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7199', 1, '2024-04-30', 3, 12, 'BOD', '2024-04-14 07:15', '2024-04-15 07:13', 1062.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7199', 1, '2024-04-30', 3, 12, 'TSS', '2024-04-14 07:15', '2024-04-15 01:31', 512.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7200', 1, '2024-04-29', 3, 12, 'BOD', '2024-04-17 09:30', '2024-04-18 06:16', 743.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7200', 1, '2024-04-29', 3, 12, 'TSS', '2024-04-17 09:30', '2024-04-17 19:20', 576.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7201', 1, '2024-06-03', 3, 12, 'BOD', '2024-05-25 09:00', '2024-05-25 18:06', 868.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7201', 1, '2024-06-03', 3, 12, 'TSS', '2024-05-25 09:00', '2024-05-26 00:14', 398.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7202', 1, '2024-06-10', 1, 12, 'BOD', '2024-05-26 08:30', '2024-05-26 14:04', 1044.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7202', 1, '2024-06-10', 1, 12, 'TSS', '2024-05-26 08:30', '2024-05-26 19:57', 562.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7203', 1, '2024-06-27', 1, 12, 'BOD', '2024-06-15 07:00', '2024-06-15 17:04', 955.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7203', 1, '2024-06-27', 1, 12, 'TSS', '2024-06-15 07:00', '2024-06-17 13:03', 474.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7204', 1, '2024-06-24', 3, 12, 'BOD', '2024-06-17 08:30', '2024-06-18 09:12', 834.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7204', 1, '2024-06-24', 3, 12, 'TSS', '2024-06-17 08:30', '2024-06-18 01:36', 434.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7205', 1, '2024-07-25', 3, 12, 'BOD', '2024-07-15 09:30', '2024-07-16 00:32', 935.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7205', 1, '2024-07-25', 3, 12, 'TSS', '2024-07-15 09:30', '2024-07-17 12:03', 392.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7206', 1, '2024-08-07', 1, 12, 'BOD', '2024-07-26 09:00', '2024-07-27 03:14', 1071.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7206', 1, '2024-08-07', 1, 12, 'TSS', '2024-07-26 09:00', '2024-07-29 02:22', 509.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7207', 1, '2024-08-19', 3, 12, 'BOD', '2024-08-12 08:00', '2024-08-12 14:14', 902.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7207', 1, '2024-08-19', 3, 12, 'TSS', '2024-08-12 08:00', '2024-08-13 08:45', 548.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7208', 1, '2024-09-05', 3, 12, 'BOD', '2024-08-26 07:30', '2024-08-26 21:35', 808.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7208', 1, '2024-09-05', 3, 12, 'TSS', '2024-08-26 07:30', '2024-08-27 01:27', 434.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7209', 1, '2024-09-18', 1, 12, 'BOD', '2024-09-03 07:30', '2024-09-03 13:59', 726.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7209', 1, '2024-09-18', 1, 12, 'TSS', '2024-09-03 07:30', '2024-09-05 02:53', 545.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7210', 1, '2024-09-30', 2, 12, 'BOD', '2024-09-23 09:30', '2024-09-23 19:21', 820.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7210', 1, '2024-09-30', 2, 12, 'TSS', '2024-09-23 09:30', '2024-09-26 06:08', 437.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7211', 1, '2024-10-10', 1, 12, 'BOD', '2024-10-04 07:15', '2024-10-04 16:14', 946.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7211', 1, '2024-10-10', 1, 12, 'TSS', '2024-10-04 07:15', '2024-10-05 07:39', 411.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7212', 1, '2024-10-22', 3, 12, 'BOD', '2024-10-15 08:00', '2024-10-16 01:10', 860.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7212', 1, '2024-10-22', 3, 12, 'TSS', '2024-10-15 08:00', '2024-10-17 00:53', 585.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7213', 1, '2024-11-15', 2, 12, 'BOD', '2024-11-03 07:15', '2024-11-03 13:36', 1085.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7213', 1, '2024-11-15', 2, 12, 'TSS', '2024-11-03 07:15', '2024-11-05 04:04', 611.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7214', 1, '2024-11-20', 3, 12, 'BOD', '2024-11-11 07:30', '2024-11-12 04:00', 875.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7214', 1, '2024-11-20', 3, 12, 'TSS', '2024-11-11 07:30', '2024-11-12 15:21', 447.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7215', 1, '2024-12-17', 3, 12, 'BOD', '2024-12-04 07:15', '2024-12-04 22:14', 904.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7215', 1, '2024-12-17', 3, 12, 'TSS', '2024-12-04 07:15', '2024-12-06 17:12', 566.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7216', 1, '2024-12-16', 3, 12, 'BOD', '2024-12-06 07:00', '2024-12-07 06:10', 838.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7216', 1, '2024-12-16', 3, 12, 'TSS', '2024-12-06 07:00', '2024-12-06 18:28', 380.8, @qa);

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
CALL sp_add_lab_result(1, 'CEL-24025', 1, '2025-01-12', 3, 1, 'BOD', '2025-01-04 08:15', '2025-01-04 21:14', 2254.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24025', 1, '2025-01-12', 3, 1, 'TSS', '2025-01-04 08:15', '2025-01-06 18:11', 562.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24026', 1, '2025-01-22', 3, 1, 'BOD', '2025-01-17 08:00', '2025-01-18 02:12', 1626.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24026', 1, '2025-01-22', 3, 1, 'TSS', '2025-01-17 08:00', '2025-01-17 21:21', 782.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24027', 1, '2025-02-14', 3, 1, 'BOD', '2025-02-11 07:00', '2025-02-11 15:24', 1603.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24027', 1, '2025-02-14', 3, 1, 'TSS', '2025-02-11 07:00', '2025-02-11 15:12', 614.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24028', 1, '2025-03-01', 3, 1, 'BOD', '2025-02-24 07:15', '2025-02-24 15:06', 1695.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24028', 1, '2025-03-01', 3, 1, 'TSS', '2025-02-24 07:15', '2025-02-26 19:45', 817.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24029', 1, '2025-03-24', 3, 1, 'BOD', '2025-03-19 07:00', '2025-03-20 05:28', 1792.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24029', 1, '2025-03-24', 3, 1, 'TSS', '2025-03-19 07:00', '2025-03-21 12:53', 606.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24030', 1, '2025-04-01', 1, 1, 'BOD', '2025-03-26 07:00', '2025-03-26 21:50', 1895.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24030', 1, '2025-04-01', 1, 1, 'TSS', '2025-03-26 07:00', '2025-03-27 15:44', 644.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24031', 1, '2025-04-10', 1, 1, 'BOD', '2025-04-07 09:00', '2025-04-08 11:04', 2337.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24031', 1, '2025-04-10', 1, 1, 'TSS', '2025-04-07 09:00', '2025-04-08 14:26', 874.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24032', 1, '2025-04-18', 2, 1, 'BOD', '2025-04-11 07:15', '2025-04-12 07:52', 1737.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24032', 1, '2025-04-18', 2, 1, 'TSS', '2025-04-11 07:15', '2025-04-14 06:38', 663.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24033', 1, '2025-05-27', 3, 1, 'BOD', '2025-05-20 09:30', '2025-05-20 20:44', 2000.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24033', 1, '2025-05-27', 3, 1, 'TSS', '2025-05-20 09:30', '2025-05-23 08:55', 647.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24034', 1, '2025-05-29', 3, 1, 'BOD', '2025-05-23 07:30', '2025-05-24 02:26', 2278.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24034', 1, '2025-05-29', 3, 1, 'TSS', '2025-05-23 07:30', '2025-05-26 04:29', 665.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24035', 1, '2025-06-28', 2, 1, 'BOD', '2025-06-22 07:00', '2025-06-22 13:30', 2321.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24035', 1, '2025-06-28', 2, 1, 'TSS', '2025-06-22 07:00', '2025-06-22 14:21', 614.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24036', 1, '2025-06-29', 2, 1, 'BOD', '2025-06-24 07:15', '2025-06-25 06:11', 1857.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24036', 1, '2025-06-29', 2, 1, 'TSS', '2025-06-24 07:15', '2025-06-25 08:22', 899.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24037', 1, '2025-07-18', 1, 1, 'BOD', '2025-07-15 09:15', '2025-07-16 03:07', 2666.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24037', 1, '2025-07-18', 1, 1, 'TSS', '2025-07-15 09:15', '2025-07-16 09:49', 739.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24038', 1, '2025-07-30', 2, 1, 'BOD', '2025-07-24 07:15', '2025-07-25 06:29', 1710.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24038', 1, '2025-07-30', 2, 1, 'TSS', '2025-07-24 07:15', '2025-07-26 22:37', 908.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24039', 1, '2025-08-17', 2, 1, 'BOD', '2025-08-08 08:30', '2025-08-09 01:27', 1898.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24039', 1, '2025-08-17', 2, 1, 'TSS', '2025-08-08 08:30', '2025-08-11 03:45', 555.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24040', 1, '2025-08-31', 2, 1, 'BOD', '2025-08-24 09:30', '2025-08-25 01:30', 2583.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24040', 1, '2025-08-31', 2, 1, 'TSS', '2025-08-24 09:30', '2025-08-25 16:18', 794.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24041', 1, '2025-09-17', 1, 1, 'BOD', '2025-09-12 09:15', '2025-09-13 12:32', 2421.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24041', 1, '2025-09-17', 1, 1, 'TSS', '2025-09-12 09:15', '2025-09-14 15:20', 567.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24042', 1, '2025-09-28', 3, 1, 'BOD', '2025-09-24 08:15', '2025-09-25 07:13', 2489.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24042', 1, '2025-09-28', 3, 1, 'TSS', '2025-09-24 08:15', '2025-09-26 06:19', 581.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24043', 1, '2025-10-17', 2, 1, 'BOD', '2025-10-13 09:15', '2025-10-13 20:03', 2295.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24043', 1, '2025-10-17', 2, 1, 'TSS', '2025-10-13 09:15', '2025-10-15 04:27', 700.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24044', 1, '2025-11-01', 3, 1, 'BOD', '2025-10-26 08:00', '2025-10-26 13:41', 2295.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24044', 1, '2025-11-01', 3, 1, 'TSS', '2025-10-26 08:00', '2025-10-26 17:05', 631.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24045', 1, '2025-11-21', 2, 1, 'BOD', '2025-11-17 09:30', '2025-11-18 10:52', 2259.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24045', 1, '2025-11-21', 2, 1, 'TSS', '2025-11-17 09:30', '2025-11-18 00:47', 825.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24046', 1, '2025-11-26', 3, 1, 'BOD', '2025-11-20 08:00', '2025-11-20 13:16', 2078.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24046', 1, '2025-11-26', 3, 1, 'TSS', '2025-11-20 08:00', '2025-11-21 12:50', 757.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24047', 1, '2025-12-22', 1, 1, 'BOD', '2025-12-17 08:00', '2025-12-18 04:10', 2007.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24047', 1, '2025-12-22', 1, 1, 'TSS', '2025-12-17 08:00', '2025-12-20 02:25', 636.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24048', 1, '2025-12-27', 1, 1, 'BOD', '2025-12-24 09:00', '2025-12-24 15:57', 1616.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24048', 1, '2025-12-27', 1, 1, 'TSS', '2025-12-24 09:00', '2025-12-25 08:59', 745.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24073', 1, '2025-01-19', 3, 2, 'BOD', '2025-01-14 07:15', '2025-01-15 09:07', 845.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24073', 1, '2025-01-19', 3, 2, 'TSS', '2025-01-14 07:15', '2025-01-17 02:04', 389.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24074', 1, '2025-01-19', 1, 2, 'BOD', '2025-01-15 09:00', '2025-01-15 22:10', 771.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24074', 1, '2025-01-19', 1, 2, 'TSS', '2025-01-15 09:00', '2025-01-16 12:32', 426.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24075', 1, '2025-02-09', 2, 2, 'BOD', '2025-02-06 07:30', '2025-02-07 10:23', 846.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24075', 1, '2025-02-09', 2, 2, 'TSS', '2025-02-06 07:30', '2025-02-07 21:41', 471.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24076', 1, '2025-02-22', 1, 2, 'BOD', '2025-02-16 07:15', '2025-02-17 05:24', 812.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24076', 1, '2025-02-22', 1, 2, 'TSS', '2025-02-16 07:15', '2025-02-18 17:05', 305.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24077', 1, '2025-03-12', 2, 2, 'BOD', '2025-03-09 09:15', '2025-03-10 04:00', 818.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24077', 1, '2025-03-12', 2, 2, 'TSS', '2025-03-09 09:15', '2025-03-09 18:23', 309.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24078', 1, '2025-03-21', 2, 2, 'BOD', '2025-03-16 08:15', '2025-03-18 17:40', 823.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24078', 1, '2025-03-21', 2, 2, 'TSS', '2025-03-16 08:15', '2025-03-17 16:22', 319.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24079', 1, '2025-04-14', 2, 2, 'BOD', '2025-04-07 07:30', '2025-04-08 05:00', 692.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24079', 1, '2025-04-14', 2, 2, 'TSS', '2025-04-07 07:30', '2025-04-09 16:00', 349.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24080', 1, '2025-04-18', 3, 2, 'BOD', '2025-04-11 09:15', '2025-04-11 18:46', 915.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24080', 1, '2025-04-18', 3, 2, 'TSS', '2025-04-11 09:15', '2025-04-12 12:34', 469.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24081', 1, '2025-05-16', 3, 2, 'BOD', '2025-05-11 07:15', '2025-05-11 14:51', 827.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24081', 1, '2025-05-16', 3, 2, 'TSS', '2025-05-11 07:15', '2025-05-12 20:32', 308.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24082', 1, '2025-05-24', 1, 2, 'BOD', '2025-05-18 08:00', '2025-05-19 03:44', 931.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24082', 1, '2025-05-24', 1, 2, 'TSS', '2025-05-18 08:00', '2025-05-19 03:14', 322.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24083', 1, '2025-06-10', 2, 2, 'BOD', '2025-06-07 08:00', '2025-06-07 12:54', 592.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24083', 1, '2025-06-10', 2, 2, 'TSS', '2025-06-07 08:00', '2025-06-07 22:16', 495.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24084', 1, '2025-07-02', 2, 2, 'BOD', '2025-06-24 09:30', '2025-06-25 03:51', 692.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24084', 1, '2025-07-02', 2, 2, 'TSS', '2025-06-24 09:30', '2025-06-26 09:39', 312.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24085', 1, '2025-07-26', 1, 2, 'BOD', '2025-07-20 07:30', '2025-07-20 16:51', 727.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24085', 1, '2025-07-26', 1, 2, 'TSS', '2025-07-20 07:30', '2025-07-22 05:56', 417.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24086', 1, '2025-07-28', 3, 2, 'BOD', '2025-07-23 08:00', '2025-07-24 02:26', 827.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24086', 1, '2025-07-28', 3, 2, 'TSS', '2025-07-23 08:00', '2025-07-25 09:45', 443.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24087', 1, '2025-08-10', 1, 2, 'BOD', '2025-08-04 08:15', '2025-08-05 03:02', 668.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24087', 1, '2025-08-10', 1, 2, 'TSS', '2025-08-04 08:15', '2025-08-04 21:52', 362.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24088', 1, '2025-08-24', 2, 2, 'BOD', '2025-08-16 08:30', '2025-08-17 00:32', 911.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24088', 1, '2025-08-24', 2, 2, 'TSS', '2025-08-16 08:30', '2025-08-19 02:11', 451.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24089', 1, '2025-09-23', 3, 2, 'BOD', '2025-09-15 08:00', '2025-09-15 19:58', 614.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24089', 1, '2025-09-23', 3, 2, 'TSS', '2025-09-15 08:00', '2025-09-17 10:34', 437.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24090', 1, '2025-09-22', 3, 2, 'BOD', '2025-09-19 09:15', '2025-09-20 07:05', 915.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24090', 1, '2025-09-22', 3, 2, 'TSS', '2025-09-19 09:15', '2025-09-20 02:36', 395.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24091', 1, '2025-10-29', 3, 2, 'BOD', '2025-10-23 07:15', '2025-10-23 13:40', 683.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24091', 1, '2025-10-29', 3, 2, 'TSS', '2025-10-23 07:15', '2025-10-25 21:16', 368.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24092', 1, '2025-11-02', 1, 2, 'BOD', '2025-10-26 07:30', '2025-10-27 12:24', 859.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24092', 1, '2025-11-02', 1, 2, 'TSS', '2025-10-26 07:30', '2025-10-27 18:15', 336.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24093', 1, '2025-11-21', 3, 2, 'BOD', '2025-11-13 07:15', '2025-11-13 17:38', 590.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24093', 1, '2025-11-21', 3, 2, 'TSS', '2025-11-13 07:15', '2025-11-16 05:42', 472.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24094', 1, '2025-12-03', 1, 2, 'BOD', '2025-11-26 09:30', '2025-11-27 11:20', 705.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24094', 1, '2025-12-03', 1, 2, 'TSS', '2025-11-26 09:30', '2025-11-28 03:23', 460.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24095', 1, '2025-12-10', 2, 2, 'BOD', '2025-12-05 07:30', '2025-12-05 11:54', 882.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24095', 1, '2025-12-10', 2, 2, 'TSS', '2025-12-05 07:30', '2025-12-08 02:27', 330.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24096', 1, '2025-12-21', 2, 2, 'BOD', '2025-12-16 07:00', '2025-12-16 12:38', 704.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24096', 1, '2025-12-21', 2, 2, 'TSS', '2025-12-16 07:00', '2025-12-17 16:01', 327.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7025', 1, '2025-01-18', 2, 3, 'BOD', '2025-01-08 08:15', '2025-01-09 06:09', 2957.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7025', 1, '2025-01-18', 2, 3, 'TSS', '2025-01-08 08:15', '2025-01-11 01:10', 674.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7026', 1, '2025-02-05', 1, 3, 'BOD', '2025-01-20 09:15', '2025-01-20 14:43', 2955.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7026', 1, '2025-02-05', 1, 3, 'TSS', '2025-01-20 09:15', '2025-01-22 23:10', 717.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7027', 1, '2025-02-24', 1, 3, 'BOD', '2025-02-13 09:30', '2025-02-14 12:56', 2546.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7027', 1, '2025-02-24', 1, 3, 'TSS', '2025-02-13 09:30', '2025-02-13 18:55', 868.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7028', 1, '2025-03-10', 2, 3, 'BOD', '2025-02-23 07:30', '2025-02-24 00:27', 1814.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7028', 1, '2025-03-10', 2, 3, 'TSS', '2025-02-23 07:30', '2025-02-24 03:13', 951.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7029', 1, '2025-04-01', 2, 3, 'BOD', '2025-03-18 08:15', '2025-03-18 16:17', 2120.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7029', 1, '2025-04-01', 2, 3, 'TSS', '2025-03-18 08:15', '2025-03-19 19:22', 926.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7030', 1, '2025-04-07', 1, 3, 'BOD', '2025-03-24 09:30', '2025-03-25 06:04', 2366.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7030', 1, '2025-04-07', 1, 3, 'TSS', '2025-03-24 09:30', '2025-03-26 20:26', 657.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7031', 1, '2025-04-10', 3, 3, 'BOD', '2025-04-05 09:30', '2025-04-05 14:59', 3006.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7031', 1, '2025-04-10', 3, 3, 'TSS', '2025-04-05 09:30', '2025-04-06 19:47', 1048.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7032', 1, '2025-05-09', 1, 3, 'BOD', '2025-04-26 07:15', '2025-04-28 09:45', 1819.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7032', 1, '2025-05-09', 1, 3, 'TSS', '2025-04-26 07:15', '2025-04-29 02:32', 880.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7033', 1, '2025-05-22', 1, 3, 'BOD', '2025-05-09 08:00', '2025-05-09 18:11', 2829.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7033', 1, '2025-05-22', 1, 3, 'TSS', '2025-05-09 08:00', '2025-05-11 13:22', 730.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7034', 1, '2025-05-28', 3, 3, 'BOD', '2025-05-14 09:15', '2025-05-15 00:46', 2881.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7034', 1, '2025-05-28', 3, 3, 'TSS', '2025-05-14 09:15', '2025-05-15 19:00', 801.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7035', 1, '2025-06-23', 3, 3, 'BOD', '2025-06-06 07:30', '2025-06-06 17:49', 2559.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7035', 1, '2025-06-23', 3, 3, 'TSS', '2025-06-06 07:30', '2025-06-08 00:00', 702.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7036', 1, '2025-07-01', 2, 3, 'BOD', '2025-06-19 09:30', '2025-06-19 14:35', 2574.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7036', 1, '2025-07-01', 2, 3, 'TSS', '2025-06-19 09:30', '2025-06-21 13:05', 769.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7037', 1, '2025-07-20', 3, 3, 'BOD', '2025-07-06 07:15', '2025-07-06 21:43', 2789.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7037', 1, '2025-07-20', 3, 3, 'TSS', '2025-07-06 07:15', '2025-07-06 17:29', 897.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7038', 1, '2025-08-06', 2, 3, 'BOD', '2025-07-21 08:15', '2025-07-21 13:26', 2736.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7038', 1, '2025-08-06', 2, 3, 'TSS', '2025-07-21 08:15', '2025-07-22 21:03', 790.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7039', 1, '2025-08-24', 1, 3, 'BOD', '2025-08-16 08:30', '2025-08-16 15:23', 2192.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7039', 1, '2025-08-24', 1, 3, 'TSS', '2025-08-16 08:30', '2025-08-16 20:30', 1081.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7040', 1, '2025-09-01', 1, 3, 'BOD', '2025-08-25 09:00', '2025-08-26 02:23', 3080.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7040', 1, '2025-09-01', 1, 3, 'TSS', '2025-08-25 09:00', '2025-08-25 16:22', 1075.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7041', 1, '2025-09-13', 2, 3, 'BOD', '2025-09-04 07:15', '2025-09-05 10:11', 1876.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7041', 1, '2025-09-13', 2, 3, 'TSS', '2025-09-04 07:15', '2025-09-04 22:16', 865.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7042', 1, '2025-09-30', 3, 3, 'BOD', '2025-09-17 09:30', '2025-09-17 19:27', 2000.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7042', 1, '2025-09-30', 3, 3, 'TSS', '2025-09-17 09:30', '2025-09-20 07:21', 756.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7043', 1, '2025-10-27', 2, 3, 'BOD', '2025-10-14 08:00', '2025-10-15 01:22', 2771.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7043', 1, '2025-10-27', 2, 3, 'TSS', '2025-10-14 08:00', '2025-10-16 07:51', 983.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7044', 1, '2025-10-29', 1, 3, 'BOD', '2025-10-18 09:15', '2025-10-19 14:22', 2412.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7044', 1, '2025-10-29', 1, 3, 'TSS', '2025-10-18 09:15', '2025-10-20 12:22', 807.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7045', 1, '2025-11-20', 1, 3, 'BOD', '2025-11-04 09:15', '2025-11-05 06:18', 1828.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7045', 1, '2025-11-20', 1, 3, 'TSS', '2025-11-04 09:15', '2025-11-06 05:34', 895.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7046', 1, '2025-11-26', 3, 3, 'BOD', '2025-11-16 09:30', '2025-11-16 13:31', 1856.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7046', 1, '2025-11-26', 3, 3, 'TSS', '2025-11-16 09:30', '2025-11-17 12:02', 961.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7047', 1, '2025-12-25', 1, 3, 'BOD', '2025-12-12 09:30', '2025-12-12 15:22', 2313.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7047', 1, '2025-12-25', 1, 3, 'TSS', '2025-12-12 09:30', '2025-12-13 14:00', 830.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7048', 1, '2026-01-07', 3, 3, 'BOD', '2025-12-23 07:15', '2025-12-23 20:27', 2212.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7048', 1, '2026-01-07', 3, 3, 'TSS', '2025-12-23 07:15', '2025-12-24 05:19', 944.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24133', 1, '2025-01-11', 1, 4, 'BOD', '2025-01-07 08:15', '2025-01-08 00:53', 1639.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24133', 1, '2025-01-11', 1, 4, 'TSS', '2025-01-07 08:15', '2025-01-08 06:13', 875.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24134', 1, '2025-01-20', 3, 4, 'BOD', '2025-01-12 07:15', '2025-01-12 16:01', 1328.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24134', 1, '2025-01-20', 3, 4, 'TSS', '2025-01-12 07:15', '2025-01-14 12:37', 1157.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24135', 1, '2025-01-21', 1, 4, 'BOD', '2025-01-16 07:30', '2025-01-16 22:43', 1717.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24135', 1, '2025-01-21', 1, 4, 'TSS', '2025-01-16 07:30', '2025-01-18 21:47', 1168.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24136', 1, '2025-02-16', 3, 4, 'BOD', '2025-02-07 07:30', '2025-02-07 23:54', 1136.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24136', 1, '2025-02-16', 3, 4, 'TSS', '2025-02-07 07:30', '2025-02-10 05:21', 887.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24137', 1, '2025-02-14', 2, 4, 'BOD', '2025-02-11 09:30', '2025-02-12 02:59', 1543.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24137', 1, '2025-02-14', 2, 4, 'TSS', '2025-02-11 09:30', '2025-02-11 18:31', 823.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24138', 1, '2025-02-19', 3, 4, 'BOD', '2025-02-14 08:00', '2025-02-15 06:21', 1080.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24138', 1, '2025-02-19', 3, 4, 'TSS', '2025-02-14 08:00', '2025-02-17 03:50', 1039.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24139', 1, '2025-03-11', 1, 4, 'BOD', '2025-03-07 08:15', '2025-03-08 09:50', 1643.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24139', 1, '2025-03-11', 1, 4, 'TSS', '2025-03-07 08:15', '2025-03-08 22:36', 894.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24140', 1, '2025-03-12', 2, 4, 'BOD', '2025-03-08 08:30', '2025-03-10 18:09', 1347.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24140', 1, '2025-03-12', 2, 4, 'TSS', '2025-03-08 08:30', '2025-03-08 22:50', 763.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24141', 1, '2025-03-24', 2, 4, 'BOD', '2025-03-18 08:30', '2025-03-19 04:26', 1480.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24141', 1, '2025-03-24', 2, 4, 'TSS', '2025-03-18 08:30', '2025-03-19 02:38', 735.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24142', 1, '2025-04-06', 3, 4, 'BOD', '2025-04-03 09:30', '2025-04-04 10:45', 1436.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24142', 1, '2025-04-06', 3, 4, 'TSS', '2025-04-03 09:30', '2025-04-04 18:43', 853.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24143', 1, '2025-04-25', 1, 4, 'BOD', '2025-04-18 08:15', '2025-04-19 10:41', 1541.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24143', 1, '2025-04-25', 1, 4, 'TSS', '2025-04-18 08:15', '2025-04-19 10:01', 1204.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24144', 1, '2025-05-03', 3, 4, 'BOD', '2025-04-26 07:15', '2025-04-26 19:09', 1724.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24144', 1, '2025-05-03', 3, 4, 'TSS', '2025-04-26 07:15', '2025-04-27 08:31', 747.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24145', 1, '2025-05-16', 2, 4, 'BOD', '2025-05-08 07:30', '2025-05-09 09:53', 1359.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24145', 1, '2025-05-16', 2, 4, 'TSS', '2025-05-08 07:30', '2025-05-10 11:29', 1018.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24146', 1, '2025-05-16', 3, 4, 'BOD', '2025-05-09 08:15', '2025-05-10 03:03', 1080.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24146', 1, '2025-05-16', 3, 4, 'TSS', '2025-05-09 08:15', '2025-05-10 14:10', 785.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24147', 1, '2025-05-25', 3, 4, 'BOD', '2025-05-18 08:15', '2025-05-18 15:23', 1702.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24147', 1, '2025-05-25', 3, 4, 'TSS', '2025-05-18 08:15', '2025-05-20 07:57', 813.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24148', 1, '2025-06-11', 2, 4, 'BOD', '2025-06-08 07:00', '2025-06-08 20:53', 1735.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24148', 1, '2025-06-11', 2, 4, 'TSS', '2025-06-08 07:00', '2025-06-09 22:32', 1147.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24149', 1, '2025-06-27', 1, 4, 'BOD', '2025-06-23 07:00', '2025-06-23 15:57', 1415.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24149', 1, '2025-06-27', 1, 4, 'TSS', '2025-06-23 07:00', '2025-06-25 21:51', 896.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24150', 1, '2025-07-03', 1, 4, 'BOD', '2025-06-25 08:15', '2025-06-26 01:00', 1692.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24150', 1, '2025-07-03', 1, 4, 'TSS', '2025-06-25 08:15', '2025-06-27 23:28', 1241.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24151', 1, '2025-07-18', 1, 4, 'BOD', '2025-07-14 09:15', '2025-07-15 06:48', 1118.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24151', 1, '2025-07-18', 1, 4, 'TSS', '2025-07-14 09:15', '2025-07-16 19:14', 957.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24152', 1, '2025-07-24', 3, 4, 'BOD', '2025-07-17 09:15', '2025-07-18 12:16', 1739.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24152', 1, '2025-07-24', 3, 4, 'TSS', '2025-07-17 09:15', '2025-07-18 05:12', 816.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24153', 1, '2025-08-01', 3, 4, 'BOD', '2025-07-25 08:15', '2025-07-26 10:20', 1129.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24153', 1, '2025-08-01', 3, 4, 'TSS', '2025-07-25 08:15', '2025-07-28 02:34', 1107.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24154', 1, '2025-08-11', 1, 4, 'BOD', '2025-08-05 07:30', '2025-08-05 18:35', 1767.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24154', 1, '2025-08-11', 1, 4, 'TSS', '2025-08-05 07:30', '2025-08-07 00:33', 1256.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24155', 1, '2025-08-21', 1, 4, 'BOD', '2025-08-16 09:00', '2025-08-17 04:25', 1780.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24155', 1, '2025-08-21', 1, 4, 'TSS', '2025-08-16 09:00', '2025-08-19 01:45', 971.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24156', 1, '2025-08-23', 3, 4, 'BOD', '2025-08-18 07:00', '2025-08-19 02:04', 1708.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24156', 1, '2025-08-23', 3, 4, 'TSS', '2025-08-18 07:00', '2025-08-20 07:11', 830.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24157', 1, '2025-09-22', 1, 4, 'BOD', '2025-09-14 08:15', '2025-09-14 16:22', 1594.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24157', 1, '2025-09-22', 1, 4, 'TSS', '2025-09-14 08:15', '2025-09-16 11:50', 1106.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24158', 1, '2025-09-26', 1, 4, 'BOD', '2025-09-20 07:00', '2025-09-20 13:23', 1163.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24158', 1, '2025-09-26', 1, 4, 'TSS', '2025-09-20 07:00', '2025-09-23 04:25', 771.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24159', 1, '2025-09-28', 2, 4, 'BOD', '2025-09-22 08:00', '2025-09-23 09:00', 1262.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24159', 1, '2025-09-28', 2, 4, 'TSS', '2025-09-22 08:00', '2025-09-23 20:50', 904.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24160', 1, '2025-10-09', 2, 4, 'BOD', '2025-10-06 07:15', '2025-10-07 05:46', 1659.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24160', 1, '2025-10-09', 2, 4, 'TSS', '2025-10-06 07:15', '2025-10-07 14:22', 917.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24161', 1, '2025-10-11', 3, 4, 'BOD', '2025-10-07 09:15', '2025-10-07 23:44', 1373.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24161', 1, '2025-10-11', 3, 4, 'TSS', '2025-10-07 09:15', '2025-10-08 19:05', 745.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24162', 1, '2025-10-14', 1, 4, 'BOD', '2025-10-11 08:00', '2025-10-11 22:26', 1607.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24162', 1, '2025-10-14', 1, 4, 'TSS', '2025-10-11 08:00', '2025-10-12 19:59', 774.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24163', 1, '2025-11-18', 3, 4, 'BOD', '2025-11-10 09:30', '2025-11-11 04:58', 1522.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24163', 1, '2025-11-18', 3, 4, 'TSS', '2025-11-10 09:30', '2025-11-13 07:37', 823.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24164', 1, '2025-11-23', 3, 4, 'BOD', '2025-11-21 08:00', '2025-11-21 13:39', 1206.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24164', 1, '2025-11-23', 3, 4, 'TSS', '2025-11-21 08:00', '2025-11-21 17:48', 1132.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24165', 1, '2025-12-03', 2, 4, 'BOD', '2025-11-26 08:30', '2025-11-26 17:52', 1262.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24165', 1, '2025-12-03', 2, 4, 'TSS', '2025-11-26 08:30', '2025-11-27 20:11', 860.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24166', 1, '2025-12-15', 1, 4, 'BOD', '2025-12-12 07:00', '2025-12-12 21:05', 1689.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24166', 1, '2025-12-15', 1, 4, 'TSS', '2025-12-12 07:00', '2025-12-12 18:01', 1094.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24167', 1, '2025-12-17', 3, 4, 'BOD', '2025-12-14 09:00', '2025-12-15 13:49', 1604.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24167', 1, '2025-12-17', 3, 4, 'TSS', '2025-12-14 09:00', '2025-12-15 05:13', 1150.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24168', 1, '2025-12-24', 3, 4, 'BOD', '2025-12-19 07:15', '2025-12-19 17:32', 1116.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24168', 1, '2025-12-24', 3, 4, 'TSS', '2025-12-19 07:15', '2025-12-21 02:50', 1006.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24193', 1, '2025-01-29', 1, 5, 'BOD', '2025-01-22 09:15', '2025-01-23 09:15', 1037.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24193', 1, '2025-01-29', 1, 5, 'TSS', '2025-01-22 09:15', '2025-01-22 21:47', 676.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24194', 1, '2025-01-31', 3, 5, 'BOD', '2025-01-23 07:00', '2025-01-23 15:31', 924.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24194', 1, '2025-01-31', 3, 5, 'TSS', '2025-01-23 07:00', '2025-01-26 04:45', 726.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24195', 1, '2025-02-12', 2, 5, 'BOD', '2025-02-05 09:30', '2025-02-06 03:57', 1111.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24195', 1, '2025-02-12', 2, 5, 'TSS', '2025-02-05 09:30', '2025-02-08 06:52', 702.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24196', 1, '2025-03-02', 2, 5, 'BOD', '2025-02-24 07:00', '2025-02-25 02:47', 1090.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24196', 1, '2025-03-02', 2, 5, 'TSS', '2025-02-24 07:00', '2025-02-26 23:54', 548.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24197', 1, '2025-03-22', 2, 5, 'BOD', '2025-03-17 09:00', '2025-03-17 14:53', 968.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24197', 1, '2025-03-22', 2, 5, 'TSS', '2025-03-17 09:00', '2025-03-19 01:09', 732.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24198', 1, '2025-04-01', 1, 5, 'BOD', '2025-03-26 09:15', '2025-03-26 22:55', 763.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24198', 1, '2025-04-01', 1, 5, 'TSS', '2025-03-26 09:15', '2025-03-29 08:36', 591.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24199', 1, '2025-04-10', 2, 5, 'BOD', '2025-04-06 08:15', '2025-04-06 23:23', 993.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24199', 1, '2025-04-10', 2, 5, 'TSS', '2025-04-06 08:15', '2025-04-07 13:44', 671.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24200', 1, '2025-04-16', 3, 5, 'BOD', '2025-04-08 07:15', '2025-04-08 12:03', 1065.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24200', 1, '2025-04-16', 3, 5, 'TSS', '2025-04-08 07:15', '2025-04-11 00:02', 643.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24201', 1, '2025-05-15', 2, 5, 'BOD', '2025-05-11 08:30', '2025-05-12 11:22', 1164.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24201', 1, '2025-05-15', 2, 5, 'TSS', '2025-05-11 08:30', '2025-05-11 19:10', 771.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24202', 1, '2025-05-23', 3, 5, 'BOD', '2025-05-16 07:30', '2025-05-16 20:01', 1011.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24202', 1, '2025-05-23', 3, 5, 'TSS', '2025-05-16 07:30', '2025-05-18 06:24', 816.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24203', 1, '2025-06-19', 2, 5, 'BOD', '2025-06-16 09:30', '2025-06-17 09:35', 889.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24203', 1, '2025-06-19', 2, 5, 'TSS', '2025-06-16 09:30', '2025-06-17 05:31', 612.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24204', 1, '2025-07-04', 1, 5, 'BOD', '2025-06-26 08:00', '2025-06-26 22:58', 940.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24204', 1, '2025-07-04', 1, 5, 'TSS', '2025-06-26 08:00', '2025-06-28 02:22', 693.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24205', 1, '2025-07-20', 2, 5, 'BOD', '2025-07-13 09:00', '2025-07-13 21:52', 1118.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24205', 1, '2025-07-20', 2, 5, 'TSS', '2025-07-13 09:00', '2025-07-16 05:51', 851.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24206', 1, '2025-07-20', 2, 5, 'BOD', '2025-07-17 07:30', '2025-07-18 06:54', 924.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24206', 1, '2025-07-20', 2, 5, 'TSS', '2025-07-17 07:30', '2025-07-18 07:30', 729.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24207', 1, '2025-09-02', 3, 5, 'BOD', '2025-08-25 08:00', '2025-08-26 09:12', 1015.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24207', 1, '2025-09-02', 3, 5, 'TSS', '2025-08-25 08:00', '2025-08-27 18:02', 663.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24208', 1, '2025-09-02', 2, 5, 'BOD', '2025-08-26 09:00', '2025-08-26 13:09', 1063.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24208', 1, '2025-09-02', 2, 5, 'TSS', '2025-08-26 09:00', '2025-08-28 14:38', 582.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24209', 1, '2025-09-10', 1, 5, 'BOD', '2025-09-06 07:00', '2025-09-06 22:18', 1084.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24209', 1, '2025-09-10', 1, 5, 'TSS', '2025-09-06 07:00', '2025-09-08 10:23', 625.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24210', 1, '2025-09-21', 3, 5, 'BOD', '2025-09-15 09:15', '2025-09-15 15:47', 1028.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24210', 1, '2025-09-21', 3, 5, 'TSS', '2025-09-15 09:15', '2025-09-15 15:48', 642.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24211', 1, '2025-10-13', 3, 5, 'BOD', '2025-10-06 08:30', '2025-10-07 13:31', 706.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24211', 1, '2025-10-13', 3, 5, 'TSS', '2025-10-06 08:30', '2025-10-08 09:49', 796.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24212', 1, '2025-10-30', 2, 5, 'BOD', '2025-10-23 08:30', '2025-10-23 18:13', 921.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24212', 1, '2025-10-30', 2, 5, 'TSS', '2025-10-23 08:30', '2025-10-24 02:40', 730.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24213', 1, '2025-11-15', 3, 5, 'BOD', '2025-11-08 07:15', '2025-11-09 02:01', 846.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24213', 1, '2025-11-15', 3, 5, 'TSS', '2025-11-08 07:15', '2025-11-10 05:23', 812.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24214', 1, '2025-11-29', 3, 5, 'BOD', '2025-11-23 08:15', '2025-11-23 21:17', 867.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24214', 1, '2025-11-29', 3, 5, 'TSS', '2025-11-23 08:15', '2025-11-25 18:55', 555.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24215', 1, '2025-12-09', 3, 5, 'BOD', '2025-12-05 07:00', '2025-12-05 22:36', 1035.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24215', 1, '2025-12-09', 3, 5, 'TSS', '2025-12-05 07:00', '2025-12-06 01:11', 610.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24216', 1, '2025-12-28', 3, 5, 'BOD', '2025-12-21 09:15', '2025-12-22 01:53', 700.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24216', 1, '2025-12-28', 3, 5, 'TSS', '2025-12-21 09:15', '2025-12-23 23:01', 740.4, @qa);
CALL sp_add_lab_result(2, 'PA-51037', 1, '2025-01-26', 3, 6, 'BOD', '2025-01-14 08:30', '2025-01-15 02:13', 1560.0, @qa);
CALL sp_add_lab_result(2, 'PA-51037', 1, '2025-01-26', 3, 6, 'TSS', '2025-01-14 08:30', '2025-01-14 22:52', 546.2, @qa);
CALL sp_add_lab_result(2, 'PA-51038', 1, '2025-01-23', 3, 6, 'BOD', '2025-01-17 07:15', '2025-01-17 20:52', 1935.8, @qa);
CALL sp_add_lab_result(2, 'PA-51038', 1, '2025-01-23', 3, 6, 'TSS', '2025-01-17 07:15', '2025-01-18 19:24', 489.7, @qa);
CALL sp_add_lab_result(2, 'PA-51039', 1, '2025-01-30', 2, 6, 'BOD', '2025-01-18 08:15', '2025-01-18 21:07', 1398.1, @qa);
CALL sp_add_lab_result(2, 'PA-51039', 1, '2025-01-30', 2, 6, 'TSS', '2025-01-18 08:15', '2025-01-21 01:43', 438.6, @qa);
CALL sp_add_lab_result(2, 'PA-51040', 1, '2025-02-10', 2, 6, 'BOD', '2025-02-03 09:15', '2025-02-03 23:01', 1579.4, @qa);
CALL sp_add_lab_result(2, 'PA-51040', 1, '2025-02-10', 2, 6, 'TSS', '2025-02-03 09:15', '2025-02-04 05:26', 667.1, @qa);
CALL sp_add_lab_result(2, 'PA-51041', 1, '2025-02-24', 3, 6, 'BOD', '2025-02-11 07:00', '2025-02-12 05:56', 1720.6, @qa);
CALL sp_add_lab_result(2, 'PA-51041', 1, '2025-02-24', 3, 6, 'TSS', '2025-02-11 07:00', '2025-02-13 06:34', 507.3, @qa);
CALL sp_add_lab_result(2, 'PA-51042', 1, '2025-03-01', 1, 6, 'BOD', '2025-02-22 07:15', '2025-02-22 13:56', 1559.8, @qa);
CALL sp_add_lab_result(2, 'PA-51042', 1, '2025-03-01', 1, 6, 'TSS', '2025-02-22 07:15', '2025-02-23 01:43', 445.2, @qa);
CALL sp_add_lab_result(2, 'PA-51043', 1, '2025-03-22', 1, 6, 'BOD', '2025-03-07 08:30', '2025-03-08 05:20', 1388.2, @qa);
CALL sp_add_lab_result(2, 'PA-51043', 1, '2025-03-22', 1, 6, 'TSS', '2025-03-07 08:30', '2025-03-10 00:04', 629.4, @qa);
CALL sp_add_lab_result(2, 'PA-51044', 1, '2025-03-20', 1, 6, 'BOD', '2025-03-08 07:00', '2025-03-09 09:41', 1935.6, @qa);
CALL sp_add_lab_result(2, 'PA-51044', 1, '2025-03-20', 1, 6, 'TSS', '2025-03-08 07:00', '2025-03-09 07:21', 581.5, @qa);
CALL sp_add_lab_result(2, 'PA-51045', 1, '2025-03-15', 1, 6, 'BOD', '2025-03-10 07:30', '2025-03-10 21:21', 1712.3, @qa);
CALL sp_add_lab_result(2, 'PA-51045', 1, '2025-03-15', 1, 6, 'TSS', '2025-03-10 07:30', '2025-03-10 23:02', 646.0, @qa);
CALL sp_add_lab_result(2, 'PA-51046', 1, '2025-04-18', 3, 6, 'BOD', '2025-04-06 07:15', '2025-04-07 13:00', 1783.4, @qa);
CALL sp_add_lab_result(2, 'PA-51046', 1, '2025-04-18', 3, 6, 'TSS', '2025-04-06 07:15', '2025-04-08 15:13', 514.9, @qa);
CALL sp_add_lab_result(2, 'PA-51047', 1, '2025-04-17', 1, 6, 'BOD', '2025-04-11 08:00', '2025-04-12 07:53', 1368.6, @qa);
CALL sp_add_lab_result(2, 'PA-51047', 1, '2025-04-17', 1, 6, 'TSS', '2025-04-11 08:00', '2025-04-12 17:11', 585.9, @qa);
CALL sp_add_lab_result(2, 'PA-51048', 1, '2025-04-29', 1, 6, 'BOD', '2025-04-22 07:15', '2025-04-23 04:06', 1245.9, @qa);
CALL sp_add_lab_result(2, 'PA-51048', 1, '2025-04-29', 1, 6, 'TSS', '2025-04-22 07:15', '2025-04-23 23:04', 660.0, @qa);
CALL sp_add_lab_result(2, 'PA-51049', 1, '2025-05-14', 1, 6, 'BOD', '2025-05-03 08:00', '2025-05-03 20:08', 1774.2, @qa);
CALL sp_add_lab_result(2, 'PA-51049', 1, '2025-05-14', 1, 6, 'TSS', '2025-05-03 08:00', '2025-05-03 20:25', 500.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24217', 1, '2025-05-09', 1, 6, 'BOD', '2025-05-06 08:00', '2025-05-06 15:13', 1859.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24217', 1, '2025-05-09', 1, 6, 'TSS', '2025-05-06 08:00', '2025-05-06 20:30', 621.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24218', 1, '2025-05-15', 2, 6, 'BOD', '2025-05-07 08:15', '2025-05-07 18:53', 1243.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24218', 1, '2025-05-15', 2, 6, 'TSS', '2025-05-07 08:15', '2025-05-09 13:17', 661.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24219', 1, '2025-06-10', 3, 6, 'BOD', '2025-06-06 09:30', '2025-06-07 06:23', 1528.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24219', 1, '2025-06-10', 3, 6, 'TSS', '2025-06-06 09:30', '2025-06-07 01:56', 477.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24220', 1, '2025-06-14', 3, 6, 'BOD', '2025-06-09 07:15', '2025-06-10 09:33', 2053.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24220', 1, '2025-06-14', 3, 6, 'TSS', '2025-06-09 07:15', '2025-06-10 20:46', 608.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24221', 1, '2025-06-22', 1, 6, 'BOD', '2025-06-17 08:15', '2025-06-18 04:39', 1264.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24221', 1, '2025-06-22', 1, 6, 'TSS', '2025-06-17 08:15', '2025-06-20 04:49', 717.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24222', 1, '2025-07-12', 1, 6, 'BOD', '2025-07-06 07:30', '2025-07-07 13:23', 1961.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24222', 1, '2025-07-12', 1, 6, 'TSS', '2025-07-06 07:30', '2025-07-09 03:59', 638.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24223', 1, '2025-07-26', 3, 6, 'BOD', '2025-07-20 08:00', '2025-07-22 14:58', 1710.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24223', 1, '2025-07-26', 3, 6, 'TSS', '2025-07-20 08:00', '2025-07-21 09:45', 630.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24224', 1, '2025-07-27', 3, 6, 'BOD', '2025-07-24 09:15', '2025-07-25 09:17', 1327.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24224', 1, '2025-07-27', 3, 6, 'TSS', '2025-07-24 09:15', '2025-07-24 17:54', 684.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24225', 1, '2025-08-20', 2, 6, 'BOD', '2025-08-16 08:30', '2025-08-17 13:15', 1868.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24225', 1, '2025-08-20', 2, 6, 'TSS', '2025-08-16 08:30', '2025-08-16 20:17', 555.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24226', 1, '2025-08-24', 3, 6, 'BOD', '2025-08-21 09:30', '2025-08-22 05:37', 1971.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24226', 1, '2025-08-24', 3, 6, 'TSS', '2025-08-21 09:30', '2025-08-22 03:28', 686.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24227', 1, '2025-08-25', 3, 6, 'BOD', '2025-08-22 08:00', '2025-08-23 02:44', 1505.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24227', 1, '2025-08-25', 3, 6, 'TSS', '2025-08-22 08:00', '2025-08-22 15:51', 681.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24228', 1, '2025-09-17', 2, 6, 'BOD', '2025-09-09 07:00', '2025-09-10 11:02', 1907.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24228', 1, '2025-09-17', 2, 6, 'TSS', '2025-09-09 07:00', '2025-09-11 19:15', 600.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24229', 1, '2025-09-14', 1, 6, 'BOD', '2025-09-10 07:30', '2025-09-11 01:09', 1410.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24229', 1, '2025-09-14', 1, 6, 'TSS', '2025-09-10 07:30', '2025-09-12 10:23', 483.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24230', 1, '2025-09-26', 1, 6, 'BOD', '2025-09-19 08:00', '2025-09-20 01:15', 1288.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24230', 1, '2025-09-26', 1, 6, 'TSS', '2025-09-19 08:00', '2025-09-21 20:45', 469.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24231', 1, '2025-10-22', 3, 6, 'BOD', '2025-10-15 07:15', '2025-10-15 15:07', 1609.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24231', 1, '2025-10-22', 3, 6, 'TSS', '2025-10-15 07:15', '2025-10-18 05:14', 625.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24232', 1, '2025-10-21', 2, 6, 'BOD', '2025-10-18 07:15', '2025-10-18 19:30', 2012.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24232', 1, '2025-10-21', 2, 6, 'TSS', '2025-10-18 07:15', '2025-10-19 01:20', 602.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24233', 1, '2025-10-24', 3, 6, 'BOD', '2025-10-21 08:00', '2025-10-22 06:15', 1919.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24233', 1, '2025-10-24', 3, 6, 'TSS', '2025-10-21 08:00', '2025-10-22 14:37', 450.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24234', 1, '2025-11-06', 1, 6, 'BOD', '2025-11-03 07:00', '2025-11-04 00:05', 1948.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24234', 1, '2025-11-06', 1, 6, 'TSS', '2025-11-03 07:00', '2025-11-04 12:29', 654.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24235', 1, '2025-11-29', 1, 6, 'BOD', '2025-11-22 08:15', '2025-11-23 07:12', 1562.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24235', 1, '2025-11-29', 1, 6, 'TSS', '2025-11-22 08:15', '2025-11-24 05:40', 666.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24236', 1, '2025-11-29', 1, 6, 'BOD', '2025-11-24 07:15', '2025-11-24 15:00', 1557.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24236', 1, '2025-11-29', 1, 6, 'TSS', '2025-11-24 07:15', '2025-11-26 07:04', 569.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24237', 1, '2025-12-13', 1, 6, 'BOD', '2025-12-06 09:30', '2025-12-07 02:26', 1459.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24237', 1, '2025-12-13', 1, 6, 'TSS', '2025-12-06 09:30', '2025-12-08 00:18', 496.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24238', 1, '2025-12-12', 3, 6, 'BOD', '2025-12-07 09:00', '2025-12-07 16:01', 1799.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24238', 1, '2025-12-12', 3, 6, 'TSS', '2025-12-07 09:00', '2025-12-09 08:33', 469.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24239', 1, '2025-12-15', 2, 6, 'BOD', '2025-12-11 09:30', '2025-12-12 03:01', 1704.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24239', 1, '2025-12-15', 2, 6, 'TSS', '2025-12-11 09:30', '2025-12-13 03:11', 508.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7073', 1, '2025-01-17', 1, 7, 'BOD', '2025-01-13 09:15', '2025-01-13 16:21', 1400.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7073', 1, '2025-01-17', 1, 7, 'TSS', '2025-01-13 09:15', '2025-01-13 20:24', 502.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7074', 1, '2025-01-30', 3, 7, 'BOD', '2025-01-19 07:30', '2025-01-19 21:58', 1548.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7074', 1, '2025-01-30', 3, 7, 'TSS', '2025-01-19 07:30', '2025-01-21 18:07', 491.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7075', 1, '2025-02-22', 3, 7, 'BOD', '2025-02-07 07:00', '2025-02-07 20:54', 1124.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7075', 1, '2025-02-22', 3, 7, 'TSS', '2025-02-07 07:00', '2025-02-09 20:28', 426.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7076', 1, '2025-03-02', 3, 7, 'BOD', '2025-02-14 07:30', '2025-02-16 14:22', 1419.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7076', 1, '2025-03-02', 3, 7, 'TSS', '2025-02-14 07:30', '2025-02-15 12:31', 401.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7077', 1, '2025-03-21', 3, 7, 'BOD', '2025-03-06 08:00', '2025-03-06 21:04', 1671.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7077', 1, '2025-03-21', 3, 7, 'TSS', '2025-03-06 08:00', '2025-03-07 18:12', 458.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7078', 1, '2025-03-27', 3, 7, 'BOD', '2025-03-17 09:15', '2025-03-17 19:50', 1465.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7078', 1, '2025-03-27', 3, 7, 'TSS', '2025-03-17 09:15', '2025-03-19 07:21', 594.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7079', 1, '2025-04-14', 3, 7, 'BOD', '2025-04-04 09:30', '2025-04-05 10:42', 1265.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7079', 1, '2025-04-14', 3, 7, 'TSS', '2025-04-04 09:30', '2025-04-04 18:47', 473.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7080', 1, '2025-04-30', 2, 7, 'BOD', '2025-04-16 08:15', '2025-04-16 17:05', 1080.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7080', 1, '2025-04-30', 2, 7, 'TSS', '2025-04-16 08:15', '2025-04-17 23:29', 432.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7081', 1, '2025-05-28', 2, 7, 'BOD', '2025-05-13 08:00', '2025-05-14 13:41', 1678.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7081', 1, '2025-05-28', 2, 7, 'TSS', '2025-05-13 08:00', '2025-05-15 02:27', 452.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7082', 1, '2025-05-31', 1, 7, 'BOD', '2025-05-23 07:00', '2025-05-23 15:33', 1759.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7082', 1, '2025-05-31', 1, 7, 'TSS', '2025-05-23 07:00', '2025-05-24 02:18', 576.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7083', 1, '2025-06-29', 3, 7, 'BOD', '2025-06-17 09:00', '2025-06-18 06:44', 1409.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7083', 1, '2025-06-29', 3, 7, 'TSS', '2025-06-17 09:00', '2025-06-18 17:32', 543.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7084', 1, '2025-07-08', 1, 7, 'BOD', '2025-06-21 08:00', '2025-06-21 12:17', 1414.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7084', 1, '2025-07-08', 1, 7, 'TSS', '2025-06-21 08:00', '2025-06-23 00:17', 475.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7085', 1, '2025-07-18', 1, 7, 'BOD', '2025-07-06 09:30', '2025-07-06 17:16', 1505.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7085', 1, '2025-07-18', 1, 7, 'TSS', '2025-07-06 09:30', '2025-07-07 13:07', 547.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7086', 1, '2025-07-23', 3, 7, 'BOD', '2025-07-14 09:00', '2025-07-15 03:47', 1659.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7086', 1, '2025-07-23', 3, 7, 'TSS', '2025-07-14 09:00', '2025-07-16 08:49', 452.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7087', 1, '2025-08-26', 3, 7, 'BOD', '2025-08-17 09:30', '2025-08-18 13:21', 1344.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7087', 1, '2025-08-26', 3, 7, 'TSS', '2025-08-17 09:30', '2025-08-19 19:22', 477.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7088', 1, '2025-09-01', 3, 7, 'BOD', '2025-08-18 07:15', '2025-08-19 06:51', 1173.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7088', 1, '2025-09-01', 3, 7, 'TSS', '2025-08-18 07:15', '2025-08-19 10:28', 440.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7089', 1, '2025-09-14', 1, 7, 'BOD', '2025-09-03 09:15', '2025-09-04 13:52', 1757.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7089', 1, '2025-09-14', 1, 7, 'TSS', '2025-09-03 09:15', '2025-09-04 08:25', 478.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7090', 1, '2025-10-04', 3, 7, 'BOD', '2025-09-24 07:15', '2025-09-25 04:03', 1233.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7090', 1, '2025-10-04', 3, 7, 'TSS', '2025-09-24 07:15', '2025-09-27 01:32', 649.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7091', 1, '2025-10-20', 2, 7, 'BOD', '2025-10-07 07:00', '2025-10-08 08:57', 1510.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7091', 1, '2025-10-20', 2, 7, 'TSS', '2025-10-07 07:00', '2025-10-09 18:26', 584.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7092', 1, '2025-10-22', 3, 7, 'BOD', '2025-10-08 07:00', '2025-10-08 22:13', 1692.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7092', 1, '2025-10-22', 3, 7, 'TSS', '2025-10-08 07:00', '2025-10-10 18:26', 604.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7093', 1, '2025-12-07', 2, 7, 'BOD', '2025-11-21 09:00', '2025-11-21 23:52', 1324.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7093', 1, '2025-12-07', 2, 7, 'TSS', '2025-11-21 09:00', '2025-11-23 10:01', 587.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7094', 1, '2025-12-10', 2, 7, 'BOD', '2025-11-25 09:30', '2025-11-26 11:43', 1459.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7094', 1, '2025-12-10', 2, 7, 'TSS', '2025-11-25 09:30', '2025-11-27 11:15', 438.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7095', 1, '2025-12-15', 2, 7, 'BOD', '2025-12-04 07:30', '2025-12-05 08:11', 1329.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7095', 1, '2025-12-15', 2, 7, 'TSS', '2025-12-04 07:30', '2025-12-05 19:03', 432.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7096', 1, '2025-12-18', 3, 7, 'BOD', '2025-12-07 09:30', '2025-12-08 00:22', 1317.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7096', 1, '2025-12-18', 3, 7, 'TSS', '2025-12-07 09:30', '2025-12-09 11:54', 446.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7121', 1, '2025-01-26', 3, 8, 'BOD', '2025-01-19 07:15', '2025-01-19 12:16', 503.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7121', 1, '2025-01-26', 3, 8, 'TSS', '2025-01-19 07:15', '2025-01-20 12:19', 287.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7122', 1, '2025-02-03', 1, 8, 'BOD', '2025-01-26 08:00', '2025-01-27 02:36', 393.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7122', 1, '2025-02-03', 1, 8, 'TSS', '2025-01-26 08:00', '2025-01-27 22:43', 320.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7123', 1, '2025-02-25', 3, 8, 'BOD', '2025-02-09 08:30', '2025-02-09 14:37', 539.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7123', 1, '2025-02-25', 3, 8, 'TSS', '2025-02-09 08:30', '2025-02-11 11:04', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7124', 1, '2025-03-05', 3, 8, 'BOD', '2025-02-19 08:00', '2025-02-19 19:01', 425.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7124', 1, '2025-03-05', 3, 8, 'TSS', '2025-02-19 08:00', '2025-02-21 01:28', 375.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7125', 1, '2025-04-06', 3, 8, 'BOD', '2025-03-21 09:00', '2025-03-22 03:00', 396.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7125', 1, '2025-04-06', 3, 8, 'TSS', '2025-03-21 09:00', '2025-03-22 03:17', 402.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7126', 1, '2025-04-03', 1, 8, 'BOD', '2025-03-25 08:00', '2025-03-27 10:14', 496.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7126', 1, '2025-04-03', 1, 8, 'TSS', '2025-03-25 08:00', '2025-03-27 20:36', 425.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7127', 1, '2025-04-16', 3, 8, 'BOD', '2025-04-05 08:15', '2025-04-06 13:01', 370.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7127', 1, '2025-04-16', 3, 8, 'TSS', '2025-04-05 08:15', '2025-04-07 17:44', 267.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7128', 1, '2025-04-15', 2, 8, 'BOD', '2025-04-07 09:30', '2025-04-08 03:21', 371.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7128', 1, '2025-04-15', 2, 8, 'TSS', '2025-04-07 09:30', '2025-04-10 03:10', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7129', 1, '2025-05-12', 2, 8, 'BOD', '2025-05-03 07:30', '2025-05-04 08:26', 447.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7129', 1, '2025-05-12', 2, 8, 'TSS', '2025-05-03 07:30', '2025-05-04 06:41', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7130', 1, '2025-06-06', 3, 8, 'BOD', '2025-05-23 08:00', '2025-05-24 11:32', 551.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7130', 1, '2025-06-06', 3, 8, 'TSS', '2025-05-23 08:00', '2025-05-24 10:18', 392.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7131', 1, '2025-07-02', 3, 8, 'BOD', '2025-06-17 07:15', '2025-06-17 20:30', 415.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7131', 1, '2025-07-02', 3, 8, 'TSS', '2025-06-17 07:15', '2025-06-19 21:20', 349.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7132', 1, '2025-07-04', 3, 8, 'BOD', '2025-06-22 07:00', '2025-06-23 01:23', 538.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7132', 1, '2025-07-04', 3, 8, 'TSS', '2025-06-22 07:00', '2025-06-24 03:04', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7133', 1, '2025-07-16', 2, 8, 'BOD', '2025-07-09 09:30', '2025-07-09 16:01', 362.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7133', 1, '2025-07-16', 2, 8, 'TSS', '2025-07-09 09:30', '2025-07-09 18:05', 326.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7134', 1, '2025-07-30', 3, 8, 'BOD', '2025-07-17 08:30', '2025-07-17 16:13', 423.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7134', 1, '2025-07-30', 3, 8, 'TSS', '2025-07-17 08:30', '2025-07-18 18:48', 420.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7135', 1, '2025-08-16', 2, 8, 'BOD', '2025-08-03 08:15', '2025-08-04 04:42', 570.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7135', 1, '2025-08-16', 2, 8, 'TSS', '2025-08-03 08:15', '2025-08-04 20:12', 361.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7136', 1, '2025-08-25', 2, 8, 'BOD', '2025-08-11 07:00', '2025-08-11 21:01', 517.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7136', 1, '2025-08-25', 2, 8, 'TSS', '2025-08-11 07:00', '2025-08-12 10:45', 418.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7137', 1, '2025-09-09', 2, 8, 'BOD', '2025-09-03 07:30', '2025-09-04 08:18', 517.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7137', 1, '2025-09-09', 2, 8, 'TSS', '2025-09-03 07:30', '2025-09-05 10:02', NULL, @qa);
CALL sp_add_lab_result(3, 'IWT-7138', 1, '2025-10-05', 1, 8, 'BOD', '2025-09-20 08:15', '2025-09-21 14:03', 509.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7138', 1, '2025-10-05', 1, 8, 'TSS', '2025-09-20 08:15', '2025-09-22 18:07', 366.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7139', 1, '2025-10-17', 2, 8, 'BOD', '2025-10-12 09:15', '2025-10-12 19:51', 361.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7139', 1, '2025-10-17', 2, 8, 'TSS', '2025-10-12 09:15', '2025-10-13 13:07', 368.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7140', 1, '2025-10-29', 3, 8, 'BOD', '2025-10-20 08:30', '2025-10-21 04:24', 407.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7140', 1, '2025-10-29', 3, 8, 'TSS', '2025-10-20 08:30', '2025-10-22 06:49', 404.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7141', 1, '2025-11-25', 1, 8, 'BOD', '2025-11-12 09:15', '2025-11-13 08:56', 487.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7141', 1, '2025-11-25', 1, 8, 'TSS', '2025-11-12 09:15', '2025-11-14 23:53', 363.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7142', 1, '2025-12-01', 1, 8, 'BOD', '2025-11-15 08:30', '2025-11-16 13:26', 506.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7142', 1, '2025-12-01', 1, 8, 'TSS', '2025-11-15 08:30', '2025-11-18 06:16', 295.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7143', 1, '2025-12-26', 3, 8, 'BOD', '2025-12-10 09:15', '2025-12-11 03:56', 405.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7143', 1, '2025-12-26', 3, 8, 'TSS', '2025-12-10 09:15', '2025-12-11 05:10', 386.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7144', 1, '2026-01-05', 1, 8, 'BOD', '2025-12-18 09:00', '2025-12-19 05:59', 445.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7144', 1, '2026-01-05', 1, 8, 'TSS', '2025-12-18 09:00', '2025-12-21 04:29', 381.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24264', 1, '2025-01-31', 2, 9, 'BOD', '2025-01-22 09:15', '2025-01-22 18:05', 339.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24264', 1, '2025-01-31', 2, 9, 'TSS', '2025-01-22 09:15', '2025-01-25 01:32', 313.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24265', 1, '2025-03-01', 2, 9, 'BOD', '2025-02-26 08:30', '2025-02-27 09:12', 426.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24265', 1, '2025-03-01', 2, 9, 'TSS', '2025-02-26 08:30', '2025-02-26 15:23', 254.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24266', 1, '2025-03-16', 3, 9, 'BOD', '2025-03-11 09:15', '2025-03-12 02:51', 459.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24266', 1, '2025-03-16', 3, 9, 'TSS', '2025-03-11 09:15', '2025-03-13 21:13', 297.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24267', 1, '2025-04-07', 3, 9, 'BOD', '2025-04-03 08:00', '2025-04-04 01:38', 363.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24267', 1, '2025-04-07', 3, 9, 'TSS', '2025-04-03 08:00', '2025-04-03 22:17', NULL, @qa);
CALL sp_add_lab_result(1, 'CEL-24268', 1, '2025-05-25', 3, 9, 'BOD', '2025-05-21 07:30', '2025-05-21 12:31', 471.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24268', 1, '2025-05-25', 3, 9, 'TSS', '2025-05-21 07:30', '2025-05-23 23:56', 231.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24269', 1, '2025-06-09', 2, 9, 'BOD', '2025-06-04 08:15', '2025-06-05 11:47', 355.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24269', 1, '2025-06-09', 2, 9, 'TSS', '2025-06-04 08:15', '2025-06-05 01:25', 334.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24270', 1, '2025-07-12', 1, 9, 'BOD', '2025-07-07 07:00', '2025-07-08 03:42', 291.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24270', 1, '2025-07-12', 1, 9, 'TSS', '2025-07-07 07:00', '2025-07-08 09:57', 296.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24271', 1, '2025-08-19', 2, 9, 'BOD', '2025-08-12 09:30', '2025-08-13 15:09', 338.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24271', 1, '2025-08-19', 2, 9, 'TSS', '2025-08-12 09:30', '2025-08-13 19:52', 382.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24272', 1, '2025-09-11', 3, 9, 'BOD', '2025-09-04 07:00', '2025-09-04 16:46', 466.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24272', 1, '2025-09-11', 3, 9, 'TSS', '2025-09-04 07:00', '2025-09-05 20:00', 302.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24273', 1, '2025-10-18', 2, 9, 'BOD', '2025-10-10 08:30', '2025-10-11 08:56', 303.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24273', 1, '2025-10-18', 2, 9, 'TSS', '2025-10-10 08:30', '2025-10-12 02:00', 318.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24274', 1, '2025-11-11', 3, 9, 'BOD', '2025-11-07 07:00', '2025-11-07 22:36', 319.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24274', 1, '2025-11-11', 3, 9, 'TSS', '2025-11-07 07:00', '2025-11-08 21:16', 229.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24275', 1, '2025-12-10', 3, 9, 'BOD', '2025-12-03 09:30', '2025-12-04 03:26', 412.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24275', 1, '2025-12-10', 3, 9, 'TSS', '2025-12-03 09:30', '2025-12-05 08:17', 352.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7169', 1, '2025-01-17', 1, 10, 'BOD', '2025-01-10 07:30', '2025-01-10 21:09', 675.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7169', 1, '2025-01-17', 1, 10, 'TSS', '2025-01-10 07:30', '2025-01-11 14:59', 528.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7170', 1, '2025-01-27', 3, 10, 'BOD', '2025-01-16 08:15', '2025-01-17 05:26', 1011.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7170', 1, '2025-01-27', 3, 10, 'TSS', '2025-01-16 08:15', '2025-01-18 21:42', 509.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7171', 1, '2025-02-12', 3, 10, 'BOD', '2025-02-05 09:00', '2025-02-05 21:04', 751.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7171', 1, '2025-02-12', 3, 10, 'TSS', '2025-02-05 09:00', '2025-02-05 18:42', 391.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7172', 1, '2025-03-01', 1, 10, 'BOD', '2025-02-21 09:30', '2025-02-21 23:26', 690.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7172', 1, '2025-03-01', 1, 10, 'TSS', '2025-02-21 09:30', '2025-02-21 19:13', 440.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7173', 1, '2025-03-16', 1, 10, 'BOD', '2025-03-07 07:00', '2025-03-07 18:52', 653.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7173', 1, '2025-03-16', 1, 10, 'TSS', '2025-03-07 07:00', '2025-03-08 16:17', 587.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7174', 1, '2025-03-24', 3, 10, 'BOD', '2025-03-11 07:00', '2025-03-12 03:03', 658.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7174', 1, '2025-03-24', 3, 10, 'TSS', '2025-03-11 07:00', '2025-03-12 03:01', 491.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7175', 1, '2025-05-06', 2, 10, 'BOD', '2025-04-23 07:30', '2025-04-24 12:48', 1068.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7175', 1, '2025-05-06', 2, 10, 'TSS', '2025-04-23 07:30', '2025-04-24 17:11', 451.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7176', 1, '2025-05-06', 2, 10, 'BOD', '2025-04-25 08:00', '2025-04-26 07:51', 985.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7176', 1, '2025-05-06', 2, 10, 'TSS', '2025-04-25 08:00', '2025-04-27 04:27', 511.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7177', 1, '2025-05-22', 3, 10, 'BOD', '2025-05-05 09:30', '2025-05-05 20:50', 1042.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7177', 1, '2025-05-22', 3, 10, 'TSS', '2025-05-05 09:30', '2025-05-07 10:22', 377.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7178', 1, '2025-06-06', 3, 10, 'BOD', '2025-05-26 07:15', '2025-05-27 00:13', 995.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7178', 1, '2025-06-06', 3, 10, 'TSS', '2025-05-26 07:15', '2025-05-26 15:36', 404.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7179', 1, '2025-06-19', 3, 10, 'BOD', '2025-06-07 07:00', '2025-06-08 06:22', 712.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7179', 1, '2025-06-19', 3, 10, 'TSS', '2025-06-07 07:00', '2025-06-09 23:25', 441.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7180', 1, '2025-07-05', 1, 10, 'BOD', '2025-06-21 07:00', '2025-06-22 11:18', 843.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7180', 1, '2025-07-05', 1, 10, 'TSS', '2025-06-21 07:00', '2025-06-22 22:58', 458.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7181', 1, '2025-07-10', 3, 10, 'BOD', '2025-07-05 09:30', '2025-07-06 15:29', 694.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7181', 1, '2025-07-10', 3, 10, 'TSS', '2025-07-05 09:30', '2025-07-06 19:25', 453.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7182', 1, '2025-07-15', 3, 10, 'BOD', '2025-07-06 09:00', '2025-07-06 13:39', 804.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7182', 1, '2025-07-15', 3, 10, 'TSS', '2025-07-06 09:00', '2025-07-07 03:43', 516.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7183', 1, '2025-08-26', 3, 10, 'BOD', '2025-08-12 07:30', '2025-08-12 19:01', 911.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7183', 1, '2025-08-26', 3, 10, 'TSS', '2025-08-12 07:30', '2025-08-12 19:22', 583.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7184', 1, '2025-09-03', 1, 10, 'BOD', '2025-08-22 07:15', '2025-08-23 00:45', 935.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7184', 1, '2025-09-03', 1, 10, 'TSS', '2025-08-22 07:15', '2025-08-23 04:04', 499.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7185', 1, '2025-09-27', 3, 10, 'BOD', '2025-09-12 08:00', '2025-09-12 15:23', 747.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7185', 1, '2025-09-27', 3, 10, 'TSS', '2025-09-12 08:00', '2025-09-13 11:18', 502.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7186', 1, '2025-09-25', 3, 10, 'BOD', '2025-09-20 07:15', '2025-09-20 13:30', 1018.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7186', 1, '2025-09-25', 3, 10, 'TSS', '2025-09-20 07:15', '2025-09-20 21:40', 466.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7187', 1, '2025-10-16', 2, 10, 'BOD', '2025-10-09 07:00', '2025-10-10 08:27', 651.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7187', 1, '2025-10-16', 2, 10, 'TSS', '2025-10-09 07:00', '2025-10-10 02:33', 560.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7188', 1, '2025-10-23', 1, 10, 'BOD', '2025-10-11 09:30', '2025-10-13 13:09', 1023.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7188', 1, '2025-10-23', 1, 10, 'TSS', '2025-10-11 09:30', '2025-10-11 18:52', 587.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7189', 1, '2025-11-29', 1, 10, 'BOD', '2025-11-12 07:00', '2025-11-12 13:58', 933.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7189', 1, '2025-11-29', 1, 10, 'TSS', '2025-11-12 07:00', '2025-11-14 22:44', 455.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7190', 1, '2025-11-27', 2, 10, 'BOD', '2025-11-23 08:30', '2025-11-23 18:26', 713.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7190', 1, '2025-11-27', 2, 10, 'TSS', '2025-11-23 08:30', '2025-11-23 20:28', 522.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7191', 1, '2025-12-18', 3, 10, 'BOD', '2025-12-06 09:30', '2025-12-06 16:42', 878.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7191', 1, '2025-12-18', 3, 10, 'TSS', '2025-12-06 09:30', '2025-12-06 15:38', 365.2, @qa);
CALL sp_add_lab_result(3, 'IWT-7192', 1, '2025-12-21', 2, 10, 'BOD', '2025-12-08 07:00', '2025-12-08 21:23', 678.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7192', 1, '2025-12-21', 2, 10, 'TSS', '2025-12-08 07:00', '2025-12-10 12:30', 389.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24300', 1, '2025-01-20', 3, 11, 'BOD', '2025-01-12 08:00', '2025-01-13 08:26', 1805.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24300', 1, '2025-01-20', 3, 11, 'TSS', '2025-01-12 08:00', '2025-01-15 07:35', 1157.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24301', 1, '2025-01-23', 2, 11, 'BOD', '2025-01-15 09:15', '2025-01-15 20:48', 1962.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24301', 1, '2025-01-23', 2, 11, 'TSS', '2025-01-15 09:15', '2025-01-17 21:41', 1147.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24302', 1, '2025-02-18', 3, 11, 'BOD', '2025-02-13 09:00', '2025-02-13 16:13', 1993.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24302', 1, '2025-02-18', 3, 11, 'TSS', '2025-02-13 09:00', '2025-02-14 09:21', 988.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24303', 1, '2025-03-03', 2, 11, 'BOD', '2025-02-24 09:00', '2025-02-25 08:37', 1527.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24303', 1, '2025-03-03', 2, 11, 'TSS', '2025-02-24 09:00', '2025-02-27 03:29', 1424.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24304', 1, '2025-03-09', 1, 11, 'BOD', '2025-03-04 08:15', '2025-03-04 16:06', 1565.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24304', 1, '2025-03-09', 1, 11, 'TSS', '2025-03-04 08:15', '2025-03-06 03:45', 977.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24305', 1, '2025-03-15', 1, 11, 'BOD', '2025-03-12 07:30', '2025-03-12 21:10', 1422.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24305', 1, '2025-03-15', 1, 11, 'TSS', '2025-03-12 07:30', '2025-03-12 15:21', 1444.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24306', 1, '2025-04-10', 3, 11, 'BOD', '2025-04-06 07:30', '2025-04-07 00:51', 1711.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24306', 1, '2025-04-10', 3, 11, 'TSS', '2025-04-06 07:30', '2025-04-08 06:06', 1050.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24307', 1, '2025-04-22', 3, 11, 'BOD', '2025-04-17 08:15', '2025-04-18 08:56', 1786.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24307', 1, '2025-04-22', 3, 11, 'TSS', '2025-04-17 08:15', '2025-04-18 08:45', 1113.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24308', 1, '2025-05-10', 2, 11, 'BOD', '2025-05-03 09:15', '2025-05-03 21:06', 1971.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24308', 1, '2025-05-10', 2, 11, 'TSS', '2025-05-03 09:15', '2025-05-05 13:25', 1046.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24309', 1, '2025-05-19', 1, 11, 'BOD', '2025-05-13 09:15', '2025-05-14 06:03', 1825.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24309', 1, '2025-05-19', 1, 11, 'TSS', '2025-05-13 09:15', '2025-05-15 13:00', 1362.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24310', 1, '2025-06-16', 1, 11, 'BOD', '2025-06-10 08:00', '2025-06-10 17:53', 1850.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24310', 1, '2025-06-16', 1, 11, 'TSS', '2025-06-10 08:00', '2025-06-12 14:15', 1256.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24311', 1, '2025-06-15', 3, 11, 'BOD', '2025-06-12 09:15', '2025-06-13 02:15', 1970.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24311', 1, '2025-06-15', 3, 11, 'TSS', '2025-06-12 09:15', '2025-06-13 02:54', 1205.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24312', 1, '2025-07-20', 3, 11, 'BOD', '2025-07-14 09:00', '2025-07-15 02:02', 1627.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24312', 1, '2025-07-20', 3, 11, 'TSS', '2025-07-14 09:00', '2025-07-15 15:30', 931.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24313', 1, '2025-07-17', 2, 11, 'BOD', '2025-07-15 07:00', '2025-07-15 13:24', 1396.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24313', 1, '2025-07-17', 2, 11, 'TSS', '2025-07-15 07:00', '2025-07-15 19:47', 1412.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24314', 1, '2025-08-28', 1, 11, 'BOD', '2025-08-20 08:30', '2025-08-21 11:43', 1380.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24314', 1, '2025-08-28', 1, 11, 'TSS', '2025-08-20 08:30', '2025-08-22 20:58', 1033.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24315', 1, '2025-09-02', 2, 11, 'BOD', '2025-08-26 07:15', '2025-08-27 06:47', 2012.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24315', 1, '2025-09-02', 2, 11, 'TSS', '2025-08-26 07:15', '2025-08-26 20:40', 1132.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24316', 1, '2025-09-13', 2, 11, 'BOD', '2025-09-07 08:15', '2025-09-08 06:11', 1430.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24316', 1, '2025-09-13', 2, 11, 'TSS', '2025-09-07 08:15', '2025-09-08 17:23', 967.7, @qa);
CALL sp_add_lab_result(1, 'CEL-24317', 1, '2025-09-20', 3, 11, 'BOD', '2025-09-16 08:15', '2025-09-17 05:49', 1498.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24317', 1, '2025-09-20', 3, 11, 'TSS', '2025-09-16 08:15', '2025-09-17 05:50', 1205.8, @qa);
CALL sp_add_lab_result(1, 'CEL-24318', 1, '2025-10-17', 2, 11, 'BOD', '2025-10-10 09:15', '2025-10-11 04:03', 1904.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24318', 1, '2025-10-17', 2, 11, 'TSS', '2025-10-10 09:15', '2025-10-11 04:32', 1026.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24319', 1, '2025-10-23', 2, 11, 'BOD', '2025-10-18 07:15', '2025-10-20 13:52', 1375.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24319', 1, '2025-10-23', 2, 11, 'TSS', '2025-10-18 07:15', '2025-10-20 12:54', 1388.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24320', 1, '2025-11-24', 3, 11, 'BOD', '2025-11-16 09:00', '2025-11-16 18:46', 1571.4, @qa);
CALL sp_add_lab_result(1, 'CEL-24320', 1, '2025-11-24', 3, 11, 'TSS', '2025-11-16 09:00', '2025-11-19 01:19', 1314.1, @qa);
CALL sp_add_lab_result(1, 'CEL-24321', 1, '2025-12-02', 2, 11, 'BOD', '2025-11-26 09:15', '2025-11-27 06:50', 1390.5, @qa);
CALL sp_add_lab_result(1, 'CEL-24321', 1, '2025-12-02', 2, 11, 'TSS', '2025-11-26 09:15', '2025-11-27 13:12', 1259.3, @qa);
CALL sp_add_lab_result(1, 'CEL-24322', 1, '2025-12-25', 2, 11, 'BOD', '2025-12-20 09:00', '2025-12-21 04:08', 1340.9, @qa);
CALL sp_add_lab_result(1, 'CEL-24322', 1, '2025-12-25', 2, 11, 'TSS', '2025-12-20 09:00', '2025-12-23 03:04', 1319.0, @qa);
CALL sp_add_lab_result(1, 'CEL-24323', 1, '2025-12-25', 1, 11, 'BOD', '2025-12-21 09:15', '2025-12-22 04:36', 1952.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24323', 1, '2025-12-25', 1, 11, 'TSS', '2025-12-21 09:15', '2025-12-22 11:07', 1095.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7217', 1, '2025-01-27', 1, 12, 'BOD', '2025-01-11 08:00', '2025-01-12 06:54', 1006.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7217', 1, '2025-01-27', 1, 12, 'TSS', '2025-01-11 08:00', '2025-01-12 02:42', 573.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7218', 1, '2025-02-06', 2, 12, 'BOD', '2025-01-25 07:30', '2025-01-25 22:03', 1074.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7218', 1, '2025-02-06', 2, 12, 'TSS', '2025-01-25 07:30', '2025-01-26 23:30', 486.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7219', 1, '2025-03-04', 2, 12, 'BOD', '2025-02-25 09:30', '2025-02-25 20:25', 1058.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7219', 1, '2025-03-04', 2, 12, 'TSS', '2025-02-25 09:30', '2025-02-27 16:21', 558.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7220', 1, '2025-03-09', 3, 12, 'BOD', '2025-02-26 08:15', '2025-02-26 20:04', 1110.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7220', 1, '2025-03-09', 3, 12, 'TSS', '2025-02-26 08:15', '2025-02-27 08:08', 603.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7221', 1, '2025-03-11', 1, 12, 'BOD', '2025-03-03 08:00', '2025-03-03 23:49', 949.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7221', 1, '2025-03-11', 1, 12, 'TSS', '2025-03-03 08:00', '2025-03-05 00:11', 542.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7222', 1, '2025-03-28', 3, 12, 'BOD', '2025-03-20 07:00', '2025-03-20 18:31', 1124.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7222', 1, '2025-03-28', 3, 12, 'TSS', '2025-03-20 07:00', '2025-03-21 10:15', 398.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7223', 1, '2025-04-18', 1, 12, 'BOD', '2025-04-03 08:30', '2025-04-03 22:14', 871.0, @qa);
CALL sp_add_lab_result(3, 'IWT-7223', 1, '2025-04-18', 1, 12, 'TSS', '2025-04-03 08:30', '2025-04-04 19:38', 557.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7224', 1, '2025-05-03', 2, 12, 'BOD', '2025-04-26 07:30', '2025-04-27 12:03', 876.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7224', 1, '2025-05-03', 2, 12, 'TSS', '2025-04-26 07:30', '2025-04-27 20:09', 432.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7225', 1, '2025-05-11', 2, 12, 'BOD', '2025-05-05 08:15', '2025-05-06 05:24', 943.5, @qa);
CALL sp_add_lab_result(3, 'IWT-7225', 1, '2025-05-11', 2, 12, 'TSS', '2025-05-05 08:15', '2025-05-07 23:22', 534.9, @qa);
CALL sp_add_lab_result(3, 'IWT-7226', 1, '2025-05-21', 1, 12, 'BOD', '2025-05-06 08:15', '2025-05-07 13:39', 772.1, @qa);
CALL sp_add_lab_result(3, 'IWT-7226', 1, '2025-05-21', 1, 12, 'TSS', '2025-05-06 08:15', '2025-05-06 21:52', 610.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7227', 1, '2025-06-17', 1, 12, 'BOD', '2025-06-03 08:00', '2025-06-03 12:17', 872.6, @qa);
CALL sp_add_lab_result(3, 'IWT-7227', 1, '2025-06-17', 1, 12, 'TSS', '2025-06-03 08:00', '2025-06-05 17:36', 504.7, @qa);
CALL sp_add_lab_result(3, 'IWT-7228', 1, '2025-06-24', 3, 12, 'BOD', '2025-06-17 09:15', '2025-06-18 12:40', 920.4, @qa);
CALL sp_add_lab_result(3, 'IWT-7228', 1, '2025-06-24', 3, 12, 'TSS', '2025-06-17 09:15', '2025-06-19 02:56', 519.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24007', 2, '2025-04-18', 1, 1, 'BOD', '2024-04-04 07:00', '2024-04-05 06:36', 2342.2, @qa);
CALL sp_add_lab_result(1, 'CEL-24017', 2, '2025-04-18', 1, 1, 'BOD', '2024-09-18 08:00', '2024-09-19 12:23', 2283.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7007', 2, '2025-04-18', 1, 3, 'BOD', '2024-04-08 08:00', '2024-04-09 13:29', 3072.3, @qa);
CALL sp_add_lab_result(3, 'IWT-7017', 2, '2025-04-18', 1, 3, 'BOD', '2024-09-09 09:15', '2024-09-10 01:34', 2959.6, @qa);
CALL sp_add_lab_result(1, 'CEL-24139', 2, '2025-04-25', 1, 4, 'BOD', '2025-03-07 08:15', '2025-03-08 09:50', 1314.8, @qa);
CALL sp_add_lab_result(3, 'IWT-7173', 2, '2025-04-25', 1, 10, 'BOD', '2025-03-07 07:00', '2025-03-07 18:52', 522.9, @qa);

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
