# Pester 5 tests for Get-CheckStatus.ps1
#
# Run locally: Invoke-Pester -Path ./tests/Get-CheckStatus.Tests.ps1
# Pure logic — no Graph connection required. Graph failures are simulated by
# building ErrorRecords with representative exception messages.
#
# Regression context: the 2026-04-13 audit log reported "3 findings" that were
# really 1 finding + 1 failed check + 1 informational row. The failed check had
# been written into the finding list as a synthetic row with Severity 'Error'.
# These tests lock in the separation between "what the check found" and
# "whether the check ran at all".

BeforeAll {
    $script:HelperPath = Resolve-Path (Join-Path $PSScriptRoot '..' 'modules/M365Helper/Get-CheckStatus.ps1')
    . $script:HelperPath

    function New-FakeError {
        param([string]$Message)
        [System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new($Message),
            'FakeGraphError',
            [System.Management.Automation.ErrorCategory]::NotSpecified,
            $null
        )
    }
}

Describe 'New-CheckStatus' {

    Context 'Shape of the returned record' {

        It 'returns Status, Reason and WhatItWouldCheck' {
            $status = New-CheckStatus -Status 'Completed'
            $status.PSObject.Properties.Name | Should -Contain 'Status'
            $status.PSObject.Properties.Name | Should -Contain 'Reason'
            $status.PSObject.Properties.Name | Should -Contain 'WhatItWouldCheck'
        }

        It 'preserves the reason and the intent text' {
            $status = New-CheckStatus -Status 'NotLicensed' -Reason 'no service plan' -WhatItWouldCheck 'published sensitivity labels'
            $status.Status           | Should -Be 'NotLicensed'
            $status.Reason           | Should -Be 'no service plan'
            $status.WhatItWouldCheck | Should -Be 'published sensitivity labels'
        }

        It 'keeps the intent text even when the check could not run' {
            # A check that never ran still has to document what it inspects,
            # otherwise "not run" is indistinguishable from "not implemented".
            $status = New-CheckStatus -Status 'Blocked' -WhatItWouldCheck 'Intune device compliance state'
            $status.WhatItWouldCheck | Should -Not -BeNullOrEmpty
        }
    }

    Context 'Allowed statuses' {

        It 'accepts each of the four defined statuses' {
            foreach ($value in @('Completed', 'NotLicensed', 'Blocked', 'Failed')) {
                (New-CheckStatus -Status $value).Status | Should -Be $value
            }
        }

        It 'rejects a status outside the set' {
            # 'Error' is specifically rejected: that was the severity value used
            # by the synthetic CHECK FAILED finding row this model replaces.
            { New-CheckStatus -Status 'Error' } | Should -Throw
        }
    }
}

Describe 'Get-GraphFailureKind' {

    Context 'Explicit licensing signals' {

        It 'classifies the free-tenant SignInActivity error as NotLicensed' {
            $err = New-FakeError -Message 'Neither tenant is B2C or tenant doesn''t have premium license (NonPremiumTenant)'
            Get-GraphFailureKind -ErrorRecord $err | Should -Be 'NotLicensed'
        }

        It 'classifies a missing service plan as NotLicensed' {
            $err = New-FakeError -Message 'The tenant does not have a service plan for this feature'
            Get-GraphFailureKind -ErrorRecord $err | Should -Be 'NotLicensed'
        }
    }

    Context 'Ambiguous authorization failures' {

        It 'classifies 403 as Blocked rather than guessing NotLicensed' {
            # Graph returns 403 both for "your plan lacks this" and for "your app
            # registration lacks the scope". Picking one would be a fabricated
            # diagnosis, so the ambiguity is recorded instead of resolved.
            $err = New-FakeError -Message 'Response status code does not indicate success: 403 (Forbidden).'
            Get-GraphFailureKind -ErrorRecord $err | Should -Be 'Blocked'
        }

        It 'classifies Authorization_RequestDenied as Blocked' {
            $err = New-FakeError -Message 'Authorization_RequestDenied: Insufficient privileges to complete the operation.'
            Get-GraphFailureKind -ErrorRecord $err | Should -Be 'Blocked'
        }

        It 'classifies 401 as Blocked' {
            $err = New-FakeError -Message 'Response status code does not indicate success: 401 (Unauthorized).'
            Get-GraphFailureKind -ErrorRecord $err | Should -Be 'Blocked'
        }
    }

    Context 'Everything else' {

        It 'classifies an unrelated failure as Failed' {
            $err = New-FakeError -Message 'The remote name could not be resolved: graph.microsoft.com'
            Get-GraphFailureKind -ErrorRecord $err | Should -Be 'Failed'
        }

        It 'classifies a throttling error as Failed, not as a licensing problem' {
            $err = New-FakeError -Message 'Too many requests (429). Retry later.'
            Get-GraphFailureKind -ErrorRecord $err | Should -Be 'Failed'
        }

        It 'never returns a status outside the four defined values' {
            $messages = @(
                'premium license required',
                '403 Forbidden',
                'boom',
                ''
            )
            foreach ($message in $messages) {
                $kind = Get-GraphFailureKind -ErrorRecord (New-FakeError -Message $message)
                $kind | Should -BeIn @('Completed', 'NotLicensed', 'Blocked', 'Failed')
            }
        }
    }
}

Describe 'Findings and status stay separate' {

    Context 'The invariant the 2026-04-13 log violated' {

        It 'produces a status object that is not itself a finding row' {
            # A finding row carries a Severity. A status record must not, so it
            # can never be swept into a finding count by a Where-Object Severity
            # filter.
            $status = New-CheckStatus -Status 'Failed' -Reason 'boom'
            $status.PSObject.Properties.Name | Should -Not -Contain 'Severity'
        }

        It 'lets a caller count actionable findings without counting failures' {
            # Mirrors the summary logic in Get-SecurityPosture.ps1.
            $findings = @(
                [PSCustomObject]@{ Severity = 'Critical' }
                [PSCustomObject]@{ Severity = 'Info' }
            )
            $status = New-CheckStatus -Status 'Failed' -Reason 'check did not run'

            $actionable = @($findings | Where-Object { $_.Severity -and $_.Severity -ne 'Info' }).Count
            $informational = @($findings | Where-Object { $_.Severity -eq 'Info' }).Count

            $actionable    | Should -Be 1
            $informational | Should -Be 1
            # Under the old model this scenario reported 3.
            ($actionable + $informational) | Should -Be 2
            $status.Status | Should -Be 'Failed'
        }
    }
}
