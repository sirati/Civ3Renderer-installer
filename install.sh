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

ensure_macos_podman_machine() {
  podman info >/dev/null 2>&1 && return 0
  if ! podman machine list --format '{{.Name}}' 2>/dev/null | grep -q .; then
    echo "==> Initializing Podman machine (this downloads the Linux VM image once)..."
    podman machine init || true
  fi
  echo "==> Starting Podman machine..."
  podman machine start || true
  podman info >/dev/null 2>&1
}

detect_container_engine() {
  CTR=""
  if [ -n "$FORCE_ENGINE" ]; then
    if command -v "$FORCE_ENGINE" >/dev/null 2>&1; then
      if [ "$FORCE_ENGINE" = "podman" ] && [ "$HOST_OS" = "macos" ]; then
        ensure_macos_podman_machine && { CTR="podman"; return 0; }
      elif "$FORCE_ENGINE" info >/dev/null 2>&1; then
        CTR="$FORCE_ENGINE"; return 0
      fi
    fi
    return 1
  fi
  if command -v podman >/dev/null 2>&1; then
    podman info >/dev/null 2>&1 && { CTR="podman"; return 0; }
    if [ "$HOST_OS" = "macos" ]; then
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
      echo "==> Downloading ${pkg_url}..."
      tmp_dir=$(mktemp -d /tmp/podman-installer.XXXXXX)
      tmp_pkg="$tmp_dir/podman-installer.pkg"
      curl -fL "$pkg_url" -o "$tmp_pkg"
      sudo installer -pkg "$tmp_pkg" -target /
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
      echo "==> Downloading ${pkg_url}..."
      tmp_expand=$(mktemp -d /tmp/podman-expand.XXXXXX)
      tmp_pkg="$tmp_expand/podman-installer.pkg"
      curl -fL "$pkg_url" -o "$tmp_pkg"
      pkgutil --expand-full "$tmp_pkg" "$tmp_expand/expanded"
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
  case " $id $like " in
    *" debian "*|*" ubuntu "*|*" linuxmint "*|*" pop "*)
      sudo apt-get update
      [ "$want" = "podman" ] && sudo apt-get install -y podman uidmap slirp4netns || { sudo apt-get install -y docker.io && sudo systemctl enable --now docker; } ;;
    *" fedora "*|*" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*)
      sudo dnf install -y "$want"; [ "$want" = "docker" ] && sudo systemctl enable --now docker ;;
    *" arch "*|*" manjaro "*|*" endeavouros "*)
      [ "$want" = "podman" ] && sudo pacman -Sy --noconfirm podman fuse-overlayfs slirp4netns || { sudo pacman -Sy --noconfirm docker && sudo systemctl enable --now docker; } ;;
    *" suse "*|*" opensuse "*|*" sles "*)
      sudo zypper --non-interactive install "$want"; [ "$want" = "docker" ] && sudo systemctl enable --now docker ;;
    *" alpine "*)
      sudo apk add "$want"; [ "$want" = "docker" ] && sudo rc-service docker start || true ;;
    *" void "*)
      sudo xbps-install -Sy "$want" ;;
    *)
      echo "Unrecognized distro '${pretty}'. Install Podman or Docker manually, then re-run." >&2; return 1 ;;
  esac
  detect_container_engine
}

cat <<EOF

==============================================================================
  Civ3Renderer - Minimal Installer Bootstrap (${HOST_OS})
==============================================================================

What this script will do:
  1. Ensure Podman (preferred) or Docker is running (or use native Nix).
  2. Start a persistent 'nixos/nix' container with SSH agent forwarding and a
     host command bridge (/host-rpc) so the in-container Rust TUI can detect
     your game folder and install artifacts onto this host dynamically.
  3. Launch the shared Rust installer TUI (compiling it on first run).

Prefer manual commands?  ${MANUAL_GUIDE_URL}
Rust TUI source code:    ${TUI_SOURCE_URL}

EOF

HAS_ADMIN=1
HAS_HOST_NIX=0
detect_host_nix && HAS_HOST_NIX=1 || true

