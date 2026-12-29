# M365 Automation Toolkit

> Production-style PowerShell scripts for daily Microsoft 365 administration
> via the Microsoft Graph API. Built and tested against a personal Entra ID
> tenant. Demonstrates idempotent reconciliation, retry on throttling,
> in-memory caching for eventual-consistency safety, and structured audit logs.

## Why this exists

Manually managing M365 environments -- creating users, auditing security
posture, offboarding employees -- consumes hours per week and is error-prone.
This toolkit turns those workflows into reproducible, auditable scripts.

It also exists as a reference for what "production-style" looks like at the
script level: pre-flight validation, retry with backoff, idempotency,
self-healing on stale cache, structured JSON audit logs.

## Headline metrics

Every automated figure below is the `DurationSec` from a run log in [`logs/`](logs/), cited per row.
Manual baselines are estimates, not measurements.

| Operation | Manual (est.) | Automated | Speedup | Log |
|---|---|---|---|---|
| Bulk user onboarding — **10 users created** | ~30 min | **8.3 sec** | **~217x** | `onboarding-20260410-125258.json` |
| Same operation, second run — all 10 NoOp | -- | 3.8–15.5 sec (5 runs) | -- | `onboarding-v2-*.json` |
| Pre-flight validation of a 10-row CSV | ~5 min | <1 sec | -- | not logged |
| Security posture audit — **4 of 5 checks completed**, 11 users, **1 actionable finding** | ~4 hours | **5.03 sec** | see note | `security-audit-20260413-103228.json` |
| Employee offboarding — 2 users evaluated, **0 offboarded** | ~1 hour | 5.31 sec | -- | `offboarding-20260413-130007.json` |

> **Correction (2026-08-27).** This table previously read *"5 checks, 11 users, 3 findings"* for the audit row.
> Re-reading the cited log, those three rows were: **1 real finding** (a privileged-role assignment, severity Critical),
> **1 failed check** (the MFA check errored on that run and wrote a synthetic `CHECK FAILED` row into its own finding
> list, severity `Error`), and **1 informational row** (free-tier inactive-account age proxy, severity `Info`).
> So the audit did not find three problems — it found one, skipped one check, and noted one fact.
> The speedup figure is withheld rather than restated: a 4-hour manual baseline was an estimate for five checks,
> and only four of them ran. The counting bug behind this is fixed in the current version — findings and check
> status are now separate, and a check that cannot run contributes zero findings. See `docs/build-log.md`.

> The onboarding row is the run that actually provisioned all ten accounts. A second run against the
> same tenant is a no-op by design — idempotency is the point — so its duration measures reconciliation,
> not provisioning, and the two are not comparable. The offboarding log shows the lifecycle wired up
> end to end against two users with nothing left to remove; it is not a throughput measurement.

Lifecycle covered per user: create account → set department/title → assign
license (when SKU available) → set manager → add to departmental security
group. All idempotent, all logged.

## Tech stack

- **PowerShell 7.x** (cross-platform: macOS, Linux, Windows)
- **Microsoft Graph SDK for PowerShell** (`Microsoft.Graph` v2.x)
- **Azure AD App Registration** with application permissions
- **JSON audit logs** for every operation

## Quick start

### 1. Prerequisites

- PowerShell 7+ (`pwsh`)
- An Entra ID tenant with admin access
- An App Registration with these Graph application permissions, all granted
  admin consent:
  - `User.ReadWrite.All`
  - `Group.ReadWrite.All`
  - `Directory.Read.All`
  - `AuditLog.Read.All`
  - `Organization.Read.All`

### 2. Install dependencies

```powershell
Install-Module Microsoft.Graph -Scope CurrentUser
Install-Module ImportExcel  -Scope CurrentUser
```

### 3. Authenticate

```powershell
./setup/Connect-M365.ps1
```

You will be prompted for Tenant ID, Client ID, and Client Secret Value.

### 4. Run

All operations go through a single entry point:

```powershell
./run.ps1 onboard -DryRun    # Preview onboarding (no changes)
./run.ps1 onboard            # Create users, assign groups/managers
./run.ps1 onboard            # Run again -> all NoOp (idempotent)
./run.ps1 audit              # Security posture audit -> JSON + Excel
./run.ps1 offboard -DryRun   # Preview offboarding
./run.ps1 offboard           # Disable, revoke sessions, remove groups
./run.ps1 validate           # Test pre-flight CSV validation
./run.ps1 clean              # Remove demo users
```

