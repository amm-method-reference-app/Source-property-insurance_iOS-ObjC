#!/usr/bin/env node
'use strict';
/*
 * scripts/static-check.js
 *
 * Static analysis of the Objective-C sources WITHOUT a compiler (this host has no Xcode).
 * It is a heuristic checker, not a substitute for clang: it lexes strings and comments correctly,
 * but it does not run the preprocessor and does not type-check anything.
 *
 * Usage: node scripts/static-check.js [--all] [--verbose]
 *   --all      print every finding (default: at most 40 per level per section)
 *   --verbose  also list the names behind INFO counts (for example extra implemented methods)
 * Exit code: 0 when no section has a FAIL finding, 1 otherwise.
 *
 * Sections:
 *  (a) readable UTF-8, terminated strings/comments, balanced () {} [] outside strings and comments
 *  (b) @interface/@implementation/@protocol vs @end; class declarations; header methods implemented
 *  (c) #import "X.h" resolves (exact case); <framework> imports limited to a whitelist
 *  (d) PI_PERM_* constants declared and defined; PIError code names exist
 *  (e) SQL in string literals: tables, INSERT column lists, UPDATE SET columns exist in schema.sql
 *  (f) SQL assembled with stringWithFormat / appendFormat / string appending / '+'
 *  (g) risky constructs: secret logging, performSelector, eval-like APIs, ATS exceptions, http://,
 *      unsafe C string functions, credentials in NSUserDefaults
 *  (h) APIs newer than the iOS 10.3.1 SDK / iOS 9.0 deployment target
 *  (i) float/double used for money
 *  (j) manual retain/release (ARC-unsafe)
 *  (k) project.pbxproj lists every source/resource and every listed file exists
 *  (l) Info.plist and app.config.plist are well-formed XML property lists
 *  (m) test coverage cross-reference (INFO only)
 * A line may opt out of (f) with the comment "static-check: allow-sql-format <reason>"; it is then reported as INFO.
 */

const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.resolve(__dirname, '..');
const APP_DIRS = ['Core', 'Security', 'Services', 'UI', 'App'];
const TEST_DIR = 'Tests';
const ARGS = process.argv.slice(2);
const SHOW_ALL = ARGS.includes('--all');
const VERBOSE = ARGS.includes('--verbose');
const LIMIT = SHOW_ALL ? Infinity : 40;
const PBXPROJ = path.join(ROOT, 'project', 'PropertyInsurance.xcodeproj', 'project.pbxproj');
const PLISTS = ['Resources/Info.plist', 'Resources/app.config.plist'];
const FRAMEWORK_WHITELIST = new Set(['Foundation', 'UIKit', 'CommonCrypto', 'Security', 'sqlite3', 'XCTest', 'objc/runtime']);
// ISO C standard-library headers are not frameworks; they are reported as INFO instead of failing the whitelist.
const C_STDLIB = new Set(['string', 'stdlib', 'stdint', 'stdbool', 'stddef', 'limits', 'math', 'ctype', 'stdio', 'time', 'errno', 'float', 'assert', 'inttypes']);
const ALLOW_SQL_FORMAT = 'static-check: allow-sql-format';

// ---------------------------------------------------------------- output

const sections = [];

function runSection(id, title, fn, { infoOnly = false } = {}) {
  const s = { id, title, findings: [], infoOnly, notes: [] };
  s.fail = (where, msg) => s.findings.push({ level: 'FAIL', where, msg });
  s.info = (where, msg) => s.findings.push({ level: 'INFO', where, msg });
  s.note = (msg) => s.notes.push(msg);
  try {
    fn(s);
  } catch (e) {
    s.fail('scripts/static-check.js', `section crashed: ${e && e.stack ? e.stack.split('\n').slice(0, 3).join(' | ') : e}`);
  }
  const fails = s.findings.filter((f) => f.level === 'FAIL');
  const infos = s.findings.filter((f) => f.level === 'INFO');
  s.status = fails.length > 0 ? 'FAIL' : infoOnly ? 'INFO' : 'PASS';
  console.log('');
  console.log(`== (${id}) ${title} ==`);
  for (const [level, list] of [['FAIL', fails], ['INFO', infos]]) {
    list.slice(0, LIMIT).forEach((f) => console.log(`${level}  ${f.where}  ${f.msg}`));
    if (list.length > LIMIT) console.log(`${level}  ... ${list.length - LIMIT} more (use --all)`);
  }
  for (const n of s.notes) console.log(`      ${n}`);
  console.log(`RESULT (${id}): ${s.status}  (${fails.length} fail, ${infos.length} info)`);
  sections.push(s);
}

// ---------------------------------------------------------------- files and lexing

function rel(p) {
  return path.relative(ROOT, p).split(path.sep).join('/');
}

function listDir(dir, exts) {
  const full = path.join(ROOT, dir);
  if (!fs.existsSync(full)) return [];
  const out = [];
  (function walk(d) {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const f = path.join(d, e.name);
      if (e.isDirectory()) walk(f);
      else if (exts.some((x) => e.name.endsWith(x))) out.push(f);
    }
  })(full);
  return out.sort();
}

function makeLineOf(text) {
  const starts = [0];
  for (let i = 0; i < text.length; i++) if (text[i] === '\n') starts.push(i + 1);
  return (off) => {
    let lo = 0;
    let hi = starts.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (starts[mid] <= off) lo = mid;
      else hi = mid - 1;
    }
    return lo + 1;
  };
}

// Produces two same-length views of the text: `code` (strings, chars and comments blanked) and
// `noComments` (only comments blanked), plus every string literal with its decoded value.
function lexObjC(text) {
  const code = text.split('');
  const noc = text.split('');
  const strings = [];
  const errors = [];
  const n = text.length;
  const blank = (arr, a, b) => {
    for (let k = a; k < b; k++) if (arr[k] !== '\n' && arr[k] !== '\r') arr[k] = ' ';
  };
  let i = 0;
  while (i < n) {
    const ch = text[i];
    const nx = text[i + 1];
    if (ch === '/' && nx === '/') {
      let j = i;
      while (j < n && text[j] !== '\n') j++;
      blank(code, i, j);
      blank(noc, i, j);
      i = j;
    } else if (ch === '/' && nx === '*') {
      let j = text.indexOf('*/', i + 2);
      if (j === -1) {
        errors.push({ off: i, msg: 'unterminated block comment' });
        j = n;
      } else {
        j += 2;
      }
      blank(code, i, j);
      blank(noc, i, j);
      i = j;
    } else if (ch === '"') {
      const objc = i > 0 && text[i - 1] === '@';
      let j = i + 1;
      let val = '';
      let ok = false;
      while (j < n) {
        const c = text[j];
        if (c === '\\') {
          const e = text[j + 1];
          val += e === 'n' ? '\n' : e === 't' ? '\t' : e === 'r' ? '\r' : e;
          j += 2;
          continue;
        }
        if (c === '"') {
          ok = true;
          j++;
          break;
        }
        if (c === '\n') break;
        val += c;
        j++;
      }
      if (!ok) errors.push({ off: i, msg: 'unterminated string literal' });
      strings.push({ start: objc ? i - 1 : i, end: j, value: val, objc });
      if (objc) code[i - 1] = ' ';
      blank(code, i, j);
      i = j;
    } else if (ch === "'") {
      let j = i + 1;
      while (j < n && text[j] !== "'" && text[j] !== '\n') j += text[j] === '\\' ? 2 : 1;
      if (j < n && text[j] === "'") {
        blank(code, i, j + 1);
        i = j + 1;
      } else {
        i++; // stray apostrophe (for example in #error text): not a char literal
      }
    } else {
      i++;
    }
  }
  return { code: code.join(''), noComments: noc.join(''), strings, errors };
}

// Adjacent literals separated only by whitespace/comments are one C string (ObjC concatenation).
function groupLiterals(lex) {
  const groups = [];
  for (const s of lex.strings) {
    const last = groups[groups.length - 1];
    if (last && lex.code.slice(last.end, s.start).trim() === '') {
      last.end = s.end;
      last.value += s.value;
      last.parts++;
    } else {
      groups.push({ start: s.start, end: s.end, value: s.value, parts: 1 });
    }
  }
  return groups;
}

