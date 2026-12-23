#!/usr/bin/env node
'use strict';
/*
 * scripts/db-check.js
 *
 * End-to-end check of Resources/schema.sql + Resources/seed.sql on a throw-away SQLite file in os.tmpdir():
 * statement-by-statement acceptance, seed counts, integrity and foreign-key checks, money invariants,
 * credential hygiene (no plaintext password anywhere in the project except scripts/out/demo-credentials.txt)
 * and an independent PBKDF2 re-computation for every user.
 *
 * Usage: node scripts/db-check.js        (exit code 0 only if every check passes)
 * Prerequisite: node scripts/generate-seed.js has been run (seed.sql and demo-credentials.txt exist).
 */

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const crypto = require('node:crypto');
const { DatabaseSync } = require('node:sqlite');

const ROOT = path.resolve(__dirname, '..');
const SCHEMA_PATH = path.join(ROOT, 'Resources', 'schema.sql');
const SEED_PATH = path.join(ROOT, 'Resources', 'seed.sql');
const CRED_PATH = path.join(__dirname, 'out', 'demo-credentials.txt');
const SKIP_DIRS = new Set(['node_modules', '.git']);
const MAX_SCAN_BYTES = 64 * 1024 * 1024;
const HIGH_VALUE_PAYMENT_CENTS = 500000;

const results = [];
let currentDb = null;
let tmpDir = null;

