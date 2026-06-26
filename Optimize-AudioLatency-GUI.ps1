<#
.SYNOPSIS
    WPF front end for the Windows Audio Latency Optimizer.

.DESCRIPTION
    A point-and-click window over src/AudioOptimizer.psm1. It shows every tweak
    with its live "applied" status, lets you tick the ones you want, and exposes
    one-click Apply / Revert plus a "Safe preset" button that selects only the
    Low-risk tweaks.

    The window self-elevates to Administrator (and re-launches in an STA thread
    if needed) so every action works. Pass -NoElevate to skip elevation; the
    audit/list still works, but Apply/Revert will warn until you elevate.

.EXAMPLE
    .\Optimize-AudioLatency-GUI.ps1
#>
[CmdletBinding()]
param(
    [string]$BackupPath,
    [switch]$NoElevate,
    [switch]$Elevated   # internal: set on the relaunched instance to avoid loops
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# __STRIP_IMPORT_BEGIN__  (the build tool replaces this whole region with the
# inlined module body when producing a single standalone script for the .exe)
$modulePath = Join-Path $PSScriptRoot 'src\AudioOptimizer.psm1'
if (-not (Test-Path $modulePath)) { throw "Cannot find module at $modulePath" }
Import-Module $modulePath -Force
# __STRIP_IMPORT_END__

# --- Ensure STA + elevation by relaunching if necessary --------------------
# Detect whether we are running as a compiled .exe (ps2exe) or as a .ps1, so we
# can relaunch the right thing for elevation.
$selfPath = $null
try { $selfPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch { }
$runningAsExe = $selfPath -and ($selfPath -notmatch '(?i)\\(powershell|pwsh)\.exe$')

$isAdmin = Test-IsAdmin
$isSta = [System.Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA'
$needElevate = (-not $isAdmin) -and (-not $NoElevate) -and (-not $Elevated)
# A compiled exe is built with the STA flag, so only a script ever needs an STA relaunch.
$needSta = (-not $isSta) -and (-not $runningAsExe)

if ($needElevate -or $needSta) {
    try {
        if ($runningAsExe) {
            $argList = @('-Elevated')
            if ($BackupPath) { $argList += '-BackupPath'; $argList += "`"$BackupPath`"" }
            if ($NoElevate)  { $argList += '-NoElevate' }
            $verb = if ($needElevate) { 'RunAs' } else { 'Open' }
            Start-Process -FilePath $selfPath -ArgumentList $argList -Verb $verb | Out-Null
        } else {
            $hostExe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
            $argList = @('-NoProfile', '-Sta', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Elevated')
            if ($BackupPath) { $argList += '-BackupPath'; $argList += "`"$BackupPath`"" }
            if ($NoElevate)  { $argList += '-NoElevate' }
            $verb = if ($needElevate) { 'RunAs' } else { 'Open' }
            Start-Process -FilePath $hostExe -ArgumentList $argList -Verb $verb | Out-Null
        }
    } catch {
        Write-Warning "Could not relaunch (elevation cancelled?): $($_.Exception.Message)"
    }
    return
}

if (-not $BackupPath) { $BackupPath = Get-DefaultBackupPath }
Initialize-AoLog -Path (Join-Path (Split-Path -Parent $BackupPath) 'audio-optimizer.log')

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

# ---------------------------------------------------------------------------
# XAML shell
# ---------------------------------------------------------------------------
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Audio Latency Optimizer" Height="680" Width="900"
        WindowStartupLocation="CenterScreen" Background="#1E1E1E">
  <Grid Margin="12">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="150"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <StackPanel Grid.Row="0">
      <TextBlock Text="Windows Low-Latency Audio Optimizer" Foreground="#4FC3F7"
                 FontSize="20" FontWeight="Bold"/>
      <TextBlock x:Name="AdminText" Foreground="#BBBBBB" FontSize="12" Margin="0,2,0,8"/>
    </StackPanel>

    <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,8">
      <Button x:Name="BtnRefresh" Content="Refresh" Width="90" Margin="0,0,6,0"/>
      <Button x:Name="BtnSafe"    Content="Select Safe (Low-risk)" Width="170" Margin="0,0,6,0"/>
      <Button x:Name="BtnAll"     Content="Select All"  Width="90" Margin="0,0,6,0"/>
      <Button x:Name="BtnNone"    Content="Select None" Width="90" Margin="0,0,6,0"/>
    </StackPanel>

    <Border Grid.Row="2" BorderBrush="#3A3A3A" BorderThickness="1" Background="#252526">
      <ScrollViewer VerticalScrollBarVisibility="Auto">
        <StackPanel x:Name="TweakPanel" Margin="8"/>
      </ScrollViewer>
    </Border>

    <StackPanel Grid.Row="3" Orientation="Horizontal" Margin="0,8,0,8">
      <Button x:Name="BtnApply"     Content="Apply Selected"  Width="130" Margin="0,0,6,0" Background="#2E7D32" Foreground="White"/>
      <Button x:Name="BtnRevertSel" Content="Revert Selected" Width="130" Margin="0,0,6,0"/>
      <Button x:Name="BtnRevertAll" Content="Revert All"      Width="110" Margin="0,0,6,0" Background="#8B2E2E" Foreground="White"/>
    </StackPanel>

    <Border Grid.Row="4" BorderBrush="#3A3A3A" BorderThickness="1" Background="#0C0C0C">
      <ScrollViewer x:Name="LogScroll" VerticalScrollBarVisibility="Auto">
        <TextBox x:Name="LogBox" Background="#0C0C0C" Foreground="#D4D4D4" FontFamily="Consolas"
                 FontSize="12" BorderThickness="0" IsReadOnly="True" TextWrapping="Wrap"
                 VerticalScrollBarVisibility="Disabled"/>
      </ScrollViewer>
    </Border>

    <TextBlock x:Name="StatusText" Grid.Row="5" Foreground="#9E9E9E" FontSize="12" Margin="0,6,0,0"/>
  </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

# Resolve named controls.
$ctl = @{}
foreach ($name in 'AdminText','BtnRefresh','BtnSafe','BtnAll','BtnNone','TweakPanel',
                  'BtnApply','BtnRevertSel','BtnRevertAll','LogBox','LogScroll','StatusText') {
    $ctl[$name] = $window.FindName($name)
}

# Holds the live CheckBox controls so buttons can read their state.
$script:CheckBoxes = New-Object System.Collections.Generic.List[object]

function Write-GuiLog {
    param([string]$Text, [string]$Level = 'Info')
    $ctl.LogBox.AppendText($Text + [Environment]::NewLine)
    $ctl.LogScroll.ScrollToEnd()
}

# Mirror engine output into the log pane.
Set-AoLogSink ([scriptblock]{ param($msg, $lvl) Write-GuiLog -Text $msg -Level $lvl })

function Update-Status {
    $applied = @($script:CheckBoxes | Where-Object { $_.Tag.Applied }).Count
    $total = $script:CheckBoxes.Count
    $admin = if (Test-IsAdmin) { 'Administrator' } else { 'NOT elevated (Apply/Revert disabled)' }
    $ctl.StatusText.Text = "$applied of $total optimizations applied  |  Running as: $admin  |  Backup: $BackupPath"
}

function Build-TweakList {
    $ctl.TweakPanel.Children.Clear()
    $script:CheckBoxes.Clear()

    foreach ($t in (Get-AudioTweaks)) {
        $applied = $false
        try { $applied = [bool](& $t.IsApplied) } catch { $applied = $null }

        $mark = if ($applied -eq $true) { '[ON] ' } elseif ($null -eq $applied) { '[?]  ' } else { '[off]' }
        $cb = New-Object System.Windows.Controls.CheckBox
        $cb.Content = "$mark  ($($t.Risk))  $($t.Category) / $($t.Id)`n        $($t.Name)"
        $cb.Margin = New-Object System.Windows.Thickness 0, 4, 0, 4
        $cb.Foreground = if ($t.Risk -eq 'Low') { [System.Windows.Media.Brushes]::LightGreen } else { [System.Windows.Media.Brushes]::Orange }
        $cb.ToolTip = $t.Rationale
        # Stash a small record on the Tag for later reads.
        $cb.Tag = [pscustomobject]@{ Id = $t.Id; Risk = $t.Risk; Applied = ($applied -eq $true) }
        [void]$ctl.TweakPanel.Children.Add($cb)
        [void]$script:CheckBoxes.Add($cb)
    }
    Update-Status
}

function Get-CheckedIds {
    return @($script:CheckBoxes | Where-Object { $_.IsChecked } | ForEach-Object { $_.Tag.Id })
}

function Set-Busy {
    param([bool]$Busy)
    foreach ($b in 'BtnRefresh','BtnSafe','BtnAll','BtnNone','BtnApply','BtnRevertSel','BtnRevertAll') {
        $ctl[$b].IsEnabled = -not $Busy
    }
    if ($Busy) { $window.Cursor = [System.Windows.Input.Cursors]::Wait } else { $window.Cursor = $null }
}

function Assert-AdminOrWarn {
    if (Test-IsAdmin) { return $true }
    Write-GuiLog '[x] Administrator rights required. Re-launch the window to elevate.' 'Error'
    return $false
}

# --- Button handlers -------------------------------------------------------
$ctl.BtnRefresh.Add_Click({ Build-TweakList })

$ctl.BtnSafe.Add_Click({
    foreach ($cb in $script:CheckBoxes) { $cb.IsChecked = ($cb.Tag.Risk -eq 'Low') }
})
$ctl.BtnAll.Add_Click({  foreach ($cb in $script:CheckBoxes) { $cb.IsChecked = $true } })
$ctl.BtnNone.Add_Click({ foreach ($cb in $script:CheckBoxes) { $cb.IsChecked = $false } })

$ctl.BtnApply.Add_Click({
    if (-not (Assert-AdminOrWarn)) { return }
    $ids = Get-CheckedIds
    if (-not $ids -or $ids.Count -eq 0) { Write-GuiLog '[!] Nothing selected.' 'Warn'; return }
    Set-Busy $true
    try { Invoke-AudioApply -BackupPath $BackupPath -Id $ids } catch { Write-GuiLog "[x] $($_.Exception.Message)" 'Error' }
    finally { Set-Busy $false; Build-TweakList }
})

$ctl.BtnRevertSel.Add_Click({
    if (-not (Assert-AdminOrWarn)) { return }
    $ids = Get-CheckedIds
    if (-not $ids -or $ids.Count -eq 0) { Write-GuiLog '[!] Nothing selected.' 'Warn'; return }
    Set-Busy $true
    try { Invoke-AudioRevert -BackupPath $BackupPath -Id $ids } catch { Write-GuiLog "[x] $($_.Exception.Message)" 'Error' }
    finally { Set-Busy $false; Build-TweakList }
})

$ctl.BtnRevertAll.Add_Click({
    if (-not (Assert-AdminOrWarn)) { return }
    $answer = [System.Windows.MessageBox]::Show(
        'Revert every tweak recorded in the backup store?', 'Confirm Revert All',
        [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Question)
    if ($answer -ne 'Yes') { return }
    Set-Busy $true
    try { Invoke-AudioRevert -BackupPath $BackupPath } catch { Write-GuiLog "[x] $($_.Exception.Message)" 'Error' }
    finally { Set-Busy $false; Build-TweakList }
})

# --- Initialise ------------------------------------------------------------
$ctl.AdminText.Text = if (Test-IsAdmin) {
    'Elevated. Tick the tweaks you want, then Apply. Hover a tweak for its rationale.'
} else {
    'Read-only (not elevated). You can audit; Apply/Revert need Administrator.'
}

Build-TweakList
Write-GuiLog '[*] Ready. "Select Safe (Low-risk)" then Apply is the recommended first run.' 'Info'

$window.Add_Closed({ Set-AoLogSink $null })
[void]$window.ShowDialog()
