<#
.SYNOPSIS
    Audits the security posture of an Entra ID tenant and produces a structured report.

.DESCRIPTION
    Checks eight security dimensions and outputs results to the console, a JSON
    audit log, and optionally an Excel workbook (requires ImportExcel module).

    Checks performed:
      1. Users without MFA registration
      2. Inactive accounts (no sign-in for N days)
      3. Privileged role members (Global Admin, User Admin, etc.)
      4. Guest / external accounts
      5. Accounts with password never expires set
      6. Sensitivity labels -- Purview Information Protection   [license-gated]
      7. Intune device compliance                               [license-gated]
      8. App registration secrets nearing expiry

    Every check reports a STATUS alongside its findings:

        Completed | NotLicensed | Blocked | Failed

    A check that could not run contributes ZERO findings. A failed check is not
    a security finding -- conflating the two inflates the count and hides both.

    NOTE: this script does NOT set a non-zero exit code on findings. An earlier
    version of this help text claimed it did; that was never implemented and the
    claim has been removed rather than the behaviour added, because run.ps1 and
    CI both treat a non-zero exit as a hard failure.

.PARAMETER InactiveDays
    Days since last sign-in to consider an account inactive. Default 90.

.PARAMETER SecretExpiryWarningDays
    Flag app-registration secrets/certificates expiring within this many days.
    Default 30. Already-expired credentials are always flagged as Critical.

.PARAMETER OutputFormat
    Console (default), Json, Excel, or All.

.PARAMETER DryRun
    Show what checks would run without querying Graph.

.EXAMPLE
    ./Get-SecurityPosture.ps1 -OutputFormat All

.EXAMPLE
    ./Get-SecurityPosture.ps1 -InactiveDays 60 -OutputFormat Excel
#>

[CmdletBinding()]
param(
    [int]$InactiveDays = 90,

    [int]$SecretExpiryWarningDays = 30,

    [ValidateSet('Console', 'Json', 'Excel', 'All')]
    [string]$OutputFormat = 'Console',

    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$startTime = Get-Date

# Load retry helper
. (Join-Path $PSScriptRoot '../../modules/M365Helper/Invoke-WithRetry.ps1')
. (Join-Path $PSScriptRoot '../../modules/M365Helper/Get-CheckStatus.ps1')

# ============================================================
# CHECK REGISTRY + STATUS MODEL
# ------------------------------------------------------------
# Why this exists: before this, a check that FAILED injected a fake row into its
# own finding list (severity 'Error'). That row was then counted as a security
# finding -- so a broken check looked like a security problem, and the real
# outcome ("this check did not run") was invisible. Findings and status are now
# separate: a check that cannot run reports a status and contributes 0 findings.
# ============================================================

$checkRegistry = [ordered]@{
    'MFA_Not_Registered'     = @{ Label = 'MFA not registered';        Severity = 'High'     }
    'Inactive_Accounts'      = @{ Label = 'Inactive accounts';         Severity = 'Medium'   }
    'Privileged_Roles'       = @{ Label = 'Privileged roles';          Severity = 'Critical' }
    'Guest_Accounts'         = @{ Label = 'Guest accounts';            Severity = 'Low'      }
    'Password_Never_Expires' = @{ Label = 'Password never expires';    Severity = 'Medium'   }
    'Sensitivity_Labels'     = @{ Label = 'Sensitivity labels';        Severity = 'Medium'   }
    'Intune_Compliance'      = @{ Label = 'Intune device compliance';  Severity = 'Medium'   }
    'App_Secret_Expiry'      = @{ Label = 'App secrets expiring';      Severity = 'High'     }
}


Write-Host ""
Write-Host "=== Security Posture Audit ===" -ForegroundColor Cyan
Write-Host "Inactive threshold: $InactiveDays days"
Write-Host "Output: $OutputFormat"
Write-Host ""

# Connection check
if (-not (Get-MgContext)) {
    Write-Error "Not connected to Graph. Run ./setup/Connect-M365.ps1 first."
    exit 1
}

if ($DryRun) {
    Write-Host "[DRY RUN] Would perform 8 checks against tenant." -ForegroundColor Yellow
    Write-Host "  1. MFA registration status"
    Write-Host "  2. Inactive accounts ($InactiveDays+ days)"
    Write-Host "  3. Privileged role members"
    Write-Host "  4. Guest accounts"
    Write-Host "  5. Password-never-expires accounts"
    Write-Host "  6. Sensitivity labels (Purview)      [license-gated]" -ForegroundColor DarkGray
    Write-Host "  7. Intune device compliance          [license-gated]" -ForegroundColor DarkGray
    Write-Host "  8. App registration secret expiry"
    exit 0
}

# Fetch all users once (cache for multiple checks)
Write-Host "Fetching all users..." -ForegroundColor Yellow
# NOTE: SignInActivity requires Entra ID P1/P2 license.
# On free tenants we fall back to CreatedDateTime as a proxy for account age.
$hasPremium = $true
try {
    $allUsers = Invoke-WithRetry {
        Get-MgUser -All -Property Id,DisplayName,UserPrincipalName,AccountEnabled,UserType,CreatedDateTime,SignInActivity,PasswordPolicies `
                   -ErrorAction Stop
    }
}
catch {
    if ($_.Exception.Message -match 'NonPremiumTenant|premium license') {
        Write-Warning "Free tenant detected -- SignInActivity not available. Using CreatedDateTime as fallback."
        $hasPremium = $false
        $allUsers = Invoke-WithRetry {
            Get-MgUser -All -Property Id,DisplayName,UserPrincipalName,AccountEnabled,UserType,CreatedDateTime,PasswordPolicies `
                       -ErrorAction Stop
        }
    } else {
        throw
    }
}
Write-Host "Found $($allUsers.Count) users" -ForegroundColor Gray
Write-Host ""

