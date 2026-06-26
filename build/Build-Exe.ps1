<#
.SYNOPSIS
    Builds standalone Windows .exe files for the Audio Latency Optimizer using
    PS2EXE.

.DESCRIPTION
    Produces self-contained executables (the engine module is inlined into each
    front end, so the .exe has no external dependencies):

      dist\AudioOptimizer.exe       GUI app  (windowed, STA, requests admin)
      dist\AudioOptimizer-CLI.exe   CLI tool (console; self-elevates on demand)

    Run this on Windows with PowerShell. It installs the PS2EXE module from the
    PowerShell Gallery if it is not already present.

.PARAMETER GuiOnly
    Build only the GUI executable.

.PARAMETER SkipInstall
    Do not attempt to install/update the PS2EXE module (assume it is available).

.EXAMPLE
    .\build\Build-Exe.ps1
#>
[CmdletBinding()]
param(
    [switch]$GuiOnly,
    [switch]$SkipInstall,
    [string]$Version = '1.0.0.0'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root    = Split-Path -Parent $PSScriptRoot
$srcMod  = Join-Path $root 'src\AudioOptimizer.psm1'
$guiPs1  = Join-Path $root 'Optimize-AudioLatency-GUI.ps1'
$cliPs1  = Join-Path $root 'Optimize-AudioLatency.ps1'
$distDir = Join-Path $root 'dist'
$iconFile = Join-Path $root 'assets\AudioOptimizer.ico'   # optional

if (-not (Test-Path $distDir)) { New-Item -ItemType Directory -Path $distDir -Force | Out-Null }

# --- Merge a front-end script with the inlined engine module ----------------
function New-StandaloneScript {
    param([Parameter(Mandatory)][string]$FrontEnd, [Parameter(Mandatory)][string]$Module)

    $mod = Get-Content -Path $Module -Raw
    # Drop everything from the __STRIP_EXPORTS__ marker to EOF (Export-ModuleMember
    # is illegal outside a module).
    $mod = [regex]::Replace($mod, '(?s)\r?\n#\s*__STRIP_EXPORTS__.*$', "`n")

    $fe = Get-Content -Path $FrontEnd -Raw
    # Replace the front end's Import-Module region with the module body. Use a
    # MatchEvaluator so the module's many `$` characters are not treated as
    # regex substitutions.
    $pattern = '(?s)#\s*__STRIP_IMPORT_BEGIN__.*?#\s*__STRIP_IMPORT_END__'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        "# ===== engine module inlined by Build-Exe.ps1 =====`n" + $script:ModBody +
        "`n# ===== end inlined module =====`n"
    }
    if (-not ([regex]::IsMatch($fe, $pattern, [System.Text.RegularExpressions.RegexOptions]::Singleline))) {
        throw "No __STRIP_IMPORT_BEGIN__/END__ markers found in $FrontEnd"
    }
    $script:ModBody = $mod
    return [regex]::Replace($fe, $pattern, $evaluator, [System.Text.RegularExpressions.RegexOptions]::Singleline)
}

# --- Ensure PS2EXE is available --------------------------------------------
if (-not $SkipInstall) {
    if (-not (Get-Module -ListAvailable -Name ps2exe)) {
        Write-Host 'Installing PS2EXE from the PowerShell Gallery...' -ForegroundColor Cyan
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        if (-not (Get-PackageProvider -Name NuGet -ErrorAction SilentlyContinue)) {
            Install-PackageProvider -Name NuGet -Force -Scope CurrentUser | Out-Null
        }
        Install-Module -Name ps2exe -Scope CurrentUser -Force -AllowClobber
    }
}
Import-Module ps2exe -Force

$commonMeta = @{
    title       = 'Windows Audio Latency Optimizer'
    product     = 'Audio Latency Optimizer'
    company     = 'audio-optimizer'
    copyright   = 'MIT'
    version     = $Version
}
$hasIcon = Test-Path $iconFile

function Build-One {
    param(
        [Parameter(Mandatory)][string]$FrontEnd,
        [Parameter(Mandatory)][string]$OutName,
        [string]$Description,
        [switch]$NoConsole,
        [switch]$RequireAdmin
    )
    $tmp = Join-Path $env:TEMP ("aolo_" + [IO.Path]::GetFileNameWithoutExtension($OutName) + '.ps1')
    New-StandaloneScript -FrontEnd $FrontEnd -Module $srcMod | Set-Content -Path $tmp -Encoding UTF8
    $out = Join-Path $distDir $OutName

    $ps2exeArgs = @{
        InputFile   = $tmp
        OutputFile  = $out
        STA         = $true
        description = $Description
    }
    $ps2exeArgs += $commonMeta
    if ($NoConsole)    { $ps2exeArgs['noConsole']    = $true }
    if ($RequireAdmin) { $ps2exeArgs['requireAdmin'] = $true }
    if ($hasIcon)      { $ps2exeArgs['iconFile']     = $iconFile }

    Write-Host "Compiling $OutName ..." -ForegroundColor Cyan
    Invoke-ps2exe @ps2exeArgs
    Remove-Item $tmp -ErrorAction SilentlyContinue
    if (Test-Path $out) {
        Write-Host "  -> $out" -ForegroundColor Green
    } else {
        throw "PS2EXE did not produce $out"
    }
}

Build-One -FrontEnd $guiPs1 -OutName 'AudioOptimizer.exe' `
          -Description 'Low-latency audio optimizer (GUI)' -NoConsole -RequireAdmin

if (-not $GuiOnly) {
    Build-One -FrontEnd $cliPs1 -OutName 'AudioOptimizer-CLI.exe' `
              -Description 'Low-latency audio optimizer (CLI)'
}

Write-Host ''
Write-Host 'Done. Executables are in the dist\ folder.' -ForegroundColor Green