## Repository layout

```
m365-automation-toolkit/
├── CLAUDE.md                       # AI pair-programming instructions
├── README.md                       # this file
├── setup/
│   └── Connect-M365.ps1            # one-shot interactive auth
├── modules/
│   └── M365Helper/
│       ├── Invoke-WithRetry.ps1         # exponential backoff for Graph 429/503
│       └── Get-CheckStatus.ps1          # check-status model (Completed/NotLicensed/Blocked/Failed)
├── scripts/
│   ├── 01-bulk-onboarding/
│   │   ├── Test-OnboardingCsv.ps1       # pre-flight validation
│   │   ├── Invoke-UserOnboarding.ps1    # main: idempotent reconciliation
│   │   ├── New-BulkEntraUsers.ps1       # v1, kept for reference
│   │   ├── Remove-BulkEntraUsers.ps1    # cleanup
│   │   └── Remove-DuplicateGroups.ps1   # dedupe helper
│   ├── 02-security-audit/
│   │   └── Get-SecurityPosture.ps1      # 5-check security audit → JSON + Excel
│   └── 03-offboarding/
│       └── Invoke-UserOffboarding.ps1   # automated offboarding workflow
├── demo-data/
│   ├── new-hires-2026-05.csv            # 10 sample users
│   └── csv-invalid-example.csv          # deliberately broken, validation demo
├── docs/
│   ├── senior-review.md                 # gap analysis from a senior M365 POV
│   ├── architecture.md                  # design patterns deep-dive
│   ├── build-log.md                     # bugs and lessons encountered (live)
│   └── sample-audit-log.json            # sanitized example output
├── tests/                               # Pester 5 tests
│   ├── Test-OnboardingCsv.Tests.ps1
│   ├── Invoke-WithRetry.Tests.ps1
│   └── Get-CheckStatus.Tests.ps1
├── logs/                                # JSON audit logs (gitignored runtime artifacts)
│   └── .gitkeep
├── .github/
│   └── workflows/
│       └── ci.yml                       # PSScriptAnalyzer + Pester
├── run.ps1                              # Single entry point for all operations
├── CLAUDE.md                            # AI pair-programming instructions
├── CONTRIBUTING.md
└── LICENSE
```

## Design highlights

### 1. Pre-flight validation

`Test-OnboardingCsv.ps1` runs before any API call. It checks:

- Required columns exist
- No duplicate `MailNickname` rows
- `MailNickname` matches the UPN naming convention
- `Department` is in a whitelist
- `UsageLocation` is a valid ISO 3166-1 alpha-2 code

Bad input never reaches the API.

```
=== Validation Result ===
IsValid: False
Errors found: 5
  - Duplicate MailNickname in CSV: john.smith (appears 2 times)
  - Row 2: empty value in column 'DisplayName'
  - Row 5: invalid MailNickname 'JOHN_BAD' (use lowercase letters, digits, dots)
  - Row 6: invalid Department 'UnknownDept'
  - Row 7: invalid UsageLocation 'XX'
```

### 2. Retry with exponential backoff

`Invoke-WithRetry` wraps every Graph mutation. It:

- Honors the `Retry-After` header on HTTP 429 / 503
- Falls back to exponential backoff with jitter
- Re-throws non-throttling errors immediately

### 3. Idempotent reconciliation

The main script (`Invoke-UserOnboarding.ps1`) treats the CSV as desired state.
For each row it determines whether to **CREATE**, **UPDATE** (only the drifted
fields), or **NoOp**. Running the same CSV twice produces zero side effects
on the second run.

This is the same philosophy as Terraform `apply`.

### 4. Eventual consistency safety

Microsoft Graph is a distributed system. Filter indexes lag for several
seconds in both directions:

- A freshly-created group may not appear in the filter index (CREATE lag)
- A deleted group may still appear in the filter index (DELETE lag)

The script handles this with two patterns:

1. **In-memory cache** populated once at the start of the run, sorted by
   `CreatedDateTime` ASC and deduped by name. The cache is the source of
   truth for the duration of the run.
2. **Self-healing retry**: if `New-MgGroupMember` returns `404
   Request_ResourceNotFound`, the loop refetches the group by name,
   updates the cache, and retries.

This was discovered the hard way; see the debugging story in
`docs/senior-review.md`.

### 5. Structured audit logs

Every run produces a timestamped JSON file under `./logs/`:

The sample below is a **second run against an already-provisioned tenant** — every user is a
no-op, so `CreatedCount` is 0. Do not read its `DurationSec` as a provisioning time.