$findings = @{}
$checkStatus = @{}

# ============================================================
# CHECK 1: MFA Registration Status
# ============================================================
Write-Host "[1/8] Checking MFA registration..." -ForegroundColor Yellow

$mfaFindings = @()
try {
    $authMethods = Invoke-WithRetry {
        Get-MgReportAuthenticationMethodUserRegistrationDetail -All -ErrorAction Stop
    }

    foreach ($entry in $authMethods) {
        $isMfaRegistered = $entry.IsMfaRegistered
        if (-not $isMfaRegistered) {
            $user = $allUsers | Where-Object { $_.Id -eq $entry.Id }
            if ($user -and $user.AccountEnabled) {
                $mfaFindings += [PSCustomObject]@{
                    UserId            = $entry.Id
                    DisplayName       = $user.DisplayName
                    UserPrincipalName = $user.UserPrincipalName
                    IsMfaRegistered   = $false
                    AccountEnabled    = $user.AccountEnabled
                    Severity          = 'High'
                }
            }
        }
    }
}
catch {
    # A failed check is NOT a finding. Previously this injected a synthetic
    # 'CHECK FAILED' row into $mfaFindings, which then counted toward
    # TotalFindings -- so a broken check reported itself as a security problem.
    $kind = Get-GraphFailureKind -ErrorRecord $_
    Write-Warning "MFA check did not run ($kind): $($_.Exception.Message)"
    $mfaFindings = @()
    $checkStatus['MFA_Not_Registered'] = New-CheckStatus -Status $kind `
        -Reason $_.Exception.Message `
        -WhatItWouldCheck 'Active users with no registered MFA method (needs AuthenticationMethod.Read.All / Reports.Read.All).'
}

$findings['MFA_Not_Registered'] = $mfaFindings
if (-not $checkStatus.ContainsKey('MFA_Not_Registered')) {
    $checkStatus['MFA_Not_Registered'] = New-CheckStatus -Status 'Completed'
}
Write-Host "  Found $($mfaFindings.Count) users without MFA" -ForegroundColor $(if ($mfaFindings.Count -gt 0) { 'Red' } else { 'Green' })

# ============================================================
# CHECK 2: Inactive Accounts
# ============================================================
Write-Host "[2/8] Checking inactive accounts ($InactiveDays+ days)..." -ForegroundColor Yellow

