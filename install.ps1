<#
.SYNOPSIS
    Minimal Windows bootstrapper for Civ3Renderer.

.DESCRIPTION
    Ensures Podman (preferred) or Docker is running, starts a nixos/nix
    container on persistent volumes with a host command bridge (/host-rpc),
    and hands off everything else (game folder search, compilation, install,
    shortcuts, remote SSH deploys, updates) to the shared Rust TUI:
      https://github.com/sirati/Civ3Renderer-installer-tui
#>
[CmdletBinding()]
param(
    [ValidateSet("Auto", "Podman", "Docker")]
    [string]$Engine = "Auto",

    [string]$ContainerName = "civ3r-nix-builder",
    [string]$WorkVolume = "civ3r-nix-work",
    [string]$NixVolume = "civ3r-nix-store",
    [string]$Image = "docker.io/nixos/nix:latest",
    [string]$Branch = "master",
    [string]$TuiBranch = "main",
    [int]$Jobs = 0,
    [switch]$Yes,
    [switch]$NoTui,
    [switch]$DryRun,

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ExtraTuiArgs = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$ManualGuideUrl = "https://github.com/sirati/Civ3Renderer/blob/master/docs/nix-setup.md"
$TuiSourceUrl   = "https://github.com/sirati/Civ3Renderer-installer-tui/blob/main/src/main.rs"
$TuiRawUrl      = "https://raw.githubusercontent.com/sirati/Civ3Renderer-installer-tui/$TuiBranch/bootstrap-in-container.sh"
$TuiFlake       = "github:sirati/Civ3Renderer-installer-tui"
$Civ3rFlake     = "github:sirati/Civ3Renderer"

try {
    [Net.ServicePointManager]::SecurityProtocol = `
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

function Test-EngineReady {
    param([string]$Cmd)
    if (-not (Get-Command $Cmd -ErrorAction SilentlyContinue)) { return $false }
    try { $null = & $Cmd info 2>$null; return ($LASTEXITCODE -eq 0) } catch { return $false }
}

function Resolve-ContainerEngine {
    if ($Engine -eq "Podman") { if (Test-EngineReady "podman") { return "podman" } else { return "" } }
    if ($Engine -eq "Docker") { if (Test-EngineReady "docker") { return "docker" } else { return "" } }
    if (Get-Command "podman" -ErrorAction SilentlyContinue) {
        if (Test-EngineReady "podman") { return "podman" }
        & podman machine start 2>$null | Out-Null
        if (Test-EngineReady "podman") { return "podman" }
    }
    if (Test-EngineReady "docker") { return "docker" }
    return ""
}

Write-Host ""
Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "  Civ3Renderer - Minimal Installer Bootstrap (Windows)" -ForegroundColor White
Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "What this script will do:" -ForegroundColor Yellow
Write-Host "  1. Ensure Podman (preferred) or Docker is running (offering winget install if missing)."
Write-Host "  2. Start a persistent 'nixos/nix' container with a host command bridge (/host-rpc)"
Write-Host "     so the in-container Rust TUI can locate Civilization III and install onto Windows."
Write-Host "  3. Launch the shared Rust installer TUI (compiling it on first run)."
Write-Host ""
Write-Host "Prefer manual commands?  $ManualGuideUrl" -ForegroundColor Cyan
Write-Host "Rust TUI source code:    $TuiSourceUrl" -ForegroundColor DarkCyan
Write-Host ""

$HasAdmin = 1
if (-not $Yes -and -not [Console]::IsInputRedirected) {
    $a = Read-Host "1. Do you have Administrator privileges on this Windows machine? [Y/n]"
    if (-not [string]::IsNullOrWhiteSpace($a) -and $a.Trim().ToLowerInvariant() -notin @("y", "yes")) {
        $HasAdmin = 0
    } else {
        Write-Host ""
        Write-Host "2. Choose rootless container (recommended) or view manual NixOS-WSL guide:" -ForegroundColor White
        Write-Host "  [1] Rootless container  (Podman/Docker 'nixos/nix'; easiest cleanup)"
        Write-Host "  [2] Show manual NixOS-WSL guide link and exit"
        $m = Read-Host "Select [1/2] (default: 1)"
        if ($m.Trim() -eq "2") { Write-Host "Manual guide: $ManualGuideUrl" -ForegroundColor Cyan; exit 0 }
    }
}

$Ctr = if ($DryRun) { if ($Engine -eq "Docker") { "docker" } else { "podman" } } else { Resolve-ContainerEngine }
if ([string]::IsNullOrWhiteSpace($Ctr)) {
    if ((-not $Yes) -and (-not [Console]::IsInputRedirected)) {
        Write-Host "Neither Podman nor Docker is running." -ForegroundColor Yellow
        Write-Host "  [1] Install Podman automatically (recommended)"
        Write-Host "  [2] Install Docker Desktop (via winget)"
        Write-Host "  [3] Cancel (manual guide: $ManualGuideUrl)"
        $p = Read-Host "Select [1-3] (default: 1)"
        if ([string]::IsNullOrWhiteSpace($p)) { $p = "1" }
        if ($p.Trim() -eq "1") {
            if (Get-Command "winget" -ErrorAction SilentlyContinue) {
                & winget install -e --id RedHat.Podman --accept-package-agreements --accept-source-agreements
            } else {
                Write-Host "==> Downloading official Podman Windows installer from GitHub..." -ForegroundColor Cyan
                $rel = Invoke-RestMethod "https://api.github.com/repos/containers/podman/releases/latest"
                $asset = $rel.assets | Where-Object { $_.name -like "podman-*-setup.exe" -or $_.name -like "podman-*.msi" } | Select-Object -First 1
                if (-not $asset) { throw "Could not find Podman Windows installer asset in latest GitHub release." }
                $dl = Join-Path $env:TEMP $asset.name
                & curl.exe -fL $asset.browser_download_url -o $dl
                if ($LASTEXITCODE -ne 0) { throw "Failed to download Podman installer." }
                if ($dl.EndsWith(".msi")) {
                    Start-Process msiexec.exe -ArgumentList "/i `"$dl`" /qn /norestart" -Wait
                } else {
                    Start-Process $dl -ArgumentList "/install /quiet /norestart" -Wait
                }
            }
            $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
            if (Get-Command "podman" -ErrorAction SilentlyContinue) {
                Write-Host "==> Initializing and starting Podman machine..." -ForegroundColor Cyan
                & podman machine init
                & podman machine start
                $Ctr = Resolve-ContainerEngine
            }
        } elseif ($p.Trim() -eq "2") {
            if (-not (Get-Command "winget" -ErrorAction SilentlyContinue)) {
                throw "winget not found. Install Docker Desktop from https://docs.docker.com/desktop/install/windows-install/"
            }
            & winget install -e --id Docker.DockerDesktop --accept-package-agreements --accept-source-agreements
            throw "Docker Desktop installed. Launch Docker Desktop from Start Menu and re-run."
        }
    }
    if ([string]::IsNullOrWhiteSpace($Ctr)) {
        throw "Podman or Docker is required. If Podman was just installed, reopen PowerShell (or reboot if WSL2 was enabled) and re-run. Manual guide: $ManualGuideUrl"
    }
}
Write-Host "==> Using container runtime: $Ctr" -ForegroundColor Cyan

