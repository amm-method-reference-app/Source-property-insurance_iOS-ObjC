#!/usr/bin/env node
'use strict';
/*
 * scripts/gen-xcodeproj.js
 *
 * Generates project/PropertyInsurance.xcodeproj/project.pbxproj from the files on disk.
 *
 * IMPORTANT: the pbxproj format used here was written FROM MEMORY of the classic Xcode 8 format
 * (archiveVersion 1, objectVersion 46, compatibilityVersion "Xcode 3.2"). This project file has
 * NEVER been opened or built in Xcode. Xcode may rewrite parts of it on first open, and some build
 * settings may need adjusting on a Mac. Nothing in this sandbox can verify it.
 *
 * Targets:
 *   PropertyInsurance       application: Core, Security, Services, UI, App sources;
 *                           Resources schema.sql, seed.sql (if present), app.config.plist;
 *                           Resources/Info.plist as INFOPLIST_FILE;
 *                           frameworks Foundation, UIKit, Security, libsqlite3.tbd.
 *   PropertyInsuranceTests  unit-test bundle: Tests/*.m, the same resources (so PITestSupport can find
 *                           schema.sql), XCTest.framework, TEST_HOST = the app, BUNDLE_LOADER = the app.
 *
 * Object ids are 24 upper-case hex digits derived from a SHA-1 of a stable key (role + path), so the
 * output is deterministic and re-running the script rewrites the same bytes when nothing changed.
 *
 * Usage: node scripts/gen-xcodeproj.js
 */

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');

const ROOT = path.resolve(__dirname, '..');
const XCPROJ = path.join(ROOT, 'project', 'PropertyInsurance.xcodeproj');
const OUT = path.join(XCPROJ, 'project.pbxproj');
const APP_NAME = 'PropertyInsurance';
const TEST_NAME = 'PropertyInsuranceTests';
const BUNDLE_ID = 'com.example.propertyinsurance.demo';
const APP_DIRS = ['Core', 'Security', 'Services', 'UI', 'App'];
const TEST_DIR = 'Tests';
const RESOURCE_FILES = ['Resources/schema.sql', 'Resources/seed.sql', 'Resources/app.config.plist'];
const INFO_PLIST = 'Resources/Info.plist';
const PRESENT_ONLY = new Set(['Resources/seed.sql']);

const FILE_TYPES = {
  '.h': 'sourcecode.c.h',
  '.m': 'sourcecode.c.objc',
  '.sql': 'text',
  '.plist': 'text.plist.xml',
};

// ---------------------------------------------------------------- helpers

const byName = (a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0);

function requireDir(rel) {
  const full = path.join(ROOT, rel);
  if (!fs.existsSync(full) || !fs.statSync(full).isDirectory()) {
    throw new Error(`expected directory ${rel}/ does not exist`);
  }
}

// Quote an OpenStep string only when needed. The quoting is always parseable by the static checker too.
function q(s) {
  if (/^[A-Za-z0-9_][A-Za-z0-9_.\/-]*$/.test(s)) return s;
  return `"${s.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\n/g, '\\n')}"`;
}

