# fedora-robotics-station

Reproducible Fedora setup for a robotics / dev workstation (ASUS ROG Strix SCAR 16, i9-14900HX + RTX 4080).
Targets **Fedora 44/45** with **GNOME or KDE Plasma**. The scripts detect the desktop and skip what doesn't apply.

ROS 1 / ROS 2 are **not** set up here. They live in Docker containers managed by the separate
`dockerize_ros` repo (`/opt/ros-containers`, the `1` / `2` shell commands). This repo prepares the host for them.

> Status: the debloat and host-setup scripts have been run on real hardware on **Fedora 45 + GNOME 51**.
> The KDE paths were written and tested only against simulated `dnf` output so far.

## Run order (fresh install)

```bash
git clone git@github.com:TheRadEngineer/fedora-robotics-station.git
cd fedora-robotics-station

./0-debloat.sh --dry-run          # 1. see what would be removed, changes nothing
./0-debloat.sh                    #    then do it
./1-host-setup.sh --verbose       # 2. drivers, Docker, tools, apps; REBOOT when it asks
./1-host-setup.sh                 #    re-run after the reboot; finished stages are skipped
./setup-aliases.sh                # 3. shell aliases (then: source ~/.bashrc)
sshsetup                          # 4. SSH keys + git profiles (alias from step 3; or ./ssh-manager.sh setup)
./install-jetbrains-font.sh       # 5. JetBrains Mono system-wide + as the default font
```

Optional: `./install-lazyvim.sh` (Neovim + LazyVim, see below). `./de-survey.sh` is a read-only survey.

After the first reboot, check the GPU works (host and in a container):

```bash
nvidia-smi
sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml     # re-run after every NVIDIA driver update (alias: cdi-refresh)
docker run --rm --device nvidia.com/gpu=all ubuntu:24.04 nvidia-smi
```

## Scripts

| Script | What it does |
|---|---|
| `0-debloat.sh` | Removes pre-installed apps you don't need (KDE and GNOME lists), then cleans their leftovers. Simulates every removal first and skips anything that would drag in core desktop packages. Flags: `--dry-run`, `--yes`, `--de=kde\|gnome`, `--extra`, `--allow-big`, `--keep-podman`. Edit the `REMOVE_*` arrays to change what goes. |
| `1-host-setup.sh` | Stages 1-11, resumable. Flags below. |
| `setup-aliases.sh` | Writes `~/.bashrc.d/host-aliases.sh` (docker, git, ROS service, GPU, DNS, `update`, ...) and installs `goodns` (Google DNS on/off). `--show` previews, `--remove` uninstalls. |
| `ssh-manager.sh` | Separate SSH key + git identity per GitHub account (personal/work), `git profile`, robot-subnet SSH settings. |
| `install-jetbrains-font.sh` | Installs the `JetBrainsMono-*.zip` in this folder (or `~/Downloads`) system-wide and makes it the default font on GNOME and KDE. `--revert` undoes it. |
| `install-lazyvim.sh` | Optional. Neovim (>= 0.11.2) + LazyVim + robotics extras. Works on Fedora and Ubuntu (so also inside a ROS container). |
| `de-survey.sh` | Read-only report of the desktop, installed apps and removal safety. `--quick` skips the dry-runs. |

### 1-host-setup.sh stages

1. System upgrade + RPM Fusion
2. NVIDIA driver (open kernel module) + CUDA runtime
3. ASUS ROG stack (`asusctl`, `supergfxctl`, Hybrid GPU mode)
4. SELinux login-session policy, only if the denial actually appears
5. Docker CE + Compose + Buildx (overlay2), NVIDIA Container Toolkit + CDI, host avahi (`robot.local`)
6. CLI tools, programming fonts, JetBrainsMono Nerd Font
7. Steam, ProtonUp-Qt, MongoDB Compass
8. Media: full ffmpeg, mpv, Clapper as the default player
9. VS Code (Microsoft repo), OpenSSL-3 compat, robotics extensions
10. GNOME only: Extension Manager + **Dash in Panel** (+ saved settings)
11. GNOME only: GNOME Tweaks, Minimize/Close buttons, saved keyboard shortcuts (default Ctrl+Alt+T terminal if you saved none)

Flags: `--verbose`, `--skip-nvidia`, `--skip-asus`, `--selinux`, `--gnome-export`, `--gnome-apply`, `--dash-export`, `--reset-state`.
Log: `~/fedora-setup.log`. Progress: `~/.fedora-setup-state/`.

## GNOME settings backup (shortcuts, Dash in Panel)

Stages 10-11 replay settings saved in this repo:

```
gnome/media-keys.dconf  wm-keybindings.dconf  shell-keybindings.dconf  mutter.dconf  input-sources.dconf
dash-in-panel.dconf
gnome/_reference-full-dump.dconf     # reference only, never loaded automatically
```

After changing shortcuts or the Dash settings, re-export and commit:

```bash
./1-host-setup.sh --gnome-export     # overwrites the files above with your current settings
git add -A && git commit -m "Update GNOME settings"
```

Apply them again on a machine that is already set up: `./1-host-setup.sh --gnome-apply`
(this overwrites that machine's current shortcuts with the saved ones).

## Fonts

`install-jetbrains-font.sh` sets the interface, document, monospace and title-bar fonts (GNOME via `gsettings`,
KDE via `kwriteconfig6`) and a fontconfig default for sans-serif / system-ui / monospace. Useful options:

```bash
./install-jetbrains-font.sh --mono-only                              # only the monospace font
./install-jetbrains-font.sh --mono-family 'JetBrainsMono Nerd Font'  # monospace = Nerd Font build (icons in terminals/Neovim)
./install-jetbrains-font.sh --revert
```

Plain JetBrains Mono has no icon glyphs. Terminal tools and Neovim icons need the Nerd Font build, which stage 6 installs.

## ssh-manager and aliases

```bash
sshsetup               # first time: keys + git profiles, then add the printed public keys to GitHub
sshtest                # test the GitHub SSH connections
gcl <github-link> [personal|work]     # clone with the right account (any link form works)
gpuse work             # switch this repo's identity and remote (add -g for the global identity)
gpwho / gplist         # current identity / all profiles
robotclear             # clear stale robot entries (192.168.1.*) from known_hosts
```

Aliases for these are created by `setup-aliases.sh` and point at `ssh-manager.sh` in this folder; if you move the
folder, re-run `setup-aliases.sh`.

## Neovim / LazyVim (optional, not part of the host setup)

```bash
./install-lazyvim.sh               # Neovim + LazyVim + clangd/CMake/Python/Docker/YAML/JSON/TOML/Markdown/Git extras
./install-lazyvim.sh --no-extras   # plain LazyVim
```

Use `--no-font` inside containers (icons use the font of the terminal you connect from). For C++ intelligence in
ROS workspaces, clangd needs a `compile_commands.json` and has to run where the ROS headers are, i.e. in the container.

## Notes

- Run the scripts as your normal user (they use `sudo` where needed), not as root. The exception is `install-lazyvim.sh`, which also works as root inside containers.
- Re-running is safe: finished stages are skipped, and `0-debloat.sh` / `1-host-setup.sh` log everything.
- `JetBrainsMono-2.304.zip` is the upstream release (SIL Open Font License, included inside the zip).
