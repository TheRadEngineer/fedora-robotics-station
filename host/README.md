# host (robotics-workstation/host)

Reproducible Fedora setup for a robotics / dev workstation (ASUS ROG Strix SCAR 16, i9-14900HX + RTX 4080).
Targets **Fedora 44/45** with **GNOME or KDE Plasma**. The scripts detect the desktop and skip what doesn't apply.

ROS 1 / ROS 2 are **not** set up here. They live in Docker containers in the sibling `../ros-containers/` folder
(deployed to `/opt/ros-containers`, the `1` / `2` shell commands). This part only prepares the host for them and
works on its own. See the [top-level README](../README.md).

> Status: the debloat, host-setup and remote-access scripts have been run on real hardware on **Fedora 45 + GNOME 51**.
> The KDE paths were written and tested only against simulated commands so far.

## Quick start

```bash
git clone git@github.com:TheRadEngineer/robotics-workstation.git
cd robotics-workstation/host
./setup.sh            # menu: shows every stage, what is done, runs the ones you pick
```

`./setup.sh --list` shows the stages, `./setup.sh 2 4` runs stages directly, `./setup.sh --all` runs every
recommended stage that is not done yet (it pauses after the host setup so you can reboot), `--force` re-runs a done
stage, `--reset` forgets the marks. Every script below can still be run on its own.

## Run order by hand (fresh install)

```bash
./0-debloat.sh --dry-run          # 1. see what would be removed, changes nothing
./0-debloat.sh                    #    then do it
./1-host-setup.sh --verbose       # 2. drivers, Docker, tools, apps; REBOOT when it asks
./1-host-setup.sh                 #    re-run after the reboot; finished stages are skipped
./install-jetbrains-font.sh       # 3. JetBrains Mono system-wide + as the default font
./setup-aliases.sh                # 4. shell aliases (then: source ~/.bashrc)
sshsetup                          # 5. SSH keys + git profiles (alias from step 4; or ./ssh-manager.sh setup)
./remote-access.sh                # 6. Tailscale + SSH + RDP between your machines (see below)
```

Optional: `./remove-firefox-install-zen.sh` (Firefox to Zen), `./install-lazyvim.sh` (Neovim + LazyVim),
`./de-survey.sh` (read-only survey).

After the first reboot, check the GPU works (host and in a container):

```bash
nvidia-smi
sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml     # re-run after every NVIDIA driver update (alias: cdi-refresh)
docker run --rm --device nvidia.com/gpu=all ubuntu:24.04 nvidia-smi
```

## Scripts

| Script | What it does |
|---|---|
| `setup.sh` | Menu / entry point: runs the scripts below in order and remembers which are done. |
| `0-debloat.sh` | Removes pre-installed apps you don't need (KDE and GNOME lists), then cleans their leftovers. Simulates every removal first and skips anything that would drag in core desktop packages. Flags: `--dry-run`, `--yes`, `--de=kde\|gnome`, `--extra`, `--allow-big`, `--keep-podman`. Edit the `REMOVE_*` arrays to change what goes. |
| `1-host-setup.sh` | Stages 1-11, resumable. Flags below. |
| `install-jetbrains-font.sh` | Installs the `JetBrainsMono-*.zip` in this folder (or `~/Downloads`) system-wide and makes it the default font on GNOME and KDE. `--revert` undoes it. |
| `setup-aliases.sh` | Writes `~/.bashrc.d/host-aliases.sh` (docker, git, ROS service, GPU, DNS, `update`, ...) and installs `goodns` (Google DNS on/off). `--show` previews, `--remove` uninstalls. |
| `ssh-manager.sh` | Separate SSH key + git identity per GitHub account (personal/work), `git profile`, robot-subnet SSH settings. `update-cmd` reinstalls only the `git profile` command. |
| `remote-access.sh` | Tailscale + SSH + RDP so your machines reach each other from anywhere. Roles: server, client, both. See "Remote access". |
| `remove-firefox-install-zen.sh` | Removes Firefox (RPM and Flatpak) and installs Zen Browser as a per-user Flatpak. GNOME and KDE. Backs up your profile first, refuses to remove core packages. Flags: `--yes`, `--dry-run`, `--keep-data`, `--de=gnome\|kde`. |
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

## Remote access (`remote-access.sh`)

