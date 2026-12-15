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

$DataRoot = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "Civ3Renderer" } else { Join-Path ([IO.Path]::GetTempPath()) "Civ3Renderer" }
New-Item -ItemType Directory -Path $DataRoot -Force | Out-Null
$BootstrapLog = Join-Path $DataRoot "bootstrap.log"
[IO.File]::WriteAllText($BootstrapLog, "", [Text.Encoding]::UTF8)

$UseProgress = (-not $NoTui) -and (-not [Console]::IsOutputRedirected)

function Format-Duration {
    param([TimeSpan]$Span)
    return ("{0:00}:{1:00}" -f [int][Math]::Floor($Span.TotalMinutes), $Span.Seconds)
}

function Format-ProgressBar {
    param([Nullable[int]]$Percent, [int]$Tick)
    $width = 22
    if ($null -ne $Percent) {
        $p = [Math]::Max(0, [Math]::Min(100, [int]$Percent))
        $filled = [int][Math]::Round(($p * $width) / 100.0)
        $bar = ("#" * $filled) + ("-" * ($width - $filled))
        return ("[{0}] {1,3}%" -f $bar, $p)
    }
    $seg = 5
    $span = $width - $seg
    $cycle = $span * 2
    $pos = $Tick % $cycle
    if ($pos -gt $span) { $pos = $cycle - $pos }
    $bar = ("-" * $pos) + ("=" * $seg) + ("-" * ($span - $pos))
    return ("[{0}]     " -f $bar)
}

function Get-SubtaskProgress {
    param([string]$LogPath)
    $pct = $null
    $detail = ""
    if (-not (Test-Path -LiteralPath $LogPath)) { return @{ Pct = $pct; Detail = $detail } }
    try {
        $raw = [IO.File]::ReadAllText($LogPath)
    } catch {
        return @{ Pct = $pct; Detail = $detail }
    }
    if ([string]::IsNullOrEmpty($raw)) { return @{ Pct = $pct; Detail = $detail } }
    $norm = $raw -replace "`r", "`n"
    $lines = $norm -split "`n"
    $tailCount = [Math]::Min(80, $lines.Count)
    $tail = ($lines[($lines.Count - $tailCount)..($lines.Count - 1)]) -join "`n"

    # 1. Explicit percentage (curl -#, winget, podman machine init, etc.)
    $pctMatches = [regex]::Matches($tail, '(\d{1,3})(?:\.\d+)?%')
    if ($pctMatches.Count -gt 0) {
        $v = [int]$pctMatches[$pctMatches.Count - 1].Groups[1].Value
        if ($v -gt 100) { $v = 100 }
        $pct = $v
    }

    # 2. Podman machine init / start phases (check before generic image pull)
    if ($tail -match '(?i)Downloading VM image|Extracting compressed|Importing operating system|Machine init complete|Starting machine|Waiting for VM') {
        if ($tail -match '(?i)Machine init complete') {
            $pct = 100; $detail = "ready"
        } elseif ($tail -match '(?i)Waiting for VM') {
            if ($null -eq $pct) { $pct = 75 }
            $detail = "waiting for VM"
        } elseif ($tail -match '(?i)Starting machine') {
            if ($null -eq $pct) { $pct = 45 }
            $detail = "starting VM"
        } elseif ($tail -match '(?i)Extracting compressed|Importing operating system') {
            if ($null -eq $pct) { $pct = 80 }
            $detail = "extracting VM image"
        } elseif ($tail -match '(?i)Downloading VM image') {
            $detail = "downloading VM image"
        }
    # 3. Podman / Docker image pull phases (suppress sha256 blob hashes)
    } elseif ($tail -match '(?i)Copying blob|Copying config|Writing manifest|Storing signatures|Pulling from|Pull complete|Extracting') {
        $blobs = ([regex]::Matches($norm, '(?i)Copying blob|Pull complete|Already exists')).Count
        if ($tail -match '(?i)Storing signatures|Status: Downloaded') {
            $pct = 98; $detail = "finalizing image"
        } elseif ($tail -match '(?i)Writing manifest') {
            $pct = 92; $detail = "writing manifest"
        } elseif ($tail -match '(?i)Copying config') {
            $pct = 86; $detail = "saving image config"
        } elseif ($tail -match '(?i)Extracting') {
            if ($null -eq $pct) { $pct = 72 }
            $detail = "extracting layers"
        } elseif ($blobs -gt 0) {
            if ($null -eq $pct) { $pct = [Math]::Min(82, 15 + $blobs * 10) }
            $detail = "layer $blobs"
        } else {
            $detail = "fetching image"
        }
    } elseif ($tail -match '(?i)Found .* \[|Downloading https?://|Successfully verified|Starting package install|Successfully installed') {
        if ($tail -match '(?i)Successfully installed') {
            $pct = 100; $detail = "installed"
        } elseif ($tail -match '(?i)Starting package install') {
            if ($null -eq $pct) { $pct = 75 }
            $detail = "installing package"
        } elseif ($tail -match '(?i)Successfully verified') {
            if ($null -eq $pct) { $pct = 60 }
            $detail = "verified installer"
        } elseif ($tail -match '(?i)Downloading') {
            if ($null -eq $pct) { $pct = 30 }
            $detail = "downloading installer"
        }
    }

    return @{ Pct = $pct; Detail = $detail }
}

