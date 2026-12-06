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
