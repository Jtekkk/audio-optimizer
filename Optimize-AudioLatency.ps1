<#
.SYNOPSIS
    Windows Audio Latency Optimizer -- audit, apply, or revert a curated set of
    reversible tweaks for very low round-trip audio latency (ASIO-focused).

.DESCRIPTION
    Thin command-line front end over src/AudioOptimizer.psm1.

      Audit   (default)  Read-only. Shows which optimizations are currently
                         active. Does not change anything.
      Apply              Applies the tweaks, capturing a backup first.
      Revert             Restores everything from the backup store.

    Apply/Revert require Administrator rights; the script self-elevates.

.PARAMETER Action
    Audit | Apply | Revert. Defaults to Audit.

.PARAMETER Category
    Limit to one or more categories: Power, Multimedia, Kernel, System, Devices, Services.

.PARAMETER Id
    Limit to specific tweak Ids (see Audit output).

.PARAMETER BackupPath
    Where the JSON backup store lives. Defaults to
    %LOCALAPPDATA%\AudioOptimizer\backup.json.

.PARAMETER Force
    Apply a tweak even if it already reports as applied.

.PARAMETER NoElevate
    Do not attempt to self-elevate (fail instead if not admin).

.EXAMPLE
    .\Optimize-AudioLatency.ps1
    Shows the audit table.

.EXAMPLE
    .\Optimize-AudioLatency.ps1 -Action Apply
    Applies all balanced tweaks (prompts for elevation).

.EXAMPLE
    .\Optimize-AudioLatency.ps1 -Action Apply -Category Power,Multimedia
    Applies only the power-plan and MMCSS tweaks.

.EXAMPLE
    .\Optimize-AudioLatency.ps1 -Action Revert
    Undoes everything recorded in the backup store.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Audit', 'Apply', 'Revert')]
    [string]$Action = 'Audit',

    [ValidateSet('Power', 'Multimedia', 'Kernel', 'System', 'Devices', 'Services')]
    [string[]]$Category,

    [string[]]$Id,

    # Safe = only the Low-risk tweaks (no reboot, no service/device/boot changes).
    # Full = everything (default).
    [ValidateSet('Safe', 'Full')]
    [string]$Preset = 'Full',

    [string]$BackupPath,

    [switch]$Force,

    [switch]$NoElevate
)

# A preset is just a risk filter the engine understands.
$riskFilter = if ($Preset -eq 'Safe') { @('Low') } else { $null }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# __STRIP_IMPORT_BEGIN__  (the build tool replaces this region with the inlined
# module body when producing a single standalone script for the .exe)
$modulePath = Join-Path $PSScriptRoot 'src\AudioOptimizer.psm1'
if (-not (Test-Path $modulePath)) { throw "Cannot find module at $modulePath" }
Import-Module $modulePath -Force
# __STRIP_IMPORT_END__

# Detect compiled-exe vs .ps1 so self-elevation can relaunch the right thing.
$script:SelfPath = $null
try { $script:SelfPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch { }
$script:RunningAsExe = $script:SelfPath -and ($script:SelfPath -notmatch '(?i)\\(powershell|pwsh)\.exe$')

if (-not (Test-IsWindows)) {
    Write-AoLog 'This tool only does anything useful on Windows.' -Level Error
    return
}

# Initialise logging next to the backup store.
if (-not $BackupPath) { $BackupPath = Get-DefaultBackupPath }
$logPath = Join-Path (Split-Path -Parent $BackupPath) 'audio-optimizer.log'
Initialize-AoLog -Path $logPath

function Invoke-SelfElevation {
    # Relaunch the current script with the same arguments under an elevated host.
    param([string]$Reason)
    Write-AoLog "$Reason Requesting Administrator elevation..." -Level Warn

    if ($script:RunningAsExe) {
        # Relaunch the compiled exe itself; it forwards args to this param block.
        $target = $script:SelfPath
        $argList = @('-Action', $Action, '-Preset', $Preset, '-NoElevate')
    } else {
        $target = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Action', $Action, '-Preset', $Preset, '-NoElevate')
    }
    if ($Category)   { $argList += '-Category'; $argList += ($Category -join ',') }
    if ($Id)         { $argList += '-Id';       $argList += ($Id -join ',') }
    if ($BackupPath) { $argList += '-BackupPath'; $argList += "`"$BackupPath`"" }
    if ($Force)      { $argList += '-Force' }

    try {
        Start-Process -FilePath $target -ArgumentList $argList -Verb RunAs | Out-Null
        Write-AoLog 'An elevated window was launched. This window can be closed.' -Level Info
    } catch {
        Write-AoLog "Elevation was cancelled or failed: $($_.Exception.Message)" -Level Error
    }
}

$banner = @'
  ___      _   _         _              ___       _   _       _
 / _ \    | | (_)       | |            / _ \     | | (_)     (_)
/ /_\ \ _ | |_ _   ___  | |  ___      / /_\ \  __| |_ _ ___  _ _____ _ __
|  _  || || | || |/ _ \ | | / _ \     |  _  |/ _` | | | / _ \| |_  /| '__|
| | | || || |_| || (_) || || (_) |    | | | | (_| | | | (_) | |/ / | |
\_| |_/ \___/ \__,_|\___/ |_| \___/     \_| |_/\__,_|_| |_\___/|_/___||_|
                  Windows low-latency audio optimizer
'@
Write-Host $banner -ForegroundColor Cyan
Write-Host ''

switch ($Action) {
    'Audit' {
        Invoke-AudioAudit -Category $Category -Id $Id -Risk $riskFilter | Out-Null
    }
    'Apply' {
        if (-not (Test-IsAdmin)) {
            if ($NoElevate) { throw 'Administrator rights are required. Re-run from an elevated prompt.' }
            Invoke-SelfElevation -Reason 'Apply needs to change system settings.'
            return
        }
        Invoke-AudioApply -BackupPath $BackupPath -Category $Category -Id $Id -Risk $riskFilter -Force:$Force -WhatIf:$WhatIfPreference
    }
    'Revert' {
        if (-not (Test-IsAdmin)) {
            if ($NoElevate) { throw 'Administrator rights are required. Re-run from an elevated prompt.' }
            Invoke-SelfElevation -Reason 'Revert needs to change system settings.'
            return
        }
        Invoke-AudioRevert -BackupPath $BackupPath -Category $Category -Id $Id -Risk $riskFilter -WhatIf:$WhatIfPreference
    }
}
