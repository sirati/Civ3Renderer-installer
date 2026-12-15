#!/usr/bin/env bash
# Host bootstrapper for Civ3Renderer on Linux and macOS.
#
# Checks for Podman (preferred) or Docker, offers distro-aware installation if
# missing, starts or reuses the persistent nixos/nix build container with SSH
# agent forwarding, launches any existing Rust TUI immediately (or runs the
# shared in-container bash bootstrap TUI on first run), and applies host-side
# actions emitted by the TUI.
set -euo pipefail

MANUAL_GUIDE_URL="https://github.com/sirati/Civ3Renderer/blob/master/docs/nix-setup.md"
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
[ "$(uname -s)" = "Darwin" ] && HOST_OS="macos"

OUT_DIR="${PWD}/dist"
JOBS=""
FORCE_ENGINE=""
NATIVE_NIX=0
YES=0
NO_TUI=0
DRY_RUN=0
EXTRA_TUI_ARGS=()

usage() {
  cat <<'EOF'
Usage: install.sh [options] [-- <extra civ3r-installer-tui args>]

Guided Civ3Renderer bootstrapper for Linux and macOS.
Prefers Podman, falls back to Docker, forwards your SSH agent into the build
container, and hands off to the shared Rust installer TUI.

Options:
  --engine podman|docker   Force container runtime (default: podman preferred)
  --native-nix             Use native host Nix instead of a container
  --jobs N                 Restrict Nix, Cargo, and the TUI build to N cores
  --out DIR                Host directory for local build artifacts (default: ./dist)
  --branch NAME            Civ3Renderer branch to build (default: master)
  --yes                    Non-interactive defaults
  --no-tui                 Plain scrolling output inside the TUI
  --dry-run                Preview steps without modifying system or building
  -h, --help               Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --engine) FORCE_ENGINE="${2:?--engine requires podman or docker}"; shift ;;
    --engine=*) FORCE_ENGINE="${1#--engine=}" ;;
    --native-nix) NATIVE_NIX=1 ;;
    --jobs) JOBS="${2:?--jobs requires an integer}"; shift ;;
    --jobs=*) JOBS="${1#--jobs=}" ;;
    --out) OUT_DIR="${2:?--out requires a directory}"; shift ;;
    --out=*) OUT_DIR="${1#--out=}" ;;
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
  else echo 4
  fi
}

ask_yn() {
  local prompt="$1" def="${2:-y}" ans=""
  local hint="[Y/n]"
  [ "$def" = "n" ] && hint="[y/N]"
  printf '%s %s ' "$prompt" "$hint"
  read -r ans || ans=""
  ans=$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]')
  if [ -z "$ans" ]; then [ "$def" = "y" ]; return; fi
  [ "$ans" = "y" ] || [ "$ans" = "yes" ]
}

detect_linux_distro() {
  DISTRO_ID="unknown"
  DISTRO_LIKE=""
  DISTRO_PRETTY="Linux"
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO_ID="${ID:-unknown}"
    DISTRO_LIKE="${ID_LIKE:-}"
    DISTRO_PRETTY="${PRETTY_NAME:-$DISTRO_ID}"
  fi
}

detect_container_engine() {
  CTR=""
  if [ -n "$FORCE_ENGINE" ]; then
    if command -v "$FORCE_ENGINE" >/dev/null 2>&1 && "$FORCE_ENGINE" info >/dev/null 2>&1; then
      CTR="$FORCE_ENGINE"
      return 0
    fi
    return 1
  fi
  # Prefer Podman over Docker.
  if command -v podman >/dev/null 2>&1; then
    if podman info >/dev/null 2>&1; then
      CTR="podman"
      return 0
    elif [ "$HOST_OS" = "macos" ]; then
      echo "==> Podman is installed; starting Podman machine..."
      podman machine start >/dev/null 2>&1 || true
      if podman info >/dev/null 2>&1; then
        CTR="podman"
        return 0
      fi
    fi
  fi
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    CTR="docker"
    return 0
  fi
  return 1
}

