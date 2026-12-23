#!/usr/bin/env node
'use strict';
/*
 * scripts/schema-tests.js
 *
 * Zero-dependency test runner (test(name, fn) plus a small assert set) for Resources/schema.sql.
 * Every test gets a FRESH in-memory database built from schema.sql with PRAGMA foreign_keys = ON.
 * Tests that need a file database (seed application, second-seed refusal) use a temp file in os.tmpdir().
 *
 * Usage: node scripts/schema-tests.js
 * Exit code 0 only if every test passes.
 *
 * Known schema gaps are documented as tests named "GAP: ...". They assert the CURRENT behaviour
 * (the schema accepts the value), so they pass today and fail loudly if a future schema starts enforcing it.
 */

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');

const ROOT = path.resolve(__dirname, '..');
const SCHEMA_PATH = path.join(ROOT, 'Resources', 'schema.sql');
const SEED_PATH = path.join(ROOT, 'Resources', 'seed.sql');

const tests = [];
function test(name, fn) {
  tests.push({ name, fn });
}

// ---------------------------------------------------------------- assertions

class AssertionError extends Error {}

const assert = {
  ok(cond, msg) {
    if (!cond) throw new AssertionError(msg || 'expected truthy value');
  },
  equal(actual, expected, msg) {
    if (actual !== expected) {
      throw new AssertionError(`${msg || 'values differ'}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
    }
  },
  deepEqual(actual, expected, msg) {
    const a = JSON.stringify(actual);
    const b = JSON.stringify(expected);
    if (a !== b) throw new AssertionError(`${msg || 'objects differ'}: expected ${b}, got ${a}`);
  },
  // Asserts that fn throws and the message matches the pattern (CHECK, UNIQUE, FOREIGN KEY, NOT NULL, ...).
  throws(fn, pattern, msg) {
    let threw = null;
    try {
      fn();
    } catch (e) {
      threw = e;
    }
    if (!threw) throw new AssertionError(`${msg || 'expected an error'} but the statement was accepted`);
    if (pattern && !pattern.test(threw.message)) {
      throw new AssertionError(`${msg || 'wrong error'}: ${threw.message}`);
    }
    return threw;
  },
  doesNotThrow(fn, msg) {
    try {
      fn();
    } catch (e) {
      throw new AssertionError(`${msg || 'unexpected error'}: ${e.message}`);
    }
  },
};

// ---------------------------------------------------------------- database helpers

const SCHEMA_TEXT = fs.readFileSync(SCHEMA_PATH, 'utf8');

// Splits SQL on ';' outside single-quoted literals and '--' comments.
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
    } else if (ch === "'") {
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
  if (cur.trim()) out.push(cur.trim());
  return out;
}

function applyScript(db, text) {
  for (const stmt of splitStatements(text)) db.exec(stmt);
}

function freshDb() {
  const db = new DatabaseSync(':memory:');
  db.exec('PRAGMA foreign_keys = ON');
  applyScript(db, SCHEMA_TEXT);
  return db;
}

// Parameterised INSERT from a plain object. Column names come from the test code, never from user input.
function ins(db, table, row) {
  const cols = Object.keys(row);
  const sql = `INSERT INTO ${table} (${cols.join(', ')}) VALUES (${cols.map(() => '?').join(', ')})`;
  return db.prepare(sql).run(...cols.map((c) => row[c]));
}

function count(db, table, where = '1 = 1', ...params) {
  return db.prepare(`SELECT COUNT(*) AS n FROM ${table} WHERE ${where}`).get(...params).n;
}

function scalar(db, sql, ...params) {
  const row = db.prepare(sql).get(...params);
  return row[Object.keys(row)[0]];
}

const CHECK = /CHECK constraint failed/;
const UNIQUE = /UNIQUE constraint failed/;
const FK = /FOREIGN KEY constraint failed/;
const NOTNULL = /NOT NULL constraint failed/;

// Standard parents used by most tests: one customer, one property, one ACTIVE policy, one claim, one invoice.
function world(db) {
  ins(db, 'users', userRow('adj1', 'ADJUSTER'));
  ins(db, 'users', userRow('adj2', 'ADJUSTER'));
  ins(db, 'users', userRow('sup1', 'SUPERVISOR'));
  ins(db, 'users', userRow('admin1', 'ADMIN'));
  ins(db, 'users', userRow('uw1', 'UNDERWRITER'));
  ins(db, 'users', userRow('agent1', 'AGENT'));
  ins(db, 'users', userRow('bill1', 'BILLING'));
  ins(db, 'customers', customerRow(1, 'CUST-000001'));
  ins(db, 'properties', propertyRow(1, 1));
  ins(db, 'policies', policyRow(1, 'POL-2026-000001', 1, 1));
  ins(db, 'claims', claimRow(1, 'CLM-2026-000001', 1, 1));
  ins(db, 'invoices', invoiceRow(1, 'INV-2026-000001', 1));
  return db;
}

function userRow(username, role) {
  return {
    username,
    display_name: `Synthetic ${username}`,
    role,
    password_hash: 'ab'.repeat(32),
    password_salt: 'cd'.repeat(16),
    hash_iterations: 20000,
    created_at: '2026-01-05T08:00:00Z',
  };
}

function customerRow(id, no) {
  return {
    id,
    customer_no: no,
    full_name: `Synthetic Customer ${id}`,
    address_line: '1 Example Way',
    city: 'Northvale',
    region: 'NV',
    postal_code: '00001',
    status: 'ACTIVE',
    created_by: 'agent1',
    created_at: '2026-01-05T08:00:00Z',
    updated_at: '2026-01-05T08:00:00Z',
  };
}

function propertyRow(id, customerId) {
  return {
    id,
    customer_id: customerId,
    address_line: '2 Example Way',
    city: 'Northvale',
    region: 'NV',
    postal_code: '00002',
    construction: 'MASONRY',
    year_built: 1990,
    protection_class: 3,
    occupancy: 'OWNER_OCCUPIED',
    replacement_cost_cents: 30000000,
    flood_zone: 'X',
    territory: 'T2',
    created_at: '2026-01-05T08:00:00Z',
  };
}

function policyRow(id, no, customerId, propertyId, overrides = {}) {
  return {
    id,
    policy_no: no,
    customer_id: customerId,
    property_id: propertyId,
    status: 'ACTIVE',
    term_start: '2026-03-01',
    term_end: '2027-03-01',
    building_limit_cents: 25000000,
    contents_limit_cents: 10000000,
    liability_limit_cents: 30000000,
    deductible_cents: 100000,
    premium_cents: 150000,
    rating_detail: 'base_cents=150000',
    producer_username: 'agent1',
    created_by: 'agent1',
    created_at: '2026-02-20T09:00:00Z',
    updated_at: '2026-02-20T09:00:00Z',
    ...overrides,
  };
}

function claimRow(id, no, policyId, customerId, overrides = {}) {
  return {
    id,
    claim_no: no,
    policy_id: policyId,
    customer_id: customerId,
    loss_date: '2026-04-01',
    reported_date: '2026-04-02',
    cause_code: 'FIRE',
    description: 'Synthetic fire loss',
    status: 'OPEN',
    assigned_to: 'adj1',
    reserve_cents: 500000,
    paid_cents: 0,
    created_by: 'adj1',
    created_at: '2026-04-02T10:00:00Z',
    updated_at: '2026-04-02T10:00:00Z',
    ...overrides,
  };
}

function invoiceRow(id, no, policyId, overrides = {}) {
  return {
    id,
    invoice_no: no,
    policy_id: policyId,
    amount_cents: 150000,
    due_date: '2026-03-31',
    status: 'OPEN',
    created_at: '2026-02-25T09:00:00Z',
    ...overrides,
  };
}

// ================================================================ 1. CHECK: users

test('CHECK users.role rejects a role outside the seven roles', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'users', userRow('x1', 'ROOT')), CHECK);
});

test('CHECK users.role accepts every one of the seven roles', () => {
  const db = freshDb();
  const roles = ['ADMIN', 'UNDERWRITER', 'ADJUSTER', 'BILLING', 'SUPERVISOR', 'AUDITOR', 'AGENT'];
  roles.forEach((r, i) => ins(db, 'users', userRow(`r${i}user`, r)));
  assert.equal(count(db, 'users'), 7);
});

test('CHECK users.hash_iterations rejects 9999 (below the 10000 floor)', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'users', { ...userRow('user1', 'AGENT'), hash_iterations: 9999 }), CHECK);
});

test('CHECK users.hash_iterations accepts exactly 10000 (boundary)', () => {
  const db = freshDb();
  ins(db, 'users', { ...userRow('user1', 'AGENT'), hash_iterations: 10000 });
  assert.equal(count(db, 'users'), 1);
});

test('CHECK users.username rejects a 2-character username and accepts 3', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'users', userRow('ab', 'AGENT')), CHECK);
  ins(db, 'users', userRow('abc', 'AGENT'));
  assert.equal(count(db, 'users'), 1);
});

test('CHECK users.username rejects 33 characters and accepts exactly 32', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'users', userRow('a'.repeat(33), 'AGENT')), CHECK);
  ins(db, 'users', userRow('a'.repeat(32), 'AGENT'));
  assert.equal(count(db, 'users'), 1);
});

test('CHECK users.active rejects 2 (boolean flag must be 0 or 1)', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'users', { ...userRow('user1', 'AGENT'), active: 2 }), CHECK);
});

test('CHECK users.must_change_password rejects -1', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'users', { ...userRow('user1', 'AGENT'), must_change_password: -1 }), CHECK);
});

test('CHECK users.failed_attempts rejects a negative count', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'users', { ...userRow('user1', 'AGENT'), failed_attempts: -1 }), CHECK);
});

test('users defaults: active=1, must_change_password=0, failed_attempts=0', () => {
  const db = freshDb();
  ins(db, 'users', userRow('user1', 'AGENT'));
  const r = db.prepare('SELECT active, must_change_password, failed_attempts FROM users').get();
  assert.deepEqual(r, { active: 1, must_change_password: 0, failed_attempts: 0 });
});

// ================================================================ 2. CHECK: customers and properties

test('CHECK customers.status rejects DELETED', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'customers', { ...customerRow(1, 'C1'), status: 'DELETED' }), CHECK);
});

test('CHECK customers.full_name rejects an empty and a space-only name', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'customers', { ...customerRow(1, 'C1'), full_name: '' }), CHECK);
  assert.throws(() => ins(db, 'customers', { ...customerRow(1, 'C1'), full_name: '   ' }), CHECK);
});

test('GAP: customers.full_name check uses trim(), which strips only spaces, so a tab-only name is accepted', () => {
  const db = freshDb();
  ins(db, 'customers', { ...customerRow(1, 'C1'), full_name: '\t' });
  assert.equal(count(db, 'customers', "full_name = char(9)"), 1);
});

test('CHECK properties.construction rejects WOOD', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  assert.throws(() => ins(db, 'properties', { ...propertyRow(1, 1), construction: 'WOOD' }), CHECK);
});

test('CHECK properties.year_built: 1799 rejected, 1800 and 2100 accepted, 2101 rejected', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  assert.throws(() => ins(db, 'properties', { ...propertyRow(1, 1), year_built: 1799 }), CHECK);
  ins(db, 'properties', { ...propertyRow(1, 1), year_built: 1800 });
  ins(db, 'properties', { ...propertyRow(2, 1), year_built: 2100 });
  assert.throws(() => ins(db, 'properties', { ...propertyRow(3, 1), year_built: 2101 }), CHECK);
});

test('CHECK properties.protection_class: 0 and 11 rejected, 1 and 10 accepted', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  assert.throws(() => ins(db, 'properties', { ...propertyRow(1, 1), protection_class: 0 }), CHECK);
  assert.throws(() => ins(db, 'properties', { ...propertyRow(1, 1), protection_class: 11 }), CHECK);
  ins(db, 'properties', { ...propertyRow(1, 1), protection_class: 1 });
  ins(db, 'properties', { ...propertyRow(2, 1), protection_class: 10 });
  assert.equal(count(db, 'properties'), 2);
});

test('CHECK properties.occupancy rejects LANDLORD', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  assert.throws(() => ins(db, 'properties', { ...propertyRow(1, 1), occupancy: 'LANDLORD' }), CHECK);
});

test('CHECK properties.replacement_cost_cents rejects 0', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  assert.throws(() => ins(db, 'properties', { ...propertyRow(1, 1), replacement_cost_cents: 0 }), CHECK);
});

test('CHECK properties.flood_zone rejects B', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  assert.throws(() => ins(db, 'properties', { ...propertyRow(1, 1), flood_zone: 'B' }), CHECK);
});

test('CHECK properties.territory rejects T6 (bad territory)', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  assert.throws(() => ins(db, 'properties', { ...propertyRow(1, 1), territory: 'T6' }), CHECK);
});

test('CHECK moratoriums.territory rejects T0', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'moratoriums', {
    territory: 'T0', start_date: '2026-01-01', end_date: '2026-02-01', reason: 'x',
  }), CHECK);
});

// ================================================================ 3. CHECK: policies

test('CHECK policies.status rejects PENDING', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 1, { status: 'PENDING' })), CHECK);
});

test('CHECK policies.term_end must be strictly after term_start (equal rejected)', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 1,
    { term_start: '2026-03-01', term_end: '2026-03-01' })), CHECK);
});

test('CHECK policies.term_end before term_start is rejected', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 1,
    { term_start: '2027-03-01', term_end: '2026-03-01' })), CHECK);
});

test('CHECK policies.building_limit_cents rejects 0', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 1, { building_limit_cents: 0 })), CHECK);
});

test('CHECK policies.contents_limit_cents rejects negative but accepts 0', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 1, { contents_limit_cents: -1 })), CHECK);
  ins(db, 'policies', policyRow(1, 'P1', 1, 1, { contents_limit_cents: 0 }));
  assert.equal(count(db, 'policies'), 1);
});

test('CHECK policies.deductible_cents rejects 0', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 1, { deductible_cents: 0 })), CHECK);
});

test('CHECK policies.premium_cents rejects negative and accepts 0', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 1, { premium_cents: -5 })), CHECK);
  ins(db, 'policies', policyRow(1, 'P1', 1, 1, { premium_cents: 0 }));
  assert.equal(count(db, 'policies'), 1);
});

test('CHECK policies.version rejects 0', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 1, { version: 0 })), CHECK);
});

test('policies.version defaults to 1 when omitted', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  ins(db, 'policies', policyRow(1, 'P1', 1, 1));
  assert.equal(scalar(db, 'SELECT version FROM policies'), 1);
});

test('GAP: policies.status ACTIVE with cancelled_at set is accepted (app must enforce)', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  ins(db, 'policies', policyRow(1, 'P1', 1, 1, { cancelled_at: '2026-05-01T00:00:00Z' }));
  assert.equal(count(db, 'policies', "status = 'ACTIVE' AND cancelled_at IS NOT NULL"), 1);
});

test('GAP: CANCELLED policy without cancelled_at or cancel_reason is accepted', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  ins(db, 'policies', policyRow(1, 'P1', 1, 1, { status: 'CANCELLED' }));
  assert.equal(count(db, 'policies', "status = 'CANCELLED' AND cancelled_at IS NULL"), 1);
});

test('GAP: term dates are not format-checked (non-ISO text such as 2026/03/01 is accepted)', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  ins(db, 'policies', policyRow(1, 'P1', 1, 1, { term_start: '2026/03/01', term_end: '2027/03/01' }));
  assert.equal(count(db, 'policies'), 1);
});

test('GAP: money columns are not integer-checked (1.5 cents is accepted as REAL)', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  ins(db, 'policies', policyRow(1, 'P1', 1, 1, { premium_cents: 1.5 }));
  assert.equal(scalar(db, 'SELECT typeof(premium_cents) FROM policies'), 'real');
});

// ================================================================ 4. CHECK: endorsements, referrals, moratoriums

test('CHECK policy_endorsements.seq rejects 0 (sequence starts at 1)', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'policy_endorsements', {
    policy_id: 1, seq: 0, description: 'x', premium_delta_cents: 100, created_by: 'agent1', created_at: '2026-03-01T00:00:00Z',
  }), CHECK);
});

test('policy_endorsements accepts a negative premium_delta (credit endorsement) and defaults limit delta to 0', () => {
  const db = world(freshDb());
  ins(db, 'policy_endorsements', {
    policy_id: 1, seq: 1, description: 'Credit', premium_delta_cents: -2500, created_by: 'agent1', created_at: '2026-03-01T00:00:00Z',
  });
  assert.equal(scalar(db, 'SELECT limit_delta_cents FROM policy_endorsements'), 0);
});

test('CHECK underwriting_referrals rejects decided_by on an OPEN referral', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'underwriting_referrals', {
    policy_id: 1, reason: 'flood zone A', status: 'OPEN', decided_by: 'uw1', created_at: '2026-03-01T00:00:00Z',
  }), CHECK);
});

test('CHECK underwriting_referrals accepts an APPROVED referral with decided_by set', () => {
  const db = world(freshDb());
  ins(db, 'underwriting_referrals', {
    policy_id: 1, reason: 'flood zone A', status: 'APPROVED', decided_by: 'uw1', decided_at: '2026-03-02T00:00:00Z',
    created_at: '2026-03-01T00:00:00Z',
  });
  assert.equal(count(db, 'underwriting_referrals'), 1);
});

test('CHECK underwriting_referrals rejects status MAYBE', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'underwriting_referrals', {
    policy_id: 1, reason: 'x', status: 'MAYBE', created_at: '2026-03-01T00:00:00Z',
  }), CHECK);
});

test('CHECK moratoriums.end_date before start_date is rejected; equal dates accepted', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'moratoriums', {
    territory: 'T4', start_date: '2026-02-01', end_date: '2026-01-31', reason: 'x',
  }), CHECK);
  ins(db, 'moratoriums', { territory: 'T4', start_date: '2026-02-01', end_date: '2026-02-01', reason: 'x' });
  assert.equal(count(db, 'moratoriums'), 1);
});

test('CHECK moratoriums.active rejects 2', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'moratoriums', {
    territory: 'T4', start_date: '2026-02-01', end_date: '2026-03-01', reason: 'x', active: 2,
  }), CHECK);
});

// ================================================================ 5. CHECK: claims and claim children

test('CHECK claims.loss_date after reported_date is rejected (table-level CHECK)', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claims', claimRow(2, 'CLM-2026-000002', 1, 1,
    { loss_date: '2026-05-10', reported_date: '2026-05-09' })), CHECK);
});

test('CHECK claims.loss_date equal to reported_date is accepted (same-day report)', () => {
  const db = world(freshDb());
  ins(db, 'claims', claimRow(2, 'CLM-2026-000002', 1, 1, { loss_date: '2026-05-10', reported_date: '2026-05-10' }));
  assert.equal(count(db, 'claims'), 2);
});

test('CHECK claims.status rejects PAID (not a claim status)', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claims', claimRow(2, 'CLM-2026-000002', 1, 1, { status: 'PAID' })), CHECK);
});

test('CHECK claims.reserve_cents, paid_cents and recovery_cents reject negatives', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claims', claimRow(2, 'C2', 1, 1, { reserve_cents: -1 })), CHECK);
  assert.throws(() => ins(db, 'claims', claimRow(3, 'C3', 1, 1, { paid_cents: -1 })), CHECK);
  assert.throws(() => ins(db, 'claims', claimRow(4, 'C4', 1, 1, { recovery_cents: -1 })), CHECK);
});

test('CHECK claims.fraud_score rejects a negative score', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claims', claimRow(2, 'C2', 1, 1, { fraud_score: -1 })), CHECK);
});

test('CHECK claims.subrogation_status rejects WON', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claims', claimRow(2, 'C2', 1, 1, { subrogation_status: 'WON' })), CHECK);
});

test('claims defaults: subrogation_status=NONE, recovery=0, fraud_score=0, version=1', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  ins(db, 'policies', policyRow(1, 'P1', 1, 1));
  const row = { ...claimRow(1, 'C1', 1, 1) };
  delete row.reserve_cents;
  delete row.paid_cents;
  ins(db, 'claims', row);
  const r = db.prepare('SELECT subrogation_status, recovery_cents, fraud_score, version, reserve_cents FROM claims').get();
  assert.deepEqual(r, { subrogation_status: 'NONE', recovery_cents: 0, fraud_score: 0, version: 1, reserve_cents: 0 });
});

test('CHECK claim_activities.activity_type rejects EMAIL', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claim_activities', {
    claim_id: 1, activity_type: 'EMAIL', note: 'x', actor: 'adj1', created_at: '2026-04-03T00:00:00Z',
  }), CHECK);
});

test('CHECK claim_reserve_history.amount_cents rejects negative', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claim_reserve_history', {
    claim_id: 1, amount_cents: -1, reason: 'x', actor: 'adj1', created_at: '2026-04-03T00:00:00Z',
  }), CHECK);
});

test('CHECK claim_recoveries.amount_cents rejects 0 (recoveries must be positive)', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claim_recoveries', {
    claim_id: 1, amount_cents: 0, source: 'x', received_at: '2026-04-03', created_by: 'adj1',
  }), CHECK);
});

test('CHECK claim_fraud_flags: unknown columns are rejected and a valid flag is stored', () => {
  const db = world(freshDb());
  ins(db, 'claim_fraud_flags', { claim_id: 1, rule_code: 'EARLY_LOSS', detail: 'd', created_at: '2026-04-03T00:00:00Z' });
  assert.equal(count(db, 'claim_fraud_flags'), 1);
  assert.throws(() => db.prepare('INSERT INTO claim_fraud_flags (claim_id, rule_code, nope) VALUES (1, ?, 1)').run('X'),
    /no column named nope/);
});

// ================================================================ 6. CHECK: claim payments (four-eyes)

test('CHECK claim_payments.amount_cents rejects 0', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claim_payments', {
    claim_id: 1, payee: 'p', amount_cents: 0, status: 'PAID', requested_by: 'adj1', approved_by: 'sup1',
    created_at: '2026-04-03T00:00:00Z', paid_at: '2026-04-04T00:00:00Z',
  }), CHECK);
});

test('CHECK claim_payments.amount_cents rejects negative', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claim_payments', {
    claim_id: 1, payee: 'p', amount_cents: -100, status: 'PENDING_APPROVAL', requested_by: 'adj1', created_at: '2026-04-03T00:00:00Z',
  }), CHECK);
});

test('CHECK claim_payments.status rejects DRAFT', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claim_payments', {
    claim_id: 1, payee: 'p', amount_cents: 100, status: 'DRAFT', requested_by: 'adj1', created_at: '2026-04-03T00:00:00Z',
  }), CHECK);
});

test('CHECK claim_payments four-eyes: approved_by equal to requested_by is rejected', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claim_payments', {
    claim_id: 1, payee: 'p', amount_cents: 100, status: 'PAID', requested_by: 'sup1', approved_by: 'sup1',
    created_at: '2026-04-03T00:00:00Z', decided_at: '2026-04-04T00:00:00Z', paid_at: '2026-04-04T00:00:00Z',
  }), CHECK);
});

test('CHECK claim_payments four-eyes: a different approver is accepted', () => {
  const db = world(freshDb());
  ins(db, 'claim_payments', {
    claim_id: 1, payee: 'p', amount_cents: 100, status: 'PAID', requested_by: 'adj1', approved_by: 'sup1',
    created_at: '2026-04-03T00:00:00Z', decided_at: '2026-04-04T00:00:00Z', paid_at: '2026-04-04T00:00:00Z',
  });
  assert.equal(count(db, 'claim_payments'), 1);
});

test('claim_payments: approved_by NULL is allowed while PENDING_APPROVAL', () => {
  const db = world(freshDb());
  ins(db, 'claim_payments', {
    claim_id: 1, payee: 'p', amount_cents: 100, status: 'PENDING_APPROVAL', requested_by: 'adj1', created_at: '2026-04-03T00:00:00Z',
  });
  assert.equal(scalar(db, 'SELECT approved_by FROM claim_payments'), null);
});

test('GAP: claim paid_cents is not reconciled with PAID claim_payments by the schema (app must enforce)', () => {
  const db = world(freshDb());
  db.prepare('UPDATE claims SET paid_cents = 999999 WHERE id = 1').run();
  assert.equal(scalar(db, 'SELECT paid_cents FROM claims WHERE id = 1'), 999999);
});

test('GAP: claims.cause_code is free text, not constrained to lookups CAUSE codes', () => {
  const db = world(freshDb());
  ins(db, 'claims', claimRow(2, 'CLM-2026-000002', 1, 1, { cause_code: 'BOGUS' }));
  assert.equal(count(db, 'claims', "cause_code = 'BOGUS'"), 1);
});

// ================================================================ 7. CHECK: billing

test('CHECK invoices.amount_cents rejects 0', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'invoices', invoiceRow(2, 'INV-2', 1, { amount_cents: 0 })), CHECK);
});

test('CHECK invoices.paid_cents rejects negative', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'invoices', invoiceRow(2, 'INV-2', 1, { paid_cents: -1 })), CHECK);
});

test('CHECK invoices.paid_cents rejects a value above amount_cents', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'invoices', invoiceRow(2, 'INV-2', 1, { amount_cents: 1000, paid_cents: 1001 })), CHECK);
});

test('CHECK invoices.paid_cents equal to amount_cents is accepted (fully paid)', () => {
  const db = world(freshDb());
  ins(db, 'invoices', invoiceRow(2, 'INV-2', 1, { amount_cents: 1000, paid_cents: 1000, status: 'PAID' }));
  assert.equal(count(db, 'invoices'), 2);
});

test('CHECK invoices.status rejects LATE', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'invoices', invoiceRow(2, 'INV-2', 1, { status: 'LATE' })), CHECK);
});

test('CHECK payments.amount_cents rejects 0 and negative', () => {
  const db = world(freshDb());
  const base = { invoice_id: 1, method: 'CARD', reference: 'AUTH-1', received_at: '2026-03-01T00:00:00Z', actor: 'bill1' };
  assert.throws(() => ins(db, 'payments', { ...base, amount_cents: 0 }), CHECK);
  assert.throws(() => ins(db, 'payments', { ...base, amount_cents: -5 }), CHECK);
});

test('CHECK payments.method rejects BITCOIN', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'payments', {
    invoice_id: 1, amount_cents: 100, method: 'BITCOIN', reference: 'x', received_at: '2026-03-01T00:00:00Z', actor: 'bill1',
  }), CHECK);
});

test('CHECK refunds.amount_cents rejects 0', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'refunds', {
    policy_id: 1, amount_cents: 0, reason: 'x', status: 'PENDING_APPROVAL', requested_by: 'uw1', created_at: '2026-03-01T00:00:00Z',
  }), CHECK);
});

test('CHECK refunds.status rejects VOIDED', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'refunds', {
    policy_id: 1, amount_cents: 100, reason: 'x', status: 'VOIDED', requested_by: 'uw1', created_at: '2026-03-01T00:00:00Z',
  }), CHECK);
});

test('CHECK refunds four-eyes: approved_by equal to requested_by is rejected', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'refunds', {
    policy_id: 1, amount_cents: 100, reason: 'x', status: 'APPROVED', requested_by: 'sup1', approved_by: 'sup1',
    created_at: '2026-03-01T00:00:00Z',
  }), CHECK);
});

test('CHECK payment_plans.installments: 1 and 13 rejected, 2 and 12 accepted', () => {
  const db = world(freshDb());
  const base = { policy_id: 1, installment_cents: 1000, start_date: '2026-03-01', status: 'ACTIVE', created_at: '2026-02-25T00:00:00Z' };
  assert.throws(() => ins(db, 'payment_plans', { ...base, installments: 1 }), CHECK);
  assert.throws(() => ins(db, 'payment_plans', { ...base, installments: 13 }), CHECK);
  ins(db, 'payment_plans', { ...base, installments: 12 });
  assert.equal(count(db, 'payment_plans'), 1);
});

test('CHECK payment_plans.installment_cents rejects 0', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'payment_plans', {
    policy_id: 1, installments: 4, installment_cents: 0, start_date: '2026-03-01', status: 'ACTIVE', created_at: '2026-02-25T00:00:00Z',
  }), CHECK);
});

test('CHECK commissions.rate_bps: 5001 rejected, 5000 accepted', () => {
  const db = world(freshDb());
  const base = { policy_id: 1, producer: 'agent1', amount_cents: 15000, status: 'ACCRUED', created_at: '2026-02-25T00:00:00Z' };
  assert.throws(() => ins(db, 'commissions', { ...base, rate_bps: 5001 }), CHECK);
  ins(db, 'commissions', { ...base, rate_bps: 5000 });
  assert.equal(count(db, 'commissions'), 1);
});

test('CHECK commissions.amount_cents rejects negative and status rejects PENDING', () => {
  const db = world(freshDb());
  const base = { policy_id: 1, producer: 'agent1', rate_bps: 1000, created_at: '2026-02-25T00:00:00Z' };
  assert.throws(() => ins(db, 'commissions', { ...base, amount_cents: -1, status: 'ACCRUED' }), CHECK);
  assert.throws(() => ins(db, 'commissions', { ...base, amount_cents: 1, status: 'PENDING' }), CHECK);
});

// ================================================================ 8. CHECK: reinsurance, documents, tasks, audit, jobs

test('CHECK treaties.share_bps: 0 and 10001 rejected, 1 and 10000 accepted', () => {
  const db = freshDb();
  const base = { treaty_code: 'T', reinsurer: 'R', retention_cents: 0, effective_year: 2026, active: 1 };
  assert.throws(() => ins(db, 'treaties', { ...base, share_bps: 0 }), CHECK);
  assert.throws(() => ins(db, 'treaties', { ...base, share_bps: 10001 }), CHECK);
  ins(db, 'treaties', { ...base, treaty_code: 'A', share_bps: 1 });
  ins(db, 'treaties', { ...base, treaty_code: 'B', share_bps: 10000 });
  assert.equal(count(db, 'treaties'), 2);
});

test('CHECK treaties.retention_cents rejects negative and active rejects 2', () => {
  const db = freshDb();
  const base = { treaty_code: 'T', reinsurer: 'R', share_bps: 100, effective_year: 2026 };
  assert.throws(() => ins(db, 'treaties', { ...base, retention_cents: -1, active: 1 }), CHECK);
  assert.throws(() => ins(db, 'treaties', { ...base, retention_cents: 0, active: 2 }), CHECK);
});

test('CHECK cessions.ceded_premium_cents rejects negative; ceded_limit_cents accepts 0', () => {
  const db = world(freshDb());
  ins(db, 'treaties', { treaty_code: 'T', reinsurer: 'R', share_bps: 100, retention_cents: 0, effective_year: 2026, active: 1 });
  assert.throws(() => ins(db, 'cessions', {
    policy_id: 1, treaty_id: 1, ceded_premium_cents: -1, ceded_limit_cents: 0, created_at: '2026-02-25T00:00:00Z',
  }), CHECK);
  ins(db, 'cessions', { policy_id: 1, treaty_id: 1, ceded_premium_cents: 0, ceded_limit_cents: 0, created_at: '2026-02-25T00:00:00Z' });
  assert.equal(count(db, 'cessions'), 1);
});

function docRow(overrides = {}) {
  return {
    owner_type: 'POLICY',
    owner_id: 1,
    original_name: 'demo-note-1.txt',
    stored_name: `${'a'.repeat(64)}.txt`,
    content_type: 'text/plain',
    size_bytes: 42,
    sha256: 'a'.repeat(64),
    created_by: 'uw1',
    created_at: '2026-02-01T00:00:00Z',
    ...overrides,
  };
}

test('CHECK documents.owner_type rejects BANK', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'documents', docRow({ owner_type: 'BANK' })), CHECK);
});

test('CHECK documents.content_type allows only pdf, text and png', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'documents', docRow({ content_type: 'application/x-msdownload' })), CHECK);
  ins(db, 'documents', docRow({ content_type: 'application/pdf' }));
  assert.equal(count(db, 'documents'), 1);
});

test('CHECK documents.size_bytes rejects 0 and sha256 must be exactly 64 characters', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'documents', docRow({ size_bytes: 0 })), CHECK);
  assert.throws(() => ins(db, 'documents', docRow({ sha256: 'a'.repeat(63) })), CHECK);
});

test('CHECK tasks.status rejects LATER; owner_type and owner_id may be NULL', () => {
  const db = world(freshDb());
  const base = { title: 'x', assigned_to: 'adj1', due_date: '2026-05-01', created_by: 'sup1', created_at: '2026-04-01T00:00:00Z' };
  assert.throws(() => ins(db, 'tasks', { ...base, status: 'LATER' }), CHECK);
  ins(db, 'tasks', { ...base, status: 'OPEN', owner_type: null, owner_id: null });
  assert.equal(count(db, 'tasks'), 1);
});

test('CHECK notifications.read_flag rejects 2 and defaults to 0', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'notifications', { username: 'u', message: 'm', read_flag: 2, created_at: '2026-01-01T00:00:00Z' }), CHECK);
  ins(db, 'notifications', { username: 'u', message: 'm', created_at: '2026-01-01T00:00:00Z' });
  assert.equal(scalar(db, 'SELECT read_flag FROM notifications'), 0);
});

test('CHECK correspondence.owner_type rejects CLAIMANT', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'correspondence', {
    template_code: 'QUOTE_LETTER', owner_type: 'CLAIMANT', owner_id: 1, rendered_subject: 's', rendered_body: 'b',
    created_by: 'agent1', created_at: '2026-02-01T00:00:00Z',
  }), CHECK);
});

test('CHECK audit_log.outcome rejects MAYBE and accepts DENIED and FAILURE', () => {
  const db = freshDb();
  const base = { occurred_at: '2026-01-01T00:00:00Z', actor: 'u', action: 'A', entity_type: 'T', entity_id: '1', detail: 'd' };
  assert.throws(() => ins(db, 'audit_log', { ...base, outcome: 'MAYBE' }), CHECK);
  ins(db, 'audit_log', { ...base, outcome: 'DENIED' });
  ins(db, 'audit_log', { ...base, outcome: 'FAILURE' });
  assert.equal(count(db, 'audit_log'), 2);
});

test('CHECK job_runs.job_name rejects BACKUP', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'job_runs', {
    job_name: 'BACKUP', started_at: '2026-01-01T00:00:00Z', status: 'RUNNING', message: 'm', triggered_by: 'scheduler',
  }), CHECK);
});

test('CHECK job_runs.status rejects PENDING and processed_count rejects negative', () => {
  const db = freshDb();
  const base = { job_name: 'FRAUD', started_at: '2026-01-01T00:00:00Z', message: 'as_of=2026-01-01', triggered_by: 'scheduler' };
  assert.throws(() => ins(db, 'job_runs', { ...base, status: 'PENDING' }), CHECK);
  assert.throws(() => ins(db, 'job_runs', { ...base, status: 'RUNNING', processed_count: -1 }), CHECK);
});

test('job_runs: a RUNNING row may have finished_at NULL and processed_count defaults to 0', () => {
  const db = freshDb();
  ins(db, 'job_runs', {
    job_name: 'FRAUD', started_at: '2026-01-01T00:00:00Z', status: 'RUNNING', message: 'as_of=2026-01-01', triggered_by: 'scheduler',
  });
  assert.equal(scalar(db, 'SELECT processed_count FROM job_runs'), 0);
  assert.equal(scalar(db, 'SELECT finished_at FROM job_runs'), null);
});

test('CHECK lookups.active rejects 2 and defaults to 1', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'lookups', { category: 'X', code: 'Y', label: 'z', active: 2 }), CHECK);
  ins(db, 'lookups', { category: 'X', code: 'Y', label: 'z' });
  assert.equal(scalar(db, "SELECT active FROM lookups WHERE category = 'X'"), 1);
});

// ================================================================ 9. NOT NULL spot checks

test('NOT NULL: customers.customer_no and policies.premium_cents cannot be NULL', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'customers', { ...customerRow(1, null) }), NOTNULL);
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 1, { premium_cents: null })), NOTNULL);
});

test('NOT NULL: claims.loss_date and invoices.due_date cannot be NULL', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claims', claimRow(2, 'C2', 1, 1, { loss_date: null })), NOTNULL);
  assert.throws(() => ins(db, 'invoices', invoiceRow(2, 'I2', 1, { due_date: null })), NOTNULL);
});

// ================================================================ 10. UNIQUE constraints

test('UNIQUE users.username rejects a duplicate', () => {
  const db = freshDb();
  ins(db, 'users', userRow('dup1', 'AGENT'));
  assert.throws(() => ins(db, 'users', userRow('dup1', 'ADJUSTER')), UNIQUE);
});

test('UNIQUE customers.customer_no rejects a duplicate', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'CUST-000001'));
  assert.throws(() => ins(db, 'customers', customerRow(2, 'CUST-000001')), UNIQUE);
});

test('UNIQUE policies.policy_no rejects a duplicate', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  ins(db, 'policies', policyRow(1, 'POL-2026-000001', 1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(2, 'POL-2026-000001', 1, 1)), UNIQUE);
});

test('UNIQUE policies.renewed_from_id: a policy can be renewed only once', () => {
  const db = world(freshDb());
  ins(db, 'policies', policyRow(2, 'POL-2027-000002', 1, 1, { renewed_from_id: 1, term_start: '2027-03-01', term_end: '2028-03-01' }));
  assert.throws(() => ins(db, 'policies', policyRow(3, 'POL-2027-000003', 1, 1,
    { renewed_from_id: 1, term_start: '2027-03-01', term_end: '2028-03-01' })), UNIQUE);
});

test('UNIQUE claims.claim_no rejects a duplicate', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claims', claimRow(2, 'CLM-2026-000001', 1, 1)), UNIQUE);
});

test('UNIQUE invoices.invoice_no rejects a duplicate', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'invoices', invoiceRow(2, 'INV-2026-000001', 1)), UNIQUE);
});

test('UNIQUE cessions (policy_id, treaty_id) rejects a second cession of the same pair', () => {
  const db = world(freshDb());
  ins(db, 'treaties', { treaty_code: 'T', reinsurer: 'R', share_bps: 100, retention_cents: 0, effective_year: 2026, active: 1 });
  const base = { policy_id: 1, treaty_id: 1, ceded_premium_cents: 1, ceded_limit_cents: 1, created_at: '2026-02-25T00:00:00Z' };
  ins(db, 'cessions', base);
  assert.throws(() => ins(db, 'cessions', base), UNIQUE);
});

test('UNIQUE claim_fraud_flags (claim_id, rule_code): same rule twice on one claim is rejected', () => {
  const db = world(freshDb());
  const flag = { claim_id: 1, rule_code: 'FREQUENCY', detail: 'd', created_at: '2026-04-03T00:00:00Z' };
  ins(db, 'claim_fraud_flags', flag);
  assert.throws(() => ins(db, 'claim_fraud_flags', flag), UNIQUE);
});

test('UNIQUE claim_fraud_flags: the same rule on a different claim is accepted', () => {
  const db = world(freshDb());
  ins(db, 'claims', claimRow(2, 'CLM-2026-000002', 1, 1));
  ins(db, 'claim_fraud_flags', { claim_id: 1, rule_code: 'FREQUENCY', detail: 'd', created_at: '2026-04-03T00:00:00Z' });
  ins(db, 'claim_fraud_flags', { claim_id: 2, rule_code: 'FREQUENCY', detail: 'd', created_at: '2026-04-03T00:00:00Z' });
  assert.equal(count(db, 'claim_fraud_flags'), 2);
});

test('UNIQUE policy_endorsements (policy_id, seq) rejects a repeated sequence number', () => {
  const db = world(freshDb());
  const e = { policy_id: 1, seq: 1, description: 'x', premium_delta_cents: 1, created_by: 'agent1', created_at: '2026-03-01T00:00:00Z' };
  ins(db, 'policy_endorsements', e);
  assert.throws(() => ins(db, 'policy_endorsements', e), UNIQUE);
});

test('UNIQUE payment_plans.policy_id: one plan per policy', () => {
  const db = world(freshDb());
  const p = { policy_id: 1, installments: 4, installment_cents: 1000, start_date: '2026-03-01', status: 'ACTIVE', created_at: '2026-02-25T00:00:00Z' };
  ins(db, 'payment_plans', p);
  assert.throws(() => ins(db, 'payment_plans', p), UNIQUE);
});

test('UNIQUE treaties.treaty_code rejects a duplicate', () => {
  const db = freshDb();
  const t = { treaty_code: 'TRT-QS-2026', reinsurer: 'R', share_bps: 100, retention_cents: 0, effective_year: 2026, active: 1 };
  ins(db, 'treaties', t);
  assert.throws(() => ins(db, 'treaties', t), UNIQUE);
});

test('UNIQUE documents.stored_name rejects a duplicate (content-addressed storage)', () => {
  const db = world(freshDb());
  ins(db, 'documents', docRow());
  assert.throws(() => ins(db, 'documents', docRow({ original_name: 'other.txt' })), UNIQUE);
});

test('UNIQUE lookups (category, code) rejects a duplicate pair but allows the same code in another category', () => {
  const db = freshDb();
  // schema.sql already inserted CAUSE/FIRE; a second PAYMENT_METHOD/FIRE is a different key.
  assert.throws(() => ins(db, 'lookups', { category: 'CAUSE', code: 'FIRE', label: 'again' }), UNIQUE);
  ins(db, 'lookups', { category: 'TEST', code: 'FIRE', label: 'ok' });
  assert.equal(count(db, 'lookups', "category = 'TEST'"), 1);
});

test('UNIQUE app_config.config_key (primary key) rejects a duplicate key', () => {
  const db = freshDb();
  ins(db, 'app_config', { config_key: 'K', config_value: 'v1', updated_at: '2026-01-01T00:00:00Z' });
  assert.throws(() => ins(db, 'app_config', { config_key: 'K', config_value: 'v2', updated_at: '2026-01-01T00:00:00Z' }), UNIQUE);
});

test('UNIQUE correspondence_templates primary key: schema.sql reference rows exist and cannot be duplicated', () => {
  const db = freshDb();
  assert.equal(count(db, 'correspondence_templates'), 3);
  assert.throws(() => db.prepare("INSERT INTO correspondence_templates (template_code, subject, body) VALUES ('QUOTE_LETTER', 's', 'b')").run(), UNIQUE);
});

// ================================================================ 11. Foreign keys

test('FK properties.customer_id rejects a customer that does not exist', () => {
  const db = freshDb();
  assert.throws(() => ins(db, 'properties', propertyRow(1, 999)), FK);
});

test('FK policies.property_id rejects a property that does not exist', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 404)), FK);
});

test('FK policies.renewed_from_id rejects a parent policy that does not exist', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'policies', policyRow(2, 'P2', 1, 1, { renewed_from_id: 777 })), FK);
});

test('FK claims.policy_id rejects an unknown policy', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claims', claimRow(2, 'C2', 999, 1)), FK);
});

test('FK payments.invoice_id rejects an unknown invoice', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'payments', {
    invoice_id: 999, amount_cents: 100, method: 'CASH', reference: 'r', received_at: '2026-03-01T00:00:00Z', actor: 'bill1',
  }), FK);
});

test('FK cessions.treaty_id rejects an unknown treaty', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'cessions', {
    policy_id: 1, treaty_id: 42, ceded_premium_cents: 1, ceded_limit_cents: 1, created_at: '2026-02-25T00:00:00Z',
  }), FK);
});

test('FK correspondence.template_code rejects a template that does not exist', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'correspondence', {
    template_code: 'NO_SUCH_TEMPLATE', owner_type: 'POLICY', owner_id: 1, rendered_subject: 's', rendered_body: 'b',
    created_by: 'agent1', created_at: '2026-02-01T00:00:00Z',
  }), FK);
});

test('FK claim_payments.claim_id rejects an unknown claim', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'claim_payments', {
    claim_id: 999, payee: 'p', amount_cents: 100, status: 'PENDING_APPROVAL', requested_by: 'adj1', created_at: '2026-04-03T00:00:00Z',
  }), FK);
});

test('FK refunds.policy_id and commissions.policy_id reject unknown policies', () => {
  const db = world(freshDb());
  assert.throws(() => ins(db, 'refunds', {
    policy_id: 999, amount_cents: 1, reason: 'x', status: 'PENDING_APPROVAL', requested_by: 'uw1', created_at: '2026-03-01T00:00:00Z',
  }), FK);
  assert.throws(() => ins(db, 'commissions', {
    policy_id: 999, producer: 'agent1', rate_bps: 1000, amount_cents: 1, status: 'ACCRUED', created_at: '2026-02-25T00:00:00Z',
  }), FK);
});

test('FK parent cannot be deleted while a child row references it', () => {
  const db = world(freshDb());
  assert.throws(() => db.prepare('DELETE FROM customers WHERE id = 1').run(), FK);
  assert.equal(count(db, 'customers'), 1);
});

test('FK child can be deleted and then its parent can be deleted', () => {
  const db = freshDb();
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  db.prepare('DELETE FROM properties WHERE id = 1').run();
  db.prepare('DELETE FROM customers WHERE id = 1').run();
  assert.equal(count(db, 'customers') + count(db, 'properties'), 0);
});

test('FK control: with foreign_keys explicitly OFF an orphan is accepted, so the ON tests above are meaningful', () => {
  const db = new DatabaseSync(':memory:');
  db.exec('PRAGMA foreign_keys = OFF');
  applyScript(db, SCHEMA_TEXT);
  assert.equal(scalar(db, 'PRAGMA foreign_keys'), 0, 'foreign_keys must be OFF for this control');
  ins(db, 'properties', propertyRow(1, 999));
  assert.equal(count(db, 'properties'), 1);
});

test('FK: node:sqlite connections enable foreign_keys by default in this build (documented, not relied on by the app)', () => {
  const db = new DatabaseSync(':memory:');
  applyScript(db, SCHEMA_TEXT);
  assert.equal(scalar(db, 'PRAGMA foreign_keys'), 1);
});

// ================================================================ 12. Transactions

test('transaction: a failing statement after successful ones, then ROLLBACK, leaves no rows', () => {
  const db = freshDb();
  db.exec('BEGIN');
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  assert.throws(() => ins(db, 'policies', policyRow(1, 'P1', 1, 1, { status: 'BOGUS' })), CHECK);
  db.exec('ROLLBACK');
  assert.equal(count(db, 'customers'), 0);
  assert.equal(count(db, 'properties'), 0);
});

test('transaction: a multi-table write chain that fails at FK time rolls back completely', () => {
  const db = world(freshDb());
  const before = [count(db, 'policies'), count(db, 'invoices'), count(db, 'payments')];
  db.exec('BEGIN');
  ins(db, 'policies', policyRow(2, 'POL-2027-000002', 1, 1, { term_start: '2027-03-01', term_end: '2028-03-01' }));
  ins(db, 'invoices', invoiceRow(2, 'INV-2027-000002', 2));
  assert.throws(() => ins(db, 'payments', {
    invoice_id: 77, amount_cents: 1, method: 'CASH', reference: 'r', received_at: '2027-03-01T00:00:00Z', actor: 'bill1',
  }), FK);
  db.exec('ROLLBACK');
  assert.deepEqual([count(db, 'policies'), count(db, 'invoices'), count(db, 'payments')], before);
});

test('transaction: COMMIT after successful writes persists every row', () => {
  const db = freshDb();
  db.exec('BEGIN');
  ins(db, 'customers', customerRow(1, 'C1'));
  ins(db, 'properties', propertyRow(1, 1));
  db.exec('COMMIT');
  assert.equal(count(db, 'customers') + count(db, 'properties'), 2);
});

test('transaction: SAVEPOINT rollback undoes only the inner work', () => {
  const db = freshDb();
  db.exec('BEGIN');
  ins(db, 'customers', customerRow(1, 'C1'));
  db.exec('SAVEPOINT inner_work');
  ins(db, 'customers', customerRow(2, 'C2'));
  db.exec('ROLLBACK TO inner_work');
  db.exec('RELEASE inner_work');
  db.exec('COMMIT');
  assert.equal(count(db, 'customers'), 1);
});

test('transaction: a UNIQUE violation in the middle of a batch leaves no partial batch when rolled back', () => {
  const db = freshDb();
  db.exec('BEGIN');
  ins(db, 'users', userRow('batch1', 'AGENT'));
  ins(db, 'users', userRow('batch2', 'AGENT'));
  assert.throws(() => ins(db, 'users', userRow('batch1', 'AGENT')), UNIQUE);
  db.exec('ROLLBACK');
  assert.equal(count(db, 'users'), 0);
});

// ================================================================ 13. Indexes and schema objects

const EXPECTED_INDEXES = [
  'idx_customers_name', 'idx_properties_customer', 'idx_policies_customer', 'idx_policies_status_end',
  'idx_referrals_status', 'idx_claims_policy', 'idx_claims_customer', 'idx_claims_status',
  'idx_claim_activities_claim', 'idx_claim_payments_claim', 'idx_invoices_policy', 'idx_invoices_status_due',
  'idx_payments_invoice', 'idx_documents_owner', 'idx_tasks_assignee', 'idx_notifications_user', 'idx_audit_time',
  'idx_audit_entity',
];

test('indexes: every named index in schema.sql exists in sqlite_master', () => {
  const db = freshDb();
  const have = new Set(db.prepare("SELECT name FROM sqlite_master WHERE type = 'index'").all().map((r) => r.name));
  const missing = EXPECTED_INDEXES.filter((n) => !have.has(n));
  assert.deepEqual(missing, [], 'missing indexes');
});

test('indexes: idx_invoices_status_due covers (status, due_date) in that order', () => {
  const db = freshDb();
  const cols = db.prepare('PRAGMA index_info(idx_invoices_status_due)').all().map((r) => r.name);
  assert.deepEqual(cols, ['status', 'due_date']);
});

test('indexes: idx_audit_entity covers (entity_type, entity_id)', () => {
  const db = freshDb();
  const cols = db.prepare('PRAGMA index_info(idx_audit_entity)').all().map((r) => r.name);
  assert.deepEqual(cols, ['entity_type', 'entity_id']);
});

test('tables: exactly the 30 expected tables exist (schema_version included, sqlite internals excluded)', () => {
  const db = freshDb();
  const tables = db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'").all()
    .map((r) => r.name).sort();
  const expected = ['app_config', 'audit_log', 'cessions', 'claim_activities', 'claim_fraud_flags', 'claim_payments',
    'claim_recoveries', 'claim_reserve_history', 'claims', 'commissions', 'correspondence', 'correspondence_templates',
    'customers', 'documents', 'invoices', 'job_runs', 'lookups', 'moratoriums', 'notifications', 'payment_plans',
    'payments', 'policies', 'policy_endorsements', 'properties', 'refunds', 'schema_version', 'tasks', 'treaties',
    'underwriting_referrals', 'users'];
  assert.deepEqual(tables, expected, 'table list');
});

test('schema_version holds exactly one row with version 1', () => {
  const db = freshDb();
  assert.deepEqual(db.prepare('SELECT version FROM schema_version').all(), [{ version: 1 }]);
});

test('reference data: lookups has 14 rows across CAUSE, PAYMENT_METHOD and CONSTRUCTION', () => {
  const db = freshDb();
  assert.equal(count(db, 'lookups'), 14);
  assert.equal(count(db, 'lookups', "category = 'CAUSE'"), 7);
  assert.equal(count(db, 'lookups', "category = 'PAYMENT_METHOD'"), 4);
  assert.equal(count(db, 'lookups', "category = 'CONSTRUCTION'"), 3);
});

test('reference data: the three correspondence templates keep their placeholders', () => {
  const db = freshDb();
  const subjects = db.prepare('SELECT template_code, subject FROM correspondence_templates ORDER BY template_code').all();
  assert.deepEqual(subjects.map((r) => r.template_code), ['CLAIM_ACK', 'INVOICE_REMINDER', 'QUOTE_LETTER']);
  assert.ok(subjects.every((r) => /\{\{\w+\}\}/.test(r.subject)), 'every subject has a placeholder');
});

// ================================================================ 14. Hostile strings and parameterisation

test('hostile string "\'; DROP TABLE users;--" is stored verbatim with parameters and the tables survive', () => {
  const db = world(freshDb());
  const hostile = "'; DROP TABLE users;--";
  ins(db, 'customers', customerRow(2, 'CUST-HOSTILE'));
  db.prepare('UPDATE customers SET full_name = ? WHERE id = 2').run(hostile);
  assert.equal(scalar(db, 'SELECT full_name FROM customers WHERE id = 2'), hostile);
  assert.equal(count(db, 'users'), 7, 'users table must survive');
});

test('hostile strings with quotes, backslashes, percent, emoji and unicode round-trip exactly', () => {
  const db = freshDb();
  const values = ["O'Neal", 'C:\\temp\\x', '100% "quoted"', 'emoji \u{1F3E0}', 'Zoë Ærø', "''", '\u2028 line sep'];
  values.forEach((v, i) => ins(db, 'customers', { ...customerRow(i + 1, `C${i + 1}`), full_name: v }));
  const got = db.prepare('SELECT full_name FROM customers ORDER BY id').all().map((r) => r.full_name);
  assert.deepEqual(got, values);
});

test('SQL literal escaping: a doubled single quote in a literal is stored as one quote', () => {
  const db = freshDb();
  db.exec("INSERT INTO customers (id, customer_no, full_name, address_line, city, region, postal_code, status, created_by, created_at, updated_at) VALUES (1, 'C1', 'O''Brien', '1 Way', 'X', 'Y', '1', 'ACTIVE', 'a', 'now', 'now')");
  assert.equal(scalar(db, 'SELECT full_name FROM customers'), "O'Brien");
});

test('hostile string in a WHERE clause parameter matches nothing and changes nothing', () => {
  const db = world(freshDb());
  const rows = db.prepare('SELECT customer_no FROM customers WHERE customer_no = ?').all("x' OR '1'='1");
  assert.equal(rows.length, 0);
  assert.equal(count(db, 'customers'), 1);
});

test('hostile audit detail containing a newline and a semicolon is stored unchanged', () => {
  const db = freshDb();
  const detail = 'line1\nline2; DELETE FROM audit_log';
  ins(db, 'audit_log', {
    occurred_at: '2026-01-01T00:00:00Z', actor: 'u', action: 'A', entity_type: 'T', entity_id: '1', outcome: 'SUCCESS', detail,
  });
  assert.equal(scalar(db, 'SELECT detail FROM audit_log'), detail);
});

// ================================================================ 15. Seed application

function freshFileDb(label) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), `pi-schema-${label}-`));
  return { dir, file: path.join(dir, 'test.sqlite') };
}

function requireSeedText() {
  if (!fs.existsSync(SEED_PATH)) throw new AssertionError('Resources/seed.sql missing: run node scripts/generate-seed.js');
  return fs.readFileSync(SEED_PATH, 'utf8');
}

const seedTables = ['customers', 'users', 'policies', 'claims', 'invoices', 'audit_log'];

test('seed: applies to a FILE database with FKs ON and no statement is refused', () => {
  const seed = requireSeedText();
  const { dir, file } = freshFileDb('seed');
  try {
    const db = new DatabaseSync(file);
    db.exec('PRAGMA foreign_keys = ON');
    applyScript(db, SCHEMA_TEXT);
    assert.doesNotThrow(() => applyScript(db, seed), 'seed.sql must apply cleanly');
    assert.equal(count(db, 'policies'), 150);
    assert.equal(count(db, 'customers'), 100);
    db.close();
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('seed: the seed file is one transaction (BEGIN TRANSACTION ... COMMIT)', () => {
  const seed = requireSeedText();
  const stmts = splitStatements(seed);
  assert.equal(stmts[0].toUpperCase(), 'BEGIN TRANSACTION');
  assert.equal(stmts[stmts.length - 1].toUpperCase(), 'COMMIT');
});

test('seed: every seeded table is non-empty after application', () => {
  const seed = requireSeedText();
  const db = freshDb();
  applyScript(db, seed);
  for (const t of seedTables) assert.ok(count(db, t) > 0, `${t} is empty`);
});

test('seed: a SECOND application is refused on UNIQUE constraints and the rollback leaves the first copy intact', () => {
  const seed = requireSeedText();
  const { dir, file } = freshFileDb('reseed');
  try {
    const db = new DatabaseSync(file);
    db.exec('PRAGMA foreign_keys = ON');
    applyScript(db, SCHEMA_TEXT);
    applyScript(db, seed);
    const before = seedTables.map((t) => count(db, t));
    let refusal = null;
    try {
      applyScript(db, seed);
    } catch (e) {
      refusal = e;
    }
    // The seed opens a transaction; a failed statement leaves it open, so roll it back explicitly.
    try {
      db.exec('ROLLBACK');
    } catch (e) {
      // no open transaction: nothing to roll back
    }
    assert.ok(refusal, 'second application must fail');
    assert.ok(UNIQUE.test(refusal.message) || /UNIQUE|PRIMARY KEY/.test(refusal.message), `unexpected refusal: ${refusal.message}`);
    assert.deepEqual(seedTables.map((t) => count(db, t)), before, 'row counts changed after refused re-seed');
    db.close();
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('seed: after a refused re-seed the database still passes the foreign key check', () => {
  const seed = requireSeedText();
  const { dir, file } = freshFileDb('fkafter');
  try {
    const db = new DatabaseSync(file);
    db.exec('PRAGMA foreign_keys = ON');
    applyScript(db, SCHEMA_TEXT);
    applyScript(db, seed);
    try {
      applyScript(db, seed);
    } catch (e) {
      // expected
    }
    try {
      db.exec('ROLLBACK');
    } catch (e) {
      // nothing open
    }
    assert.equal(db.prepare('PRAGMA foreign_key_check').all().length, 0);
    db.close();
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('seed: the seeded schema rejects a new user with a weak iteration count (schema gate still active after seed)', () => {
  const seed = requireSeedText();
  const db = freshDb();
  applyScript(db, seed);
  assert.throws(() => ins(db, 'users', { ...userRow('late1', 'AGENT'), hash_iterations: 5000 }), CHECK);
});

// ================================================================ runner

function runAll() {
  let passed = 0;
  const failures = [];
  for (const t of tests) {
    try {
      t.fn();
      passed++;
      console.log(`PASS  ${t.name}`);
    } catch (e) {
      failures.push({ name: t.name, message: e && e.message ? e.message : String(e) });
      console.log(`FAIL  ${t.name}`);
      console.log(`      ${e && e.message ? e.message : String(e)}`);
    }
  }
  console.log('');
  console.log(`schema-tests: ${passed} passed, ${failures.length} failed, ${tests.length} total`);
  if (failures.length > 0) process.exit(1);
}

runAll();
