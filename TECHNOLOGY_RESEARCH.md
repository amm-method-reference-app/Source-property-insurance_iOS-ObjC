# Technology research: iOS Objective-C / UIKit, 2008-2017

Row UI-M061: UI / Front end, Native mobile (older), **iOS Objective-C / UIKit**, era 2008-2017. The "SwiftUI / Jetpack Compose / Kotlin Multiplatform" column is a later migration target and is **not** built here.

## How the research was done (disclosure)

- **Web search was unavailable.** Every `WebSearch` call in this session returned HTTP 400 ("Bedrock does not support Anthropic's server-side web search tool ... enable LiteLLM's web search interception"). No search results were used.
- Facts below come from pages fetched directly with `WebFetch`. Where a page returned HTTP 404 or the text was truncated, the fact is **not claimed** (see "Not verified").
- Apple's archived release-note pages are very large. Where the fetch covered only part of a page, the part read is stated.
- Nothing from the project (source, data, names) was sent to any outside service. Only public documentation URLs were fetched.
- Labels: **Verified by execution** here means "fetched and read in this session" (this is documentary evidence, not a build). **Statically checked** and **Not run** have their usual meanings. Nothing in this project was compiled or run on iOS (see [BUILD_AND_RUN.md](BUILD_AND_RUN.md)).
- Third-party secondary sources (Wikipedia) were used only for dates that could not be read from Apple pages, and are labelled as such.

## Findings