install_container_engine() {
  local has_admin="$1"
  if [ "$HOST_OS" = "macos" ]; then
    echo ""
    echo "Neither Podman nor Docker is running on this Mac."
    if command -v brew >/dev/null 2>&1; then
      if ask_yn "Install Podman via Homebrew and initialize a Podman machine?" y; then
        brew install podman
        podman machine init
        podman machine start
        CTR="podman"
        return 0
      fi
    else
      echo "Install Podman Desktop (https://podman-desktop.io/) or Homebrew + 'brew install podman',"
      echo "or use native macOS Nix (see ${MANUAL_GUIDE_URL})."
    fi
    return 1
  fi

  detect_linux_distro
  echo ""
  echo "Neither Podman nor Docker is currently available (detected: ${DISTRO_PRETTY})."
  if [ "$DISTRO_ID" = "nixos" ]; then
    echo "On NixOS, add 'virtualisation.podman.enable = true;' to /etc/nixos/configuration.nix,"
    echo "or re-run this script with --native-nix to build directly with host Nix."
    return 1
  fi
  if [ "$has_admin" != "1" ]; then
    echo "Installing Podman or Docker requires administrator (sudo) privileges."
    echo "For rootless builds without containers, see nix-portable in ${MANUAL_GUIDE_URL}."
    return 1
  fi

  local choice="1"
  echo "Install a container runtime?"
  echo "  [1] Podman (recommended, rootless containers)"
  echo "  [2] Docker"
  echo "  [3] Cancel"
  printf 'Select [1-3] (default: 1): '
  read -r choice || choice="1"
  [ -z "$choice" ] && choice="1"
  [ "$choice" = "3" ] && return 1

  local want="podman"
  [ "$choice" = "2" ] && want="docker"

  local family="$DISTRO_ID $DISTRO_LIKE"
  case " $family " in
    *" debian "*|*" ubuntu "*|*" linuxmint "*|*" pop "*)
      sudo apt-get update
      if [ "$want" = "podman" ]; then
        sudo apt-get install -y podman uidmap slirp4netns
      else
        sudo apt-get install -y docker.io
        sudo systemctl enable --now docker
      fi
      ;;
    *" fedora "*|*" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*)
      if [ "$want" = "podman" ]; then
        sudo dnf install -y podman
      else
        sudo dnf install -y docker
        sudo systemctl enable --now docker
      fi
      ;;
    *" arch "*|*" manjaro "*|*" endeavouros "*)
      if [ "$want" = "podman" ]; then
        sudo pacman -Sy --noconfirm podman fuse-overlayfs slirp4netns
      else
        sudo pacman -Sy --noconfirm docker
        sudo systemctl enable --now docker
      fi
      ;;
    *" suse "*|*" opensuse "*|*" sles "*)
      if [ "$want" = "podman" ]; then
        sudo zypper --non-interactive install podman
      else
        sudo zypper --non-interactive install docker
        sudo systemctl enable --now docker
      fi
      ;;
    *" alpine "*)
      if [ "$want" = "podman" ]; then
        sudo apk add podman
      else
        sudo apk add docker
        sudo rc-service docker start || true
      fi
      ;;
    *" void "*)
      sudo xbps-install -Sy "$want"
      ;;
    *)
      echo "Unrecognized Linux distribution '${DISTRO_PRETTY}'." >&2
      echo "Install Podman (https://podman.io/docs/installation) or Docker manually, then re-run." >&2
      return 1
      ;;
  esac

  detect_container_engine
}

# ---------------------------------------------------------------------------
# 1. Upfront disclosure, admin question, engine check, and CPU cores prompt
# ---------------------------------------------------------------------------

cat <<EOF

==============================================================================
  Civ3Renderer - Guided Installer (${HOST_OS})
==============================================================================

