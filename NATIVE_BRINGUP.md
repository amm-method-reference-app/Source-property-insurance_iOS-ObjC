# Native bring-up guide (for a Mac with Xcode 8.3.3)

Status: **Not run**. This project was written on a Windows 11 host with no Xcode, no clang and no macOS. The steps below are the first real execution and are meant to be followed in order. When a step fails, send back the **first real error text** (not a paraphrase) so the fix uses real output.

## What has been checked without a compiler

- Every Objective-C file was read against the contract (see [docs/CONTRACT_DECISIONS.md](docs/CONTRACT_DECISIONS.md)).
- `scripts/static-check.js` checks brackets, `@interface`/`@implementation`/`@end` balance, header/implementation method matching, `#import` resolution, permission and error constant definitions, SQL table/column names, risky constructs and the project file's file list. It cannot prove the code compiles.
- The SQL schema and seed were executed with `node:sqlite` (SQLite, not the iOS SQLite build). See [STATUS.md](STATUS.md).

## Steps

1. **Host.** macOS 10.12 or later, Xcode 8.3.3 (last Xcode 8 release; the iOS 10.3.1 SDK). Confirm with `xcodebuild -version`.
2. **Get the project.** Copy the whole `Source-property-insurance_iOS-ObjC` folder to the Mac. Do not copy `scripts/out/` (it holds demo passwords).
3. **Generate host artifacts.** `node scripts/generate-seed.js` (writes `Resources/seed.sql` and `scripts/out/demo-credentials.txt`) then `node scripts/gen-xcodeproj.js`.
4. **Open the project.** Double-click `project/PropertyInsurance.xcodeproj`. Expected first problems: the generated file may list a missing or misnamed file, or a build setting Xcode rewrites. If Xcode offers to upgrade the project format, decline for the first build so the difference is visible.
5. **Build the app target** for the iOS 10.3 simulator (`PropertyInsurance`). Expected first errors: header imports that rely on framework modules; `NSDictionary` literal typing in generic collections; warnings promoted to errors by `GCC_TREAT_WARNINGS_AS_ERRORS`.
6. **Build and run the tests** (`PropertyInsuranceTests`). Run `⌘U`. Record the total and the failing test names.
7. **Run the app** in the simulator. Launch with `-seedDemo` once to load the synthetic data, then sign in as a demo user from `scripts/out/demo-credentials.txt`.
8. **Check the database.** Inspect `pi-demo.sqlite` from the simulator's app container, or run `node scripts/db-check.js` on the host copy of `seed.sql` (already run on Windows; see STATUS).
9. **Record results** in [STATUS.md](STATUS.md) with the exact commands, Xcode and simulator versions, and the number of passing tests.

## Likely failure points

| Area | Why it may fail |
| --- | --- |
| Generated `project.pbxproj` | Written from memory, never opened in Xcode |
| `libsqlite3.tbd` linking | Name and path may differ in the 8.3 SDK |
| `CCKeyDerivationPBKDF` | Requires `<CommonCrypto/CommonKeyDerivation.h>` and the CommonCrypto framework |
| Test host and bundle resource lookup | `PITestSupport` finds `schema.sql` through the test bundle; adjust the lookup if the bundle layout differs |
| Simulator set-up | Xcode 8 simulators must match an installed runtime |

## What to send back

The first error block shown by Xcode or `xcodebuild`, with the file, line and message, plus the Xcode and simulator versions.