$cutoffDate = (Get-Date).AddDays(-$InactiveDays)
$inactiveFindings = @()

foreach ($user in $allUsers) {
    if (-not $user.AccountEnabled) { continue }

    if ($hasPremium) {
        # Premium: use actual last sign-in data
        $lastSignIn = $null
        if ($user.SignInActivity) {
            $lastSignIn = $user.SignInActivity.LastSignInDateTime
        }

        if ($null -eq $lastSignIn -or $lastSignIn -lt $cutoffDate) {
            $daysSince = if ($lastSignIn) {
                [math]::Round(((Get-Date) - $lastSignIn).TotalDays)
            } else {
                'Never'
            }

            $inactiveFindings += [PSCustomObject]@{
                DisplayName       = $user.DisplayName
                UserPrincipalName = $user.UserPrincipalName
                LastSignIn        = $lastSignIn
                DaysSinceSignIn   = $daysSince
                AccountEnabled    = $user.AccountEnabled
                CreatedDateTime   = $user.CreatedDateTime
                Severity          = if ($daysSince -eq 'Never') { 'Medium' } elseif ($daysSince -gt 180) { 'High' } else { 'Medium' }
            }
        }
    } else {
        # Free tier fallback: flag accounts created > N days ago
        # (no sign-in data available, so age is the best proxy)
        if ($user.CreatedDateTime -and $user.CreatedDateTime -lt $cutoffDate) {
            $daysSinceCreated = [math]::Round(((Get-Date) - $user.CreatedDateTime).TotalDays)
            $inactiveFindings += [PSCustomObject]@{
                DisplayName       = $user.DisplayName
                UserPrincipalName = $user.UserPrincipalName
                LastSignIn        = '(Premium required)'
                DaysSinceSignIn   = "Created ${daysSinceCreated}d ago"
                AccountEnabled    = $user.AccountEnabled
                CreatedDateTime   = $user.CreatedDateTime
                Severity          = 'Info'
            }
        }
    }
}

