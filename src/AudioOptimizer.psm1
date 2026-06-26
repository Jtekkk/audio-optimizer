<#
.SYNOPSIS
    Core engine and tweak registry for the Windows Audio Latency Optimizer.

.DESCRIPTION
    This module exposes a small, data-driven framework for applying and reverting
    a curated set of Windows tweaks that reduce round-trip audio latency and, more
    importantly, eliminate the DPC/ISR latency spikes that cause audible dropouts
    when running at small ASIO buffer sizes.

    Every tweak is fully reversible: before a tweak is applied the engine captures
    its prior state into a JSON backup store. `Invoke-AudioRevert` replays that
    store to restore the machine.

    Author note: this toolkit is intended for a dedicated audio workstation. The
    defaults are "balanced" -- well established, low risk, and reversible. See the
    README for the rationale behind each tweak.
#>

#Requires -Version 5.1

Set-StrictMode -Version Latest

# ---------------------------------------------------------------------------
# region Constants
# ---------------------------------------------------------------------------

# Well-known power scheme GUIDs (stable across Windows installs).
$script:GUID_HighPerformance    = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
$script:GUID_UltimatePerformance = 'e9a42b02-d5df-448d-aa00-03f14749eb61'

# Name we give to the duplicated power scheme we create and own. Reverting
# deletes this scheme, so the user's existing schemes are never mutated.
$script:AudioSchemeName = 'Audio Low Latency'
$script:AudioSchemeDesc = 'Created by audio-optimizer. Tuned for low round-trip audio latency.'

# powercfg subgroup / setting aliases used below.
$script:SUB_PROCESSOR  = 'SUB_PROCESSOR'
$script:SUB_USB        = '2a737441-1930-4402-8d77-b2bebba308a3'
$script:SUB_PCIEXPRESS = 'SUB_PCIEXPRESS'
$script:SUB_DISK       = 'SUB_DISK'

# Registry paths referenced from tweak scriptblocks. These MUST live at script
# scope: a scriptblock is bound to the module's session state, so when the engine
# later invokes it from another function only $script:-scoped names resolve.
$script:mmProfile = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
$script:proAudio  = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Pro Audio'

# endregion

# ---------------------------------------------------------------------------
# region Logging
# ---------------------------------------------------------------------------

$script:LogFile = $null
$script:LogSink = $null

function Initialize-AoLog {
    param([string]$Path)
    $script:LogFile = $Path
    if ($Path) {
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    }
}

function Set-AoLogSink {
    # Register an optional callback that receives every log message. The GUI uses
    # this to mirror engine output into its log pane. Pass $null to clear it.
    param([scriptblock]$Callback)
    $script:LogSink = $Callback
}

function Write-AoLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Info', 'Success', 'Warn', 'Error', 'Step')]
        [string]$Level = 'Info'
    )
    $stamp = (Get-Date).ToString('HH:mm:ss')
    $prefix = switch ($Level) {
        'Info'    { '[*]'; break }
        'Success' { '[+]'; break }
        'Warn'    { '[!]'; break }
        'Error'   { '[x]'; break }
        'Step'    { '==>'; break }
    }
    $color = switch ($Level) {
        'Info'    { 'Gray' }
        'Success' { 'Green' }
        'Warn'    { 'Yellow' }
        'Error'   { 'Red' }
        'Step'    { 'Cyan' }
    }
    Write-Host "$prefix $Message" -ForegroundColor $color
    if ($script:LogFile) {
        try { "$stamp $prefix $Message" | Out-File -FilePath $script:LogFile -Append -Encoding utf8 } catch { }
    }
    if ($script:LogSink) {
        try { & $script:LogSink "$prefix $Message" $Level } catch { }
    }
}

# endregion

# ---------------------------------------------------------------------------
# region Privilege / environment helpers
# ---------------------------------------------------------------------------

