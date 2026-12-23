# Operations

Status: procedures are **Not run** on iOS. The database procedures (create, seed, reset, integrity, counts) are **Verified by execution** on this host with Node.js against the same SQL, not against the iOS SQLite build. See [STATUS.md](STATUS.md).

## Starting and stopping

- Start: launch the app in the simulator or on a device. There is no background service.
- Stop: close the app. Sessions are in memory and end with the app.
- Nothing runs when the app is closed; no batch job is scheduled automatically.

## Demo data

- Load: launch once with the argument `-seedDemo`. The seed runs only if the database holds no customers, users or policies, and it refuses otherwise.
- Accounts: ten synthetic users created by `scripts/generate-seed.js`. Their passwords are written only to `scripts/out/demo-credentials.txt` (git-ignored). Do not paste them into documents, tickets or screenshots.
- Reset: `PIDemoSeeder resetDemoDatabase:` deletes all data only when the phrase is exactly `RESET DEMO DATA` and the database carries the demo label. There is no other delete path in the app.
- Host-side reset: deleting the app from the simulator removes the database with it.

## Batch jobs

Run from the Operations screen by an ADMIN or SUPERVISOR. Choose a job and an `as_of` date.

| Job | Effect | Idempotency |
| --- | --- | --- |
| RENEWAL | creates renewal quotes for ACTIVE policies ending within 60 days | a second run for the same date changes nothing |
| EXPIRATION | ACTIVE policies past term end become RENEWED or EXPIRED | same |
| FRAUD | scores OPEN claims with three rules; score >= 60 moves a claim to FRAUD_REVIEW | rule flags are unique per claim |
| PAYMENT | unpaid invoices past due become OVERDUE; billing users get a notification | same |
| RESERVE | OPEN claims with no reserve get one task for the assignee | no duplicate open task |

Each run writes a `job_runs` row. A failed run is recorded as FAILED and changes no business data.

## Backup and restore

- Backup: copy the app's `pi-demo.sqlite` from the simulator container while the app is closed. Keep the copy private; it contains synthetic data and password hashes.
- Restore: replace the file while the app is closed, then launch.
- The database is a single SQLite file. Journal files (`-journal`, `-wal`) must be copied with it if present.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Login refused after several tries | the account is locked for the configured minutes (`app.config.plist`); wait or use an ADMIN to reset |
| "Database is busy" | another tool has the file open; close it and retry |
| Seed refused | the database already has data; reset first with the typed phrase, or use a new install |
| Report empty | the filter matches no rows; the CSV has a header line only |
| Session expired | sign in again (sessions last `sessionMinutes`) |

## Logging

`NSLog` only, with lifecycle, job and failure lines. Passwords, hashes, salts and tokens are never logged; the static check flags any `NSLog` line mentioning them.

## Limitations

- Application checks cannot stop someone with direct write access to the database file.
- Sessions are lost when the app restarts.
- No TLS, no network; the app has no remote interfaces.
- No password recovery by email; reset is an ADMIN action.