$findings['Inactive_Accounts'] = $inactiveFindings
$checkStatus['Inactive_Accounts'] = New-CheckStatus -Status 'Completed' `
    -Reason $(if ($hasPremium) { '' } else { 'Free tenant: SignInActivity unavailable, using CreatedDateTime as an age proxy.' })
Write-Host "  Found $($inactiveFindings.Count) inactive accounts" -ForegroundColor $(if ($inactiveFindings.Count -gt 0) { 'Yellow' } else { 'Green' })

# ============================================================
# CHECK 3: Privileged Role Members
# ============================================================
Write-Host "[3/8] Checking privileged role members..." -ForegroundColor Yellow

$privilegedRoles = @(
    'Global Administrator',
    'User Administrator',
    'Exchange Administrator',
    'Security Administrator',
    'Privileged Role Administrator',
    'Application Administrator',
    'Cloud Application Administrator',
    'Intune Administrator'
)

$privilegedFindings = @()
try {
    $directoryRoles = Invoke-WithRetry {
        Get-MgDirectoryRole -All -ErrorAction Stop
    }

    foreach ($role in $directoryRoles) {
        if ($role.DisplayName -in $privilegedRoles) {
            $members = Invoke-WithRetry {
                Get-MgDirectoryRoleMember -DirectoryRoleId $role.Id -All -ErrorAction Stop
            }

            foreach ($member in $members) {
                $user = $allUsers | Where-Object { $_.Id -eq $member.Id }
                $privilegedFindings += [PSCustomObject]@{
                    RoleName          = $role.DisplayName
                    DisplayName       = if ($user) { $user.DisplayName } else { $member.Id }
                    UserPrincipalName = if ($user) { $user.UserPrincipalName } else { 'N/A' }
                    AccountEnabled    = if ($user) { $user.AccountEnabled } else { 'Unknown' }
                    Severity          = if ($role.DisplayName -eq 'Global Administrator') { 'Critical' } else { 'High' }
                }
            }
        }
    }
}
catch {
    $kind = Get-GraphFailureKind -ErrorRecord $_
    Write-Warning "Privileged role check did not run ($kind): $($_.Exception.Message)"
    $checkStatus['Privileged_Roles'] = New-CheckStatus -Status $kind `
        -Reason $_.Exception.Message `
        -WhatItWouldCheck 'Members of Global/User/Exchange/Security/Intune administrator roles.'
}

$findings['Privileged_Roles'] = $privilegedFindings
if (-not $checkStatus.ContainsKey('Privileged_Roles')) {
    $checkStatus['Privileged_Roles'] = New-CheckStatus -Status 'Completed'
}
Write-Host "  Found $($privilegedFindings.Count) privileged role assignments" -ForegroundColor $(if ($privilegedFindings.Count -gt 3) { 'Yellow' } else { 'Green' })

# ============================================================
# CHECK 4: Guest Accounts
# ============================================================
Write-Host "[4/8] Checking guest accounts..." -ForegroundColor Yellow

$guestFindings = @()
foreach ($user in $allUsers) {
    if ($user.UserType -eq 'Guest') {
        $lastSignIn = $null
        if ($user.SignInActivity) {
            $lastSignIn = $user.SignInActivity.LastSignInDateTime
        }

        $guestFindings += [PSCustomObject]@{
            DisplayName       = $user.DisplayName
            UserPrincipalName = $user.UserPrincipalName
            LastSignIn        = $lastSignIn
            CreatedDateTime   = $user.CreatedDateTime
            AccountEnabled    = $user.AccountEnabled
            Severity          = if ($null -eq $lastSignIn) { 'Medium' } else { 'Low' }
        }
    }
}

$findings['Guest_Accounts'] = $guestFindings
$checkStatus['Guest_Accounts'] = New-CheckStatus -Status 'Completed'
Write-Host "  Found $($guestFindings.Count) guest accounts" -ForegroundColor $(if ($guestFindings.Count -gt 0) { 'Yellow' } else { 'Green' })

# ============================================================
# CHECK 5: Password Never Expires
# ============================================================
Write-Host "[5/8] Checking password-never-expires accounts..." -ForegroundColor Yellow

$pwdFindings = @()
foreach ($user in $allUsers) {
    if ($user.AccountEnabled -and $user.PasswordPolicies -match 'DisablePasswordExpiration') {
        $pwdFindings += [PSCustomObject]@{
            DisplayName       = $user.DisplayName
            UserPrincipalName = $user.UserPrincipalName
            PasswordPolicies  = $user.PasswordPolicies
            Severity          = 'Medium'
        }
    }
}

$findings['Password_Never_Expires'] = $pwdFindings
$checkStatus['Password_Never_Expires'] = New-CheckStatus -Status 'Completed'
Write-Host "  Found $($pwdFindings.Count) accounts with password never expires" -ForegroundColor $(if ($pwdFindings.Count -gt 0) { 'Yellow' } else { 'Green' })

# ============================================================
# CHECK 6: Sensitivity Labels (Purview Information Protection)
# ------------------------------------------------------------
# License-gated. Free / non-Purview tenants cannot serve this endpoint, so the
# expected outcome here is NotLicensed or Blocked -- which is recorded as a
# first-class result rather than swallowed.
#
# Deliberate scope limit: DLP *policies* are NOT enumerable through Graph. They
# live behind Security & Compliance PowerShell (Connect-IPPSSession +
# Get-DlpCompliancePolicy), which needs a licensed tenant and a Windows-oriented
# module. Labels are the part Graph actually exposes, so labels are what this
# check covers. Claiming DLP coverage here would be claiming something the code
# does not do.
# ============================================================
Write-Host "[6/8] Checking sensitivity labels (Purview)..." -ForegroundColor Yellow

$labelFindings = @()
$labelIntent = 'Sensitivity labels published in the tenant, and whether any are marked as the default for new documents.'
try {
    $labelResponse = Invoke-WithRetry {
        Invoke-MgGraphRequest -Method GET -Uri 'v1.0/security/informationProtection/sensitivityLabels' -ErrorAction Stop
    }

    $labels = @($labelResponse.value)
    if ($labels.Count -eq 0) {
        $labelFindings += [PSCustomObject]@{
            LabelName   = '(none)'
            Message     = 'Tenant is licensed for sensitivity labels but has none published.'
            Severity    = 'Medium'
        }
    }
    else {
        foreach ($label in $labels) {
            $labelFindings += [PSCustomObject]@{
                LabelName   = $label.name
                LabelId     = $label.id
                IsActive    = $label.isActive
                Message     = 'Published label (informational inventory, not a defect).'
                Severity    = 'Info'
            }
        }
    }
    $checkStatus['Sensitivity_Labels'] = New-CheckStatus -Status 'Completed' -WhatItWouldCheck $labelIntent
}
catch {
    $kind = Get-GraphFailureKind -ErrorRecord $_
    Write-Host "  Not available ($kind) -- recorded, not hidden." -ForegroundColor DarkGray
    $labelFindings = @()
    $checkStatus['Sensitivity_Labels'] = New-CheckStatus -Status $kind `
        -Reason $_.Exception.Message `
        -WhatItWouldCheck $labelIntent
}

$findings['Sensitivity_Labels'] = $labelFindings
Write-Host "  Status: $($checkStatus['Sensitivity_Labels'].Status) | items: $($labelFindings.Count)" -ForegroundColor Gray

# ============================================================
# CHECK 7: Intune Device Compliance
# ------------------------------------------------------------
# License-gated in the same way as check 6.
# ============================================================
Write-Host "[7/8] Checking Intune device compliance..." -ForegroundColor Yellow

$intuneFindings = @()
$intuneIntent = 'Managed devices reporting a non-compliant or unknown compliance state against assigned compliance policies.'
try {
    $devices = Invoke-WithRetry {
        Get-MgDeviceManagementManagedDevice -All -ErrorAction Stop
    }

    foreach ($device in $devices) {
        if ($device.ComplianceState -ne 'compliant') {
            $intuneFindings += [PSCustomObject]@{
                DeviceName      = $device.DeviceName
                UserPrincipalName = $device.UserPrincipalName
                OS              = $device.OperatingSystem
                ComplianceState = $device.ComplianceState
                LastSyncDateTime = $device.LastSyncDateTime
                Severity        = if ($device.ComplianceState -eq 'noncompliant') { 'High' } else { 'Medium' }
            }
        }
    }
    $checkStatus['Intune_Compliance'] = New-CheckStatus -Status 'Completed' -WhatItWouldCheck $intuneIntent
}
catch {
    $kind = Get-GraphFailureKind -ErrorRecord $_
    Write-Host "  Not available ($kind) -- recorded, not hidden." -ForegroundColor DarkGray
    $intuneFindings = @()
    $checkStatus['Intune_Compliance'] = New-CheckStatus -Status $kind `
        -Reason $_.Exception.Message `
        -WhatItWouldCheck $intuneIntent
}

$findings['Intune_Compliance'] = $intuneFindings
Write-Host "  Status: $($checkStatus['Intune_Compliance'].Status) | non-compliant: $($intuneFindings.Count)" -ForegroundColor Gray

# ============================================================
# CHECK 8: App Registration Secret / Certificate Expiry
# ------------------------------------------------------------
# Runs on every tenant tier -- no license gate.
#
# This one points at the toolkit itself. README states that the interactive
# client-secret auth used here is a sandbox trade-off and that production should
# use OIDC federation or a managed identity. A long-lived client secret that
# nobody is tracking is exactly the failure that argument predicts, so the audit
# now measures it instead of only describing it.
# ============================================================
Write-Host "[8/8] Checking app registration secret expiry..." -ForegroundColor Yellow

$secretFindings = @()
$secretIntent = "App registration client secrets and certificates that are expired or expiring within $SecretExpiryWarningDays days."
try {
    $apps = Invoke-WithRetry {
        Get-MgApplication -All -Property Id,AppId,DisplayName,PasswordCredentials,KeyCredentials -ErrorAction Stop
    }

    $now = Get-Date
    foreach ($app in $apps) {
        $credentials = @()
        foreach ($pw in @($app.PasswordCredentials)) { $credentials += @{ Type = 'ClientSecret'; Cred = $pw } }
        foreach ($kc in @($app.KeyCredentials))      { $credentials += @{ Type = 'Certificate';  Cred = $kc } }

        foreach ($entry in $credentials) {
            $end = $entry.Cred.EndDateTime
            if (-not $end) { continue }

            $daysLeft = [math]::Round(($end - $now).TotalDays)
            if ($daysLeft -gt $SecretExpiryWarningDays) { continue }

            $secretFindings += [PSCustomObject]@{
                AppDisplayName = $app.DisplayName
                AppId          = $app.AppId
                CredentialType = $entry.Type
                CredentialName = $entry.Cred.DisplayName
                EndDateTime    = $end
                DaysUntilExpiry = $daysLeft
                Severity       = if ($daysLeft -lt 0) { 'Critical' } elseif ($daysLeft -le 7) { 'High' } else { 'Medium' }
            }
        }
    }
    $checkStatus['App_Secret_Expiry'] = New-CheckStatus -Status 'Completed' -WhatItWouldCheck $secretIntent
}
catch {
    $kind = Get-GraphFailureKind -ErrorRecord $_
    Write-Warning "App secret check did not run ($kind): $($_.Exception.Message)"
    $secretFindings = @()
    $checkStatus['App_Secret_Expiry'] = New-CheckStatus -Status $kind `
        -Reason $_.Exception.Message `
        -WhatItWouldCheck $secretIntent
}

$findings['App_Secret_Expiry'] = $secretFindings
Write-Host "  Found $($secretFindings.Count) credentials expiring within $SecretExpiryWarningDays days" -ForegroundColor $(if ($secretFindings.Count -gt 0) { 'Red' } else { 'Green' })

# ============================================================
# SUMMARY
# ============================================================
$duration = [math]::Round(((Get-Date) - $startTime).TotalSeconds, 2)

# Three numbers, not one. Collapsing them is how the 2026-04-13 log came to
# report "3 findings" when it held 1 real finding, 1 failed check and 1
# informational row. See docs/build-log.md 2026-08-27.
$allRows = @($findings.Values | ForEach-Object { $_ })
$actionableFindings  = @($allRows | Where-Object { $_.Severity -and $_.Severity -ne 'Info' }).Count
$informationalItems  = @($allRows | Where-Object { $_.Severity -eq 'Info' }).Count
$checksRun     = @($checkStatus.Values | Where-Object { $_.Status -eq 'Completed' }).Count
$checksNotRun  = @($checkStatus.Values | Where-Object { $_.Status -ne 'Completed' }).Count

Write-Host ""
Write-Host "=== Security Posture Summary ===" -ForegroundColor Cyan
foreach ($key in $checkRegistry.Keys) {
    $label  = $checkRegistry[$key].Label
    $status = if ($checkStatus.ContainsKey($key)) { $checkStatus[$key].Status } else { 'Failed' }
    $count  = @($findings[$key]).Count

    if ($status -eq 'Completed') {
        $colour = if ($count -gt 0) { 'Yellow' } else { 'Green' }
        Write-Host ("  {0,-24} {1,4}" -f "$label`:", $count) -ForegroundColor $colour
    }
    else {
        Write-Host ("  {0,-24} {1,4}   [{2}]" -f "$label`:", '--', $status) -ForegroundColor DarkGray
    }
}
Write-Host "  ────────────────────────────────"
Write-Host "  Actionable findings:      $actionableFindings"
Write-Host "  Informational items:      $informationalItems"
Write-Host "  Checks run / not run:     $checksRun / $checksNotRun"
Write-Host "  Duration:                 ${duration}s"
Write-Host ""
if ($checksNotRun -gt 0) {
    Write-Host "  Checks that did not run (reason recorded in the JSON log):" -ForegroundColor DarkGray
    foreach ($key in $checkRegistry.Keys) {
        if ($checkStatus.ContainsKey($key) -and $checkStatus[$key].Status -ne 'Completed') {
            Write-Host ("    - {0}: {1}" -f $checkRegistry[$key].Label, $checkStatus[$key].Status) -ForegroundColor DarkGray
        }
    }
    Write-Host ""
}

