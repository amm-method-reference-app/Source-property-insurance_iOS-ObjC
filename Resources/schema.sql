-- Property insurance management: SQLite schema (version 1).
-- Target: SQLite library shipped with iOS 9 (3.8.x era). Only features available in SQLite 3.8 are used:
-- no RETURNING, no generated columns, no STRICT tables, no window functions.
-- Money: every amount is an INTEGER number of cents (CHECK constraints enforce sign and range).
-- Dates: DATE columns are 'YYYY-MM-DD' text; timestamps are UTC 'YYYY-MM-DDTHH:MM:SSZ' text.
-- Foreign keys are enforced at run time by the application (PRAGMA foreign_keys = ON on every connection).

CREATE TABLE schema_version (
  version INTEGER NOT NULL
);
INSERT INTO schema_version (version) VALUES (1);

CREATE TABLE app_config (
  config_key   TEXT PRIMARY KEY,
  config_value TEXT NOT NULL,
  updated_at   TEXT NOT NULL
);

CREATE TABLE lookups (
  category TEXT NOT NULL,
  code     TEXT NOT NULL,
  label    TEXT NOT NULL,
  active   INTEGER NOT NULL DEFAULT 1 CHECK (active IN (0, 1)),
  PRIMARY KEY (category, code)
);

CREATE TABLE users (
  id                   INTEGER PRIMARY KEY,
  username             TEXT NOT NULL UNIQUE CHECK (length(username) BETWEEN 3 AND 32),
  display_name         TEXT NOT NULL,
  role                 TEXT NOT NULL CHECK (role IN ('ADMIN','UNDERWRITER','ADJUSTER','BILLING','SUPERVISOR','AUDITOR','AGENT')),
  password_hash        TEXT NOT NULL,
  password_salt        TEXT NOT NULL,
  hash_iterations      INTEGER NOT NULL CHECK (hash_iterations >= 10000),
  active               INTEGER NOT NULL DEFAULT 1 CHECK (active IN (0, 1)),
  must_change_password INTEGER NOT NULL DEFAULT 0 CHECK (must_change_password IN (0, 1)),
  failed_attempts      INTEGER NOT NULL DEFAULT 0 CHECK (failed_attempts >= 0),
  locked_until         TEXT,
  created_at           TEXT NOT NULL
);

CREATE TABLE customers (
  id            INTEGER PRIMARY KEY,
  customer_no   TEXT NOT NULL UNIQUE,
  full_name     TEXT NOT NULL CHECK (length(trim(full_name)) > 0),
  date_of_birth TEXT,
  email         TEXT,
  phone         TEXT,
  address_line  TEXT NOT NULL,
  city          TEXT NOT NULL,
  region        TEXT NOT NULL,
  postal_code   TEXT NOT NULL,
  status        TEXT NOT NULL CHECK (status IN ('ACTIVE','INACTIVE')),
  created_by    TEXT NOT NULL,
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL
);
CREATE INDEX idx_customers_name ON customers (full_name);

CREATE TABLE properties (
  id                      INTEGER PRIMARY KEY,
  customer_id             INTEGER NOT NULL REFERENCES customers (id),
  address_line            TEXT NOT NULL,
  city                    TEXT NOT NULL,
  region                  TEXT NOT NULL,
  postal_code             TEXT NOT NULL,
  construction            TEXT NOT NULL CHECK (construction IN ('FRAME','MASONRY','STEEL')),
  year_built              INTEGER NOT NULL CHECK (year_built BETWEEN 1800 AND 2100),
  protection_class        INTEGER NOT NULL CHECK (protection_class BETWEEN 1 AND 10),
  occupancy               TEXT NOT NULL CHECK (occupancy IN ('OWNER_OCCUPIED','TENANT','SEASONAL')),
  replacement_cost_cents  INTEGER NOT NULL CHECK (replacement_cost_cents > 0),
  flood_zone              TEXT NOT NULL CHECK (flood_zone IN ('NONE','X','A','AE')),
  territory               TEXT NOT NULL CHECK (territory IN ('T1','T2','T3','T4','T5')),
  created_at              TEXT NOT NULL
);
CREATE INDEX idx_properties_customer ON properties (customer_id);

