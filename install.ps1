<#
.SYNOPSIS
    Host bootstrapper for Civ3Renderer on Windows.

.DESCRIPTION
    Explains upfront what it will do and links to the manual Nix setup guide,
    asks whether you have Administrator privileges, prefers Podman (falling
    back to Docker, or offering installation via winget), starts or reuses the
    persistent nixos/nix container with SSH agent forwarding when available,
    launches any existing Rust installer TUI immediately (or runs the shared
    in-container bash bootstrap TUI on first run), and applies host-side
    actions (copying dist/windows out, running install-windows.ps1, creating
    Desktop/Start Menu shortcuts, or deleting the container/volumes).
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$GameDir = "",

    [ValidateSet("Auto", "Podman", "Docker")]
    [string]$Engine = "Auto",

    [string]$RuntimeDir = "",
    [string]$ContainerName = "civ3r-nix-builder",
    [string]$WorkVolume = "civ3r-nix-work",
    [string]$NixVolume = "civ3r-nix-store",
    [string]$Image = "docker.io/nixos/nix:latest",
    [string]$Branch = "master",
    [string]$TuiBranch = "main",
    [int]$Jobs = 0,
    [switch]$BuildOnly,
    [switch]$NoRegister,
    [switch]$DesktopShortcut,
    [switch]$StartMenuShortcut,
    [switch]$NoShortcuts,
    [switch]$Yes,
    [switch]$NoTui,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$ManualGuideUrl = "https://github.com/sirati/Civ3Renderer/blob/master/docs/nix-setup.md"
$TuiRawUrl = "https://raw.githubusercontent.com/sirati/Civ3Renderer-installer-tui/$TuiBranch/bootstrap-in-container.sh"
$TuiFlake = "github:sirati/Civ3Renderer-installer-tui"
$Civ3rFlake = "github:sirati/Civ3Renderer"