# ============================================================
# OUTPUT: JSON
# ============================================================
if ($OutputFormat -in @('Json', 'All')) {
    $logDir = Join-Path $PSScriptRoot '../../logs'
    if (-not (Test-Path $logDir)) { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }
    $logFile = Join-Path $logDir "security-audit-$(Get-Date -Format 'yyyyMMdd-HHmmss').json"

    # Version 2.0 -- schema change. v1.0 had a single TotalFindings number that
    # silently mixed real findings, informational rows and failed checks.
    # Anything reading v1.0 logs must not compare TotalFindings across versions.
    $auditLog = [PSCustomObject]@{
        Version             = '2.0'
        RunTimestamp        = $startTime.ToString('o')
        DurationSec         = $duration
        InactiveDays        = $InactiveDays
        SecretExpiryWarningDays = $SecretExpiryWarningDays
        TotalUsers          = $allUsers.Count
        ActionableFindings  = $actionableFindings
        InformationalItems  = $informationalItems
        ChecksRun           = $checksRun
        ChecksNotRun        = $checksNotRun
        CheckStatus         = $checkStatus
        Findings            = $findings
    }

    $auditLog | ConvertTo-Json -Depth 6 | Out-File $logFile -Encoding utf8
    Write-Host "JSON log: $logFile" -ForegroundColor Gray
}