function loadSource(full) {
  const f = { full, rel: rel(full), isHeader: full.endsWith('.h'), isTest: rel(full).startsWith(`${TEST_DIR}/`) };
  try {
    const buf = fs.readFileSync(full);
    f.text = new TextDecoder('utf-8', { fatal: true }).decode(buf);
    if (f.text.charCodeAt(0) === 0xfeff) {
      f.bom = true;
      f.text = f.text.slice(1);
    }
  } catch (e) {
    f.readError = e.message;
    f.text = '';
  }
  f.lex = lexObjC(f.text);
  f.groups = groupLiterals(f.lex);
  f.lineOf = makeLineOf(f.text);
  f.lines = f.text.split('\n');
  f.at = (off) => `${f.rel}:${f.lineOf(off)}`;
  return f;
}

const SOURCES = [...APP_DIRS, TEST_DIR].flatMap((d) => listDir(d, ['.h', '.m'])).map(loadSource);
const APP_SOURCES = SOURCES.filter((f) => !f.isTest);
const byRel = new Map(SOURCES.map((f) => [f.rel, f]));

function groupAfter(f, off) {
  for (const g of f.groups) {
    if (g.start >= off) return f.lex.code.slice(off, g.start).trim() === '' ? g : null;
  }
  return null;
}

function groupBefore(f, off) {
  let best = null;
  for (const g of f.groups) {
    if (g.end <= off) best = g;
    else break;
  }
  return best && f.lex.code.slice(best.end, off).trim() === '' ? best : null;
}

function matchingParen(code, openIdx) {
  let depth = 0;
  for (let k = openIdx; k < code.length; k++) {
    if (code[k] === '(') depth++;
    else if (code[k] === ')') {
      depth--;
      if (depth === 0) return k;
    }
  }
  return code.length;
}

function hasMarker(f, off, marker) {
  const ln = f.lineOf(off);
  return [ln - 1, ln - 2].some((k) => k >= 0 && f.lines[k] && f.lines[k].includes(marker));
}

// ---------------------------------------------------------------- ObjC structure parsing

