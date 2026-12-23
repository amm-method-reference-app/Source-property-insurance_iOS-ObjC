#!/usr/bin/env node
'use strict';
/*
 * scripts/loc.js
 *
 * Reproducible line counter for the iOS project. Run: node scripts/loc.js [--json] [--files]
 *   --json   print the result as JSON instead of the table
 *   --files  also list every counted file with its physical/code line numbers
 * Also exports measure() for other scripts: const { measure } = require('./loc.js').
 *
 * Columns: files, physical lines (all lines), code lines (non-blank, not comment-only).
 * Comment handling: ObjC/JS (// and block comments), SQL (-- and block), PowerShell (# and <# #>),
 * plist/xml (<!-- -->). Strings are not parsed, so a "//" inside a string literal counts as a comment
 * line only when the whole line starts with it; that is accepted for a line-count tool.
 */

const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.resolve(__dirname, '..');

const SKIP_DIRS = {
  node_modules: true,
  '.git': true,
  _previous: true,
  '_previous-scaffold': true,
  build: true,
  DerivedData: true,
  '.claude': true,
};

// scripts/out holds generated demo credentials; it is skipped by relative path, never counted or read.
const SKIP_REL = new Set(['scripts/out']);

const APP_DIRS = ['Core', 'Security', 'Services', 'UI', 'App'];

const GROUPS = [
  {
    name: 'OBJC_APP',
    kind: 'objc',
    test: (rel) => /\.(h|m)$/.test(rel) && APP_DIRS.some((d) => rel.startsWith(`${d}/`)),
  },
  {
    name: 'OBJC_TESTS',
    kind: 'objc',
    test: (rel) => /\.(h|m)$/.test(rel) && rel.startsWith('Tests/'),
  },
  {
    name: 'NODE_TESTS',
    kind: 'js',
    test: (rel) => rel === 'scripts/schema-tests.js' || rel === 'scripts/db-check.js',
  },
  {
    name: 'TOOLING',
    kind: 'js',
    test: (rel) => /^scripts\/[^/]+\.js$/.test(rel) && rel !== 'scripts/schema-tests.js' && rel !== 'scripts/db-check.js',
  },
  {
    name: 'SQL',
    kind: 'sql',
    test: (rel) => /^Resources\/[^/]+\.sql$/.test(rel),
  },
  {
    name: 'PLIST_CONFIG',
    kind: 'plain',
    test: (rel) => /\.(plist|json|pbxproj)$/.test(rel) && !rel.startsWith('scripts/out/'),
  },
  {
    name: 'POWERSHELL',
    kind: 'ps1',
    test: (rel) => /\.ps1$/.test(rel),
  },
  {
    name: 'DOCS',
    kind: 'plain',
    test: (rel) => /\.(md|html)$/.test(rel),
  },
];

// Groups that make up the headline totals.
const APP_AND_TESTS = ['OBJC_APP', 'OBJC_TESTS', 'NODE_TESTS'];
const OBJC_ONLY = ['OBJC_APP', 'OBJC_TESTS'];
const NODE_EXECUTED = ['NODE_TESTS', 'TOOLING'];

function walk(dir, acc) {
  let entries;
  try {
    entries = fs.readdirSync(dir, { withFileTypes: true });
  } catch (e) {
    return acc;
  }
  for (const entry of entries) {
    if (SKIP_DIRS[entry.name]) continue;
    const full = path.join(dir, entry.name);
    if (SKIP_REL.has(path.relative(ROOT, full).split(path.sep).join('/'))) continue;
    if (entry.isDirectory()) walk(full, acc);
    else if (entry.isFile()) acc.push(full);
  }
  return acc;
}

function toRel(full) {
  return path.relative(ROOT, full).split(path.sep).join('/');
}

// Splits on CRLF or LF and drops the trailing empty element produced by a final newline.
function splitLines(text) {
  const lines = text.split(/\r?\n/);
  if (lines.length > 0 && lines[lines.length - 1] === '') lines.pop();
  return lines;
}

// C-family: // line comments and /* block */ comments.
function countCStyle(lines) {
  let code = 0;
  let inBlock = false;
  for (const raw of lines) {
    let line = raw;
    let hasCode = false;
    let i = 0;
    while (i < line.length) {
      if (inBlock) {
        const end = line.indexOf('*/', i);
        if (end === -1) {
          i = line.length;
        } else {
          inBlock = false;
          i = end + 2;
        }
        continue;
      }
      if (line.startsWith('//', i)) break;
      if (line.startsWith('/*', i)) {
        inBlock = true;
        i += 2;
        continue;
      }
      if (!/\s/.test(line[i])) hasCode = true;
      i++;
    }
    if (hasCode) code++;
  }
  return code;
}

// SQL: -- line comments and /* block */ comments.
function countSql(lines) {
  let code = 0;
  let inBlock = false;
  for (const raw of lines) {
    let hasCode = false;
    let i = 0;
    while (i < raw.length) {
      if (inBlock) {
        const end = raw.indexOf('*/', i);
        if (end === -1) i = raw.length;
        else {
          inBlock = false;
          i = end + 2;
        }
        continue;
      }
      if (raw.startsWith('--', i)) break;
      if (raw.startsWith('/*', i)) {
        inBlock = true;
        i += 2;
        continue;
      }
      if (!/\s/.test(raw[i])) hasCode = true;
      i++;
    }
    if (hasCode) code++;
  }
  return code;
}