try {
    [Net.ServicePointManager]::SecurityProtocol = `
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

$DataRoot = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "Civ3Renderer" } else { Join-Path ([System.IO.Path]::GetTempPath()) "Civ3Renderer" }
$CacheDir = Join-Path $DataRoot "cache"
if (-not $DryRun) { New-Item -ItemType Directory -Path $CacheDir -Force | Out-Null }

function Test-EngineReady {
    param([string]$Cmd)
    if (-not (Get-Command $Cmd -ErrorAction SilentlyContinue)) { return $false }
    try {
        $null = & $Cmd info --format "{{.Version}}" 2>$null
        if ($LASTEXITCODE -eq 0) { return $true }
        $null = & $Cmd info 2>$null
        return ($LASTEXITCODE -eq 0)
    } catch { return $false }
}

function Resolve-ContainerEngine {
    if ($Engine -eq "Podman") {
        if (Test-EngineReady "podman") { return "podman" }
        return ""
    }
    if ($Engine -eq "Docker") {
        if (Test-EngineReady "docker") { return "docker" }
        return ""
    }
    # Prefer Podman over Docker.
    if (Get-Command "podman" -ErrorAction SilentlyContinue) {
        if (Test-EngineReady "podman") { return "podman" }
        Write-Host "==> Starting Podman machine..." -ForegroundColor Cyan
        & podman machine start 2>$null | Out-Null
        if (Test-EngineReady "podman") { return "podman" }
    }
    if (Test-EngineReady "docker") { return "docker" }
    return ""
}

function Install-ContainerEngine {
    param([bool]$HasAdmin)
    Write-Host ""
    Write-Host "Neither Podman nor Docker is currently running on this Windows PC." -ForegroundColor Yellow
    if (-not (Get-Command "winget" -ErrorAction SilentlyContinue)) {
        Write-Host "Install Podman Desktop (https://podman-desktop.io/) or Docker Desktop (https://docs.docker.com/desktop/install/windows-install/), then re-run." -ForegroundColor Cyan
        return ""
    }
    Write-Host "Install a container runtime with winget?"
    Write-Host "  [1] Podman (recommended)"
    Write-Host "  [2] Docker Desktop"
    Write-Host "  [3] Cancel (see manual NixOS-WSL guide at $ManualGuideUrl)"
    $pick = Read-Host "Select [1-3] (default: 1)"
    if ([string]::IsNullOrWhiteSpace($pick)) { $pick = "1" }
    if ($pick.Trim() -eq "1") {
        & winget install -e --id RedHat.Podman
        if ($LASTEXITCODE -ne 0) { throw "winget install RedHat.Podman failed." }
        Write-Host "Initializing Podman machine..." -ForegroundColor Cyan
        & podman machine init
        & podman machine start
        if (Test-EngineReady "podman") { return "podman" }
        throw "Podman was installed; reopen PowerShell (or reboot if WSL2 was just enabled) and re-run this script."
    } elseif ($pick.Trim() -eq "2") {
        & winget install -e --id Docker.DockerDesktop
        throw "Docker Desktop installed; launch Docker Desktop from the Start menu and re-run this script."
    }
    return ""
}

function Find-Civ3Installations {
    $candidates = @(
        "C:\Program Files (x86)\Steam\steamapps\common\Sid Meier's Civilization III Complete",
        "C:\Program Files\Steam\steamapps\common\Sid Meier's Civilization III Complete",
        "D:\SteamLibrary\steamapps\common\Sid Meier's Civilization III Complete",
        "C:\GOG Games\Civilization III Complete",
        "C:\Program Files (x86)\GOG Galaxy\Games\Civilization III Complete",
        "C:\Games\Civilization III Complete",
        "D:\Games\Civilization III Complete"
    )
    $found = @()
    foreach ($c in $candidates) {
        if ((Test-Path -LiteralPath (Join-Path $c "Conquests\Civ3Conquests.exe")) -or
            (Test-Path -LiteralPath (Join-Path $c "Civ3Conquests.exe"))) {
            $found += $c
        }
    }
    return $found
}

function Resolve-Civ3Paths {
    param([string]$InputPath)
    if ([string]::IsNullOrWhiteSpace($InputPath)) { return $null }
    $trimmed = $InputPath.Trim().Trim('"')
    if (-not (Test-Path -LiteralPath $trimmed)) { return $null }
    $resolved = (Resolve-Path -LiteralPath $trimmed).Path
    if (Test-Path -LiteralPath (Join-Path $resolved "Conquests\Civ3Conquests.exe")) {
        return [PSCustomObject]@{ GameRoot = $resolved; ConquestsDir = (Join-Path $resolved "Conquests") }
    } elseif (Test-Path -LiteralPath (Join-Path $resolved "Civ3Conquests.exe")) {
        return [PSCustomObject]@{ GameRoot = (Split-Path -Parent $resolved); ConquestsDir = $resolved }
    }
    return $null
}

function New-WindowsShortcut {
    param([string]$ShortcutPath, [string]$TargetPath, [string]$WorkingDirectory, [string]$IconLocation = "")
    $parent = Split-Path -Parent $ShortcutPath
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($ShortcutPath)
    $sc.TargetPath = $TargetPath
    $sc.WorkingDirectory = $WorkingDirectory
    $sc.Description = "Civilization III: Conquests (Civ3Renderer)"
    if (-not [string]::IsNullOrWhiteSpace($IconLocation)) { $sc.IconLocation = $IconLocation }
    $sc.Save()
}

function Parse-ActionFile {
    param([string]$Path)
    $map = @{}
    if (Test-Path -LiteralPath $Path) {
        foreach ($line in (Get-Content -LiteralPath $Path)) {
            $idx = $line.IndexOf('=')
            if ($idx -gt 0) {
                $map[$line.Substring(0, $idx).Trim()] = $line.Substring($idx + 1).Trim()
            }
        }
    }
    return $map
}

# ---------------------------------------------------------------------------
# 1. Upfront disclosure, admin check, engine detection, CPU cores & shortcuts
# ---------------------------------------------------------------------------

Write-Host ""
Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "  Civ3Renderer - Guided Installer (Windows)" -ForegroundColor White
Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "What this script will do:" -ForegroundColor Yellow
Write-Host "  1. Check for Podman (preferred) or Docker, offering installation if missing."
Write-Host "  2. Start or reuse a persistent 'nixos/nix' build container ('$ContainerName')"
Write-Host "     with persistent volumes ('$WorkVolume', '$NixVolume')."
Write-Host "  3. Launch the shared Rust installer TUI immediately if already compiled"
Write-Host "     (remembers your last settings, self-updates, and supports both local and"
Write-Host "     remote SSH installs), or run the container bash bootstrap TUI first."
Write-Host "  4. For local Windows installs, copy the bundle out, run install-windows.ps1,"
Write-Host "     optionally add Desktop/Start Menu shortcuts, and keep or remove the"
Write-Host "     container/volumes based on your choice inside the TUI."
Write-Host ""
Write-Host "Prefer manual step-by-step instructions instead?" -ForegroundColor DarkCyan
Write-Host "  $ManualGuideUrl" -ForegroundColor Cyan
Write-Host ""

$HasAdmin = $true
$NoRegisterEffective = [bool]$NoRegister
$TotalCpus = [Math]::Max(1, [Environment]::ProcessorCount)
$EffectiveJobs = if ($Jobs -gt 0) { [Math]::Min($TotalCpus, $Jobs) } else { 0 }

if (-not $Yes -and -not [Console]::IsInputRedirected) {
    $a = Read-Host "1. Do you have Administrator privileges on this Windows machine? [Y/n]"
    $HasAdmin = ([string]::IsNullOrWhiteSpace($a) -or $a.Trim().ToLowerInvariant() -in @("y", "yes"))
    if (-not $HasAdmin) {
        $NoRegisterEffective = $true
        Write-Host "Continuing in rootless / non-admin mode (DirectPlay HKLM registration skipped)." -ForegroundColor Yellow
    } else {
        Write-Host ""
        Write-Host "2. Do you want a rootless container install (recommended) or prefer manual NixOS-WSL?" -ForegroundColor White
        Write-Host "  [1] Rootless container  (Podman/Docker 'nixos/nix'; easiest cleanup)"
        Write-Host "  [2] Show manual NixOS-WSL guide link and exit"
        $m = Read-Host "Select mode [1/2] (default: 1)"
        if ($m.Trim() -eq "2") {
            Write-Host "Manual NixOS-WSL guide: $ManualGuideUrl" -ForegroundColor Cyan
            exit 0
        }
    }
}

$Ctr = if ($DryRun) { if ($Engine -eq "Docker") { "docker" } else { "podman" } } else { Resolve-ContainerEngine }
if ([string]::IsNullOrWhiteSpace($Ctr)) {
    if (-not $Yes -and -not [Console]::IsInputRedirected) {
        $Ctr = Install-ContainerEngine -HasAdmin $HasAdmin
    }
    if ([string]::IsNullOrWhiteSpace($Ctr)) {
        throw "Podman or Docker is required. Install one or follow the manual guide at $ManualGuideUrl."
    }
}
Write-Host "==> Using container runtime: $Ctr" -ForegroundColor Cyan

# Ensure container exists & start background Nix eval while asking CPU cores
$PrefetchJob = $null
if (-not $DryRun) {
    $null = & $Ctr volume inspect $WorkVolume 2>$null
    if ($LASTEXITCODE -ne 0) { $null = & $Ctr volume create $WorkVolume }
    $null = & $Ctr volume inspect $NixVolume 2>$null
    if ($LASTEXITCODE -ne 0) { $null = & $Ctr volume create $NixVolume }
    $running = (& $Ctr container inspect -f "{{.State.Running}}" $ContainerName 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        Write-Host "==> Pulling $Image and creating container '$ContainerName'..." -ForegroundColor Cyan
        & $Ctr pull $Image
        if ($LASTEXITCODE -ne 0) { throw "$Ctr pull $Image failed." }
        & $Ctr run -d --name $ContainerName -v "${WorkVolume}:/work" -v "${NixVolume}:/nix" $Image sleep infinity | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "$Ctr run failed." }
    } elseif ($running -ne "true") {
        & $Ctr start $ContainerName | Out-Null
    }

    if ((-not $Yes) -and (-not [Console]::IsInputRedirected) -and $EffectiveJobs -le 0) {
        Write-Host "(Prefetching Civ3Renderer Nix evaluation in the background while you answer...)" -ForegroundColor DarkGray
        $PrefetchJob = Start-Job -ScriptBlock {
            param($c, $cn, $ref, $br)
            $sh = "set -eu`nmkdir -p /etc/nix /work/home`ngrep -q experimental-features /etc/nix/nix.conf 2>/dev/null || printf 'experimental-features = nix-command flakes\nsandbox = false\n' >> /etc/nix/nix.conf`nprog=`$(nix --extra-experimental-features 'nix-command flakes' --option sandbox false eval --raw '$ref/$br#apps.x86_64-linux.build-windows.program' 2>/dev/null || true)`n[ -n `"`$prog`" ] && printf '%s\n' `"`$prog`" > /work/.prefetched-build-prog || true`n"
            $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($sh))
            & $c exec -e HOME=/work/home $cn sh -c "printf '%s' '$b64' | base64 -d | sh"
        } -ArgumentList $Ctr, $ContainerName, $Civ3rFlake, $Branch
    }
}

if ($EffectiveJobs -le 0) {
    if ($Yes -or [Console]::IsInputRedirected) {
        $EffectiveJobs = $TotalCpus
    } else {
        $defJobs = if ($TotalCpus -gt 2) { $TotalCpus - 2 } else { $TotalCpus }
        Write-Host ""
        while ($true) {
            $jAns = Read-Host "How many CPU cores/jobs should compilation use? [1-$TotalCpus] (default: $defJobs)"
            if ([string]::IsNullOrWhiteSpace($jAns)) { $EffectiveJobs = $defJobs; break }
            if ($jAns.Trim() -match '^\d+$') {
                $v = [int]$jAns.Trim()
                if ($v -ge 1 -and $v -le $TotalCpus) { $EffectiveJobs = $v; break }
            }
            Write-Host "Enter an integer between 1 and $TotalCpus." -ForegroundColor Red
        }
    }
}

if ($null -ne $PrefetchJob) {
    Wait-Job $PrefetchJob | Out-Null
    Remove-Job $PrefetchJob -Force -ErrorAction SilentlyContinue
}

# Build TUI arguments
$tuiArgs = @(
    "--host-os", "windows",
    "--backend", $Ctr,
    "--branch", $Branch,
    "--tui-branch", $TuiBranch,
    "--jobs", [string]$EffectiveJobs,
    "--repo-dir", "/work/Civ3Renderer",
    "--state-dir", "/work/state",
    "--tui-bin", "/work/bin/civ3r-installer-tui",
    "--action-file", "/work/.civ3r-actions",
    "--log-file", "/work/civ3r-installer.log",
    "--no-sandbox"
)
if (-not [string]::IsNullOrWhiteSpace($GameDir)) { $tuiArgs += @("--game-dir", $GameDir) }
if ($DesktopShortcut) { $tuiArgs += @("--desktop-shortcut", "1") }
if ($StartMenuShortcut) { $tuiArgs += @("--start-menu-shortcut", "1") }
if ($NoShortcuts) { $tuiArgs += @("--desktop-shortcut", "0", "--start-menu-shortcut", "0") }
if ($Yes) { $tuiArgs += "--yes" }
if ($NoTui) { $tuiArgs += "--no-tui" }
if ($DryRun) { $tuiArgs += "--dry-run" }

if ($DryRun) {
    Write-Host "[dry-run] Would launch container '$ContainerName' ($Ctr, jobs=$EffectiveJobs) and run /work/bin/civ3r-installer-tui (or bootstrap-in-container.sh)."
    exit 0
}

$savedProg = (& $Ctr exec $ContainerName sh -c 'cat /work/.prefetched-build-prog 2>/dev/null || true' | Out-String).Trim()
if (-not [string]::IsNullOrWhiteSpace($savedProg)) {
    $tuiArgs += @("--saved-build-prog", $savedProg)
}

$ttyArgs = if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { @("-i") } else { @("-it") }

# Fast-path: run existing Rust TUI immediately if already compiled inside container!
& $Ctr exec $ContainerName test -x /work/bin/civ3r-installer-tui 2>$null
if ($LASTEXITCODE -eq 0) {
    $execArgs = @("exec") + $ttyArgs + @(
        "-e", "HOME=/work/home", "-e", "CARGO_HOME=/work/cargo", "-e", "RUSTUP_HOME=/work/rustup",
        "-e", "CARGO_BUILD_JOBS=$EffectiveJobs",
        $ContainerName, "/work/bin/civ3r-installer-tui"
    ) + $tuiArgs
    & $Ctr @execArgs
    if ($LASTEXITCODE -ne 0) { throw "civ3r-installer-tui failed (exit code $LASTEXITCODE)." }
} else {
    $bootLocal = Join-Path $CacheDir "bootstrap-in-container.sh"
    & curl.exe -fL $TuiRawUrl -o $bootLocal
    if ($LASTEXITCODE -ne 0) { throw "Failed to download bootstrap-in-container.sh." }
    & $Ctr cp $bootLocal "${ContainerName}:/work/bootstrap-in-container.sh"
    & $Ctr exec $ContainerName chmod 0755 /work/bootstrap-in-container.sh
    $noTuiVal = if ($NoTui) { "1" } else { "0" }
    $execArgs = @("exec") + $ttyArgs + @(
        "-e", "HOME=/work/home", "-e", "CARGO_HOME=/work/cargo", "-e", "RUSTUP_HOME=/work/rustup",
        "-e", "CIV3R_JOBS=$EffectiveJobs", "-e", "CIV3R_NO_TUI=$noTuiVal",
        "-e", "CIV3R_TUI_FLAKE=$TuiFlake", "-e", "CIV3R_TUI_BRANCH=$TuiBranch",
        $ContainerName, "bash", "/work/bootstrap-in-container.sh"
    ) + $tuiArgs
    & $Ctr @execArgs
    if ($LASTEXITCODE -ne 0) { throw "bootstrap-in-container.sh failed (exit code $LASTEXITCODE)." }
}

# ---------------------------------------------------------------------------
# 2. Apply host-side actions emitted by civ3r-installer-tui
# ---------------------------------------------------------------------------

$ActionFileHost = Join-Path $CacheDir "civ3r-actions.env"
if (Test-Path -LiteralPath $ActionFileHost) { Remove-Item -LiteralPath $ActionFileHost -Force }
$null = & $Ctr cp "${ContainerName}:/work/.civ3r-actions" $ActionFileHost 2>$null
$actions = Parse-ActionFile -Path $ActionFileHost

$isLocal = ($actions["INSTALL_LOCATION"] -ne "remote")
$isActionDryRun = ($actions["DRY_RUN"] -eq "1")
$artifactPath = $actions["ARTIFACT_PATH"]

if ((-not $isActionDryRun) -and $isLocal -and (-not [string]::IsNullOrWhiteSpace($artifactPath))) {
    $resolvedGameDir = if (-not [string]::IsNullOrWhiteSpace($GameDir)) { $GameDir } else { $actions["GAME_DIR"] }
    $GameInfo = $null
    if (-not $BuildOnly) {
        if (-not [string]::IsNullOrWhiteSpace($resolvedGameDir)) {
            $GameInfo = Resolve-Civ3Paths -InputPath $resolvedGameDir
        }
        if ($null -eq $GameInfo -and (-not [Console]::IsInputRedirected)) {
            Write-Host ""
            $detected = Find-Civ3Installations
            if ($detected.Count -gt 0) {
                Write-Host "Detected Civilization III installations:" -ForegroundColor Green
                for ($i = 0; $i -lt $detected.Count; $i++) { Write-Host ("  [{0}] {1}" -f ($i + 1), $detected[$i]) }
            }
            while ($null -eq $GameInfo -and (-not $BuildOnly)) {
                $prompt = if ($detected.Count -gt 0) { "Enter [1-$($detected.Count)], a full folder path, or 'build-only'" } else { "Enter path to Civilization III Complete (or 'build-only')" }
                $ans = Read-Host $prompt
                if ([string]::IsNullOrWhiteSpace($ans)) { continue }
                if ($ans.Trim().ToLowerInvariant() -eq "build-only") { $BuildOnly = $true; break }
                $cand = $ans.Trim()
                if ($detected.Count -gt 0 -and $cand -match '^\d+$') {
                    $idx = [int]$cand - 1
                    if ($idx -ge 0 -and $idx -lt $detected.Count) { $cand = $detected[$idx] }
                }
                $GameInfo = Resolve-Civ3Paths -InputPath $cand
                if ($null -eq $GameInfo) { Write-Host "Civ3Conquests.exe not found in '$cand'." -ForegroundColor Red }
            }
        }
    }

    $EffectiveRuntimeDir = $RuntimeDir
    if ([string]::IsNullOrWhiteSpace($EffectiveRuntimeDir)) {
        $EffectiveRuntimeDir = if ($BuildOnly -or $null -eq $GameInfo) { Join-Path $DataRoot "dist\windows" } else { Join-Path $GameInfo.GameRoot "civ3r-wow64" }
    }
    New-Item -ItemType Directory -Path $EffectiveRuntimeDir -Force | Out-Null
    Write-Host "==> Copying compiled Windows bundle out of container to $EffectiveRuntimeDir..." -ForegroundColor Cyan
    & $Ctr cp "${ContainerName}:${artifactPath}/." $EffectiveRuntimeDir
    if ($LASTEXITCODE -ne 0) { throw "$Ctr cp failed." }

    if (-not $BuildOnly -and $null -ne $GameInfo) {
        $installer = Join-Path $EffectiveRuntimeDir "install-windows.ps1"
        $installParams = @{ GameDir = $GameInfo.ConquestsDir; RuntimeDir = $EffectiveRuntimeDir }
        if ($NoRegisterEffective) { $installParams["NoRegister"] = $true }
        & $installer @installParams

        $launcherPath = Join-Path $EffectiveRuntimeDir "Play Civilization III (Civ3Renderer).cmd"
        $iconExe = Join-Path $GameInfo.ConquestsDir "Civ3Conquests.exe"
        $iconLoc = if (Test-Path -LiteralPath $iconExe) { "$iconExe,0" } else { "" }

        if ($actions["DESKTOP_SHORTCUT"] -eq "1") {
            $deskLnk = Join-Path ([Environment]::GetFolderPath("Desktop")) "Civilization III (Civ3Renderer).lnk"
            New-WindowsShortcut -ShortcutPath $deskLnk -TargetPath $launcherPath -WorkingDirectory $EffectiveRuntimeDir -IconLocation $iconLoc
            Write-Host "Created Desktop shortcut: $deskLnk" -ForegroundColor Green
        }
        if ($actions["START_MENU_SHORTCUT"] -eq "1") {
            $startLnk = Join-Path ([Environment]::GetFolderPath("Programs")) "Civilization III (Civ3Renderer).lnk"
            New-WindowsShortcut -ShortcutPath $startLnk -TargetPath $launcherPath -WorkingDirectory $EffectiveRuntimeDir -IconLocation $iconLoc
            Write-Host "Created Start Menu shortcut: $startLnk" -ForegroundColor Green
        }
    }
}

if ($actions["DELETE_ENV"] -eq "1") {
    Write-Host "==> Deleting build container '$ContainerName' and volumes '$WorkVolume', '$NixVolume'..." -ForegroundColor Yellow
    $null = & $Ctr rm -f $ContainerName 2>$null
    $null = & $Ctr volume rm $WorkVolume $NixVolume 2>$null
    Write-Host "Build container and volumes deleted." -ForegroundColor Green
}
