-- =====================================================================
--  HOSPITAL OPERATIONS & CLINICAL PATHWAY ANALYTICS  (MySQL 8.0.16+ / Workbench)
--  Run this WHOLE file once with the lightning-bolt button (Ctrl+Shift+Enter)
--  WARNING: it drops and recreates the database `hospital_db`.
--
--  Main ideas in this project
--   1. PII / PHI separation  : identity data (patients_pii) is stored apart from health data
--                              (patients_clinical); masking views hide data from non-clinical roles.
--   2. Conflict-free booking : pessimistic locks (SELECT ... FOR UPDATE) on the doctor and the
--                              resource, plus triggers as a safety net; waitlist promotion on cancel.
--   3. Clinical analytics    : readmission detection (LAG/LEAD), ALOS, recursive treatment pathways,
--                              OR utilization heatmap.
--   4. Billing               : insurance/patient split, claims adjudication, denial aging, reconciliation.
--   5. Audit                 : monthly RANGE-partitioned audit_log with a SHA-256 hash chain, so any
--                              edit or deletion of a row is detected (tamper-evident).
-- =====================================================================

-- Keep connection literals, stored routines, and database text on the same collation.
-- This prevents Error 1270: Illegal mix of collations (unicode_ci vs 0900_ai_ci).
SET NAMES utf8mb4 COLLATE utf8mb4_unicode_ci;
SET collation_connection = 'utf8mb4_unicode_ci';

SET SQL_SAFE_UPDATES = 0;          -- Workbench blocks some UPDATEs otherwise (Error 1175)
SET @audit_enabled = 0;            -- no audit rows while the sample data is being loaded

DROP DATABASE IF EXISTS hospital_db;
CREATE DATABASE hospital_db CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
USE hospital_db;

-- =====================================================================
-- PART 1: TABLES
-- =====================================================================

-- 1.1 Organisation ------------------------------------------------------
CREATE TABLE departments (
    department_id   INT AUTO_INCREMENT PRIMARY KEY,
    department_name VARCHAR(60) NOT NULL UNIQUE,
    floor_no        INT NOT NULL DEFAULT 1,
    phone_ext       VARCHAR(10) NULL
) ENGINE=InnoDB;

CREATE TABLE doctors (
    doctor_id     INT AUTO_INCREMENT PRIMARY KEY,
    license_no    VARCHAR(20)  NOT NULL UNIQUE,
    full_name     VARCHAR(100) NOT NULL,
    specialty     VARCHAR(60)  NOT NULL,
    department_id INT NOT NULL,
    is_active     TINYINT(1) NOT NULL DEFAULT 1,
    CONSTRAINT fk_doc_dept FOREIGN KEY (department_id) REFERENCES departments(department_id)
) ENGINE=InnoDB;

-- 1.2 PII / PHI separation ---------------------------------------------
CREATE TABLE patients_pii (                            -- identity data (PII)
    patient_id     INT AUTO_INCREMENT PRIMARY KEY,
    mrn            VARCHAR(12)  NOT NULL UNIQUE,       -- medical record number
    first_name     VARCHAR(50)  NOT NULL,
    last_name      VARCHAR(50)  NOT NULL,
    date_of_birth  DATE NOT NULL,
    gender         ENUM('M','F','O') NOT NULL,
    phone          VARCHAR(15)  NULL,
    email          VARCHAR(120) NULL,
    address_line   VARCHAR(150) NULL,
    city           VARCHAR(60)  NULL,
    emergency_contact_name  VARCHAR(80) NULL,
    emergency_contact_phone VARCHAR(15) NULL,
    registered_at  DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    INDEX idx_pii_name (last_name, first_name),
    INDEX idx_pii_phone (phone)
) ENGINE=InnoDB;

CREATE TABLE patients_clinical (                       -- health data (PHI), keyed by patient_id
    patient_id           INT PRIMARY KEY,
    blood_group          ENUM('A+','A-','B+','B-','AB+','AB-','O+','O-') NULL,
    allergies            VARCHAR(200) NULL,            -- comma separated, e.g. Penicillin,Sulfa
    chronic_conditions   VARCHAR(200) NULL,
    primary_physician_id INT NULL,
    risk_level           ENUM('LOW','MEDIUM','HIGH') NOT NULL DEFAULT 'LOW',
    updated_at           DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    CONSTRAINT fk_pc_patient   FOREIGN KEY (patient_id) REFERENCES patients_pii(patient_id),
    CONSTRAINT fk_pc_physician FOREIGN KEY (primary_physician_id) REFERENCES doctors(doctor_id)
) ENGINE=InnoDB;

-- 1.3 Insurance masters -------------------------------------------------
CREATE TABLE insurance_providers (
    provider_id   INT AUTO_INCREMENT PRIMARY KEY,
    provider_name VARCHAR(80) NOT NULL UNIQUE
) ENGINE=InnoDB;

CREATE TABLE patient_policies (
    policy_id     INT AUTO_INCREMENT PRIMARY KEY,
    patient_id    INT NOT NULL,
    provider_id   INT NOT NULL,
    policy_number VARCHAR(20) NOT NULL UNIQUE,
    coverage_pct  INT NOT NULL,
    copay_amount  DECIMAL(10,2) NOT NULL DEFAULT 0,
    valid_from    DATE NOT NULL,
    valid_to      DATE NOT NULL,
    CONSTRAINT chk_policy_cov   CHECK (coverage_pct BETWEEN 0 AND 100),
    CONSTRAINT chk_policy_dates CHECK (valid_to >= valid_from),
    CONSTRAINT fk_pol_patient  FOREIGN KEY (patient_id)  REFERENCES patients_pii(patient_id),
    CONSTRAINT fk_pol_provider FOREIGN KEY (provider_id) REFERENCES insurance_providers(provider_id)
) ENGINE=InnoDB;

-- 1.4 Facilities and scheduling -----------------------------------------
CREATE TABLE facility_resources (
    resource_id   INT AUTO_INCREMENT PRIMARY KEY,
    resource_code VARCHAR(10) NOT NULL UNIQUE,
    resource_name VARCHAR(60) NOT NULL,
    resource_type ENUM('OPERATING_THEATER','DIAGNOSTIC_EQUIPMENT') NOT NULL,
    department_id INT NULL,
    hourly_rate   DECIMAL(10,2) NOT NULL DEFAULT 0,
    status        ENUM('AVAILABLE','MAINTENANCE') NOT NULL DEFAULT 'AVAILABLE',
    is_active     TINYINT(1) NOT NULL DEFAULT 1,
    CONSTRAINT fk_res_dept FOREIGN KEY (department_id) REFERENCES departments(department_id)
) ENGINE=InnoDB;

CREATE TABLE appointments (
    appointment_id INT AUTO_INCREMENT PRIMARY KEY,
    patient_id     INT NOT NULL,
    doctor_id      INT NOT NULL,
    resource_id    INT NULL,
    appt_type      ENUM('CONSULTATION','SURGERY','DIAGNOSTIC','FOLLOW_UP') NOT NULL,
    start_time     DATETIME NOT NULL,
    end_time       DATETIME NOT NULL,
    status         ENUM('SCHEDULED','CHECKED_IN','COMPLETED','CANCELLED','NO_SHOW') NOT NULL DEFAULT 'SCHEDULED',
    notes          VARCHAR(200) NULL,
    created_at     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT chk_appt_time    CHECK (end_time > start_time),
    CONSTRAINT chk_appt_sameday CHECK (DATE(start_time) = DATE(end_time)),
    CONSTRAINT fk_appt_patient  FOREIGN KEY (patient_id)  REFERENCES patients_pii(patient_id),
    CONSTRAINT fk_appt_doctor   FOREIGN KEY (doctor_id)   REFERENCES doctors(doctor_id),
    CONSTRAINT fk_appt_resource FOREIGN KEY (resource_id) REFERENCES facility_resources(resource_id),
    INDEX idx_appt_doctor   (doctor_id, start_time, end_time),
    INDEX idx_appt_resource (resource_id, start_time, end_time),
    INDEX idx_appt_patient  (patient_id, start_time),
    INDEX idx_appt_status   (status, start_time)
) ENGINE=InnoDB;

CREATE TABLE waitlist_queue (
    waitlist_id             INT AUTO_INCREMENT PRIMARY KEY,
    patient_id              INT NOT NULL,
    doctor_id               INT NOT NULL,
    resource_id             INT NULL,
    appt_type               ENUM('CONSULTATION','SURGERY','DIAGNOSTIC','FOLLOW_UP') NOT NULL,
    desired_start           DATETIME NOT NULL,
    desired_end             DATETIME NOT NULL,
    priority                TINYINT NOT NULL DEFAULT 3,          -- 1 = most urgent, 5 = routine
    status                  ENUM('WAITING','PROMOTED','EXPIRED','CANCELLED') NOT NULL DEFAULT 'WAITING',
    queued_at               DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    promoted_appointment_id INT NULL,
    CONSTRAINT chk_wait_priority CHECK (priority BETWEEN 1 AND 5),
    CONSTRAINT chk_wait_time     CHECK (desired_end > desired_start),
    CONSTRAINT fk_wait_patient  FOREIGN KEY (patient_id)  REFERENCES patients_pii(patient_id),
    CONSTRAINT fk_wait_doctor   FOREIGN KEY (doctor_id)   REFERENCES doctors(doctor_id),
    CONSTRAINT fk_wait_resource FOREIGN KEY (resource_id) REFERENCES facility_resources(resource_id),
    CONSTRAINT fk_wait_appt     FOREIGN KEY (promoted_appointment_id) REFERENCES appointments(appointment_id),
    INDEX idx_wait_lookup (status, doctor_id, priority, queued_at)
) ENGINE=InnoDB;

-- 1.5 Diagnoses and encounters -------------------------------------------
CREATE TABLE diagnoses_icd10 (
    icd_code         VARCHAR(10) PRIMARY KEY,
    description      VARCHAR(150) NOT NULL,
    group_name       VARCHAR(40)  NOT NULL,            -- diagnosis group used for ALOS reporting
    department_id    INT NOT NULL,
    typical_los_days INT NOT NULL DEFAULT 3,
    is_chronic       TINYINT(1) NOT NULL DEFAULT 0,
    CONSTRAINT fk_dx_dept FOREIGN KEY (department_id) REFERENCES departments(department_id)
) ENGINE=InnoDB;

CREATE TABLE clinical_encounters (
    encounter_id     INT AUTO_INCREMENT PRIMARY KEY,
    patient_id       INT NOT NULL,
    doctor_id        INT NOT NULL,
    department_id    INT NOT NULL,
    appointment_id   INT NULL,
    encounter_type   ENUM('INPATIENT','OUTPATIENT','EMERGENCY') NOT NULL,
    admit_time       DATETIME NOT NULL,
    discharge_time   DATETIME NULL,
    disposition      ENUM('HOME','TRANSFER','LEFT_AMA','DECEASED','STILL_ADMITTED') NOT NULL DEFAULT 'STILL_ADMITTED',
    primary_icd_code VARCHAR(10) NULL,
    chief_complaint  VARCHAR(200) NULL,
    los_hours        INT GENERATED ALWAYS AS (TIMESTAMPDIFF(HOUR, admit_time, discharge_time)) STORED,
    CONSTRAINT chk_enc_time CHECK (discharge_time IS NULL OR discharge_time >= admit_time),
    CONSTRAINT fk_enc_patient FOREIGN KEY (patient_id)       REFERENCES patients_pii(patient_id),
    CONSTRAINT fk_enc_doctor  FOREIGN KEY (doctor_id)        REFERENCES doctors(doctor_id),
    CONSTRAINT fk_enc_dept    FOREIGN KEY (department_id)    REFERENCES departments(department_id),
    CONSTRAINT fk_enc_appt    FOREIGN KEY (appointment_id)   REFERENCES appointments(appointment_id),
    CONSTRAINT fk_enc_icd     FOREIGN KEY (primary_icd_code) REFERENCES diagnoses_icd10(icd_code),
    INDEX idx_enc_patient (patient_id, admit_time),
    INDEX idx_enc_type    (encounter_type, discharge_time),
    INDEX idx_enc_icd     (primary_icd_code)
) ENGINE=InnoDB;

CREATE TABLE encounter_diagnoses (
    encounter_id INT NOT NULL,
    icd_code     VARCHAR(10) NOT NULL,
    is_primary   TINYINT(1) NOT NULL DEFAULT 0,
    diagnosed_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (encounter_id, icd_code),
    CONSTRAINT fk_ed_encounter FOREIGN KEY (encounter_id) REFERENCES clinical_encounters(encounter_id) ON DELETE CASCADE,
    CONSTRAINT fk_ed_icd       FOREIGN KEY (icd_code)     REFERENCES diagnoses_icd10(icd_code)
) ENGINE=InnoDB;

CREATE TABLE triage_queue (
    triage_id          INT AUTO_INCREMENT PRIMARY KEY,
    patient_id         INT NOT NULL,
    arrival_time       DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    acuity_level       TINYINT NOT NULL,               -- 1 = resuscitation ... 5 = non-urgent
    chief_complaint    VARCHAR(200) NULL,
    status             ENUM('WAITING','IN_TREATMENT','COMPLETED','LEFT') NOT NULL DEFAULT 'WAITING',
    assigned_doctor_id INT NULL,
    taken_at           DATETIME NULL,
    encounter_id       INT NULL,
    CONSTRAINT chk_triage_acuity CHECK (acuity_level BETWEEN 1 AND 5),
    CONSTRAINT fk_tq_patient   FOREIGN KEY (patient_id)         REFERENCES patients_pii(patient_id),
    CONSTRAINT fk_tq_doctor    FOREIGN KEY (assigned_doctor_id) REFERENCES doctors(doctor_id),
    CONSTRAINT fk_tq_encounter FOREIGN KEY (encounter_id)       REFERENCES clinical_encounters(encounter_id),
    INDEX idx_triage_pick (status, acuity_level, arrival_time)
) ENGINE=InnoDB;

-- 1.6 Clinical pathways -------------------------------------------------
CREATE TABLE clinical_pathways (
    pathway_id       INT AUTO_INCREMENT PRIMARY KEY,
    pathway_name     VARCHAR(80) NOT NULL UNIQUE,
    description      VARCHAR(200) NULL,
    primary_icd_code VARCHAR(10) NULL,
    CONSTRAINT fk_cp_icd FOREIGN KEY (primary_icd_code) REFERENCES diagnoses_icd10(icd_code)
) ENGINE=InnoDB;

CREATE TABLE pathway_stages (                           -- a tree: each stage can have a parent stage
    stage_id        INT AUTO_INCREMENT PRIMARY KEY,
    pathway_id      INT NOT NULL,
    parent_stage_id INT NULL,
    stage_order     INT NOT NULL DEFAULT 1,             -- order among sibling stages (branches)
    stage_name      VARCHAR(80) NOT NULL,
    expected_days   INT NOT NULL,
    department_id   INT NULL,
    CONSTRAINT uq_stage_name UNIQUE (pathway_id, stage_name),
    CONSTRAINT chk_stage_days CHECK (expected_days >= 0),
    CONSTRAINT fk_ps_pathway FOREIGN KEY (pathway_id)      REFERENCES clinical_pathways(pathway_id),
    CONSTRAINT fk_ps_parent  FOREIGN KEY (parent_stage_id) REFERENCES pathway_stages(stage_id),
    CONSTRAINT fk_ps_dept    FOREIGN KEY (department_id)   REFERENCES departments(department_id)
) ENGINE=InnoDB;

CREATE TABLE patient_pathways (
    patient_pathway_id INT AUTO_INCREMENT PRIMARY KEY,
    patient_id         INT NOT NULL,
    pathway_id         INT NOT NULL,
    started_on         DATE NOT NULL,
    status             ENUM('ACTIVE','COMPLETED','ABANDONED') NOT NULL DEFAULT 'ACTIVE',
    current_stage_id   INT NULL,
    CONSTRAINT fk_pp_patient FOREIGN KEY (patient_id)       REFERENCES patients_pii(patient_id),
    CONSTRAINT fk_pp_pathway FOREIGN KEY (pathway_id)       REFERENCES clinical_pathways(pathway_id),
    CONSTRAINT fk_pp_stage   FOREIGN KEY (current_stage_id) REFERENCES pathway_stages(stage_id)
) ENGINE=InnoDB;

CREATE TABLE patient_pathway_stages (
    pps_id             INT AUTO_INCREMENT PRIMARY KEY,
    patient_pathway_id INT NOT NULL,
    stage_id           INT NOT NULL,
    status             ENUM('IN_PROGRESS','COMPLETED') NOT NULL DEFAULT 'IN_PROGRESS',
    started_at         DATETIME NOT NULL,
    completed_at       DATETIME NULL,
    CONSTRAINT uq_pps UNIQUE (patient_pathway_id, stage_id),
    CONSTRAINT fk_pps_pp    FOREIGN KEY (patient_pathway_id) REFERENCES patient_pathways(patient_pathway_id),
    CONSTRAINT fk_pps_stage FOREIGN KEY (stage_id)           REFERENCES pathway_stages(stage_id)
) ENGINE=InnoDB;

