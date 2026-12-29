<#
.SYNOPSIS
    Check-status primitives for the security posture audit.

.DESCRIPTION
    Extracted from Get-SecurityPosture.ps1 so they can be unit-tested without a
    live Graph connection (the audit script exits early when Get-MgContext is
    null, which made in-script helpers untestable).

    Why these exist: findings and check status are different things. Before this
    split, a check that failed injected a synthetic 'CHECK FAILED' row into its
    own finding list, and that row was counted as a security finding. The
    2026-04-13 audit log shows the consequence -- "3 findings" was really
    1 finding + 1 failed check + 1 informational row.
#>

function New-CheckStatus {
    <#
        .SYNOPSIS
            Builds the status record for one check.
        .PARAMETER Status
            Completed   -- ran, result is trustworthy
            NotLicensed -- the tenant plan does not include this capability
            Blocked     -- 401/403; license OR permission, and the error alone
                           does not tell us which. Recorded honestly as unknown.
            Failed      -- anything else
        .PARAMETER WhatItWouldCheck
            Human-readable description of what this check inspects when it CAN
            run. Kept in the log so a non-running check still documents intent.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('Completed', 'NotLicensed', 'Blocked', 'Failed')]
        [string]$Status,
        [string]$Reason = '',
        [string]$WhatItWouldCheck = ''
    )
    [PSCustomObject]@{
        Status           = $Status
        Reason           = $Reason
        WhatItWouldCheck = $WhatItWouldCheck
    }
}

function Get-GraphFailureKind {
    <#
        .SYNOPSIS
            Classifies a Graph exception as NotLicensed / Blocked / Failed.
        .DESCRIPTION
            Only an explicit licensing signal is reported as NotLicensed. A bare
            401/403 is reported as Blocked, because Graph returns the same status
            for "your plan lacks this" and "your app registration lacks the
            scope" -- and guessing between them would be a fabricated diagnosis.
    #>
    param([Parameter(Mandatory)]$ErrorRecord)

    $message = [string]$ErrorRecord.Exception.Message

    if ($message -match 'NonPremiumTenant|premium license|not licensed|no service plan|does not have a service plan|subscription') {
        return 'NotLicensed'
    }
    if ($message -match 'Forbidden|Unauthorized|\b401\b|\b403\b|Authorization_RequestDenied|AccessDenied') {
        return 'Blocked'
    }
    return 'Failed'
}
