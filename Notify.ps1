#Requires -Version 5.1
<#
    Notify.ps1 - the notifier. Runs AS THE LOGGED-ON USER, inside their session,
    triggered by Enforce.ps1 via `schtasks /run`.

    It must not run as SYSTEM: session 0 is non-interactive and has no audio
    endpoint, so a sound played from there is silently discarded.

    This is a courtesy layer. The user can kill it; the SYSTEM-side logoff still fires.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

$publicDir = 'C:\ProgramData\SessionLimits\public'
$payload   = Join-Path $publicDir "$env:USERNAME.notify.json"
if (-not (Test-Path $payload)) { exit 0 }

try { $n = Get-Content $payload -Raw -Encoding UTF8 | ConvertFrom-Json } catch { exit 0 }

# Ignore anything left over from a previous warning.
try { if (((Get-Date) - [datetime]::Parse($n.stamp)).TotalMinutes -gt 2) { exit 0 } } catch { exit 0 }

$mins   = [int]$n.minutes
$final  = [bool]$n.final
$reason = [string]$n.reason

$headline = "$mins minute$(if ($mins -ne 1) { 's' }) left"
$detail   = if ($reason -eq 'curfew') { 'Curfew starts then - you will be signed out.' }
            else { "Daily limit reached then - you will be signed out." }
$detail  += "`nSave your work now. Unsaved changes will be lost."

# 1. Audio first - it is the only layer that survives an exclusive-fullscreen app.
try {
    $wav = 'C:\Windows\Media\Alarm01.wav'
    if (-not (Test-Path $wav)) { $wav = 'C:\Windows\Media\Windows Exclamation.wav' }
    if (Test-Path $wav) {
        $player = New-Object System.Media.SoundPlayer $wav
        $player.Play()
        if ($final) { Start-Sleep -Milliseconds 700; $player.Play() }
    } else {
        [System.Console]::Beep(880, 400)
    }
} catch { }

# 2. On the last warning only, force the desktop forward. This is the one thing that
#    reliably beats true exclusive-fullscreen DirectX; too aggressive for earlier bands.
if ($final) {
    try { (New-Object -ComObject Shell.Application).MinimizeAll() } catch { }
    Start-Sleep -Milliseconds 300
}

# 3. Topmost overlay across every monitor - covers borderless-fullscreen, the common case.
try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen

    $form                 = New-Object System.Windows.Forms.Form
    $form.FormBorderStyle = 'None'
    $form.StartPosition   = 'Manual'
    $form.Bounds          = $vs
    $form.TopMost         = $true
    $form.ShowInTaskbar   = $false
    $form.BackColor       = [System.Drawing.Color]::FromArgb(20, 20, 24)
    $form.Opacity         = $(if ($final) { 0.92 } else { 0.80 })

    $lblBig           = New-Object System.Windows.Forms.Label
    $lblBig.Text      = $headline
    $lblBig.ForeColor = $(if ($final) { [System.Drawing.Color]::FromArgb(255, 120, 120) }
                          else        { [System.Drawing.Color]::White })
    $lblBig.Font      = New-Object System.Drawing.Font('Segoe UI', 64, [System.Drawing.FontStyle]::Bold)
    $lblBig.TextAlign = 'MiddleCenter'
    $lblBig.Dock      = 'Top'
    $lblBig.Height    = [int]($vs.Height * 0.45)

    $lblSub           = New-Object System.Windows.Forms.Label
    $lblSub.Text      = "$detail`n`n(this closes by itself - press Esc to dismiss)"
    $lblSub.ForeColor = [System.Drawing.Color]::FromArgb(220, 220, 220)
    $lblSub.Font      = New-Object System.Drawing.Font('Segoe UI', 20)
    $lblSub.TextAlign = 'MiddleCenter'
    $lblSub.Dock      = 'Fill'

    $form.Controls.Add($lblSub)
    $form.Controls.Add($lblBig)

    # Never trap the session: always self-dismiss.
    $timer          = New-Object System.Windows.Forms.Timer
    $timer.Interval = $(if ($final) { 15000 } else { 9000 })
    $timer.Add_Tick({ $timer.Stop(); $form.Close() })
    $timer.Start()

    $form.KeyPreview = $true
    $form.Add_KeyDown({ if ($_.KeyCode -eq 'Escape') { $form.Close() } })
    $form.Add_Shown({ $form.Activate() })

    [void]$form.ShowDialog()
    $form.Dispose()
} catch { }

exit 0