-- 1.7 Prescriptions -------------------------------------------------------
CREATE TABLE prescriptions (
    prescription_id INT AUTO_INCREMENT PRIMARY KEY,
    encounter_id    INT NOT NULL,
    patient_id      INT NOT NULL,
    doctor_id       INT NOT NULL,
    drug_name       VARCHAR(80) NOT NULL,
    drug_class      VARCHAR(40) NULL,
    dosage          VARCHAR(40) NULL,
    frequency       VARCHAR(40) NULL,
    duration_days   INT NOT NULL,
    quantity        INT NOT NULL,
    unit_price      DECIMAL(10,2) NOT NULL DEFAULT 0,
    prescribed_at   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT chk_rx_days  CHECK (duration_days > 0),
    CONSTRAINT chk_rx_qty   CHECK (quantity > 0),
    CONSTRAINT chk_rx_price CHECK (unit_price >= 0),
    CONSTRAINT fk_rx_encounter FOREIGN KEY (encounter_id) REFERENCES clinical_encounters(encounter_id),
    CONSTRAINT fk_rx_patient   FOREIGN KEY (patient_id)   REFERENCES patients_pii(patient_id),
    CONSTRAINT fk_rx_doctor    FOREIGN KEY (doctor_id)    REFERENCES doctors(doctor_id),
    INDEX idx_rx_encounter (encounter_id)
) ENGINE=InnoDB;

-- 1.8 Billing, claims and payments -----------------------------------------
CREATE TABLE bills (
    bill_id           INT AUTO_INCREMENT PRIMARY KEY,
    encounter_id      INT NOT NULL UNIQUE,
    patient_id        INT NOT NULL,
    policy_id         INT NULL,
    bill_date         DATE NOT NULL,
    total_amount      DECIMAL(12,2) NOT NULL,
    insurance_portion DECIMAL(12,2) NOT NULL DEFAULT 0,
    patient_portion   DECIMAL(12,2) NOT NULL DEFAULT 0,
    status            ENUM('OPEN','PARTIALLY_PAID','PAID','WRITTEN_OFF') NOT NULL DEFAULT 'OPEN',
    CONSTRAINT chk_bill_total   CHECK (total_amount >= 0),
    CONSTRAINT chk_bill_split   CHECK (insurance_portion >= 0 AND patient_portion >= 0),
    CONSTRAINT chk_bill_balance CHECK (total_amount = insurance_portion + patient_portion),
    CONSTRAINT fk_bill_encounter FOREIGN KEY (encounter_id) REFERENCES clinical_encounters(encounter_id),
    CONSTRAINT fk_bill_patient   FOREIGN KEY (patient_id)   REFERENCES patients_pii(patient_id),
    CONSTRAINT fk_bill_policy    FOREIGN KEY (policy_id)    REFERENCES patient_policies(policy_id),
    INDEX idx_bill_patient (patient_id, bill_date)
) ENGINE=InnoDB;