// PowerShell: # line comments and <# #> block comments.
function countPs1(lines) {
  let code = 0;
  let inBlock = false;
  for (const raw of lines) {
    let hasCode = false;
    let i = 0;
    while (i < raw.length) {
      if (inBlock) {
        const end = raw.indexOf('#>', i);
        if (end === -1) i = raw.length;
        else {
          inBlock = false;
          i = end + 2;
        }
        continue;
      }
      if (raw[i] === '#') break;
      if (raw.startsWith('<#', i)) {
        inBlock = true;
        i += 2;
        continue;
      }
      if (!/\s/.test(raw[i])) hasCode = true;
      i++;
    }
    if (hasCode) code++;
  }
  return code;
}

// Plain text (markdown, plist, json): every non-blank line counts; no comment syntax is stripped.
function countPlain(lines) {
  return lines.filter((l) => l.trim() !== '').length;
}

function countFile(full, kind) {
  const text = fs.readFileSync(full, 'utf8');
  const lines = splitLines(text);
  const physical = lines.length;
  let code;
  if (kind === 'objc' || kind === 'js') code = countCStyle(lines);
  else if (kind === 'sql') code = countSql(lines);
  else if (kind === 'ps1') code = countPs1(lines);
  else code = countPlain(lines);
  return { physical, code };
}

function measure(options = {}) {
  const files = walk(ROOT, []).map((full) => ({ full, rel: toRel(full) }));
  const groups = {};
  for (const g of GROUPS) groups[g.name] = { name: g.name, files: 0, physical: 0, code: 0, list: [] };

  for (const f of files) {
    const group = GROUPS.find((g) => g.test(f.rel));
    if (!group) continue;
    const { physical, code } = countFile(f.full, group.kind);
    const bucket = groups[group.name];
    bucket.files++;
    bucket.physical += physical;
    bucket.code += code;
    bucket.list.push({ file: f.rel, physical, code });
  }

  const sum = (names, key) => names.reduce((s, n) => s + groups[n][key], 0);
  const totals = {
    appAndTests: { files: sum(APP_AND_TESTS, 'files'), physical: sum(APP_AND_TESTS, 'physical'), code: sum(APP_AND_TESTS, 'code') },
    objcOnly: { files: sum(OBJC_ONLY, 'files'), physical: sum(OBJC_ONLY, 'physical'), code: sum(OBJC_ONLY, 'code') },
    nodeExecuted: { files: sum(NODE_EXECUTED, 'files'), physical: sum(NODE_EXECUTED, 'physical'), code: sum(NODE_EXECUTED, 'code') },
  };

  const result = {
    root: 'project root',
    groups: GROUPS.map((g) => ({
      name: g.name,
      files: groups[g.name].files,
      physical: groups[g.name].physical,
      code: groups[g.name].code,
      ...(options.files ? { list: groups[g.name].list.sort((a, b) => (a.file < b.file ? -1 : 1)) } : {}),
    })),
    totals,
  };
  return result;
}

function padr(s, n) {
  s = String(s);
  return s.length >= n ? s : s + ' '.repeat(n - s.length);
}

function padl(s, n) {
  s = String(s);
  return s.length >= n ? s : ' '.repeat(n - s.length) + s;
}

function printTable(result, showFiles) {
  const header = `${padr('GROUP', 14)}${padl('FILES', 8)}${padl('PHYSICAL', 11)}${padl('CODE', 10)}`;
  const rule = '-'.repeat(header.length);
  console.log(header);
  console.log(rule);
  for (const g of result.groups) {
    console.log(`${padr(g.name, 14)}${padl(g.files, 8)}${padl(g.physical, 11)}${padl(g.code, 10)}`);
  }
  console.log(rule);
  const t = result.totals;
  const line = (label, v) => `${padr(label, 36)}${padl(v.files, 8)}${padl(v.physical, 11)}${padl(v.code, 10)}`;
  console.log(line('APPLICATION + TESTS', t.appAndTests));
  console.log(line('OBJC only (app + tests)', t.objcOnly));
  console.log(line('Node-executed (tests + tooling)', t.nodeExecuted));
  if (showFiles) {
    for (const g of result.groups) {
      if (!g.list) continue;
      console.log('');
      console.log(`${g.name}:`);
      for (const f of g.list) {
        console.log(`  ${padl(f.code, 6)} ${padl(f.physical, 6)}  ${f.file}`);
      }
    }
  }
  console.log('');
  console.log('Code = non-blank lines that are not comment-only. Physical = all lines.');
}

function main() {
  const args = process.argv.slice(2);
  const asJson = args.includes('--json');
  const showFiles = args.includes('--files');
  const result = measure({ files: showFiles || asJson });
  if (asJson) {
    console.log(JSON.stringify(result, null, 2));
  } else {
    printTable(result, showFiles);
  }
}

if (require.main === module) main();

module.exports = { measure, GROUPS, SKIP_DIRS };