if [ "$YES" = 0 ] && [ "$HAS_TTY" = 1 ]; then
  if [ "$NATIVE_NIX" = 0 ] && [ "$HAS_HOST_NIX" = 1 ]; then
    nix_ver=$(nix --version 2>/dev/null || echo "nix")
    if ask_yn "Existing Nix installation detected (${nix_ver}). Use your existing host Nix instead of a container?" y; then
      NATIVE_NIX=1
    fi
  fi
  ask_yn "1. Do you have administrator (sudo) privileges on this machine?" y && HAS_ADMIN=1 || HAS_ADMIN=0
  if [ "$NATIVE_NIX" = 0 ] && [ "$HAS_ADMIN" = 1 ]; then
    echo ""
    echo "2. Choose rootless container (recommended) or native host Nix:"
    echo "  [1] Rootless container  (Podman/Docker 'nixos/nix'; easiest cleanup)"
    echo "  [2] Native host Nix     (required for local native macOS Metal builds)"
    def_m=$([ "$HOST_OS" = "macos" ] && echo 2 || echo 1)
    printf 'Select [1/2] (default: %s): ' "$def_m"
    m=""
    read_line m
    [ "${m:-$def_m}" = "2" ] && NATIVE_NIX=1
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
echo "==> Using container runtime: ${CTR}"

# Forward SSH agent socket into the container when present
SSH_MOUNT_ARGS=()
SSH_ENV_ARGS=()
if [ "$HOST_OS" = "linux" ] && [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "${SSH_AUTH_SOCK}" ]; then
  SSH_MOUNT_ARGS=(-v "${SSH_AUTH_SOCK}:/run/ssh-agent.sock")
  SSH_ENV_ARGS=(-e "SSH_AUTH_SOCK=/run/ssh-agent.sock")
elif [ "$HOST_OS" = "macos" ]; then
  if [ "$CTR" = "docker" ]; then
    SSH_MOUNT_ARGS=(-v "/run/host-services/ssh-auth.sock:/run/ssh-agent.sock")
    SSH_ENV_ARGS=(-e "SSH_AUTH_SOCK=/run/ssh-agent.sock")
  elif [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "${SSH_AUTH_SOCK}" ]; then
    SSH_MOUNT_ARGS=(-v "${SSH_AUTH_SOCK}:/run/ssh-agent.sock")
    SSH_ENV_ARGS=(-e "SSH_AUTH_SOCK=/run/ssh-agent.sock")
  fi
fi

# Per-run private host RPC directory under $HOME/.cache (shared cleanly into macOS/Linux VMs)
RPC_DIR="${HOME}/.cache/civ3r-rpc-$$"
RPC_MOUNT_OPT=""
if [ "$HOST_OS" = "linux" ] && command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled; then
  RPC_MOUNT_OPT=":z"
fi
RPC_PID=""
PREFETCH_PID=""

cleanup() {
  [ -n "$RPC_PID" ] && kill "$RPC_PID" 2>/dev/null || true
  [ -n "$PREFETCH_PID" ] && kill "$PREFETCH_PID" 2>/dev/null || true
  if [ -d "$RPC_DIR" ]; then
    find "$RPC_DIR" -depth -delete 2>/dev/null || true
  fi
}
trap cleanup EXIT