function Quote-WinArg {
    param([string]$Arg)
    if ($Arg -notmatch '[\s"]') { return $Arg }
    return '"' + ($Arg -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

function Invoke-Subtask {
    param(
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [switch]$AllowFailure
    )
    $subOut = Join-Path $env:TEMP ("civ3r-sub-" + [Guid]::NewGuid().ToString("N") + ".out")
    $subErr = Join-Path $env:TEMP ("civ3r-sub-" + [Guid]::NewGuid().ToString("N") + ".err")
    $subLog = Join-Path $env:TEMP ("civ3r-sub-" + [Guid]::NewGuid().ToString("N") + ".log")
    $sw = [Diagnostics.Stopwatch]::StartNew()
    [IO.File]::AppendAllText($BootstrapLog, "`r`n=== $Label ===`r`n", [Text.Encoding]::UTF8)

    if (-not $UseProgress) {
        Write-Host "==> $Label..." -ForegroundColor Cyan
    }

    $argStr = ($ArgumentList | ForEach-Object { Quote-WinArg $_ }) -join " "
    $proc = $null
    $rc = 1
    try {
        if ([string]::IsNullOrEmpty($argStr)) {
            $proc = Start-Process -FilePath $FilePath -NoNewWindow -PassThru -RedirectStandardOutput $subOut -RedirectStandardError $subErr
        } else {
            $proc = Start-Process -FilePath $FilePath -ArgumentList $argStr -NoNewWindow -PassThru -RedirectStandardOutput $subOut -RedirectStandardError $subErr
        }
        $tick = 0
        $lastLen = 0
        while (-not $proc.HasExited) {
            if ($UseProgress) {
                $combined = ""
                try {
                    if (Test-Path -LiteralPath $subOut) {
                        $fs = [IO.File]::Open($subOut, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                        $sr = New-Object IO.StreamReader($fs)
                        $combined += $sr.ReadToEnd()
                        $sr.Close(); $fs.Close()
                    }
                    if (Test-Path -LiteralPath $subErr) {
                        $fs = [IO.File]::Open($subErr, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                        $sr = New-Object IO.StreamReader($fs)
                        $combined += "`n" + $sr.ReadToEnd()
                        $sr.Close(); $fs.Close()
                    }
                    [IO.File]::WriteAllText($subLog, $combined, [Text.Encoding]::UTF8)
                } catch {}
                $p = Get-SubtaskProgress $subLog
                $bar = Format-ProgressBar -Percent $p.Pct -Tick $tick
                $suffix = if ($p.Detail) { " ($($p.Detail))" } else { "" }
                $el = Format-Duration $sw.Elapsed
                $line = "  $bar  $Label$suffix  $el"
                $pad = if ($lastLen -gt $line.Length) { " " * ($lastLen - $line.Length) } else { "" }
                $lastLen = $line.Length
                Write-Host -NoNewline ("`r" + $line + $pad)
                $tick++
            }
            Start-Sleep -Milliseconds 150
        }
        $proc.WaitForExit()
        $rc = $proc.ExitCode
    } finally {
        $finalOut = ""
        if (Test-Path -LiteralPath $subOut) { $finalOut += [IO.File]::ReadAllText($subOut); Remove-Item -LiteralPath $subOut -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $subErr) { $finalOut += "`n" + [IO.File]::ReadAllText($subErr); Remove-Item -LiteralPath $subErr -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $subLog) { Remove-Item -LiteralPath $subLog -Force -ErrorAction SilentlyContinue }
        [IO.File]::AppendAllText($BootstrapLog, $finalOut, [Text.Encoding]::UTF8)

        $el = Format-Duration $sw.Elapsed
        if ($rc -eq 0) {
            if ($UseProgress) {
                $doneLine = "  [OK] $Label ($el)"
                $pad = " " * [Math]::Max(0, 78 - $doneLine.Length)
                Write-Host ("`r" + $doneLine + $pad) -ForegroundColor Green
            } else {
                Write-Host "[OK] $Label ($el)" -ForegroundColor Green
            }
        } else {
            if ($UseProgress) {
                $failLine = "  [!!] $Label ($el)"
                $pad = " " * [Math]::Max(0, 78 - $failLine.Length)
                Write-Host ("`r" + $failLine + $pad) -ForegroundColor Red
            } else {
                Write-Host "[!!] $Label ($el)" -ForegroundColor Red
            }
            if (-not $AllowFailure) {
                Write-Host "  Last output (full log: $BootstrapLog):" -ForegroundColor Yellow
                $tailLines = (($finalOut -replace "`r", "`n") -split "`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                $tailLines | Select-Object -Last 20 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
            }
        }
    }

    if ($rc -ne 0 -and -not $AllowFailure) {
        throw "$Label failed with exit code $rc (see $BootstrapLog)."
    }
    return $rc
}

function Test-EngineReady {
    param([string]$Cmd)
    if (-not (Get-Command $Cmd -ErrorAction SilentlyContinue)) { return $false }
    try { $null = & $Cmd info 2>$null; return ($LASTEXITCODE -eq 0) } catch { return $false }
}

$script:PodmanWasRunning = 0

function Resolve-ContainerEngine {
    if ($Engine -eq "Podman") {
        if (Test-EngineReady "podman") { $script:PodmanWasRunning = 1; return "podman" }
        return ""
    }
    if ($Engine -eq "Docker") { if (Test-EngineReady "docker") { return "docker" } else { return "" } }
    if (Get-Command "podman" -ErrorAction SilentlyContinue) {
        if (Test-EngineReady "podman") { $script:PodmanWasRunning = 1; return "podman" }
        $script:PodmanWasRunning = 0
        $null = Invoke-Subtask -Label "Starting Podman machine" -FilePath "podman" -ArgumentList @("machine", "start") -AllowFailure
        if (Test-EngineReady "podman") { return "podman" }
    }
    if (Test-EngineReady "docker") { return "docker" }
    return ""
}

Write-Host ""
Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host "  Civ3Renderer - Installer Bootstrap (Windows)" -ForegroundColor White
Write-Host "==============================================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "What this script will do:" -ForegroundColor Yellow
Write-Host "  1. Ensure Podman (preferred) or Docker is running (offering install if missing)."
Write-Host "  2. Start a 'nixos/nix' build container (shut down automatically on exit) with"
Write-Host "     a host command bridge (/host-rpc) so the Rust TUI can locate Civilization III and install onto Windows."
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
                $null = Invoke-Subtask -Label "Installing Podman via winget" -FilePath "winget" `
                    -ArgumentList @("install", "-e", "--id", "RedHat.Podman", "--accept-package-agreements", "--accept-source-agreements")
            } else {
                $rel = Invoke-RestMethod "https://api.github.com/repos/containers/podman/releases/latest"
                $asset = $rel.assets | Where-Object { $_.name -like "podman-*-setup.exe" -or $_.name -like "podman-*.msi" } | Select-Object -First 1
                if (-not $asset) { throw "Could not find Podman Windows installer asset in latest GitHub release." }
                $dl = Join-Path $env:TEMP $asset.name
                $null = Invoke-Subtask -Label "Downloading Podman Windows installer" -FilePath "curl.exe" `
                    -ArgumentList @("-fL", "-#", $asset.browser_download_url, "-o", $dl)
                if ($dl.EndsWith(".msi")) {
                    $null = Invoke-Subtask -Label "Installing Podman" -FilePath "msiexec.exe" `
                        -ArgumentList @("/i", $dl, "/qn", "/norestart")
                } else {
                    $null = Invoke-Subtask -Label "Installing Podman" -FilePath $dl `
                        -ArgumentList @("/install", "/quiet", "/norestart")
                }
            }
            $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
            if (Get-Command "podman" -ErrorAction SilentlyContinue) {
                $null = Invoke-Subtask -Label "Initializing Podman Linux VM (one-time download)" -FilePath "podman" -ArgumentList @("machine", "init") -AllowFailure
                $null = Invoke-Subtask -Label "Starting Podman machine" -FilePath "podman" -ArgumentList @("machine", "start") -AllowFailure
                $Ctr = Resolve-ContainerEngine
            }
        } elseif ($p.Trim() -eq "2") {
            if (-not (Get-Command "winget" -ErrorAction SilentlyContinue)) {
                throw "winget not found. Install Docker Desktop from https://docs.docker.com/desktop/install/windows-install/"
            }
            $null = Invoke-Subtask -Label "Installing Docker Desktop via winget" -FilePath "winget" `
                -ArgumentList @("install", "-e", "--id", "Docker.DockerDesktop", "--accept-package-agreements", "--accept-source-agreements")
            throw "Docker Desktop installed. Launch Docker Desktop from Start Menu and re-run."
        }
    }
    if ([string]::IsNullOrWhiteSpace($Ctr)) {
        throw "Podman or Docker is required. If Podman was just installed, reopen PowerShell (or reboot if WSL2 was enabled) and re-run. Manual guide: $ManualGuideUrl"
    }
}
Write-Host "  [OK] Container runtime ready ($Ctr)" -ForegroundColor Green

$RpcDir             = Join-Path $DataRoot ("rpc-" + $PID)
$HostLogDir         = Join-Path $DataRoot "logs"
$HostLogFile        = Join-Path $HostLogDir "civ3r-installer.log"
$HostBootstrapLog   = Join-Path $HostLogDir "civ3r-bootstrap-tui.log"
$TotalCpus = [Math]::Max(1, [Environment]::ProcessorCount)
$EffectiveJobs = if ($Jobs -gt 0) { [Math]::Min($TotalCpus, $Jobs) } else { 0 }

$RpcJob = $null
$PrefetchJob = $null

try {
    if (-not $DryRun) {
        New-Item -ItemType Directory -Path $RpcDir -Force | Out-Null
        New-Item -ItemType Directory -Path $HostLogDir -Force | Out-Null
        $null = & $Ctr volume inspect $WorkVolume 2>$null
        if ($LASTEXITCODE -ne 0) { $null = & $Ctr volume create $WorkVolume 2>$null }
        $null = & $Ctr volume inspect $NixVolume 2>$null
        if ($LASTEXITCODE -ne 0) { $null = & $Ctr volume create $NixVolume 2>$null }
        & $Ctr image inspect $Image 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) {
            $null = Invoke-Subtask -Label "Downloading nixos/nix build image" -FilePath $Ctr -ArgumentList @("pull", $Image)
        }
        # Recreate thin container wrapper on persistent volumes so /host-rpc and /host-logs are mounted cleanly.
        $null = & $Ctr rm -f $ContainerName 2>$null
        $null = Invoke-Subtask -Label "Starting Nix build container" -FilePath $Ctr `
            -ArgumentList @("run", "-d", "--name", $ContainerName, "-v", "${WorkVolume}:/work", "-v", "${NixVolume}:/nix", "-v", "${RpcDir}:/host-rpc", "-v", "${HostLogDir}:/host-logs", $Image, "sleep", "infinity")

        if ((-not $Yes) -and (-not [Console]::IsInputRedirected) -and $EffectiveJobs -le 0) {
            $PrefetchJob = Start-Job -ScriptBlock {
                param($c, $cn, $ref, $br)
                $sh = "set -eu`nmkdir -p /etc/nix /work/home`ngrep -q experimental-features /etc/nix/nix.conf 2>/dev/null || printf 'experimental-features = nix-command flakes\nsandbox = false\n' >> /etc/nix/nix.conf`nsys=`$(nix --extra-experimental-features 'nix-command flakes' eval --impure --raw --expr builtins.currentSystem 2>/dev/null || true)`n[ -n `"`$sys`" ] || exit 0`nprog=`$(nix --extra-experimental-features 'nix-command flakes' --option sandbox false eval --raw '$ref/$br#apps.'`"`$sys`"`'.build-windows.program' 2>/dev/null || true)`n[ -n `"`$prog`" ] && printf '%s\n' `"`$prog`" > /work/.prefetched-build-prog || true`n"
                $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($sh))
                & $c exec -e HOME=/work/home $cn sh -c "printf '%s' '$b64' | base64 -d | sh"
            } -ArgumentList $Ctr, $ContainerName, $Civ3rFlake, $Branch
        }
    }

    if ($EffectiveJobs -le 0) {
        if ($Yes -or [Console]::IsInputRedirected) { $EffectiveJobs = $TotalCpus }
        else {
            Write-Host ""
            $def = if ($TotalCpus -gt 2) { $TotalCpus - 2 } else { $TotalCpus }
            $j = Read-Host "How many CPU cores/jobs should compilation use? [1-$TotalCpus] (default: $def)"
            $EffectiveJobs = if ([string]::IsNullOrWhiteSpace($j)) { $def } else { [int]$j.Trim() }
        }
    }
    if ($null -ne $PrefetchJob) {
        if ($PrefetchJob.State -eq "Running" -and $UseProgress) {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $tick = 0
            while ($PrefetchJob.State -eq "Running") {
                $bar = Format-ProgressBar -Percent $null -Tick $tick
                $el = Format-Duration $sw.Elapsed
                Write-Host -NoNewline ("`r  $bar  Finishing background Nix metadata prefetch  $el")
                $tick++
                Start-Sleep -Milliseconds 150
            }
            $el = Format-Duration $sw.Elapsed
            Write-Host ("`r  [OK] Finishing background Nix metadata prefetch ($el)                      ") -ForegroundColor Green
        }
        Wait-Job $PrefetchJob | Out-Null
        Remove-Job $PrefetchJob -Force -ErrorAction SilentlyContinue
        $PrefetchJob = $null
    }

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

    # Keep only v1 stable CLI flags here so an older cached TUI binary can always
    # start and self-update; pass newer metadata via CIV3R_* env vars.
    $tuiArgs = @(
        "--host-os", "windows", "--backend", $Ctr, "--container-name", $ContainerName,
        "--has-admin", [string]$HasAdmin, "--branch", $Branch, "--tui-branch", $TuiBranch,
        "--jobs", [string]$EffectiveJobs, "--repo-dir", "/work/Civ3Renderer",
        "--state-dir", "/work/state", "--tui-bin", "/work/bin/civ3r-installer-tui",
        "--host-rpc-dir", "/host-rpc", "--log-file", "/host-logs/civ3r-installer.log", "--no-sandbox"
    )
    if ($Yes) { $tuiArgs += "--yes" }
    if ($NoTui) { $tuiArgs += "--no-tui" }
    $savedProg = (& $Ctr exec $ContainerName sh -c 'cat /work/.prefetched-build-prog 2>/dev/null || true' | Out-String).Trim()
    if (-not [string]::IsNullOrWhiteSpace($savedProg)) { $tuiArgs += @("--saved-build-prog", $savedProg) }
    $tuiArgs += $ExtraTuiArgs

    $tuiEnvArgs = @(
        "-e", "HOME=/work/home",
        "-e", "CARGO_HOME=/work/cargo",
        "-e", "RUSTUP_HOME=/work/rustup",
        "-e", "CARGO_BUILD_JOBS=$EffectiveJobs",
        "-e", "CIV3R_WORK_VOLUME=$WorkVolume",
        "-e", "CIV3R_NIX_VOLUME=$NixVolume",
        "-e", "CIV3R_PODMAN_WAS_RUNNING=$($script:PodmanWasRunning)",
        "-e", "CIV3R_HOST_LOG_FILE=$HostLogFile",
        "-e", "CIV3R_HOST_BOOTSTRAP_LOG=$HostBootstrapLog"
    )

    $ttyArgs = if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { @("-i") } else { @("-it") }

    $runBootstrap = {
        $bootFile = Join-Path $RpcDir "bootstrap-in-container.sh"
        $null = Invoke-Subtask -Label "Fetching container TUI bootstrapper" -FilePath "curl.exe" `
            -ArgumentList @("-fsSL", "-#", $TuiRawUrl, "-o", $bootFile)
        & $Ctr cp $bootFile "${ContainerName}:/work/bootstrap-in-container.sh" 2>$null | Out-Null
        & $Ctr exec $ContainerName chmod 0755 /work/bootstrap-in-container.sh 2>$null | Out-Null
        $noTuiVal = if ($NoTui) { "1" } else { "0" }
        $execArgs = @("exec") + $ttyArgs + $tuiEnvArgs + @(
            "-e", "CIV3R_JOBS=$EffectiveJobs", "-e", "CIV3R_NO_TUI=$noTuiVal",
            "-e", "CIV3R_TUI_FLAKE=$TuiFlake", "-e", "CIV3R_TUI_BRANCH=$TuiBranch",
            $ContainerName, "bash", "/work/bootstrap-in-container.sh"
        ) + $tuiArgs
        & $Ctr @execArgs
        if ($LASTEXITCODE -ne 0) { throw "bootstrap-in-container.sh exited with $LASTEXITCODE." }
    }

    & $Ctr exec $ContainerName test -x /work/bin/civ3r-installer-tui 2>$null
    if ($LASTEXITCODE -eq 0) {
        $execArgs = @("exec") + $ttyArgs + $tuiEnvArgs + @($ContainerName, "/work/bin/civ3r-installer-tui") + $tuiArgs
        & $Ctr @execArgs
        if ($LASTEXITCODE -eq 2) {
            Write-Host "  [..] Cached installer TUI is outdated; rebuilding..." -ForegroundColor Cyan
            & $runBootstrap
        } elseif ($LASTEXITCODE -ne 0) {
            throw "civ3r-installer-tui exited with $LASTEXITCODE."
        }
    } else {
        & $runBootstrap
    }
} finally {
    if ($null -ne $RpcJob) { Stop-Job $RpcJob -ErrorAction SilentlyContinue; Remove-Job $RpcJob -Force -ErrorAction SilentlyContinue }
    if ($null -ne $PrefetchJob) { Stop-Job $PrefetchJob -ErrorAction SilentlyContinue; Remove-Job $PrefetchJob -Force -ErrorAction SilentlyContinue }
    $postExit = Join-Path $RpcDir "post-exit.ps1"
    if (Test-Path -LiteralPath $postExit) {
        try { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $postExit } catch {}
    }
    if (Test-Path -LiteralPath $RpcDir) { Remove-Item -LiteralPath $RpcDir -Recurse -Force -ErrorAction SilentlyContinue }
}
