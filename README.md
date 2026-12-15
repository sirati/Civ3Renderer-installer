# Civ3Renderer-installer

Minimal host bootstrap scripts for [Civ3Renderer](https://github.com/sirati/Civ3Renderer). These scripts only set up Podman (preferred) or Docker, start a `nixos/nix` container on persistent volumes with SSH agent forwarding and a `/host-rpc` host command bridge, and hand off everything else (game folder discovery, compilation, installation, shortcuts, remote SSH deploys, updates) to [Civ3Renderer-installer-tui](https://github.com/sirati/Civ3Renderer-installer-tui).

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

Both scripts explain what they will do upfront, include an explicit comment at the `/host-rpc` bridge linking to the [Rust TUI source](https://github.com/sirati/Civ3Renderer-installer-tui/blob/main/src/main.rs), and link to the [manual Nix setup guide](https://github.com/sirati/Civ3Renderer/blob/master/docs/nix-setup.md) if you prefer running the steps yourself.

## Updating an existing installation

Run the same command again. If you kept the build container, the installer opens the existing Rust TUI immediately, compares your installed Civ3Renderer commit against upstream, updates the TUI if a newer release exists, and offers **Update**, **Reinstall**, or **Reconfigure**. Pass `-- --update` to update non-interactively with your saved settings.