```json
{
  "Version": "2.0",
  "RunTimestamp": "2026-04-10T16:47:36+09:00",
  "DurationSec": 6.34,
  "Domain": "contoso.onmicrosoft.com",
  "TotalUsers": 10,
  "CreatedCount": 0,
  "UpdatedCount": 0,
  "NoOpCount": 10,
  "FailCount": 0,
  "Results": [
    {
      "DisplayName": "Minsu Kim",
      "UserPrincipalName": "minsu.kim@contoso.onmicrosoft.com",
      "Status": "NoOp",
      "Actions": "noop",
      "Timestamp": "2026-04-10T16:47:36+09:00"
    }
  ]
}
```

These are intentionally machine-readable so they can be ingested by SIEM,
Splunk, or used as compliance evidence.

## Architecture diagrams

### Decision tree per user (idempotent reconciliation)

```mermaid
flowchart TD
    Start([CSV row]) --> ValidateCsv{Pre-flight valid?}
    ValidateCsv -->|No| Reject[Reject early<br/>0 API calls]
    ValidateCsv -->|Yes| Lookup{User exists?}
    Lookup -->|No| CreateUser[Create user]
    Lookup -->|Drift detected| UpdateUser[Update only<br/>changed fields]
    Lookup -->|Match| NoOp[NoOp]
    CreateUser --> AssignDept[Assign Dept-* group]
    UpdateUser --> AssignDept
    NoOp --> AssignDept
    AssignDept --> InCache{Group in cache?}
    InCache -->|Yes| AddMember[Add member<br/>via cached ID]
    InCache -->|No / 404| Refetch[Refetch by displayName<br/>update cache]
    Refetch --> AddMember
    AddMember --> Audit[Append to audit log]
    Audit --> Next([Next row])
```

### Eventual-consistency self-healing (group membership)

```mermaid
sequenceDiagram
    participant Loop as Onboarding loop
    participant Cache as In-memory group cache
    participant Graph as Microsoft Graph API

    Note over Cache,Graph: Cache pre-loaded ONCE at run start<br/>(sorted by CreatedDateTime ASC, deduped by name)

    Loop->>Cache: Find "Dept-Marketing"
    Cache-->>Loop: cached group ID
    Loop->>Graph: New-MgGroupMember(cached ID)

    alt Cache stale (group recreated since pre-load)
        Graph-->>Loop: 404 Request_ResourceNotFound
        Loop->>Graph: List groups by displayName
        Graph-->>Loop: Latest group ID
        Loop->>Cache: Update entry
        Loop->>Graph: Retry New-MgGroupMember
        Graph-->>Loop: 204 No Content
    else Cache fresh
        Graph-->>Loop: 204 No Content
    end
```

For deeper design rationale (trade-offs, alternatives, what would change in production), see [`docs/architecture.md`](docs/architecture.md).

## What this is NOT (and why)

This project deliberately uses interactive `Read-Host` for the Client Secret
because it runs in a developer sandbox. **In production environments the
recommended patterns are:**

- **CI/CD**: GitHub Actions with OIDC federation to Entra ID -- no secret at all
- **Scheduled**: Azure Function with Managed Identity + Key Vault reference
- **On-premises**: Service Principal with certificate auth, never client secret

See `docs/senior-review.md` for the full production gap analysis.
The interactive auth is a deliberate trade-off, not an oversight.

## Sample output: Onboarding

```
=== User Onboarding (v2) ===
Validation OK (10 rows)
Domain: contoso.onmicrosoft.com
Cached 5 existing Dept-* groups
Processing 10 users...

  [NoOp] Minsu Kim -- noop
  [NoOp] Jiyoung Park -- noop
  [NoOp] Sungho Lee -- noop
  [NoOp] Hyeri Choi -- noop
  [NoOp] Dongwook Jung -- noop
  [NoOp] Yujin Han -- noop
  [NoOp] Taehyun Seo -- noop
  [NoOp] Soyoung Im -- noop
  [NoOp] Jaehoon Oh -- group-added:Dept-Marketing
  [NoOp] Eunji Bae -- group-added:Dept-Marketing

=== Summary ===
  Total: 10 | Created: 0 | Updated: 0 | NoOp: 10 | Failed: 0
  Duration: 6.34s
```

A sanitized sample audit log is available at [`docs/sample-audit-log.json`](docs/sample-audit-log.json).

## Script: Security Posture Audit

