#!/usr/bin/env bash
# Minimal Linux & macOS bootstrapper for Civ3Renderer.
#
# Ensures Podman (preferred) or Docker is available, starts a nixos/nix
# container on persistent volumes with SSH agent forwarding and a host command
# bridge (/host-rpc), then hands off everything else to the shared Rust TUI:
#   https://github.com/sirati/Civ3Renderer-installer-tui
set -euo pipefail

MANUAL_GUIDE_URL="https://github.com/sirati/Civ3Renderer/blob/master/docs/nix-setup.md"
TUI_SOURCE_URL="https://github.com/sirati/Civ3Renderer-installer-tui/blob/main/src/main.rs"
TUI_RAW_URL="${CIV3R_TUI_RAW_URL:-https://raw.githubusercontent.com/sirati/Civ3Renderer-installer-tui/main/bootstrap-in-container.sh}"
TUI_FLAKE="${CIV3R_TUI_FLAKE:-github:sirati/Civ3Renderer-installer-tui}"
TUI_BRANCH="${CIV3R_TUI_BRANCH:-main}"
CIV3R_FLAKE="${CIV3R_FLAKE:-github:sirati/Civ3Renderer}"
CIV3R_BRANCH="${CIV3R_BRANCH:-master}"

CONTAINER_NAME="${CIV3R_CONTAINER_NAME:-civ3r-nix-builder}"
WORK_VOLUME="${CIV3R_WORK_VOLUME:-civ3r-nix-work}"
NIX_VOLUME="${CIV3R_NIX_VOLUME:-civ3r-nix-store}"
IMAGE="${CIV3R_NIX_IMAGE:-docker.io/nixos/nix:latest}"

HOST_OS="linux"
if [ "$(uname -s)" = "Darwin" ]; then
  HOST_OS="macos"
  for _p in "$HOME/.local/podman/bin" /opt/podman/bin /opt/homebrew/bin /usr/local/bin; do
    [ -d "$_p" ] && case ":$PATH:" in *":$_p:"*) ;; *) PATH="$_p:$PATH" ;; esac
  done
  export PATH
fi

HAS_TTY=0
if [ -t 0 ] || ( : </dev/tty ) 2>/dev/null; then
  HAS_TTY=1
fi

JOBS=""
FORCE_ENGINE=""
NATIVE_NIX=0
YES=0
NO_TUI=0
DRY_RUN=0
EXTRA_TUI_ARGS=()

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      cat <<'EOF'
Usage: install.sh [options] [-- <extra civ3r-installer-tui args>]

Minimal host bootstrapper for Linux and macOS. Starts a Podman/Docker nixos/nix
container with a host command bridge and hands off to Civ3Renderer-installer-tui.

Options:
  --engine podman|docker   Force container runtime (default: podman preferred)
  --native-nix             Run the Rust TUI directly with host Nix (no container)
  --jobs N                 Restrict Nix, Cargo, and the TUI build to N cores
  --branch NAME            Civ3Renderer branch to build (default: master)
  --yes                    Non-interactive defaults
  --no-tui                 Plain scrolling output inside the TUI
  --dry-run                Preview without modifying system or compiling
EOF
      exit 0 ;;
    --engine) FORCE_ENGINE="${2:?--engine requires podman or docker}"; shift ;;
    --engine=*) FORCE_ENGINE="${1#--engine=}" ;;
    --native-nix) NATIVE_NIX=1 ;;
    --jobs) JOBS="${2:?--jobs requires an integer}"; shift ;;
    --jobs=*) JOBS="${1#--jobs=}" ;;
    --branch) CIV3R_BRANCH="${2:?--branch requires a name}"; shift ;;
    --branch=*) CIV3R_BRANCH="${1#--branch=}" ;;
    --yes|-y) YES=1 ;;
    --no-tui) NO_TUI=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --) shift; EXTRA_TUI_ARGS+=("$@"); break ;;
    *) EXTRA_TUI_ARGS+=("$1") ;;
  esac
  shift
done

LOG_DIR="${HOME}/.cache"
mkdir -p "$LOG_DIR" 2>/dev/null || LOG_DIR="/tmp"
BOOTSTRAP_LOG="${LOG_DIR}/civ3r-bootstrap.log"
: > "$BOOTSTRAP_LOG" 2>/dev/null || BOOTSTRAP_LOG="/tmp/civ3r-bootstrap-$$.log"

USE_PROGRESS=0
if [ -t 1 ] && [ "$NO_TUI" = 0 ]; then
  USE_PROGRESS=1
fi

# ---------------------------------------------------------------------------
# Quiet subtask runner with live progress bar (Bash 3.2+ compatible).
# Captures noisy package-manager / Podman / curl output into BOOTSTRAP_LOG,
# displays a single clean progress bar with real subtask progress, and only
# dumps recent log lines if the subtask fails.
# ---------------------------------------------------------------------------
format_duration() {
  local s="$1"
  printf '%02d:%02d' $((s / 60)) $((s % 60))
}