Run the **same script on every machine** and choose the role. Pick **both** if machines may swap roles.
Everything goes through [Tailscale](https://tailscale.com) (free Personal plan, non-commercial use; check your
employer's policy for a work machine). Log in with the **same Tailscale account** on every machine, give each a distinct
name (e.g. `rog`, `work`), and disable key expiry for each in the admin console.

```bash
./remote-access.sh                     # interactive
./remote-access.sh --role both --name rog
./remote-access.sh --status            # what is set up right now
./remote-access.sh --rdp-settings      # RDP viewer resolution / scaling (default 1920x1080 at 100%)
```

| Role | What it sets up |
|---|---|
| every role | Tailscale (repo, install, login), trusted firewall zone for `tailscale0`, readable machine name |
| server / both | `sshd`, no auto-suspend on AC, optional "ignore lid close on AC", RDP instructions + port check, self-healing watchdog timer (restarts Tailscale/sshd if they stop) |
| client / both | RDP viewers (GNOME Connections or Remmina, `freerdp`), helper commands below |

Helper commands (client role, after `source ~/.bashrc`):

| Command | Use |
|---|---|
| `rpeers` | List machines on your Tailscale network |
| `rcheck <m>` | Is it reachable? direct or relayed, SSH and RDP ports, key login |
| `rssh <m> [user]` | SSH to a machine |
| `rrdp <m> [3389\|3390] [rdp-user]` | RDP. `3389` = Remote Login, `3390` = Desktop Sharing |
| `rsend <files> <m>[:dir]` / `rfetch <m>:<path> [dir]` | Copy files (rsync over SSH, resumable) |

**Remote Login vs Desktop Sharing** (Settings > System > Remote Desktop, both can be on at once):

| | Remote Login (3389) | Desktop Sharing (3390) |
|---|---|---|
| Shows | a new separate desktop session | the screen already running on the machine |
| After reboot, nobody logged in | works | refuses until someone logs in |
| Same user logged in locally | clashes with that session | designed for it |

Each mode has its **own RDP username and password** (not your Linux login). Remote Login then shows the normal
login screen, where you sign in with your Linux login.

SSH keys instead of passwords: `./remote-access.sh --ssh-keys <machine> --user <name>` copies your key; then on the
target `./remote-access.sh --harden-ssh` turns off SSH password login (`--unharden-ssh` undoes it). It refuses if
`~/.ssh/authorized_keys` is empty, so you can't lock yourself out by accident.

**Known issue (Fedora 45, GDM 51.x):** Remote Login can be cancelled right after you authenticate. The journal
(`journalctl -u gnome-remote-desktop -b`) then shows
`Not authorized for action org.gnome.displaymanager.displayfactory.manage-user-displays`. GDM now checks who may create
a remote display, and no shipped polkit rule allowed the `gnome-remote-desktop` service. The script detects that error
and offers a narrow temporary rule (`/etc/polkit-1/rules.d/45-grd-remote-login.rules`, only that service and that one
action). Add it with `--polkit-fix`, remove it with `--remove-polkit-fix` once Fedora ships a proper fix. The `update`
alias reminds you when `gdm` / `gnome-remote-desktop` are upgraded while the rule is installed.

Troubleshooting:

| Symptom | Likely cause |
|---|---|
| `rpeers` shows only this machine | the machines are logged into different Tailscale accounts |
| `ERRCONNECT_LOGON_FAILURE` | wrong RDP username/password (they are separate from the Linux login) |
| connection cancelled right after login | the GDM authorization issue above |
| nothing on 3390 | Desktop Sharing is off, or nobody is logged in on that machine |
| unreachable after a reboot | disk encryption is waiting for its passphrase, or the machine is asleep / offline |

Undo helpers: `--undo-power` (sleep / lid), `--remove-watchdog`, `--unharden-ssh`, `--remove-polkit-fix`.

## GNOME settings backup (shortcuts, Dash in Panel)

Stages 10-11 replay settings saved in this folder:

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
gpuse work             # switch this repo's identity and remote (inside a repo; add -g for the global identity)
gpwho / gplist         # current identity / all profiles
robotclear             # clear stale robot entries (192.168.1.*) from known_hosts
```

`git profile use <profile>` refuses to run outside a repo unless you pass `-g`, so it never changes your global identity by
accident. After updating `ssh-manager.sh`, run `./ssh-manager.sh update-cmd` to reinstall just the `git profile` command.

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