What this script will do:
  1. Ask whether you have administrator privileges and prefer a rootless
     container (Podman preferred, or Docker) or native Nix.
  2. Check for Podman/Docker (offering distro-aware installation if missing)
     and start a persistent 'nixos/nix' build container with your SSH agent
     forwarded so both local and remote SSH installs work seamlessly.
  3. Launch the shared Rust installer TUI immediately if already compiled in
     the container (it remembers your last settings and self-updates), or run
     the in-container bash bootstrap TUI to compile it on the first run.
  4. Copy local artifacts out (installing a Linux .deb if chosen) and keep or
     delete the container/volumes according to your choice inside the TUI.

Prefer to run the commands manually?
  ${MANUAL_GUIDE_URL}

EOF

HAS_ADMIN=1
if [ "$YES" = 0 ] && [ -t 0 ]; then
  if ask_yn "1. Do you have administrator (sudo) privileges on this machine?" y; then
    HAS_ADMIN=1
  else
    HAS_ADMIN=0
  fi

  if [ "$NATIVE_NIX" = 0 ] && [ "$HAS_ADMIN" = 1 ]; then
    echo ""
    echo "2. Do you want a rootless container (recommended) or a native host Nix install?"
    if [ "$HOST_OS" = "macos" ]; then
      echo "  [1] Rootless container  (Podman/Docker 'nixos/nix'; easiest cleanup; builds Windows/Linux or deploys via SSH)"
      echo "  [2] Native host Nix     (required to compile native macOS Metal builds locally)"
      def_m="2"
    else
      echo "  [1] Rootless container  (Podman/Docker 'nixos/nix'; easiest cleanup)"
      echo "  [2] Native host Nix     (installs or uses Nix directly on this machine)"
      def_m="1"
    fi
    while true; do
      printf 'Select mode [1/2] (default: %s): ' "$def_m"
      read -r mpick || mpick=""
      [ -z "$mpick" ] && mpick="$def_m"
      case "$mpick" in
        1) NATIVE_NIX=0; break ;;
        2) NATIVE_NIX=1; break ;;
        *) echo "Enter 1 or 2." ;;
      esac
    done
  fi
fi

# Native Nix path
if [ "$NATIVE_NIX" = 1 ]; then
  if [ -z "$JOBS" ]; then
    TOTAL_CPUS=$(detect_cpus)
    DEF_JOBS=$(( TOTAL_CPUS > 2 ? TOTAL_CPUS - 2 : TOTAL_CPUS ))
    if [ "$YES" = 0 ] && [ -t 0 ]; then
      while true; do
        printf 'How many CPU cores/jobs should compilation use? [1-%s] (default: %s): ' "$TOTAL_CPUS" "$DEF_JOBS"
        read -r jp || jp=""
        [ -z "$jp" ] && jp="$DEF_JOBS"
        if [[ "$jp" =~ ^[0-9]+$ ]] && [ "$jp" -ge 1 ] && [ "$jp" -le "$TOTAL_CPUS" ]; then
          JOBS="$jp"; break
        fi
        echo "Enter an integer between 1 and ${TOTAL_CPUS}."
      done
    else
      JOBS="$TOTAL_CPUS"
    fi
  fi
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] Would run native Nix TUI: ${TUI_FLAKE}/${TUI_BRANCH} (--jobs ${JOBS})"
    exit 0
  fi
  if ! command -v nix >/dev/null 2>&1; then
    for prof in /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh "$HOME/.nix-profile/etc/profile.d/nix.sh"; do
      # shellcheck disable=SC1090
      [ -r "$prof" ] && . "$prof"
    done
  fi
  if ! command -v nix >/dev/null 2>&1; then
    echo "==> Installing Nix (Determinate Nix Installer)..."
    curl --proto '=https' --tlsv1.2 -sSf -L https://install.determinate.systems/nix | sh -s -- install
    # shellcheck disable=SC1091
    [ -r /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh ] && . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
  fi
  tui_args=(--host-os "$HOST_OS" --backend native --branch "$CIV3R_BRANCH" --jobs "$JOBS"
    --repo-dir "${HOME}/Civ3Renderer" --state-dir "${HOME}/.config/civ3r-installer"
    --log-file "${HOME}/.cache/civ3r-installer.log")
  [ "$YES" = 1 ] && tui_args+=(--yes)
  [ "$NO_TUI" = 1 ] && tui_args+=(--no-tui)
  exec nix --extra-experimental-features 'nix-command flakes' --max-jobs "$JOBS" --cores "$JOBS" \
    run "${TUI_FLAKE}/${TUI_BRANCH}" -- "${tui_args[@]}" "${EXTRA_TUI_ARGS[@]}"