$DataRoot = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "Civ3Renderer" } else { Join-Path ([IO.Path]::GetTempPath()) "Civ3Renderer" }
$RpcDir   = Join-Path $DataRoot ("rpc-" + $PID)
$TotalCpus = [Math]::Max(1, [Environment]::ProcessorCount)
$EffectiveJobs = if ($Jobs -gt 0) { [Math]::Min($TotalCpus, $Jobs) } else { 0 }

$RpcJob = $null
$PrefetchJob = $null

try {
    if (-not $DryRun) {
        New-Item -ItemType Directory -Path $RpcDir -Force | Out-Null
        $null = & $Ctr volume inspect $WorkVolume 2>$null
        if ($LASTEXITCODE -ne 0) { $null = & $Ctr volume create $WorkVolume }
        $null = & $Ctr volume inspect $NixVolume 2>$null
        if ($LASTEXITCODE -ne 0) { $null = & $Ctr volume create $NixVolume }
        & $Ctr image inspect $Image 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { & $Ctr pull $Image }
        # Recreate thin container wrapper on persistent volumes so /host-rpc is mounted cleanly.
        $null = & $Ctr rm -f $ContainerName 2>$null
        & $Ctr run -d --name $ContainerName -v "${WorkVolume}:/work" -v "${NixVolume}:/nix" -v "${RpcDir}:/host-rpc" $Image sleep infinity | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "$Ctr run failed." }

        if ((-not $Yes) -and (-not [Console]::IsInputRedirected) -and $EffectiveJobs -le 0) {
            Write-Host "(Prefetching Civ3Renderer Nix evaluation in the background...)" -ForegroundColor DarkGray
            $PrefetchJob = Start-Job -ScriptBlock {
                param($c, $cn, $ref, $br)
                $sh = "set -eu`nmkdir -p /etc/nix /work/home`ngrep -q experimental-features /etc/nix/nix.conf 2>/dev/null || printf 'experimental-features = nix-command flakes\nsandbox = false\n' >> /etc/nix/nix.conf`nprog=`$(nix --extra-experimental-features 'nix-command flakes' --option sandbox false eval --raw '$ref/$br#apps.x86_64-linux.build-windows.program' 2>/dev/null || true)`n[ -n `"`$prog`" ] && printf '%s\n' `"`$prog`" > /work/.prefetched-build-prog || true`n"
                $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($sh))
                & $c exec -e HOME=/work/home $cn sh -c "printf '%s' '$b64' | base64 -d | sh"
            } -ArgumentList $Ctr, $ContainerName, $Civ3rFlake, $Branch
        }
    }

    if ($EffectiveJobs -le 0) {
        if ($Yes -or [Console]::IsInputRedirected) { $EffectiveJobs = $TotalCpus }
        else {
            $def = if ($TotalCpus -gt 2) { $TotalCpus - 2 } else { $TotalCpus }
            $j = Read-Host "How many CPU cores/jobs should compilation use? [1-$TotalCpus] (default: $def)"
            $EffectiveJobs = if ([string]::IsNullOrWhiteSpace($j)) { $def } else { [int]$j.Trim() }
        }
    }
    if ($null -ne $PrefetchJob) { Wait-Job $PrefetchJob | Out-Null; Remove-Job $PrefetchJob -Force -ErrorAction SilentlyContinue; $PrefetchJob = $null }

    if ($DryRun) {
        Write-Host "[dry-run] Would start '$ContainerName' ($Ctr, jobs=$EffectiveJobs, rpc=$RpcDir) and hand off to civ3r-installer-tui."
        exit 0
    }

    # -------------------------------------------------------------------------
    # Host command bridge:
    # This explicitly allows the in-container Rust TUI to execute commands
    # dynamically on the Windows host (for example: searching for Civilization III
    # installations, copying compiled files out, running install-windows.ps1, and
    # creating Desktop/Start Menu shortcuts).
    # If in doubt, inspect the Rust TUI source code before running:
    #   https://github.com/sirati/Civ3Renderer-installer-tui/blob/main/src/main.rs
    # -------------------------------------------------------------------------
    $RpcJob = Start-Job -ScriptBlock {
        param($dir)
        while ($true) {
            foreach ($ready in (Get-ChildItem -LiteralPath $dir -Filter "req-*.ready" -ErrorAction SilentlyContinue)) {
                $id = (Get-Content -LiteralPath $ready.FullName -Raw).Trim()
                Remove-Item -LiteralPath $ready.FullName -Force -ErrorAction SilentlyContinue
                $scriptPath = Join-Path $dir "req-$id.ps1"
                $outPath    = Join-Path $dir "res-$id.out"
                $rcPath     = Join-Path $dir "res-$id.rc"
                $donePath   = Join-Path $dir "res-$id.done"
                $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath 2>&1 | Out-String
                $rc  = $LASTEXITCODE
                [IO.File]::WriteAllText($outPath, $out, [Text.Encoding]::UTF8)
                [IO.File]::WriteAllText($rcPath, "$rc`n", [Text.Encoding]::ASCII)
                [IO.File]::WriteAllText($donePath, "1`n", [Text.Encoding]::ASCII)
            }
            Start-Sleep -Milliseconds 50
        }
    } -ArgumentList $RpcDir

    $tuiArgs = @(
        "--host-os", "windows", "--backend", $Ctr, "--container-name", $ContainerName,
        "--has-admin", [string]$HasAdmin, "--branch", $Branch, "--tui-branch", $TuiBranch,
        "--jobs", [string]$EffectiveJobs, "--repo-dir", "/work/Civ3Renderer",
        "--state-dir", "/work/state", "--tui-bin", "/work/bin/civ3r-installer-tui",
        "--host-rpc-dir", "/host-rpc", "--log-file", "/work/civ3r-installer.log", "--no-sandbox"
    )
    if ($Yes) { $tuiArgs += "--yes" }
    if ($NoTui) { $tuiArgs += "--no-tui" }
    $savedProg = (& $Ctr exec $ContainerName sh -c 'cat /work/.prefetched-build-prog 2>/dev/null || true' | Out-String).Trim()
    if (-not [string]::IsNullOrWhiteSpace($savedProg)) { $tuiArgs += @("--saved-build-prog", $savedProg) }
    $tuiArgs += $ExtraTuiArgs

    $ttyArgs = if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { @("-i") } else { @("-it") }

    & $Ctr exec $ContainerName test -x /work/bin/civ3r-installer-tui 2>$null
    if ($LASTEXITCODE -eq 0) {
        $execArgs = @("exec") + $ttyArgs + @(
            "-e", "HOME=/work/home", "-e", "CARGO_HOME=/work/cargo", "-e", "RUSTUP_HOME=/work/rustup",
            "-e", "CARGO_BUILD_JOBS=$EffectiveJobs", $ContainerName, "/work/bin/civ3r-installer-tui"
        ) + $tuiArgs
        & $Ctr @execArgs
        if ($LASTEXITCODE -ne 0) { throw "civ3r-installer-tui exited with $LASTEXITCODE." }
    } else {
        $bootFile = Join-Path $RpcDir "bootstrap-in-container.sh"
        & curl.exe -fL $TuiRawUrl -o $bootFile
        if ($LASTEXITCODE -ne 0) { throw "Failed to download bootstrap-in-container.sh." }
        & $Ctr cp $bootFile "${ContainerName}:/work/bootstrap-in-container.sh"
        & $Ctr exec $ContainerName chmod 0755 /work/bootstrap-in-container.sh
        $noTuiVal = if ($NoTui) { "1" } else { "0" }
        $execArgs = @("exec") + $ttyArgs + @(
            "-e", "HOME=/work/home", "-e", "CARGO_HOME=/work/cargo", "-e", "RUSTUP_HOME=/work/rustup",
            "-e", "CIV3R_JOBS=$EffectiveJobs", "-e", "CIV3R_NO_TUI=$noTuiVal",
            "-e", "CIV3R_TUI_FLAKE=$TuiFlake", "-e", "CIV3R_TUI_BRANCH=$TuiBranch",
            $ContainerName, "bash", "/work/bootstrap-in-container.sh"
        ) + $tuiArgs
        & $Ctr @execArgs
        if ($LASTEXITCODE -ne 0) { throw "bootstrap-in-container.sh exited with $LASTEXITCODE." }
    }

    if (Test-Path -LiteralPath (Join-Path $RpcDir "delete-env")) {
        Write-Host "==> Deleting build container '$ContainerName' and volumes '$WorkVolume', '$NixVolume'..." -ForegroundColor Yellow
        $null = & $Ctr rm -f $ContainerName 2>$null
        $null = & $Ctr volume rm $WorkVolume $NixVolume 2>$null
        Write-Host "Build container and volumes deleted." -ForegroundColor Green
    }
} finally {
    if ($null -ne $RpcJob) { Stop-Job $RpcJob -ErrorAction SilentlyContinue; Remove-Job $RpcJob -Force -ErrorAction SilentlyContinue }
    if ($null -ne $PrefetchJob) { Stop-Job $PrefetchJob -ErrorAction SilentlyContinue; Remove-Job $PrefetchJob -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $RpcDir) { Remove-Item -LiteralPath $RpcDir -Recurse -Force -ErrorAction SilentlyContinue }
}
