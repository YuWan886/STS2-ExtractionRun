<#
.SYNOPSIS
  Builds the multi-version ExtractionRun bundle: one content variant per sts2.dll snapshot
  under -ApiRoot, plus a loader compiled against the OLDEST snapshot, assembled into the
  game's mods/ExtractionRun folder.

.PARAMETER ApiRoot
  Directory containing one sub-folder per game version, each holding sts2.dll
  (and optionally sts2.xml). Default: F:\sts2-mod\sts2-versions.

.PARAMETER Configuration
  Build configuration (default Release).

.PARAMETER Sts2Path
  Game install root. If empty, auto-detected from the Steam registry. Used to resolve
  the mods folder and the support DLLs (0Harmony / System.IO.Hashing / GodotSharp).

.PARAMETER Versions
  Optional filter. By default build all snapshots, including the required stable and beta targets.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools/build-variants.ps1

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tools/build-variants.ps1 -Versions 0.111.1,0.114.0
#>
param(
    [Parameter(Mandatory = $false)][string]$ApiRoot = 'F:\sts2-mod\sts2-versions',
    [Parameter(Mandatory = $false)][string]$Configuration = 'Release',
    [Parameter(Mandatory = $false)][string]$Sts2Path = '',
    [Parameter(Mandatory = $false)][string[]]$Versions = @()
)

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

# ── Mod-specific names (replace when adopting this template) ──────
$modId = 'ExtractionRun'
$modCodeDir = "$modId" + 'Code'
$contentProject = Join-Path $repoRoot "$modId.csproj"
$loaderProject = Join-Path $repoRoot "$modCodeDir\Loader\$modCodeDir.Loader.csproj"
$contentAssembly = 'ExtractionRun.Content.dll'

# ── Resolve game paths ────────────────────────────────────────────
if ([string]::IsNullOrWhiteSpace($Sts2Path)) {
    $uninstallKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Steam App 2868840'
    $installLocation = (Get-ItemProperty -Path $uninstallKey -ErrorAction SilentlyContinue).InstallLocation
    if (-not [string]::IsNullOrWhiteSpace($installLocation)) {
        $Sts2Path = $installLocation
    } else {
        $autoSteam = Join-Path $env:USERPROFILE 'AppData\Roaming\Valve\Steam'  # fallback below
        throw "Could not auto-detect the game. Pass -Sts2Path <game root>."
    }
}

$Sts2Path = (Resolve-Path $Sts2Path).Path
$Sts2DataDir = Join-Path $Sts2Path 'data_sts2_windows_x86_64'
$ModsPath = Join-Path $Sts2Path 'mods'
$modRoot = Join-Path $ModsPath $modId

if (-not (Test-Path $Sts2DataDir)) {
    throw "Expected game data dir not found: $Sts2DataDir"
}

# ── Discover snapshots ────────────────────────────────────────────
$snapshots = @(Get-ChildItem -Directory $ApiRoot | Where-Object { Test-Path (Join-Path $_.FullName 'sts2.dll') } | Sort-Object { [version]$_.Name })
if ($Versions.Count -gt 0) {
    $required = $Versions -split ','
    $snapshots = @($snapshots | Where-Object { $required -contains $_.Name })
} else {
    $required = @('0.111.1', '0.114.0')
}
$missing = @($required | Where-Object { $snapshots.Name -notcontains $_ })
if ($missing.Count -gt 0) {
    throw "Missing required sts2.dll snapshot(s) under ${ApiRoot}: $($missing -join ', ')"
}

Write-Host "Snapshots: $($snapshots.Name -join ', ')"
Write-Host "Deploy target: $modRoot"

# ── Prepare temp data dirs ────────────────────────────────────────
$tmp = Join-Path $repoRoot '.build-variants-tmp'
if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

try {
    # Support DLLs shared across snapshots (game-version-independent for compilation).
    $supportFiles = @('0Harmony.dll', 'System.IO.Hashing.dll', 'GodotSharp.dll')

    foreach ($ver in $snapshots) {
        $verDataDir = Join-Path $tmp $ver.Name
        New-Item -ItemType Directory -Force -Path $verDataDir | Out-Null
        Copy-Item -Force (Join-Path $ver.FullName 'sts2.dll') (Join-Path $verDataDir 'sts2.dll')
        foreach ($f in $supportFiles) {
            $src = Join-Path $ver.FullName $f
            if (-not (Test-Path $src)) { $src = Join-Path $Sts2DataDir $f }
            if (Test-Path $src) { Copy-Item -Force $src (Join-Path $verDataDir $f) }
        }
    }

    # ── Build the loader against the OLDEST snapshot ────────────────
    $oldestDataDir = Join-Path $tmp $snapshots[0].Name
    Write-Host "Building loader against oldest snapshot $($snapshots[0].Name) ..."
    & dotnet build $loaderProject -c $Configuration "/p:Sts2DataDir=$oldestDataDir"
    if ($LASTEXITCODE -ne 0) { throw "Loader build failed (exit $LASTEXITCODE)." }

    # ── Build each content variant ──────────────────────────────────
    foreach ($ver in $snapshots) {
        $verDataDir = Join-Path $tmp $ver.Name
        Write-Host "Building content variant $($ver.Name) ..."
        # BuildProjectReferences=false: the loader was already built above (oldest snapshot);
        # PckPackerEnabled=false: the shared .pck is produced by the normal dev build, not here.
        & dotnet build $contentProject -c $Configuration `
            "/p:Sts2Path=$Sts2Path" `
            "/p:Sts2DataDir=$verDataDir" `
            "/p:VariantTarget=$($ver.Name)" `
            "/p:BuildProjectReferences=false" `
            "/p:PckPackerEnabled=false" `
            "/t:Rebuild"
        if ($LASTEXITCODE -ne 0) { throw "Content variant $($ver.Name) build failed (exit $LASTEXITCODE)." }
    }

    # ── Final report ────────────────────────────────────────────────
    Write-Host "`nBundle layout:"
    Get-ChildItem $modRoot | ForEach-Object { Write-Host "  $($_.Name)" }
    if (Test-Path (Join-Path $modRoot 'lib')) {
        Get-ChildItem (Join-Path $modRoot 'lib') | ForEach-Object {
            $dll = Join-Path $_.FullName $contentAssembly
            $marker = Join-Path $_.FullName 'compat-target.txt'
            $target = if (Test-Path $marker) { (Get-Content $marker -Raw).Trim() } else { '?' }
            Write-Host "  lib/$($_.Name)  -> compat $target  dll=$([bool](Test-Path $dll))"
        }
    }
    Write-Host "`nDone."
} finally {
    if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
    Write-Host "Temporary build directory cleaned: $tmp"
}