fi

# Container path: check Podman (preferred) -> Docker -> offer install
CTR=""
if [ "$DRY_RUN" = 0 ]; then
  if ! detect_container_engine; then
    if [ "$YES" = 0 ] && [ -t 0 ]; then
      install_container_engine "$HAS_ADMIN" || {
        echo "Cannot continue without Podman or Docker. See ${MANUAL_GUIDE_URL}." >&2
        exit 1
      }
    else
      echo "Neither Podman nor Docker is available. See ${MANUAL_GUIDE_URL}." >&2
      exit 1
    fi
  fi
  echo "==> Using container runtime: ${CTR}"
else
  CTR="${FORCE_ENGINE:-podman}"
fi

# Determine SSH agent socket to forward into container
SSH_MOUNT_ARGS=()
SSH_ENV_ARGS=()
SSH_SOCK_LABEL="none"
if [ "$HOST_OS" = "linux" ] && [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "${SSH_AUTH_SOCK}" ]; then
  SSH_MOUNT_ARGS=(-v "${SSH_AUTH_SOCK}:/run/ssh-agent.sock")
  SSH_ENV_ARGS=(-e "SSH_AUTH_SOCK=/run/ssh-agent.sock")
  SSH_SOCK_LABEL="${SSH_AUTH_SOCK}"
elif [ "$HOST_OS" = "macos" ]; then
  if [ "$CTR" = "docker" ]; then
    SSH_MOUNT_ARGS=(-v "/run/host-services/ssh-auth.sock:/run/ssh-agent.sock")
    SSH_ENV_ARGS=(-e "SSH_AUTH_SOCK=/run/ssh-agent.sock")
    SSH_SOCK_LABEL="/run/host-services/ssh-auth.sock"
  elif [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "${SSH_AUTH_SOCK}" ]; then
    SSH_MOUNT_ARGS=(-v "${SSH_AUTH_SOCK}:/run/ssh-agent.sock")
    SSH_ENV_ARGS=(-e "SSH_AUTH_SOCK=/run/ssh-agent.sock")
    SSH_SOCK_LABEL="${SSH_AUTH_SOCK}"
  fi
fi

# Ensure container is running (recreating lightweight container if SSH agent mount changed,
# while preserving both persistent volumes: WORK_VOLUME and NIX_VOLUME).
PREFETCH_PID=""
if [ "$DRY_RUN" = 0 ]; then
  "$CTR" volume inspect "$WORK_VOLUME" >/dev/null 2>&1 || "$CTR" volume create "$WORK_VOLUME" >/dev/null
  "$CTR" volume inspect "$NIX_VOLUME" >/dev/null 2>&1 || "$CTR" volume create "$NIX_VOLUME" >/dev/null

  need_create=0
  if ! "$CTR" container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    need_create=1
  else
    prev_sock=$("$CTR" container inspect -f '{{index .Config.Labels "civ3r.ssh_sock"}}' "$CONTAINER_NAME" 2>/dev/null || echo "")
    if [ "$prev_sock" != "$SSH_SOCK_LABEL" ]; then
      echo "==> Refreshing container SSH agent mount (${SSH_SOCK_LABEL})..."
      "$CTR" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
      need_create=1
    fi
  fi

  if [ "$need_create" = 1 ]; then
    echo "==> Creating nixos/nix build container '${CONTAINER_NAME}'..."
    "$CTR" pull "$IMAGE"
    "$CTR" run -d --name "$CONTAINER_NAME" \
      --label "civ3r.ssh_sock=${SSH_SOCK_LABEL}" \
      -v "${WORK_VOLUME}:/work" \
      -v "${NIX_VOLUME}:/nix" \
      "${SSH_MOUNT_ARGS[@]}" \
      "$IMAGE" sleep infinity >/dev/null
  else
    state=$("$CTR" container inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || echo "false")
    if [ "$state" != "true" ]; then
      "$CTR" start "$CONTAINER_NAME" >/dev/null
    fi
  fi

  # Background Nix eval/prefetch while asking for CPU cores!
  if [ "$YES" = 0 ] && [ -t 0 ] && [ -z "$JOBS" ]; then
    echo "(Prefetching Civ3Renderer Nix evaluation in the background while you answer...)"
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