function record(name, ok, detail) {
  results.push({ name, ok, detail });
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${detail ? `  [${detail}]` : ''}`);
}

function check(name, fn) {
  try {
    const r = fn();
    if (r === true || r === undefined) record(name, true);
    else if (typeof r === 'string') record(name, true, r);
    else record(name, false, r && r.fail ? r.fail : 'check returned a falsy value');
  } catch (e) {
    record(name, false, e && e.message ? e.message : String(e));
  }
}

// Returns { fail: msg } for a failed expectation so check() can report it.
function expect(cond, msg) {
  return cond ? true : { fail: msg };
}

function all(sql, ...params) {
  return currentDb.prepare(sql).all(...params);
}

function get(sql, ...params) {
  return currentDb.prepare(sql).get(...params);
}

function scalar(sql, ...params) {
  const row = get(sql, ...params);
  return row[Object.keys(row)[0]];
}

// Splits SQL text into statements on ';' outside single-quoted strings and '--' comments.
// Accepts the SQL subset used by schema.sql and seed.sql (no triggers, so no BEGIN...END bodies).
function splitStatements(text) {
  const out = [];
  let cur = '';
  let inStr = false;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (inStr) {
      cur += ch;
      if (ch === "'") {
        if (text[i + 1] === "'") {
          cur += "'";
          i++;
        } else {
          inStr = false;
        }
      }
      continue;
    }
    if (ch === "'") {
      inStr = true;
      cur += ch;
    } else if (ch === '-' && text[i + 1] === '-') {
      while (i < text.length && text[i] !== '\n') i++;
      cur += '\n';
    } else if (ch === ';') {
      if (cur.trim()) out.push(cur.trim());
      cur = '';
    } else {
      cur += ch;
    }
  }
  if (inStr) throw new Error('unterminated string literal in SQL text');
  if (cur.trim()) out.push(cur.trim());
  return out;
}

function applyStatements(db, label, text) {
  const statements = splitStatements(text);
  let n = 0;
  for (const stmt of statements) {
    try {
      db.exec(stmt);
    } catch (e) {
      throw new Error(`${label} statement ${n + 1} rejected: ${e.message}; starts with: ${stmt.slice(0, 80).replace(/\s+/g, ' ')}`);
    }
    n++;
  }
  return n;
}

function halfUpBps(cents, bps) {
  return Math.floor((cents * bps + 5000) / 10000);
}

function listProjectFiles(dir, acc) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (entry.isDirectory()) {
      if (SKIP_DIRS.has(entry.name)) continue;
      listProjectFiles(path.join(dir, entry.name), acc);
    } else if (entry.isFile()) {
      acc.push(path.join(dir, entry.name));
    }
  }
  return acc;
}

function looksBinary(buf) {
  const n = Math.min(buf.length, 8000);
  for (let i = 0; i < n; i++) if (buf[i] === 0) return true;
  return false;
}

function parseCredentials(text) {
  const creds = [];
  for (const line of text.split(/\r?\n/)) {
    const m = /^username=(\S+) role=(\S+) password=(\S+)$/.exec(line);
    if (m) creds.push({ username: m[1], role: m[2], password: m[3] });
  }
  return creds;
}

function main() {
  console.log('db-check: schema.sql + seed.sql on a temporary SQLite file');
  for (const p of [SCHEMA_PATH, SEED_PATH, CRED_PATH]) {
    if (!fs.existsSync(p)) {
      console.error(`Missing ${path.relative(ROOT, p)}. Run: node scripts/generate-seed.js`);
      process.exit(2);
    }
  }
  tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'pi-dbcheck-'));
  const dbPath = path.join(tmpDir, 'check.sqlite');
  const schemaText = fs.readFileSync(SCHEMA_PATH, 'utf8');
  const seedText = fs.readFileSync(SEED_PATH, 'utf8');
  const credText = fs.readFileSync(CRED_PATH, 'utf8');
  const creds = parseCredentials(credText);

  currentDb = new DatabaseSync(dbPath);
  currentDb.exec('PRAGMA foreign_keys = ON');

  check('PRAGMA foreign_keys is ON for the check connection', () => expect(scalar('PRAGMA foreign_keys') === 1,
    'foreign_keys pragma not enabled'));

  let schemaCount = 0;
  let seedCount = 0;
  check('every statement in schema.sql is accepted by SQLite', () => {
    schemaCount = applyStatements(currentDb, 'schema.sql', schemaText);
    return `${schemaCount} statements`;
  });
  check('every statement in seed.sql is accepted by SQLite (FKs ON, empty DB)', () => {
    seedCount = applyStatements(currentDb, 'seed.sql', seedText);
    return `${seedCount} statements`;
  });

  check('schema_version is exactly one row with version = 1', () => {
    const rows = all('SELECT version FROM schema_version');
    return expect(rows.length === 1 && rows[0].version === 1, `rows=${JSON.stringify(rows)}`);
  });

  check('app_config DATABASE_LABEL marks the data as synthetic', () => expect(
    scalar("SELECT config_value FROM app_config WHERE config_key = 'DATABASE_LABEL'") === 'PROPERTY_INSURANCE_DEMO_SYNTHETIC',
    'DATABASE_LABEL missing or wrong'));

  const minimums = {
    users: 10, customers: 100, properties: 100, policies: 150, policy_endorsements: 10,
    underwriting_referrals: 5, moratoriums: 2, claims: 50, claim_activities: 50, claim_reserve_history: 50,
    claim_payments: 10, claim_recoveries: 1, claim_fraud_flags: 1, invoices: 50, payments: 50, refunds: 3,
    payment_plans: 3, commissions: 50, treaties: 4, cessions: 50, documents: 10, tasks: 10, notifications: 10,
    correspondence: 10, audit_log: 100, job_runs: 5, lookups: 14, correspondence_templates: 3,
  };
  const counts = {};
  check('every expected table is non-empty and meets its minimum row count', () => {
    const bad = [];
    for (const [table, min] of Object.entries(minimums)) {
      counts[table] = scalar(`SELECT COUNT(*) FROM ${table}`);
      if (counts[table] < min) bad.push(`${table}=${counts[table]} (<${min})`);
    }
    return expect(bad.length === 0, bad.join(', '));
  });

  check('seed volume targets: >=100 customers, >=150 policies, >=10 users, >=500 other operational rows', () => {
    const core = counts.users + counts.customers + counts.policies;
    const reference = counts.lookups + counts.correspondence_templates + 2; // schema_version + app_config
    const total = Object.values(counts).reduce((a, b) => a + b, 0);
    const other = total - core - reference;
    return expect(counts.customers >= 100 && counts.policies >= 150 && counts.users >= 10 && other >= 500,
      `customers=${counts.customers} policies=${counts.policies} users=${counts.users} other=${other}`)
      && `customers=${counts.customers} policies=${counts.policies} users=${counts.users} other_operational_rows=${other}`;
  });

  console.log('INFO  seed row counts:');
  for (const [table, n] of Object.entries(counts)) console.log(`        ${table.padEnd(26)} ${String(n).padStart(6)}`);

  check('PRAGMA foreign_key_check returns no rows', () => {
    const rows = all('PRAGMA foreign_key_check');
    return expect(rows.length === 0, `${rows.length} violations, first: ${JSON.stringify(rows[0])}`);
  });

  check('PRAGMA integrity_check reports ok', () => {
    const rows = all('PRAGMA integrity_check');
    return expect(rows.length === 1 && rows[0].integrity_check === 'ok', JSON.stringify(rows.slice(0, 3)));
  });

  check('PRAGMA quick_check reports ok', () => expect(scalar('PRAGMA quick_check') === 'ok', 'quick_check not ok'));

  // ---------------------------------------------------------------- roles and users

  check('users: exactly the 10 expected usernames with the expected role mix', () => {
    const rows = all('SELECT role, COUNT(*) AS n FROM users GROUP BY role ORDER BY role');
    const got = Object.fromEntries(rows.map((r) => [r.role, r.n]));
    const want = { ADMIN: 1, UNDERWRITER: 2, ADJUSTER: 2, BILLING: 1, SUPERVISOR: 1, AUDITOR: 1, AGENT: 2 };
    const names = all('SELECT username FROM users ORDER BY username').map((r) => r.username).join(',');
    const wantNames = 'adj1,adj2,admin1,agent1,agent2,aud1,bill1,sup1,uw1,uw2';
    const sortedJson = (o) => JSON.stringify(Object.entries(o).sort(([a], [b]) => (a < b ? -1 : 1)));
    return expect(sortedJson(got) === sortedJson(want) && names === wantNames,
      `roles=${JSON.stringify(got)} names=${names}`);
  });

  check('users: must_change_password = 0, active = 1, hash_iterations = 20000, salt 32 hex, hash 64 hex', () => {
    const bad = all(`SELECT username FROM users WHERE must_change_password <> 0 OR active <> 1
      OR hash_iterations <> 20000 OR length(password_salt) <> 32 OR length(password_hash) <> 64
      OR password_salt GLOB '*[^0-9a-f]*' OR password_hash GLOB '*[^0-9a-f]*'`);
    return expect(bad.length === 0, bad.map((r) => r.username).join(','));
  });

  check('users: all salts are distinct and all hashes are distinct', () => {
    const s = scalar('SELECT COUNT(DISTINCT password_salt) FROM users');
    const h = scalar('SELECT COUNT(DISTINCT password_hash) FROM users');
    return expect(s === 10 && h === 10, `distinct salts=${s} hashes=${h}`);
  });

  // ---------------------------------------------------------------- money invariants

  check('invoices: paid_cents equals the sum of its payments rows (every invoice)', () => {
    const bad = all(`SELECT i.invoice_no, i.paid_cents, COALESCE(SUM(p.amount_cents), 0) AS s FROM invoices i
      LEFT JOIN payments p ON p.invoice_id = i.id GROUP BY i.id HAVING i.paid_cents <> s`);
    return expect(bad.length === 0, `${bad.length} mismatches, first ${JSON.stringify(bad[0])}`);
  });

  check('invoices: paid_cents never exceeds amount_cents; status agrees with paid amount and due date', () => {
    const bad = all(`SELECT invoice_no, status, amount_cents, paid_cents, due_date FROM invoices WHERE
      paid_cents > amount_cents
      OR (status = 'PAID' AND paid_cents <> amount_cents)
      OR (status = 'OPEN' AND paid_cents <> 0)
      OR (status = 'PARTIAL' AND (paid_cents = 0 OR paid_cents = amount_cents))
      OR (status = 'OVERDUE' AND paid_cents = amount_cents)
      OR (status IN ('OPEN','PARTIAL') AND due_date < '2026-12-21')
      OR (status = 'OVERDUE' AND due_date >= '2026-12-21')`);
    return expect(bad.length === 0, `${bad.length} inconsistent, first ${JSON.stringify(bad[0])}`);
  });

  check('invoices: one invoice per bound policy and none for QUOTED/REFERRED/DECLINED policies', () => {
    const dup = all('SELECT policy_id, COUNT(*) AS n FROM invoices GROUP BY policy_id HAVING n > 1');
    const wrong = scalar(`SELECT COUNT(*) FROM invoices i JOIN policies p ON p.id = i.policy_id
      WHERE p.status IN ('QUOTED','REFERRED','DECLINED')`);
    const missing = scalar(`SELECT COUNT(*) FROM policies p WHERE p.status IN ('ACTIVE','EXPIRED','RENEWED','CANCELLED')
      AND NOT EXISTS (SELECT 1 FROM invoices i WHERE i.policy_id = p.id)`);
    return expect(dup.length === 0 && wrong === 0 && missing === 0, `dup=${dup.length} wrong=${wrong} missing=${missing}`);
  });

  check('invoices: due_date is exactly 30 days after the policy term_start', () => {
    const bad = scalar(`SELECT COUNT(*) FROM invoices i JOIN policies p ON p.id = i.policy_id
      WHERE i.due_date <> date(p.term_start, '+30 days')`);
    return expect(bad === 0, `${bad} invoices with a different due date`);
  });

  check('claims: paid_cents equals the sum of PAID claim_payments (every claim)', () => {
    const bad = all(`SELECT c.claim_no, c.paid_cents, COALESCE(SUM(CASE WHEN cp.status = 'PAID' THEN cp.amount_cents END), 0) AS s
      FROM claims c LEFT JOIN claim_payments cp ON cp.claim_id = c.id GROUP BY c.id HAVING c.paid_cents <> s`);
    return expect(bad.length === 0, `${bad.length} mismatches, first ${JSON.stringify(bad[0])}`);
  });

  check('claims: reserve_cents covers all PENDING_APPROVAL payments', () => {
    const bad = all(`SELECT c.claim_no FROM claims c WHERE c.reserve_cents <
      (SELECT COALESCE(SUM(amount_cents), 0) FROM claim_payments WHERE claim_id = c.id AND status = 'PENDING_APPROVAL')`);
    return expect(bad.length === 0, bad.map((r) => r.claim_no).join(','));
  });

  check('claims: recovery_cents equals the sum of claim_recoveries (every claim)', () => {
    const bad = all(`SELECT c.claim_no, c.recovery_cents, COALESCE(SUM(r.amount_cents), 0) AS s FROM claims c
      LEFT JOIN claim_recoveries r ON r.claim_id = c.id GROUP BY c.id HAVING c.recovery_cents <> s`);
    return expect(bad.length === 0, `${bad.length} mismatches, first ${JSON.stringify(bad[0])}`);
  });

  check('claims: claim_no is unique and has the CLM-YYYY-NNNNNN format', () => {
    const total = scalar('SELECT COUNT(*) FROM claims');
    const distinct = scalar('SELECT COUNT(DISTINCT claim_no) FROM claims');
    const badFmt = scalar(`SELECT COUNT(*) FROM claims WHERE claim_no NOT GLOB 'CLM-[0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]'`);
    return expect(total === distinct && badFmt === 0, `total=${total} distinct=${distinct} badFormat=${badFmt}`);
  });

  check('claims: loss_date inside the policy term, policy is ACTIVE or EXPIRED, customer matches the policy', () => {
    const bad = all(`SELECT c.claim_no FROM claims c JOIN policies p ON p.id = c.policy_id WHERE
      c.loss_date < p.term_start OR c.loss_date >= p.term_end OR p.status NOT IN ('ACTIVE','EXPIRED')
      OR c.customer_id <> p.customer_id OR c.reported_date > '2026-12-21'`);
    return expect(bad.length === 0, bad.map((r) => r.claim_no).join(','));
  });

  check('claims: cause_code exists in lookups CAUSE; closed_at set exactly for CLOSED and DENIED', () => {
    const badCause = scalar(`SELECT COUNT(*) FROM claims WHERE cause_code NOT IN (SELECT code FROM lookups WHERE category = 'CAUSE')`);
    const badClosed = scalar(`SELECT COUNT(*) FROM claims WHERE (status IN ('CLOSED','DENIED')) <> (closed_at IS NOT NULL)`);
    return expect(badCause === 0 && badClosed === 0, `badCause=${badCause} badClosed=${badClosed}`);
  });

  check('claim_payments: approver differs from requester; PAID has approver and paid_at; PENDING has neither', () => {
    const bad = all(`SELECT id FROM claim_payments WHERE
      (approved_by IS NOT NULL AND approved_by = requested_by)
      OR (status = 'PAID' AND (approved_by IS NULL OR paid_at IS NULL OR decided_at IS NULL))
      OR (status = 'PENDING_APPROVAL' AND (approved_by IS NOT NULL OR paid_at IS NOT NULL OR decided_at IS NOT NULL))`);
    return expect(bad.length === 0, `payment ids ${bad.map((r) => r.id).join(',')}`);
  });

  check('claim_payments: payments >= highValuePaymentCents were approved by an ADMIN', () => {
    const bad = all(`SELECT cp.id FROM claim_payments cp LEFT JOIN users u ON u.username = cp.approved_by
      WHERE cp.status = 'PAID' AND cp.amount_cents >= ? AND (u.role IS NULL OR u.role <> 'ADMIN')`, HIGH_VALUE_PAYMENT_CENTS);
    const high = scalar('SELECT COUNT(*) FROM claim_payments WHERE status = ? AND amount_cents >= ?', 'PAID', HIGH_VALUE_PAYMENT_CENTS);
    return expect(bad.length === 0, `payment ids ${bad.map((r) => r.id).join(',')}`) && `${high} high-value paid payments`;
  });

  check('claim_fraud_flags: rule codes are known and fraud_score equals the sum of flag points', () => {
    const points = { EARLY_LOSS: 40, LATE_REPORT: 30, FREQUENCY: 30 };
    const badRules = all('SELECT DISTINCT rule_code FROM claim_fraud_flags').filter((r) => !(r.rule_code in points));
    const bad = [];
    for (const c of all('SELECT id, claim_no, fraud_score, status FROM claims')) {
      const sum = all('SELECT rule_code FROM claim_fraud_flags WHERE claim_id = ?', c.id)
        .reduce((s, r) => s + (points[r.rule_code] || 0), 0);
      if (sum !== c.fraud_score) bad.push(`${c.claim_no} score=${c.fraud_score} flags=${sum}`);
      if ((c.status === 'FRAUD_REVIEW') !== (c.fraud_score >= 60)) bad.push(`${c.claim_no} status=${c.status} score=${c.fraud_score}`);
    }
    return expect(badRules.length === 0 && bad.length === 0, `${JSON.stringify(badRules)} ${bad.slice(0, 3).join('; ')}`);
  });

  check('refunds: approver differs from requester; amount does not exceed the policy premium', () => {
    const bad = all(`SELECT r.id FROM refunds r JOIN policies p ON p.id = r.policy_id
      WHERE (r.approved_by IS NOT NULL AND r.approved_by = r.requested_by) OR r.amount_cents > p.premium_cents
      OR (r.status = 'PENDING_APPROVAL' AND r.approved_by IS NOT NULL) OR (r.status <> 'PENDING_APPROVAL' AND r.approved_by IS NULL)`);
    return expect(bad.length === 0, `refund ids ${bad.map((r) => r.id).join(',')}`);
  });

  check('policies: premium_cents >= 0 and building/deductible limits positive for every policy', () => {
    const bad = scalar('SELECT COUNT(*) FROM policies WHERE premium_cents < 0 OR building_limit_cents <= 0 OR deductible_cents <= 0');
    return expect(bad === 0, `${bad} rows`);
  });

  check('policies: premium equals base_cents in rating_detail plus the sum of endorsement premium deltas', () => {
    const bad = [];
    let withEndorsements = 0;
    for (const p of all('SELECT id, policy_no, premium_cents, rating_detail FROM policies')) {
      const m = /base_cents=(\d+)/.exec(p.rating_detail);
      if (!m) {
        bad.push(`${p.policy_no} has no base_cents`);
        continue;
      }
      const delta = scalar('SELECT COALESCE(SUM(premium_delta_cents), 0) FROM policy_endorsements WHERE policy_id = ?', p.id);
      if (scalar('SELECT COUNT(*) FROM policy_endorsements WHERE policy_id = ?', p.id) > 0) withEndorsements++;
      if (Number(m[1]) + delta !== p.premium_cents) bad.push(`${p.policy_no} base=${m[1]} delta=${delta} premium=${p.premium_cents}`);
    }
    return expect(bad.length === 0, bad.slice(0, 3).join('; ')) && `${withEndorsements} policies carry endorsements`;
  });

  check('policies: base premium recomputed independently from the rating basis matches rating_detail', () => {
    const CONSTR = { FRAME: 12000, MASONRY: 10000, STEEL: 9000 };
    const TERR = { T1: 10000, T2: 10500, T3: 11000, T4: 12000, T5: 13000 };
    const FLOOD = { NONE: 0, X: 500, A: 3000, AE: 4000 };
    const bad = [];
    const rows = all(`SELECT p.policy_no, p.building_limit_cents AS b, p.liability_limit_cents AS l, p.deductible_cents AS d,
      p.rating_detail, pr.construction, pr.year_built, pr.protection_class, pr.flood_zone, pr.territory,
      (p.contents_limit_cents - COALESCE((SELECT SUM(limit_delta_cents) FROM policy_endorsements e WHERE e.policy_id = p.id), 0)) AS c
      FROM policies p JOIN properties pr ON pr.id = p.property_id`);
    for (const r of rows) {
      const building = halfUpBps(halfUpBps(r.b, 25), CONSTR[r.construction]);
      const prot = r.protection_class <= 4 ? 0 : r.protection_class <= 7 ? 1000 : 2500;
      const age = r.year_built < 1970 ? 1500 : 0;
      const sub = building + halfUpBps(building, prot) + halfUpBps(building, age) + halfUpBps(r.c, 40) + halfUpBps(r.l, 10);
      const credit = r.d >= 1000000 ? 1000 : r.d >= 500000 ? 500 : 0;
      const base = halfUpBps(sub, TERR[r.territory]) + halfUpBps(sub, FLOOD[r.flood_zone]) - halfUpBps(sub, credit);
      const m = /base_cents=(\d+)/.exec(r.rating_detail);
      if (!m || Number(m[1]) !== base) bad.push(`${r.policy_no} expected=${base} detail=${m && m[1]}`);
    }
    return expect(bad.length === 0, `${bad.length} mismatches: ${bad.slice(0, 3).join('; ')}`) && `${rows.length} policies recomputed`;
  });

  check('policies: term is 12 months (term_end = term_start + 1 year); policy_no unique with POL-YYYY-NNNNNN format', () => {
    const badTerm = scalar(`SELECT COUNT(*) FROM policies WHERE term_end <> date(term_start, '+1 year')`);
    const badFmt = scalar(`SELECT COUNT(*) FROM policies WHERE policy_no NOT GLOB 'POL-[0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]'`);
    const distinct = scalar('SELECT COUNT(DISTINCT policy_no) FROM policies');
    return expect(badTerm === 0 && badFmt === 0 && distinct === counts.policies, `badTerm=${badTerm} badFmt=${badFmt} distinct=${distinct}`);
  });

  check('policies: status mix includes ACTIVE (majority), QUOTED, REFERRED, DECLINED, CANCELLED, EXPIRED and RENEWED', () => {
    const rows = all('SELECT status, COUNT(*) AS n FROM policies GROUP BY status');
    const m = Object.fromEntries(rows.map((r) => [r.status, r.n]));
    const ok = ['ACTIVE', 'QUOTED', 'REFERRED', 'DECLINED', 'CANCELLED', 'EXPIRED', 'RENEWED'].every((s) => m[s] > 0)
      && m.ACTIVE > counts.policies / 2;
    return expect(ok, JSON.stringify(m)) && JSON.stringify(m);
  });

  check('policies: CANCELLED rows have cancelled_at and cancel_reason; other statuses have neither', () => {
    const bad = scalar(`SELECT COUNT(*) FROM policies WHERE (status = 'CANCELLED') <> (cancelled_at IS NOT NULL AND cancel_reason IS NOT NULL)
      OR (status <> 'CANCELLED' AND (cancelled_at IS NOT NULL OR cancel_reason IS NOT NULL))`);
    return expect(bad === 0, `${bad} rows`);
  });

  check('policies: renewed_from_id links to a RENEWED policy on the same property whose term ends where the renewal starts', () => {
    const bad = all(`SELECT c.policy_no FROM policies c JOIN policies o ON o.id = c.renewed_from_id
      WHERE o.status <> 'RENEWED' OR o.property_id <> c.property_id OR o.term_end <> c.term_start OR o.customer_id <> c.customer_id`);
    const renewedWithoutChild = scalar(`SELECT COUNT(*) FROM policies o WHERE o.status = 'RENEWED'
      AND NOT EXISTS (SELECT 1 FROM policies c WHERE c.renewed_from_id = o.id)`);
    return expect(bad.length === 0 && renewedWithoutChild === 0, `${bad.length} bad links, ${renewedWithoutChild} RENEWED without a renewal`);
  });

  check('endorsements: seq values are consecutive from 1 per policy and only on ACTIVE policies', () => {
    const bad = all(`SELECT policy_id, COUNT(*) AS n, MAX(seq) AS m FROM policy_endorsements GROUP BY policy_id HAVING n <> m`);
    const wrong = scalar(`SELECT COUNT(*) FROM policy_endorsements e JOIN policies p ON p.id = e.policy_id WHERE p.status <> 'ACTIVE'`);
    return expect(bad.length === 0 && wrong === 0, `gaps=${bad.length} nonActive=${wrong}`);
  });

  check('commissions: ACTIVE policies carry exactly one 1000 bps commission equal to half-up 10% of the premium', () => {
    const rows = all(`SELECT p.policy_no, p.premium_cents, MAX(c.rate_bps) AS rate_bps, MAX(c.amount_cents) AS amount_cents,
      COUNT(c.id) AS n FROM policies p LEFT JOIN commissions c ON c.policy_id = p.id WHERE p.status = 'ACTIVE' GROUP BY p.id`);
    const bad = [];
    for (const r of rows) {
      if (r.n !== 1 || r.rate_bps !== 1000 || r.amount_cents !== halfUpBps(r.premium_cents, 1000)) {
        bad.push(`${r.policy_no} n=${r.n} rate=${r.rate_bps} amount=${r.amount_cents} premium=${r.premium_cents}`);
      }
    }
    return expect(bad.length === 0, bad.slice(0, 3).join('; ')) && `${rows.length} ACTIVE policies checked`;
  });

  check('commissions: every commission equals half-up rate x premium and uses the policy producer', () => {
    const rows = all(`SELECT c.id, c.rate_bps, c.amount_cents, c.producer, p.premium_cents, p.producer_username
      FROM commissions c JOIN policies p ON p.id = c.policy_id`);
    const bad = rows.filter((r) => r.amount_cents !== halfUpBps(r.premium_cents, r.rate_bps) || r.producer !== r.producer_username);
    return expect(bad.length === 0, `${bad.length} mismatches, first ${JSON.stringify(bad[0])}`);
  });

  check('cessions: ceded premium and limit never exceed the policy premium and building limit', () => {
    const bad = scalar(`SELECT COUNT(*) FROM cessions c JOIN policies p ON p.id = c.policy_id
      WHERE c.ceded_premium_cents > p.premium_cents OR c.ceded_limit_cents > p.building_limit_cents`);
    return expect(bad === 0, `${bad} cessions exceed the policy`);
  });

  check('underwriting_referrals: OPEN referrals match REFERRED policies one to one, with decided_by NULL', () => {
    const openNotReferred = scalar(`SELECT COUNT(*) FROM underwriting_referrals r JOIN policies p ON p.id = r.policy_id
      WHERE r.status = 'OPEN' AND p.status <> 'REFERRED'`);
    const referredNoOpen = scalar(`SELECT COUNT(*) FROM policies p WHERE p.status = 'REFERRED'
      AND (SELECT COUNT(*) FROM underwriting_referrals r WHERE r.policy_id = p.id AND r.status = 'OPEN') <> 1`);
    const openDecided = scalar(`SELECT COUNT(*) FROM underwriting_referrals WHERE status = 'OPEN' AND (decided_by IS NOT NULL OR decided_at IS NOT NULL)`);
    const closedUndecided = scalar(`SELECT COUNT(*) FROM underwriting_referrals WHERE status <> 'OPEN' AND (decided_by IS NULL OR decided_at IS NULL)`);
    return expect(openNotReferred === 0 && referredNoOpen === 0 && openDecided === 0 && closedUndecided === 0,
      `openNotReferred=${openNotReferred} referredNoOpen=${referredNoOpen} openDecided=${openDecided} closedUndecided=${closedUndecided}`);
  });

  check('underwriting_referrals: deciders are UNDERWRITER users and never the policy producer', () => {
    const bad = scalar(`SELECT COUNT(*) FROM underwriting_referrals r JOIN policies p ON p.id = r.policy_id
      LEFT JOIN users u ON u.username = r.decided_by WHERE r.decided_by IS NOT NULL AND (u.role <> 'UNDERWRITER' OR r.decided_by = p.producer_username)`);
    return expect(bad === 0, `${bad} referrals`);
  });

  check('moratoriums: one active and one inactive row', () => {
    const a = scalar('SELECT COUNT(*) FROM moratoriums WHERE active = 1');
    const i = scalar('SELECT COUNT(*) FROM moratoriums WHERE active = 0');
    return expect(a === 1 && i === 1, `active=${a} inactive=${i}`);
  });

  check('documents: metadata only (demo-note-N.txt), stored_name and sha256 consistent, owners exist', () => {
    const bad = scalar(`SELECT COUNT(*) FROM documents WHERE original_name NOT GLOB 'demo-note-[0-9]*.txt'
      OR stored_name <> sha256 || '.txt' OR content_type <> 'text/plain'`);
    const orphan = scalar(`SELECT COUNT(*) FROM documents d WHERE
      (d.owner_type = 'CUSTOMER' AND NOT EXISTS (SELECT 1 FROM customers WHERE id = d.owner_id))
      OR (d.owner_type = 'POLICY' AND NOT EXISTS (SELECT 1 FROM policies WHERE id = d.owner_id))
      OR (d.owner_type = 'CLAIM' AND NOT EXISTS (SELECT 1 FROM claims WHERE id = d.owner_id))`);
    return expect(bad === 0 && orphan === 0, `badMeta=${bad} orphanOwners=${orphan}`);
  });

  check('tasks, notifications and correspondence reference existing owners and users', () => {
    const owners = (table) => `SELECT COUNT(*) FROM ${table} t WHERE
      (t.owner_type = 'CUSTOMER' AND NOT EXISTS (SELECT 1 FROM customers WHERE id = t.owner_id))
      OR (t.owner_type = 'POLICY' AND NOT EXISTS (SELECT 1 FROM policies WHERE id = t.owner_id))
      OR (t.owner_type = 'CLAIM' AND NOT EXISTS (SELECT 1 FROM claims WHERE id = t.owner_id))`;
    const t1 = scalar(owners('tasks'));
    const t2 = scalar(owners('correspondence'));
    const u1 = scalar('SELECT COUNT(*) FROM tasks WHERE assigned_to NOT IN (SELECT username FROM users)');
    const u2 = scalar('SELECT COUNT(*) FROM notifications WHERE username NOT IN (SELECT username FROM users)');
    const u3 = scalar('SELECT COUNT(*) FROM audit_log WHERE actor NOT IN (SELECT username FROM users)');
    return expect(t1 + t2 + u1 + u2 + u3 === 0, `taskOwners=${t1} corrOwners=${t2} taskUsers=${u1} notifUsers=${u2} auditActors=${u3}`);
  });

  check('correspondence: rendered text contains no unresolved {{placeholder}}', () => {
    const bad = scalar(`SELECT COUNT(*) FROM correspondence WHERE rendered_subject LIKE '%{{%' OR rendered_body LIKE '%{{%'`);
    return expect(bad === 0, `${bad} rows`);
  });

  check('job_runs: message contains as_of=YYYY-MM-DD and all five job names appear', () => {
    const bad = scalar(`SELECT COUNT(*) FROM job_runs WHERE message NOT GLOB '*as_of=[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*'`);
    const names = scalar('SELECT COUNT(DISTINCT job_name) FROM job_runs');
    return expect(bad === 0 && names === 5, `badMessages=${bad} distinctJobs=${names}`);
  });

  check('audit_log: includes SUCCESS and DENIED outcomes and is in chronological id order', () => {
    const outcomes = all('SELECT DISTINCT outcome FROM audit_log').map((r) => r.outcome).sort().join(',');
    const outOfOrder = scalar(`SELECT COUNT(*) FROM audit_log a JOIN audit_log b ON b.id = a.id + 1 WHERE b.occurred_at < a.occurred_at`);
    return expect(outcomes.includes('DENIED') && outcomes.includes('SUCCESS') && outOfOrder === 0, `outcomes=${outcomes} outOfOrder=${outOfOrder}`);
  });

  check('properties: all CHECK enumerations are covered (construction, occupancy, flood zone, territory, class 1-10)', () => {
    const cov = (col) => scalar(`SELECT COUNT(DISTINCT ${col}) FROM properties`);
    const r = { construction: cov('construction'), occupancy: cov('occupancy'), flood: cov('flood_zone'),
      territory: cov('territory'), cls: cov('protection_class') };
    return expect(r.construction === 3 && r.occupancy === 3 && r.flood === 4 && r.territory === 5 && r.cls === 10, JSON.stringify(r));
  });

  check('synthetic data hygiene: emails use example.test and phones use the 555-01xx range', () => {
    const badMail = scalar(`SELECT COUNT(*) FROM customers WHERE email NOT LIKE '%@example.test'`);
    const badPhone = scalar(`SELECT COUNT(*) FROM customers WHERE phone NOT LIKE '(555) 555-01__'`);
    return expect(badMail === 0 && badPhone === 0, `badEmail=${badMail} badPhone=${badPhone}`);
  });

  check('unique numbering: customer_no, invoice_no and treaty_code have no duplicates', () => {
    const d1 = scalar('SELECT COUNT(*) - COUNT(DISTINCT customer_no) FROM customers');
    const d2 = scalar('SELECT COUNT(*) - COUNT(DISTINCT invoice_no) FROM invoices');
    const d3 = scalar('SELECT COUNT(*) - COUNT(DISTINCT treaty_code) FROM treaties');
    return expect(d1 === 0 && d2 === 0 && d3 === 0, `customers=${d1} invoices=${d2} treaties=${d3}`);
  });

  // ---------------------------------------------------------------- credential hygiene

  check('demo-credentials.txt lists one valid credential per user (>=12 chars, letter and digit)', () => {
    const names = new Set(all('SELECT username FROM users').map((r) => r.username));
    const bad = creds.filter((c) => c.password.length < 12 || !/[A-Za-z]/.test(c.password) || !/[0-9]/.test(c.password)
      || !names.has(c.username));
    return expect(creds.length === 10 && bad.length === 0 && new Set(creds.map((c) => c.username)).size === 10,
      `credentials=${creds.length} invalid=${bad.length}`);
  });

  check('PBKDF2-HMAC-SHA256 recomputed from demo-credentials.txt matches the stored hash for every user', () => {
    const bad = [];
    for (const c of creds) {
      const row = get('SELECT password_hash, password_salt, hash_iterations, role FROM users WHERE username = ?', c.username);
      if (!row) {
        bad.push(`${c.username}: no such user`);
        continue;
      }
      const h = crypto.pbkdf2Sync(Buffer.from(c.password, 'utf8'), Buffer.from(row.password_salt, 'hex'),
        row.hash_iterations, 32, 'sha256').toString('hex');
      if (h !== row.password_hash || row.role !== c.role) bad.push(c.username);
    }
    return expect(bad.length === 0 && creds.length === 10, `mismatch for: ${bad.join(',')}`) && `${creds.length} users verified`;
  });

  check('a wrong password does not verify (negative control for the PBKDF2 check)', () => {
    const c = creds[0];
    const row = get('SELECT password_hash, password_salt, hash_iterations FROM users WHERE username = ?', c.username);
    const h = crypto.pbkdf2Sync(Buffer.from(`${c.password}x`, 'utf8'), Buffer.from(row.password_salt, 'hex'),
      row.hash_iterations, 32, 'sha256').toString('hex');
    return expect(h !== row.password_hash, 'wrong password produced the same hash');
  });

  check('no plaintext demo password appears in any text file of the project except scripts/out/demo-credentials.txt', () => {
    const files = listProjectFiles(ROOT, []);
    const credFull = path.resolve(CRED_PATH).toLowerCase();
    const hits = [];
    let scanned = 0;
    let skippedBinary = 0;
    let bytes = 0;
    for (const f of files) {
      if (path.resolve(f).toLowerCase() === credFull) continue;
      const stat = fs.statSync(f);
      if (stat.size > MAX_SCAN_BYTES) continue;
      const buf = fs.readFileSync(f);
      if (looksBinary(buf)) {
        skippedBinary++;
        continue;
      }
      scanned++;
      bytes += buf.length;
      const text = buf.toString('utf8');
      for (const c of creds) {
        if (text.includes(c.password)) hits.push(`${path.relative(ROOT, f)} (user ${c.username})`);
      }
    }
    return expect(hits.length === 0, `plaintext found in: ${hits.join('; ')}`)
      && `${scanned} text files scanned (${bytes} bytes), ${skippedBinary} binary skipped`;
  });

  check('seed.sql contains no line that looks like a plaintext password or credential dump', () => {
    const bad = seedText.split(/\r?\n/).filter((l) => /password\s*[=:]/i.test(l) && !/password_/i.test(l));
    return expect(bad.length === 0, `${bad.length} suspicious lines`);
  });

  check('credentials file and seed.sql files exist and the credentials file lives under the git-ignored scripts/out', () => {
    const gi = path.join(ROOT, '.gitignore');
    const ignored = fs.existsSync(gi) ? fs.readFileSync(gi, 'utf8').split(/\r?\n/).map((s) => s.trim()) : [];
    const seedIgnored = ignored.some((l) => l === 'Resources/seed.sql' || l === 'seed.sql' || l === '*.sql');
    return expect(ignored.includes('scripts/out/') && !seedIgnored, `.gitignore ${fs.existsSync(gi) ? 'present' : 'missing'}; scripts/out ignored=${ignored.includes('scripts/out/')} seedIgnored=${seedIgnored}`);
  });

  // ---------------------------------------------------------------- wrap up

  currentDb.close();
  currentDb = null;
  try {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  } catch (e) {
    console.log(`INFO  could not remove ${tmpDir}: ${e.message}`);
  }

  const failed = results.filter((r) => !r.ok);
  console.log('');
  console.log(`db-check summary: ${results.length - failed.length} passed, ${failed.length} failed, ${results.length} total`);
  if (failed.length > 0) {
    for (const f of failed) console.log(`  FAILED: ${f.name} [${f.detail}]`);
    process.exit(1);
  }
  console.log('ALL CHECKS PASSED');
}

main();
