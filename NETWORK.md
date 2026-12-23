# Network matrix

Status: **Statically checked** (the source contains no socket or HTTP code; checked by `scripts/static-check.js`). Runtime behaviour of the iOS app: **Not run**.

## Summary

The app makes **no network connections**. It has no server, no client-server protocol, no web view and no remote API. All data lives in a local SQLite file in the app's `Library/Application Support` directory.

| Item | Value |
| --- | --- |
| Outbound connections | none |
| Inbound listeners | none |
| Ports | none opened |
| Protocols | none (SQLite is an in-process library, not a network service) |
| App Transport Security | default; `NSAllowsArbitraryLoads` is **not** set (`Resources/Info.plist`) |
| Dynamic ports | none |
| Third-party SDKs / analytics / crash reporting | none |
| Cloud accounts | none |

## Configurable endpoints

None. There is no host name, port or URL in `Resources/app.config.plist` or in the source. A check (`scripts/static-check.js`, check g) flags any `http://` literal in the sources so a future change cannot add one silently.

## Local interfaces (for completeness)

| Interface | Type | Notes |
| --- | --- | --- |
| `pi-demo.sqlite` | local file | SQLite 3 via the C API; path in `Library/Application Support` on the device or simulator sandbox |
| `Resources/seed.sql` | bundle file | read only when an explicit seed is requested (`-seedDemo`) |
| Clipboard / share sheet | iOS system | report export only, through `UIActivityViewController` |
| Printing | iOS system | report preview through `UIPrintInteractionController` |

## Firewall notes

Nothing to configure. A device or simulator running the app needs no inbound or outbound rule. The Mac that builds the app needs Xcode's normal access to Apple's developer services (out of scope; not verified here).

## Deviations

Historically a thick client of this kind would often talk to a database or application server. This row's profile is a local, offline mobile app, so no server is included (recorded in [TECHNOLOGY_RESEARCH.md](TECHNOLOGY_RESEARCH.md)).