CREATE TABLE policies (
  id                      INTEGER PRIMARY KEY,
  policy_no               TEXT NOT NULL UNIQUE,
  customer_id             INTEGER NOT NULL REFERENCES customers (id),
  property_id             INTEGER NOT NULL REFERENCES properties (id),
  status                  TEXT NOT NULL CHECK (status IN ('QUOTED','REFERRED','DECLINED','ACTIVE','CANCELLED','EXPIRED','RENEWED')),
  term_start              TEXT NOT NULL,
  term_end                TEXT NOT NULL CHECK (term_end > term_start),
  building_limit_cents    INTEGER NOT NULL CHECK (building_limit_cents > 0),
  contents_limit_cents    INTEGER NOT NULL CHECK (contents_limit_cents >= 0),
  liability_limit_cents   INTEGER NOT NULL CHECK (liability_limit_cents >= 0),
  deductible_cents        INTEGER NOT NULL CHECK (deductible_cents > 0),
  premium_cents           INTEGER NOT NULL CHECK (premium_cents >= 0),
  rating_detail           TEXT NOT NULL,
  referral_reason         TEXT,
  cancelled_at            TEXT,
  cancel_reason           TEXT,
  renewed_from_id         INTEGER UNIQUE REFERENCES policies (id),
  producer_username       TEXT NOT NULL,
  created_by              TEXT NOT NULL,
  created_at              TEXT NOT NULL,
  updated_at              TEXT NOT NULL,
  version                 INTEGER NOT NULL DEFAULT 1 CHECK (version >= 1)
);
CREATE INDEX idx_policies_customer ON policies (customer_id);
CREATE INDEX idx_policies_status_end ON policies (status, term_end);

CREATE TABLE policy_endorsements (
  id                   INTEGER PRIMARY KEY,
  policy_id            INTEGER NOT NULL REFERENCES policies (id),
  seq                  INTEGER NOT NULL CHECK (seq >= 1),
  description          TEXT NOT NULL,
  premium_delta_cents  INTEGER NOT NULL,
  limit_delta_cents    INTEGER NOT NULL DEFAULT 0,
  created_by           TEXT NOT NULL,
  created_at           TEXT NOT NULL,
  UNIQUE (policy_id, seq)
);

CREATE TABLE underwriting_referrals (
  id            INTEGER PRIMARY KEY,
  policy_id     INTEGER NOT NULL REFERENCES policies (id),
  reason        TEXT NOT NULL,
  status        TEXT NOT NULL CHECK (status IN ('OPEN','APPROVED','DECLINED')),
  decided_by    TEXT,
  decided_at    TEXT,
  decision_note TEXT,
  created_at    TEXT NOT NULL,
  CHECK (decided_by IS NULL OR status <> 'OPEN')
);
CREATE INDEX idx_referrals_status ON underwriting_referrals (status);

CREATE TABLE moratoriums (
  id          INTEGER PRIMARY KEY,
  territory   TEXT NOT NULL CHECK (territory IN ('T1','T2','T3','T4','T5')),
  start_date  TEXT NOT NULL,
  end_date    TEXT NOT NULL CHECK (end_date >= start_date),
  reason      TEXT NOT NULL,
  active      INTEGER NOT NULL DEFAULT 1 CHECK (active IN (0, 1))
);

CREATE TABLE claims (
  id                  INTEGER PRIMARY KEY,
  claim_no            TEXT NOT NULL UNIQUE,
  policy_id           INTEGER NOT NULL REFERENCES policies (id),
  customer_id         INTEGER NOT NULL REFERENCES customers (id),
  loss_date           TEXT NOT NULL,
  reported_date       TEXT NOT NULL,
  cause_code          TEXT NOT NULL,
  description         TEXT NOT NULL,
  status              TEXT NOT NULL CHECK (status IN ('OPEN','FRAUD_REVIEW','SETTLED','CLOSED','DENIED')),
  assigned_to         TEXT,
  reserve_cents       INTEGER NOT NULL DEFAULT 0 CHECK (reserve_cents >= 0),
  paid_cents          INTEGER NOT NULL DEFAULT 0 CHECK (paid_cents >= 0),
  recovery_cents      INTEGER NOT NULL DEFAULT 0 CHECK (recovery_cents >= 0),
  fraud_score         INTEGER NOT NULL DEFAULT 0 CHECK (fraud_score >= 0),
  subrogation_status  TEXT NOT NULL DEFAULT 'NONE' CHECK (subrogation_status IN ('NONE','OPEN','RECOVERED','CLOSED')),
  created_by          TEXT NOT NULL,
  created_at          TEXT NOT NULL,
  updated_at          TEXT NOT NULL,
  closed_at           TEXT,
  version             INTEGER NOT NULL DEFAULT 1 CHECK (version >= 1),
  CHECK (loss_date <= reported_date)
);
CREATE INDEX idx_claims_policy ON claims (policy_id);
CREATE INDEX idx_claims_customer ON claims (customer_id);
CREATE INDEX idx_claims_status ON claims (status);