| Item | Finding | Source (how obtained) | Label |
| --- | --- | --- | --- |
| Xcode 8 release history | Xcode 8.0 = 2016-09-13 (iOS 10 SDK); 8.1 = 2016-10-27; 8.2 = 2016-12-12; 8.2.1 = 2016-12-19; 8.3 = 2017-03-27; 8.3.1 = 2017-04-06; 8.3.2 = 2017-04-18; **8.3.3 = 2017-06-05** (iOS 10.3.1 SDK) | Wikipedia "Xcode" version table (secondary; the table is cut off in the extracted text at Xcode 9.2, so the 8.x rows were read) | Verified (fetched; secondary source) |
| Xcode 8.3.3 requirements | "Xcode 8.3.3 requires a Mac running macOS 10.12 or later." "Xcode 8.3.3 includes SDKs for iOS 10.3.1, watchOS 3.2, macOS 10.12.4, and tvOS 10.2." | Apple Xcode release notes archive, "Xcode 8 Compatibility" section (read at character offset 130,000 of a 670,032-character page) | Verified (fetched; Apple) |
| Xcode 8 "What's New" | The page `xcode_8_0.html` returned HTTP 404 and was not read | Apple | **Not verified** |
| Xcode 9 requirements (reference only, not used) | "Xcode 9 requires a Mac running macOS 10.13.2 or later." | Apple release notes archive | Verified (fetched); not used |
| Xcode 7.3 requirements (reference only) | "Xcode 7.3 requires a Mac running OS X 10.11 or later." | Apple release notes archive | Verified (fetched); not used |
| iOS 9 release | iOS 9 released 2015-09-16 (iPhone 6S/6S Plus launch) | Wikipedia "iOS version history" (secondary) | Verified (fetched; secondary) |
| iOS 10 release | iOS 10 released 2016-09-13 with iPhone 7 | Wikipedia "iOS version history" (secondary) | Verified (fetched; secondary) |
| iOS 10 32-bit support | "32-bit apps are not supported on iOS 11 or later." iOS 10 was the last version to run 32-bit apps. | Wikipedia "iOS version history" (secondary) | Verified (fetched; secondary) |
| iOS 10 device support | iPhone 5S and later, 6th-generation iPod touch and later, iPad Air and later, iPad mini 2 and later; A5/A5X devices dropped. Final iOS 10.3.x release for iPhone 5: 10.3.4. | Wikipedia (secondary) | Verified (fetched; secondary) |
| iOS 11 release | iOS 11 released 2017-09-19 | Wikipedia (secondary) | Verified (fetched; secondary) |
| Deployment target chosen | **iOS 9.0** (see below for why) | Derived from the availability facts in this table | Decision |
| `NSLayoutAnchor` (Auto Layout anchors API) | introducedAt **iOS 9.0** | Apple developer documentation JSON, `metadata.platforms` | Verified (fetched; Apple) |
| `NSISO8601DateFormatter` / `ISO8601DateFormatter` | introducedAt **iOS 10.0** | Apple developer documentation JSON, `metadata.platforms` | Verified (fetched; Apple). Therefore **not used** (deployment target is iOS 9). |
| `UIAlertController` | introducedAt **iOS 8.0** | Apple developer documentation JSON, `metadata.platforms` | Verified (fetched; Apple) |
| `NSURLSession` / `NSJSONSerialization` | Not verified (HTTP 404 on the JSON endpoints) | Apple | **Not verified**; not needed by the app (no networking) |
| `CCKeyDerivationPBKDF` | declared `API_AVAILABLE(macos(10.7), ios(5.0))`; signature `int CCKeyDerivationPBKDF(CCPBKDFAlgorithm algorithm, const char *password, size_t passwordLen, const uint8_t *salt, size_t saltLen, CCPseudoRandomAlgorithm prf, unsigned rounds, uint8_t *derivedKey, size_t derivedKeyLen)` | `CommonKeyDerivation.h` from Apple's open-source CommonCrypto (raw GitHub mirror, `apple-oss-distributions/CommonCrypto`), header copyright 2010 | Verified (fetched; the header revision is not stated, so it is the current mirror, not necessarily 2017's header; the API itself is documented as iOS 5+) |
| `kCCPRFHmacAlgSHA256` | enum value 3 in the same header | same | Verified (fetched; same caveat) |
| `SecRandomCopyBytes` | Apple documentation page returned HTTP 404 | Apple | **Not verified**. Its long-standing availability (iOS 2 and later, Security framework) is not claimed here. |
| SQLite versions (the library shipped with iOS) | 3.7.7 = 2011-06-23; 3.8.0 = 2013-08-26; 3.8.10 = 2015-05-07; 3.9.2 = 2015-11-02; 3.12.0 = 2016-03-29; 3.14.2 = 2016-09-12; 3.16.2 = 2017-01-06; 3.18.0 = 2017-03-28; 3.19.3 = 2017-06-08; 3.21.0 = 2017-10-24 | sqlite.org `chronology.html` | Verified (fetched) |
| Which SQLite the iOS SDK ships | **Not verified.** The SDK's bundled `libsqlite3.tbd` version was not read. This project therefore uses only SQL that SQLite 3.8.10 supports (see CONTRACT_DECISIONS.md "Language and API limits"), which is a conservative choice for any iOS 9+ device library. | - | Decision; the bundled version is **Not verified** |
| Objective-C language features | Blocks, categories, class extensions, protocols, `NSError` for errors, `NSNumber`/`NSDictionary` literals; ARC described as the default memory model; page covers Xcode 4.4+, OS X 10.7+, iOS 5+ | Apple "About Objective-C" archive page (read; updated 2014-09-17) | Verified (fetched) |
| ARC for manual-reference-counting files | Xcode 8.1: Objective-C supports ARC-style weak references in MRC files when enabled | Apple release notes archive, Xcode 8.1 | Verified (fetched) |
| Xcode 8 nullability and Clang | Xcode 8.0: aggressive nullability static analysis check; 8.3: Apple LLVM nullability on array parameters | Apple release notes archive | Verified (fetched); not relied upon |
| Xcode 9 `@available` syntax | Introduced in Xcode 9.0 (per release notes) | Apple release notes archive | Verified (fetched); **not used** because the project targets Xcode 8.3.3 |
| Clang version shipped with Xcode 8.3.3 | **Not verified** (not in the read text) | - | Not verified |
| XCTest | Apple JSON for XCTest lists `xcode` 5.0 as the introduction; no iOS entry | Apple developer documentation JSON | Verified (fetched) |