function parseBlocks(f) {
  const code = f.lex.code;
  const re = /@(interface|implementation|protocol|end)\b/g;
  const blocks = [];
  const problems = [];
  let open = null;
  let m;
  while ((m = re.exec(code))) {
    const kw = m[1];
    const off = m.index;
    const rest = code.slice(off, off + 600);
    if (kw === 'protocol' && (/^@protocol\s*\(/.test(rest) || /^@protocol\s+[\w\s,]+;/.test(rest))) continue;
    if (kw === 'end') {
      if (!open) {
        problems.push({ off, msg: '@end without an open @interface/@implementation/@protocol' });
        continue;
      }
      open.endOff = off;
      blocks.push(open);
      open = null;
      continue;
    }
    if (open) {
      problems.push({ off, msg: `@${kw} begins before @${open.kind} ${open.name} (line ${f.lineOf(open.startOff)}) reached its @end` });
      open.endOff = off;
      blocks.push(open);
      open = null;
    }
    let hm;
    if (kw === 'interface') {
      hm = /^@interface\s+(\w+)\s*(?:<[^>{]*>\s*)?(?:\(\s*(\w*)\s*\)|:\s*(\w+))?/.exec(rest);
      if (!hm) {
        problems.push({ off, msg: 'could not parse @interface header' });
        continue;
      }
      open = { kind: 'interface', name: hm[1], category: hm[2] === undefined ? null : hm[2], isExtension: hm[2] === '',
        superclass: hm[3] || null, startOff: off, bodyOff: off + hm[0].length, file: f };
    } else if (kw === 'implementation') {
      hm = /^@implementation\s+(\w+)\s*(?:\(\s*(\w+)\s*\))?/.exec(rest);
      if (!hm) {
        problems.push({ off, msg: 'could not parse @implementation header' });
        continue;
      }
      open = { kind: 'implementation', name: hm[1], category: hm[2] || null, startOff: off, bodyOff: off + hm[0].length, file: f };
    } else {
      hm = /^@protocol\s+(\w+)/.exec(rest);
      if (!hm) {
        problems.push({ off, msg: 'could not parse @protocol header' });
        continue;
      }
      open = { kind: 'protocol', name: hm[1], startOff: off, bodyOff: off + hm[0].length, file: f };
    }
  }
  if (open) problems.push({ off: open.startOff, msg: `@${open.kind} ${open.name} has no matching @end` });
  return { blocks, problems };
}

// Selector from a method signature: "- (id)foo:(int)a bar:(id)b NS_X" -> "foo:bar:".
function selectorOf(sig) {
  const s = sig.replace(/^\s*[-+]\s*/, '');
  const unavailable = /NS_UNAVAILABLE|__attribute__\s*\(\(\s*unavailable/.test(s);
  let out = '';
  let depth = 0;
  for (const c of s) {
    if (c === '(') {
      depth++;
      out += ' ';
    } else if (c === ')') {
      depth--;
      out += ' ';
    } else if (depth === 0) {
      out += c;
    }
  }
  const tokens = out.match(/[A-Za-z_]\w*|:/g) || [];
  if (!tokens.includes(':')) return { sel: tokens[0] || '', unavailable };
  const parts = [];
  const isId = (t) => t !== undefined && t !== ':';
  let k = 0;
  while (k < tokens.length) {
    if (tokens[k] === ':') {
      parts.push('');
      k++;
      if (isId(tokens[k])) k++;
    } else if (tokens[k + 1] === ':') {
      parts.push(tokens[k]);
      k += 2;
      if (isId(tokens[k])) k++;
    } else {
      k++;
    }
  }
  return { sel: parts.map((p) => `${p}:`).join(''), unavailable };
}

function interfaceMethods(f, b) {
  const region = f.lex.code.slice(b.bodyOff, b.endOff);
  let depth = 0;
  let r = '';
  for (const c of region) {
    if (c === '{') {
      depth++;
      r += ' ';
    } else if (c === '}') {
      depth--;
      r += ' ';
    } else {
      r += depth > 0 && c !== '\n' ? ' ' : c;
    }
  }
  const out = [];
  const re = /^[ \t]*([-+])[ \t]*\(/gm;
  let m;
  while ((m = re.exec(r))) {
    const start = m.index + m[0].indexOf(m[1]);
    let k = start;
    let pd = 0;
    while (k < r.length) {
      const c = r[k];
      if (c === '(') pd++;
      else if (c === ')') pd--;
      else if (c === ';' && pd === 0) break;
      k++;
    }
    const { sel, unavailable } = selectorOf(r.slice(start, k));
    out.push({ kind: m[1], sel, unavailable, off: b.bodyOff + start });
    re.lastIndex = Math.max(k, re.lastIndex);
  }
  return out;
}

function implementationMethods(f, b) {
  const region = f.lex.code.slice(b.bodyOff, b.endOff);
  const out = [];
  let depth = 0;
  let atLineStart = true;
  let i = 0;
  while (i < region.length) {
    const c = region[i];
    if (c === '\n') {
      atLineStart = true;
      i++;
      continue;
    }
    if (atLineStart && (c === ' ' || c === '\t' || c === '\r')) {
      i++;
      continue;
    }
    if (atLineStart && depth === 0 && (c === '-' || c === '+') && /^[-+][ \t]*\(/.test(region.slice(i, i + 40))) {
      let k = i;
      let pd = 0;
      while (k < region.length) {
        const d = region[k];
        if (d === '(') pd++;
        else if (d === ')') pd--;
        else if ((d === '{' || d === ';') && pd === 0) break;
        k++;
      }
      const { sel } = selectorOf(region.slice(i, k));
      out.push({ kind: c, sel, off: b.bodyOff + i });
      i = k;
      atLineStart = false;
      continue;
    }
    atLineStart = false;
    if (c === '{') depth++;
    else if (c === '}') depth--;
    i++;
  }
  return out;
}

// Top-level C function prototypes in a header (outside @interface/@protocol), e.g. "BOOL PIFoo(int a);".
function headerFunctionPrototypes(f, blocks) {
  const chars = f.lex.code.split('');
  for (const b of blocks) for (let k = b.startOff; k < (b.endOff || chars.length) + 4 && k < chars.length; k++) if (chars[k] !== '\n') chars[k] = ' ';
  const cleaned = chars.join('').split('\n').map((l) => (/^\s*#/.test(l) || /^\s*[A-Z_][A-Z0-9_]*\s*$/.test(l) ? ' '.repeat(l.length) : l)).join('\n');
  const out = [];
  let start = 0;
  let depth = 0;
  for (let i = 0; i < cleaned.length; i++) {
    const c = cleaned[i];
    if (c === '{') depth++;
    else if (c === '}') depth--;
    else if (c === ';' && depth === 0) {
      const stmt = cleaned.slice(start, i);
      const flat = stmt.replace(/\s+/g, ' ').trim();
      const m = /^(?:extern |FOUNDATION_EXPORT |FOUNDATION_EXTERN )?(?:const )?[A-Za-z_]\w*(?: ?<[^>]*>)?[ *]+(?:const )?\**\s*([A-Za-z_]\w*)\s*\(/.exec(flat);
      if (m && !/^(typedef|static|@|enum|struct|union)\b/.test(flat) && !/[=^]/.test(flat.slice(0, flat.indexOf('(')))) {
        const lead = stmt.search(/\S/);
        out.push({ name: m[1], off: start + (lead < 0 ? 0 : lead) });
      }
      start = i + 1;
    }
  }
  return out;
}

function definesFunction(f, name) {
  const code = f.lex.code;
  const re = new RegExp(`\\b${name}\\s*\\(`, 'g');
  let m;
  while ((m = re.exec(code))) {
    let depth = 0;
    for (let k = 0; k < m.index; k++) {
      if (code[k] === '{') depth++;
      else if (code[k] === '}') depth--;
    }
    if (depth !== 0) continue;
    const close = matchingParen(code, m.index + m[0].length - 1);
    const after = code.slice(close + 1, close + 200);
    if (/^\s*(?:__attribute__\s*\(\([^)]*\)\)\s*)*\{/.test(after)) return true;
  }
  return false;
}

const PARSED = new Map(SOURCES.map((f) => [f.rel, parseBlocks(f)]));
const ALL_BLOCKS = [...PARSED.values()].flatMap((p) => p.blocks);

// ---------------------------------------------------------------- (a)

runSection('a', 'Readable sources and balanced delimiters', (s) => {
  if (SOURCES.length === 0) s.fail('-', 'no .h/.m files found under Core, Security, Services, UI, App, Tests');
  const pairs = { ')': '(', ']': '[', '}': '{' };
  for (const f of SOURCES) {
    if (f.readError) {
      s.fail(f.rel, `not readable as UTF-8: ${f.readError}`);
      continue;
    }
    if (f.bom) s.info(f.rel, 'file starts with a UTF-8 BOM');
    for (const e of f.lex.errors) s.fail(f.at(e.off), e.msg);
    const stack = [];
    const code = f.lex.code;
    let bad = null;
    for (let i = 0; i < code.length && !bad; i++) {
      const c = code[i];
      if (c === '(' || c === '[' || c === '{') stack.push({ c, off: i });
      else if (c === ')' || c === ']' || c === '}') {
        const top = stack.pop();
        if (!top) bad = { off: i, msg: `unmatched '${c}'` };
        else if (top.c !== pairs[c]) bad = { off: i, msg: `'${c}' closes '${top.c}' opened at line ${f.lineOf(top.off)}` };
      }
    }
    if (!bad && stack.length) {
      const top = stack[stack.length - 1];
      bad = { off: top.off, msg: `'${top.c}' is never closed (${stack.length} open at end of file)` };
    }
    if (bad) s.fail(f.at(bad.off), bad.msg);
  }
  s.note(`${SOURCES.length} files checked (${SOURCES.filter((f) => f.isHeader).length} headers, ${SOURCES.filter((f) => !f.isHeader).length} implementation files)`);
});

// ---------------------------------------------------------------- (b)

runSection('b', '@interface/@implementation/@end, class declarations, header methods implemented', (s) => {
  for (const f of SOURCES) for (const p of PARSED.get(f.rel).problems) s.fail(f.at(p.off), p.msg);

  const interfaces = ALL_BLOCKS.filter((b) => b.kind === 'interface');
  const impls = ALL_BLOCKS.filter((b) => b.kind === 'implementation');
  const primaryOf = (name) => interfaces.filter((b) => b.name === name && b.category === null);

  for (const im of impls) {
    if (im.file.isHeader) s.fail(im.file.at(im.startOff), `@implementation ${im.name} inside a header`);
    if (im.category) {
      if (!interfaces.some((b) => b.name === im.name && b.category === im.category)) {
        s.fail(im.file.at(im.startOff), `@implementation ${im.name} (${im.category}) has no matching @interface ${im.name} (${im.category})`);
      }
      continue;
    }
    const prim = primaryOf(im.name);
    const visible = prim.filter((b) => b.file.isHeader || b.file === im.file);
    if (visible.length === 0) {
      const ext = interfaces.some((b) => b.name === im.name && b.isExtension);
      s.fail(im.file.at(im.startOff), `@implementation ${im.name} has no primary @interface in a header or in this file${ext ? ' (only a class extension)' : ''}`);
    } else if (!visible.some((b) => b.file.isHeader)) {
      s.info(im.file.at(im.startOff), `${im.name} is declared only inside ${im.file.rel} (file-private class)`);
    }
    if (impls.filter((o) => o.name === im.name && !o.category).length > 1 && impls.find((o) => o.name === im.name && !o.category) === im) {
      s.fail(im.file.at(im.startOff), `class ${im.name} has more than one @implementation`);
    }
  }

  let declared = 0;
  let missing = 0;
  for (const ib of interfaces.filter((b) => b.file.isHeader && !b.isExtension)) {
    const classImpls = impls.filter((b) => b.name === ib.name);
    const methods = interfaceMethods(ib.file, ib);
    if (classImpls.length === 0) {
      if (ib.category === null || methods.length > 0) {
        s.fail(ib.file.at(ib.startOff), `@interface ${ib.name}${ib.category ? ` (${ib.category})` : ''} has no @implementation in any .m`);
      }
      continue;
    }
    const implemented = new Set(classImpls.flatMap((b) => implementationMethods(b.file, b).map((m) => `${m.kind}${m.sel}`)));
    for (const m of methods) {
      declared++;
      if (m.unavailable) continue;
      if (!implemented.has(`${m.kind}${m.sel}`)) {
        missing++;
        s.fail(ib.file.at(m.off), `${m.kind}[${ib.name} ${m.sel}] declared in the header but not implemented`);
      }
    }
  }

  // Extras: implemented but not declared in any header (private helpers, overrides, protocol methods).
  const headerDecl = new Map();
  for (const ib of interfaces.filter((b) => b.file.isHeader)) {
    const set = headerDecl.get(ib.name) || new Set();
    interfaceMethods(ib.file, ib).forEach((m) => set.add(`${m.kind}${m.sel}`));
    headerDecl.set(ib.name, set);
  }
  for (const im of impls) {
    if (!headerDecl.has(im.name)) continue;
    const extra = implementationMethods(im.file, im).filter((m) => !headerDecl.get(im.name).has(`${m.kind}${m.sel}`));
    if (extra.length > 0) {
      const names = extra.map((m) => `${m.kind}${m.sel}`);
      s.info(im.file.at(im.startOff), `${im.name}: ${extra.length} implemented method(s) not in the public header (private, overrides or protocol)${VERBOSE ? `: ${names.join(' ')}` : ''}`);
    }
  }

  // C functions declared in headers must be defined in some .m.
  let protos = 0;
  for (const h of SOURCES.filter((f) => f.isHeader)) {
    for (const p of headerFunctionPrototypes(h, PARSED.get(h.rel).blocks)) {
      protos++;
      if (!SOURCES.some((f) => !f.isHeader && definesFunction(f, p.name))) {
        s.fail(h.at(p.off), `C function ${p.name}() declared in the header but no definition found in any .m`);
      }
    }
  }
  s.note(`${interfaces.length} @interface, ${impls.length} @implementation, ${ALL_BLOCKS.filter((b) => b.kind === 'protocol').length} @protocol blocks; ${declared} header methods checked (${missing} missing); ${protos} header C functions checked`);
});

// ---------------------------------------------------------------- (c)

function existsExactCase(absPath) {
  const r = path.relative(ROOT, absPath);
  if (r.startsWith('..') || path.isAbsolute(r)) return fs.existsSync(absPath);
  let cur = ROOT;
  for (const seg of r.split(path.sep)) {
    let names;
    try {
      names = fs.readdirSync(cur);
    } catch (e) {
      return false;
    }
    if (!names.includes(seg)) return false;
    cur = path.join(cur, seg);
  }
  return true;
}

function frameworkOf(spec) {
  const noExt = spec.replace(/\.h$/, '');
  if (!spec.includes('/')) return noExt;
  const fw = noExt.split('/')[0];
  return fw === 'objc' ? noExt : fw;
}

runSection('c', 'Imports resolve; framework imports limited to the whitelist', (s) => {
  let local = 0;
  let system = 0;
  const allHeaders = SOURCES.filter((f) => f.isHeader);
  for (const f of SOURCES) {
    f.lex.noComments.split('\n').forEach((line, idx) => {
      const where = `${f.rel}:${idx + 1}`;
      const mod = /^\s*@import\s+([\w.]+)\s*;/.exec(line);
      if (mod) {
        system++;
        if (!FRAMEWORK_WHITELIST.has(mod[1].split('.')[0])) s.fail(where, `@import ${mod[1]} is not in the framework whitelist`);
        return;
      }
      const m = /^\s*#\s*(import|include)\s*([<"])([^>"]+)[>"]/.exec(line);
      if (!m) return;
      const spec = m[3];
      if (m[2] === '<') {
        system++;
        const fw = frameworkOf(spec);
        if (/^[a-z]+\.h$/.test(spec) && C_STDLIB.has(fw)) {
          s.info(where, `<${spec}> is an ISO C standard header (not a framework; allowed)`);
          return;
        }
        if (!FRAMEWORK_WHITELIST.has(fw)) s.fail(where, `<${spec}> is not in the whitelist (${[...FRAMEWORK_WHITELIST].join(', ')})`);
        return;
      }
      local++;
      if (spec.endsWith('.m')) s.fail(where, `imports an implementation file "${spec}"`);
      const candidate = path.resolve(path.dirname(f.full), spec);
      if (existsExactCase(candidate)) return;
      if (fs.existsSync(candidate)) {
        s.fail(where, `"${spec}" exists only with different letter case (breaks on case-sensitive file systems)`);
        return;
      }
      if (!spec.includes('/')) {
        const hits = allHeaders.filter((h) => path.basename(h.full) === spec);
        if (hits.length === 1) {
          s.info(where, `"${spec}" is not next to the importing file; resolves to ${hits[0].rel} only through the Xcode header map`);
          return;
        }
      }
      s.fail(where, `"${spec}" does not resolve to a project file`);
    });
  }
  s.note(`${local} local imports and ${system} framework/system imports checked`);
});

// ---------------------------------------------------------------- (d)

runSection('d', 'PI_PERM_* constants and PIError codes', (s) => {
  const permH = byRel.get('Security/PIPermissions.h');
  const permM = byRel.get('Security/PIPermissions.m');
  const errH = byRel.get('Core/PIError.h');
  if (!permH || !permM) s.fail('Security/PIPermissions.h|.m', 'file missing');
  if (!errH) s.fail('Core/PIError.h', 'file missing');
  if (permH && permM) {
    const declared = new Set(permH.lex.code.match(/\bPI_PERM_[A-Z0-9_]+\b/g) || []);
    const defined = new Set();
    const defRe = /NSString\s*\*\s*const\s+(PI_PERM_[A-Z0-9_]+)\s*=/g;
    let m;
    while ((m = defRe.exec(permM.lex.code))) defined.add(m[1]);
    for (const d of declared) if (!defined.has(d)) s.fail(permH.rel, `${d} declared but not defined in PIPermissions.m`);
    for (const d of defined) if (!declared.has(d)) s.fail(permM.rel, `${d} defined but not declared in PIPermissions.h`);
    const usedAnywhere = new Set();
    for (const f of SOURCES) {
      const seen = new Set();
      const re = /\bPI_PERM_[A-Z0-9_]+\b/g;
      while ((m = re.exec(f.lex.code))) {
        const id = m[0];
        if (f !== permH && f !== permM) usedAnywhere.add(id);
        if (seen.has(id)) continue;
        seen.add(id);
        if (!declared.has(id)) s.fail(f.at(m.index), `${id} is not declared in PIPermissions.h`);
        else if (!defined.has(id)) s.fail(f.at(m.index), `${id} is not defined in PIPermissions.m`);
      }
    }
    const unused = [...declared].filter((d) => !usedAnywhere.has(d));
    if (unused.length) s.info(permH.rel, `${unused.length} permission(s) never used outside PIPermissions.*: ${unused.join(', ')}`);
    s.note(`${declared.size} permissions declared, ${defined.size} defined, ${usedAnywhere.size} used outside PIPermissions.*`);
  }
  if (errH) {
    const known = new Set(errH.lex.code.match(/\bPIError\w*\b/g) || []);
    const enumBody = /NS_ENUM\s*\(\s*NSInteger\s*,\s*PIErrorCode\s*\)\s*\{([^}]*)\}/.exec(errH.lex.code);
    const members = enumBody ? enumBody[1].match(/\bPIError\w+\b/g) || [] : [];
    if (!enumBody) s.fail(errH.rel, 'PIErrorCode NS_ENUM not found');
    const used = new Set();
    for (const f of SOURCES) {
      if (f === errH) continue;
      const seen = new Set();
      const re = /\bPIError[A-Z]\w*\b/g;
      let m;
      while ((m = re.exec(f.lex.code))) {
        used.add(m[0]);
        if (seen.has(m[0])) continue;
        seen.add(m[0]);
        if (!known.has(m[0])) s.fail(f.at(m.index), `${m[0]} is not declared in PIError.h`);
      }
    }
    const unusedCodes = members.filter((c) => !used.has(c));
    if (unusedCodes.length) s.info(errH.rel, `error code(s) never used: ${unusedCodes.join(', ')}`);
    s.note(`${members.length} PIErrorCode members: ${members.join(', ')}`);
  }
});

// ---------------------------------------------------------------- (e)

function loadSchema() {
  const { DatabaseSync } = require('node:sqlite');
  const db = new DatabaseSync(':memory:');
  const text = fs.readFileSync(path.join(ROOT, 'Resources', 'schema.sql'), 'utf8');
  let cur = '';
  let inStr = false;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (inStr) {
      cur += ch;
      if (ch === "'") inStr = false;
      continue;
    }
    if (ch === "'") {
      inStr = true;
      cur += ch;
    } else if (ch === '-' && text[i + 1] === '-') {
      while (i < text.length && text[i] !== '\n') i++;
      cur += '\n';
    } else if (ch === ';') {
      if (cur.trim()) db.exec(cur);
      cur = '';
    } else {
      cur += ch;
    }
  }
  if (cur.trim()) db.exec(cur);
  const tables = new Map();
  for (const { name } of db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").all()) {
    tables.set(name, new Set(db.prepare(`PRAGMA table_info(${name})`).all().map((c) => c.name)));
  }
  db.close();
  return tables;
}

function splitTopLevel(text) {
  const out = [];
  let depth = 0;
  let cur = '';
  let inStr = false;
  for (const c of text) {
    if (inStr) {
      cur += c;
      if (c === "'") inStr = false;
      continue;
    }
    if (c === "'") inStr = true;
    if (c === '(') depth++;
    if (c === ')') depth--;
    if (c === ',' && depth === 0) {
      out.push(cur.trim());
      cur = '';
    } else {
      cur += c;
    }
  }
  if (cur.trim()) out.push(cur.trim());
  return out;
}

function balancedGroup(text, openIdx) {
  let depth = 0;
  for (let k = openIdx; k < text.length; k++) {
    if (text[k] === '(') depth++;
    else if (text[k] === ')') {
      depth--;
      if (depth === 0) return text.slice(openIdx + 1, k);
    }
  }
  return null;
}

const SQL_ISH = /\b(SELECT|INSERT|UPDATE|DELETE|REPLACE)\b|\b(FROM|JOIN|INTO)\s+[a-z_]/;
const SYSTEM_TABLES = new Set(['sqlite_master', 'sqlite_schema', 'sqlite_sequence', 'sqlite_temp_master']);
const NOT_TABLES = new Set(['SELECT', 'VALUES', 'SET', 'WHERE', 'OR', 'DEFAULT']);

runSection('e', 'SQL table and column names in string literals exist in schema.sql', (s) => {
  const tables = loadSchema();
  let sqlLiterals = 0;
  let tableRefs = 0;
  let columnRefs = 0;
  let unparsed = 0;
  for (const f of SOURCES) {
    const missingTable = (where, msg) => (f.isTest ? s.info(where, `${msg} (test file: may be intentional)`) : s.fail(where, msg));
    for (const g of f.groups) {
      const v = g.value;
      if (!SQL_ISH.test(v)) continue;
      sqlLiterals++;
      const where = f.at(g.start);
      const local = new Set();
      let m;
      const cteRe = /\bWITH\s+(?:RECURSIVE\s+)?(\w+)\s+AS\b|,\s*(\w+)\s+AS\s*\(/g;
      while ((m = cteRe.exec(v))) local.add(m[1] || m[2]);
      const createRe = /CREATE\s+(?:TEMP\s+|TEMPORARY\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?(\w+)/g;
      while ((m = createRe.exec(v))) local.add(m[1]);
      const refRe = /\b(FROM|INTO|UPDATE|JOIN)\s+([^\s,;()]+)/g;
      while ((m = refRe.exec(v))) {
        const tok = m[2];
        if (NOT_TABLES.has(tok.toUpperCase())) continue;
        if (!/^[A-Za-z_]\w*$/.test(tok)) {
          unparsed++;
          s.info(where, `${m[1]} ${tok}: table name is not a literal identifier (built at run time?)`);
          continue;
        }
        tableRefs++;
        if (tables.has(tok) || SYSTEM_TABLES.has(tok) || local.has(tok) || /^pragma_/.test(tok)) continue;
        missingTable(where, `table "${tok}" (after ${m[1]}) does not exist in schema.sql`);
      }
      const insRe = /\bINSERT\s+(?:OR\s+\w+\s+)?INTO\s+(\w+)\s*/g;
      while ((m = insRe.exec(v))) {
        const table = m[1];
        const after = m.index + m[0].length;
        if (v[after] !== '(') {
          unparsed++;
          s.info(where, `INSERT INTO ${table} without an explicit column list`);
          continue;
        }
        const colText = balancedGroup(v, after);
        if (colText === null) continue;
        const cols = splitTopLevel(colText);
        if (tables.has(table)) {
          for (const c of cols) {
            columnRefs++;
            if (!tables.get(table).has(c)) s.fail(where, `INSERT INTO ${table}: column "${c}" does not exist`);
          }
        }
        const rest = v.slice(after + colText.length + 2);
        const vm = /^\s*VALUES\s*\(/.exec(rest);
        if (vm) {
          const vals = balancedGroup(rest, vm[0].length - 1);
          if (vals !== null) {
            const n = splitTopLevel(vals).length;
            if (n !== cols.length) s.fail(where, `INSERT INTO ${table}: ${cols.length} columns but ${n} values`);
          }
        }
      }
      const updRe = /\bUPDATE\s+(?:OR\s+\w+\s+)?(\w+)\s+SET\s+/g;
      while ((m = updRe.exec(v))) {
        const table = m[1];
        const tail = v.slice(m.index + m[0].length);
        const end = tail.search(/\bWHERE\b/);
        const assigns = splitTopLevel(end === -1 ? tail : tail.slice(0, end));
        if (!tables.has(table)) continue;
        for (const a of assigns) {
          const cm = /^(\w+)\s*=/.exec(a);
          if (!cm) {
            unparsed++;
            s.info(where, `UPDATE ${table} SET: could not parse assignment "${a.slice(0, 40)}"`);
            continue;
          }
          columnRefs++;
          if (!tables.get(table).has(cm[1])) s.fail(where, `UPDATE ${table} SET: column "${cm[1]}" does not exist`);
        }
      }
    }
    const tieRe = /tableIsEmpty:\s*@"(\w+)"/g;
    let tm;
    while ((tm = tieRe.exec(f.lex.noComments))) {
      tableRefs++;
      if (!tables.has(tm[1])) missingTable(f.at(tm.index), `tableIsEmpty: "${tm[1]}" is not a table in schema.sql`);
    }
  }
  s.note(`${tables.size} schema tables; ${sqlLiterals} SQL literals, ${tableRefs} table references and ${columnRefs} column references checked; ${unparsed} not parsed (INFO)`);
});

// ---------------------------------------------------------------- (f)

const SQL_KEYWORDS = /\b(SELECT|INSERT|UPDATE|DELETE)\b|\b(FROM|WHERE|VALUES|JOIN)\s/;

runSection('f', 'SQL assembled by string formatting or concatenation', (s) => {
  let checked = 0;
  for (const f of SOURCES) {
    const re = /\b(stringWithFormat|initWithFormat|stringByAppendingFormat|appendFormat|stringByAppendingString|appendString)\s*:\s*/g;
    let m;
    while ((m = re.exec(f.lex.noComments))) {
      checked++;
      const after = groupAfter(f, m.index + m[0].length);
      const before = /stringByAppending/.test(m[1]) ? groupBefore(f, m.index) : null;
      const hit = [after, before].find((g) => g && SQL_KEYWORDS.test(g.value));
      if (!hit) continue;
      const msg = `${m[1]}: builds SQL text "${hit.value.replace(/\s+/g, ' ').slice(0, 70)}"`;
      if (hasMarker(f, m.index + 1, ALLOW_SQL_FORMAT) || f.lines[f.lineOf(m.index) - 1].includes(ALLOW_SQL_FORMAT)) {
        s.info(f.at(m.index), `${msg} (allowed by ${ALLOW_SQL_FORMAT})`);
      } else {
        s.fail(f.at(m.index), `${msg}; use ? parameters (or mark with "${ALLOW_SQL_FORMAT} <reason>" for constant identifiers)`);
      }
    }
    for (const g of f.groups) {
      if (!SQL_KEYWORDS.test(g.value)) continue;
      const prev = f.lex.code.slice(0, g.start).trimEnd().slice(-1);
      const next = f.lex.code.slice(g.end).trimStart()[0];
      if (prev === '+' || next === '+') s.fail(f.at(g.start), "SQL literal joined with '+'");
    }
  }
  s.note(`${checked} formatting/appending call sites inspected`);
});

// ---------------------------------------------------------------- (g)

runSection('g', 'Risky constructs', (s) => {
  for (const f of SOURCES) {
    const code = f.lex.code;
    let m;
    const logRe = /\bNSLog\s*\(/g;
    while ((m = logRe.exec(code))) {
      const close = matchingParen(code, m.index + m[0].length - 1);
      const stmt = f.lex.noComments.slice(m.index, close + 1);
      if (/pass(word|wd)?\b|password|hash|salt|token|secret|credential/i.test(stmt)) {
        s.fail(f.at(m.index), `NSLog mentions a secret: ${stmt.replace(/\s+/g, ' ').slice(0, 80)}`);
      }
    }
    const checks = [
      [/\bperformSelector\w*:/g, 'performSelector: (selector chosen at run time; ARC cannot reason about it)'],
      [/\b(stringByEvaluatingJavaScriptFromString|evaluateJavaScript|expressionWithFormat|NSSelectorFromString|NSClassFromString|dlopen|dlsym|popen|execv\w*)\s*[:(]/g, 'eval-like or dynamic code execution'],
      [/\b(JSContext|NSTask)\b/g, 'eval-like runtime'],
      [/(?<![\w.])system\s*\(/g, 'system() call'],
      [/\b(strcpy|strcat|sprintf|vsprintf|gets)\s*\(/g, 'unsafe C string function'],
    ];
    for (const [re, what] of checks) {
      while ((m = re.exec(code))) s.fail(f.at(m.index), `${what}: ${m[0].replace(/\s+/g, '')}`);
    }
    for (const g of f.groups) {
      const hm = /http:\/\/[^\s"]*/i.exec(g.value);
      if (hm) s.fail(f.at(g.start), `cleartext URL ${hm[0].slice(0, 60)}`);
    }
    const defaultsVars = new Set();
    const dv = /(\w+)\s*=\s*\[\s*NSUserDefaults\s+standardUserDefaults\s*\]/g;
    while ((m = dv.exec(code))) defaultsVars.add(m[1]);
    const nc = f.lex.noComments;
    let start = 0;
    for (let i = 0; i <= nc.length; i++) {
      if (i < nc.length && nc[i] !== ';') continue;
      const stmt = nc.slice(start, i);
      const usesDefaults = /NSUserDefaults|standardUserDefaults/.test(stmt) || [...defaultsVars].some((v) => new RegExp(`\\[\\s*${v}\\s+set`).test(stmt));
      if (usesDefaults && /\bset(Object|Value|Bool|Integer|URL)\s*:/.test(stmt) && /password|passwd|token|hash|salt|credential|secret|session/i.test(stmt)) {
        s.fail(f.at(start + stmt.search(/\S|$/)), `credential-like value stored in NSUserDefaults: ${stmt.replace(/\s+/g, ' ').trim().slice(0, 80)}`);
      }
      start = i + 1;
    }
  }
  for (const p of PLISTS) {
    const full = path.join(ROOT, p);
    if (!fs.existsSync(full)) continue;
    const lines = fs.readFileSync(full, 'utf8').split(/\r?\n/);
    lines.forEach((line, idx) => {
      if (/NSAllowsArbitraryLoads|NSExceptionAllowsInsecureHTTPLoads|NSAllowsArbitraryLoadsInWebContent/.test(line)) {
        s.fail(`${p}:${idx + 1}`, `App Transport Security exception: ${line.trim()}`);
      }
      if (/http:\/\//i.test(line) && !/<!DOCTYPE/i.test(line)) s.fail(`${p}:${idx + 1}`, `cleartext URL: ${line.trim().slice(0, 80)}`);
    });
  }
  s.note('checked: secret-bearing NSLog, performSelector, eval-like APIs, system(), unsafe C string functions, http:// literals, ATS exceptions in plists, credentials in NSUserDefaults');
});

// ---------------------------------------------------------------- (h)

// [pattern, what, level]. Deployment target is iOS 9.0; the SDK is iOS 10.3.1 (Xcode 8.3.3).
const NEWER_APIS = [
  [/@available\s*\(/g, '@available needs Xcode 9 (not in Xcode 8.3.3 clang)', 'FAIL'],
  [/\b__builtin_available\b/g, '__builtin_available needs Xcode 9', 'FAIL'],
  [/\bNSISO8601DateFormatter\b/g, 'NSISO8601DateFormatter is iOS 10.0+ (deployment target 9.0)', 'FAIL'],
  [/\bos_log\w*\b/g, 'os_log is iOS 10.0+ (deployment target 9.0)', 'FAIL'],
  [/\bos_signpost\w*\b/g, 'os_signpost is iOS 12.0+', 'FAIL'],
  [/\bUN(UserNotificationCenter|MutableNotificationContent|NotificationRequest|TimeIntervalNotificationTrigger)\b/g, 'UserNotifications is iOS 10.0+', 'FAIL'],
  [/\bUIGraphicsImageRenderer\w*\b/g, 'UIGraphicsImageRenderer is iOS 10.0+', 'FAIL'],
  [/\bUIViewPropertyAnimator\b/g, 'UIViewPropertyAnimator is iOS 10.0+', 'FAIL'],
  [/\bUI(Impact|Selection|Notification)FeedbackGenerator\b/g, 'feedback generators are iOS 10.0+', 'FAIL'],
  [/\bNSPersistentContainer\b/g, 'NSPersistentContainer is iOS 10.0+', 'FAIL'],
  [/\b(NSDateInterval|NSMeasurement|NSUnit\w*)\b/g, 'NSDateInterval/NSMeasurement/NSUnit are iOS 10.0+', 'FAIL'],
  [/\bSecKeyCreate(RandomKey|Signature|EncryptedData|DecryptedData)\b/g, 'SecKeyCreate* (new key API) is iOS 10.0+', 'FAIL'],
  [/openURL:[^\]]*options:/g, 'openURL:options:completionHandler: is iOS 10.0+', 'FAIL'],
  [/\b(?:tableView|scrollView|collectionView)\.refreshControl\b/g, 'UIScrollView.refreshControl is iOS 10.0+ (UITableViewController.refreshControl, used as self.refreshControl, is iOS 6+ and is allowed)', 'FAIL'],
  [/\btextContentType\b|\bUITextContentType\w*\b/g, 'textContentType is iOS 10.0+ (Username/Password values iOS 11.0+)', 'FAIL'],
  [/\badjustsFontForContentSizeCategory\b/g, 'adjustsFontForContentSizeCategory is iOS 10.0+', 'FAIL'],
  [/\bprefetchDataSource\b|\bUITableViewDataSourcePrefetching\b/g, 'prefetching is iOS 10.0+', 'FAIL'],
  [/\bdispatch_assert_queue\b/g, 'dispatch_assert_queue is iOS 10.0+', 'FAIL'],
  [/\bUIAccessibilityCustomRotor\b|\bNSURLSessionTaskMetrics\b/g, 'iOS 10.0+ API', 'FAIL'],
  [/safeArea(Insets|LayoutGuide)\b|SafeAreaInsets\b/g, 'safe area API is iOS 11.0+ (not in the iOS 10.3.1 SDK)', 'FAIL'],
  [/\b(prefersLargeTitles|largeTitleDisplayMode)\b/g, 'large titles are iOS 11.0+', 'FAIL'],
  [/\b(UIFontMetrics|NSDirectionalEdgeInsets|UIContextualAction|UISwipeActionsConfiguration|UIDragInteraction|UIDropInteraction)\b/g, 'iOS 11.0+ API (not in the iOS 10.3.1 SDK)', 'FAIL'],
  [/\bcolorNamed:/g, 'colorNamed: is iOS 11.0+', 'FAIL'],
  [/\bNS_ERROR_ENUM\b/g, 'NS_ERROR_ENUM comes with the Xcode 9 SDK', 'FAIL'],
  [/\b(UIScene|UIWindowScene|UISceneSession)\b/g, 'scenes are iOS 13.0+', 'FAIL'],
  [/\b(systemBackgroundColor|secondarySystemBackgroundColor|labelColor|secondaryLabelColor|systemImageNamed|overrideUserInterfaceStyle)\b/g, 'iOS 13.0+ API', 'FAIL'],
  [/\b(UICollectionViewCompositionalLayout|UITableViewDiffableDataSource|UICollectionViewDiffableDataSource|UIContextMenuConfiguration)\b/g, 'iOS 13.0+ API', 'FAIL'],
  [/\bAPI_AVAILABLE\b|\bAPI_UNAVAILABLE\b/g, 'API_AVAILABLE macro: verify it exists in the iOS 10.3.1 SDK headers', 'INFO'],
];

runSection('h', 'APIs newer than the iOS 10.3.1 SDK or the iOS 9.0 deployment target', (s) => {
  let stack = 0;
  for (const f of SOURCES) {
    for (const [re, what, level] of NEWER_APIS) {
      re.lastIndex = 0;
      let m;
      while ((m = re.exec(f.lex.code))) (level === 'FAIL' ? s.fail : s.info)(f.at(m.index), `${m[0].trim()}: ${what}`);
    }
    stack += (f.lex.code.match(/\bUIStackView\b/g) || []).length;
  }
  s.note(`UIStackView (iOS 9.0) is allowed: ${stack} use(s). Watch-list entries: ${NEWER_APIS.length}.`);
});

// ---------------------------------------------------------------- (i)

const MONEY_NAME = /cents|premium|amount|price|balance|money|reserve|deductible|refund|commission/i;

runSection('i', 'Floating point used for money', (s) => {
  let divisions = 0;
  for (const f of SOURCES) {
    let m;
    const varRe = /\b(float|double|CGFloat|Float32|Float64|long\s+double)\b[\s*]+(?:const\s+)?([A-Za-z_]\w*)/g;
    while ((m = varRe.exec(f.lex.code))) {
      if (MONEY_NAME.test(m[2])) s.fail(f.at(m.index), `${m[1]} ${m[2]}: money must be int64_t cents`);
    }
    const retRe = /^[ \t]*[-+]\s*\(\s*(float|double|CGFloat)\s*\)\s*(\w+)/gm;
    while ((m = retRe.exec(f.lex.code))) {
      if (MONEY_NAME.test(m[2])) s.fail(f.at(m.index), `method ${m[2]} returns ${m[1]}: money must be int64_t cents`);
    }
    const valRe = /(cents|premium|amount|balance|reserve)\w*"?\s*\]*\s*(doubleValue|floatValue)\b/gi;
    while ((m = valRe.exec(f.lex.noComments))) s.fail(f.at(m.index), `${m[0].replace(/\s+/g, ' ')}: money converted to floating point`);
    const div = f.lex.code.match(/\/\s*100\.0\b/g);
    if (div) {
      divisions += div.length;
      s.info(f.rel, `${div.length} division(s) by 100.0 (display formatting? confirm the value is not stored or summed)`);
    }
  }
  s.note(`${divisions} "/ 100.0" expressions reported as INFO`);
});

// ---------------------------------------------------------------- (j)

runSection('j', 'Manual memory management under ARC', (s) => {
  for (const f of SOURCES) {
    const checks = [
      [/\[\s*[^\[\];]+?\s+(retain|release|autorelease|retainCount)\s*\]/g, 'manual retain/release message (illegal under ARC)'],
      [/\[\s*super\s+dealloc\s*\]/g, '[super dealloc] (illegal under ARC)'],
      [/\bNSAutoreleasePool\b/g, 'NSAutoreleasePool (use @autoreleasepool)'],
      [/\b(NSDeallocateObject|objc_retain|objc_release|objc_autorelease)\b/g, 'runtime retain/release call'],
    ];
    for (const [re, what] of checks) {
      let m;
      while ((m = re.exec(f.lex.code))) s.fail(f.at(m.index), `${what}: ${m[0].replace(/\s+/g, ' ').slice(0, 60)}`);
    }
    const bridged = (f.lex.code.match(/\b(__bridge_retained|__bridge_transfer|CFBridgingRetain|CFBridgingRelease)\b/g) || []).length;
    if (bridged) s.info(f.rel, `${bridged} ownership-transferring bridge cast(s): verify each has a matching release`);
  }
});

// ---------------------------------------------------------------- (k)

function parseOpenStep(text) {
  let i = 0;
  const err = (msg) => new Error(`${msg} at offset ${i}`);
  function ws() {
    for (;;) {
      while (i < text.length && /\s/.test(text[i])) i++;
      if (text.startsWith('/*', i)) {
        const j = text.indexOf('*/', i + 2);
        if (j < 0) throw err('unterminated comment');
        i = j + 2;
      } else if (text.startsWith('//', i)) {
        while (i < text.length && text[i] !== '\n') i++;
      } else {
        return;
      }
    }
  }
  function scalar() {
    ws();
    if (text[i] === '"') {
      let j = i + 1;
      let out = '';
      while (j < text.length && text[j] !== '"') {
        if (text[j] === '\\') {
          const e = text[j + 1];
          out += e === 'n' ? '\n' : e === 't' ? '\t' : e;
          j += 2;
        } else {
          out += text[j++];
        }
      }
      if (j >= text.length) throw err('unterminated string');
      i = j + 1;
      return out;
    }
    const m = /^[A-Za-z0-9_$/.:\-+]+/.exec(text.slice(i, i + 512));
    if (!m) throw err(`unexpected character ${JSON.stringify(text[i])}`);
    i += m[0].length;
    return m[0];
  }
  function value() {
    ws();
    if (text[i] === '{') {
      i++;
      const obj = {};
      for (;;) {
        ws();
        if (text[i] === '}') {
          i++;
          return obj;
        }
        const k = scalar();
        ws();
        if (text[i] !== '=') throw err(`expected = after key ${k}`);
        i++;
        obj[k] = value();
        ws();
        if (text[i] !== ';') throw err(`expected ; after value of ${k}`);
        i++;
      }
    }
    if (text[i] === '(') {
      i++;
      const arr = [];
      for (;;) {
        ws();
        if (text[i] === ')') {
          i++;
          return arr;
        }
        arr.push(value());
        ws();
        if (text[i] === ',') i++;
        else if (text[i] !== ')') throw err('expected , or ) in array');
      }
    }
    return scalar();
  }
  const root = value();
  ws();
  if (i < text.length) throw err('trailing content');
  return root;
}

runSection('k', 'Xcode project lists every source and every listed file exists', (s) => {
  if (!fs.existsSync(PBXPROJ)) {
    s.info(rel(PBXPROJ), 'not present (run node scripts/gen-xcodeproj.js)');
    return;
  }
  const text = fs.readFileSync(PBXPROJ, 'utf8');
  if (!text.startsWith('// !$*UTF8*$!')) s.fail(rel(PBXPROJ), 'first line must be // !$*UTF8*$!');
  let root;
  try {
    root = parseOpenStep(text);
  } catch (e) {
    s.fail(rel(PBXPROJ), `does not parse as an OpenStep property list: ${e.message}`);
    return;
  }
  const objects = root.objects || {};
  const project = objects[root.rootObject];
  if (!project || project.isa !== 'PBXProject') {
    s.fail(rel(PBXPROJ), 'rootObject is not a PBXProject');
    return;
  }
  for (const [id, o] of Object.entries(objects)) {
    if (!/^[0-9A-F]{24}$/.test(id)) s.fail(rel(PBXPROJ), `object id ${id} is not 24 upper-case hex digits`);
    for (const [k, v] of Object.entries(o)) {
      const refs = Array.isArray(v) ? v : [v];
      for (const r of refs) {
        if (typeof r === 'string' && /^[0-9A-F]{24}$/.test(r) && !objects[r]) s.fail(rel(PBXPROJ), `${o.isa} ${id}.${k} references missing object ${r}`);
      }
    }
  }
  const projectDir = path.resolve(path.dirname(PBXPROJ), '..', project.projectDirPath || '');
  const fileRefs = new Map();
  (function walkGroup(id, parentDir) {
    const g = objects[id];
    if (!g) return;
    let dir = null;
    if (g.sourceTree === '<group>') dir = parentDir === null ? null : path.resolve(parentDir, g.path || '');
    else if (g.sourceTree === 'SOURCE_ROOT') dir = path.resolve(projectDir, g.path || '');
    else if (g.sourceTree === '<absolute>') dir = g.path;
    if (g.isa === 'PBXFileReference') {
      fileRefs.set(id, { ref: g, full: dir });
      return;
    }
    for (const c of g.children || []) walkGroup(c, dir);
  })(project.mainGroup, projectDir);

  const listed = new Map();
  for (const [id, { ref, full }] of fileRefs) {
    if (full === null) continue; // SDK, developer or build-product references
    const r = rel(full);
    listed.set(r, id);
    if (!existsExactCase(full)) s.fail(rel(PBXPROJ), `file reference ${ref.path} -> ${r} does not exist (exact case)`);
  }
  const want = [
    ...SOURCES.map((f) => f.rel),
    ...['Resources/schema.sql', 'Resources/seed.sql', 'Resources/app.config.plist', 'Resources/Info.plist'].filter((p) => fs.existsSync(path.join(ROOT, p))),
  ];
  for (const w of want) if (!listed.has(w)) s.fail(rel(PBXPROJ), `${w} is not referenced by the project`);

  const targets = (project.targets || []).map((t) => objects[t]).filter(Boolean);
  const phaseFiles = (t, isa) => (t.buildPhases || []).map((p) => objects[p]).filter((p) => p && p.isa === isa)
    .flatMap((p) => p.files || []).map((b) => objects[b] && objects[b].fileRef).filter(Boolean);
  const app = targets.find((t) => t.productType === 'com.apple.product-type.application');
  const tests = targets.find((t) => t.productType === 'com.apple.product-type.bundle.unit-test');
  if (!app) s.fail(rel(PBXPROJ), 'no application target');
  if (!tests) s.fail(rel(PBXPROJ), 'no unit-test target');
  const check = (t, files, isa, label) => {
    if (!t) return;
    const inPhase = new Set(phaseFiles(t, isa));
    for (const r of files) {
      const id = listed.get(r);
      if (id && !inPhase.has(id)) s.fail(rel(PBXPROJ), `${r} is not in the ${label} of target ${t.name}`);
    }
  };
  const resources = ['Resources/schema.sql', 'Resources/seed.sql', 'Resources/app.config.plist'].filter((p) => fs.existsSync(path.join(ROOT, p)));
  check(app, APP_SOURCES.filter((f) => !f.isHeader).map((f) => f.rel), 'PBXSourcesBuildPhase', 'Sources phase');
  check(tests, SOURCES.filter((f) => f.isTest && !f.isHeader).map((f) => f.rel), 'PBXSourcesBuildPhase', 'Sources phase');
  check(app, resources, 'PBXResourcesBuildPhase', 'Resources phase');
  check(tests, resources, 'PBXResourcesBuildPhase', 'Resources phase');
  if (app && phaseFiles(app, 'PBXResourcesBuildPhase').includes(listed.get('Resources/Info.plist'))) {
    s.fail(rel(PBXPROJ), 'Info.plist must not be copied as a resource');
  }
  s.note(`objectVersion ${root.objectVersion}; ${Object.keys(objects).length} objects; ${fileRefs.size} file references; targets: ${targets.map((t) => t.name).join(', ')}`);
});

// ---------------------------------------------------------------- (l)

function parseXml(text) {
  let i = text.charCodeAt(0) === 0xfeff ? 1 : 0;
  const lineOf = makeLineOf(text);
  const stack = [];
  let root = null;
  const fail = (msg, off = i) => {
    throw new Error(`line ${lineOf(off)}: ${msg}`);
  };
  while (i < text.length) {
    if (text.startsWith('<?', i)) {
      const j = text.indexOf('?>', i);
      if (j < 0) fail('unterminated processing instruction');
      i = j + 2;
    } else if (text.startsWith('<!--', i)) {
      const j = text.indexOf('-->', i + 4);
      if (j < 0) fail('unterminated comment');
      i = j + 3;
    } else if (text.startsWith('<!DOCTYPE', i)) {
      const j = text.indexOf('>', i);
      if (j < 0) fail('unterminated DOCTYPE');
      i = j + 1;
    } else if (text.startsWith('<![CDATA[', i)) {
      const j = text.indexOf(']]>', i);
      if (j < 0) fail('unterminated CDATA');
      if (stack.length) stack[stack.length - 1].text += text.slice(i + 9, j);
      i = j + 3;
    } else if (text[i] === '<') {
      const j = text.indexOf('>', i);
      if (j < 0) fail('unterminated tag');
      const raw = text.slice(i + 1, j);
      const tagOff = i;
      i = j + 1;
      if (raw.startsWith('/')) {
        const name = raw.slice(1).trim();
        const top = stack.pop();
        if (!top) fail(`closing </${name}> without an open element`, tagOff);
        if (top.name !== name) fail(`</${name}> closes <${top.name}> opened at line ${top.line}`, tagOff);
        continue;
      }
      const selfClose = raw.endsWith('/');
      const body = selfClose ? raw.slice(0, -1) : raw;
      const m = /^([A-Za-z_][\w.\-:]*)((?:\s+[A-Za-z_][\w.\-:]*\s*=\s*(?:"[^"]*"|'[^']*'))*)\s*$/.exec(body);
      if (!m) fail(`malformed tag <${raw.slice(0, 30)}>`, tagOff);
      const el = { name: m[1], children: [], text: '', line: lineOf(tagOff) };
      if (stack.length) stack[stack.length - 1].children.push(el);
      else if (root) fail('more than one root element', tagOff);
      else root = el;
      if (!selfClose) stack.push(el);
    } else {
      const j = text.indexOf('<', i);
      const end = j < 0 ? text.length : j;
      const t = text.slice(i, end);
      const bad = /&(?!(amp|lt|gt|quot|apos|#\d+|#x[0-9a-fA-F]+);)/.exec(t);
      if (bad) fail('bare & (use &amp;)', i + bad.index);
      if (stack.length) {
        stack[stack.length - 1].text += t.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&amp;/g, '&');
      } else if (t.trim()) {
        fail('text outside the root element', i);
      }
      i = end;
    }
  }
  if (stack.length) fail(`<${stack[stack.length - 1].name}> opened at line ${stack[stack.length - 1].line} is never closed`);
  if (!root) fail('no root element');
  return root;
}

function validatePlistValue(el, errors, where) {
  const leaf = () => {
    if (el.children.length) errors.push(`${where}: <${el.name}> (line ${el.line}) must not contain elements`);
  };
  switch (el.name) {
    case 'dict': {
      const keys = new Set();
      if (el.text.trim()) errors.push(`${where}: stray text in <dict> (line ${el.line})`);
      for (let k = 0; k < el.children.length; k += 2) {
        const key = el.children[k];
        const val = el.children[k + 1];
        if (key.name !== 'key') {
          errors.push(`${where}: expected <key> at line ${key.line}, found <${key.name}>`);
          return;
        }
        if (!key.text.trim()) errors.push(`${where}: empty <key> at line ${key.line}`);
        if (keys.has(key.text)) errors.push(`${where}: duplicate key "${key.text}" at line ${key.line}`);
        keys.add(key.text);
        if (!val) {
          errors.push(`${where}: key "${key.text}" has no value`);
          return;
        }
        validatePlistValue(val, errors, `${where}/${key.text}`);
      }
      break;
    }
    case 'array':
      if (el.text.trim()) errors.push(`${where}: stray text in <array> (line ${el.line})`);
      el.children.forEach((c, idx) => validatePlistValue(c, errors, `${where}[${idx}]`));
      break;
    case 'string':
      leaf();
      break;
    case 'integer':
      leaf();
      if (!/^\s*[+-]?\d+\s*$/.test(el.text)) errors.push(`${where}: <integer> "${el.text}" is not an integer`);
      break;
    case 'real':
      leaf();
      if (!/^\s*[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\s*$/.test(el.text)) errors.push(`${where}: <real> "${el.text}" is not a number`);
      break;
    case 'true':
    case 'false':
      leaf();
      if (el.text.trim()) errors.push(`${where}: <${el.name}/> must be empty`);
      break;
    case 'date':
      leaf();
      if (!/^\s*\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\s*$/.test(el.text)) errors.push(`${where}: <date> "${el.text}" is not ISO 8601 UTC`);
      break;
    case 'data':
      leaf();
      if (!/^[A-Za-z0-9+/=\s]*$/.test(el.text)) errors.push(`${where}: <data> is not base64`);
      break;
    default:
      errors.push(`${where}: <${el.name}> (line ${el.line}) is not a property-list element`);
  }
}

runSection('l', 'Property lists are well-formed XML plists', (s) => {
  for (const p of PLISTS) {
    const full = path.join(ROOT, p);
    if (!fs.existsSync(full)) {
      s.fail(p, 'missing');
      continue;
    }
    let root;
    try {
      root = parseXml(fs.readFileSync(full, 'utf8'));
    } catch (e) {
      s.fail(p, `not well-formed XML: ${e.message}`);
      continue;
    }
    if (root.name !== 'plist') {
      s.fail(p, `root element is <${root.name}>, expected <plist>`);
      continue;
    }
    if (root.children.length !== 1) {
      s.fail(p, `<plist> must contain exactly one value (found ${root.children.length})`);
      continue;
    }
    const errors = [];
    validatePlistValue(root.children[0], errors, p);
    errors.forEach((e) => s.fail(p, e));
    const top = root.children[0];
    if (top.name === 'dict') {
      const keys = top.children.filter((c, idx) => idx % 2 === 0).map((c) => c.text);
      s.info(p, `${keys.length} top-level keys: ${keys.join(', ')}`);
      if (p.endsWith('Info.plist')) {
        const required = ['CFBundleIdentifier', 'CFBundleExecutable', 'CFBundlePackageType', 'CFBundleShortVersionString', 'CFBundleVersion'];
        const absent = required.filter((k) => !keys.includes(k));
        if (absent.length) s.info(p, `common Info.plist keys not present: ${absent.join(', ')}`);
      }
    }
  }
});

// ---------------------------------------------------------------- (m)

runSection('m', 'Public service methods referenced by at least one test', (s) => {
  const headers = SOURCES.filter((f) => f.isHeader && (f.rel.startsWith('Services/') || f.rel === 'Security/PIAuthService.h'));
  const testCode = SOURCES.filter((f) => f.isTest && !f.isHeader).map((f) => f.lex.code).join('\n');
  let total = 0;
  const untested = [];
  for (const h of headers) {
    for (const b of PARSED.get(h.rel).blocks.filter((x) => x.kind === 'interface')) {
      for (const m of interfaceMethods(h, b)) {
        if (m.unavailable || !m.sel) continue;
        total++;
        const first = m.sel.split(':')[0];
        const re = m.sel.includes(':') ? new RegExp(`\\b${first}\\s*:`) : new RegExp(`\\b${first}\\b`);
        if (!re.test(testCode)) untested.push({ where: h.at(m.off), name: `${m.kind}[${b.name} ${m.sel}]` });
      }
    }
  }
  for (const u of untested) s.info(u.where, `${u.name} is not referenced in Tests/*.m`);
  s.note(`${total} public service methods; ${total - untested.length} referenced by tests; ${untested.length} untested`);
}, { infoOnly: true });

// ---------------------------------------------------------------- summary

console.log('');
console.log('== Summary ==');
for (const s of sections) {
  const fails = s.findings.filter((f) => f.level === 'FAIL').length;
  const infos = s.findings.filter((f) => f.level === 'INFO').length;
  console.log(`  (${s.id}) ${s.status.padEnd(4)}  fail=${String(fails).padStart(3)}  info=${String(infos).padStart(3)}  ${s.title}`);
}
const failed = sections.filter((s) => s.status === 'FAIL');
console.log(`static-check: ${sections.length - failed.length} of ${sections.length} sections without failures; ${SOURCES.length} ObjC files scanned`);
console.log('Note: heuristic analysis without a compiler. A clean result does not mean the project builds.');
process.exit(failed.length > 0 ? 1 : 0);