CREATE TABLE claim_activities (
  id            INTEGER PRIMARY KEY,
  claim_id      INTEGER NOT NULL REFERENCES claims (id),
  activity_type TEXT NOT NULL CHECK (activity_type IN ('NOTE','ASSIGNMENT','RESERVE','PAYMENT','STATUS','FRAUD','SUBROGATION','DOCUMENT')),
  note          TEXT NOT NULL,
  actor         TEXT NOT NULL,
  created_at    TEXT NOT NULL
);
CREATE INDEX idx_claim_activities_claim ON claim_activities (claim_id);

CREATE TABLE claim_reserve_history (
  id           INTEGER PRIMARY KEY,
  claim_id     INTEGER NOT NULL REFERENCES claims (id),
  amount_cents INTEGER NOT NULL CHECK (amount_cents >= 0),
  reason       TEXT NOT NULL,
  actor        TEXT NOT NULL,
  created_at   TEXT NOT NULL
);

CREATE TABLE claim_payments (
  id            INTEGER PRIMARY KEY,
  claim_id      INTEGER NOT NULL REFERENCES claims (id),
  payee         TEXT NOT NULL,
  amount_cents  INTEGER NOT NULL CHECK (amount_cents > 0),
  status        TEXT NOT NULL CHECK (status IN ('PENDING_APPROVAL','APPROVED','PAID','REJECTED')),
  requested_by  TEXT NOT NULL,
  approved_by   TEXT,
  created_at    TEXT NOT NULL,
  decided_at    TEXT,
  paid_at       TEXT,
  CHECK (approved_by IS NULL OR approved_by <> requested_by)
);
CREATE INDEX idx_claim_payments_claim ON claim_payments (claim_id);

CREATE TABLE claim_recoveries (
  id           INTEGER PRIMARY KEY,
  claim_id     INTEGER NOT NULL REFERENCES claims (id),
  amount_cents INTEGER NOT NULL CHECK (amount_cents > 0),
  source       TEXT NOT NULL,
  received_at  TEXT NOT NULL,
  created_by   TEXT NOT NULL
);

CREATE TABLE invoices (
  id            INTEGER PRIMARY KEY,
  invoice_no    TEXT NOT NULL UNIQUE,
  policy_id     INTEGER NOT NULL REFERENCES policies (id),
  amount_cents  INTEGER NOT NULL CHECK (amount_cents > 0),
  paid_cents    INTEGER NOT NULL DEFAULT 0 CHECK (paid_cents >= 0 AND paid_cents <= amount_cents),
  due_date      TEXT NOT NULL,
  status        TEXT NOT NULL CHECK (status IN ('OPEN','PARTIAL','PAID','OVERDUE','VOID')),
  created_at    TEXT NOT NULL
);
CREATE INDEX idx_invoices_policy ON invoices (policy_id);
CREATE INDEX idx_invoices_status_due ON invoices (status, due_date);

CREATE TABLE payments (
  id           INTEGER PRIMARY KEY,
  invoice_id   INTEGER NOT NULL REFERENCES invoices (id),
  amount_cents INTEGER NOT NULL CHECK (amount_cents > 0),
  method       TEXT NOT NULL CHECK (method IN ('CASH','CHECK','CARD','BANK')),
  reference    TEXT NOT NULL,
  received_at  TEXT NOT NULL,
  actor        TEXT NOT NULL
);
CREATE INDEX idx_payments_invoice ON payments (invoice_id);

