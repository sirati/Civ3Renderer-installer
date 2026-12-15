# Civ3Renderer-installer

Host bootstrap scripts for [Civ3Renderer](https://github.com/sirati/Civ3Renderer). These scripts set up a `nixos/nix` build container (Podman preferred, Docker fallback, with distro-aware installation prompts and SSH agent forwarding) and hand off to the shared Rust TUI in [Civ3Renderer-installer-tui](https://github.com/sirati/Civ3Renderer-installer-tui).

## Quick start

- **Linux and macOS:**

  ```sh
  curl -fsSL "https://raw.githubusercontent.com/sirati/Civ3Renderer-installer/main/install.sh" -o /tmp/civ3r-install.sh
  bash /tmp/civ3r-install.sh
  ```

- **Windows (PowerShell):**

  ```powershell
  curl.exe -fL "https://raw.githubusercontent.com/sirati/Civ3Renderer-installer/main/install.ps1" -o "$env:TEMP\civ3r-install.ps1"
  powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\civ3r-install.ps1"
  ```

Both scripts explain what they will do upfront and link to the [manual Nix setup guide](https://github.com/sirati/Civ3Renderer/blob/master/docs/nix-setup.md) if you prefer running the steps yourself.

## How it works

1. Checks for Podman (preferred) or Docker and offers distro-appropriate installation (`apt`, `dnf`, `pacman`, `zypper`, `apk`, Homebrew, or `winget`) if neither is present.
2. Starts or reuses the persistent `nixos/nix` container (`civ3r-nix-builder`) with persistent volumes (`civ3r-nix-work`, `civ3r-nix-store`) and forwards your host SSH agent socket when available.
3. If `/work/bin/civ3r-installer-tui` already exists inside the container (even if outdated), launches it immediately so it can offer to repeat your last installation and compile a newer TUI version seamlessly.
4. Otherwise runs `bootstrap-in-container.sh` inside the container to show progress while compiling `Civ3Renderer-installer-tui`, then hands off to it.
5. Supports local installs (Windows bundle + optional Desktop/Start Menu shortcuts, Linux `.deb` or bundle, native macOS) and remote SSH installs (Windows, Linux, macOS) directly from inside the container.