draw_bar_pct() {
  local pct="$1" width=22 filled empty bar
  [ "$pct" -lt 0 ] && pct=0
  [ "$pct" -gt 100 ] && pct=100
  filled=$(( (pct * width + 50) / 100 ))
  [ "$filled" -gt "$width" ] && filled=$width
  empty=$((width - filled))
  bar="$(printf '%*s' "$filled" '' | tr ' ' '#')$(printf '%*s' "$empty" '' | tr ' ' '-')"
  printf '[%s] %3d%%' "$bar" "$pct"
}

draw_bar_pulse() {
  local tick="$1" width=22 seg=5 pos left right bar
  local span=$((width - seg))
  local cycle=$((span * 2))
  pos=$((tick % cycle))
  if [ "$pos" -gt "$span" ]; then
    pos=$((cycle - pos))
  fi
  left="$pos"
  right=$((span - pos))
  bar="$(printf '%*s' "$left" '' | tr ' ' '-')$(printf '%*s' "$seg" '' | tr ' ' '=')$(printf '%*s' "$right" '' | tr ' ' '-')"
  printf '[%s]     ' "$bar"
}

parse_subtask_progress() {
  local log_file="$1"
  local pct="" detail=""
  [ -s "$log_file" ] || { printf '|\n'; return 0; }

  # Normalize CR-updated lines and inspect the tail cleanly without dumping hashes.
  local tail_txt
  tail_txt=$(tr '\r' '\n' < "$log_file" 2>/dev/null | tail -n 80 || true)

  # 1. Explicit percentage (curl -#, podman machine init, apt, pacman, etc.)
  local last_pct
  last_pct=$(printf '%s\n' "$tail_txt" | grep -Eo '[0-9]{1,3}(\.[0-9]+)?%' | tail -n 1 || true)
  if [ -n "$last_pct" ]; then
    pct="${last_pct%%%}"
    pct="${pct%%.*}"
    if [ "$pct" -gt 100 ] 2>/dev/null; then pct=100; fi
  fi

  # 2. Podman machine init / start phases (check before generic Downloading)
  if printf '%s\n' "$tail_txt" | grep -qiE 'Downloading VM image|Extracting compressed file|Importing operating system|Machine init complete|Starting machine|Waiting for VM'; then
    if printf '%s\n' "$tail_txt" | grep -qi 'Machine init complete'; then
      pct=100; detail="ready"
    elif printf '%s\n' "$tail_txt" | grep -qi 'Waiting for VM'; then
      [ -z "$pct" ] && pct=75
      detail="waiting for VM"
    elif printf '%s\n' "$tail_txt" | grep -qi 'Starting machine'; then
      [ -z "$pct" ] && pct=45
      detail="starting VM"
    elif printf '%s\n' "$tail_txt" | grep -qiE 'Extracting compressed|Importing operating system'; then
      [ -z "$pct" ] && pct=80
      detail="extracting VM image"
    elif printf '%s\n' "$tail_txt" | grep -qi 'Downloading VM image'; then
      detail="downloading VM image"
    fi
  # 3. Podman / Docker image pull phases (suppress all sha256 blob hashes)
  elif printf '%s\n' "$tail_txt" | grep -qiE 'Copying blob|Copying config|Writing manifest|Storing signatures|Pulling from|Pull complete|Extracting'; then
    local blobs=0
    blobs=$(tr '\r' '\n' < "$log_file" 2>/dev/null | grep -ciE 'Copying blob|Pull complete|Already exists' || true)
    if printf '%s\n' "$tail_txt" | grep -qiE 'Storing signatures|Status: Downloaded'; then
      pct=98; detail="finalizing image"
    elif printf '%s\n' "$tail_txt" | grep -qi 'Writing manifest'; then
      pct=92; detail="writing manifest"
    elif printf '%s\n' "$tail_txt" | grep -qi 'Copying config'; then
      pct=86; detail="saving image config"
    elif printf '%s\n' "$tail_txt" | grep -qi 'Extracting'; then
      [ -z "$pct" ] && pct=72
      detail="extracting layers"
    elif [ "$blobs" -gt 0 ]; then
      if [ -z "$pct" ]; then
        pct=$((15 + blobs * 10))
        [ "$pct" -gt 82 ] && pct=82
      fi
      detail="layer ${blobs}"
    else
      detail="fetching image"
    fi
  # 4. Homebrew install phases (hide auto-update / New Formulae spam)
  elif printf '%s\n' "$tail_txt" | grep -qiE '==> Fetching|==> Downloading|==> Pouring|==> Summary|==> Installing'; then
    if printf '%s\n' "$tail_txt" | grep -qi '==> Summary'; then
      pct=95; detail="finishing"
    elif printf '%s\n' "$tail_txt" | grep -qi '==> Pouring'; then
      [ -z "$pct" ] && pct=75
      detail="installing packages"
    elif printf '%s\n' "$tail_txt" | grep -qi '==> Installing'; then
      [ -z "$pct" ] && pct=65
      detail="installing packages"
    elif printf '%s\n' "$tail_txt" | grep -qiE '==> Fetching|==> Downloading'; then
      [ -z "$pct" ] && pct=35
      detail="downloading packages"
    fi
  # 5. Linux package manager phases
  elif printf '%s\n' "$tail_txt" | grep -qiE 'Setting up|Unpacking|Reading package lists|Installing|Downloading Packages|Verifying'; then
    if printf '%s\n' "$tail_txt" | grep -qi 'Setting up'; then
      [ -z "$pct" ] && pct=80
      detail="configuring packages"
    elif printf '%s\n' "$tail_txt" | grep -qiE 'Unpacking|Installing'; then
      [ -z "$pct" ] && pct=55
      detail="installing packages"
    elif printf '%s\n' "$tail_txt" | grep -qiE 'Reading package lists|Downloading'; then
      [ -z "$pct" ] && pct=25
      detail="downloading packages"
    fi
  fi

  printf '%s|%s\n' "$pct" "$detail"
}