function Test-IsAdmin {
    [CmdletBinding()]
    param()
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-IsWindows {
    # On Windows PowerShell 5.1 the automatic $IsWindows variable does not exist.
    if (Get-Variable -Name IsWindows -Scope Global -ErrorAction SilentlyContinue) {
        return [bool]$IsWindows
    }
    return $true
}

# endregion

# ---------------------------------------------------------------------------
# region Low-level utilities used by tweaks
# ---------------------------------------------------------------------------

function Invoke-PowerCfg {
    # Thin wrapper that returns powercfg stdout as a single string and surfaces
    # a non-zero exit code as a terminating error so callers can try/catch.
    param([Parameter(Mandatory)][string[]]$Arguments)
    $out = & powercfg.exe @Arguments 2>&1
    $text = ($out | Out-String)
    if ($LASTEXITCODE -ne 0) {
        throw "powercfg $($Arguments -join ' ') failed (exit $LASTEXITCODE): $text"
    }
    return $text
}

function Get-ActivePowerSchemeGuid {
    $text = Invoke-PowerCfg -Arguments @('/getactivescheme')
    if ($text -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
        return $Matches[1]
    }
    return $null
}

function Get-PowerSchemeName {
    param([Parameter(Mandatory)][string]$Guid)
    try {
        $text = Invoke-PowerCfg -Arguments @('/query', $Guid)
        if ($text -match 'Power Scheme GUID:\s*[0-9a-fA-F-]+\s*\(([^)]+)\)') { return $Matches[1] }
    } catch { }
    return $null
}

function Test-PowerSchemeExists {
    param([Parameter(Mandatory)][string]$Guid)
    try { Invoke-PowerCfg -Arguments @('/query', $Guid) | Out-Null; return $true } catch { return $false }
}

function Backup-RegistryValue {
    # Returns a portable description of a registry value's current state so it can
    # be restored later (including "did not exist" so restore can delete it).
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name
    )
    $entry = [ordered]@{ Kind = 'Registry'; Path = $Path; Name = $Name; Existed = $false; Value = $null; ValueKind = $null }
    if (Test-Path $Path) {
        $prop = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
        if ($null -ne $prop -and ($prop.PSObject.Properties.Name -contains $Name)) {
            $entry.Existed = $true
            $entry.Value = $prop.$Name
            try {
                $rk = Get-Item -Path $Path
                $entry.ValueKind = $rk.GetValueKind($Name).ToString()
            } catch { $entry.ValueKind = 'DWord' }
        }
    }
    return $entry
}

function Set-RegistryValueForced {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Value,
        [Microsoft.Win32.RegistryValueKind]$Kind = [Microsoft.Win32.RegistryValueKind]::DWord
    )
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
    New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Kind -Force | Out-Null
}

function Restore-RegistryValue {
    param([Parameter(Mandatory)]$Entry)
    if ($Entry.Existed) {
        $kind = [Microsoft.Win32.RegistryValueKind]::DWord
        if ($Entry.ValueKind) {
            try { $kind = [Microsoft.Win32.RegistryValueKind]$Entry.ValueKind } catch { }
        }
        Set-RegistryValueForced -Path $Entry.Path -Name $Entry.Name -Value $Entry.Value -Kind $kind
    } else {
        if (Test-Path $Entry.Path) {
            Remove-ItemProperty -Path $Entry.Path -Name $Entry.Name -ErrorAction SilentlyContinue
        }
    }
}

function Get-RegistryValueOrNull {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name)
    if (-not (Test-Path $Path)) { return $null }
    $prop = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
    if ($null -ne $prop -and ($prop.PSObject.Properties.Name -contains $Name)) { return $prop.$Name }
    return $null
}

function Get-BcdValue {
    # Reads a single value from the current boot entry, or $null if unset.
    param([Parameter(Mandatory)][string]$Name)
    $out = & bcdedit.exe /enum '{current}' 2>&1 | Out-String
    foreach ($line in ($out -split "`r?`n")) {
        if ($line -match "^\s*$([regex]::Escape($Name))\s+(.+?)\s*$") { return $Matches[1] }
    }
    return $null
}

function Get-PowerManagedDevices {
    # Correlates the MSPower_DeviceEnable WMI instances (the backing store for
    # "Allow the computer to turn off this device to save power") with PnP devices
    # of a given setup class. Returns CIM instances with an added FriendlyName.
    param([Parameter(Mandatory)][string]$PnpClass)

    $power = Get-CimInstance -Namespace 'root/wmi' -ClassName 'MSPower_DeviceEnable' -ErrorAction Stop
    $pnp = Get-PnpDevice -Class $PnpClass -ErrorAction SilentlyContinue
    if (-not $pnp) { return @() }

    # MSPower InstanceName looks like "<PNP InstanceId>_0"; normalise for matching.
    $pnpMap = @{}
    foreach ($d in $pnp) { $pnpMap[$d.InstanceId.ToUpperInvariant()] = $d }

    $result = @()
    foreach ($p in $power) {
        $key = $p.InstanceName.ToUpperInvariant()
        if ($key.EndsWith('_0')) { $key = $key.Substring(0, $key.Length - 2) }
        if ($pnpMap.ContainsKey($key)) {
            $p | Add-Member -NotePropertyName FriendlyName -NotePropertyValue $pnpMap[$key].FriendlyName -Force
            $result += $p
        }
    }
    return $result
}