CREATE TABLE refunds (
  id            INTEGER PRIMARY KEY,
  policy_id     INTEGER NOT NULL REFERENCES policies (id),
  amount_cents  INTEGER NOT NULL CHECK (amount_cents > 0),
  reason        TEXT NOT NULL,
  status        TEXT NOT NULL CHECK (status IN ('PENDING_APPROVAL','APPROVED','PAID','REJECTED')),
  requested_by  TEXT NOT NULL,
  approved_by   TEXT,
  created_at    TEXT NOT NULL,
  decided_at    TEXT,
  CHECK (approved_by IS NULL OR approved_by <> requested_by)
);

CREATE TABLE payment_plans (
  id                 INTEGER PRIMARY KEY,
  policy_id          INTEGER NOT NULL UNIQUE REFERENCES policies (id),
  installments       INTEGER NOT NULL CHECK (installments BETWEEN 2 AND 12),
  installment_cents  INTEGER NOT NULL CHECK (installment_cents > 0),
  start_date         TEXT NOT NULL,
  status             TEXT NOT NULL CHECK (status IN ('ACTIVE','COMPLETED','CANCELLED')),
  created_at         TEXT NOT NULL
);

CREATE TABLE commissions (
  id           INTEGER PRIMARY KEY,
  policy_id    INTEGER NOT NULL REFERENCES policies (id),
  producer     TEXT NOT NULL,
  rate_bps     INTEGER NOT NULL CHECK (rate_bps BETWEEN 0 AND 5000),
  amount_cents INTEGER NOT NULL CHECK (amount_cents >= 0),
  status       TEXT NOT NULL CHECK (status IN ('ACCRUED','PAID')),
  created_at   TEXT NOT NULL
);

CREATE TABLE treaties (
  id              INTEGER PRIMARY KEY,
  treaty_code     TEXT NOT NULL UNIQUE,
  reinsurer       TEXT NOT NULL,
  share_bps       INTEGER NOT NULL CHECK (share_bps BETWEEN 1 AND 10000),
  retention_cents INTEGER NOT NULL CHECK (retention_cents >= 0),
  effective_year  INTEGER NOT NULL,
  active          INTEGER NOT NULL DEFAULT 1 CHECK (active IN (0, 1))
);

CREATE TABLE cessions (
  id                    INTEGER PRIMARY KEY,
  policy_id             INTEGER NOT NULL REFERENCES policies (id),
  treaty_id             INTEGER NOT NULL REFERENCES treaties (id),
  ceded_premium_cents   INTEGER NOT NULL CHECK (ceded_premium_cents >= 0),
  ceded_limit_cents     INTEGER NOT NULL CHECK (ceded_limit_cents >= 0),
  created_at            TEXT NOT NULL,
  UNIQUE (policy_id, treaty_id)
);

CREATE TABLE documents (
  id           INTEGER PRIMARY KEY,
  owner_type   TEXT NOT NULL CHECK (owner_type IN ('CUSTOMER','POLICY','CLAIM')),
  owner_id     INTEGER NOT NULL,
  original_name TEXT NOT NULL,
  stored_name  TEXT NOT NULL UNIQUE,
  content_type TEXT NOT NULL CHECK (content_type IN ('application/pdf','text/plain','image/png')),
  size_bytes   INTEGER NOT NULL CHECK (size_bytes > 0),
  sha256       TEXT NOT NULL CHECK (length(sha256) = 64),
  created_by   TEXT NOT NULL,
  created_at   TEXT NOT NULL
);
CREATE INDEX idx_documents_owner ON documents (owner_type, owner_id);

CREATE TABLE tasks (
  id          INTEGER PRIMARY KEY,
  title       TEXT NOT NULL,
  assigned_to TEXT NOT NULL,
  due_date    TEXT NOT NULL,
  status      TEXT NOT NULL CHECK (status IN ('OPEN','DONE')),
  owner_type  TEXT,
  owner_id    INTEGER,
  created_by  TEXT NOT NULL,
  created_at  TEXT NOT NULL
);
CREATE INDEX idx_tasks_assignee ON tasks (assigned_to, status);