run_subtask() {
  local label="$1"
  shift
  local sub_log start_ts pid rc=0 tick=0
  sub_log=$(mktemp "${TMPDIR:-/tmp}/civ3r-task.XXXXXX")
  start_ts=$(date +%s)

  printf '\n=== %s ===\n' "$label" >> "$BOOTSTRAP_LOG" 2>/dev/null || true

  if [ "$USE_PROGRESS" = 0 ]; then
    printf '==> %s...\n' "$label"
    set +e
    "$@" >"$sub_log" 2>&1
    rc=$?
    set -e
    cat "$sub_log" >> "$BOOTSTRAP_LOG" 2>/dev/null || true
    if [ "$rc" -ne 0 ]; then
      printf '[!!] %s failed (see %s)\n' "$label" "$BOOTSTRAP_LOG" >&2
      tail -n 25 "$sub_log" >&2 || true
    else
      printf '[OK] %s\n' "$label"
    fi
    rm -f "$sub_log"
    return "$rc"
  fi

  set +e
  "$@" >"$sub_log" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    local now elapsed el_str parsed pct detail bar suffix
    now=$(date +%s)
    elapsed=$((now - start_ts))
    el_str=$(format_duration "$elapsed")
    parsed=$(parse_subtask_progress "$sub_log")
    pct="${parsed%%|*}"
    detail="${parsed#*|}"
    if [ -n "$pct" ]; then
      bar=$(draw_bar_pct "$pct")
    else
      bar=$(draw_bar_pulse "$tick")
    fi
    suffix=""
    [ -n "$detail" ] && suffix=" (${detail})"
    printf '\r\033[K  \033[36m%s\033[0m  %s%s  \033[90m%s\033[0m' "$bar" "$label" "$suffix" "$el_str"
    tick=$((tick + 1))
    sleep 0.15
  done
  wait "$pid"
  rc=$?
  set -e

  cat "$sub_log" >> "$BOOTSTRAP_LOG" 2>/dev/null || true
  local end_el
  end_el=$(format_duration $(( $(date +%s) - start_ts )))
  if [ "$rc" -eq 0 ]; then
    printf '\r\033[K  \033[32m[OK]\033[0m %s \033[90m(%s)\033[0m\n' "$label" "$end_el"
  else
    printf '\r\033[K  \033[31m[!!]\033[0m %s \033[90m(%s)\033[0m\n' "$label" "$end_el" >&2
    printf '  Last output (full log: %s):\n' "$BOOTSTRAP_LOG" >&2
    tr '\r' '\n' < "$sub_log" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 20 | sed 's/^/    /' >&2 || true
  fi
  rm -f "$sub_log"
  return "$rc"
}

detect_cpus() {
  if command -v nproc >/dev/null 2>&1; then nproc
  elif command -v sysctl >/dev/null 2>&1; then sysctl -n hw.ncpu
  else echo 4; fi
}

read_line() {
  local _var="$1" _val=""
  if [ -t 0 ]; then
    read -r _val || _val=""
  elif [ "$HAS_TTY" = 1 ]; then
    read -r _val </dev/tty || _val=""
  fi
  printf -v "$_var" '%s' "$_val"
}

ask_yn() {
  local prompt="$1" def="${2:-y}" ans="" hint="[Y/n]"
  if [ "$YES" = 1 ]; then
    [ "$def" = "y" ]
    return
  fi
  [ "$def" = "n" ] && hint="[y/N]"
  printf '%s %s ' "$prompt" "$hint"
  read_line ans
  ans=$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]')
  if [ -z "$ans" ]; then [ "$def" = "y" ]; return; fi
  [ "$ans" = "y" ] || [ "$ans" = "yes" ]
}

PODMAN_WAS_RUNNING=0

ensure_macos_podman_machine() {
  if podman info >/dev/null 2>&1; then
    return 0
  fi
  if ! podman machine list --format '{{.Name}}' 2>/dev/null | grep -q .; then
    run_subtask "Initializing Podman Linux VM (one-time download)" podman machine init || true
  fi
  run_subtask "Starting Podman machine" podman machine start || true
  podman info >/dev/null 2>&1
}