# ============================================================
# OUTPUT: Excel
# ============================================================
if ($OutputFormat -in @('Excel', 'All')) {
    $excelDir = Join-Path $PSScriptRoot '../../logs'
    $excelFile = Join-Path $excelDir "security-audit-$(Get-Date -Format 'yyyyMMdd-HHmmss').xlsx"

    try {
        # Summary sheet
        $summaryData = @()
        foreach ($key in $checkRegistry.Keys) {
            $status = if ($checkStatus.ContainsKey($key)) { $checkStatus[$key].Status } else { 'Failed' }
            $summaryData += [PSCustomObject]@{
                Check    = $checkRegistry[$key].Label
                Status   = $status
                Count    = if ($status -eq 'Completed') { @($findings[$key]).Count } else { $null }
                Severity = $checkRegistry[$key].Severity
                Reason   = if ($checkStatus.ContainsKey($key)) { $checkStatus[$key].Reason } else { '' }
            }
        }
        $summaryData += [PSCustomObject]@{ Check = 'ACTIONABLE FINDINGS'; Status = ''; Count = $actionableFindings; Severity = ''; Reason = '' }
        $summaryData += [PSCustomObject]@{ Check = 'INFORMATIONAL ITEMS'; Status = ''; Count = $informationalItems; Severity = ''; Reason = '' }

        $summaryData | Export-Excel -Path $excelFile -WorksheetName 'Summary' -AutoSize -TableName 'Summary' -TableStyle Medium2

        # Individual sheets per check
        foreach ($key in $findings.Keys) {
            if ($findings[$key].Count -gt 0) {
                $findings[$key] | Export-Excel -Path $excelFile -WorksheetName $key -AutoSize -TableName $key -TableStyle Medium6 -Append
            }
        }

        Write-Host "Excel report: $excelFile" -ForegroundColor Gray
    }
    catch {
        Write-Warning "Excel export failed (is ImportExcel installed?): $($_.Exception.Message)"
    }
}

Write-Host ""
if ($actionableFindings -gt 0) {
    Write-Host "Action required: $actionableFindings actionable finding(s) above." -ForegroundColor Yellow
} elseif ($checksNotRun -gt 0) {
    Write-Host "No actionable findings -- but $checksNotRun check(s) did not run, so this is not a clean bill of health." -ForegroundColor Yellow
} else {
    Write-Host "No actionable findings, and every check ran." -ForegroundColor Green
}