if [ "$DRY_RUN" = 0 ]; then
  mkdir -p "$RPC_DIR"
  "$CTR" volume inspect "$WORK_VOLUME" >/dev/null 2>&1 || "$CTR" volume create "$WORK_VOLUME" >/dev/null
  "$CTR" volume inspect "$NIX_VOLUME" >/dev/null 2>&1 || "$CTR" volume create "$NIX_VOLUME" >/dev/null
  "$CTR" image exists "$IMAGE" 2>/dev/null || "$CTR" pull "$IMAGE"
  # Recreate thin container wrapper on persistent volumes so /host-rpc and SSH agent mounts are always fresh.
  "$CTR" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  "$CTR" run -d --name "$CONTAINER_NAME" \
    -v "${WORK_VOLUME}:/work" \
    -v "${NIX_VOLUME}:/nix" \
    -v "${RPC_DIR}:/host-rpc${RPC_MOUNT_OPT}" \
    ${SSH_MOUNT_ARGS[@]+"${SSH_MOUNT_ARGS[@]}"} \
    "$IMAGE" sleep infinity >/dev/null

  if [ "$YES" = 0 ] && [ "$HAS_TTY" = 1 ] && [ -z "$JOBS" ]; then
    echo "(Prefetching Civ3Renderer Nix evaluation in the background...)"
    (
      "$CTR" exec -e HOME=/work/home "$CONTAINER_NAME" sh -c "
        mkdir -p /etc/nix /work/home
        grep -q experimental-features /etc/nix/nix.conf 2>/dev/null || printf 'experimental-features = nix-command flakes\nsandbox = false\n' >> /etc/nix/nix.conf
        prog=\$(nix --extra-experimental-features 'nix-command flakes' --option sandbox false eval --raw '${CIV3R_FLAKE}/${CIV3R_BRANCH}#apps.x86_64-linux.build-linux.program' 2>/dev/null || true)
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
    printf 'How many CPU cores/jobs should compilation use? [1-%s] (default: %s): ' "$TOTAL_CPUS" "$DEF_JOBS"
    jp=""
    read_line jp
    JOBS="${jp:-$DEF_JOBS}"
  else
    JOBS="$TOTAL_CPUS"
  fi
fi
[ -n "$PREFETCH_PID" ] && { wait "$PREFETCH_PID" 2>/dev/null || true; PREFETCH_PID=""; }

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
  --log-file /work/civ3r-installer.log
  --no-sandbox
)
[ "$YES" = 1 ] && tui_args+=(--yes)
[ "$NO_TUI" = 1 ] && tui_args+=(--no-tui)
saved_prog=$("$CTR" exec "$CONTAINER_NAME" sh -c 'cat /work/.prefetched-build-prog 2>/dev/null || true' || true)
[ -n "$saved_prog" ] && [ "$HOST_OS" = "linux" ] && tui_args+=(--saved-build-prog "$saved_prog")

tty_flags=(-i)
[ "$HAS_TTY" = 1 ] && [ -t 1 ] && tty_flags=(-it)

run_in_container() {
  if [ ! -t 0 ] && [ "$HAS_TTY" = 1 ]; then
    "$CTR" exec "${tty_flags[@]}" "$@" </dev/tty
  else
    "$CTR" exec "${tty_flags[@]}" "$@"
  fi
}

# Fast-path: run existing Rust TUI immediately if already compiled in /work/bin!
if "$CTR" exec "$CONTAINER_NAME" test -x /work/bin/civ3r-installer-tui; then
  run_in_container \
    -e HOME=/work/home -e CARGO_HOME=/work/cargo -e RUSTUP_HOME=/work/rustup -e CARGO_BUILD_JOBS="$JOBS" \
    ${SSH_ENV_ARGS[@]+"${SSH_ENV_ARGS[@]}"} "$CONTAINER_NAME" \
    /work/bin/civ3r-installer-tui "${tui_args[@]}" ${EXTRA_TUI_ARGS[@]+"${EXTRA_TUI_ARGS[@]}"}
else
  curl -fsSL "$TUI_RAW_URL" -o "$RPC_DIR/bootstrap-in-container.sh"
  "$CTR" cp "$RPC_DIR/bootstrap-in-container.sh" "${CONTAINER_NAME}:/work/bootstrap-in-container.sh"
  "$CTR" exec "$CONTAINER_NAME" chmod 0755 /work/bootstrap-in-container.sh
  run_in_container \
    -e HOME=/work/home -e CARGO_HOME=/work/cargo -e RUSTUP_HOME=/work/rustup \
    -e CIV3R_JOBS="$JOBS" -e CIV3R_NO_TUI="$NO_TUI" \
    -e CIV3R_TUI_FLAKE="$TUI_FLAKE" -e CIV3R_TUI_BRANCH="$TUI_BRANCH" \
    ${SSH_ENV_ARGS[@]+"${SSH_ENV_ARGS[@]}"} "$CONTAINER_NAME" \
    bash /work/bootstrap-in-container.sh "${tui_args[@]}" ${EXTRA_TUI_ARGS[@]+"${EXTRA_TUI_ARGS[@]}"}
fi

if [ -f "$RPC_DIR/delete-env" ]; then
  echo "==> Deleting build container '${CONTAINER_NAME}' and volumes '${WORK_VOLUME}', '${NIX_VOLUME}'..."
  "$CTR" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  "$CTR" volume rm "$WORK_VOLUME" "$NIX_VOLUME" >/dev/null 2>&1 || true
  echo "Build container and volumes deleted."
fi