detect_container_engine() {
  CTR=""
  if [ -n "$FORCE_ENGINE" ]; then
    if command -v "$FORCE_ENGINE" >/dev/null 2>&1; then
      if [ "$FORCE_ENGINE" = "podman" ] && [ "$HOST_OS" = "macos" ]; then
        if podman info >/dev/null 2>&1; then
          PODMAN_WAS_RUNNING=1
          CTR="podman"; return 0
        fi
        PODMAN_WAS_RUNNING=0
        ensure_macos_podman_machine && { CTR="podman"; return 0; }
      elif "$FORCE_ENGINE" info >/dev/null 2>&1; then
        [ "$FORCE_ENGINE" = "podman" ] && PODMAN_WAS_RUNNING=1
        CTR="$FORCE_ENGINE"; return 0
      fi
    fi
    return 1
  fi
  if command -v podman >/dev/null 2>&1; then
    if podman info >/dev/null 2>&1; then
      PODMAN_WAS_RUNNING=1
      CTR="podman"; return 0
    fi
    if [ "$HOST_OS" = "macos" ]; then
      PODMAN_WAS_RUNNING=0
      ensure_macos_podman_machine && { CTR="podman"; return 0; }
    fi
  fi
  command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && { CTR="docker"; return 0; }
  return 1
}

detect_host_nix() {
  if command -v nix >/dev/null 2>&1; then return 0; fi
  for p in /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh "$HOME/.nix-profile/etc/profile.d/nix.sh"; do
    if [ -r "$p" ]; then
      # shellcheck disable=SC1090
      . "$p"
      command -v nix >/dev/null 2>&1 && return 0
    fi
  done
  return 1
}

resolve_macos_podman_pkg_url() {
  local arch pkg_arch pkg_url=""
  arch=$(uname -m)
  case "$arch" in
    arm64|aarch64) pkg_arch="arm64" ;;
    x86_64|amd64) pkg_arch="amd64" ;;
    *) pkg_arch="$arch" ;;
  esac
  pkg_url=$(curl -fsSL "https://api.github.com/repos/containers/podman/releases/latest" 2>/dev/null \
    | grep -Eo "https://[^\"]*podman-installer-macos-(universal|${pkg_arch})\\.pkg" | head -n 1 || true)
  if [ -z "$pkg_url" ]; then
    pkg_url=$(curl -fsSL "https://api.github.com/repos/containers/podman/releases?per_page=15" 2>/dev/null \
      | grep -Eo "https://[^\"]*podman-installer-macos-(universal|${pkg_arch})\\.pkg" | head -n 1 || true)
  fi
  printf '%s' "$pkg_url"
}