# Ask CPU cores/jobs (applies to both bootstrap TUI and Rust TUI!)
if [ -z "$JOBS" ]; then
  TOTAL_CPUS=$(detect_cpus)
  DEF_JOBS=$(( TOTAL_CPUS > 2 ? TOTAL_CPUS - 2 : TOTAL_CPUS ))
  if [ "$YES" = 0 ] && [ -t 0 ]; then
    echo ""
    while true; do
      printf 'How many CPU cores/jobs should compilation use? [1-%s] (default: %s): ' "$TOTAL_CPUS" "$DEF_JOBS"
      read -r jp || jp=""
      [ -z "$jp" ] && jp="$DEF_JOBS"
      if [[ "$jp" =~ ^[0-9]+$ ]] && [ "$jp" -ge 1 ] && [ "$jp" -le "$TOTAL_CPUS" ]; then
        JOBS="$jp"; break
      fi
      echo "Enter an integer between 1 and ${TOTAL_CPUS}."
    done
  else
    JOBS="$TOTAL_CPUS"
  fi
fi

if [ -n "$PREFETCH_PID" ]; then
  wait "$PREFETCH_PID" 2>/dev/null || true
fi

tui_args=(
  --host-os "$HOST_OS"
  --backend "$CTR"
  --branch "$CIV3R_BRANCH"
  --tui-branch "$TUI_BRANCH"
  --jobs "$JOBS"
  --repo-dir /work/Civ3Renderer
  --state-dir /work/state
  --tui-bin /work/bin/civ3r-installer-tui
  --action-file /work/.civ3r-actions
  --log-file /work/civ3r-installer.log
  --no-sandbox
)
[ "$YES" = 1 ] && tui_args+=(--yes)
[ "$NO_TUI" = 1 ] && tui_args+=(--no-tui)
[ "$DRY_RUN" = 1 ] && tui_args+=(--dry-run)

if [ "$DRY_RUN" = 1 ]; then
  echo "[dry-run] Would launch container '${CONTAINER_NAME}' (${CTR}, ssh_agent=${SSH_SOCK_LABEL}, jobs=${JOBS}) and run /work/bin/civ3r-installer-tui (or bootstrap-in-container.sh)."
  exit 0
fi

# Check if a prefetched eval result exists for local Linux builds
saved_prog=$("$CTR" exec "$CONTAINER_NAME" sh -c 'cat /work/.prefetched-build-prog 2>/dev/null || true' || true)
if [ -n "$saved_prog" ] && [ "$HOST_OS" = "linux" ]; then
  tui_args+=(--saved-build-prog "$saved_prog")
fi

tty_flags=(-i)
[ -t 0 ] && [ -t 1 ] && tty_flags=(-it)

# Fast-path: if Rust TUI already exists in container (even if outdated), launch it immediately!
if "$CTR" exec "$CONTAINER_NAME" test -x /work/bin/civ3r-installer-tui; then
  "$CTR" exec "${tty_flags[@]}" \
    -e HOME=/work/home -e CARGO_HOME=/work/cargo -e RUSTUP_HOME=/work/rustup -e CARGO_BUILD_JOBS="$JOBS" \
    "${SSH_ENV_ARGS[@]}" \
    "$CONTAINER_NAME" \
    /work/bin/civ3r-installer-tui "${tui_args[@]}" "${EXTRA_TUI_ARGS[@]}"