CREATE TABLE notifications (
  id          INTEGER PRIMARY KEY,
  username    TEXT NOT NULL,
  message     TEXT NOT NULL,
  read_flag   INTEGER NOT NULL DEFAULT 0 CHECK (read_flag IN (0, 1)),
  created_at  TEXT NOT NULL
);
CREATE INDEX idx_notifications_user ON notifications (username, read_flag);

CREATE TABLE correspondence_templates (
  template_code TEXT PRIMARY KEY,
  subject       TEXT NOT NULL,
  body          TEXT NOT NULL
);

CREATE TABLE correspondence (
  id               INTEGER PRIMARY KEY,
  template_code    TEXT NOT NULL REFERENCES correspondence_templates (template_code),
  owner_type       TEXT NOT NULL CHECK (owner_type IN ('CUSTOMER','POLICY','CLAIM')),
  owner_id         INTEGER NOT NULL,
  rendered_subject TEXT NOT NULL,
  rendered_body    TEXT NOT NULL,
  created_by       TEXT NOT NULL,
  created_at       TEXT NOT NULL
);

CREATE TABLE audit_log (
  id          INTEGER PRIMARY KEY,
  occurred_at TEXT NOT NULL,
  actor       TEXT NOT NULL,
  action      TEXT NOT NULL,
  entity_type TEXT NOT NULL,
  entity_id   TEXT NOT NULL,
  outcome     TEXT NOT NULL CHECK (outcome IN ('SUCCESS','DENIED','FAILURE')),
  detail      TEXT NOT NULL
);
CREATE INDEX idx_audit_time ON audit_log (occurred_at);
CREATE INDEX idx_audit_entity ON audit_log (entity_type, entity_id);

CREATE TABLE job_runs (
  id              INTEGER PRIMARY KEY,
  job_name        TEXT NOT NULL CHECK (job_name IN ('RENEWAL','EXPIRATION','FRAUD','PAYMENT','RESERVE')),
  started_at      TEXT NOT NULL,
  finished_at     TEXT,
  status          TEXT NOT NULL CHECK (status IN ('RUNNING','SUCCESS','FAILED')),
  processed_count INTEGER NOT NULL DEFAULT 0 CHECK (processed_count >= 0),
  message         TEXT NOT NULL,
  triggered_by    TEXT NOT NULL
);

-- Reference data (not demo data): lookups and correspondence templates.
INSERT INTO lookups (category, code, label) VALUES
  ('CAUSE', 'FIRE', 'Fire'),
  ('CAUSE', 'WATER', 'Water damage'),
  ('CAUSE', 'WIND', 'Windstorm'),
  ('CAUSE', 'THEFT', 'Theft'),
  ('CAUSE', 'LIABILITY', 'Liability claim'),
  ('CAUSE', 'HAIL', 'Hail'),
  ('CAUSE', 'FLOOD', 'Flood (excluded unless endorsed)'),
  ('PAYMENT_METHOD', 'CASH', 'Cash'),
  ('PAYMENT_METHOD', 'CHECK', 'Check'),
  ('PAYMENT_METHOD', 'CARD', 'Card'),
  ('PAYMENT_METHOD', 'BANK', 'Bank transfer'),
  ('CONSTRUCTION', 'FRAME', 'Frame'),
  ('CONSTRUCTION', 'MASONRY', 'Masonry'),
  ('CONSTRUCTION', 'STEEL', 'Steel');

INSERT INTO correspondence_templates (template_code, subject, body) VALUES
  ('QUOTE_LETTER', 'Your quotation {{policy_no}}', 'Dear {{customer_name}}, your quotation {{policy_no}} premium is {{premium}}.'),
  ('CLAIM_ACK', 'Claim {{claim_no}} received', 'Dear {{customer_name}}, we received claim {{claim_no}} and an adjuster will contact you.'),
  ('INVOICE_REMINDER', 'Payment reminder {{invoice_no}}', 'Dear {{customer_name}}, invoice {{invoice_no}} of {{amount}} is overdue.');

CREATE TABLE claim_fraud_flags (
  id           INTEGER PRIMARY KEY,
  claim_id     INTEGER NOT NULL REFERENCES claims (id),
  rule_code    TEXT NOT NULL,
  detail       TEXT NOT NULL,
  created_at   TEXT NOT NULL,
  UNIQUE (claim_id, rule_code)
);