install_container_engine() {
  local has_admin="$1"
  if [ "$HOST_OS" = "macos" ]; then
    echo "Neither Podman nor Docker is running on this Mac."
    if command -v brew >/dev/null 2>&1 && ask_yn "Install Podman via Homebrew and start a Podman machine?" y; then
      run_subtask "Installing Podman via Homebrew" \
        env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_INSTALL_CLEANUP=1 \
        brew install podman
      eval "$(brew shellenv)" 2>/dev/null || true
      if ensure_macos_podman_machine; then
        CTR="podman"
        return 0
      fi
    fi
    local pkg_url tmp_dir tmp_pkg tmp_expand podman_root
    if [ "$has_admin" = "1" ] && ask_yn "Download and install the official Podman macOS .pkg installer?" y; then
      pkg_url=$(resolve_macos_podman_pkg_url)
      if [ -z "$pkg_url" ]; then
        echo "Could not resolve Podman macOS .pkg release URL. Install from https://podman.io/docs/installation" >&2
        return 1
      fi
      tmp_dir=$(mktemp -d /tmp/podman-installer.XXXXXX)
      tmp_pkg="$tmp_dir/podman-installer.pkg"
      run_subtask "Downloading Podman macOS installer" curl -fL -# "$pkg_url" -o "$tmp_pkg"
      sudo -v
      run_subtask "Installing Podman macOS package" sudo installer -pkg "$tmp_pkg" -target /
      find "$tmp_dir" -depth -delete 2>/dev/null || true
      export PATH="/opt/podman/bin:/usr/local/bin:$PATH"
      if ensure_macos_podman_machine; then
        CTR="podman"
        return 0
      fi
    elif [ "$has_admin" = "0" ] && ask_yn "Download and extract Podman into ~/.local/podman (no admin required) and start a Podman machine?" y; then
      pkg_url=$(resolve_macos_podman_pkg_url)
      if [ -z "$pkg_url" ]; then
        echo "Could not resolve Podman macOS .pkg release URL. Install from https://podman.io/docs/installation" >&2
        return 1
      fi
      tmp_expand=$(mktemp -d /tmp/podman-expand.XXXXXX)
      tmp_pkg="$tmp_expand/podman-installer.pkg"
      run_subtask "Downloading Podman macOS installer" curl -fL -# "$pkg_url" -o "$tmp_pkg"
      run_subtask "Extracting Podman into ~/.local/podman" pkgutil --expand-full "$tmp_pkg" "$tmp_expand/expanded"
      find "$tmp_pkg" -maxdepth 0 -delete 2>/dev/null || true
      podman_root=$(find "$tmp_expand/expanded" -type d -path "*/opt/podman" | head -n 1 || true)
      if [ -z "$podman_root" ] || [ ! -x "$podman_root/bin/podman" ]; then
        find "$tmp_expand" -depth -delete 2>/dev/null || true
        echo "Could not locate podman binary inside macOS .pkg payload." >&2
        return 1
      fi
      mkdir -p "$HOME/.local/podman" "$HOME/.config/containers"
      cp -R "$podman_root/." "$HOME/.local/podman/"
      find "$tmp_expand" -depth -delete 2>/dev/null || true
      if [ ! -f "$HOME/.config/containers/containers.conf" ] || ! grep -q "helper_binaries_dir" "$HOME/.config/containers/containers.conf" 2>/dev/null; then
        cat >>"$HOME/.config/containers/containers.conf" <<EOF

[engine]
helper_binaries_dir = ["$HOME/.local/podman/bin", "$HOME/.local/podman/libexec/podman"]
EOF
      fi
      export PATH="$HOME/.local/podman/bin:$PATH"
      if ensure_macos_podman_machine; then
        CTR="podman"
        return 0
      fi
    fi
    echo "Install Podman (https://podman.io/docs/installation) or run with --native-nix. Guide: ${MANUAL_GUIDE_URL}" >&2
    return 1
  fi
  local id="unknown" like="" pretty="Linux"
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    id="${ID:-unknown}"; like="${ID_LIKE:-}"; pretty="${PRETTY_NAME:-$id}"
  fi
  [ "$id" = "nixos" ] && { echo "On NixOS, enable virtualisation.podman.enable = true; or re-run with --native-nix." >&2; return 1; }
  [ "$has_admin" != "1" ] && { echo "Installing Podman/Docker requires sudo. See ${MANUAL_GUIDE_URL}." >&2; return 1; }
  echo "Neither Podman nor Docker was detected (${pretty})."
  echo "  [1] Install Podman (recommended)"
  echo "  [2] Install Docker"
  echo "  [3] Cancel"
  local c="1"
  if [ "$YES" = 0 ]; then
    printf 'Select [1-3] (default: 1): '
    read_line c
    [ -z "$c" ] && c="1"
  fi
  [ "$c" = "3" ] && return 1
  local want="podman"; [ "$c" = "2" ] && want="docker"
  # Prompt for sudo password cleanly before running quiet subtasks.
  sudo -v
  case " $id $like " in
    *" debian "*|*" ubuntu "*|*" linuxmint "*|*" pop "*)
      run_subtask "Updating apt package index" sudo apt-get update
      if [ "$want" = "podman" ]; then
        run_subtask "Installing Podman" sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y podman uidmap slirp4netns
      else
        run_subtask "Installing Docker" sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io
        run_subtask "Starting Docker service" sudo systemctl enable --now docker
      fi ;;
    *" fedora "*|*" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*)
      run_subtask "Installing ${want}" sudo dnf install -y "$want"
      [ "$want" = "docker" ] && run_subtask "Starting Docker service" sudo systemctl enable --now docker ;;
    *" arch "*|*" manjaro "*|*" endeavouros "*)
      if [ "$want" = "podman" ]; then
        run_subtask "Installing Podman" sudo pacman -Sy --noconfirm podman fuse-overlayfs slirp4netns
      else
        run_subtask "Installing Docker" sudo pacman -Sy --noconfirm docker
        run_subtask "Starting Docker service" sudo systemctl enable --now docker
      fi ;;
    *" suse "*|*" opensuse "*|*" sles "*)
      run_subtask "Installing ${want}" sudo zypper --non-interactive install "$want"
      [ "$want" = "docker" ] && run_subtask "Starting Docker service" sudo systemctl enable --now docker ;;
    *" alpine "*)
      run_subtask "Installing ${want}" sudo apk add "$want"
      [ "$want" = "docker" ] && { run_subtask "Starting Docker service" sudo rc-service docker start || true; } ;;
    *" void "*)
      run_subtask "Installing ${want}" sudo xbps-install -Sy "$want" ;;
    *)
      echo "Unrecognized distro '${pretty}'. Install Podman or Docker manually, then re-run." >&2; return 1 ;;
  esac
  detect_container_engine
}

cat <<EOF

==============================================================================
  Civ3Renderer - Installer Bootstrap (${HOST_OS})
==============================================================================

What this script will do:
  1. Ensure Podman (preferred) or Docker is running (or use native Nix).
  2. Start a 'nixos/nix' build container (stopped on exit) with SSH agent
     forwarding and a host bridge (/host-rpc) so the Rust TUI can locate
     your game folder and install artifacts onto this host dynamically.
  3. Launch the shared Rust installer TUI (compiling it on first run).

Prefer manual commands?  ${MANUAL_GUIDE_URL}
Rust TUI source code:    ${TUI_SOURCE_URL}

EOF

