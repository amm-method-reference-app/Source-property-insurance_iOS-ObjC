#!/usr/bin/env node
'use strict';
/*
 * scripts/generate-seed.js
 *
 * Writes Resources/seed.sql: SYNTHETIC demo data, applied AFTER Resources/schema.sql to an EMPTY database.
 * Plain-text demo passwords go ONLY to scripts/out/demo-credentials.txt (git-ignored). They are never
 * written to seed.sql and never printed.
 *
 * Usage:  node scripts/generate-seed.js [--force]
 *   Without --force the script refuses to overwrite an existing Resources/seed.sql or
 *   scripts/out/demo-credentials.txt.
 *
 * Determinism: business data comes from a fixed mulberry32 seed (AS_OF below is the snapshot date).
 * Salts and passwords come from crypto.randomBytes / crypto.randomInt, so the hashes differ on every run.
 *
 * Rating basis (docs/CONTRACT_DECISIONS.md, "Rating basis"). All values are integer cents; every step is
 * PIMoneyApplyBps-style half-up: bps(c, b) = floor((c * b + 5000) / 10000).
 *   b1       = bps(building_limit, 25)
 *   building = bps(b1, construction_bps)                      FRAME 12000, MASONRY 10000, STEEL 9000
 *   prot     = bps(building, protection_bps)                  classes 1-4: 0, 5-7: 1000, 8-10: 2500
 *   age      = bps(building, 1500) when year_built < 1970
 *   contents = bps(contents_limit, 40)
 *   liab     = bps(liability_limit, 10)
 *   subtotal = building + prot + age + contents + liab
 *   base     = bps(subtotal, territory_bps) + bps(subtotal, flood_bps) - bps(subtotal, deductible_credit_bps)
 * base is written as base_cents= in rating_detail. premium_cents = base + sum(endorsement premium deltas).
 */

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');

const ROOT = path.resolve(__dirname, '..');
const SEED_PATH = path.join(ROOT, 'Resources', 'seed.sql');
const OUT_DIR = path.join(__dirname, 'out');
const CRED_PATH = path.join(OUT_DIR, 'demo-credentials.txt');

const AS_OF = '2026-12-21';            // snapshot date used for all "today" logic in the demo data
const RNG_SEED = 20261221;             // fixed seed for all business data
const PBKDF2_ITERATIONS = 20000;
const PBKDF2_KEY_BYTES = 32;
const SALT_BYTES = 16;
const PASSWORD_LENGTH = 16;
const BATCH_ROWS = 50;                 // rows per multi-row INSERT
const DAY_MS = 86400000;
const MAX_UW_BUILDING_CENTS = 1000000000;
const HIGH_VALUE_PAYMENT_CENTS = 500000;
const BOUND_STATUSES = ['ACTIVE', 'EXPIRED', 'RENEWED', 'CANCELLED'];

const CONSTRUCTION_BPS = { FRAME: 12000, MASONRY: 10000, STEEL: 9000 };
const TERRITORY_BPS = { T1: 10000, T2: 10500, T3: 11000, T4: 12000, T5: 13000 };
const FLOOD_BPS = { NONE: 0, X: 500, A: 3000, AE: 4000 };

// Mirrors correspondence_templates in Resources/schema.sql (same placeholders).
const TEMPLATES = {
  QUOTE_LETTER: {
    subject: 'Your quotation {{policy_no}}',
    body: 'Dear {{customer_name}}, your quotation {{policy_no}} premium is {{premium}}.',
  },
  CLAIM_ACK: {
    subject: 'Claim {{claim_no}} received',
    body: 'Dear {{customer_name}}, we received claim {{claim_no}} and an adjuster will contact you.',
  },
  INVOICE_REMINDER: {
    subject: 'Payment reminder {{invoice_no}}',
    body: 'Dear {{customer_name}}, invoice {{invoice_no}} of {{amount}} is overdue.',
  },
};

// Fictional name and address material only (no real people, places or postal codes intended).
const FIRST_NAMES = ['Alder', 'Brooke', 'Carmen', 'Dylan', 'Elena', 'Farid', 'Grace', 'Hugo', 'Ines', 'Jonah',
  'Kiera', 'Leon', 'Maya', 'Noel', 'Oona', 'Piotr', 'Quinn', 'Rosa', 'Soren', 'Tamsin', 'Umar', 'Vera', 'Wes',
  'Yusuf', 'Zara', 'Siobhan', 'Tobias', 'Ingrid', 'Ravi'];
const LAST_NAMES = ['Ashford', 'Brook', 'Calder', 'Dunmore', 'Eastley', 'Fenwick', 'Garrow', 'Holloway', 'Iverson',
  "O'Neal", 'Pryce', 'Quill', 'Rowan', 'Strand', 'Thorne', 'Vance', 'Wexley', 'Yardley', 'Marrow', 'Kestrel'];
const STREETS = ['Alder Way', 'Birch Lane', 'Cedar Court', 'Dune Road', 'Elm Terrace', 'Fern Street',
  'Gull Avenue', 'Hollow Drive', 'Iris Close', 'Juniper Row'];
const CITIES = ['Northvale', 'Eastmere', 'Southridge', 'Westbrook', 'Lakeford', 'Redmarsh'];
const REGIONS = ['NV', 'EM', 'SR', 'WB', 'LF', 'RM'];
const PRODUCERS = ['agent1', 'agent2'];
const CONSTRUCTIONS = ['FRAME', 'MASONRY', 'STEEL'];
const OCCUPANCIES = ['OWNER_OCCUPIED', 'TENANT', 'SEASONAL'];
const FLOOD_ZONES = ['NONE', 'X', 'A', 'AE'];
const TERRITORIES = ['T1', 'T2', 'T3', 'T4', 'T5'];
const LIABILITY_LIMITS = [30000000, 50000000, 100000000, 300000000];
const DEDUCTIBLES = [50000, 100000, 250000, 500000, 1000000];
const CAUSES = ['FIRE', 'WATER', 'WIND', 'THEFT', 'LIABILITY', 'HAIL'];
const CAUSE_TEXT = {
  FIRE: 'Fire damage to kitchen and adjacent room',
  WATER: 'Water damage from a burst supply line',
  WIND: 'Wind damage to roof covering',
  THEFT: 'Theft of property from detached garage',
  LIABILITY: 'Third-party injury on the premises',
  HAIL: 'Hail damage to siding and windows',
  FLOOD: 'Surface water damage to basement',
};
const PAYEES = ['Example Roofing LLC (synthetic)', 'Example Restoration Co (synthetic)',
  'Example Electrical Ltd (synthetic)', 'Insured (synthetic payee)'];
const CANCEL_REASONS = ['Insured request: property sold', 'Non-payment after notice', 'Duplicate policy consolidated'];
const ENDORSEMENT_TEXT = ['Contents inventory update', 'Added water backup endorsement', 'Adjusted contents schedule',
  'Added equipment floater', 'Removed detached structure from schedule'];
const METHODS = ['CASH', 'CHECK', 'CARD', 'BANK'];
const USERS = [
  ['admin1', 'ADMIN', 'Demo Administrator'],
  ['uw1', 'UNDERWRITER', 'Demo Underwriter 1'],
  ['uw2', 'UNDERWRITER', 'Demo Underwriter 2'],
  ['adj1', 'ADJUSTER', 'Demo Adjuster 1'],
  ['adj2', 'ADJUSTER', 'Demo Adjuster 2'],
  ['bill1', 'BILLING', 'Demo Billing Clerk'],
  ['sup1', 'SUPERVISOR', 'Demo Supervisor'],
  ['aud1', 'AUDITOR', 'Demo Auditor'],
  ['agent1', 'AGENT', 'Demo Producer 1'],
  ['agent2', 'AGENT', 'Demo Producer 2'],
];
// Emission order satisfies every foreign key (parents before children).
const TABLE_ORDER = ['app_config', 'users', 'customers', 'properties', 'policies', 'policy_endorsements',
  'underwriting_referrals', 'moratoriums', 'claims', 'claim_activities', 'claim_reserve_history',
  'claim_payments', 'claim_recoveries', 'claim_fraud_flags', 'invoices', 'payments', 'refunds',
  'payment_plans', 'commissions', 'treaties', 'cessions', 'documents', 'tasks', 'notifications',
  'correspondence', 'audit_log', 'job_runs'];