// Block comments inside the file must not contain the terminator.
const c = (s) => String(s).replace(/\*\//g, '*\\/');
const T = (n) => '\t'.repeat(n);

function sortedObject(o) {
  const out = {};
  for (const k of Object.keys(o).sort()) out[k] = o[k];
  return out;
}

// Serialises a value. Strings are scalars; {$ref, c} is an object reference with a comment; arrays
// become (...) lists; plain objects become {...} dictionaries.
function fmt(v, ind) {
  if (typeof v === 'string') return q(v);
  if (v && v.$ref) return `${v.$ref} /* ${c(v.c)} */`;
  if (Array.isArray(v)) {
    if (v.length === 0) return '()';
    return `(\n${v.map((x) => `${T(ind + 1)}${fmt(x, ind + 1)},\n`).join('')}${T(ind)})`;
  }
  const keys = Object.keys(v);
  return `{\n${keys.map((k) => `${T(ind + 1)}${q(k)} = ${fmt(v[k], ind + 1)};\n`).join('')}${T(ind)}}`;
}

// ---------------------------------------------------------------- object model

const sections = new Map(); // isa -> [{ id, comment, fields }]
const ids = new Map(); // id -> key (collision guard)
let projectRef = null;

function idFor(key) {
  const id = crypto.createHash('sha1').update(key).digest('hex').slice(0, 24).toUpperCase();
  if (ids.has(id) && ids.get(id) !== key) throw new Error(`id collision between ${ids.get(id)} and ${key}`);
  ids.set(id, key);
  return id;
}

function add(isa, key, comment, fields) {
  const id = idFor(key);
  if (!sections.has(isa)) sections.set(isa, []);
  sections.get(isa).push({ id, comment, fields: { isa, ...fields } });
  return { $ref: id, c: comment };
}

const fileRefCache = new Map();
function fileRef(rel) {
  if (fileRefCache.has(rel)) return fileRefCache.get(rel);
  const base = path.basename(rel);
  const type = FILE_TYPES[path.extname(rel)];
  if (!type) throw new Error(`no file type for ${rel}`);
  const ref = add('PBXFileReference', `file:${rel}`, base, {
    lastKnownFileType: type,
    path: base,
    sourceTree: '<group>',
  });
  fileRefCache.set(rel, ref);
  return ref;
}

// Group tree mirrors the directory tree; a group's path is its directory's basename.
function groupFor(relDir, exts) {
  const children = [];
  const entries = fs.readdirSync(path.join(ROOT, relDir), { withFileTypes: true }).sort(byName);
  for (const e of entries) {
    const rel = `${relDir}/${e.name}`;
    if (e.isDirectory()) children.push(groupFor(rel, exts));
    else if (exts.some((x) => e.name.endsWith(x))) children.push(fileRef(rel));
  }
  if (children.length === 0) throw new Error(`no files with ${exts.join('/')} under ${relDir}/`);
  const base = path.basename(relDir);
  return add('PBXGroup', `group:${relDir}`, base, { children, path: base, sourceTree: '<group>' });
}

function listFiles(relDir, exts) {
  const out = [];
  (function walk(d) {
    for (const e of fs.readdirSync(path.join(ROOT, d), { withFileTypes: true }).sort(byName)) {
      const rel = `${d}/${e.name}`;
      if (e.isDirectory()) walk(rel);
      else if (exts.some((x) => e.name.endsWith(x))) out.push(rel);
    }
  })(relDir);
  return out;
}

function buildFile(role, rel, ref, phaseName) {
  return add('PBXBuildFile', `build:${role}:${rel}`, `${path.basename(rel)} in ${phaseName}`, { fileRef: ref });
}

function sdkFramework(name, relPath, source, type) {
  return add('PBXFileReference', `sdk:${name}`, name, {
    lastKnownFileType: type,
    name,
    path: relPath,
    sourceTree: source,
  });
}

// ---------------------------------------------------------------- build

function main() {
  if (!fs.existsSync(path.join(ROOT, 'project'))) fs.mkdirSync(path.join(ROOT, 'project'));
  fs.mkdirSync(XCPROJ, { recursive: true });
  for (const d of [...APP_DIRS, TEST_DIR, 'Resources']) requireDir(d);
  if (!fs.existsSync(path.join(ROOT, INFO_PLIST))) throw new Error(`${INFO_PLIST} is missing`);

  // Groups (main group children in a stable order).
  const topGroups = [];
  for (const d of [...APP_DIRS, TEST_DIR]) topGroups.push(groupFor(d, ['.h', '.m']));
  topGroups.push(groupFor('Resources', ['.sql', '.plist']));

  // Frameworks group.
  const fwFoundation = sdkFramework('Foundation.framework', 'System/Library/Frameworks/Foundation.framework', 'SDKROOT', 'wrapper.framework');
  const fwUIKit = sdkFramework('UIKit.framework', 'System/Library/Frameworks/UIKit.framework', 'SDKROOT', 'wrapper.framework');
  const fwSecurity = sdkFramework('Security.framework', 'System/Library/Frameworks/Security.framework', 'SDKROOT', 'wrapper.framework');
  const fwSqlite = sdkFramework('libsqlite3.tbd', 'usr/lib/libsqlite3.tbd', 'SDKROOT', 'sourcecode.text-based-dylib-definition');
  const fwXCTest = sdkFramework('XCTest.framework', 'Platforms/iPhoneOS.platform/Developer/Library/Frameworks/XCTest.framework', 'DEVELOPER_DIR', 'wrapper.framework');
  const frameworksGroup = add('PBXGroup', 'group:Frameworks', 'Frameworks', {
    children: [fwFoundation, fwUIKit, fwSecurity, fwSqlite, fwXCTest],
    name: 'Frameworks',
    sourceTree: '<group>',
  });

  // Products.
  const appProduct = add('PBXFileReference', `product:${APP_NAME}`, `${APP_NAME}.app`, {
    explicitFileType: 'wrapper.application',
    includeInIndex: '0',
    path: `${APP_NAME}.app`,
    sourceTree: 'BUILT_PRODUCTS_DIR',
  });
  const testProduct = add('PBXFileReference', `product:${TEST_NAME}`, `${TEST_NAME}.xctest`, {
    explicitFileType: 'wrapper.cfbundle',
    includeInIndex: '0',
    path: `${TEST_NAME}.xctest`,
    sourceTree: 'BUILT_PRODUCTS_DIR',
  });
  const productsGroup = add('PBXGroup', 'group:Products', 'Products', {
    children: [appProduct, testProduct],
    name: 'Products',
    sourceTree: '<group>',
  });

  const mainGroup = add('PBXGroup', 'group:main', 'main', {
    children: [...topGroups, frameworksGroup, productsGroup],
    sourceTree: '<group>',
  });

  // Build phases.
  const appSources = APP_DIRS.flatMap((d) => listFiles(d, ['.m']));
  const testSources = listFiles(TEST_DIR, ['.m']);
  const resources = RESOURCE_FILES.filter((r) => !PRESENT_ONLY.has(r) || fs.existsSync(path.join(ROOT, r)));
  for (const r of resources) if (!fs.existsSync(path.join(ROOT, r))) throw new Error(`${r} is missing`);

  const buildFilesOf = (role, rels, phaseName) => rels.map((r) => buildFile(role, r, fileRef(r), phaseName));
  const appSourceFiles = buildFilesOf('app', appSources, 'Sources');
  const testSourceFiles = buildFilesOf('test', testSources, 'Sources');
  const appResourceFiles = buildFilesOf('app', resources, 'Resources');
  const testResourceFiles = buildFilesOf('test', resources, 'Resources');
  const appFrameworkFiles = [fwFoundation, fwUIKit, fwSecurity, fwSqlite].map((f) => buildFile('app', f.c, f, 'Frameworks'));
  const testFrameworkFiles = [fwXCTest].map((f) => buildFile('test', f.c, f, 'Frameworks'));

  const phase = (isa, role, files) => add(isa, `phase:${role}:${isa}`, isa.replace('PBX', '').replace('BuildPhase', ''), {
    buildActionMask: '2147483647',
    files,
    runOnlyForDeploymentPostprocessing: '0',
  });
  const appPhases = [
    phase('PBXSourcesBuildPhase', 'app', appSourceFiles),
    phase('PBXFrameworksBuildPhase', 'app', appFrameworkFiles),
    phase('PBXResourcesBuildPhase', 'app', appResourceFiles),
  ];
  const testPhases = [
    phase('PBXSourcesBuildPhase', 'test', testSourceFiles),
    phase('PBXFrameworksBuildPhase', 'test', testFrameworkFiles),
    phase('PBXResourcesBuildPhase', 'test', testResourceFiles),
  ];

  // Build settings.
  const configs = (name, settingsFor) => ['Debug', 'Release'].map((cfg) =>
    add('XCBuildConfiguration', `cfg:${name}:${cfg}`, cfg, { buildSettings: sortedObject(settingsFor(cfg)), name: cfg }));
  const configList = (key, comment, cfgs) => add('XCConfigurationList', `cfglist:${key}`, comment, {
    buildConfigurations: cfgs,
    defaultConfigurationIsVisible: '0',
    defaultConfigurationName: 'Release',
  });

  const projectConfigs = configs('project', (cfg) => ({
    ALWAYS_SEARCH_USER_PATHS: 'NO',
    CLANG_ENABLE_OBJC_ARC: 'YES',
    GCC_TREAT_WARNINGS_AS_ERRORS: 'YES',
    IPHONEOS_DEPLOYMENT_TARGET: '9.0',
    SDKROOT: 'iphoneos',
    WARNING_CFLAGS: '-Wall',
    ...(cfg === 'Debug'
      ? {
          COPY_PHASE_STRIP: 'NO',
          DEBUG_INFORMATION_FORMAT: 'dwarf',
          ENABLE_TESTABILITY: 'YES',
          GCC_OPTIMIZATION_LEVEL: '0',
          ONLY_ACTIVE_ARCH: 'YES',
        }
      : {
          COPY_PHASE_STRIP: 'YES',
          DEBUG_INFORMATION_FORMAT: 'dwarf-with-dsym',
          ENABLE_NS_ASSERTIONS: 'NO',
          VALIDATE_PRODUCT: 'YES',
        }),
  }));
  const simulatorSigning = { CODE_SIGN_IDENTITY: '', CODE_SIGNING_ALLOWED: 'NO', CODE_SIGNING_REQUIRED: 'NO' };
  const appConfigs = configs('app', () => ({
    ...simulatorSigning,
    INFOPLIST_FILE: INFO_PLIST,
    LD_RUNPATH_SEARCH_PATHS: '$(inherited) @executable_path/Frameworks',
    PRODUCT_BUNDLE_IDENTIFIER: BUNDLE_ID,
    PRODUCT_NAME: APP_NAME,
    TARGETED_DEVICE_FAMILY: '1,2',
  }));
  const testConfigs = configs('test', () => ({
    ...simulatorSigning,
    BUNDLE_LOADER: '$(TEST_HOST)',
    LD_RUNPATH_SEARCH_PATHS: '$(inherited) @loader_path/Frameworks @executable_path/Frameworks',
    PRODUCT_BUNDLE_IDENTIFIER: `${BUNDLE_ID}.tests`,
    PRODUCT_NAME: TEST_NAME,
    TARGETED_DEVICE_FAMILY: '1,2',
    TEST_HOST: `$(BUILT_PRODUCTS_DIR)/${APP_NAME}.app/${APP_NAME}`,
  }));

  const appList = configList('app', `Build configuration list for PBXNativeTarget "${APP_NAME}"`, appConfigs);
  const testList = configList('test', `Build configuration list for PBXNativeTarget "${TEST_NAME}"`, testConfigs);
  const projectList = configList('project', 'Build configuration list for PBXProject', projectConfigs);

  // Targets, dependency and project.
  const appTarget = add('PBXNativeTarget', `target:${APP_NAME}`, APP_NAME, {
    buildConfigurationList: appList,
    buildPhases: appPhases,
    buildRules: [],
    dependencies: [],
    name: APP_NAME,
    productName: APP_NAME,
    productReference: appProduct,
    productType: 'com.apple.product-type.application',
  });
  const proxy = add('PBXContainerItemProxy', `proxy:${TEST_NAME}`, 'PBXContainerItemProxy', {
    containerPortal: { $ref: 'PROJECT', c: 'Project object' },
    proxyType: '1',
    remoteGlobalIDString: appTarget,
    remoteInfo: APP_NAME,
  });
  const dependency = add('PBXTargetDependency', `dep:${TEST_NAME}`, 'PBXTargetDependency', {
    target: appTarget,
    targetProxy: proxy,
  });
  const testTarget = add('PBXNativeTarget', `target:${TEST_NAME}`, TEST_NAME, {
    buildConfigurationList: testList,
    buildPhases: testPhases,
    buildRules: [],
    dependencies: [dependency],
    name: TEST_NAME,
    productName: TEST_NAME,
    productReference: testProduct,
    productType: 'com.apple.product-type.bundle.unit-test',
  });

  projectRef = add('PBXProject', 'project', 'Project object', {
    attributes: { LastUpgradeCheck: '0830' },
    buildConfigurationList: projectList,
    compatibilityVersion: 'Xcode 3.2',
    developmentRegion: 'English',
    hasScannedForEncodings: '0',
    knownRegions: ['en', 'Base'],
    mainGroup,
    productRefGroup: productsGroup,
    projectDirPath: '..',
    projectRoot: '',
    targets: [appTarget, testTarget],
  });

  // The proxy above points at the project object by placeholder; resolve it to the real id.
  for (const p of sections.get('PBXContainerItemProxy')) {
    if (p.fields.containerPortal.$ref === 'PROJECT') p.fields.containerPortal = projectRef;
  }

  // Serialise.
  const out = [];
  out.push('// !$*UTF8*$!');
  out.push('/* Generated by scripts/gen-xcodeproj.js. Written from memory of the classic Xcode 8 pbxproj format');
  out.push('   (objectVersion 46). This file has NEVER been opened or built in Xcode. */');
  out.push('{');
  out.push('\tarchiveVersion = 1;');
  out.push('\tclasses = {');
  out.push('\t};');
  out.push('\tobjectVersion = 46;');
  out.push('\tobjects = {');
  for (const isa of [...sections.keys()].sort()) {
    out.push('');
    out.push(`/* Begin ${isa} section */`);
    const list = sections.get(isa).slice().sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
    for (const o of list) out.push(`\t\t${o.id} /* ${c(o.comment)} */ = ${fmt(o.fields, 2)};`);
    out.push(`/* End ${isa} section */`);
  }
  out.push('\t};');
  out.push(`\trootObject = ${projectRef.$ref} /* ${c(projectRef.c)} */;`);
  out.push('}');
  const text = `${out.join('\n')}\n`;

  const previous = fs.existsSync(OUT) ? fs.readFileSync(OUT, 'utf8') : null;
  fs.writeFileSync(OUT, text, 'utf8');
  const count = (isa) => (sections.get(isa) || []).length;
  console.log(`Wrote ${path.relative(ROOT, OUT).split(path.sep).join('/')} (${previous === text ? 'unchanged' : previous === null ? 'new file' : 'updated'})`);
  console.log(`  targets: ${APP_NAME} (${appSources.length} sources, ${appResourceFiles.length} resources, ${appFrameworkFiles.length} frameworks)`);
  console.log(`           ${TEST_NAME} (${testSources.length} sources, ${testResourceFiles.length} resources, ${testFrameworkFiles.length} framework)`);
  console.log(`  file references: ${count('PBXFileReference')}, groups: ${count('PBXGroup')}, build files: ${count('PBXBuildFile')}, objects: ${[...sections.values()].reduce((n, l) => n + l.length, 0)}`);
  console.log('  NOTE: written from memory of the pbxproj format; never opened or built in Xcode.');
}

try {
  main();
} catch (e) {
  console.error(`gen-xcodeproj: ${e.message}`);
  process.exit(1);
}