`Get-SecurityPosture.ps1` performs eight automated security checks:

> **What has actually run.** Checks 1-5 ran once against a live test tenant on 2026-04-13 (4 completed, the MFA
> check failed). Checks 6-8 are covered by unit tests only and have not been run against a live tenant yet.

| # | Check | What it detects | Severity | Needs |
|:-:|---|---|---|---|
| 1 | MFA registration | Active users without MFA | High | — |
| 2 | Inactive accounts | No sign-in for 90+ days (or creation age on free tenants) | Medium | — |
| 3 | Privileged roles | Global Admin, User Admin, Security Admin, etc. | Critical | — |
| 4 | Guest accounts | External B2B users | Low | — |
| 5 | Password policy | Accounts with password-never-expires | Medium | — |
| 6 | **Sensitivity labels** | Published Purview labels; flags a licensed tenant with none | Medium | **Purview license** |
| 7 | **Intune compliance** | Managed devices not in a `compliant` state | Medium | **Intune license** |
| 8 | **App secret expiry** | App-registration secrets/certs expired or expiring within 30 days | High | — |

### Check status is reported separately from findings

Every check reports one of four statuses — `Completed`, `NotLicensed`, `Blocked`, `Failed` — and **a check that
could not run contributes zero findings.** This is the fix for the counting bug described in the correction note above.

`Blocked` exists because Microsoft Graph returns HTTP 403 both for *"your plan does not include this"* and for
*"your app registration lacks the scope"*. The error alone cannot distinguish them, so the audit records the
ambiguity instead of guessing which one it was.

Checks 6 and 7 are expected to report `NotLicensed` or `Blocked` on the free tenant this toolkit was developed
against. They still record `WhatItWouldCheck`, so a check that never ran is distinguishable from one that was
never written.

**Deliberate scope limit:** DLP *policies* are not enumerable through Graph — they require Security & Compliance
PowerShell (`Connect-IPPSSession` → `Get-DlpCompliancePolicy`) and a licensed tenant. Check 6 covers sensitivity
labels, which is the part Graph actually exposes. Claiming DLP coverage here would claim something the code does not do.

Outputs: console summary, JSON audit log, and Excel workbook with one sheet
per finding category. Gracefully degrades on free Entra ID tenants (no
`SignInActivity` → falls back to `CreatedDateTime`).

```powershell
./run.ps1 audit             # Full audit -> Console + JSON + Excel
./run.ps1 audit -DryRun     # List the checks without querying Graph
```

> These replace `./audit.ps1` / `./audit-dry.ps1`, which this README referenced but which do not exist in the
> repository — `run.ps1` has been the single entry point since the wrapper consolidation (`d353ed6`).

## Roadmap

- [x] **Day 1 v1** -- basic onboarding + cleanup
- [x] **Day 1 v2** -- pre-flight validation, retry, idempotency, license/group/manager
- [x] **Day 1 v2.1** -- fixed eventual-consistency bug with cache + self-healing
- [x] **CLAUDE.md** -- project-level instructions for AI pair programming
- [x] **Day 2** -- security posture audit (5 checks, JSON + Excel output, free-tier graceful degradation)
- [x] **Day 3** -- automated offboarding (disable, revoke sessions, remove groups/manager, retention group)
- [x] **v2.2** -- Pester 5 unit tests + PSScriptAnalyzer lint + CI three-stage pipeline (syntax / lint / test)
- [x] **v2.3** -- security audit 5 -> 8 checks; check status separated from findings (`NotLicensed`/`Blocked` are first-class); audit log schema v2.0
- [ ] **v3** -- replace interactive auth with `SecretManagement`, add `$batch` endpoint for bulk Graph operations, Pester integration tests against a sandbox tenant

## How this was built

Built as a portfolio project with Claude as a pair programmer. The
architectural decisions, debugging, and pattern selection were mine; Claude
accelerated the typing and helped me look up Graph SDK syntax. The most
interesting moment was diagnosing an eventual-consistency bug in group
membership operations -- documented in `docs/senior-review.md`.

Bugs and lessons encountered during development are captured live in
[`docs/build-log.md`](docs/build-log.md). The most concrete recent example:
a Pester unit test, added 30 minutes earlier, caught a `case-insensitive`
regex bug in the validation code that had been shipping silently for weeks.

## License

MIT

## Author

Byeongki "Ki" Cho -- bilingual cloud and infrastructure engineer in Seoul.
[LinkedIn](https://www.linkedin.com/in/byeongkicho)
