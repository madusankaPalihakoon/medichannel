# MediChannel API test suite

The repository includes `scripts/api-test-suite.ps1`, a repeatable integration
runner for the deployed or local backend. It uses the real HTTP API, preserves
JWT and CSRF cookies, creates a uniquely named customer through
`POST /api/auth/register`, logs in, and records each request result.

## What it covers

The suite checks:

- health, CSRF bootstrap, public doctors, specialisations, notices and sessions;
- customer registration, login, current user, websocket token, profile,
  appointments, feedback and notifications;
- admin users, audit logs, doctors, rooms, sessions, appointments and payment
  reporting;
- manager dashboard and operations reads;
- doctor workspace reads;
- cashier payment/balance reads;
- pharmacy prescription reads;
- negative permission cases, such as a customer or cashier accessing admin APIs;
- a route inventory in the saved report. Routes needing an appointment,
  consultation, prescription or notification ID are reported as requiring a
  dependent fixture instead of being falsely marked as passed.

## Run locally

Start the backend and then run from the repository root:

```powershell
.\scripts\api-test-suite.ps1 `
  -BaseUrl http://localhost:8080 `
  -AdminEmail admin@medichannel.local `
  -AdminPassword 'Adminmedi#2026' `
  -TestPassword 'ApiTest!2026' `
  -AllowWrites
```

`-AllowWrites` is required for registration, profile updates and staff fixture
creation. Omit it for a read-only smoke run. The script does not delete test
records by default.

## Run against the deployed API

Use the deployed API only when you intentionally want test records created in
that database:

```powershell
.\scripts\api-test-suite.ps1 `
  -BaseUrl https://api.medichannel.online `
  -AdminEmail 'admin.test@medichannel.local' `
  -AdminPassword 'DemoOnly!2026' `
  -TestPassword 'ApiTest!2026' `
  -AllowWrites
```

The generated account emails contain the UTC run ID, so they do not collide
with a previous run. The saved credentials file is local and gitignored. Do
not paste it into source control, tickets or chat.

`-IncludeDestructive` is intentionally separate and is not recommended for a
shared or production database. It is reserved for a disposable test database
when DELETE endpoint coverage is specifically required.

## Reports

Each run writes:

- `tests/api/reports/api-test-<run-id>.json` — immutable run report;
- `tests/api/reports/latest.json` — latest report for quick inspection;
- `tests/api/reports/credentials-<run-id>.json` — generated test credentials.

The report contains request method/path, expected and actual status, role,
duration, pass/fail/skip state, route inventory coverage, and the generated
customer email. The report directory is ignored by Git.

## Latest deployed verification

On 2026-12-12, the suite ran against `https://api.medichannel.online` with
writes enabled and completed **90 passed, 0 failed, 0 skipped**. It executed 68
of the 120 route families in the inventory, including customer registration,
staff provisioning, doctors, sessions, appointments, queue, payments,
authorization checks and role dashboards.

The remaining inventory entries are lifecycle operations that need a separate
consultation/prescription/notification state or intentionally destructive
cleanup, such as consultation chat, prescription dispensing, DELETE operations,
and password/logout transitions. They remain explicitly listed as not
executed in the report rather than being counted as false positives.

## Security and cleanup

The suite never reads or writes the database directly. It uses API validation,
authentication, authorization and audit behavior exactly as an application
client does. Generated test users and records can be found by the run ID in
the report. Remove them through the admin UI/API only after confirming the
target database is the test database.