else
  # First run: run the shared bash bootstrap TUI inside the container!
  tmp_boot=$(mktemp)
  trap 'find "$tmp_boot" -maxdepth 0 -delete 2>/dev/null || true' EXIT
  curl -fsSL "$TUI_RAW_URL" -o "$tmp_boot"
  "$CTR" cp "$tmp_boot" "${CONTAINER_NAME}:/work/bootstrap-in-container.sh"
  "$CTR" exec "$CONTAINER_NAME" chmod 0755 /work/bootstrap-in-container.sh
  "$CTR" exec "${tty_flags[@]}" \
    -e HOME=/work/home -e CARGO_HOME=/work/cargo -e RUSTUP_HOME=/work/rustup \
    -e CIV3R_JOBS="$JOBS" -e CIV3R_NO_TUI="$NO_TUI" \
    -e CIV3R_TUI_FLAKE="$TUI_FLAKE" -e CIV3R_TUI_BRANCH="$TUI_BRANCH" \
    "${SSH_ENV_ARGS[@]}" \
    "$CONTAINER_NAME" \
    bash /work/bootstrap-in-container.sh "${tui_args[@]}" "${EXTRA_TUI_ARGS[@]}"
fi

# ---------------------------------------------------------------------------
# 2. Apply host-side actions emitted by civ3r-installer-tui
# ---------------------------------------------------------------------------

act_tmp=$(mktemp)
trap 'find "$act_tmp" -maxdepth 0 -delete 2>/dev/null || true' EXIT
INSTALL_LOCATION="local"
ARTIFACT_PATH=""
ARTIFACT_KIND=""
INSTALL_DEB="0"
DELETE_ENV="0"
ACTION_DRY_RUN="0"

if "$CTR" cp "${CONTAINER_NAME}:/work/.civ3r-actions" "$act_tmp" 2>/dev/null; then
  while IFS='=' read -r k v; do
    case "$k" in
      INSTALL_LOCATION) INSTALL_LOCATION="$v" ;;
      ARTIFACT_PATH) ARTIFACT_PATH="$v" ;;
      ARTIFACT_KIND) ARTIFACT_KIND="$v" ;;
      INSTALL_DEB) INSTALL_DEB="$v" ;;
      DELETE_ENV) DELETE_ENV="$v" ;;
      DRY_RUN) ACTION_DRY_RUN="$v" ;;
    esac
  done < "$act_tmp"
fi

if [ "$ACTION_DRY_RUN" != "1" ] && [ "$INSTALL_LOCATION" = "local" ] && [ -n "$ARTIFACT_PATH" ]; then
  mkdir -p "$OUT_DIR"
  if [ "$ARTIFACT_KIND" = "linux-deb" ]; then
    deb_name=$(basename "$ARTIFACT_PATH")
    "$CTR" cp "${CONTAINER_NAME}:${ARTIFACT_PATH}" "${OUT_DIR}/${deb_name}"
    echo "Copied Debian package to: ${OUT_DIR}/${deb_name}"
    if [ "$INSTALL_DEB" = "1" ] && [ "$HAS_ADMIN" = "1" ]; then
      echo "==> Installing ${OUT_DIR}/${deb_name}..."
      if command -v apt-get >/dev/null 2>&1; then
        sudo apt-get install -y "${OUT_DIR}/${deb_name}"
      elif command -v dpkg >/dev/null 2>&1; then
        sudo dpkg -i "${OUT_DIR}/${deb_name}"
      fi
    fi
  else
    sub=$(basename "$ARTIFACT_PATH")
    mkdir -p "${OUT_DIR}/${sub}"
    "$CTR" cp "${CONTAINER_NAME}:${ARTIFACT_PATH}/." "${OUT_DIR}/${sub}/"
    echo "Copied output bundle to: ${OUT_DIR}/${sub}"
  fi
fi

if [ "$DELETE_ENV" = "1" ]; then
  echo "==> Deleting build container '${CONTAINER_NAME}' and volumes '${WORK_VOLUME}', '${NIX_VOLUME}'..."
  "$CTR" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  "$CTR" volume rm "$WORK_VOLUME" "$NIX_VOLUME" >/dev/null 2>&1 || true
  echo "Build container and volumes deleted."
fi