// ---------------------------------------------------------------- PRNG and small helpers

function mulberry32(seed) {
  let a = seed >>> 0;
  return function next() {
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function makeRng(seed) {
  const next = mulberry32(seed);
  return {
    next,
    int(lo, hi) {
      return lo + Math.floor(next() * (hi - lo + 1));
    },
    pick(arr) {
      return arr[Math.floor(next() * arr.length)];
    },
    chance(p) {
      return next() < p;
    },
    shuffle(arr) {
      for (let i = arr.length - 1; i > 0; i--) {
        const j = Math.floor(next() * (i + 1));
        [arr[i], arr[j]] = [arr[j], arr[i]];
      }
      return arr;
    },
  };
}

function must(cond, message) {
  if (!cond) throw new Error(`internal consistency check failed: ${message}`);
}

function pad(n, width) {
  return String(n).padStart(width, '0');
}

function slug(s) {
  return s.toLowerCase().replace(/[^a-z]/g, '');
}

// SQL literal: NULL, integer, or single-quoted text with embedded quotes doubled.
function lit(v) {
  if (v === null || v === undefined) return 'NULL';
  if (typeof v === 'number') {
    if (!Number.isSafeInteger(v)) throw new Error(`non-integer value in seed: ${v}`);
    return String(v);
  }
  if (typeof v === 'boolean') return v ? '1' : '0';
  return `'${String(v).replace(/'/g, "''")}'`;
}

function fmtMoney(cents) {
  const dollars = String(Math.floor(cents / 100)).replace(/\B(?=(\d{3})+(?!\d))/g, ',');
  return `$${dollars}.${pad(cents % 100, 2)}`;
}

// ---------------------------------------------------------------- dates (UTC, 'YYYY-MM-DD')

const toMs = (s) => {
  const [y, m, d] = s.split('-').map(Number);
  return Date.UTC(y, m - 1, d);
};
const ymd = (ms) => new Date(ms).toISOString().slice(0, 10);
const addDays = (s, n) => ymd(toMs(s) + n * DAY_MS);
const daysBetween = (a, b) => Math.round((toMs(a) - toMs(b)) / DAY_MS); // a minus b
const minDate = (a, b) => (a < b ? a : b);
const maxDate = (a, b) => (a > b ? a : b);
const stamp = (date, h, m) => `${date}T${pad(h, 2)}:${pad(m, 2)}:00Z`;

function addMonths(s, n) {
  const [y, m, d] = s.split('-').map(Number);
  const t = y * 12 + (m - 1) + n;
  const ny = Math.floor(t / 12);
  const nm = (t % 12) + 1;
  const last = new Date(Date.UTC(ny, nm, 0)).getUTCDate();
  return `${ny}-${pad(nm, 2)}-${pad(Math.min(d, last), 2)}`;
}

function randDate(rng, lo, hi) {
  const span = daysBetween(hi, lo);
  must(span >= 0, `randDate range ${lo}..${hi}`);
  return addDays(lo, rng.int(0, span));
}

// ---------------------------------------------------------------- money and rating

function applyBps(cents, bps) {
  const v = Math.floor((cents * bps + 5000) / 10000);
  must(Number.isSafeInteger(v) && v >= 0, `applyBps(${cents}, ${bps})`);
  return v;
}

// Pro rata refund for unexpired days, half-up: floor(premium * remaining / total + 1/2).
function proRataRefund(premium, remainingDays, totalDays) {
  return Math.floor((premium * remainingDays * 2 + totalDays) / (2 * totalDays));
}

function protectionBps(cls) {
  if (cls <= 4) return 0;
  if (cls <= 7) return 1000;
  return 2500;
}

function deductibleCreditBps(deductible) {
  if (deductible >= 1000000) return 1000;
  if (deductible >= 500000) return 500;
  return 0;
}

function referralReasons(prop, buildingCents) {
  const reasons = [];
  if (buildingCents > MAX_UW_BUILDING_CENTS) reasons.push('building limit above underwriting authority');
  if (prop.flood_zone === 'A' || prop.flood_zone === 'AE') reasons.push(`flood zone ${prop.flood_zone}`);
  if (prop.protection_class >= 8) reasons.push(`protection class ${prop.protection_class}`);
  if (prop.year_built < 1950) reasons.push(`year built ${prop.year_built}`);
  return reasons;
}

function rate(prop, limits) {
  const constrBps = CONSTRUCTION_BPS[prop.construction];
  const building = applyBps(applyBps(limits.building, 25), constrBps);
  const protBps = protectionBps(prop.protection_class);
  const ageBps = prop.year_built < 1970 ? 1500 : 0;
  const protCents = applyBps(building, protBps);
  const ageCents = applyBps(building, ageBps);
  const contents = applyBps(limits.contents, 40);
  const liability = applyBps(limits.liability, 10);
  const subtotal = building + protCents + ageCents + contents + liability;
  const terrBps = TERRITORY_BPS[prop.territory];
  const floodBps = FLOOD_BPS[prop.flood_zone];
  const creditBps = deductibleCreditBps(limits.deductible);
  const premium = applyBps(subtotal, terrBps) + applyBps(subtotal, floodBps) - applyBps(subtotal, creditBps);
  must(premium >= 0, 'base premium negative');
  const detail = [
    `construction=${prop.construction}:${constrBps}`,
    `building_cents=${building}`,
    `protection_bps=${protBps}`,
    `age_bps=${ageBps}`,
    `contents_cents=${contents}`,
    `liability_cents=${liability}`,
    `subtotal_cents=${subtotal}`,
    `territory=${prop.territory}:${terrBps}`,
    `flood=${prop.flood_zone}:${floodBps}`,
    `deductible_credit_bps=${creditBps}`,
    `base_cents=${premium}`,
  ].join('; ');
  return { premium, detail };
}

// ---------------------------------------------------------------- table collector

class Table {
  constructor(name, cols, hasId = true) {
    this.name = name;
    this.cols = cols;
    this.hasId = hasId;
    this.rows = [];
    this.nextId = 1;
  }

  peekId() {
    return this.nextId;
  }

  // Returns the stored row (with id). Keys starting with "_" are internal and never emitted.
  add(values) {
    for (const key of Object.keys(values)) {
      if (!this.cols.includes(key) && !key.startsWith('_')) {
        throw new Error(`${this.name}: unknown column "${key}"`);
      }
    }
    for (const c of this.cols) {
      if (values[c] === undefined) throw new Error(`${this.name}: missing column "${c}"`);
    }
    const row = { ...values };
    if (this.hasId) row.id = this.nextId++;
    this.rows.push(row);
    return row;
  }

  toSql() {
    if (this.rows.length === 0) return '';
    const cols = this.hasId ? ['id', ...this.cols] : this.cols;
    const out = [];
    for (let i = 0; i < this.rows.length; i += BATCH_ROWS) {
      const chunk = this.rows
        .slice(i, i + BATCH_ROWS)
        .map((r) => `  (${cols.map((c) => lit(r[c])).join(', ')})`);
      out.push(`INSERT INTO ${this.name} (${cols.join(', ')}) VALUES\n${chunk.join(',\n')};`);
    }
    return out.join('\n');
  }
}

function newTables() {
  const t = {
    app_config: new Table('app_config', ['config_key', 'config_value', 'updated_at'], false),
    users: new Table('users', ['username', 'display_name', 'role', 'password_hash', 'password_salt',
      'hash_iterations', 'active', 'must_change_password', 'failed_attempts', 'locked_until', 'created_at']),
    customers: new Table('customers', ['customer_no', 'full_name', 'date_of_birth', 'email', 'phone',
      'address_line', 'city', 'region', 'postal_code', 'status', 'created_by', 'created_at', 'updated_at']),
    properties: new Table('properties', ['customer_id', 'address_line', 'city', 'region', 'postal_code',
      'construction', 'year_built', 'protection_class', 'occupancy', 'replacement_cost_cents', 'flood_zone',
      'territory', 'created_at']),
    policies: new Table('policies', ['policy_no', 'customer_id', 'property_id', 'status', 'term_start',
      'term_end', 'building_limit_cents', 'contents_limit_cents', 'liability_limit_cents', 'deductible_cents',
      'premium_cents', 'rating_detail', 'referral_reason', 'cancelled_at', 'cancel_reason', 'renewed_from_id',
      'producer_username', 'created_by', 'created_at', 'updated_at', 'version']),
    policy_endorsements: new Table('policy_endorsements', ['policy_id', 'seq', 'description',
      'premium_delta_cents', 'limit_delta_cents', 'created_by', 'created_at']),
    underwriting_referrals: new Table('underwriting_referrals', ['policy_id', 'reason', 'status', 'decided_by',
      'decided_at', 'decision_note', 'created_at']),
    moratoriums: new Table('moratoriums', ['territory', 'start_date', 'end_date', 'reason', 'active']),
    claims: new Table('claims', ['claim_no', 'policy_id', 'customer_id', 'loss_date', 'reported_date',
      'cause_code', 'description', 'status', 'assigned_to', 'reserve_cents', 'paid_cents', 'recovery_cents',
      'fraud_score', 'subrogation_status', 'created_by', 'created_at', 'updated_at', 'closed_at', 'version']),
    claim_activities: new Table('claim_activities', ['claim_id', 'activity_type', 'note', 'actor', 'created_at']),
    claim_reserve_history: new Table('claim_reserve_history', ['claim_id', 'amount_cents', 'reason', 'actor',
      'created_at']),
    claim_payments: new Table('claim_payments', ['claim_id', 'payee', 'amount_cents', 'status', 'requested_by',
      'approved_by', 'created_at', 'decided_at', 'paid_at']),
    claim_recoveries: new Table('claim_recoveries', ['claim_id', 'amount_cents', 'source', 'received_at',
      'created_by']),
    claim_fraud_flags: new Table('claim_fraud_flags', ['claim_id', 'rule_code', 'detail', 'created_at']),
    invoices: new Table('invoices', ['invoice_no', 'policy_id', 'amount_cents', 'paid_cents', 'due_date', 'status',
      'created_at']),
    payments: new Table('payments', ['invoice_id', 'amount_cents', 'method', 'reference', 'received_at', 'actor']),
    refunds: new Table('refunds', ['policy_id', 'amount_cents', 'reason', 'status', 'requested_by', 'approved_by',
      'created_at', 'decided_at']),
    payment_plans: new Table('payment_plans', ['policy_id', 'installments', 'installment_cents', 'start_date',
      'status', 'created_at']),
    commissions: new Table('commissions', ['policy_id', 'producer', 'rate_bps', 'amount_cents', 'status',
      'created_at']),
    treaties: new Table('treaties', ['treaty_code', 'reinsurer', 'share_bps', 'retention_cents', 'effective_year',
      'active']),
    cessions: new Table('cessions', ['policy_id', 'treaty_id', 'ceded_premium_cents', 'ceded_limit_cents',
      'created_at']),
    documents: new Table('documents', ['owner_type', 'owner_id', 'original_name', 'stored_name', 'content_type',
      'size_bytes', 'sha256', 'created_by', 'created_at']),
    tasks: new Table('tasks', ['title', 'assigned_to', 'due_date', 'status', 'owner_type', 'owner_id', 'created_by',
      'created_at']),
    notifications: new Table('notifications', ['username', 'message', 'read_flag', 'created_at']),
    correspondence: new Table('correspondence', ['template_code', 'owner_type', 'owner_id', 'rendered_subject',
      'rendered_body', 'created_by', 'created_at']),
    audit_log: new Table('audit_log', ['occurred_at', 'actor', 'action', 'entity_type', 'entity_id', 'outcome',
      'detail']),
    job_runs: new Table('job_runs', ['job_name', 'started_at', 'finished_at', 'status', 'processed_count', 'message',
      'triggered_by']),
  };
  return t;
}

// ---------------------------------------------------------------- credentials

function randomPassword() {
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
  for (;;) {
    let pw = '';
    for (let i = 0; i < PASSWORD_LENGTH; i++) pw += alphabet[crypto.randomInt(alphabet.length)];
    if (/[A-Za-z]/.test(pw) && /[0-9]/.test(pw)) return pw;
  }
}

// PBKDF2-HMAC-SHA256; the salt is the 16 raw bytes decoded from the stored hex string.
function hashPassword(password, saltHex) {
  return crypto
    .pbkdf2Sync(Buffer.from(password, 'utf8'), Buffer.from(saltHex, 'hex'), PBKDF2_ITERATIONS, PBKDF2_KEY_BYTES,
      'sha256')
    .toString('hex');
}

// ---------------------------------------------------------------- world builders

function buildUsers(S) {
  for (const [username, role, displayName] of USERS) {
    const password = randomPassword();
    const saltHex = crypto.randomBytes(SALT_BYTES).toString('hex');
    S.T.users.add({
      username,
      display_name: displayName,
      role,
      password_hash: hashPassword(password, saltHex),
      password_salt: saltHex,
      hash_iterations: PBKDF2_ITERATIONS,
      active: 1,
      must_change_password: 0,
      failed_attempts: 0,
      locked_until: null,
      created_at: stamp('2026-01-05', 8, 0),
    });
    S.credentials.push({ username, role, password });
  }
}

function randomAddress(rng) {
  return {
    address_line: `${rng.int(10, 9999)} ${rng.pick(STREETS)}`,
    city: rng.pick(CITIES),
    region: rng.pick(REGIONS),
    postal_code: pad(rng.int(0, 99999), 5),
  };
}

function buildCustomers(S) {
  const { rng, T } = S;
  for (let i = 1; i <= 100; i++) {
    const first = rng.pick(FIRST_NAMES);
    const last = rng.pick(LAST_NAMES);
    const created = randDate(rng, '2024-01-01', '2026-06-30');
    const row = T.customers.add({
      customer_no: `CUST-${pad(i, 6)}`,
      full_name: `${first} ${last}`,
      date_of_birth: randDate(rng, '1945-01-01', '2000-12-28'),
      email: `${slug(first)}.${slug(last)}${i}@example.test`,
      phone: `(555) 555-01${pad(i - 1, 2)}`,
      ...randomAddress(rng),
      status: i >= 99 ? 'INACTIVE' : 'ACTIVE',
      created_by: rng.pick(PRODUCERS),
      created_at: stamp(created, 9, rng.int(0, 59)),
      updated_at: stamp(AS_OF, 12, 0),
    });
    S.customers.push({ id: row.id, name: `${first} ${last}` });
  }
}

function buildProperties(S) {
  const { rng, T } = S;
  for (let i = 0; i < 130; i++) {
    const big = i >= 128; // two properties whose building limits exceed underwriting authority
    const owner = S.customers[i < 100 ? i : i - 100]; // customers 1-30 own two properties
    const row = T.properties.add({
      customer_id: owner.id,
      ...randomAddress(rng),
      construction: CONSTRUCTIONS[i % 3],
      year_built: i === 0 ? 1800 : rng.int(1880, 2020),
      protection_class: (i % 10) + 1,
      occupancy: OCCUPANCIES[i % 3],
      replacement_cost_cents: big ? 1200000000 + rng.int(0, 50000000) : rng.int(15000000, 80000000),
      flood_zone: FLOOD_ZONES[i % 4],
      territory: TERRITORIES[i % 5],
      created_at: stamp(randDate(rng, '2024-01-01', '2026-06-30'), 8, 30),
    });
    S.props.push(row);
  }
}

function isReferralCandidate(prop) {
  return referralReasons(prop, prop.replacement_cost_cents).length > 0;
}

// Inserts one policy row. Internal fields (_base, _reasons, _prop, _limits) are kept for later steps.
function insertPolicy(S, f) {
  const T = S.T.policies;
  const rated = rate(f.prop, f.limits);
  const reasons = referralReasons(f.prop, f.limits.building);
  const policyNo = `POL-${f.termStart.slice(0, 4)}-${pad(T.peekId(), 6)}`;
  const row = T.add({
    policy_no: policyNo,
    customer_id: f.prop.customer_id,
    property_id: f.prop.id,
    status: f.status,
    term_start: f.termStart,
    term_end: addMonths(f.termStart, 12),
    building_limit_cents: f.limits.building,
    contents_limit_cents: f.limits.contents,
    liability_limit_cents: f.limits.liability,
    deductible_cents: f.limits.deductible,
    premium_cents: rated.premium,
    rating_detail: rated.detail,
    referral_reason: reasons.length ? reasons.join('; ') : null,
    cancelled_at: f.cancelledAt || null,
    cancel_reason: f.cancelReason || null,
    renewed_from_id: f.renewedFrom || null,
    producer_username: f.producer,
    created_by: f.producer,
    created_at: f.createdAt,
    updated_at: f.updatedAt,
    version: 1,
  });
  row._base = rated.premium;
  row._reasons = reasons;
  row._prop = f.prop;
  row._limits = f.limits;
  S.policies.push(row);
  return row;
}

function buildPolicies(S) {
  const { rng } = S;
  const plan = [];
  const addPlan = (status, n) => {
    for (let k = 0; k < n; k++) plan.push(status);
  };
  addPlan('RENEWED', 6);
  addPlan('EXPIRED', 8);
  addPlan('CANCELLED', 7);
  addPlan('DECLINED', 5);
  addPlan('REFERRED', 8);
  addPlan('QUOTED', 10);
  addPlan('ACTIVE', 100);
  rng.shuffle(plan);
  const firstActive = plan.indexOf('ACTIVE');
  const refProps = S.props.filter(isReferralCandidate);
  must(refProps.length >= 8, 'enough referral-candidate properties');
  let refCursor = 0;

  plan.forEach((status, k) => {
    const prop = status === 'REFERRED' ? refProps[refCursor++ % refProps.length] : S.props[k % S.props.length];
    let termStart;
    if (status === 'ACTIVE') {
      // Originals start in 2026-02-20..2026-12-20 so no term ends inside the 60-day renewal window.
      termStart = k === firstActive ? '2026-03-01' : randDate(rng, '2026-02-20', '2026-12-20');
    } else if (status === 'RENEWED') {
      termStart = randDate(rng, '2025-03-01', '2025-12-20');
    } else if (status === 'EXPIRED') {
      termStart = randDate(rng, '2024-01-01', '2025-06-30');
    } else if (status === 'CANCELLED') {
      termStart = randDate(rng, '2026-01-01', '2026-06-30');
    } else {
      termStart = randDate(rng, '2027-01-01', '2027-06-30'); // QUOTED, REFERRED, DECLINED: future terms
    }
    const big = prop.replacement_cost_cents >= 1000000000;
    const building = applyBps(prop.replacement_cost_cents, big ? rng.int(9000, 10000) : rng.int(8000, 10000));
    const limits = {
      building,
      contents: applyBps(building, rng.int(2000, 5000)),
      liability: rng.pick(LIABILITY_LIMITS),
      deductible: rng.pick(DEDUCTIBLES),
    };
    const producer = rng.pick(PRODUCERS);
    let createdAt;
    if (status === 'QUOTED' || status === 'REFERRED' || status === 'DECLINED') {
      createdAt = stamp(addDays(AS_OF, -rng.int(1, 60)), 10, 15);
    } else {
      createdAt = stamp(addDays(termStart, -20), 9, 30);
    }
    let cancelledAt = null;
    let cancelReason = null;
    let updatedAt = createdAt;
    if (status === 'CANCELLED') {
      cancelledAt = stamp(addDays(termStart, rng.int(30, 90)), 14, 0);
      cancelReason = rng.pick(CANCEL_REASONS);
      updatedAt = cancelledAt;
    }
    const row = insertPolicy(S, {
      status, prop, termStart, limits, producer, createdAt, updatedAt, cancelledAt, cancelReason,
    });
    if (status === 'RENEWED') S.renewedOriginals.push(row);
  });

  // Renewal children: ACTIVE, linked through renewed_from_id, same property and limits (appended last).
  for (const orig of S.renewedOriginals) {
    const start = orig.term_end;
    insertPolicy(S, {
      status: 'ACTIVE',
      prop: orig._prop,
      termStart: start,
      limits: orig._limits,
      producer: orig.producer_username,
      renewedFrom: orig.id,
      createdAt: stamp(addDays(start, -30), 10, 0),
      updatedAt: stamp(addDays(start, -30), 10, 0),
    });
  }
  must(S.policies.length === 150, `expected 150 policies, got ${S.policies.length}`);
}

function buildEndorsements(S) {
  const { rng, T } = S;
  const candidates = S.policies.filter((p) => p.status === 'ACTIVE' && p.renewed_from_id === null);
  const chosen = rng.shuffle(candidates.slice()).slice(0, 30);
  for (const p of chosen) {
    const n = rng.int(1, 2);
    const baseContents = p._limits.contents;
    let prem = p._base;
    let cont = baseContents;
    let lastAt = p.created_at;
    for (let seq = 1; seq <= n; seq++) {
      let pd = rng.int(-Math.floor(p._base / 10), Math.floor(p._base / 5));
      if (prem + pd < 0) pd = 0;
      let ld = rng.int(-Math.floor(baseContents / 5), Math.floor(baseContents / 5));
      if (cont + ld < 0) ld = 0;
      const createdAt = stamp(minDate(addDays(p.term_start, rng.int(30, 120)), AS_OF), 11, 0);
      T.policy_endorsements.add({
        policy_id: p.id,
        seq,
        description: rng.pick(ENDORSEMENT_TEXT),
        premium_delta_cents: pd,
        limit_delta_cents: ld,
        created_by: p.producer_username,
        created_at: createdAt,
      });
      prem += pd;
      cont += ld;
      lastAt = createdAt;
    }
    p.premium_cents = prem;
    p.contents_limit_cents = cont;
    p.version = 1 + n;
    p.updated_at = lastAt;
  }
}

function buildReferrals(S) {
  const { T } = S;
  let uwTurn = 0;
  for (const p of S.policies) {
    if (p._reasons.length === 0) continue;
    const decider = ['uw1', 'uw2'][uwTurn++ % 2]; // never the producer
    const decidedDate = minDate(addDays(p.created_at.slice(0, 10), 3), AS_OF);
    if (p.status === 'REFERRED') {
      T.underwriting_referrals.add({
        policy_id: p.id,
        reason: p.referral_reason,
        status: 'OPEN',
        decided_by: null,
        decided_at: null,
        decision_note: null,
        created_at: p.created_at,
      });
    } else if (p.status === 'DECLINED') {
      T.underwriting_referrals.add({
        policy_id: p.id,
        reason: p.referral_reason,
        status: 'DECLINED',
        decided_by: decider,
        decided_at: stamp(decidedDate, 14, 0),
        decision_note: 'Declined: outside underwriting appetite for this risk',
        created_at: p.created_at,
      });
    } else {
      T.underwriting_referrals.add({
        policy_id: p.id,
        reason: p.referral_reason,
        status: 'APPROVED',
        decided_by: decider,
        decided_at: stamp(decidedDate, 14, 0),
        decision_note: 'Approved with standard conditions',
        created_at: p.created_at,
      });
    }
  }
  must(!S.policies.some((p) => p.status === 'REFERRED' && p._reasons.length === 0), 'referred needs reason');
}

function buildMoratoriums(S) {
  S.T.moratoriums.add({
    territory: 'T5', start_date: '2025-08-01', end_date: '2025-08-31',
    reason: 'Storm season moratorium (demo, lapsed)', active: 0,
  });
  S.T.moratoriums.add({
    territory: 'T4', start_date: '2026-12-01', end_date: '2027-01-31',
    reason: 'Wildfire-risk new business moratorium (demo, active)', active: 1,
  });
}

function referenceFor(method, n) {
  if (method === 'CASH') return `RCPT-${pad(n, 6)}`;
  if (method === 'CHECK') return `CHK-${pad(n, 6)}`;
  if (method === 'CARD') return `AUTH-${pad(n, 8)}`;
  return `ACH-${pad(n, 6)}`;
}

function buildBilling(S) {
  const { rng, T } = S;
  const bound = S.policies.filter((p) => BOUND_STATUSES.includes(p.status));
  let voidDone = false;
  for (const p of bound) {
    const amount = p.premium_cents;
    const due = addDays(p.term_start, 30);
    let kind = 'PAID';
    if (p.status === 'ACTIVE') {
      const r = rng.next();
      kind = r < 0.65 ? 'PAID' : r < 0.8 ? 'PARTIAL' : 'UNPAID';
    } else if (p.status === 'RENEWED' && !voidDone) {
      kind = 'VOID';
      voidDone = true;
    }
    const paid = kind === 'PAID' ? amount : kind === 'PARTIAL' ? applyBps(amount, 4000) : 0;
    let status;
    if (kind === 'VOID') status = 'VOID';
    else if (paid === amount) status = 'PAID';
    else if (paid > 0) status = due < AS_OF ? 'OVERDUE' : 'PARTIAL';
    else status = due < AS_OF ? 'OVERDUE' : 'OPEN';

    const inv = T.invoices.add({
      invoice_no: `INV-${pad(T.invoices.peekId(), 6)}`,
      policy_id: p.id,
      amount_cents: amount,
      paid_cents: paid,
      due_date: due,
      status,
      created_at: stamp(addDays(p.term_start, -5), 9, 0),
    });
    if (paid > 0) {
      const half = applyBps(amount, 5000);
      const split = paid === amount && amount >= 2 && rng.chance(0.4);
      const parts = split ? [half, amount - half] : [paid];
      parts.forEach((amt, j) => {
        const method = rng.pick(METHODS);
        T.payments.add({
          invoice_id: inv.id,
          amount_cents: amt,
          method,
          reference: referenceFor(method, T.payments.peekId()),
          received_at: stamp(minDate(addDays(due, rng.int(-3, 8)), AS_OF), 10 + j, rng.int(0, 59)),
          actor: 'bill1',
        });
      });
    }
    if (status === 'OVERDUE') S.overdue.push({ inv, policy: p });
  }

  // Installment plans: a few policies, one COMPLETED and one CANCELLED.
  const act = bound.filter((p) => p.status === 'ACTIVE' && p.renewed_from_id === null);
  const planSpecs = [
    [act[0], 4, 'ACTIVE'],
    [act[1], 6, 'ACTIVE'],
    [act[2], 12, 'ACTIVE'],
    [act[3], 2, 'ACTIVE'],
    [bound.find((p) => p.status === 'EXPIRED'), 4, 'COMPLETED'],
    [bound.find((p) => p.status === 'CANCELLED'), 6, 'CANCELLED'],
  ];
  for (const [p, n, st] of planSpecs) {
    T.payment_plans.add({
      policy_id: p.id,
      installments: n,
      installment_cents: Math.floor(p.premium_cents / n),
      start_date: p.term_start,
      status: st,
      created_at: p.created_at,
    });
  }

  for (const p of bound) {
    T.commissions.add({
      policy_id: p.id,
      producer: p.producer_username,
      rate_bps: 1000,
      amount_cents: applyBps(p.premium_cents, 1000),
      status: p.status === 'EXPIRED' || p.status === 'RENEWED' ? 'PAID' : 'ACCRUED',
      created_at: p.created_at,
    });
  }

  let refundIdx = 0;
  for (const p of bound.filter((x) => x.status === 'CANCELLED')) {
    const cancelDate = p.cancelled_at.slice(0, 10);
    const total = daysBetween(p.term_end, p.term_start);
    const remaining = daysBetween(p.term_end, cancelDate);
    const amount = proRataRefund(p.premium_cents, remaining, total);
    must(amount > 0 && amount <= p.premium_cents, 'pro rata refund range');
    const st = refundIdx < 3 ? 'PENDING_APPROVAL' : refundIdx < 5 ? 'APPROVED' : 'PAID';
    refundIdx++;
    T.refunds.add({
      policy_id: p.id,
      amount_cents: amount,
      reason: 'Pro rata refund on cancellation (unexpired days)',
      status: st,
      requested_by: 'uw1',
      approved_by: st === 'PENDING_APPROVAL' ? null : 'sup1',
      created_at: p.cancelled_at,
      decided_at: st === 'PENDING_APPROVAL' ? null : stamp(minDate(addDays(cancelDate, 3), AS_OF), 15, 0),
    });
  }
}

function buildReinsurance(S) {
  const { T } = S;
  const qs26 = T.treaties.add({ treaty_code: 'TRT-QS-2026', reinsurer: 'Example Re Alpha (synthetic)',
    share_bps: 3000, retention_cents: 0, effective_year: 2026, active: 1 });
  const xol26 = T.treaties.add({ treaty_code: 'TRT-XOL-2026', reinsurer: 'Example Re Beta (synthetic)',
    share_bps: 10000, retention_cents: 20000000, effective_year: 2026, active: 1 });
  const qs25 = T.treaties.add({ treaty_code: 'TRT-QS-2025', reinsurer: 'Example Re Alpha (synthetic)',
    share_bps: 2500, retention_cents: 0, effective_year: 2025, active: 0 });
  T.treaties.add({ treaty_code: 'TRT-XOL-2025', reinsurer: 'Example Re Gamma (synthetic)',
    share_bps: 10000, retention_cents: 15000000, effective_year: 2025, active: 0 });

  for (const p of S.policies) {
    if (p.status === 'ACTIVE') {
      T.cessions.add({
        policy_id: p.id, treaty_id: qs26.id,
        ceded_premium_cents: applyBps(p.premium_cents, 3000),
        ceded_limit_cents: applyBps(p.building_limit_cents, 3000),
        created_at: p.created_at,
      });
      if (p.building_limit_cents > xol26.retention_cents) {
        T.cessions.add({
          policy_id: p.id, treaty_id: xol26.id,
          ceded_premium_cents: applyBps(p.premium_cents, 800),
          ceded_limit_cents: p.building_limit_cents - xol26.retention_cents,
          created_at: p.created_at,
        });
      }
    } else if (p.status === 'EXPIRED') {
      T.cessions.add({
        policy_id: p.id, treaty_id: qs25.id,
        ceded_premium_cents: applyBps(p.premium_cents, 2500),
        ceded_limit_cents: applyBps(p.building_limit_cents, 2500),
        created_at: p.created_at,
      });
    }
  }
}

function claimNo(c) {
  return `CLM-${c.loss.slice(0, 4)}-${pad(c.id, 6)}`;
}

// Plans claims (dates, status, fraud rules, payments) in memory, then inserts all claim-related rows.
function buildClaims(S) {
  const { rng, T } = S;
  const freqPol = S.policies.find((p) => p.status === 'ACTIVE' && p.renewed_from_id === null);
  const expired = S.policies.filter((p) => p.status === 'EXPIRED');
  const eligible = S.policies.filter((p) => (p.status === 'ACTIVE' || p.status === 'EXPIRED')
    && addDays(p.term_start, 31) <= AS_OF);

  const specs = [];
  // Group A: four claims on one customer within 365 days (FREQUENCY rule, score 30, stays OPEN).
  const t0 = addDays(freqPol.term_start, 40);
  for (let j = 0; j < 4; j++) {
    const loss = addDays(t0, 45 * j);
    specs.push({ pol: freqPol, loss, reported: addDays(loss, rng.int(1, 10)), group: 'FREQ', status: 'OPEN' });
  }
  // Group B: loss 5 days into term and reported 40 days late (EARLY_LOSS + LATE_REPORT = 70, FRAUD_REVIEW).
  for (const p of expired.slice(0, 2)) {
    const loss = addDays(p.term_start, 5);
    specs.push({ pol: p, loss, reported: addDays(loss, 40), group: 'EARLY_LATE', status: 'FRAUD_REVIEW' });
  }
  // Group C: normal claims, loss inside the term and after the 30-day early-loss window.
  const planC = [];
  for (let k = 0; k < 34; k++) planC.push('OPEN');
  for (let k = 0; k < 9; k++) planC.push('SETTLED');
  for (let k = 0; k < 8; k++) planC.push('CLOSED');
  for (let k = 0; k < 3; k++) planC.push('DENIED');
  rng.shuffle(planC);
  for (const st of planC) {
    const p = rng.pick(eligible);
    const hi = minDate(addDays(p.term_end, -1), AS_OF);
    const loss = randDate(rng, addDays(p.term_start, 31), hi);
    specs.push({ pol: p, loss, reported: minDate(addDays(loss, rng.int(0, 20)), AS_OF), group: 'NORMAL', status: st });
  }
  must(specs.length === 60, `expected 60 claims, got ${specs.length}`);

  const claims = specs.map((s, i) => {
    const cause = s.status === 'DENIED' ? 'FLOOD' : rng.pick(CAUSES);
    return {
      ...s,
      id: i + 1,
      customer_id: s.pol.customer_id,
      assigned: i % 2 === 0 ? 'adj1' : 'adj2',
      cause,
      reserve0: rng.int(100000, 2000000),
      flags: [],
      score: 0,
    };
  });

  for (const c of claims) {
    must(c.loss >= c.pol.term_start && c.loss < c.pol.term_end, `claim ${c.id} loss inside term`);
    must(c.loss <= c.reported && c.reported <= AS_OF, `claim ${c.id} dates ordered`);
    const d1 = daysBetween(c.loss, c.pol.term_start);
    if (d1 <= 30) c.flags.push({ rule: 'EARLY_LOSS', points: 40, detail: `loss ${d1} days after term start` });
    const d2 = daysBetween(c.reported, c.loss);
    if (d2 > 30) c.flags.push({ rule: 'LATE_REPORT', points: 30, detail: `reported ${d2} days after loss` });
    const n = claims.filter((o) => o.customer_id === c.customer_id
      && Math.abs(daysBetween(o.loss, c.loss)) <= 365).length;
    if (n >= 3) c.flags.push({ rule: 'FREQUENCY', points: 30, detail: `${n} claims for this customer within 365 days` });
    c.score = c.flags.reduce((sum, f) => sum + f.points, 0);
    if (c.score >= 60) c.status = 'FRAUD_REVIEW';
  }

  // Payments and reserves (PENDING/PAID/REJECTED; approver differs from requester; high value needs ADMIN).
  for (const c of claims) {
    c.payments = [];
    const addPayment = (amount, status) => {
      const requester = c.assigned;
      const approver = status === 'PAID' ? (amount >= HIGH_VALUE_PAYMENT_CENTS ? 'admin1' : 'sup1') : null;
      const requestedAt = minDate(addDays(c.reported, 3), AS_OF);
      const decidedDate = minDate(addDays(c.reported, 10), AS_OF);
      c.payments.push({
        amount,
        status,
        requester: status === 'REJECTED' ? (requester === 'adj1' ? 'adj2' : 'adj1') : requester,
        approver,
        payee: rng.pick(PAYEES),
        createdAt: stamp(requestedAt, 9, 30),
        decidedAt: status === 'PENDING_APPROVAL' ? null : stamp(decidedDate, 14, 0),
        paidAt: status === 'PAID' ? stamp(decidedDate, 14, 5) : null,
      });
    };
    let reserveFinal = c.reserve0;
    if (c.status === 'OPEN' && c.group === 'NORMAL') {
      if (rng.chance(0.35)) {
        const amt = applyBps(c.reserve0, 2000);
        addPayment(amt, 'PAID');
        reserveFinal -= amt;
      }
      if (rng.chance(0.5)) {
        const amt = applyBps(c.reserve0, 2500);
        if (amt <= reserveFinal) addPayment(amt, 'PENDING_APPROVAL');
      }
      if (c.id === 5) addPayment(applyBps(c.reserve0, 1000), 'REJECTED');
    } else if (c.status === 'SETTLED') {
      addPayment(applyBps(c.reserve0, 7000), 'PAID');
      reserveFinal = 0;
    } else if (c.status === 'CLOSED') {
      addPayment(applyBps(c.reserve0, 5000), 'PAID');
      reserveFinal = 0;
    } else if (c.status === 'DENIED') {
      reserveFinal = 0;
    }
    c.reserveFinal = reserveFinal;
    c.paidSum = c.payments.filter((p) => p.status === 'PAID').reduce((s, p) => s + p.amount, 0);
    const pendingSum = c.payments.filter((p) => p.status === 'PENDING_APPROVAL').reduce((s, p) => s + p.amount, 0);
    must(reserveFinal >= 0 && reserveFinal >= pendingSum, `claim ${c.id} reserve covers pending payments`);
    c.closeDate = c.status === 'CLOSED' || c.status === 'DENIED' || c.status === 'SETTLED'
      ? minDate(addDays(c.reported, 60), AS_OF) : null;
    c.subro = null;
  }

  // Recoveries: the first three claims with paid money recovered 30% from a third party; two more are open.
  const paidClaims = claims.filter((c) => c.paidSum > 0);
  paidClaims.slice(0, 3).forEach((c) => {
    c.recovery = applyBps(c.paidSum, 3000);
    c.subro = 'RECOVERED';
  });
  paidClaims.slice(3, 5).forEach((c) => {
    c.recovery = 0;
    c.subro = 'OPEN';
  });

  for (const c of claims) {
    const row = T.claims.add({
      claim_no: claimNo(c),
      policy_id: c.pol.id,
      customer_id: c.customer_id,
      loss_date: c.loss,
      reported_date: c.reported,
      cause_code: c.cause,
      description: `${CAUSE_TEXT[c.cause]} (synthetic)`,
      status: c.status,
      assigned_to: c.assigned,
      reserve_cents: c.reserveFinal,
      paid_cents: c.paidSum,
      recovery_cents: c.recovery || 0,
      fraud_score: c.score,
      subrogation_status: c.subro || 'NONE',
      created_by: c.assigned,
      created_at: stamp(c.reported, 10, 0),
      updated_at: c.closeDate ? stamp(c.closeDate, 16, 0) : stamp(AS_OF, 12, 0),
      closed_at: c.status === 'CLOSED' || c.status === 'DENIED' ? stamp(c.closeDate, 16, 0) : null,
      version: 1 + c.payments.length,
    });
    must(row.id === c.id, 'claim ids are sequential');
    c.row = row;

    T.claim_activities.add({ claim_id: c.id, activity_type: 'ASSIGNMENT', note: `Assigned to ${c.assigned}`,
      actor: 'sup1', created_at: stamp(c.reported, 9, 0) });
    T.claim_activities.add({ claim_id: c.id, activity_type: 'RESERVE',
      note: `Initial reserve set to ${fmtMoney(c.reserve0)}`, actor: c.assigned, created_at: stamp(c.reported, 11, 0) });
    if (c.id % 3 === 0) {
      T.claim_activities.add({ claim_id: c.id, activity_type: 'NOTE', note: 'Insured contacted; documents requested',
        actor: c.assigned, created_at: stamp(minDate(addDays(c.reported, 2), AS_OF), 15, 0) });
    }
    for (const p of c.payments) {
      if (p.status === 'PAID') {
        T.claim_activities.add({ claim_id: c.id, activity_type: 'PAYMENT',
          note: `Payment of ${fmtMoney(p.amount)} approved and paid`, actor: p.approver, created_at: p.paidAt });
      } else if (p.status === 'PENDING_APPROVAL') {
        T.claim_activities.add({ claim_id: c.id, activity_type: 'PAYMENT',
          note: `Payment of ${fmtMoney(p.amount)} requested; awaiting approval`, actor: p.requester,
          created_at: p.createdAt });
      } else {
        T.claim_activities.add({ claim_id: c.id, activity_type: 'PAYMENT', note: 'Payment request rejected',
          actor: 'sup1', created_at: p.decidedAt });
      }
      T.claim_payments.add({
        claim_id: c.id,
        payee: p.payee,
        amount_cents: p.amount,
        status: p.status,
        requested_by: p.requester,
        approved_by: p.approver,
        created_at: p.createdAt,
        decided_at: p.decidedAt,
        paid_at: p.paidAt,
      });
    }
    if (c.status === 'SETTLED' || c.status === 'CLOSED' || c.status === 'DENIED') {
      T.claim_activities.add({ claim_id: c.id, activity_type: 'STATUS', note: `Status set to ${c.status}`,
        actor: 'sup1', created_at: stamp(c.closeDate, 16, 0) });
    }
    if (c.status === 'FRAUD_REVIEW') {
      T.claim_activities.add({ claim_id: c.id, activity_type: 'FRAUD',
        note: `Fraud review opened (score ${c.score})`, actor: 'sup1', created_at: stamp(AS_OF, 9, 5) });
    }
    if (c.subro) {
      T.claim_activities.add({ claim_id: c.id, activity_type: 'SUBROGATION', note: `Subrogation ${c.subro.toLowerCase()}`,
        actor: c.assigned, created_at: stamp(AS_OF, 9, 30) });
    }

    T.claim_reserve_history.add({ claim_id: c.id, amount_cents: c.reserve0, reason: 'Initial reserve',
      actor: c.assigned, created_at: stamp(c.reported, 11, 0) });
    if (c.reserveFinal !== c.reserve0) {
      const reason = c.status === 'SETTLED' ? 'Reserve released on settlement'
        : c.status === 'CLOSED' ? 'Reserve released on closure'
          : c.status === 'DENIED' ? 'Reserve released on denial'
            : 'Reserve reduced by approved payment';
      const lastPaid = c.payments.filter((p) => p.status === 'PAID').pop();
      T.claim_reserve_history.add({
        claim_id: c.id,
        amount_cents: c.reserveFinal,
        reason,
        actor: lastPaid ? lastPaid.approver : 'sup1',
        created_at: c.closeDate ? stamp(c.closeDate, 16, 0) : stamp(AS_OF, 12, 0),
      });
    }

    for (const f of c.flags) {
      T.claim_fraud_flags.add({ claim_id: c.id, rule_code: f.rule, detail: f.detail, created_at: stamp(AS_OF, 9, 0) });
    }
    if (c.recovery > 0) {
      T.claim_recoveries.add({
        claim_id: c.id,
        amount_cents: c.recovery,
        source: 'Subrogation recovery from third party (synthetic)',
        received_at: stamp(minDate(addDays(c.reported, 45), AS_OF), 10, 0),
        created_by: 'adj1',
      });
    }
  }
  S.claims = claims;
}

function buildDocuments(S) {
  const { rng, T } = S;
  for (let i = 0; i < 40; i++) {
    const ownerType = ['CUSTOMER', 'POLICY', 'CLAIM'][i % 3];
    let ownerId;
    if (ownerType === 'CUSTOMER') ownerId = S.customers[i % S.customers.length].id;
    else if (ownerType === 'POLICY') ownerId = S.policies[i % S.policies.length].id;
    else ownerId = S.claims[i % S.claims.length].id;
    // Metadata only: no file is written. Content is synthetic text that holds no passwords.
    const content = `Synthetic demo note ${i + 1}. Contains no personal data.\n`;
    const sha = crypto.createHash('sha256').update(content, 'utf8').digest('hex');
    T.documents.add({
      owner_type: ownerType,
      owner_id: ownerId,
      original_name: `demo-note-${i + 1}.txt`,
      stored_name: `${sha}.txt`,
      content_type: 'text/plain',
      size_bytes: Buffer.byteLength(content, 'utf8'),
      sha256: sha,
      created_by: rng.pick(['adj1', 'uw1', 'bill1', 'agent1']),
      created_at: stamp(randDate(rng, '2025-06-01', AS_OF), 13, 0),
    });
  }
}

function buildOperations(S) {
  const { T } = S;
  for (const p of S.policies.filter((x) => x.status === 'REFERRED')) {
    T.tasks.add({
      title: `Review underwriting referral for ${p.policy_no}`,
      assigned_to: 'uw1',
      due_date: addDays(AS_OF, 7),
      status: 'OPEN',
      owner_type: 'POLICY',
      owner_id: p.id,
      created_by: 'admin1',
      created_at: stamp(AS_OF, 8, 0),
    });
    T.notifications.add({
      username: 'uw1',
      message: `Referral awaiting decision for ${p.policy_no}`,
      read_flag: 0,
      created_at: stamp(AS_OF, 8, 5),
    });
  }

  S.overdue.forEach(({ inv, policy }, i) => {
    // PAYMENT job rule: every OVERDUE invoice notifies the BILLING user.
    T.notifications.add({
      username: 'bill1',
      message: `Invoice ${inv.invoice_no} is overdue as of ${AS_OF}`,
      read_flag: i % 2,
      created_at: stamp(AS_OF, 6, 0),
    });
    if (i < 12) {
      T.tasks.add({
        title: `Collect overdue invoice ${inv.invoice_no}`,
        assigned_to: 'bill1',
        due_date: addDays(AS_OF, 14),
        status: i % 4 === 0 ? 'DONE' : 'OPEN',
        owner_type: 'POLICY',
        owner_id: policy.id,
        created_by: 'bill1',
        created_at: stamp(AS_OF, 6, 30),
      });
    }
  });

  for (const c of S.claims) {
    if (c.status === 'FRAUD_REVIEW') {
      T.notifications.add({ username: 'sup1', message: `Claim ${claimNo(c)} is in fraud review`, read_flag: 0,
        created_at: stamp(AS_OF, 9, 10) });
    }
    if (c.payments.some((p) => p.status === 'PENDING_APPROVAL')) {
      T.tasks.add({ title: `Approve payment request on ${claimNo(c)}`, assigned_to: 'sup1', due_date: addDays(AS_OF, 3),
        status: 'OPEN', owner_type: 'CLAIM', owner_id: c.id, created_by: c.assigned, created_at: stamp(AS_OF, 9, 30) });
      T.notifications.add({ username: 'sup1', message: `Payment request pending approval on ${claimNo(c)}`,
        read_flag: 0, created_at: stamp(AS_OF, 9, 31) });
    }
    if (c.status === 'OPEN' && c.id <= 10) {
      T.tasks.add({ title: `Review claim ${claimNo(c)}`, assigned_to: c.assigned, due_date: addDays(AS_OF, 10),
        status: c.id % 3 === 0 ? 'DONE' : 'OPEN', owner_type: 'CLAIM', owner_id: c.id, created_by: 'sup1',
        created_at: stamp(AS_OF, 9, 40) });
    }
  }

  const renderTemplate = (code, vars) => {
    const t = TEMPLATES[code];
    const fill = (s) => s.replace(/\{\{(\w+)\}\}/g, (_, k) => {
      if (!(k in vars)) throw new Error(`template ${code}: no value for ${k}`);
      return vars[k];
    });
    return { subject: fill(t.subject), body: fill(t.body) };
  };
  const customerName = (id) => S.customers.find((c) => c.id === id).name;

  for (const p of S.policies.filter((x) => x.status === 'QUOTED')) {
    const r = renderTemplate('QUOTE_LETTER', { customer_name: customerName(p.customer_id), policy_no: p.policy_no,
      premium: fmtMoney(p.premium_cents) });
    T.correspondence.add({ template_code: 'QUOTE_LETTER', owner_type: 'POLICY', owner_id: p.id,
      rendered_subject: r.subject, rendered_body: r.body, created_by: p.producer_username, created_at: p.created_at });
  }
  for (const c of S.claims.slice(0, 15)) {
    const r = renderTemplate('CLAIM_ACK', { customer_name: customerName(c.customer_id), claim_no: claimNo(c) });
    T.correspondence.add({ template_code: 'CLAIM_ACK', owner_type: 'CLAIM', owner_id: c.id, rendered_subject: r.subject,
      rendered_body: r.body, created_by: c.assigned, created_at: stamp(c.reported, 12, 0) });
  }
  for (const { inv, policy } of S.overdue.slice(0, 12)) {
    const r = renderTemplate('INVOICE_REMINDER', { customer_name: customerName(policy.customer_id),
      invoice_no: inv.invoice_no, amount: fmtMoney(inv.amount_cents) });
    T.correspondence.add({ template_code: 'INVOICE_REMINDER', owner_type: 'CUSTOMER', owner_id: policy.customer_id,
      rendered_subject: r.subject, rendered_body: r.body, created_by: 'bill1', created_at: stamp(AS_OF, 6, 30) });
  }
}

function buildAudit(S) {
  const { rng, T } = S;
  const rows = [];
  for (const [username] of USERS) {
    for (let k = 0; k < 3; k++) {
      rows.push({
        occurred_at: stamp(randDate(rng, '2026-12-01', AS_OF), rng.int(7, 18), rng.int(0, 59)),
        actor: username, action: 'LOGIN_SUCCESS', entity_type: 'USER', entity_id: username,
        outcome: 'SUCCESS', detail: 'Sign-in from demo workstation',
      });
    }
  }
  rows.push({ occurred_at: stamp(AS_OF, 9, 2), actor: 'agent2', action: 'CLAIM_READ', entity_type: 'CLAIM',
    entity_id: '1', outcome: 'DENIED', detail: 'Permission PI_PERM_CLAIM_READ not granted to role AGENT' });
  rows.push({ occurred_at: stamp(AS_OF, 9, 4), actor: 'bill1', action: 'CUSTOMER_WRITE', entity_type: 'CUSTOMER',
    entity_id: '5', outcome: 'DENIED', detail: 'Permission PI_PERM_CUSTOMER_WRITE not granted to role BILLING' });
  rows.push({ occurred_at: stamp(AS_OF, 9, 6), actor: 'adj2', action: 'REFUND_APPROVE', entity_type: 'REFUND',
    entity_id: '2', outcome: 'DENIED', detail: 'Permission PI_PERM_REFUND_APPROVE not granted to role ADJUSTER' });
  for (const c of S.claims) {
    rows.push({ occurred_at: stamp(c.reported, 10, 0), actor: c.assigned, action: 'CLAIM_CREATE', entity_type: 'CLAIM',
      entity_id: String(c.id), outcome: 'SUCCESS', detail: `Opened ${claimNo(c)}` });
    for (const p of c.payments) {
      rows.push({ occurred_at: p.createdAt, actor: p.requester, action: 'PAYMENT_REQUEST', entity_type: 'CLAIM',
        entity_id: String(c.id), outcome: 'SUCCESS', detail: `Requested payment of ${fmtMoney(p.amount)}` });
      if (p.status === 'PAID') {
        rows.push({ occurred_at: p.decidedAt, actor: p.approver, action: 'PAYMENT_APPROVE', entity_type: 'CLAIM',
          entity_id: String(c.id), outcome: 'SUCCESS', detail: `Approved payment of ${fmtMoney(p.amount)}` });
      } else if (p.status === 'REJECTED') {
        rows.push({ occurred_at: p.decidedAt, actor: 'sup1', action: 'PAYMENT_REJECT', entity_type: 'CLAIM',
          entity_id: String(c.id), outcome: 'SUCCESS', detail: 'Rejected payment request' });
      }
    }
  }
  for (const p of S.policies.filter((x) => BOUND_STATUSES.includes(x.status)).slice(0, 20)) {
    rows.push({ occurred_at: p.created_at, actor: p.producer_username, action: 'POLICY_BIND', entity_type: 'POLICY',
      entity_id: String(p.id), outcome: 'SUCCESS', detail: `Bound; premium_cents=${p.premium_cents}` });
  }
  rows.sort((a, b) => (a.occurred_at < b.occurred_at ? -1 : a.occurred_at > b.occurred_at ? 1 : 0));
  for (const r of rows) T.audit_log.add(r);
}

function buildJobRuns(S) {
  const { T } = S;
  const openClaims = S.claims.length;
  const flagged = S.claims.filter((c) => c.status === 'FRAUD_REVIEW').length;
  const overdue = S.overdue.length;
  const runs = [
    ['RENEWAL', '2026-12-20T06:00:00Z', '2026-12-20T06:00:01Z', 'FAILED', 0,
      'as_of=2026-12-20 error=synthetic failure recorded for demo history', 'scheduler'],
    ['RENEWAL', '2026-12-21T06:00:00Z', '2026-12-21T06:00:02Z', 'SUCCESS', 0,
      `as_of=${AS_OF} renewals_created=0`, 'scheduler'],
    ['EXPIRATION', '2026-12-21T06:05:00Z', '2026-12-21T06:05:02Z', 'SUCCESS', 0,
      `as_of=${AS_OF} expired=0 renewed=0`, 'scheduler'],
    ['FRAUD', '2026-12-21T06:10:00Z', '2026-12-21T06:10:03Z', 'SUCCESS', openClaims,
      `as_of=${AS_OF} claims_scored=${openClaims} flagged_review=${flagged}`, 'scheduler'],
    ['PAYMENT', '2026-12-21T06:15:00Z', '2026-12-21T06:15:02Z', 'SUCCESS', overdue,
      `as_of=${AS_OF} overdue=${overdue}`, 'scheduler'],
    ['RESERVE', '2026-12-21T06:20:00Z', '2026-12-21T06:20:01Z', 'SUCCESS', 0,
      `as_of=${AS_OF} tasks_created=0`, 'scheduler'],
  ];
  for (const r of runs) {
    T.job_runs.add({ job_name: r[0], started_at: r[1], finished_at: r[2], status: r[3], processed_count: r[4],
      message: r[5], triggered_by: r[6] });
  }
}

function buildSeedWorld() {
  const rng = makeRng(RNG_SEED);
  const S = {
    rng,
    T: newTables(),
    credentials: [],
    customers: [],
    props: [],
    policies: [],
    renewedOriginals: [],
    claims: [],
    overdue: [],
  };
  S.T.app_config.add({ config_key: 'DATABASE_LABEL', config_value: 'PROPERTY_INSURANCE_DEMO_SYNTHETIC',
    updated_at: stamp(AS_OF, 12, 0) });
  buildUsers(S);
  buildCustomers(S);
  buildProperties(S);
  buildPolicies(S);
  buildEndorsements(S);
  buildReferrals(S);
  buildMoratoriums(S);
  buildBilling(S);
  buildReinsurance(S);
  buildClaims(S);
  buildDocuments(S);
  buildOperations(S);
  buildAudit(S);
  buildJobRuns(S);
  return S;
}

function renderSql(S) {
  const header = [
    '-- Demo seed data (SYNTHETIC ONLY). Apply AFTER Resources/schema.sql to an EMPTY database.',
    '-- Generated by scripts/generate-seed.js. Do not edit by hand; re-run the generator instead.',
    '-- Contains PBKDF2-HMAC-SHA256 hashes and salts only. There are no plaintext passwords in this file.',
    `-- Snapshot date (as_of): ${AS_OF}.`,
    'BEGIN TRANSACTION;',
  ];
  const body = TABLE_ORDER.map((name) => S.T[name].toSql()).filter((s) => s.length > 0);
  return `${[...header, ...body].join('\n\n')}\nCOMMIT;\n`;
}

function renderCredentials(S) {
  const lines = [
    '# PROPERTY_INSURANCE demo credentials. SYNTHETIC DEMO ONLY.',
    '# Generated by scripts/generate-seed.js. Plaintext: do not commit, do not share.',
    '# Valid only for the local demo database. Password policy: at least 12 characters, letters and digits.',
    `# generated_at=${new Date().toISOString()}`,
    ...S.credentials.map((c) => `username=${c.username} role=${c.role} password=${c.password}`),
  ];
  return `${lines.join('\n')}\n`;
}

function main() {
  const force = process.argv.slice(2).includes('--force');
  const guarded = [SEED_PATH, CRED_PATH].filter((p) => fs.existsSync(p));
  if (guarded.length > 0 && !force) {
    for (const p of guarded) console.error(`exists: ${path.relative(ROOT, p)}`);
    console.error('Refusing to overwrite. Re-run with --force to regenerate seed.sql and the demo credentials.');
    process.exit(1);
  }

  const S = buildSeedWorld();
  const sql = renderSql(S);
  const creds = renderCredentials(S);

  fs.mkdirSync(OUT_DIR, { recursive: true });
  fs.writeFileSync(CRED_PATH, creds, { encoding: 'utf8' });
  fs.writeFileSync(SEED_PATH, sql, { encoding: 'utf8' });

  const counts = TABLE_ORDER.map((name) => [name, S.T[name].rows.length]);
  console.log(`Wrote ${path.relative(ROOT, SEED_PATH)} (${Buffer.byteLength(sql, 'utf8')} bytes)`);
  console.log('Row counts per table:');
  for (const [name, n] of counts) console.log(`  ${name.padEnd(24)} ${String(n).padStart(6)}`);
  const total = counts.reduce((s, [, n]) => s + n, 0);
  const core = ['users', 'customers', 'policies'].reduce((s, n) => s + S.T[n].rows.length, 0);
  console.log(`  ${'TOTAL'.padEnd(24)} ${String(total).padStart(6)}`);
  console.log(`  ${'other rows'.padEnd(24)} ${String(total - core - 1).padStart(6)} (excl. users, customers, policies, app_config)`);
  console.log(`Demo credentials written to: ${CRED_PATH}`);
  console.log('Plaintext passwords are not printed. Check the file above if you need them.');
}

main();