# endregion

# ---------------------------------------------------------------------------
# region Tweak registry
# ---------------------------------------------------------------------------

function Get-AudioTweaks {
    <#
    .SYNOPSIS
        Returns the ordered list of tweak definitions.

    .DESCRIPTION
        Each tweak is a hashtable with:
            Id        - stable identifier (used as the backup key)
            Name      - human readable summary
            Category  - grouping for filtering / display
            Risk      - Low | Medium  (no High tweaks ship in the balanced set)
            Rationale - why this helps audio latency
            IsApplied - scriptblock -> [bool], current state
            Backup    - scriptblock -> object captured before Apply
            Apply     - scriptblock, performs the change
            Restore   - scriptblock(param($backup)), reverts using the backup
    #>
    [CmdletBinding()]
    param()

    $tweaks = New-Object System.Collections.Generic.List[object]

    # --- Power: dedicated low-latency power scheme -------------------------
    $tweaks.Add(@{
        Id        = 'Power.AudioScheme'
        Name      = "Create & activate '$script:AudioSchemeName' power plan (no core parking, CPU pinned to 100%, USB/PCIe/disk power saving off)"
        Category  = 'Power'
        Risk      = 'Low'
        Rationale = 'Core parking and CPU frequency scaling are the #1 cause of audio glitches at small buffers. A dedicated plan pins all cores on at full clock and disables USB selective suspend, PCIe ASPM, and disk spindown -- all common DPC-spike sources.'
        IsApplied = {
            $active = Get-ActivePowerSchemeGuid
            if (-not $active) { return $false }
            return ((Get-PowerSchemeName -Guid $active) -eq $script:AudioSchemeName)
        }
        Backup    = {
            [ordered]@{ OriginalActiveGuid = (Get-ActivePowerSchemeGuid); CreatedGuid = $null }
        }
        Apply     = {
            # Duplicate from Ultimate Performance if available, else High Performance.
            $source = $script:GUID_HighPerformance
            if (Test-PowerSchemeExists -Guid $script:GUID_UltimatePerformance) {
                $source = $script:GUID_UltimatePerformance
            }
            $dupText = Invoke-PowerCfg -Arguments @('-duplicatescheme', $source)
            if ($dupText -notmatch '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
                throw "Could not parse duplicated scheme GUID from powercfg output."
            }
            $guid = $Matches[1]
            $script:LastCreatedSchemeGuid = $guid   # surfaced to engine to record in backup

            Invoke-PowerCfg -Arguments @('-changename', $guid, $script:AudioSchemeName, $script:AudioSchemeDesc) | Out-Null

            # Processor: disable core parking, pin minimum state to 100%.
            foreach ($mode in @('-setacvalueindex', '-setdcvalueindex')) {
                Invoke-PowerCfg -Arguments @($mode, $guid, $script:SUB_PROCESSOR, 'CPMINCORES', '100') | Out-Null
                Invoke-PowerCfg -Arguments @($mode, $guid, $script:SUB_PROCESSOR, 'PROCTHROTTLEMIN', '100') | Out-Null
                # USB selective suspend off.
                Invoke-PowerCfg -Arguments @($mode, $guid, $script:SUB_USB, 'USBSELECTIVESUSPEND', '0') | Out-Null
                # PCI Express ASPM off.
                Invoke-PowerCfg -Arguments @($mode, $guid, $script:SUB_PCIEXPRESS, 'ASPM', '0') | Out-Null
                # Disk: never spin down (0 = never).
                Invoke-PowerCfg -Arguments @($mode, $guid, $script:SUB_DISK, 'DISKIDLE', '0') | Out-Null
            }

            Invoke-PowerCfg -Arguments @('-setactive', $guid) | Out-Null
            Write-AoLog "Activated power scheme '$script:AudioSchemeName' ($guid)." -Level Success
        }
        Restore   = {
            param($backup)
            if ($backup.OriginalActiveGuid) {
                try { Invoke-PowerCfg -Arguments @('-setactive', $backup.OriginalActiveGuid) | Out-Null } catch { }
            }
            if ($backup.CreatedGuid) {
                # Cannot delete the active scheme; we just reactivated the original above.
                try { Invoke-PowerCfg -Arguments @('-delete', $backup.CreatedGuid) | Out-Null } catch { }
            }
        }
    })

    # --- Multimedia: MMCSS system responsiveness --------------------------
    $tweaks.Add(@{
        Id        = 'Mmcss.SystemResponsiveness'
        Name      = 'Set MMCSS SystemResponsiveness to 0 (reserve no CPU for background tasks)'
        Category  = 'Multimedia'
        Risk      = 'Low'
        Rationale = 'By default Windows reserves 20% of CPU for low-priority background work via the Multimedia Class Scheduler. Setting SystemResponsiveness to 0 hands that headroom to real-time audio threads.'
        IsApplied = { (Get-RegistryValueOrNull -Path $mmProfile -Name 'SystemResponsiveness') -eq 0 }
        Backup    = { Backup-RegistryValue -Path $mmProfile -Name 'SystemResponsiveness' }
        Apply     = { Set-RegistryValueForced -Path $mmProfile -Name 'SystemResponsiveness' -Value 0 -Kind DWord }
        Restore   = { param($backup) Restore-RegistryValue $backup }
    })

    $tweaks.Add(@{
        Id        = 'Mmcss.NetworkThrottling'
        Name      = 'Disable network throttling (NetworkThrottlingIndex = 0xFFFFFFFF)'
        Category  = 'Multimedia'
        Risk      = 'Low'
        Rationale = 'The network throttling mechanism periodically interrupts to limit multimedia traffic; disabling it removes a recurring timer-driven DPC source on audio workstations.'
        IsApplied = {
            # A REG_DWORD of 0xFFFFFFFF reads back as the signed Int32 -1.
            $v = Get-RegistryValueOrNull -Path $mmProfile -Name 'NetworkThrottlingIndex'
            return ($v -eq -1)
        }
        Backup    = { Backup-RegistryValue -Path $mmProfile -Name 'NetworkThrottlingIndex' }
        # -1 (Int32) has the bit pattern 0xFFFFFFFF; passing 4294967295 directly
        # would overflow the DWord's Int32 backing type.
        Apply     = { Set-RegistryValueForced -Path $mmProfile -Name 'NetworkThrottlingIndex' -Value (-1) -Kind DWord }
        Restore   = { param($backup) Restore-RegistryValue $backup }
    })

    # --- Multimedia: Pro Audio task scheduling ----------------------------
    $tweaks.Add(@{
        Id        = 'Mmcss.ProAudioTask'
        Name      = "Raise the 'Pro Audio' MMCSS task to highest scheduling/IO priority"
        Category  = 'Multimedia'
        Risk      = 'Low'
        Rationale = 'ASIO drivers register their real-time threads under the Pro Audio MMCSS task. Setting its Scheduling Category and SFIO Priority to High guarantees those threads win against everything else.'
        IsApplied = {
            ((Get-RegistryValueOrNull -Path $proAudio -Name 'Scheduling Category') -eq 'High') -and
            ((Get-RegistryValueOrNull -Path $proAudio -Name 'SFIO Priority') -eq 'High')
        }
        Backup    = {
            @(
                (Backup-RegistryValue -Path $proAudio -Name 'Scheduling Category'),
                (Backup-RegistryValue -Path $proAudio -Name 'SFIO Priority'),
                (Backup-RegistryValue -Path $proAudio -Name 'Priority'),
                (Backup-RegistryValue -Path $proAudio -Name 'GPU Priority')
            )
        }
        Apply     = {
            Set-RegistryValueForced -Path $proAudio -Name 'Scheduling Category' -Value 'High' -Kind String
            Set-RegistryValueForced -Path $proAudio -Name 'SFIO Priority' -Value 'High' -Kind String
            Set-RegistryValueForced -Path $proAudio -Name 'Priority' -Value 1 -Kind DWord
            Set-RegistryValueForced -Path $proAudio -Name 'GPU Priority' -Value 8 -Kind DWord
        }
        Restore   = { param($backup) foreach ($e in $backup) { Restore-RegistryValue $e } }
    })

    # --- Kernel timer: disable dynamic tick -------------------------------
    $tweaks.Add(@{
        Id        = 'Kernel.DisableDynamicTick'
        Name      = 'Disable kernel dynamic tick (bcdedit disabledynamictick = yes)'
        Category  = 'Kernel'
        Risk      = 'Medium'
        Rationale = 'The tickless kernel coalesces timer interrupts to save power, which can add jitter to high-resolution multimedia timers. Forcing a steady tick produces more deterministic timing for audio at the cost of a little battery life. Reverts cleanly on next boot.'
        IsApplied = { (Get-BcdValue -Name 'disabledynamictick') -eq 'Yes' }
        Backup    = { [ordered]@{ Previous = (Get-BcdValue -Name 'disabledynamictick') } }
        Apply     = {
            & bcdedit.exe /set disabledynamictick yes | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "bcdedit set disabledynamictick failed (exit $LASTEXITCODE)." }
        }
        Restore   = {
            param($backup)
            if ($backup.Previous -and $backup.Previous -ne 'Yes') {
                & bcdedit.exe /set disabledynamictick ($backup.Previous.ToLower()) | Out-Null
            } else {
                & bcdedit.exe /deletevalue disabledynamictick | Out-Null
            }
        }
    })

    # --- Kernel timer: do not force the platform clock --------------------
    $tweaks.Add(@{
        Id        = 'Kernel.NoForcedPlatformClock'
        Name      = 'Ensure useplatformclock is NOT forced (deletes the value if present)'
        Category  = 'Kernel'
        Risk      = 'Medium'
        Rationale = 'Forcing the HPET as the platform clock is a popular myth that usually INCREASES DPC latency on modern CPUs with an invariant TSC. This removes any forced setting so Windows can pick the lowest-latency clock source itself.'
        IsApplied = { $null -eq (Get-BcdValue -Name 'useplatformclock') }
        Backup    = { [ordered]@{ Previous = (Get-BcdValue -Name 'useplatformclock') } }
        Apply     = {
            if ($null -ne (Get-BcdValue -Name 'useplatformclock')) {
                & bcdedit.exe /deletevalue useplatformclock | Out-Null
            }
        }
        Restore   = {
            param($backup)
            if ($backup.Previous) {
                & bcdedit.exe /set useplatformclock ($backup.Previous.ToLower()) | Out-Null
            }
        }
    })

    # --- System: disable Game Bar / Game DVR ------------------------------
    $tweaks.Add(@{
        Id        = 'System.DisableGameBar'
        Name      = 'Disable Xbox Game Bar / Game DVR background capture'
        Category  = 'System'
        Risk      = 'Low'
        Rationale = 'Game DVR runs a background capture pipeline and game-mode scheduler hooks that periodically steal CPU and cause DPC spikes during recording sessions.'
        IsApplied = {
            ((Get-RegistryValueOrNull -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_Enabled') -eq 0) -and
            ((Get-RegistryValueOrNull -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' -Name 'AllowGameDVR') -eq 0)
        }
        Backup    = {
            @(
                (Backup-RegistryValue -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_Enabled'),
                (Backup-RegistryValue -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' -Name 'AllowGameDVR')
            )
        }
        Apply     = {
            Set-RegistryValueForced -Path 'HKCU:\System\GameConfigStore' -Name 'GameDVR_Enabled' -Value 0 -Kind DWord
            Set-RegistryValueForced -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' -Name 'AllowGameDVR' -Value 0 -Kind DWord
        }
        Restore   = { param($backup) foreach ($e in $backup) { Restore-RegistryValue $e } }
    })

    # --- System: disable Fast Startup -------------------------------------
    $tweaks.Add(@{
        Id        = 'System.DisableFastStartup'
        Name      = 'Disable Fast Startup (hybrid boot)'
        Category  = 'System'
        Risk      = 'Low'
        Rationale = 'Fast Startup restores a hibernated kernel/driver state on boot, which can leave audio interfaces and their power settings in a stale state. A clean cold boot makes driver behaviour and these tweaks deterministic.'
        IsApplied = { (Get-RegistryValueOrNull -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled') -eq 0 }
        Backup    = { Backup-RegistryValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled' }
        Apply     = { Set-RegistryValueForced -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled' -Value 0 -Kind DWord }
        Restore   = { param($backup) Restore-RegistryValue $backup }
    })

    # --- Devices: USB power management ------------------------------------
    $tweaks.Add(@{
        Id        = 'Devices.UsbPowerManagement'
        Name      = "Disable 'Allow the computer to turn off this device' on USB controllers/hubs"
        Category  = 'Devices'
        Risk      = 'Medium'
        Rationale = 'A USB audio interface that the OS is allowed to suspend can drop out or add latency. Disabling per-device power management on USB hubs keeps the bus hot.'
        IsApplied = {
            try {
                $devs = Get-PowerManagedDevices -PnpClass 'USB'
                if (-not $devs -or $devs.Count -eq 0) { return $true }   # nothing to do == satisfied
                return -not ($devs | Where-Object { $_.Enable })
            } catch { return $false }
        }
        Backup    = {
            $devs = Get-PowerManagedDevices -PnpClass 'USB'
            @($devs | ForEach-Object { [ordered]@{ InstanceName = $_.InstanceName; Enable = [bool]$_.Enable; FriendlyName = $_.FriendlyName } })
        }
        Apply     = {
            $devs = Get-PowerManagedDevices -PnpClass 'USB'
            foreach ($d in $devs) {
                if ($d.Enable) {
                    $d.Enable = $false
                    Set-CimInstance -InputObject $d -ErrorAction Stop
                    Write-AoLog "USB power-off disabled: $($d.FriendlyName)" -Level Info
                }
            }
        }
        Restore   = {
            param($backup)
            $devs = Get-PowerManagedDevices -PnpClass 'USB'
            foreach ($b in $backup) {
                $match = $devs | Where-Object { $_.InstanceName -eq $b.InstanceName } | Select-Object -First 1
                if ($match -and ([bool]$match.Enable) -ne [bool]$b.Enable) {
                    $match.Enable = [bool]$b.Enable
                    try { Set-CimInstance -InputObject $match -ErrorAction Stop } catch { }
                }
            }
        }
    })

    # --- Devices: network adapter power management ------------------------
    $tweaks.Add(@{
        Id        = 'Devices.NicPowerManagement'
        Name      = "Disable 'Allow the computer to turn off this device' on network adapters"
        Category  = 'Devices'
        Risk      = 'Medium'
        Rationale = 'Network adapters are one of the most common DPC-latency offenders. Preventing the OS from power-cycling them removes a frequent source of audible spikes.'
        IsApplied = {
            try {
                $devs = Get-PowerManagedDevices -PnpClass 'Net'
                if (-not $devs -or $devs.Count -eq 0) { return $true }
                return -not ($devs | Where-Object { $_.Enable })
            } catch { return $false }
        }
        Backup    = {
            $devs = Get-PowerManagedDevices -PnpClass 'Net'
            @($devs | ForEach-Object { [ordered]@{ InstanceName = $_.InstanceName; Enable = [bool]$_.Enable; FriendlyName = $_.FriendlyName } })
        }
        Apply     = {
            $devs = Get-PowerManagedDevices -PnpClass 'Net'
            foreach ($d in $devs) {
                if ($d.Enable) {
                    $d.Enable = $false
                    Set-CimInstance -InputObject $d -ErrorAction Stop
                    Write-AoLog "NIC power-off disabled: $($d.FriendlyName)" -Level Info
                }
            }
        }
        Restore   = {
            param($backup)
            $devs = Get-PowerManagedDevices -PnpClass 'Net'
            foreach ($b in $backup) {
                $match = $devs | Where-Object { $_.InstanceName -eq $b.InstanceName } | Select-Object -First 1
                if ($match -and ([bool]$match.Enable) -ne [bool]$b.Enable) {
                    $match.Enable = [bool]$b.Enable
                    try { Set-CimInstance -InputObject $match -ErrorAction Stop } catch { }
                }
            }
        }
    })

    # --- Services: SysMain (Superfetch) -----------------------------------
    $tweaks.Add((New-ServiceTweak -ServiceName 'SysMain' -Friendly 'SysMain (Superfetch)' -Rationale 'SysMain does bursty background disk prefetching that competes with the audio engine for IO and CPU on a dedicated workstation.'))

    # --- Services: Windows Search -----------------------------------------
    $tweaks.Add((New-ServiceTweak -ServiceName 'WSearch' -Friendly 'Windows Search indexer' -Rationale 'The search indexer performs background filesystem crawling that causes periodic CPU/IO spikes; not needed on a dedicated audio machine.'))

    return $tweaks
}

function New-ServiceTweak {
    # Factory for the two service-disable tweaks (DRY).
    param(
        [Parameter(Mandatory)][string]$ServiceName,
        [Parameter(Mandatory)][string]$Friendly,
        [Parameter(Mandatory)][string]$Rationale
    )
    return @{
        Id        = "Services.$ServiceName"
        Name      = "Stop and disable $Friendly"
        Category  = 'Services'
        Risk      = 'Medium'
        Rationale = $Rationale
        IsApplied = {
            $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
            if (-not $svc) { return $true }    # not present == nothing to do
            return ($svc.StartType -eq 'Disabled')
        }.GetNewClosure()
        Backup    = {
            $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
            if (-not $svc) { return [ordered]@{ Present = $false } }
            [ordered]@{ Present = $true; StartType = $svc.StartType.ToString(); WasRunning = ($svc.Status -eq 'Running') }
        }.GetNewClosure()
        Apply     = {
            $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
            if (-not $svc) { return }
            if ($svc.Status -eq 'Running') { Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue }
            Set-Service -Name $ServiceName -StartupType Disabled
        }.GetNewClosure()
        Restore   = {
            param($backup)
            if (-not $backup.Present) { return }
            try {
                Set-Service -Name $ServiceName -StartupType $backup.StartType
                if ($backup.WasRunning) { Start-Service -Name $ServiceName -ErrorAction SilentlyContinue }
            } catch { }
        }.GetNewClosure()
    }
}

# endregion

# ---------------------------------------------------------------------------
# region Backup store
# ---------------------------------------------------------------------------

function Get-DefaultBackupPath {
    $dir = Join-Path $env:LOCALAPPDATA 'AudioOptimizer'
    return (Join-Path $dir 'backup.json')
}

function Import-BackupStore {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return @{} }
    $raw = Get-Content -Path $Path -Raw -Encoding utf8 | ConvertFrom-Json
    $store = @{}
    foreach ($p in $raw.PSObject.Properties) { $store[$p.Name] = $p.Value }
    return $store
}

function Save-BackupStore {
    param([Parameter(Mandatory)][hashtable]$Store, [Parameter(Mandatory)][string]$Path)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    ($Store | ConvertTo-Json -Depth 10) | Out-File -FilePath $Path -Encoding utf8
}

# endregion

# ---------------------------------------------------------------------------
# region Public actions: Audit / Apply / Revert
# ---------------------------------------------------------------------------

function Select-Tweaks {
    param([object[]]$Tweaks, [string[]]$Category, [string[]]$Id, [string[]]$Risk)
    $selected = $Tweaks
    if ($Category) { $selected = $selected | Where-Object { $Category -contains $_.Category } }
    if ($Id)       { $selected = $selected | Where-Object { $Id -contains $_.Id } }
    if ($Risk)     { $selected = $selected | Where-Object { $Risk -contains $_.Risk } }
    return $selected
}

function Invoke-AudioAudit {
    [CmdletBinding()]
    param([string[]]$Category, [string[]]$Id, [string[]]$Risk)

    $tweaks = @(Select-Tweaks -Tweaks (Get-AudioTweaks) -Category $Category -Id $Id -Risk $Risk)
    Write-AoLog "Audio latency audit -- $($tweaks.Count) tweak(s)" -Level Step
    Write-Host ''

    $rows = foreach ($t in $tweaks) {
        $applied = $false
        try { $applied = [bool](& $t.IsApplied) } catch { $applied = $null }
        $appliedText = if ($null -eq $applied) { '?' } elseif ($applied) { 'YES' } else { 'no' }
        [pscustomobject]@{
            Applied  = $appliedText
            Risk     = $t.Risk
            Category = $t.Category
            Id       = $t.Id
            Tweak    = $t.Name
        }
    }
    $rows | Format-Table -AutoSize -Wrap | Out-Host

    $appliedCount = ($rows | Where-Object { $_.Applied -eq 'YES' }).Count
    Write-AoLog "$appliedCount of $($tweaks.Count) optimizations currently applied." -Level Info
    Write-Host ''
    Write-AoLog "Tip: actual DPC/ISR latency is best measured with LatencyMon (resplendence.com) while your interface streams audio." -Level Info
    return $rows
}

function Invoke-AudioApply {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$BackupPath = (Get-DefaultBackupPath),
        [string[]]$Category,
        [string[]]$Id,
        [string[]]$Risk,
        [switch]$Force
    )

    if (-not (Test-IsAdmin)) { throw 'Administrator rights are required to apply tweaks.' }

    $tweaks = @(Select-Tweaks -Tweaks (Get-AudioTweaks) -Category $Category -Id $Id -Risk $Risk)
    $store = Import-BackupStore -Path $BackupPath

    Write-AoLog "Applying $($tweaks.Count) tweak(s). Backup -> $BackupPath" -Level Step

    $applied = 0; $skipped = 0; $failed = 0
    foreach ($t in $tweaks) {
        $already = $false
        try { $already = [bool](& $t.IsApplied) } catch { }
        if ($already -and -not $Force) {
            Write-AoLog "SKIP  $($t.Id) -- already applied" -Level Info
            $skipped++
            continue
        }
        if (-not $PSCmdlet.ShouldProcess($t.Id, 'Apply tweak')) { continue }

        try {
            # Capture a backup once, before the first time we touch this tweak.
            if (-not $store.ContainsKey($t.Id)) {
                $script:LastCreatedSchemeGuid = $null
                $bk = & $t.Backup
                $store[$t.Id] = $bk
            }
            & $t.Apply
            # Power scheme tweak surfaces the GUID it created so revert can delete it.
            if ($t.Id -eq 'Power.AudioScheme' -and $script:LastCreatedSchemeGuid) {
                $store[$t.Id].CreatedGuid = $script:LastCreatedSchemeGuid
            }
            Save-BackupStore -Store $store -Path $BackupPath
            Write-AoLog "OK    $($t.Id)" -Level Success
            $applied++
        } catch {
            Write-AoLog "FAIL  $($t.Id) -- $($_.Exception.Message)" -Level Error
            $failed++
        }
    }

    Write-Host ''
    Write-AoLog "Applied $applied, skipped $skipped, failed $failed." -Level Step
    if ($tweaks | Where-Object { $_.Category -eq 'Kernel' }) {
        Write-AoLog "Some kernel/boot tweaks take effect after a reboot." -Level Warn
    }
}

function Invoke-AudioRevert {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$BackupPath = (Get-DefaultBackupPath),
        [string[]]$Category,
        [string[]]$Id,
        [string[]]$Risk
    )

    if (-not (Test-IsAdmin)) { throw 'Administrator rights are required to revert tweaks.' }
    if (-not (Test-Path $BackupPath)) { throw "No backup store found at $BackupPath -- nothing to revert." }

    $store = Import-BackupStore -Path $BackupPath
    $tweaks = @(Select-Tweaks -Tweaks (Get-AudioTweaks) -Category $Category -Id $Id -Risk $Risk)

    # Revert in reverse declaration order so dependent changes unwind cleanly.
    [array]::Reverse($tweaks)

    Write-AoLog "Reverting from $BackupPath" -Level Step
    $reverted = 0; $failed = 0
    foreach ($t in $tweaks) {
        if (-not $store.ContainsKey($t.Id)) { continue }
        if (-not $PSCmdlet.ShouldProcess($t.Id, 'Revert tweak')) { continue }
        try {
            & $t.Restore $store[$t.Id]
            $store.Remove($t.Id)
            Save-BackupStore -Store $store -Path $BackupPath
            Write-AoLog "REVERT $($t.Id)" -Level Success
            $reverted++
        } catch {
            Write-AoLog "FAIL   $($t.Id) -- $($_.Exception.Message)" -Level Error
            $failed++
        }
    }

    Write-Host ''
    Write-AoLog "Reverted $reverted, failed $failed. A reboot is recommended to fully restore kernel/boot settings." -Level Step
}

# endregion

# __STRIP_EXPORTS__  (the build tool removes everything from this marker to EOF
# when inlining this module into a single standalone script for the .exe)
Export-ModuleMember -Function `
    Initialize-AoLog, Set-AoLogSink, Write-AoLog, Test-IsAdmin, Test-IsWindows, `
    Get-AudioTweaks, Invoke-AudioAudit, Invoke-AudioApply, Invoke-AudioRevert, `
    Get-DefaultBackupPath