CREATE TABLE bill_items (
    item_id     INT AUTO_INCREMENT PRIMARY KEY,
    bill_id     INT NOT NULL,
    item_type   ENUM('CONSULTATION','BED','FACILITY','PHARMACY') NOT NULL,
    description VARCHAR(120) NOT NULL,
    amount      DECIMAL(12,2) NOT NULL,
    CONSTRAINT chk_item_amount CHECK (amount > 0),
    CONSTRAINT fk_bi_bill FOREIGN KEY (bill_id) REFERENCES bills(bill_id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE claim_denial_reasons (
    reason_code VARCHAR(20) PRIMARY KEY,
    description VARCHAR(120) NOT NULL
) ENGINE=InnoDB;

CREATE TABLE insurance_claims (
    claim_id           INT AUTO_INCREMENT PRIMARY KEY,
    claim_number       VARCHAR(20) NULL UNIQUE,
    bill_id            INT NOT NULL UNIQUE,
    policy_id          INT NOT NULL,
    submitted_date     DATE NOT NULL,
    claimed_amount     DECIMAL(12,2) NOT NULL,
    approved_amount    DECIMAL(12,2) NULL,
    status             ENUM('SUBMITTED','APPROVED','PARTIALLY_APPROVED','DENIED','PAID') NOT NULL DEFAULT 'SUBMITTED',
    denial_reason_code VARCHAR(20) NULL,
    adjudicated_date   DATE NULL,
    paid_date          DATE NULL,
    CONSTRAINT chk_claim_amount CHECK (claimed_amount > 0),
    CONSTRAINT fk_cl_bill   FOREIGN KEY (bill_id)            REFERENCES bills(bill_id),
    CONSTRAINT fk_cl_policy FOREIGN KEY (policy_id)          REFERENCES patient_policies(policy_id),
    CONSTRAINT fk_cl_reason FOREIGN KEY (denial_reason_code) REFERENCES claim_denial_reasons(reason_code),
    INDEX idx_claim_status (status, adjudicated_date)
) ENGINE=InnoDB;

CREATE TABLE payments (
    payment_id     INT AUTO_INCREMENT PRIMARY KEY,
    bill_id        INT NOT NULL,
    claim_id       INT NULL,
    payer_type     ENUM('PATIENT','INSURANCE') NOT NULL,
    amount         DECIMAL(12,2) NOT NULL,
    payment_method ENUM('CASH','CARD','UPI','NEFT') NOT NULL,
    paid_at        DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    reference_no   VARCHAR(30) NULL,
    CONSTRAINT chk_pay_amount CHECK (amount > 0),
    CONSTRAINT fk_pay_bill  FOREIGN KEY (bill_id)  REFERENCES bills(bill_id),
    CONSTRAINT fk_pay_claim FOREIGN KEY (claim_id) REFERENCES insurance_claims(claim_id),
    INDEX idx_pay_bill (bill_id, payer_type)
) ENGINE=InnoDB;

-- 1.9 Audit trail: partitioned by month + hash chain ---------------------------
-- (MySQL rule: a partitioned table cannot have foreign keys, and the partition column
--  must be part of the primary key. That is why the key is (audit_id, event_ts).)
CREATE TABLE audit_chain_head (
    head_id       TINYINT PRIMARY KEY,
    last_audit_id BIGINT NOT NULL DEFAULT 0,
    last_hash     CHAR(64) NOT NULL
) ENGINE=InnoDB;

INSERT INTO audit_chain_head (head_id, last_audit_id, last_hash) VALUES (1, 0, REPEAT('0', 64));

CREATE TABLE audit_log (
    audit_id    BIGINT NOT NULL AUTO_INCREMENT,
    event_ts    DATETIME NOT NULL,
    db_user     VARCHAR(80)  NOT NULL,
    app_role    VARCHAR(20)  NOT NULL,
    event_type  VARCHAR(30)  NOT NULL,
    table_name  VARCHAR(40)  NOT NULL,
    record_id   BIGINT NULL,
    patient_id  INT NULL,
    details     VARCHAR(255) NULL,
    prev_hash   CHAR(64) NOT NULL,
    row_hash    CHAR(64) NOT NULL,
    PRIMARY KEY (audit_id, event_ts),
    KEY idx_audit_patient (patient_id, event_ts),
    KEY idx_audit_type    (event_type, event_ts)
) ENGINE=InnoDB
PARTITION BY RANGE (TO_DAYS(event_ts)) (
    PARTITION p202601 VALUES LESS THAN (TO_DAYS('2026-02-01')),
    PARTITION p202602 VALUES LESS THAN (TO_DAYS('2026-03-01')),
    PARTITION p202603 VALUES LESS THAN (TO_DAYS('2026-04-01')),
    PARTITION p202604 VALUES LESS THAN (TO_DAYS('2026-05-01')),
    PARTITION p202605 VALUES LESS THAN (TO_DAYS('2026-06-01')),
    PARTITION p202606 VALUES LESS THAN (TO_DAYS('2026-07-01')),
    PARTITION p202607 VALUES LESS THAN (TO_DAYS('2026-08-01')),
    PARTITION p202608 VALUES LESS THAN (TO_DAYS('2026-09-01')),
    PARTITION p202609 VALUES LESS THAN (TO_DAYS('2026-10-01')),
    PARTITION p202610 VALUES LESS THAN (TO_DAYS('2026-11-01')),
    PARTITION p202611 VALUES LESS THAN (TO_DAYS('2026-12-01')),
    PARTITION p202612 VALUES LESS THAN (TO_DAYS('2027-01-01')),
    PARTITION p202701 VALUES LESS THAN (TO_DAYS('2027-02-01')),
    PARTITION p202702 VALUES LESS THAN (TO_DAYS('2027-03-01')),
    PARTITION p202703 VALUES LESS THAN (TO_DAYS('2027-04-01')),
    PARTITION p202704 VALUES LESS THAN (TO_DAYS('2027-05-01')),
    PARTITION p202705 VALUES LESS THAN (TO_DAYS('2027-06-01')),
    PARTITION p202706 VALUES LESS THAN (TO_DAYS('2027-07-01')),
    PARTITION p202707 VALUES LESS THAN (TO_DAYS('2027-08-01')),
    PARTITION p202708 VALUES LESS THAN (TO_DAYS('2027-09-01')),
    PARTITION p202709 VALUES LESS THAN (TO_DAYS('2027-10-01')),
    PARTITION p202710 VALUES LESS THAN (TO_DAYS('2027-11-01')),
    PARTITION p202711 VALUES LESS THAN (TO_DAYS('2027-12-01')),
    PARTITION p202712 VALUES LESS THAN (TO_DAYS('2028-01-01')),
    PARTITION p_max   VALUES LESS THAN MAXVALUE
);

-- 1.10 Small helper tables for the heatmap ---------------------------------
CREATE TABLE dim_hours (
    hour_of_day TINYINT PRIMARY KEY
) ENGINE=InnoDB;

CREATE TABLE dim_weekdays (
    weekday_no   TINYINT PRIMARY KEY,                   -- same numbering as DAYOFWEEK(): 1 = Sunday
    weekday_name VARCHAR(10) NOT NULL
) ENGINE=InnoDB;

-- =====================================================================
-- PART 2: FUNCTION, TRIGGERS AND STORED PROCEDURES
-- (DELIMITER lets MySQL read multi-line routines. Run the whole file with the lightning bolt.)
-- =====================================================================
DELIMITER $$

-- 2.1 The role of the current session (used by the masking views).
--     Set it with:  SET @app_role = 'CLINICIAN';   (roles: CLINICIAN, ADMIN, BILLING, FRONTDESK ...)
CREATE FUNCTION fn_current_role ()
RETURNS VARCHAR(20)
NOT DETERMINISTIC
READS SQL DATA
BEGIN
    RETURN UPPER(COALESCE(@app_role, 'GUEST'));
END$$

-- 2.2 Tamper-evident audit writer.
--     Every audit row stores the hash of the previous row, so editing or deleting any row
--     breaks the chain and is detected by vw_audit_chain_verification.
--     The chain head row is locked with FOR UPDATE, so concurrent writers form ONE chain.
CREATE PROCEDURE sp_write_audit (
    IN p_event_type VARCHAR(30),
    IN p_table_name VARCHAR(40),
    IN p_record_id  BIGINT,
    IN p_patient_id INT,
    IN p_details    VARCHAR(255)
)
BEGIN
    DECLARE v_prev VARCHAR(64) DEFAULT NULL;
    DECLARE v_ts   DATETIME;
    DECLARE v_user VARCHAR(80);
    DECLARE v_role VARCHAR(20);
    DECLARE v_hash VARCHAR(64);

    IF COALESCE(@audit_enabled, 1) = 1 THEN
        SELECT last_hash INTO v_prev FROM audit_chain_head WHERE head_id = 1 FOR UPDATE;

        SET v_ts   = NOW();
        SET v_user = SUBSTRING(USER(), 1, 80);
        SET v_role = fn_current_role();
        SET v_hash = SHA2(CONCAT_WS('|', v_prev, v_ts, v_user, v_role, p_event_type,
                                    p_table_name, p_record_id, p_patient_id, p_details), 256);

        INSERT INTO audit_log (event_ts, db_user, app_role, event_type, table_name,
                               record_id, patient_id, details, prev_hash, row_hash)
        VALUES (v_ts, v_user, v_role, p_event_type, p_table_name,
                p_record_id, p_patient_id, p_details, v_prev, v_hash);

        UPDATE audit_chain_head
           SET last_audit_id = LAST_INSERT_ID(), last_hash = v_hash
         WHERE head_id = 1;
    END IF;
END$$

-- 2.3 Add the next monthly partition (pass the FIRST DAY of the new month, e.g. '2028-01-01')
CREATE PROCEDURE sp_add_audit_partition (IN p_month_start DATE)
BEGIN
    DECLARE v_name VARCHAR(20);
    DECLARE v_next DATE;

    IF DAY(p_month_start) <> 1 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Pass the first day of a month, for example 2028-01-01';
    END IF;

    SET v_name = CONCAT('p', DATE_FORMAT(p_month_start, '%Y%m'));
    SET v_next = DATE_ADD(p_month_start, INTERVAL 1 MONTH);

    SET @ddl = CONCAT('ALTER TABLE audit_log REORGANIZE PARTITION p_max INTO (',
                      'PARTITION ', v_name, ' VALUES LESS THAN (TO_DAYS(''', DATE_FORMAT(v_next, '%Y-%m-%d'), ''')), ',
                      'PARTITION p_max VALUES LESS THAN MAXVALUE)');
    PREPARE stmt FROM @ddl;
    EXECUTE stmt;
    DEALLOCATE PREPARE stmt;
END$$

-- ---------------------------------------------------------------------
-- TRIGGERS: SCHEDULING (safety net behind the pessimistic locks)
-- ---------------------------------------------------------------------
CREATE TRIGGER trg_appointments_bi
BEFORE INSERT ON appointments
FOR EACH ROW
BEGIN
    DECLARE v_rtype  VARCHAR(30) DEFAULT NULL;
    DECLARE v_active TINYINT DEFAULT NULL;

    IF NEW.status IN ('SCHEDULED','CHECKED_IN') THEN
        SELECT is_active INTO v_active FROM doctors WHERE doctor_id = NEW.doctor_id;
        IF v_active IS NULL OR v_active = 0 THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor is not active';
        END IF;

        IF NEW.resource_id IS NOT NULL THEN
            SELECT resource_type INTO v_rtype FROM facility_resources WHERE resource_id = NEW.resource_id;
        END IF;

        IF NEW.appt_type = 'SURGERY' AND (v_rtype IS NULL OR v_rtype <> 'OPERATING_THEATER') THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A surgery needs an operating theater';
        END IF;
        IF NEW.appt_type = 'DIAGNOSTIC' AND (v_rtype IS NULL OR v_rtype <> 'DIAGNOSTIC_EQUIPMENT') THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A diagnostic test needs diagnostic equipment';
        END IF;

        IF EXISTS (SELECT 1 FROM appointments a
                    WHERE a.doctor_id = NEW.doctor_id
                      AND a.status IN ('SCHEDULED','CHECKED_IN','COMPLETED')
                      AND NEW.start_time < a.end_time AND NEW.end_time > a.start_time) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor is already booked for this time';
        END IF;

        IF NEW.resource_id IS NOT NULL AND
           EXISTS (SELECT 1 FROM appointments a
                    WHERE a.resource_id = NEW.resource_id
                      AND a.status IN ('SCHEDULED','CHECKED_IN','COMPLETED')
                      AND NEW.start_time < a.end_time AND NEW.end_time > a.start_time) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Resource is already booked for this time';
        END IF;

        IF EXISTS (SELECT 1 FROM appointments a
                    WHERE a.patient_id = NEW.patient_id
                      AND a.status IN ('SCHEDULED','CHECKED_IN','COMPLETED')
                      AND NEW.start_time < a.end_time AND NEW.end_time > a.start_time) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient already has an appointment at this time';
        END IF;
    END IF;
END$$

CREATE TRIGGER trg_appointments_bu
BEFORE UPDATE ON appointments
FOR EACH ROW
BEGIN
    IF NEW.doctor_id <> OLD.doctor_id
       OR NEW.patient_id <> OLD.patient_id
       OR NOT (NEW.resource_id <=> OLD.resource_id)
       OR NEW.start_time <> OLD.start_time
       OR NEW.end_time <> OLD.end_time THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'The slot cannot be edited. Cancel the appointment and book again';
    END IF;
    IF OLD.status IN ('COMPLETED','CANCELLED','NO_SHOW') AND NEW.status <> OLD.status THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A closed appointment cannot change status';
    END IF;
END$$

-- ---------------------------------------------------------------------
-- TRIGGERS: ENCOUNTERS, PRESCRIPTIONS, PII / PHI
-- ---------------------------------------------------------------------
CREATE TRIGGER trg_encounters_bi
BEFORE INSERT ON clinical_encounters
FOR EACH ROW
BEGIN
    IF NEW.encounter_type = 'INPATIENT' THEN
        IF EXISTS (SELECT 1 FROM clinical_encounters ce
                    WHERE ce.patient_id = NEW.patient_id
                      AND ce.encounter_type = 'INPATIENT'
                      AND (ce.discharge_time IS NULL OR ce.discharge_time > NEW.admit_time)
                      AND ce.admit_time < COALESCE(NEW.discharge_time, '9999-12-31 00:00:00')) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient already has an overlapping inpatient admission';
        END IF;
    END IF;
END$$

CREATE TRIGGER trg_encounters_ai
AFTER INSERT ON clinical_encounters
FOR EACH ROW
BEGIN
    CALL sp_write_audit('ENCOUNTER_CREATE', 'clinical_encounters', NEW.encounter_id, NEW.patient_id,
                        CONCAT(NEW.encounter_type, ' encounter opened'));
END$$

CREATE TRIGGER trg_encounters_au
AFTER UPDATE ON clinical_encounters
FOR EACH ROW
BEGIN
    IF NOT (OLD.discharge_time <=> NEW.discharge_time)
       OR NOT (OLD.disposition <=> NEW.disposition)
       OR NOT (OLD.primary_icd_code <=> NEW.primary_icd_code) THEN
        CALL sp_write_audit('ENCOUNTER_UPDATE', 'clinical_encounters', NEW.encounter_id, NEW.patient_id,
                            CONCAT('Disposition ', OLD.disposition, ' -> ', NEW.disposition));
    END IF;
END$$

-- Allergy safety check + same-patient check
CREATE TRIGGER trg_prescriptions_bi
BEFORE INSERT ON prescriptions
FOR EACH ROW
BEGIN
    DECLARE v_allergies VARCHAR(200) DEFAULT NULL;

    IF NOT EXISTS (SELECT 1 FROM clinical_encounters
                    WHERE encounter_id = NEW.encounter_id AND patient_id = NEW.patient_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'The encounter does not belong to this patient';
    END IF;

    SELECT allergies INTO v_allergies FROM patients_clinical WHERE patient_id = NEW.patient_id;
    IF v_allergies IS NOT NULL AND NEW.drug_class IS NOT NULL
       AND LOCATE(LOWER(NEW.drug_class), LOWER(v_allergies)) > 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Allergy alert: the patient is allergic to this drug class';
    END IF;
END$$

CREATE TRIGGER trg_prescriptions_ai
AFTER INSERT ON prescriptions
FOR EACH ROW
BEGIN
    CALL sp_write_audit('PRESCRIPTION', 'prescriptions', NEW.prescription_id, NEW.patient_id,
                        CONCAT('Prescribed ', NEW.drug_name));
END$$

CREATE TRIGGER trg_patients_pii_au
AFTER UPDATE ON patients_pii
FOR EACH ROW
BEGIN
    DECLARE v_changed VARCHAR(120) DEFAULT '';

    SET v_changed = CONCAT_WS(',',
        IF(NOT (OLD.first_name <=> NEW.first_name), 'first_name', NULL),
        IF(NOT (OLD.last_name <=> NEW.last_name), 'last_name', NULL),
        IF(NOT (OLD.date_of_birth <=> NEW.date_of_birth), 'date_of_birth', NULL),
        IF(NOT (OLD.phone <=> NEW.phone), 'phone', NULL),
        IF(NOT (OLD.email <=> NEW.email), 'email', NULL),
        IF(NOT (OLD.address_line <=> NEW.address_line), 'address_line', NULL));

    IF v_changed <> '' THEN
        CALL sp_write_audit('PII_UPDATE', 'patients_pii', NEW.patient_id, NEW.patient_id,
                            CONCAT('Fields changed: ', v_changed));
    END IF;
END$$

CREATE TRIGGER trg_patients_pii_bd
BEFORE DELETE ON patients_pii
FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient records cannot be deleted (legal retention)';
END$$

CREATE TRIGGER trg_patients_clinical_au
AFTER UPDATE ON patients_clinical
FOR EACH ROW
BEGIN
    DECLARE v_changed VARCHAR(120) DEFAULT '';

    SET v_changed = CONCAT_WS(',',
        IF(NOT (OLD.blood_group <=> NEW.blood_group), 'blood_group', NULL),
        IF(NOT (OLD.allergies <=> NEW.allergies), 'allergies', NULL),
        IF(NOT (OLD.chronic_conditions <=> NEW.chronic_conditions), 'chronic_conditions', NULL),
        IF(NOT (OLD.risk_level <=> NEW.risk_level), 'risk_level', NULL));

    IF v_changed <> '' THEN
        CALL sp_write_audit('CLINICAL_UPDATE', 'patients_clinical', NEW.patient_id, NEW.patient_id,
                            CONCAT('Fields changed: ', v_changed));
    END IF;
END$$

-- ---------------------------------------------------------------------
-- TRIGGERS: PAYMENTS AND CLAIMS
-- ---------------------------------------------------------------------
CREATE TRIGGER trg_payments_bi
BEFORE INSERT ON payments
FOR EACH ROW
BEGIN
    DECLARE v_cap    DECIMAL(12,2) DEFAULT NULL;
    DECLARE v_paid   DECIMAL(12,2) DEFAULT 0;
    DECLARE v_status VARCHAR(20)   DEFAULT NULL;

    IF NEW.payer_type = 'PATIENT' THEN
        SELECT patient_portion INTO v_cap FROM bills WHERE bill_id = NEW.bill_id;
        IF v_cap IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Bill not found';
        END IF;
        SELECT COALESCE(SUM(amount), 0) INTO v_paid
          FROM payments WHERE bill_id = NEW.bill_id AND payer_type = 'PATIENT';
        IF v_paid + NEW.amount > v_cap THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient payment is more than the patient portion of the bill';
        END IF;
    ELSE
        IF NEW.claim_id IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'An insurance payment must reference a claim';
        END IF;
        SELECT approved_amount, status INTO v_cap, v_status
          FROM insurance_claims WHERE claim_id = NEW.claim_id AND bill_id = NEW.bill_id;
        IF v_status IS NULL OR v_status NOT IN ('APPROVED','PARTIALLY_APPROVED') THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Insurance can only pay approved claims';
        END IF;
        SELECT COALESCE(SUM(amount), 0) INTO v_paid
          FROM payments WHERE claim_id = NEW.claim_id AND payer_type = 'INSURANCE';
        IF v_paid + NEW.amount > v_cap THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Insurance payment is more than the approved amount';
        END IF;
    END IF;
END$$

CREATE TRIGGER trg_payments_ai
AFTER INSERT ON payments
FOR EACH ROW
BEGIN
    DECLARE v_total      DECIMAL(12,2) DEFAULT 0;
    DECLARE v_paid       DECIMAL(12,2) DEFAULT 0;
    DECLARE v_claim_paid DECIMAL(12,2) DEFAULT 0;
    DECLARE v_approved   DECIMAL(12,2) DEFAULT NULL;
    DECLARE v_patient    INT DEFAULT NULL;

    SELECT total_amount, patient_id INTO v_total, v_patient FROM bills WHERE bill_id = NEW.bill_id;
    SELECT COALESCE(SUM(amount), 0) INTO v_paid FROM payments WHERE bill_id = NEW.bill_id;

    UPDATE bills
       SET status = CASE WHEN v_paid >= v_total THEN 'PAID'
                         WHEN v_paid > 0        THEN 'PARTIALLY_PAID'
                         ELSE status END
     WHERE bill_id = NEW.bill_id;

    IF NEW.payer_type = 'INSURANCE' AND NEW.claim_id IS NOT NULL THEN
        SELECT COALESCE(SUM(amount), 0) INTO v_claim_paid
          FROM payments WHERE claim_id = NEW.claim_id AND payer_type = 'INSURANCE';
        SELECT approved_amount INTO v_approved FROM insurance_claims WHERE claim_id = NEW.claim_id;
        IF v_approved IS NOT NULL AND v_claim_paid >= v_approved THEN
            UPDATE insurance_claims
               SET status = 'PAID', paid_date = DATE(NEW.paid_at)
             WHERE claim_id = NEW.claim_id;
        END IF;
    END IF;

    CALL sp_write_audit('PAYMENT', 'payments', NEW.payment_id, v_patient,
                        CONCAT(NEW.payer_type, ' payment of ', NEW.amount));
END$$

CREATE TRIGGER trg_claims_au
AFTER UPDATE ON insurance_claims
FOR EACH ROW
BEGIN
    IF NOT (OLD.status <=> NEW.status) THEN
        CALL sp_write_audit('CLAIM_STATUS', 'insurance_claims', NEW.claim_id, NULL,
                            CONCAT(OLD.status, ' -> ', NEW.status));
    END IF;
END$$

-- ---------------------------------------------------------------------
-- PROCEDURE: PHI ACCESS (every access, allowed or denied, is written to the audit chain)
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_view_patient_record (IN p_patient_id INT, IN p_purpose VARCHAR(200))
BEGIN
    DECLARE v_role VARCHAR(20);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_role = fn_current_role();

    START TRANSACTION;

    IF NOT EXISTS (SELECT 1 FROM patients_pii WHERE patient_id = p_patient_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient not found';
    END IF;

    IF v_role IN ('CLINICIAN','ADMIN') THEN
        CALL sp_write_audit('PHI_ACCESS', 'patients_clinical', p_patient_id, p_patient_id, p_purpose);
        COMMIT;

        SELECT p.patient_id, p.mrn, p.first_name, p.last_name, p.date_of_birth, p.gender,
               p.phone, p.email, c.blood_group, c.allergies, c.chronic_conditions, c.risk_level
          FROM patients_pii p
          JOIN patients_clinical c ON c.patient_id = p.patient_id
         WHERE p.patient_id = p_patient_id;
    ELSE
        CALL sp_write_audit('PHI_ACCESS_DENIED', 'patients_clinical', p_patient_id, p_patient_id,
                            CONCAT('Blocked role: ', v_role));
        COMMIT;

        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Access denied: your role cannot view protected health information';
    END IF;
END$$

-- ---------------------------------------------------------------------
-- PROCEDURES: SCHEDULING WITH PESSIMISTIC LOCKING + WAITLIST PROMOTION
-- ---------------------------------------------------------------------

-- Book a slot. The doctor row (and the resource row) are locked with FOR UPDATE, so two sessions
-- trying to book the same doctor/resource are served one after the other: no double booking.
-- If the slot is taken, the request goes to the waitlist instead.
CREATE PROCEDURE sp_book_appointment (
    IN  p_patient_id  INT,
    IN  p_doctor_id   INT,
    IN  p_resource_id INT,
    IN  p_appt_type   VARCHAR(20),
    IN  p_start       DATETIME,
    IN  p_end         DATETIME,
    IN  p_priority    TINYINT,
    IN  p_notes       VARCHAR(200),
    OUT p_result      VARCHAR(20),
    OUT p_appointment_id INT
)
BEGIN
    DECLARE v_doctor   INT DEFAULT NULL;
    DECLARE v_resource INT DEFAULT NULL;
    DECLARE v_conflict INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET p_result = NULL;
    SET p_appointment_id = NULL;

    START TRANSACTION;

    IF p_start < NOW() THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'An appointment cannot start in the past';
    END IF;
    IF p_end <= p_start THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'End time must be after start time';
    END IF;
    IF DATE(p_start) <> DATE(p_end) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'An appointment must start and end on the same day';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM patients_pii WHERE patient_id = p_patient_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient not found';
    END IF;

    -- PESSIMISTIC LOCKS (always in the same order: doctor first, then resource)
    SELECT doctor_id INTO v_doctor
      FROM doctors
     WHERE doctor_id = p_doctor_id AND is_active = 1
       FOR UPDATE;
    IF v_doctor IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor not found or inactive';
    END IF;

    IF p_resource_id IS NOT NULL THEN
        SELECT resource_id INTO v_resource
          FROM facility_resources
         WHERE resource_id = p_resource_id AND is_active = 1 AND status = 'AVAILABLE'
           FOR UPDATE;
        IF v_resource IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Resource not found, inactive or under maintenance';
        END IF;
    END IF;

    SELECT COUNT(*) INTO v_conflict
      FROM appointments a
     WHERE a.status IN ('SCHEDULED','CHECKED_IN','COMPLETED')
       AND p_start < a.end_time AND p_end > a.start_time
       AND (a.doctor_id = p_doctor_id
            OR (p_resource_id IS NOT NULL AND a.resource_id = p_resource_id)
            OR a.patient_id = p_patient_id);

    IF v_conflict > 0 THEN
        INSERT INTO waitlist_queue (patient_id, doctor_id, resource_id, appt_type,
                                    desired_start, desired_end, priority)
        VALUES (p_patient_id, p_doctor_id, p_resource_id, p_appt_type, p_start, p_end,
                COALESCE(p_priority, 3));
        SET p_result = 'WAITLISTED';
    ELSE
        INSERT INTO appointments (patient_id, doctor_id, resource_id, appt_type,
                                  start_time, end_time, status, notes)
        VALUES (p_patient_id, p_doctor_id, p_resource_id, p_appt_type,
                p_start, p_end, 'SCHEDULED', p_notes);
        SET p_appointment_id = LAST_INSERT_ID();
        SET p_result = 'BOOKED';
    END IF;

    COMMIT;
END$$

-- Cancel an appointment and PROMOTE the best waiting request that fits the freed slot.
-- FOR UPDATE SKIP LOCKED lets several sessions work on the waitlist without blocking each other.
CREATE PROCEDURE sp_cancel_appointment (
    IN  p_appointment_id INT,
    OUT p_promoted_appointment_id INT
)
BEGIN
    DECLARE v_status   VARCHAR(20) DEFAULT NULL;
    DECLARE v_doctor   INT DEFAULT NULL;
    DECLARE v_lock     INT DEFAULT NULL;
    DECLARE v_resource INT DEFAULT NULL;
    DECLARE v_start    DATETIME;
    DECLARE v_end      DATETIME;
    DECLARE v_wait_id      INT DEFAULT NULL;
    DECLARE v_wait_patient INT DEFAULT NULL;
    DECLARE v_wait_start   DATETIME;
    DECLARE v_wait_end     DATETIME;
    DECLARE v_wait_type    VARCHAR(20);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET p_promoted_appointment_id = NULL;

    START TRANSACTION;

    SELECT doctor_id INTO v_doctor FROM appointments WHERE appointment_id = p_appointment_id;
    IF v_doctor IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment not found';
    END IF;

    -- lock order: doctor row first (same as booking), then the appointment row
    SELECT doctor_id INTO v_lock FROM doctors WHERE doctor_id = v_doctor FOR UPDATE;

    SELECT status, resource_id, start_time, end_time
      INTO v_status, v_resource, v_start, v_end
      FROM appointments
     WHERE appointment_id = p_appointment_id
       FOR UPDATE;

    IF v_status <> 'SCHEDULED' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only SCHEDULED appointments can be cancelled';
    END IF;

    UPDATE appointments SET status = 'CANCELLED' WHERE appointment_id = p_appointment_id;

    -- best waiting request: same doctor and resource, fits inside the freed slot,
    -- and the patient has no other appointment at that time
    SELECT w.waitlist_id, w.patient_id, w.desired_start, w.desired_end, w.appt_type
      INTO v_wait_id, v_wait_patient, v_wait_start, v_wait_end, v_wait_type
      FROM waitlist_queue w
     WHERE w.status = 'WAITING'
       AND w.doctor_id = v_doctor
       AND w.resource_id <=> v_resource
       AND w.desired_start >= v_start
       AND w.desired_end <= v_end
       AND w.desired_start >= NOW()
       AND NOT EXISTS (SELECT 1 FROM appointments a
                        WHERE a.patient_id = w.patient_id
                          AND a.status IN ('SCHEDULED','CHECKED_IN','COMPLETED')
                          AND w.desired_start < a.end_time AND w.desired_end > a.start_time)
     ORDER BY w.priority, w.queued_at
     LIMIT 1
       FOR UPDATE SKIP LOCKED;

    IF v_wait_id IS NOT NULL THEN
        INSERT INTO appointments (patient_id, doctor_id, resource_id, appt_type,
                                  start_time, end_time, status, notes)
        VALUES (v_wait_patient, v_doctor, v_resource, v_wait_type,
                v_wait_start, v_wait_end, 'SCHEDULED', 'Promoted from waitlist');
        SET p_promoted_appointment_id = LAST_INSERT_ID();

        UPDATE waitlist_queue
           SET status = 'PROMOTED', promoted_appointment_id = p_promoted_appointment_id
         WHERE waitlist_id = v_wait_id;

        CALL sp_write_audit('WAITLIST_PROMOTED', 'waitlist_queue', v_wait_id, v_wait_patient,
                            CONCAT('Promoted to appointment ', p_promoted_appointment_id));
    END IF;

    COMMIT;
END$$

-- ---------------------------------------------------------------------
-- PROCEDURES: HIGH-CONCURRENCY TRIAGE, ADMISSION, DISCHARGE
-- ---------------------------------------------------------------------

-- A doctor takes the most urgent waiting patient. SKIP LOCKED means two doctors pressing the
-- button at the same moment get two DIFFERENT patients (no waiting, no duplicates).
CREATE PROCEDURE sp_claim_next_triage (
    IN  p_doctor_id    INT,
    OUT p_triage_id    INT,
    OUT p_encounter_id INT
)
BEGIN
    DECLARE v_dept      INT DEFAULT NULL;
    DECLARE v_patient   INT DEFAULT NULL;
    DECLARE v_complaint VARCHAR(200) DEFAULT NULL;
    DECLARE v_triage    INT DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET p_triage_id = NULL;
    SET p_encounter_id = NULL;

    SELECT department_id INTO v_dept FROM doctors WHERE doctor_id = p_doctor_id AND is_active = 1;
    IF v_dept IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor not found or inactive';
    END IF;

    START TRANSACTION;

    SELECT triage_id, patient_id, chief_complaint
      INTO v_triage, v_patient, v_complaint
      FROM triage_queue
     WHERE status = 'WAITING'
     ORDER BY acuity_level, arrival_time
     LIMIT 1
       FOR UPDATE SKIP LOCKED;

    IF v_triage IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No patients are waiting in the triage queue';
    END IF;

    INSERT INTO clinical_encounters (patient_id, doctor_id, department_id, encounter_type,
                                     admit_time, disposition, chief_complaint)
    VALUES (v_patient, p_doctor_id, v_dept, 'EMERGENCY', NOW(), 'STILL_ADMITTED', v_complaint);
    SET p_encounter_id = LAST_INSERT_ID();

    UPDATE triage_queue
       SET status = 'IN_TREATMENT', assigned_doctor_id = p_doctor_id,
           taken_at = NOW(), encounter_id = p_encounter_id
     WHERE triage_id = v_triage;

    SET p_triage_id = v_triage;

    COMMIT;
END$$

CREATE PROCEDURE sp_admit_patient (
    IN  p_patient_id     INT,
    IN  p_doctor_id      INT,
    IN  p_encounter_type VARCHAR(20),
    IN  p_complaint      VARCHAR(200),
    OUT p_encounter_id   INT
)
BEGIN
    DECLARE v_dept INT DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    IF NOT EXISTS (SELECT 1 FROM patients_pii WHERE patient_id = p_patient_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient not found';
    END IF;

    SELECT department_id INTO v_dept FROM doctors WHERE doctor_id = p_doctor_id AND is_active = 1;
    IF v_dept IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor not found or inactive';
    END IF;

    INSERT INTO clinical_encounters (patient_id, doctor_id, department_id, encounter_type,
                                     admit_time, disposition, chief_complaint)
    VALUES (p_patient_id, p_doctor_id, v_dept, p_encounter_type, NOW(), 'STILL_ADMITTED', p_complaint);
    SET p_encounter_id = LAST_INSERT_ID();

    COMMIT;
END$$

CREATE PROCEDURE sp_discharge_patient (
    IN p_encounter_id INT,
    IN p_disposition  VARCHAR(20),
    IN p_icd_code     VARCHAR(10)
)
BEGIN
    DECLARE v_admit     DATETIME DEFAULT NULL;
    DECLARE v_discharge DATETIME DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT admit_time, discharge_time INTO v_admit, v_discharge
      FROM clinical_encounters
     WHERE encounter_id = p_encounter_id
       FOR UPDATE;

    IF v_admit IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Encounter not found';
    END IF;
    IF v_discharge IS NOT NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'This encounter is already discharged';
    END IF;
    IF p_disposition = 'STILL_ADMITTED' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Choose a discharge disposition such as HOME or TRANSFER';
    END IF;

    UPDATE clinical_encounters
       SET discharge_time   = GREATEST(NOW(), admit_time),
           disposition      = p_disposition,
           primary_icd_code = COALESCE(p_icd_code, primary_icd_code)
     WHERE encounter_id = p_encounter_id;

    IF p_icd_code IS NOT NULL THEN
        INSERT IGNORE INTO encounter_diagnoses (encounter_id, icd_code, is_primary)
        VALUES (p_encounter_id, p_icd_code, 1);
    END IF;

    UPDATE triage_queue SET status = 'COMPLETED'
     WHERE encounter_id = p_encounter_id AND status = 'IN_TREATMENT';

    COMMIT;
END$$

-- ---------------------------------------------------------------------
-- PROCEDURES: CLINICAL PATHWAYS
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_start_pathway (
    IN  p_patient_id INT,
    IN  p_pathway_id INT,
    OUT p_patient_pathway_id INT
)
BEGIN
    DECLARE v_root INT DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    IF NOT EXISTS (SELECT 1 FROM patients_pii WHERE patient_id = p_patient_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient not found';
    END IF;

    SELECT stage_id INTO v_root
      FROM pathway_stages
     WHERE pathway_id = p_pathway_id AND parent_stage_id IS NULL
     ORDER BY stage_order
     LIMIT 1;
    IF v_root IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Pathway not found or it has no stages';
    END IF;

    IF EXISTS (SELECT 1 FROM patient_pathways
                WHERE patient_id = p_patient_id AND pathway_id = p_pathway_id AND status = 'ACTIVE') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'The patient already has this pathway active';
    END IF;

    INSERT INTO patient_pathways (patient_id, pathway_id, started_on, status, current_stage_id)
    VALUES (p_patient_id, p_pathway_id, CURDATE(), 'ACTIVE', v_root);
    SET p_patient_pathway_id = LAST_INSERT_ID();

    INSERT INTO patient_pathway_stages (patient_pathway_id, stage_id, status, started_at)
    VALUES (p_patient_pathway_id, v_root, 'IN_PROGRESS', NOW());

    CALL sp_write_audit('PATHWAY_START', 'patient_pathways', p_patient_pathway_id, p_patient_id,
                        'Clinical pathway started');

    COMMIT;
END$$

-- Complete the current stage and move to the next one (the next child stage in order)
CREATE PROCEDURE sp_advance_pathway (IN p_patient_pathway_id INT)
BEGIN
    DECLARE v_status  VARCHAR(20) DEFAULT NULL;
    DECLARE v_current INT DEFAULT NULL;
    DECLARE v_next    INT DEFAULT NULL;
    DECLARE v_patient INT DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT status, current_stage_id, patient_id
      INTO v_status, v_current, v_patient
      FROM patient_pathways
     WHERE patient_pathway_id = p_patient_pathway_id
       FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient pathway not found';
    END IF;
    IF v_status <> 'ACTIVE' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only an ACTIVE pathway can be advanced';
    END IF;

    UPDATE patient_pathway_stages
       SET status = 'COMPLETED', completed_at = NOW()
     WHERE patient_pathway_id = p_patient_pathway_id AND stage_id = v_current;

    SELECT stage_id INTO v_next
      FROM pathway_stages
     WHERE parent_stage_id = v_current
     ORDER BY stage_order
     LIMIT 1;

    IF v_next IS NULL THEN
        UPDATE patient_pathways SET status = 'COMPLETED'
         WHERE patient_pathway_id = p_patient_pathway_id;
        CALL sp_write_audit('PATHWAY_COMPLETE', 'patient_pathways', p_patient_pathway_id, v_patient,
                            'Clinical pathway completed');
    ELSE
        INSERT INTO patient_pathway_stages (patient_pathway_id, stage_id, status, started_at)
        VALUES (p_patient_pathway_id, v_next, 'IN_PROGRESS', NOW());
        UPDATE patient_pathways SET current_stage_id = v_next
         WHERE patient_pathway_id = p_patient_pathway_id;
        CALL sp_write_audit('PATHWAY_ADVANCE', 'patient_pathways', p_patient_pathway_id, v_patient,
                            CONCAT('Moved to stage ', v_next));
    END IF;

    COMMIT;
END$$

-- ---------------------------------------------------------------------
-- PROCEDURES: BILLING, CLAIMS, PAYMENTS
-- ---------------------------------------------------------------------

-- Build the bill for a discharged encounter and split it into insurance / patient portions
CREATE PROCEDURE sp_generate_bill (IN p_encounter_id INT, OUT p_bill_id INT)
BEGIN
    DECLARE v_patient   INT DEFAULT NULL;
    DECLARE v_type      VARCHAR(20) DEFAULT NULL;
    DECLARE v_discharge DATETIME DEFAULT NULL;
    DECLARE v_los_hours INT DEFAULT 0;
    DECLARE v_appt      INT DEFAULT NULL;
    DECLARE v_consult   DECIMAL(12,2) DEFAULT 0;
    DECLARE v_bed       DECIMAL(12,2) DEFAULT 0;
    DECLARE v_pharm     DECIMAL(12,2) DEFAULT 0;
    DECLARE v_facility  DECIMAL(12,2) DEFAULT 0;
    DECLARE v_total     DECIMAL(12,2) DEFAULT 0;
    DECLARE v_policy    INT DEFAULT NULL;
    DECLARE v_cov       INT DEFAULT 0;
    DECLARE v_copay     DECIMAL(10,2) DEFAULT 0;
    DECLARE v_ins       DECIMAL(12,2) DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT patient_id, encounter_type, discharge_time, los_hours, appointment_id
      INTO v_patient, v_type, v_discharge, v_los_hours, v_appt
      FROM clinical_encounters
     WHERE encounter_id = p_encounter_id
       FOR UPDATE;

    IF v_patient IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Encounter not found';
    END IF;
    IF v_discharge IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'The encounter is not discharged yet';
    END IF;
    IF EXISTS (SELECT 1 FROM bills WHERE encounter_id = p_encounter_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A bill already exists for this encounter';
    END IF;

    SET v_consult = CASE v_type WHEN 'OUTPATIENT' THEN 1200 WHEN 'EMERGENCY' THEN 2500 ELSE 3000 END;
    IF v_type = 'INPATIENT' THEN
        SET v_bed = GREATEST(CEIL(v_los_hours / 24), 1) * 4500;
    END IF;

    SELECT COALESCE(SUM(quantity * unit_price), 0) INTO v_pharm
      FROM prescriptions WHERE encounter_id = p_encounter_id;

    IF v_appt IS NOT NULL THEN
        SELECT COALESCE(ROUND(fr.hourly_rate * TIMESTAMPDIFF(MINUTE, a.start_time, a.end_time) / 60, 2), 0)
          INTO v_facility
          FROM appointments a
          JOIN facility_resources fr ON fr.resource_id = a.resource_id
         WHERE a.appointment_id = v_appt;
    END IF;

    SET v_total = v_consult + v_bed + v_pharm + v_facility;

    SELECT policy_id, coverage_pct, copay_amount
      INTO v_policy, v_cov, v_copay
      FROM patient_policies
     WHERE patient_id = v_patient
       AND DATE(v_discharge) BETWEEN valid_from AND valid_to
     ORDER BY policy_id
     LIMIT 1;

    IF v_policy IS NOT NULL THEN
        SET v_ins = ROUND(GREATEST(v_total - v_copay, 0) * v_cov / 100, 2);
    END IF;

    INSERT INTO bills (encounter_id, patient_id, policy_id, bill_date,
                       total_amount, insurance_portion, patient_portion)
    VALUES (p_encounter_id, v_patient, v_policy, DATE(v_discharge),
            v_total, v_ins, v_total - v_ins);
    SET p_bill_id = LAST_INSERT_ID();

    INSERT INTO bill_items (bill_id, item_type, description, amount)
    VALUES (p_bill_id, 'CONSULTATION', 'Doctor consultation fee', v_consult);
    IF v_bed > 0 THEN
        INSERT INTO bill_items (bill_id, item_type, description, amount)
        VALUES (p_bill_id, 'BED', 'Bed and nursing charges', v_bed);
    END IF;
    IF v_facility > 0 THEN
        INSERT INTO bill_items (bill_id, item_type, description, amount)
        VALUES (p_bill_id, 'FACILITY', 'Theater / equipment usage', v_facility);
    END IF;
    IF v_pharm > 0 THEN
        INSERT INTO bill_items (bill_id, item_type, description, amount)
        VALUES (p_bill_id, 'PHARMACY', 'Medicines', v_pharm);
    END IF;

    COMMIT;
END$$

-- Bill every discharged encounter that has no bill yet
CREATE PROCEDURE sp_generate_pending_bills (OUT p_count INT)
BEGIN
    DECLARE v_last INT DEFAULT 0;
    DECLARE v_enc  INT DEFAULT NULL;
    DECLARE v_bill INT DEFAULT NULL;

    SET p_count = 0;

    bill_loop: LOOP
        SET v_enc = NULL;
        SELECT MIN(e.encounter_id) INTO v_enc
          FROM clinical_encounters e
         WHERE e.encounter_id > v_last
           AND e.discharge_time IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM bills b WHERE b.encounter_id = e.encounter_id);

        IF v_enc IS NULL THEN
            LEAVE bill_loop;
        END IF;

        CALL sp_generate_bill(v_enc, v_bill);
        SET p_count = p_count + 1;
        SET v_last = v_enc;
    END LOOP;
END$$

CREATE PROCEDURE sp_submit_claim (
    IN  p_bill_id      INT,
    IN  p_submitted_on DATE,
    OUT p_claim_id     INT
)
BEGIN
    DECLARE v_policy INT DEFAULT NULL;
    DECLARE v_ins    DECIMAL(12,2) DEFAULT NULL;
    DECLARE v_date   DATE;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT policy_id, insurance_portion INTO v_policy, v_ins
      FROM bills WHERE bill_id = p_bill_id FOR UPDATE;

    IF v_ins IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Bill not found';
    END IF;
    IF v_policy IS NULL OR v_ins <= 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'This bill has no insurance portion to claim';
    END IF;
    IF EXISTS (SELECT 1 FROM insurance_claims WHERE bill_id = p_bill_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A claim already exists for this bill';
    END IF;

    SET v_date = COALESCE(p_submitted_on, CURDATE());

    INSERT INTO insurance_claims (bill_id, policy_id, submitted_date, claimed_amount, status)
    VALUES (p_bill_id, v_policy, v_date, v_ins, 'SUBMITTED');
    SET p_claim_id = LAST_INSERT_ID();

    UPDATE insurance_claims
       SET claim_number = CONCAT('CLM-', YEAR(v_date), '-', LPAD(p_claim_id, 6, '0'))
     WHERE claim_id = p_claim_id;

    COMMIT;
END$$

CREATE PROCEDURE sp_submit_pending_claims (OUT p_count INT)
BEGIN
    DECLARE v_last  INT DEFAULT 0;
    DECLARE v_bill  INT DEFAULT NULL;
    DECLARE v_date  DATE;
    DECLARE v_claim INT DEFAULT NULL;

    SET p_count = 0;

    claim_loop: LOOP
        SET v_bill = NULL;
        SELECT MIN(b.bill_id) INTO v_bill
          FROM bills b
         WHERE b.bill_id > v_last
           AND b.policy_id IS NOT NULL
           AND b.insurance_portion > 0
           AND NOT EXISTS (SELECT 1 FROM insurance_claims c WHERE c.bill_id = b.bill_id);

        IF v_bill IS NULL THEN
            LEAVE claim_loop;
        END IF;

        SELECT LEAST(DATE_ADD(bill_date, INTERVAL 1 DAY), CURDATE()) INTO v_date
          FROM bills WHERE bill_id = v_bill;

        CALL sp_submit_claim(v_bill, v_date, v_claim);
        SET p_count = p_count + 1;
        SET v_last = v_bill;
    END LOOP;
END$$

-- Insurer decision: APPROVED, PARTIALLY_APPROVED or DENIED.
-- The unpaid part moves to the patient (bills.insurance_portion + bills.patient_portion = total).
CREATE PROCEDURE sp_adjudicate_claim (
    IN p_claim_id        INT,
    IN p_decision        VARCHAR(20),
    IN p_approved_amount DECIMAL(12,2),
    IN p_denial_code     VARCHAR(20),
    IN p_adjudicated_on  DATE
)
BEGIN
    DECLARE v_status   VARCHAR(20) DEFAULT NULL;
    DECLARE v_bill     INT DEFAULT NULL;
    DECLARE v_claimed  DECIMAL(12,2) DEFAULT 0;
    DECLARE v_submit   DATE;
    DECLARE v_approved DECIMAL(12,2) DEFAULT 0;
    DECLARE v_date     DATE;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    IF p_decision NOT IN ('APPROVED','PARTIALLY_APPROVED','DENIED') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Decision must be APPROVED, PARTIALLY_APPROVED or DENIED';
    END IF;

    SELECT status, bill_id, claimed_amount, submitted_date
      INTO v_status, v_bill, v_claimed, v_submit
      FROM insurance_claims
     WHERE claim_id = p_claim_id
       FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Claim not found';
    END IF;
    IF v_status <> 'SUBMITTED' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only SUBMITTED claims can be adjudicated';
    END IF;

    SET v_date = COALESCE(p_adjudicated_on, CURDATE());
    IF v_date < v_submit THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Decision date cannot be before the submission date';
    END IF;

    IF p_decision = 'APPROVED' THEN
        SET v_approved = v_claimed;
    ELSEIF p_decision = 'PARTIALLY_APPROVED' THEN
        IF p_approved_amount IS NULL OR p_approved_amount <= 0 OR p_approved_amount >= v_claimed THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A partial approval must be more than 0 and less than the claimed amount';
        END IF;
        SET v_approved = p_approved_amount;
    ELSE
        IF p_denial_code IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A denial reason code is required';
        END IF;
        SET v_approved = 0;
    END IF;

    UPDATE insurance_claims
       SET status             = p_decision,
           approved_amount    = v_approved,
           denial_reason_code = IF(p_decision = 'APPROVED', NULL, p_denial_code),
           adjudicated_date   = v_date
     WHERE claim_id = p_claim_id;

    UPDATE bills
       SET insurance_portion = v_approved,
           patient_portion   = total_amount - v_approved
     WHERE bill_id = v_bill;

    COMMIT;
END$$

CREATE PROCEDURE sp_record_payment (
    IN p_bill_id  INT,
    IN p_claim_id INT,
    IN p_payer    VARCHAR(20),
    IN p_amount   DECIMAL(12,2),
    IN p_method   VARCHAR(20),
    IN p_reference VARCHAR(30)
)
BEGIN
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    INSERT INTO payments (bill_id, claim_id, payer_type, amount, payment_method, reference_no)
    VALUES (p_bill_id, p_claim_id, p_payer, p_amount, p_method, p_reference);

    COMMIT;
END$$

-- Used only while loading the sample data (dropped at the end of the script)
CREATE PROCEDURE sp_seed_adjudicate ()
BEGIN
    DECLARE v_last  INT DEFAULT 0;
    DECLARE v_claim INT DEFAULT NULL;
    DECLARE v_amt   DECIMAL(12,2);
    DECLARE v_sub   DATE;
    DECLARE v_date  DATE;

    seed_loop: LOOP
        SET v_claim = NULL;
        SELECT MIN(claim_id) INTO v_claim
          FROM insurance_claims
         WHERE claim_id > v_last AND status = 'SUBMITTED';

        IF v_claim IS NULL THEN
            LEAVE seed_loop;
        END IF;

        IF MOD(v_claim, 9) <> 0 THEN                      -- every 9th claim stays pending
            SELECT claimed_amount, submitted_date INTO v_amt, v_sub
              FROM insurance_claims WHERE claim_id = v_claim;
            SET v_date = LEAST(DATE_ADD(v_sub, INTERVAL (3 + MOD(v_claim, 70)) DAY), CURDATE());

            IF MOD(v_claim, 10) IN (0, 1) THEN
                CALL sp_adjudicate_claim(v_claim, 'DENIED', 0,
                    ELT(MOD(v_claim, 5) + 1, 'MED_NECESSITY', 'NO_PREAUTH', 'CODING_ERROR', 'TIMELY_FILING', 'NOT_COVERED'),
                    v_date);
            ELSEIF MOD(v_claim, 10) = 2 THEN
                CALL sp_adjudicate_claim(v_claim, 'PARTIALLY_APPROVED', ROUND(v_amt * 0.7, 2), 'CODING_ERROR', v_date);
            ELSE
                CALL sp_adjudicate_claim(v_claim, 'APPROVED', v_amt, NULL, v_date);
            END IF;
        END IF;

        SET v_last = v_claim;
    END LOOP;
END$$

DELIMITER ;

-- =====================================================================
-- PART 3: SAMPLE DATA
-- (dates are relative to the day you run the script, so the reports always have data)
-- Audit logging is switched off while loading and switched on again at the end.
-- =====================================================================
SET @audit_enabled = 0;

-- helper numbers 1..60 (temporary, removed at the end)
CREATE TEMPORARY TABLE tmp_nums (n INT PRIMARY KEY);
INSERT INTO tmp_nums (n)
WITH RECURSIVE seq AS (
    SELECT 1 AS n
    UNION ALL
    SELECT n + 1 FROM seq WHERE n < 60
)
SELECT n FROM seq;

INSERT INTO dim_hours (hour_of_day)
WITH RECURSIVE h AS (
    SELECT 0 AS x
    UNION ALL
    SELECT x + 1 FROM h WHERE x < 23
)
SELECT x FROM h;

INSERT INTO dim_weekdays (weekday_no, weekday_name)
WITH RECURSIVE w AS (
    SELECT 1 AS d
    UNION ALL
    SELECT d + 1 FROM w WHERE d < 7
)
SELECT d, ELT(d, 'Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday') FROM w;

-- 3.1 Departments, doctors ----------------------------------------------------
INSERT INTO departments (department_id, department_name, floor_no, phone_ext) VALUES
( 1,'Cardiology',        2,'2101'),
( 2,'Pulmonology',       2,'2102'),
( 3,'Endocrinology',     3,'3101'),
( 4,'Urology',           3,'3102'),
( 5,'General Surgery',   1,'1101'),
( 6,'Orthopedics',       1,'1102'),
( 7,'Oncology',          4,'4101'),
( 8,'Neurology',         4,'4102'),
( 9,'Radiology',         0,'0101'),
(10,'Emergency',         0,'0102'),
(11,'Obstetrics',        3,'3103');

INSERT INTO doctors (doctor_id, license_no, full_name, specialty, department_id) VALUES
( 1,'LIC-1001','Dr. Arvind Rao',          'Cardiologist',          1),
( 2,'LIC-1002','Dr. Meera Nair',          'Cardiologist',          1),
( 3,'LIC-1003','Dr. Sanjay Gupta',        'Pulmonologist',         2),
( 4,'LIC-1004','Dr. Priya Menon',         'Endocrinologist',       3),
( 5,'LIC-1005','Dr. Rakesh Iyer',         'Urologist',             4),
( 6,'LIC-1006','Dr. Kavita Shah',         'General Surgeon',       5),
( 7,'LIC-1007','Dr. Imran Qureshi',       'General Surgeon',       5),
( 8,'LIC-1008','Dr. Lakshmi Narayan',     'General Surgeon',       5),
( 9,'LIC-1009','Dr. Vikram Singh',        'Orthopedic Surgeon',    6),
(10,'LIC-1010','Dr. Anita Desai',         'Orthopedic Surgeon',    6),
(11,'LIC-1011','Dr. Rahul Bose',          'Oncologist',            7),
(12,'LIC-1012','Dr. Sunita Pillai',       'Neurologist',           8),
(13,'LIC-1013','Dr. Karthik Subramanian', 'Radiologist',           9),
(14,'LIC-1014','Dr. Farah Khan',          'Radiologist',           9),
(15,'LIC-1015','Dr. Deepak Joshi',        'Emergency Physician',  10),
(16,'LIC-1016','Dr. Nandini Rao',         'Obstetrician',         11);

-- 3.2 ICD-10 codes, resources, insurance masters -------------------------------
INSERT INTO diagnoses_icd10 (icd_code, description, group_name, department_id, typical_los_days, is_chronic) VALUES
('I21.9',   'Acute myocardial infarction, unspecified',          'Cardiovascular',        1,  5, 0),
('I50.9',   'Heart failure, unspecified',                        'Cardiovascular',        1,  6, 1),
('J18.9',   'Pneumonia, unspecified organism',                   'Respiratory',           2,  5, 0),
('J44.1',   'COPD with acute exacerbation',                      'Respiratory',           2,  6, 1),
('E11.9',   'Type 2 diabetes mellitus without complications',    'Endocrine & Metabolic', 3,  3, 1),
('N39.0',   'Urinary tract infection, site not specified',       'Genitourinary',         4,  3, 0),
('K35.80',  'Unspecified acute appendicitis',                    'Digestive',             5,  2, 0),
('S72.001A','Fracture of neck of right femur, initial encounter','Injury & Trauma',       6,  8, 0),
('C34.90',  'Malignant neoplasm of unspecified lung',            'Oncology',              7,  7, 1),
('I63.9',   'Cerebral infarction, unspecified',                  'Neurological',          8,  9, 0),
('A41.9',   'Sepsis, unspecified organism',                      'Infectious Disease',   10, 10, 0),
('O80',     'Encounter for full-term uncomplicated delivery',    'Maternity',            11,  2, 0);

INSERT INTO facility_resources (resource_id, resource_code, resource_name, resource_type, department_id, hourly_rate) VALUES
(1,'OR-1',  'Operating Theater 1', 'OPERATING_THEATER',    5, 18000.00),
(2,'OR-2',  'Operating Theater 2', 'OPERATING_THEATER',    6, 18000.00),
(3,'OR-3',  'Operating Theater 3', 'OPERATING_THEATER',    5, 20000.00),
(4,'MRI-1', 'MRI Scanner',         'DIAGNOSTIC_EQUIPMENT', 9,  6000.00),
(5,'CT-1',  'CT Scanner',          'DIAGNOSTIC_EQUIPMENT', 9,  4000.00);

INSERT INTO insurance_providers (provider_id, provider_name) VALUES
(1,'Star Health Insurance'),
(2,'HDFC Ergo Health'),
(3,'ICICI Lombard Health'),
(4,'New India Assurance');

INSERT INTO claim_denial_reasons (reason_code, description) VALUES
('MED_NECESSITY','Treatment not considered medically necessary'),
('NO_PREAUTH',   'Pre-authorization was not obtained'),
('CODING_ERROR', 'Diagnosis or procedure code error'),
('TIMELY_FILING','Claim filed after the allowed period'),
('NOT_COVERED',  'Service not covered by the policy');

-- 3.3 Clinical pathways (a tree of stages per pathway) -------------------------------
INSERT INTO clinical_pathways (pathway_id, pathway_name, description, primary_icd_code) VALUES
(1,'Acute Coronary Syndrome Care','From emergency triage to cardiac rehabilitation','I21.9'),
(2,'Hip Fracture Recovery',       'From admission to orthopedic follow-up',        'S72.001A'),
(3,'Lung Cancer Treatment',       'From diagnosis to surveillance',                'C34.90');

INSERT INTO pathway_stages (stage_id, pathway_id, parent_stage_id, stage_order, stage_name, expected_days, department_id) VALUES
( 1,1,NULL,1,'Emergency Triage & ECG',     1,10),
( 2,1,1,   1,'Cardiac Enzymes & Echo',     2, 1),
( 3,1,2,   1,'Coronary Angiography',       1, 1),
( 4,1,3,   1,'Angioplasty / Stenting',     2, 1),
( 5,1,3,   2,'Bypass Surgery (CABG)',      7, 5),
( 6,1,4,   1,'Cardiac Rehabilitation',    14, 1),
( 7,1,6,   1,'Cardiology Follow-up',      30, 1),
( 8,1,5,   1,'Post-CABG Recovery',        21, 1),
( 9,2,NULL,1,'Admission & Pre-op Work-up', 1, 6),
(10,2,9,   1,'Hip Surgery',                1, 6),
(11,2,10,  1,'Inpatient Physiotherapy',    5, 6),
(12,2,11,  1,'Rehabilitation Unit',       14, 6),
(13,2,12,  1,'Orthopedic Follow-up',      30, 6),
(14,3,NULL,1,'Diagnosis & Biopsy',         7, 7),
(15,3,14,  1,'Staging Scans (CT/PET)',     5, 9),
(16,3,15,  1,'Tumour Board Review',        3, 7),
(17,3,16,  1,'Chemotherapy Cycles',       60, 7),
(18,3,17,  1,'Radiotherapy',              30, 7),
(19,3,18,  1,'Surveillance Follow-up',    90, 7);

-- 3.4 Patients: identity (PII) and health data (PHI) are loaded into separate tables ---------
INSERT INTO patients_pii (patient_id, mrn, first_name, last_name, date_of_birth, gender, phone, email,
                          address_line, city, emergency_contact_name, emergency_contact_phone, registered_at)
SELECT t.n,
       CONCAT('MRN', LPAD(t.n, 6, '0')),
       t.fname,
       t.lname,
       DATE_SUB(CURDATE(), INTERVAL (20 + MOD(t.n * 13, 60)) YEAR),
       ELT(MOD(t.n, 2) + 1, 'M', 'F'),
       CONCAT('9', LPAD(1000000 + t.n * 7919, 9, '0')),
       CONCAT(LOWER(t.fname), '.', LOWER(t.lname), t.n, '@mail.example'),
       CONCAT(t.n, ' Main Street'),
       ELT(MOD(t.n, 4) + 1, 'Chennai', 'Madurai', 'Coimbatore', 'Dindigul'),
       CONCAT('Relative of ', t.fname),
       CONCAT('8', LPAD(2000000 + t.n * 6151, 9, '0')),
       DATE_SUB(NOW(), INTERVAL (200 + t.n) DAY)
  FROM (SELECT n,
               ELT(MOD(n * 3, 20) + 1, 'Arjun','Priya','Rahul','Divya','Karthik','Sneha','Faiz','Anitha','Vijay','Lakshmi',
                                       'Suresh','Meena','Naveen','Kavya','Imran','Pooja','Ganesh','Revathi','Harish','Deepa') AS fname,
               ELT(MOD(n * 7, 10) + 1, 'Kumar','Nair','Sharma','Iyer','Raja','Menon','Khan','Selvam','Pillai','Reddy') AS lname
          FROM tmp_nums
         WHERE n <= 40) t
 ORDER BY t.n;

INSERT INTO patients_clinical (patient_id, blood_group, allergies, chronic_conditions, primary_physician_id, risk_level)
SELECT n,
       ELT(MOD(n, 8) + 1, 'A+', 'B+', 'O+', 'AB+', 'A-', 'B-', 'O-', 'AB-'),
       CASE WHEN MOD(n, 7) = 0  THEN 'Penicillin'
            WHEN MOD(n, 11) = 0 THEN 'Sulfa'
            WHEN MOD(n, 13) = 0 THEN 'Penicillin,Aspirin'
            ELSE NULL END,
       CASE MOD(n, 5) WHEN 0 THEN 'Hypertension' WHEN 1 THEN 'Type 2 Diabetes' ELSE NULL END,
       1 + MOD(n, 5),
       ELT(MOD(n, 3) + 1, 'LOW', 'MEDIUM', 'HIGH')
  FROM tmp_nums
 WHERE n <= 40
 ORDER BY n;

INSERT INTO patient_policies (patient_id, provider_id, policy_number, coverage_pct, copay_amount, valid_from, valid_to)
SELECT n,
       MOD(n, 4) + 1,
       CONCAT('POL', LPAD(n, 6, '0')),
       ELT(MOD(n, 3) + 1, 70, 80, 90),
       500.00,
       DATE_SUB(CURDATE(), INTERVAL 3 YEAR),
       DATE_ADD(CURDATE(), INTERVAL 1 YEAR)
  FROM tmp_nums
 WHERE n <= 40 AND MOD(n, 10) < 7
 ORDER BY n;

-- 3.5 Appointments: 8 weeks of completed operating-theater and imaging lists ---------------
INSERT INTO appointments (patient_id, doctor_id, resource_id, appt_type, start_time, end_time, status, notes)
SELECT MOD(d.n * 5 + r.resource_id * 3 + sl.slot_no, 40) + 1,
       ELT(MOD(r.resource_id + sl.slot_no, 5) + 1, 6, 7, 8, 9, 10),
       r.resource_id,
       'SURGERY',
       TIMESTAMP(DATE_SUB(CURDATE(), INTERVAL d.n DAY), sl.st),
       TIMESTAMP(DATE_SUB(CURDATE(), INTERVAL d.n DAY), sl.en),
       CASE WHEN MOD(d.n + r.resource_id + sl.slot_no, 11) = 0 THEN 'CANCELLED' ELSE 'COMPLETED' END,
       'Scheduled surgery list'
  FROM tmp_nums d
 CROSS JOIN facility_resources r
 CROSS JOIN (SELECT 0 AS slot_no, '08:00:00' AS st, '10:30:00' AS en
             UNION ALL SELECT 1, '11:00:00', '13:00:00'
             UNION ALL SELECT 2, '14:00:00', '17:00:00') sl
 WHERE d.n <= 56
   AND r.resource_type = 'OPERATING_THEATER'
   AND DAYOFWEEK(DATE_SUB(CURDATE(), INTERVAL d.n DAY)) BETWEEN 2 AND 6
   AND MOD(d.n * 3 + r.resource_id * 5 + sl.slot_no * 7, 4) <> 0;

INSERT INTO appointments (patient_id, doctor_id, resource_id, appt_type, start_time, end_time, status, notes)
SELECT MOD(d.n * 7 + r.resource_id + sl.slot_no * 5, 40) + 1,
       13 + (r.resource_id - 4),
       r.resource_id,
       'DIAGNOSTIC',
       TIMESTAMP(DATE_SUB(CURDATE(), INTERVAL d.n DAY), sl.st),
       TIMESTAMP(DATE_SUB(CURDATE(), INTERVAL d.n DAY), sl.en),
       'COMPLETED',
       'Imaging study'
  FROM tmp_nums d
 CROSS JOIN facility_resources r
 CROSS JOIN (SELECT 0 AS slot_no, '09:00:00' AS st, '09:45:00' AS en
             UNION ALL SELECT 1, '10:00:00', '10:45:00'
             UNION ALL SELECT 2, '15:00:00', '15:45:00') sl
 WHERE d.n <= 56
   AND r.resource_type = 'DIAGNOSTIC_EQUIPMENT'
   AND DAYOFWEEK(DATE_SUB(CURDATE(), INTERVAL d.n DAY)) BETWEEN 2 AND 6
   AND MOD(d.n + r.resource_id + sl.slot_no, 3) <> 0;

-- upcoming appointments (validated by the scheduling trigger) and the waitlist demo slot
INSERT INTO appointments (patient_id, doctor_id, resource_id, appt_type, start_time, end_time, status, notes) VALUES
(25, 6, 1,    'SURGERY',      TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '09:00:00'), TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '11:00:00'), 'SCHEDULED', 'Hernia repair'),
(26, 9, 2,    'SURGERY',      TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 2 DAY), '13:00:00'), TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 2 DAY), '15:30:00'), 'SCHEDULED', 'Knee arthroscopy'),
(27, 13, 4,   'DIAGNOSTIC',   TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '09:00:00'), TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '09:45:00'), 'SCHEDULED', 'MRI brain'),
(21, 1, NULL, 'CONSULTATION', TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '10:00:00'), TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '10:30:00'), 'SCHEDULED', 'DEMO-SLOT');

INSERT INTO waitlist_queue (patient_id, doctor_id, resource_id, appt_type, desired_start, desired_end, priority, queued_at) VALUES
(22, 1, NULL, 'CONSULTATION', TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '10:00:00'), TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '10:30:00'), 3, DATE_SUB(NOW(), INTERVAL 2 HOUR)),
(23, 1, NULL, 'CONSULTATION', TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '10:00:00'), TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '10:30:00'), 1, DATE_SUB(NOW(), INTERVAL 1 HOUR)),
(24, 1, NULL, 'CONSULTATION', TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '10:00:00'), TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 1 DAY), '10:30:00'), 2, DATE_SUB(NOW(), INTERVAL 3 HOUR));

-- 3.6 Encounters -------------------------------------------------------------------------------
-- Round A: one inpatient admission for each of the 40 patients (3 to 6 months ago)
INSERT INTO clinical_encounters (patient_id, doctor_id, department_id, encounter_type, admit_time,
                                 discharge_time, disposition, primary_icd_code, chief_complaint)
SELECT a.patient_id,
       dd.doctor_id,
       d.department_id,
       'INPATIENT',
       a.admit_time,
       DATE_ADD(a.admit_time, INTERVAL (d.typical_los_days * 24 + MOD(a.patient_id, 3) * 12 + MOD(a.patient_id, 5)) HOUR),
       CASE WHEN MOD(a.patient_id, 23) = 0 THEN 'DECEASED'
            WHEN MOD(a.patient_id, 13) = 0 THEN 'TRANSFER'
            ELSE 'HOME' END,
       a.icd_code,
       CONCAT('Admission for ', d.description)
  FROM (SELECT n AS patient_id,
               ELT(MOD(n * 5, 12) + 1, 'I21.9','I50.9','J18.9','J44.1','E11.9','N39.0',
                                       'K35.80','S72.001A','C34.90','I63.9','A41.9','O80') AS icd_code,
               TIMESTAMP(DATE_SUB(CURDATE(), INTERVAL (180 - MOD(n * 11, 90)) DAY), '08:00:00') AS admit_time
          FROM tmp_nums
         WHERE n <= 40) a
  JOIN diagnoses_icd10 d ON d.icd_code = a.icd_code
  JOIN (SELECT department_id, MIN(doctor_id) AS doctor_id FROM doctors GROUP BY department_id) dd
    ON dd.department_id = d.department_id
 ORDER BY a.admit_time, a.patient_id;

-- Round B: readmissions for even-numbered patients, 4 / 12 / 27 / 38 / 55 days after discharge
INSERT INTO clinical_encounters (patient_id, doctor_id, department_id, encounter_type, admit_time,
                                 discharge_time, disposition, primary_icd_code, chief_complaint)
SELECT b.patient_id,
       dd.doctor_id,
       d2.department_id,
       'INPATIENT',
       DATE_ADD(b.discharge_time, INTERVAL b.gap_days DAY),
       DATE_ADD(DATE_ADD(b.discharge_time, INTERVAL b.gap_days DAY), INTERVAL (d2.typical_los_days * 24) HOUR),
       'HOME',
       d2.icd_code,
       CONCAT('Readmission: ', d2.description)
  FROM (SELECT e.patient_id, e.discharge_time, e.primary_icd_code,
               CASE MOD(e.patient_id, 10) WHEN 0 THEN 4 WHEN 2 THEN 12 WHEN 4 THEN 27 WHEN 6 THEN 38 ELSE 55 END AS gap_days
          FROM clinical_encounters e
         WHERE e.encounter_type = 'INPATIENT'
           AND MOD(e.patient_id, 2) = 0
           AND e.disposition <> 'DECEASED') b
  JOIN diagnoses_icd10 d2
    ON d2.icd_code = IF(MOD(b.patient_id, 3) = 0, 'J18.9', b.primary_icd_code)
  JOIN (SELECT department_id, MIN(doctor_id) AS doctor_id FROM doctors GROUP BY department_id) dd
    ON dd.department_id = d2.department_id
 ORDER BY b.patient_id;

-- Round C: outpatient follow-up one week after the last inpatient discharge
INSERT INTO clinical_encounters (patient_id, doctor_id, department_id, encounter_type, admit_time,
                                 discharge_time, disposition, primary_icd_code, chief_complaint)
SELECT e.patient_id, e.doctor_id, e.department_id, 'OUTPATIENT',
       TIMESTAMP(DATE_ADD(DATE(e.discharge_time), INTERVAL 7 DAY), '10:00:00'),
       TIMESTAMP(DATE_ADD(DATE(e.discharge_time), INTERVAL 7 DAY), '10:30:00'),
       'HOME', e.primary_icd_code, 'Post-discharge follow-up'
  FROM clinical_encounters e
 WHERE e.encounter_type = 'INPATIENT'
   AND e.disposition = 'HOME'
   AND DATE_ADD(DATE(e.discharge_time), INTERVAL 7 DAY) <= CURDATE()
   AND NOT EXISTS (SELECT 1 FROM clinical_encounters n
                    WHERE n.patient_id = e.patient_id
                      AND n.encounter_type = 'INPATIENT'
                      AND n.admit_time > e.admit_time)
 ORDER BY e.encounter_id;

-- Round D: five patients who are in hospital right now
INSERT INTO clinical_encounters (patient_id, doctor_id, department_id, encounter_type, admit_time,
                                 discharge_time, disposition, primary_icd_code, chief_complaint)
SELECT t.n, dd.doctor_id, d.department_id, 'INPATIENT',
       DATE_SUB(NOW(), INTERVAL (t.n - 30) DAY),
       NULL, 'STILL_ADMITTED', d.icd_code,
       CONCAT('Admitted with ', d.description)
  FROM tmp_nums t
  JOIN diagnoses_icd10 d ON d.icd_code = ELT(t.n - 30, 'I50.9', 'J44.1', 'A41.9', 'I21.9', 'E11.9')
  JOIN (SELECT department_id, MIN(doctor_id) AS doctor_id FROM doctors GROUP BY department_id) dd
    ON dd.department_id = d.department_id
 WHERE t.n BETWEEN 31 AND 35
 ORDER BY t.n;

-- Round E: five emergency visits
INSERT INTO clinical_encounters (patient_id, doctor_id, department_id, encounter_type, admit_time,
                                 discharge_time, disposition, primary_icd_code, chief_complaint)
SELECT t.n, 15, 10, 'EMERGENCY',
       DATE_SUB(NOW(), INTERVAL ((t.n - 35) * 9) DAY),
       DATE_ADD(DATE_SUB(NOW(), INTERVAL ((t.n - 35) * 9) DAY), INTERVAL 6 HOUR),
       'HOME',
       ELT(t.n - 35, 'S72.001A', 'A41.9', 'N39.0', 'I63.9', 'K35.80'),
       'Emergency visit'
  FROM tmp_nums t
 WHERE t.n BETWEEN 36 AND 40
 ORDER BY t.n;

-- ICD-10 coding: primary diagnosis for every encounter + a secondary diagnosis for some stays
INSERT INTO encounter_diagnoses (encounter_id, icd_code, is_primary)
SELECT encounter_id, primary_icd_code, 1
  FROM clinical_encounters
 WHERE primary_icd_code IS NOT NULL;

INSERT INTO encounter_diagnoses (encounter_id, icd_code, is_primary)
SELECT e.encounter_id, 'E11.9', 0
  FROM clinical_encounters e
 WHERE e.encounter_type = 'INPATIENT'
   AND MOD(e.encounter_id, 4) = 0
   AND e.primary_icd_code <> 'E11.9';

-- Prescriptions (none of these drug classes conflicts with the sample allergies)
INSERT INTO prescriptions (encounter_id, patient_id, doctor_id, drug_name, drug_class, dosage, frequency,
                           duration_days, quantity, unit_price, prescribed_at)
SELECT e.encounter_id, e.patient_id, e.doctor_id,
       ELT(MOD(e.encounter_id, 6) + 1, 'Paracetamol 500mg', 'Metformin 500mg', 'Atorvastatin 20mg',
                                       'Pantoprazole 40mg', 'Ceftriaxone 1g', 'Amlodipine 5mg'),
       ELT(MOD(e.encounter_id, 6) + 1, 'Analgesic', 'Antidiabetic', 'Statin', 'PPI', 'Cephalosporin', 'CCB'),
       ELT(MOD(e.encounter_id, 3) + 1, '1 tablet', '1 tablet', '2 tablets'),
       ELT(MOD(e.encounter_id, 3) + 1, 'Once daily', 'Twice daily', 'Thrice daily'),
       5 + MOD(e.encounter_id, 10),
       (5 + MOD(e.encounter_id, 10)) * (1 + MOD(e.encounter_id, 3)),
       ELT(MOD(e.encounter_id, 6) + 1, 2.5, 3, 12, 8, 95, 6),
       DATE_ADD(e.admit_time, INTERVAL 1 HOUR)
  FROM clinical_encounters e
 WHERE e.encounter_type IN ('INPATIENT', 'OUTPATIENT')
 ORDER BY e.encounter_id;

-- 3.7 Triage queue ------------------------------------------------------------------------------
INSERT INTO triage_queue (patient_id, arrival_time, acuity_level, chief_complaint) VALUES
(36, DATE_SUB(NOW(), INTERVAL 50 MINUTE), 3, 'Abdominal pain'),
(37, DATE_SUB(NOW(), INTERVAL 40 MINUTE), 2, 'Chest pain'),
(38, DATE_SUB(NOW(), INTERVAL 35 MINUTE), 5, 'Minor cut on hand'),
(39, DATE_SUB(NOW(), INTERVAL 30 MINUTE), 1, 'Severe breathlessness'),
(40, DATE_SUB(NOW(), INTERVAL 20 MINUTE), 4, 'High fever');

-- 3.8 Patients already moving through clinical pathways -----------------------------------------
INSERT INTO patient_pathways (patient_pathway_id, patient_id, pathway_id, started_on, status, current_stage_id) VALUES
(1,  1, 1, DATE_SUB(CURDATE(), INTERVAL  18 DAY), 'ACTIVE',     6),
(2,  2, 1, DATE_SUB(CURDATE(), INTERVAL  12 DAY), 'ACTIVE',     3),
(3,  5, 1, DATE_SUB(CURDATE(), INTERVAL  45 DAY), 'COMPLETED',  8),
(4,  8, 2, DATE_SUB(CURDATE(), INTERVAL   6 DAY), 'ACTIVE',    11),
(5,  9, 2, DATE_SUB(CURDATE(), INTERVAL  60 DAY), 'ACTIVE',    12),
(6, 12, 3, DATE_SUB(CURDATE(), INTERVAL  50 DAY), 'ACTIVE',    16),
(7, 15, 3, DATE_SUB(CURDATE(), INTERVAL 100 DAY), 'ACTIVE',    18),
(8, 20, 1, DATE_SUB(CURDATE(), INTERVAL   1 DAY), 'ACTIVE',     1);

INSERT INTO patient_pathway_stages (patient_pathway_id, stage_id, status, started_at, completed_at) VALUES
(1, 1,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 18 DAY), DATE_SUB(NOW(), INTERVAL 17 DAY)),
(1, 2,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 17 DAY), DATE_SUB(NOW(), INTERVAL 15 DAY)),
(1, 3,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 15 DAY), DATE_SUB(NOW(), INTERVAL 14 DAY)),
(1, 4,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 14 DAY), DATE_SUB(NOW(), INTERVAL 12 DAY)),
(1, 6,'IN_PROGRESS',DATE_SUB(NOW(), INTERVAL 12 DAY), NULL),
(2, 1,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 12 DAY), DATE_SUB(NOW(), INTERVAL 11 DAY)),
(2, 2,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 11 DAY), DATE_SUB(NOW(), INTERVAL  8 DAY)),
(2, 3,'IN_PROGRESS',DATE_SUB(NOW(), INTERVAL  8 DAY), NULL),
(3, 1,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 45 DAY), DATE_SUB(NOW(), INTERVAL 44 DAY)),
(3, 2,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 44 DAY), DATE_SUB(NOW(), INTERVAL 42 DAY)),
(3, 3,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 42 DAY), DATE_SUB(NOW(), INTERVAL 41 DAY)),
(3, 5,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 41 DAY), DATE_SUB(NOW(), INTERVAL 33 DAY)),
(3, 8,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 33 DAY), DATE_SUB(NOW(), INTERVAL 12 DAY)),
(4, 9,'COMPLETED',  DATE_SUB(NOW(), INTERVAL  6 DAY), DATE_SUB(NOW(), INTERVAL  5 DAY)),
(4,10,'COMPLETED',  DATE_SUB(NOW(), INTERVAL  5 DAY), DATE_SUB(NOW(), INTERVAL  4 DAY)),
(4,11,'IN_PROGRESS',DATE_SUB(NOW(), INTERVAL  4 DAY), NULL),
(5, 9,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 60 DAY), DATE_SUB(NOW(), INTERVAL 59 DAY)),
(5,10,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 59 DAY), DATE_SUB(NOW(), INTERVAL 57 DAY)),
(5,11,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 57 DAY), DATE_SUB(NOW(), INTERVAL 45 DAY)),
(5,12,'IN_PROGRESS',DATE_SUB(NOW(), INTERVAL 45 DAY), NULL),
(6,14,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 50 DAY), DATE_SUB(NOW(), INTERVAL 40 DAY)),
(6,15,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 40 DAY), DATE_SUB(NOW(), INTERVAL 30 DAY)),
(6,16,'IN_PROGRESS',DATE_SUB(NOW(), INTERVAL 30 DAY), NULL),
(7,14,'COMPLETED',  DATE_SUB(NOW(), INTERVAL 100 DAY), DATE_SUB(NOW(), INTERVAL 93 DAY)),
(7,15,'COMPLETED',  DATE_SUB(NOW(), INTERVAL  93 DAY), DATE_SUB(NOW(), INTERVAL 87 DAY)),
(7,16,'COMPLETED',  DATE_SUB(NOW(), INTERVAL  87 DAY), DATE_SUB(NOW(), INTERVAL 84 DAY)),
(7,17,'COMPLETED',  DATE_SUB(NOW(), INTERVAL  84 DAY), DATE_SUB(NOW(), INTERVAL 30 DAY)),
(7,18,'IN_PROGRESS',DATE_SUB(NOW(), INTERVAL  30 DAY), NULL),
(8, 1,'IN_PROGRESS',DATE_SUB(NOW(), INTERVAL   1 DAY), NULL);

-- 3.9 Billing, claims, adjudication and payments (built with the real procedures) --------------
CALL sp_generate_pending_bills(@n_bills);
CALL sp_submit_pending_claims(@n_claims);
CALL sp_seed_adjudicate();

-- Payments are staged in temporary tables first (a trigger updates bills and claims, and MySQL
-- does not allow a statement to read a table that its own trigger changes).
CREATE TEMPORARY TABLE tmp_pat_pay AS
SELECT b.bill_id,
       b.patient_portion AS amount,
       ELT(MOD(b.bill_id, 4) + 1, 'CASH', 'CARD', 'UPI', 'NEFT') AS payment_method,
       TIMESTAMP(LEAST(DATE_ADD(b.bill_date, INTERVAL 5 DAY), CURDATE()), '12:00:00') AS paid_at,
       CONCAT('PAT-', LPAD(b.bill_id, 6, '0')) AS reference_no
  FROM bills b
 WHERE b.patient_portion > 0
   AND MOD(b.bill_id, 10) < 7;

INSERT INTO payments (bill_id, claim_id, payer_type, amount, payment_method, paid_at, reference_no)
SELECT t.bill_id, NULL, 'PATIENT', t.amount, t.payment_method, t.paid_at, t.reference_no
  FROM tmp_pat_pay t
 ORDER BY t.bill_id;

CREATE TEMPORARY TABLE tmp_ins_pay AS
SELECT c.bill_id,
       c.claim_id,
       c.approved_amount AS amount,
       TIMESTAMP(LEAST(DATE_ADD(c.adjudicated_date, INTERVAL 10 DAY), CURDATE()), '15:00:00') AS paid_at,
       CONCAT('INS-', LPAD(c.claim_id, 6, '0')) AS reference_no
  FROM insurance_claims c
 WHERE c.status IN ('APPROVED', 'PARTIALLY_APPROVED')
   AND MOD(c.claim_id, 5) <> 0;

INSERT INTO payments (bill_id, claim_id, payer_type, amount, payment_method, paid_at, reference_no)
SELECT t.bill_id, t.claim_id, 'INSURANCE', t.amount, 'NEFT', t.paid_at, t.reference_no
  FROM tmp_ins_pay t
 ORDER BY t.claim_id;

-- 3.10 Clean up and switch the audit trail on ---------------------------------------------------
DROP TEMPORARY TABLE IF EXISTS tmp_pat_pay;
DROP TEMPORARY TABLE IF EXISTS tmp_ins_pay;
DROP TEMPORARY TABLE IF EXISTS tmp_nums;
DROP PROCEDURE IF EXISTS sp_seed_adjudicate;

SET @audit_enabled = 1;
SET @app_role = 'ADMIN';

-- =====================================================================
-- PART 4: VIEWS
-- =====================================================================

-- 4.1 Dynamic data-masking views (the result depends on  SET @app_role = '...' ) ---------------
--     CLINICIAN and ADMIN see real values. Every other role sees masked values.
CREATE OR REPLACE VIEW vw_patients_masked AS
SELECT p.patient_id,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN p.mrn
            ELSE CONCAT('****', RIGHT(p.mrn, 3)) END                                   AS mrn,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN p.first_name
            ELSE CONCAT(LEFT(p.first_name, 1), '***') END                              AS first_name,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN p.last_name
            ELSE CONCAT(LEFT(p.last_name, 1), '****') END                              AS last_name,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN CAST(p.date_of_birth AS CHAR)
            ELSE CONCAT(YEAR(p.date_of_birth), '-**-**') END                           AS date_of_birth,
       TIMESTAMPDIFF(YEAR, p.date_of_birth, CURDATE())                                 AS age_years,
       p.gender,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN p.phone
            ELSE CONCAT('******', RIGHT(p.phone, 4)) END                               AS phone,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN p.email
            ELSE CONCAT(LEFT(p.email, 2), '***@', SUBSTRING_INDEX(p.email, '@', -1)) END AS email,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN p.address_line
            ELSE 'REDACTED' END                                                        AS address_line,
       p.city
  FROM patients_pii p;

CREATE OR REPLACE VIEW vw_patient_clinical_secure AS
SELECT p.patient_id,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN CONCAT(p.first_name, ' ', p.last_name)
            ELSE CONCAT(LEFT(p.first_name, 1), '*** ', LEFT(p.last_name, 1), '***') END AS patient_name,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN CAST(c.blood_group AS CHAR)
            ELSE 'RESTRICTED' END                                                       AS blood_group,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN COALESCE(c.allergies, 'None recorded')
            ELSE 'RESTRICTED' END                                                       AS allergies,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN COALESCE(c.chronic_conditions, 'None recorded')
            ELSE 'RESTRICTED' END                                                       AS chronic_conditions,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN CAST(c.risk_level AS CHAR)
            ELSE 'RESTRICTED' END                                                       AS risk_level
  FROM patients_pii p
  JOIN patients_clinical c ON c.patient_id = p.patient_id;

CREATE OR REPLACE VIEW vw_appointments_masked AS
SELECT a.appointment_id,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN CONCAT(p.first_name, ' ', p.last_name)
            ELSE CONCAT(LEFT(p.first_name, 1), '*** ', LEFT(p.last_name, 1), '***') END AS patient_name,
       d.full_name AS doctor_name,
       d.specialty,
       fr.resource_name,
       a.appt_type,
       a.start_time,
       a.end_time,
       a.status
  FROM appointments a
  JOIN patients_pii p ON p.patient_id = a.patient_id
  JOIN doctors d      ON d.doctor_id  = a.doctor_id
  LEFT JOIN facility_resources fr ON fr.resource_id = a.resource_id;

CREATE OR REPLACE VIEW vw_waitlist_status AS
SELECT w.waitlist_id,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN CONCAT(p.first_name, ' ', p.last_name)
            ELSE CONCAT(LEFT(p.first_name, 1), '*** ', LEFT(p.last_name, 1), '***') END AS patient_name,
       d.full_name AS doctor_name,
       w.appt_type,
       w.desired_start,
       w.desired_end,
       w.priority,
       w.status,
       w.queued_at,
       w.promoted_appointment_id
  FROM waitlist_queue w
  JOIN patients_pii p ON p.patient_id = w.patient_id
  JOIN doctors d      ON d.doctor_id  = w.doctor_id;

CREATE OR REPLACE VIEW vw_billing_masked AS
SELECT b.bill_id,
       CASE WHEN fn_current_role() IN ('CLINICIAN','ADMIN') THEN CONCAT(p.first_name, ' ', p.last_name)
            ELSE CONCAT(LEFT(p.first_name, 1), '*** ', LEFT(p.last_name, 1), '***') END AS patient_name,
       b.bill_date,
       b.total_amount,
       b.insurance_portion,
       b.patient_portion,
       b.status AS bill_status,
       ip.provider_name,
       c.claim_number,
       c.status AS claim_status
  FROM bills b
  JOIN patients_pii p ON p.patient_id = b.patient_id
  LEFT JOIN patient_policies pol  ON pol.policy_id = b.policy_id
  LEFT JOIN insurance_providers ip ON ip.provider_id = pol.provider_id
  LEFT JOIN insurance_claims c    ON c.bill_id = b.bill_id;

-- 4.2 Clinical pathways: recursive CTE over the stage tree ----------------------------------------
CREATE OR REPLACE VIEW vw_pathway_stage_tree AS
WITH RECURSIVE stage_tree AS (
    SELECT s.stage_id, s.pathway_id, s.parent_stage_id, s.stage_name, s.expected_days,
           1 AS depth,
           CAST(s.stage_name AS CHAR(500)) AS route,
           s.expected_days AS cumulative_expected_days
      FROM pathway_stages s
     WHERE s.parent_stage_id IS NULL
    UNION ALL
    SELECT c.stage_id, c.pathway_id, c.parent_stage_id, c.stage_name, c.expected_days,
           t.depth + 1,
           CONCAT(t.route, ' > ', c.stage_name),
           t.cumulative_expected_days + c.expected_days
      FROM pathway_stages c
      JOIN stage_tree t ON c.parent_stage_id = t.stage_id
)
SELECT cp.pathway_name, st.pathway_id, st.stage_id, st.parent_stage_id, st.depth,
       st.stage_name, st.route, st.expected_days, st.cumulative_expected_days
  FROM stage_tree st
  JOIN clinical_pathways cp ON cp.pathway_id = st.pathway_id;

CREATE OR REPLACE VIEW vw_patient_pathway_progress AS
SELECT pp.patient_pathway_id,
       pp.patient_id,
       cp.pathway_name,
       pp.status AS pathway_status,
       pp.started_on,
       st.stage_name AS current_stage,
       t.depth       AS stage_depth,
       t.route       AS route_so_far,
       (SELECT COUNT(*) FROM patient_pathway_stages x
         WHERE x.patient_pathway_id = pp.patient_pathway_id AND x.status = 'COMPLETED') AS stages_completed,
       t.cumulative_expected_days AS expected_days_to_finish_stage,
       DATEDIFF(CURDATE(), pp.started_on) AS days_elapsed,
       CASE WHEN pp.status = 'COMPLETED' THEN 'COMPLETED'
            WHEN DATEDIFF(CURDATE(), pp.started_on) > t.cumulative_expected_days THEN 'DELAYED'
            ELSE 'ON TRACK' END AS progress_status
  FROM patient_pathways pp
  JOIN clinical_pathways cp ON cp.pathway_id = pp.pathway_id
  JOIN pathway_stages st    ON st.stage_id    = pp.current_stage_id
  JOIN vw_pathway_stage_tree t ON t.stage_id  = pp.current_stage_id;

-- 4.3 Readmission analysis: LAG and LEAD over each patient's inpatient stays ------------------------
CREATE OR REPLACE VIEW vw_readmission_analysis AS
WITH stays AS (
    SELECT e.encounter_id, e.patient_id, e.department_id, e.admit_time, e.discharge_time,
           e.disposition, e.primary_icd_code, d.group_name,
           LAG(e.discharge_time)  OVER (PARTITION BY e.patient_id ORDER BY e.admit_time) AS prev_discharge_time,
           LEAD(e.admit_time)     OVER (PARTITION BY e.patient_id ORDER BY e.admit_time) AS next_admit_time,
           LEAD(e.encounter_id)   OVER (PARTITION BY e.patient_id ORDER BY e.admit_time) AS next_encounter_id
      FROM clinical_encounters e
      JOIN diagnoses_icd10 d ON d.icd_code = e.primary_icd_code
     WHERE e.encounter_type = 'INPATIENT'
       AND e.discharge_time IS NOT NULL
)
SELECT s.*,
       CASE WHEN s.next_admit_time IS NULL THEN NULL
            ELSE DATEDIFF(s.next_admit_time, s.discharge_time) END           AS days_to_next_admit,
       CASE WHEN s.prev_discharge_time IS NULL THEN NULL
            ELSE DATEDIFF(s.admit_time, s.prev_discharge_time) END           AS days_since_prev_discharge,
       CASE WHEN s.disposition <> 'DECEASED'
             AND s.next_admit_time IS NOT NULL
             AND DATEDIFF(s.next_admit_time, s.discharge_time) <= 30 THEN 1 ELSE 0 END AS readmitted_within_30d
  FROM stays s;

-- 4.4 Average length of stay by diagnosis group ---------------------------------------------------
CREATE OR REPLACE VIEW vw_alos_by_diagnosis_group AS
WITH stay_days AS (
    SELECT d.group_name, e.encounter_id, e.los_hours / 24 AS los_days
      FROM clinical_encounters e
      JOIN diagnoses_icd10 d ON d.icd_code = e.primary_icd_code
     WHERE e.encounter_type = 'INPATIENT'
       AND e.discharge_time IS NOT NULL
), hospital_avg AS (
    SELECT AVG(los_days) AS hospital_alos FROM stay_days
)
SELECT s.group_name,
       COUNT(*)                                   AS discharges,
       ROUND(AVG(s.los_days), 2)                  AS alos_days,
       ROUND(MIN(s.los_days), 1)                  AS min_los_days,
       ROUND(MAX(s.los_days), 1)                  AS max_los_days,
       ROUND(AVG(s.los_days) - h.hospital_alos, 2) AS vs_hospital_alos_days,
       RANK() OVER (ORDER BY AVG(s.los_days) DESC) AS alos_rank
  FROM stay_days s
  CROSS JOIN hospital_avg h
 GROUP BY s.group_name, h.hospital_alos;

-- 4.5 Operating-theater utilization heatmap (weekday x hour) -------------------------------------
--     utilization_pct = average booked minutes in that hour / 60, over the weeks in the data
CREATE OR REPLACE VIEW vw_or_utilization_heatmap AS
WITH span AS (
    SELECT GREATEST(CEIL((DATEDIFF(MAX(a.start_time), MIN(a.start_time)) + 1) / 7), 1) AS weeks_in_window
      FROM appointments a
      JOIN facility_resources fr ON fr.resource_id = a.resource_id
     WHERE fr.resource_type = 'OPERATING_THEATER' AND a.status = 'COMPLETED'
), grid AS (
    SELECT fr.resource_id, fr.resource_name, w.weekday_no, w.weekday_name, h.hour_of_day
      FROM facility_resources fr
     CROSS JOIN dim_weekdays w
     CROSS JOIN dim_hours h
     WHERE fr.resource_type = 'OPERATING_THEATER'
       AND h.hour_of_day BETWEEN 6 AND 21
), booked AS (
    SELECT x.resource_id, x.weekday_no, x.hour_of_day,
           SUM(GREATEST(0, TIMESTAMPDIFF(MINUTE,
                                         GREATEST(x.start_time, x.slot_start),
                                         LEAST(x.end_time, DATE_ADD(x.slot_start, INTERVAL 1 HOUR))))) AS booked_minutes
      FROM (SELECT a.resource_id, a.start_time, a.end_time,
                   DAYOFWEEK(a.start_time) AS weekday_no,
                   h.hour_of_day,
                   TIMESTAMP(DATE(a.start_time), MAKETIME(h.hour_of_day, 0, 0)) AS slot_start
              FROM appointments a
              JOIN facility_resources fr ON fr.resource_id = a.resource_id
                                        AND fr.resource_type = 'OPERATING_THEATER'
             CROSS JOIN dim_hours h
             WHERE a.status = 'COMPLETED') x
     GROUP BY x.resource_id, x.weekday_no, x.hour_of_day
)
SELECT g.resource_name, g.weekday_no, g.weekday_name, g.hour_of_day,
       COALESCE(b.booked_minutes, 0) AS booked_minutes,
       ROUND(100 * COALESCE(b.booked_minutes, 0) / (60 * sp.weeks_in_window), 1) AS utilization_pct
  FROM grid g
  CROSS JOIN span sp
  LEFT JOIN booked b ON b.resource_id = g.resource_id
                    AND b.weekday_no  = g.weekday_no
                    AND b.hour_of_day = g.hour_of_day;

-- 4.6 Claims: denial aging and reconciliation --------------------------------------------------------
CREATE OR REPLACE VIEW vw_claim_denial_aging AS
SELECT c.claim_id,
       c.claim_number,
       ip.provider_name,
       r.reason_code,
       r.description AS denial_reason,
       c.claimed_amount,
       c.submitted_date,
       c.adjudicated_date AS denied_on,
       DATEDIFF(CURDATE(), c.adjudicated_date) AS days_since_denial,
       CASE WHEN DATEDIFF(CURDATE(), c.adjudicated_date) <= 30 THEN '0-30 days'
            WHEN DATEDIFF(CURDATE(), c.adjudicated_date) <= 60 THEN '31-60 days'
            WHEN DATEDIFF(CURDATE(), c.adjudicated_date) <= 90 THEN '61-90 days'
            ELSE '90+ days' END AS aging_bucket
  FROM insurance_claims c
  JOIN patient_policies pol        ON pol.policy_id   = c.policy_id
  JOIN insurance_providers ip      ON ip.provider_id  = pol.provider_id
  JOIN claim_denial_reasons r      ON r.reason_code   = c.denial_reason_code
 WHERE c.status = 'DENIED';

CREATE OR REPLACE VIEW vw_claims_reconciliation AS
SELECT x.*,
       CASE WHEN x.claim_status = 'SUBMITTED'        THEN 'AWAITING_ADJUDICATION'
            WHEN x.insurer_outstanding > 0           THEN 'AWAITING_INSURER_PAYMENT'
            WHEN x.patient_outstanding > 0           THEN 'AWAITING_PATIENT_PAYMENT'
            ELSE 'RECONCILED' END AS recon_status
  FROM (SELECT b.bill_id, b.encounter_id, b.bill_date, b.total_amount,
               c.claim_number, c.status AS claim_status, c.claimed_amount, c.approved_amount,
               b.insurance_portion, b.patient_portion,
               COALESCE(ip.paid, 0) AS insurer_paid,
               COALESCE(pp.paid, 0) AS patient_paid,
               COALESCE(c.approved_amount, 0) - COALESCE(ip.paid, 0) AS insurer_outstanding,
               b.patient_portion - COALESCE(pp.paid, 0)              AS patient_outstanding
          FROM bills b
          LEFT JOIN insurance_claims c ON c.bill_id = b.bill_id
          LEFT JOIN (SELECT bill_id, SUM(amount) AS paid
                       FROM payments WHERE payer_type = 'INSURANCE' GROUP BY bill_id) ip ON ip.bill_id = b.bill_id
          LEFT JOIN (SELECT bill_id, SUM(amount) AS paid
                       FROM payments WHERE payer_type = 'PATIENT' GROUP BY bill_id) pp ON pp.bill_id = b.bill_id) x;

-- 4.7 Tamper-evident audit: recompute every hash and compare it with the chain ---------------------
CREATE OR REPLACE VIEW vw_audit_chain_verification AS
WITH chain_rows AS (
    SELECT a.audit_id, a.event_ts, a.db_user, a.app_role, a.event_type, a.table_name,
           a.record_id, a.patient_id, a.details, a.prev_hash, a.row_hash,
           LAG(a.row_hash) OVER (ORDER BY a.audit_id) AS expected_prev_hash,
           SHA2(CONCAT_WS('|', a.prev_hash, a.event_ts, a.db_user, a.app_role, a.event_type,
                          a.table_name, a.record_id, a.patient_id, a.details), 256) AS recomputed_hash
      FROM audit_log a
)
SELECT c.audit_id, c.event_ts, c.db_user, c.app_role, c.event_type, c.table_name,
       c.record_id, c.patient_id, c.details, c.row_hash,
       CASE WHEN c.recomputed_hash <> c.row_hash
                 THEN 'TAMPERED: row content was changed'
            WHEN COALESCE(c.expected_prev_hash, REPEAT('0', 64)) <> c.prev_hash
                 THEN 'BROKEN CHAIN: a row is missing or reordered'
            ELSE 'OK' END AS integrity_status
  FROM chain_rows c;

CREATE OR REPLACE VIEW vw_phi_access_log AS
SELECT v.audit_id, v.event_ts, v.db_user, v.app_role, v.event_type, v.patient_id, v.details, v.integrity_status
  FROM vw_audit_chain_verification v
 WHERE v.event_type IN ('PHI_ACCESS', 'PHI_ACCESS_DENIED', 'PII_UPDATE', 'CLINICAL_UPDATE', 'PRESCRIPTION');

-- =====================================================================
-- PART 5: REPORT QUERIES  (click inside one query and press Ctrl+Enter)
-- =====================================================================

-- R1. 30-day readmission cohort matrix: discharge month x days-to-readmission
SELECT DATE_FORMAT(discharge_time, '%Y-%m') AS discharge_month,
       COUNT(*) AS index_discharges,
       SUM(CASE WHEN readmitted_within_30d = 1 AND days_to_next_admit <= 7                THEN 1 ELSE 0 END) AS readmit_0_7d,
       SUM(CASE WHEN readmitted_within_30d = 1 AND days_to_next_admit BETWEEN 8 AND 14    THEN 1 ELSE 0 END) AS readmit_8_14d,
       SUM(CASE WHEN readmitted_within_30d = 1 AND days_to_next_admit BETWEEN 15 AND 30   THEN 1 ELSE 0 END) AS readmit_15_30d,
       SUM(readmitted_within_30d) AS readmit_30d_total,
       ROUND(100 * SUM(readmitted_within_30d) / COUNT(*), 1) AS readmission_rate_pct
  FROM vw_readmission_analysis
 WHERE disposition <> 'DECEASED'
 GROUP BY DATE_FORMAT(discharge_time, '%Y-%m')
 ORDER BY discharge_month;

-- R1b. The same matrix by diagnosis group (with a ranking)
SELECT group_name,
       COUNT(*) AS index_discharges,
       SUM(readmitted_within_30d) AS readmitted_30d,
       ROUND(100 * SUM(readmitted_within_30d) / COUNT(*), 1) AS readmission_rate_pct,
       RANK() OVER (ORDER BY SUM(readmitted_within_30d) / COUNT(*) DESC) AS risk_rank
  FROM vw_readmission_analysis
 WHERE disposition <> 'DECEASED'
 GROUP BY group_name
 ORDER BY risk_rank, group_name;

-- R1c. Which stay led to which readmission (index stay -> readmission)
SELECT i.patient_id,
       i.encounter_id      AS index_encounter,
       i.group_name        AS index_diagnosis_group,
       i.discharge_time    AS index_discharge,
       n.encounter_id      AS readmission_encounter,
       n.group_name        AS readmission_diagnosis_group,
       i.days_to_next_admit
  FROM vw_readmission_analysis i
  JOIN vw_readmission_analysis n ON n.encounter_id = i.next_encounter_id
 WHERE i.readmitted_within_30d = 1
 ORDER BY i.days_to_next_admit, i.patient_id;

-- R2. Operating-room utilization heatmap (rows = OR and weekday, columns = hour of day, values = %)
SELECT resource_name, weekday_name,
       MAX(CASE WHEN hour_of_day =  7 THEN utilization_pct END) AS h07,
       MAX(CASE WHEN hour_of_day =  8 THEN utilization_pct END) AS h08,
       MAX(CASE WHEN hour_of_day =  9 THEN utilization_pct END) AS h09,
       MAX(CASE WHEN hour_of_day = 10 THEN utilization_pct END) AS h10,
       MAX(CASE WHEN hour_of_day = 11 THEN utilization_pct END) AS h11,
       MAX(CASE WHEN hour_of_day = 12 THEN utilization_pct END) AS h12,
       MAX(CASE WHEN hour_of_day = 13 THEN utilization_pct END) AS h13,
       MAX(CASE WHEN hour_of_day = 14 THEN utilization_pct END) AS h14,
       MAX(CASE WHEN hour_of_day = 15 THEN utilization_pct END) AS h15,
       MAX(CASE WHEN hour_of_day = 16 THEN utilization_pct END) AS h16,
       MAX(CASE WHEN hour_of_day = 17 THEN utilization_pct END) AS h17
  FROM vw_or_utilization_heatmap
 WHERE weekday_no BETWEEN 2 AND 6
 GROUP BY resource_name, weekday_no, weekday_name
 ORDER BY resource_name, weekday_no;

-- R2b. Utilization of each operating theater between 08:00 and 17:00
SELECT resource_name,
       ROUND(AVG(utilization_pct), 1) AS avg_utilization_pct,
       RANK() OVER (ORDER BY AVG(utilization_pct) DESC) AS utilization_rank
  FROM vw_or_utilization_heatmap
 WHERE weekday_no BETWEEN 2 AND 6 AND hour_of_day BETWEEN 8 AND 16
 GROUP BY resource_name;

-- R3. Average length of stay (ALOS) by diagnosis group
SELECT * FROM vw_alos_by_diagnosis_group ORDER BY alos_rank;

-- R3b. ALOS trend by discharge month (LAG shows the change from the month before)
SELECT DATE_FORMAT(e.discharge_time, '%Y-%m') AS discharge_month,
       COUNT(*) AS discharges,
       ROUND(AVG(e.los_hours) / 24, 2) AS alos_days,
       ROUND(AVG(e.los_hours) / 24
             - LAG(AVG(e.los_hours) / 24) OVER (ORDER BY DATE_FORMAT(e.discharge_time, '%Y-%m')), 2) AS change_vs_prev_month
  FROM clinical_encounters e
 WHERE e.encounter_type = 'INPATIENT' AND e.discharge_time IS NOT NULL
 GROUP BY DATE_FORMAT(e.discharge_time, '%Y-%m')
 ORDER BY discharge_month;

-- R4. Insurance claim denial aging
SELECT aging_bucket,
       COUNT(*)                AS denied_claims,
       SUM(claimed_amount)     AS denied_amount,
       ROUND(100 * SUM(claimed_amount) / SUM(SUM(claimed_amount)) OVER (), 1) AS pct_of_denied_value
  FROM vw_claim_denial_aging
 GROUP BY aging_bucket
 ORDER BY MIN(days_since_denial);

-- R4b. Denials by reason and insurer
SELECT denial_reason, provider_name, COUNT(*) AS denied_claims, SUM(claimed_amount) AS denied_amount,
       ROUND(AVG(days_since_denial), 0) AS avg_days_open
  FROM vw_claim_denial_aging
 GROUP BY denial_reason, provider_name
 ORDER BY denied_amount DESC;

-- R4c. Claims reconciliation: what is still open and with whom
SELECT recon_status, COUNT(*) AS bills, SUM(insurer_outstanding) AS owed_by_insurers, SUM(patient_outstanding) AS owed_by_patients
  FROM vw_claims_reconciliation
 GROUP BY recon_status
 ORDER BY bills DESC;

-- R5. Tamper-evident PHI access log (every row shows whether the hash chain is intact)
SELECT * FROM vw_phi_access_log ORDER BY audit_id DESC LIMIT 20;

-- R5b. Chain integrity summary (every row should be OK)
SELECT integrity_status, COUNT(*) AS audit_rows FROM vw_audit_chain_verification GROUP BY integrity_status;

-- R5c. Detects deletion of the newest rows (the chain head must equal the last row hash)
SELECT CASE WHEN COALESCE((SELECT row_hash FROM audit_log ORDER BY audit_id DESC LIMIT 1), REPEAT('0', 64))
                 = (SELECT last_hash FROM audit_chain_head WHERE head_id = 1)
            THEN 'OK: chain head matches the last audit row'
            ELSE 'ALERT: audit rows were removed from the end of the log' END AS head_check;

-- R6. Clinical pathways: the whole stage tree (recursive CTE) and where each patient is
SELECT pathway_name, depth, route, expected_days, cumulative_expected_days
  FROM vw_pathway_stage_tree
 ORDER BY pathway_id, cumulative_expected_days, stage_id;

SELECT * FROM vw_patient_pathway_progress ORDER BY progress_status, patient_pathway_id;

-- R7. Scheduling and triage
SELECT * FROM vw_waitlist_status WHERE status = 'WAITING' ORDER BY priority, queued_at;
SELECT triage_id, patient_id, acuity_level, chief_complaint, status, arrival_time
  FROM triage_queue ORDER BY status, acuity_level, arrival_time;

-- R8. Monthly RANGE partitions of the audit log (rows per partition) and partition pruning
SELECT PARTITION_NAME, TABLE_ROWS
  FROM information_schema.PARTITIONS
 WHERE TABLE_SCHEMA = 'hospital_db' AND TABLE_NAME = 'audit_log'
 ORDER BY PARTITION_ORDINAL_POSITION;

-- the "partitions" column of this EXPLAIN shows that only this month's partition is read
EXPLAIN SELECT *
  FROM audit_log
 WHERE event_ts >= DATE_FORMAT(CURDATE(), '%Y-%m-01')
   AND event_ts <  DATE_ADD(DATE_FORMAT(CURDATE(), '%Y-%m-01'), INTERVAL 1 MONTH);

-- =====================================================================
-- PART 6: DEMO OF MASKING, LOCKING, WAITLIST, TRIAGE, BILLING AND AUDIT
-- Run these ONE BY ONE (Ctrl+Enter) in the SAME Workbench tab (the role and variables are per session).
-- =====================================================================

-- D1. Dynamic masking: the same view shows different data for different roles
SET @app_role = 'FRONTDESK';
SELECT * FROM vw_patients_masked ORDER BY patient_id LIMIT 3;
SET @app_role = 'CLINICIAN';
SELECT * FROM vw_patients_masked ORDER BY patient_id LIMIT 3;
SELECT * FROM vw_patient_clinical_secure WHERE patient_id IN (7, 13);

-- D2. PHI access is logged in the tamper-evident audit chain
SET @app_role = 'CLINICIAN';
CALL sp_view_patient_record(3, 'Treatment review');
SELECT * FROM vw_phi_access_log ORDER BY audit_id DESC LIMIT 3;

-- D3. Conflict-free booking: the first request is BOOKED, the second one for the same slot is WAITLISTED
CALL sp_book_appointment(3, 2, NULL, 'CONSULTATION',
     TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 2 DAY), '14:00:00'),
     TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 2 DAY), '14:30:00'), 3, 'Chest pain review', @r1, @a1);
SELECT @r1 AS first_result, @a1 AS first_appointment;

CALL sp_book_appointment(4, 2, NULL, 'CONSULTATION',
     TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 2 DAY), '14:00:00'),
     TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 2 DAY), '14:30:00'), 2, 'Second patient, same slot', @r2, @a2);
SELECT @r2 AS second_result, @a2 AS second_appointment;

-- D4. Cancel the demo slot: the most urgent waiting patient (priority 1) is promoted automatically
SET @slot = (SELECT appointment_id FROM appointments WHERE notes = 'DEMO-SLOT' LIMIT 1);
CALL sp_cancel_appointment(@slot, @promoted);
SELECT @slot AS cancelled_appointment, @promoted AS promoted_appointment;
SELECT * FROM vw_waitlist_status WHERE doctor_name = 'Dr. Arvind Rao' ORDER BY priority;
SELECT * FROM vw_appointments_masked WHERE appointment_id IN (@slot, @promoted);

-- D5. High-concurrency triage: the doctor takes the most urgent patient (acuity 1 first)
CALL sp_claim_next_triage(15, @tid, @eid);
SELECT @tid AS triage_id, @eid AS encounter_id;
SELECT triage_id, patient_id, acuity_level, status, assigned_doctor_id FROM triage_queue ORDER BY acuity_level;
CALL sp_discharge_patient(@eid, 'HOME', 'I63.9');

-- D6. Billing flow: admit -> discharge -> bill -> claim -> insurer decision -> payments -> reconciled
CALL sp_admit_patient(3, 1, 'OUTPATIENT', 'Chest pain review', @enc);
CALL sp_discharge_patient(@enc, 'HOME', 'I21.9');
CALL sp_generate_bill(@enc, @bill);
SELECT * FROM bill_items WHERE bill_id = @bill;
SELECT bill_id, total_amount, insurance_portion, patient_portion FROM bills WHERE bill_id = @bill;

CALL sp_submit_claim(@bill, NULL, @claim);
CALL sp_adjudicate_claim(@claim, 'PARTIALLY_APPROVED', 300.00, 'CODING_ERROR', NULL);
SELECT bill_id, total_amount, insurance_portion, patient_portion FROM bills WHERE bill_id = @bill;

CALL sp_record_payment(@bill, @claim, 'INSURANCE', 300.00, 'NEFT', 'INS-DEMO');
CALL sp_record_payment(@bill, NULL, 'PATIENT', 900.00, 'UPI', 'PAT-DEMO');
SELECT * FROM vw_claims_reconciliation WHERE bill_id = @bill;

-- D7. Clinical pathway: start a hip-fracture pathway and move it forward two stages
CALL sp_start_pathway(30, 2, @pp);
CALL sp_advance_pathway(@pp);
CALL sp_advance_pathway(@pp);
SELECT * FROM vw_patient_pathway_progress WHERE patient_pathway_id = @pp;

-- D8. The audit chain is still intact after all these actions (every row should say OK)
SELECT integrity_status, COUNT(*) AS audit_rows FROM vw_audit_chain_verification GROUP BY integrity_status;

SET @app_role = 'ADMIN';

-- =====================================================================
-- OPTIONAL DEMOS (remove the leading -- from ONE line at a time). Most of them SHOULD fail, which
-- proves the rules work.
-- =====================================================================

-- E1. A billing user is blocked from PHI, and the attempt is logged:
-- SET @app_role = 'BILLING';
-- CALL sp_view_patient_record(1, 'Curiosity');
-- SELECT * FROM vw_phi_access_log WHERE event_type = 'PHI_ACCESS_DENIED' ORDER BY audit_id DESC LIMIT 3;

-- E2. A surgery without an operating theater is rejected:
-- CALL sp_book_appointment(5, 6, NULL, 'SURGERY', TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 3 DAY), '09:00:00'),
--      TIMESTAMP(DATE_ADD(CURDATE(), INTERVAL 3 DAY), '10:00:00'), 3, 'No theater', @x, @y);

-- E3. Allergy alert (patient 7 is allergic to Penicillin):
-- INSERT INTO prescriptions (encounter_id, patient_id, doctor_id, drug_name, drug_class, duration_days, quantity, unit_price)
-- SELECT encounter_id, 7, doctor_id, 'Amoxicillin 500mg', 'Penicillin', 5, 15, 4 FROM clinical_encounters WHERE patient_id = 7 LIMIT 1;

-- E4. Patient records cannot be deleted:
-- DELETE FROM patients_pii WHERE patient_id = 1;

-- E5. Overpaying a bill is rejected:
-- CALL sp_record_payment(1, NULL, 'PATIENT', 999999.00, 'CASH', 'TOO-MUCH');

-- E6. Tamper test: change one audit row, see TAMPERED / BROKEN CHAIN, then restore it.
-- SET @aid = (SELECT MIN(audit_id) FROM audit_log WHERE event_type = 'PHI_ACCESS');
-- SET @old = (SELECT details FROM audit_log WHERE audit_id = @aid);
-- UPDATE audit_log SET details = 'edited by an attacker' WHERE audit_id = @aid;
-- SELECT audit_id, integrity_status FROM vw_audit_chain_verification WHERE integrity_status <> 'OK';
-- UPDATE audit_log SET details = @old WHERE audit_id = @aid;
-- SELECT integrity_status, COUNT(*) FROM vw_audit_chain_verification GROUP BY integrity_status;

-- E7. Add the next monthly partition of the audit log (pass the first day of the new month):
-- CALL sp_add_audit_partition('2028-01-01');

-- E8. Concurrency test with TWO Workbench query tabs:
--   Pessimistic lock: in tab 1 run   START TRANSACTION;  SELECT * FROM doctors WHERE doctor_id = 2 FOR UPDATE;
--                     in tab 2 run   CALL sp_book_appointment(...) for doctor 2: it WAITS for tab 1.
--                     in tab 1 run   ROLLBACK;  and tab 2 continues.
--   SKIP LOCKED:      in tab 1 run   START TRANSACTION;
--                                    SELECT triage_id FROM triage_queue WHERE status = 'WAITING'
--                                    ORDER BY acuity_level, arrival_time LIMIT 1 FOR UPDATE SKIP LOCKED;
--                     in tab 2 run   the same query: it returns the NEXT patient, it does not wait.
--                     in tab 1 run   ROLLBACK;

-- E9. Real MySQL accounts and roles (needs an admin account; names and password are examples):
-- CREATE ROLE 'hospital_billing', 'hospital_clinician';
-- GRANT SELECT ON hospital_db.vw_patients_masked TO 'hospital_billing';
-- GRANT SELECT ON hospital_db.vw_billing_masked  TO 'hospital_billing';
-- GRANT SELECT, INSERT, UPDATE ON hospital_db.* TO 'hospital_clinician';
-- CREATE USER 'billing_user'@'localhost' IDENTIFIED BY 'ChangeMe#2026';
-- GRANT 'hospital_billing' TO 'billing_user'@'localhost';
