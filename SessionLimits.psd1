@{
    RootModule        = 'SessionLimits.Admin.psm1'
    ModuleVersion     = '1.0.0'
    GUID              = '8feaa994-5733-40ed-b994-81ed72558911'
    Author            = 'rjain'
    Description       = 'Daily screen-time quotas and curfew for Windows local accounts.'
    PowerShellVersion = '5.1'

    # Named explicitly rather than '*' so PowerShell can auto-load the module on
    # first use of any of these, without having to execute it to find out.
    FunctionsToExport = @(
        'Add-SLUser', 'Set-SLQuota', 'Set-SLCurfew', 'Grant-SLBonus', 'Reset-SLToday',
        'Suspend-SLUser', 'Resume-SLUser', 'Enable-SLUser', 'Disable-SLUser',
        'Get-SLStatus', 'Show-SLMenu', 'Set-SLIdleThreshold', 'Get-SLHelp', 'Sync-SLLogonHours', 'Test-SLElevated'
    )
    AliasesToExport   = @('sl-menu', 'sl-help')
    CmdletsToExport   = @()
    VariablesToExport = @()

    PrivateData = @{
        PSData = @{
            Tags       = @('Windows', 'ParentalControl', 'ScreenTime', 'TaskScheduler')
            LicenseUri = 'https://github.com/rjain/win-session-limits/blob/main/LICENSE'
            ProjectUri = 'https://github.com/rjain/win-session-limits'
        }
    }
}