## Chosen stack

| Layer | Choice | Version | Reason | Label |
| --- | --- | --- | --- | --- |
| Language | Objective-C, ARC | Clang as shipped with Xcode 8.3.3 | Requested technology; ARC from Xcode 4.2 onwards | Decision |
| IDE / SDK | Xcode 8.3.3 + iOS 10.3.1 SDK | 2017-06-05 | Last Xcode 8 release; still the era-matching SDK; requires macOS 10.12 | Verified (fetched) |
| Deployment target | iOS 9.0 | 2015-09-16 | Oldest target that has `NSLayoutAnchor`; the app stays clear of iOS 10 APIs | Decision |
| UI | UIKit, code-built views (no storyboard or xib) | iOS 9 SDK API | Native UI framework for the era; code-built views keep every file plain text | Decision |
| Database | SQLite 3 via the C API (`libsqlite3`) | Library shipped with iOS 9+; SQL limited to 3.8.10 features | Era-appropriate local persistence without Core Data (Core Data would add a second persistence model; this project avoids it) | Decision |
| Crypto | CommonCrypto `CCKeyDerivationPBKDF`, PBKDF2-HMAC-SHA256 | API iOS 5+ | Standard system KDF, no third-party code | Verified (header) |
| Random | `SecRandomCopyBytes` | - | Standard; availability not verified online | Not verified |
| Tests | XCTest (Xcode 8 test bundle) | - | Era-standard unit test framework | Verified (fetched, Xcode 5+) |
| Build | Xcode project generated by `scripts/gen-xcodeproj.js` | objectVersion 46 | Plain-text project; never opened in Xcode | **Not run** |
| Host tooling | Node.js (zero dependencies, `node:sqlite`) | v24.18.0 on this host | Only tool available on this Windows host; executes the schema, seed and checks | Verified by execution (on this host) |

## Environment on this host

| Item | Found | Label |
| --- | --- | --- |
| Windows 11 Enterprise 10.0.26200 | yes | Verified |
| Node.js | v24.18.0 | Verified by execution |
| `node:sqlite` | loads (`DatabaseSync` present) | Verified by execution |
| Xcode / `xcodebuild` | not found | Verified (absent) |
| `clang`, `gcc`, `cl` | not found | Verified (absent) |
| macOS / `sw_vers` | not available (Windows host) | Verified (absent) |
| WSL | present, **no distribution installed** (`wsl -l -q` returned nothing) | Verified (absent) |
| Docker | not found | Verified (absent) |

**Conclusion:** no iOS SDK, compiler or simulator is available. Nothing in this project can be compiled or run on iOS on this machine. The build, unit tests and UI are **Not run**. What *is* executed here is the SQL schema, the synthetic seed, the schema and data-integrity tests, and the line counter, all with Node.js.

## Why iOS 9.0 is the deployment target

- Anchors (`NSLayoutAnchor`) are iOS 9.0 and make the code-built UI clean.
- iOS 9 is the oldest target that is still reasonable in the 2008-2017 window and avoids the iOS 10 API (`ISO8601DateFormatter`) that would otherwise be convenient for dates.
- Xcode 8.3.3 ships the iOS 10.3.1 SDK and is expected to build iOS 9 deployment targets. This expectation is general knowledge of the toolchain and was **not** read from a fetched source; it is an item to confirm on a Mac.

## Deviations from a historical build

| Deviation | Why |
| --- | --- |
| No Xcode build is run | No Xcode or macOS on this host (see above). |
| Node.js tooling generates the seed, the Xcode project file and the checks | Only tooling available here; labelled as host tooling, not part of the iOS app. |
| Sessions held in memory, lost on restart | Simplifies the demo; documented as a limitation. |
| No network, no server | The app is local-only; the era's client-server option is not needed for this row's scope. |
| The SQLite version bundled with the iOS 9 SDK is not verified | Not read; the SQL stays within 3.8.10 features to be safe. |