detect_existing_installer_container() {
  local c
  for c in podman docker; do
    command -v "$c" >/dev/null 2>&1 || continue
    "$c" info >/dev/null 2>&1 || continue
    if "$c" inspect "$CONTAINER_NAME" >/dev/null 2>&1 || "$c" volume inspect "$WORK_VOLUME" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

HAS_ADMIN=1
HAS_HOST_NIX=0
HAS_EXISTING_CTR=0
detect_host_nix && HAS_HOST_NIX=1 || true
detect_existing_installer_container && HAS_EXISTING_CTR=1 || true

if [ "$YES" = 0 ] && [ "$HAS_TTY" = 1 ]; then
  if [ "$NATIVE_NIX" = 0 ] && [ "$HAS_HOST_NIX" = 1 ]; then
    nix_ver=$(nix --version 2>/dev/null || echo "nix")
    nix_def="y"
    nix_prompt="Existing Nix installation detected (${nix_ver}). Use your existing host Nix instead of a container?"
    if [ "$HAS_EXISTING_CTR" = 1 ]; then
      nix_def="n"
      nix_prompt="Existing Nix (${nix_ver}) and build container '${CONTAINER_NAME}' detected. Use host Nix instead of the existing container?"
    fi
    if ask_yn "$nix_prompt" "$nix_def"; then
      NATIVE_NIX=1
    fi
  fi
  ask_yn "1. Do you have administrator (sudo) privileges on this machine?" y && HAS_ADMIN=1 || HAS_ADMIN=0
  if [ "$NATIVE_NIX" = 0 ] && [ "$HAS_ADMIN" = 1 ]; then
    echo ""
    echo "2. Choose rootless container (recommended) or native host Nix:"
    echo "  [1] Rootless container  (Podman/Docker 'nixos/nix'; easiest cleanup)"
    echo "  [2] Native host Nix     (installs Nix directly on this host)"
    printf 'Select [1/2] (default: 1): '
    m=""
    read_line m
    [ "${m:-1}" = "2" ] && NATIVE_NIX=1
  fi
fi

# Native Nix shortcut (no container)
if [ "$NATIVE_NIX" = 1 ]; then
  TOTAL_CPUS=$(detect_cpus)
  [ -z "$JOBS" ] && JOBS="$TOTAL_CPUS"
  [ "$DRY_RUN" = 1 ] && { echo "[dry-run] Would run native Nix TUI (${TUI_FLAKE}/${TUI_BRANCH}) with --jobs ${JOBS}."; exit 0; }
  if ! command -v nix >/dev/null 2>&1; then
    for p in /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh "$HOME/.nix-profile/etc/profile.d/nix.sh"; do
      # shellcheck disable=SC1090
      [ -r "$p" ] && . "$p"
    done
  fi
  if ! command -v nix >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf -L https://install.determinate.systems/nix | sh -s -- install
    # shellcheck disable=SC1091
    [ -r /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh ] && . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
  fi
  exec nix --extra-experimental-features 'nix-command flakes' --max-jobs "$JOBS" --cores "$JOBS" \
    run "${TUI_FLAKE}/${TUI_BRANCH}" -- \
    --host-os "$HOST_OS" --backend native --has-admin "$HAS_ADMIN" --branch "$CIV3R_BRANCH" \
    --jobs "$JOBS" --repo-dir "${HOME}/Civ3Renderer" --state-dir "${HOME}/.config/civ3r-installer" \
    --log-file "${HOME}/.cache/civ3r-installer.log" ${EXTRA_TUI_ARGS[@]+"${EXTRA_TUI_ARGS[@]}"}
fi

CTR=""
if [ "$DRY_RUN" = 0 ]; then
  detect_container_engine || { { [ "$HAS_TTY" = 1 ] || [ "$YES" = 1 ]; } && install_container_engine "$HAS_ADMIN"; } || {
    echo "Podman or Docker is required. See ${MANUAL_GUIDE_URL}." >&2; exit 1
  }
else
  CTR="${FORCE_ENGINE:-podman}"
fi
printf '  [OK] Container runtime ready (%s)\n' "$CTR"

# Forward SSH agent socket into the container when supported by the runtime.
# Note: on macOS, Podman runs inside a Linux VM whose virtiofs mounts do not
# expose /var/run/com.apple.launchd.* Unix sockets, so bind-mounting macOS
# SSH_AUTH_SOCK into Podman fails with statfs ENOENT.
SSH_MOUNT_ARGS=()
SSH_ENV_ARGS=()
if [ "$HOST_OS" = "linux" ] && [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "${SSH_AUTH_SOCK}" ]; then
  SSH_MOUNT_ARGS=(-v "${SSH_AUTH_SOCK}:/run/ssh-agent.sock")
  SSH_ENV_ARGS=(-e "SSH_AUTH_SOCK=/run/ssh-agent.sock")
elif [ "$HOST_OS" = "macos" ] && [ "$CTR" = "docker" ]; then
  SSH_MOUNT_ARGS=(-v "/run/host-services/ssh-auth.sock:/run/ssh-agent.sock")
  SSH_ENV_ARGS=(-e "SSH_AUTH_SOCK=/run/ssh-agent.sock")
fi

# Per-run private host RPC directory and persistent host logs directory under $HOME/.cache
RPC_DIR="${HOME}/.cache/civ3r-rpc-$$"
HOST_LOG_DIR="${HOME}/.cache/civ3r-logs"
HOST_LOG_FILE="${HOST_LOG_DIR}/civ3r-installer.log"
HOST_BOOTSTRAP_TUI_LOG="${HOST_LOG_DIR}/civ3r-bootstrap-tui.log"
RPC_MOUNT_OPT=""
if [ "$HOST_OS" = "linux" ] && command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled; then
  RPC_MOUNT_OPT=":z"
fi
RPC_PID=""
PREFETCH_PID=""

cleanup() {
  local rc=$?
  [ -n "$RPC_PID" ] && kill "$RPC_PID" 2>/dev/null || true
  [ -n "$PREFETCH_PID" ] && kill "$PREFETCH_PID" 2>/dev/null || true
  if [ -n "${RPC_DIR:-}" ] && [ -f "$RPC_DIR/post-exit.sh" ]; then
    bash "$RPC_DIR/post-exit.sh" || true
  fi
  if [ -d "$RPC_DIR" ]; then
    find "$RPC_DIR" -depth -delete 2>/dev/null || true
  fi
  return "$rc"
}
trap cleanup EXIT

if [ "$DRY_RUN" = 0 ]; then
  mkdir -p "$RPC_DIR" "$HOST_LOG_DIR"
  "$CTR" volume inspect "$WORK_VOLUME" >/dev/null 2>&1 || "$CTR" volume create "$WORK_VOLUME" >/dev/null 2>&1
  "$CTR" volume inspect "$NIX_VOLUME" >/dev/null 2>&1 || "$CTR" volume create "$NIX_VOLUME" >/dev/null 2>&1
  if ! "$CTR" image exists "$IMAGE" 2>/dev/null && ! "$CTR" image inspect "$IMAGE" >/dev/null 2>&1; then
    run_subtask "Downloading nixos/nix build image" "$CTR" pull "$IMAGE"
  fi
  # Recreate thin container wrapper on persistent volumes so /host-rpc, /host-logs, and SSH mounts are always fresh.
  "$CTR" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  run_subtask "Starting Nix build container" \
    "$CTR" run -d --name "$CONTAINER_NAME" \
    -v "${WORK_VOLUME}:/work" \
    -v "${NIX_VOLUME}:/nix" \
    -v "${RPC_DIR}:/host-rpc${RPC_MOUNT_OPT}" \
    -v "${HOST_LOG_DIR}:/host-logs${RPC_MOUNT_OPT}" \
    ${SSH_MOUNT_ARGS[@]+"${SSH_MOUNT_ARGS[@]}"} \
    "$IMAGE" sleep infinity

  if [ "$YES" = 0 ] && [ "$HAS_TTY" = 1 ] && [ -z "$JOBS" ]; then
    prefetch_app=$([ "$HOST_OS" = "macos" ] && echo "build-macos-dlls" || echo "build-linux")
    (
      "$CTR" exec -e HOME=/work/home "$CONTAINER_NAME" sh -c "
        mkdir -p /etc/nix /work/home
        grep -q experimental-features /etc/nix/nix.conf 2>/dev/null || printf 'experimental-features = nix-command flakes\nsandbox = false\n' >> /etc/nix/nix.conf
        sys=\$(nix --extra-experimental-features 'nix-command flakes' eval --impure --raw --expr builtins.currentSystem 2>/dev/null || true)
        [ -n \"\$sys\" ] || exit 0
        prog=\$(nix --extra-experimental-features 'nix-command flakes' --option sandbox false eval --raw '${CIV3R_FLAKE}/${CIV3R_BRANCH}#apps.'\"\$sys\"'.${prefetch_app}.program' 2>/dev/null || true)
        [ -n \"\$prog\" ] && printf '%s\n' \"\$prog\" > /work/.prefetched-build-prog || true
      " >/dev/null 2>&1 || true
    ) &
    PREFETCH_PID=$!
  fi
fi

if [ -z "$JOBS" ]; then
  TOTAL_CPUS=$(detect_cpus)
  DEF_JOBS=$(( TOTAL_CPUS > 2 ? TOTAL_CPUS - 2 : TOTAL_CPUS ))
  if [ "$YES" = 0 ] && [ "$HAS_TTY" = 1 ]; then
    echo ""
    printf 'How many CPU cores/jobs should compilation use? [1-%s] (default: %s): ' "$TOTAL_CPUS" "$DEF_JOBS"
    jp=""
    read_line jp
    JOBS="${jp:-$DEF_JOBS}"
  else
    JOBS="$TOTAL_CPUS"
  fi
fi
if [ -n "$PREFETCH_PID" ]; then
  if kill -0 "$PREFETCH_PID" 2>/dev/null; then
    run_subtask "Finishing background Nix metadata prefetch" bash -c "while kill -0 $PREFETCH_PID 2>/dev/null; do sleep 0.15; done"
  fi
  wait "$PREFETCH_PID" 2>/dev/null || true
  PREFETCH_PID=""
fi

if [ "$DRY_RUN" = 1 ]; then
  echo "[dry-run] Would start '${CONTAINER_NAME}' (${CTR}, jobs=${JOBS}, rpc=${RPC_DIR}) and hand off to civ3r-installer-tui."
  exit 0
fi

# ---------------------------------------------------------------------------
# Host command bridge:
# This explicitly allows the in-container Rust TUI to execute commands
# dynamically on the host (for example: searching for Civilization III
# installations, copying compiled bundles out, or installing a Linux .deb).
# If in doubt, inspect the Rust TUI source code before running:
#   https://github.com/sirati/Civ3Renderer-installer-tui/blob/main/src/main.rs
# ---------------------------------------------------------------------------
(
  while true; do
    for ready in "$RPC_DIR"/req-*.ready; do
      [ -e "$ready" ] || continue
      id=$(cat "$ready")
      rm -f "$ready"
      script_file="$RPC_DIR/req-${id}.sh"
      out_file="$RPC_DIR/res-${id}.out"
      rc_file="$RPC_DIR/res-${id}.rc"
      done_file="$RPC_DIR/res-${id}.done"
      set +e
      bash "$script_file" >"$out_file" 2>&1
      rc=$?
      set -e
      printf '%s\n' "$rc" >"$rc_file"
      printf '1\n' >"$done_file"
    done
    sleep 0.05
  done
) &
RPC_PID=$!

# Keep only v1 stable CLI flags here so an older cached TUI binary on disk can
# always start up and self-update; pass newer metadata via CIV3R_* env vars.
tui_args=(
  --host-os "$HOST_OS"
  --backend "$CTR"
  --container-name "$CONTAINER_NAME"
  --has-admin "$HAS_ADMIN"
  --branch "$CIV3R_BRANCH"
  --tui-branch "$TUI_BRANCH"
  --jobs "$JOBS"
  --repo-dir /work/Civ3Renderer
  --state-dir /work/state
  --tui-bin /work/bin/civ3r-installer-tui
  --host-rpc-dir /host-rpc
  --log-file /host-logs/civ3r-installer.log
  --no-sandbox
)
[ "$YES" = 1 ] && tui_args+=(--yes)
[ "$NO_TUI" = 1 ] && tui_args+=(--no-tui)
saved_prog=$("$CTR" exec "$CONTAINER_NAME" sh -c 'cat /work/.prefetched-build-prog 2>/dev/null || true' || true)
[ -n "$saved_prog" ] && tui_args+=(--saved-build-prog "$saved_prog")

tui_env_args=(
  -e HOME=/work/home
  -e CARGO_HOME=/work/cargo
  -e RUSTUP_HOME=/work/rustup
  -e CARGO_BUILD_JOBS="$JOBS"
  -e CIV3R_WORK_VOLUME="$WORK_VOLUME"
  -e CIV3R_NIX_VOLUME="$NIX_VOLUME"
  -e CIV3R_PODMAN_WAS_RUNNING="$PODMAN_WAS_RUNNING"
  -e CIV3R_HOST_LOG_FILE="$HOST_LOG_FILE"
  -e CIV3R_HOST_BOOTSTRAP_LOG="$HOST_BOOTSTRAP_TUI_LOG"
)

tty_flags=(-i)
[ "$HAS_TTY" = 1 ] && [ -t 1 ] && tty_flags=(-it)

run_in_container() {
  if [ ! -t 0 ] && [ "$HAS_TTY" = 1 ]; then
    "$CTR" exec "${tty_flags[@]}" "$@" </dev/tty
  else
    "$CTR" exec "${tty_flags[@]}" "$@"
  fi
}

run_bootstrap_tui() {
  run_subtask "Fetching container TUI bootstrapper" curl -fsSL -# "$TUI_RAW_URL" -o "$RPC_DIR/bootstrap-in-container.sh"
  "$CTR" cp "$RPC_DIR/bootstrap-in-container.sh" "${CONTAINER_NAME}:/work/bootstrap-in-container.sh" >/dev/null 2>&1
  "$CTR" exec "$CONTAINER_NAME" chmod 0755 /work/bootstrap-in-container.sh >/dev/null 2>&1
  run_in_container \
    "${tui_env_args[@]}" \
    -e CIV3R_JOBS="$JOBS" -e CIV3R_NO_TUI="$NO_TUI" \
    -e CIV3R_TUI_FLAKE="$TUI_FLAKE" -e CIV3R_TUI_BRANCH="$TUI_BRANCH" \
    ${SSH_ENV_ARGS[@]+"${SSH_ENV_ARGS[@]}"} "$CONTAINER_NAME" \
    bash /work/bootstrap-in-container.sh "${tui_args[@]}" ${EXTRA_TUI_ARGS[@]+"${EXTRA_TUI_ARGS[@]}"}
}

# Fast-path: run existing Rust TUI immediately if already compiled in /work/bin.
# If an older binary rejects flags (exit 2), rebuild via bootstrap-in-container.sh.
if "$CTR" exec "$CONTAINER_NAME" test -x /work/bin/civ3r-installer-tui 2>/dev/null; then
  set +e
  run_in_container \
    "${tui_env_args[@]}" \
    ${SSH_ENV_ARGS[@]+"${SSH_ENV_ARGS[@]}"} "$CONTAINER_NAME" \
    /work/bin/civ3r-installer-tui "${tui_args[@]}" ${EXTRA_TUI_ARGS[@]+"${EXTRA_TUI_ARGS[@]}"}
  tui_rc=$?
  set -e
  if [ "$tui_rc" -eq 2 ]; then
    printf '  [..] Cached installer TUI is outdated; rebuilding...\n'
    run_bootstrap_tui
  elif [ "$tui_rc" -ne 0 ]; then
    exit "$tui_rc"
  fi
else
  run_bootstrap_tui
fi
