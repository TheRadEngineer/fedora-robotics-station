#!/usr/bin/env bash
# =============================================================================
# 1-host-setup.sh  —  Fedora 44/45 host bootstrap, KDE or GNOME (robotics workstation)
# Target: ASUS ROG Strix SCAR 16 (i9-14900HX + RTX 4080). Hardware-aware:
# NVIDIA / ASUS stages skip themselves on other machines.
# Version: 6.2
#
# Stages:
#   1  System upgrade + RPM Fusion (+ reboot if kernel changed)
#   2  NVIDIA driver (akmod-nvidia-open + CUDA runtime)
#   3  ASUS ROG stack (asusctl, supergfxctl, Hybrid GPU)
#   4  SELinux logind/DRM policy module (only if the denial actually shows up)
#   5  Docker CE + Compose + Buildx (overlay2 store) + NVIDIA CDI for containers
#   6  CLI tools + fonts + Nerd Font
#   7  Steam + ProtonUp-Qt + MongoDB Compass
#   8  Media: full ffmpeg codecs, mpv, Clapper (default player)
#   9  VS Code (Microsoft repo) + OpenSSL-3 compat + robotics extensions
#  10  GNOME only: Extension Manager + Dash in Panel (+ your saved settings)
#  11  GNOME only: GNOME Tweaks, Minimize/Close buttons, Ctrl+Alt+T terminal, saved shortcuts
#
# Containers (ros1/ros2) live in /opt/ros-containers — see that repo's README.
#
# TWO-PHASE: stage 1/2 may reboot. Re-run the script; finished stages are skipped.
#
# USAGE:
#   ./1-host-setup.sh                 standard run
#   ./1-host-setup.sh --verbose       show all command output
#   ./1-host-setup.sh --skip-nvidia   skip NVIDIA driver + container GPU support
#   ./1-host-setup.sh --skip-asus     skip ASUS stack
#   ./1-host-setup.sh --selinux       force the SELinux logind module even without a denial
#   ./1-host-setup.sh --gnome-export  (GNOME) save your keyboard shortcuts + Dash in Panel settings
#                                     next to this script (gnome/*.dconf, dash-in-panel.dconf), then exit
#   ./1-host-setup.sh --gnome-apply   (GNOME) re-run stage 11 (buttons, shortcuts) even if already done
#   ./1-host-setup.sh --dash-export   (GNOME) save only the Dash in Panel settings, then exit
#   ./1-host-setup.sh --reset-state   forget progress, start fresh
# =============================================================================

set -uo pipefail

CLI_PACKAGES=(
    git gh curl wget htop btop tree jq ripgrep unzip zip xz tar
)
# Installed into VS Code by stage 9. Empty the array to skip extensions.
VSCODE_EXTENSIONS=(
    ms-vscode-remote.remote-containers   # attach VS Code to the running ROS containers
    ms-iot.vscode-ros                    # ROS 1/2 support
    ms-vscode.cpptools                   # C/C++ IntelliSense + debugging
    ms-vscode.cmake-tools                # colcon/catkin projects use CMake
    ms-python.python                     # rclpy / scripts
    ms-azuretools.vscode-docker          # Dockerfiles + compose files
)
# JetBrains Mono itself is NOT here: install-jetbrains-font.sh installs your downloaded zip system-wide.
FONT_PACKAGES=(
    fira-code-fonts google-noto-fonts-common
    google-noto-color-emoji-fonts fontawesome-6-free-fonts
)

LOG_FILE="${LOG_FILE:-$HOME/fedora-setup.log}"
STATE_DIR="$HOME/.fedora-setup-state"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STEP_DELAY="${STEP_DELAY:-1}"
BANNER_DELAY="${BANNER_DELAY:-2}"
MIN_FEDORA=44

SKIP_NVIDIA=false; SKIP_ASUS=false; VERBOSE=false; RESET_STATE=false; FORCE_SELINUX=false; DASH_EXPORT=false; GNOME_EXPORT=false; GNOME_APPLY=false
for arg in "$@"; do
    case "$arg" in
        --skip-nvidia) SKIP_NVIDIA=true ;;
        --skip-asus)   SKIP_ASUS=true ;;
        --verbose)     VERBOSE=true ;;
        --reset-state) RESET_STATE=true ;;
        --selinux)     FORCE_SELINUX=true ;;
        --dash-export) DASH_EXPORT=true ;;
        --gnome-export) GNOME_EXPORT=true ;;
        --gnome-apply) GNOME_APPLY=true ;;
        --help|-h)     sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "Unknown flag: $arg" >&2; exit 1 ;;
    esac
done

if [[ -t 1 ]]; then
    BOLD=$'\e[1m'; DIM=$'\e[2m'; NORMAL=$'\e[0m'
    RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; BLUE=$'\e[34m'; CYAN=$'\e[36m'
else
    BOLD=""; DIM=""; NORMAL=""; RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""
fi

mkdir -p "$(dirname "$LOG_FILE")" "$STATE_DIR"
$RESET_STATE && { rm -f "$STATE_DIR"/*; echo "State reset."; }
: > "$LOG_FILE"

is_done()   { [[ -f "$STATE_DIR/$1.done" ]]; }
mark_done() { touch "$STATE_DIR/$1.done"; }

info()  { echo -e "${BLUE}${BOLD}[INFO]${NORMAL}  $*" | tee -a "$LOG_FILE"; }
ok()    { echo -e "${GREEN}${BOLD}[ OK ]${NORMAL}  $*" | tee -a "$LOG_FILE"; }
warn()  { echo -e "${YELLOW}${BOLD}[WARN]${NORMAL}  $*" | tee -a "$LOG_FILE"; }
err()   { echo -e "${RED}${BOLD}[FAIL]${NORMAL}  $*" | tee -a "$LOG_FILE"; }
skip()  { echo -e "${CYAN}${BOLD}[SKIP]${NORMAL}  $*" | tee -a "$LOG_FILE"; }

banner() {
    { echo
      echo -e "${BOLD}${BLUE}================================================================${NORMAL}"
      echo -e "${BOLD}${BLUE}  $1${NORMAL}"
      echo -e "${BOLD}${BLUE}================================================================${NORMAL}"; } | tee -a "$LOG_FILE"
    sleep "$BANNER_DELAY"
}
step() { echo | tee -a "$LOG_FILE"; echo -e "${BOLD}${CYAN}--> $*${NORMAL}" | tee -a "$LOG_FILE"; sleep "$STEP_DELAY"; }

run() {
    if $VERBOSE; then "$@" 2>&1 | tee -a "$LOG_FILE"; return "${PIPESTATUS[0]}"
    else "$@" >> "$LOG_FILE" 2>&1; return $?; fi
}

has_nvidia() { lspci 2>/dev/null | grep -qi 'nvidia'; }

# gnome | kde | other  (from the running session, falling back to installed packages)
detect_de() {
    local d="${XDG_CURRENT_DESKTOP:-}${XDG_SESSION_DESKTOP:-}"; d="${d,,}"
    if   [[ "$d" == *gnome* ]]; then echo gnome
    elif [[ "$d" == *kde* || "$d" == *plasma* ]]; then echo kde
    elif rpm -q gnome-shell &>/dev/null; then echo gnome
    elif rpm -q plasma-desktop &>/dev/null; then echo kde
    else echo other; fi
}
DE="$(detect_de)"
de_label() { case "$DE" in gnome) echo GNOME;; kde) echo "KDE Plasma";; *) echo "desktop";; esac; }

reboot_prompt() {
    read -r -p "Reboot now? [Y/n] " ans
    [[ "$ans" =~ ^[Nn]$ ]] && { info "Reboot manually, then re-run: cd $SCRIPT_DIR && ./$(basename "$0")"; exit 0; }
    info "Rebooting in 3s..."; sleep 3; sudo systemctl reboot; exit 0
}

# =============================================================================
preflight() {
    banner "PRE-FLIGHT CHECKS"

    step "Checking Fedora >= $MIN_FEDORA"
    local ver; ver=$(. /etc/os-release 2>/dev/null && [[ "${ID:-}" == "fedora" ]] && echo "${VERSION_ID:-0}" || echo 0)
    [[ "$ver" =~ ^[0-9]+$ && "$ver" -ge "$MIN_FEDORA" ]] || { err "Needs Fedora $MIN_FEDORA or newer (found: $ver)."; exit 1; }
    ok "Fedora $ver"

    step "Checking not root"
    [[ $EUID -ne 0 ]] || { err "Don't run as root."; exit 1; }
    ok "User: $USER"

    step "Checking sudo"
    sudo -v || { err "Need sudo."; exit 1; }
    ( while true; do sudo -n true; sleep 60; kill -0 "$$" 2>/dev/null || exit; done ) &
    SUDO_KEEPALIVE_PID=$!
    trap 'kill $SUDO_KEEPALIVE_PID 2>/dev/null || true' EXIT
    ok "Sudo kept alive"

    step "Checking network"
    curl -s --head --connect-timeout 5 https://fedoraproject.org >/dev/null || { err "No network."; exit 1; }
    ok "Network OK"

    if [[ -n "$(ls -A "$STATE_DIR" 2>/dev/null)" ]]; then
        info "Resuming — finished: $(ls "$STATE_DIR" | sed 's/\.done//' | tr '\n' ' ')"
    else
        info "Fresh run"
    fi
}

# =============================================================================
stage_1_system_and_rpmfusion() {
    is_done "stage_1" && { banner "STAGE 1 — SYSTEM + RPM FUSION (done — skipping)"; return; }
    banner "STAGE 1 — SYSTEM UPGRADE + RPM FUSION"

    step "dnf: parallel downloads"
    grep -q "^max_parallel_downloads=" /etc/dnf/dnf.conf 2>/dev/null \
        && skip "already set" \
        || { echo "max_parallel_downloads=10" | sudo tee -a /etc/dnf/dnf.conf >/dev/null; ok "max_parallel_downloads=10"; }

    step "Full system upgrade"
    run sudo dnf upgrade --refresh -y && ok "Upgraded" || { err "Upgrade failed (see $LOG_FILE)"; exit 1; }

    step "RPM Fusion (free + nonfree)"
    if rpm -q rpmfusion-free-release &>/dev/null && rpm -q rpmfusion-nonfree-release &>/dev/null; then
        skip "already installed"
    else
        run sudo dnf install -y \
            "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$(rpm -E %fedora).noarch.rpm" \
            "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-$(rpm -E %fedora).noarch.rpm" \
            && ok "Installed" || { err "RPM Fusion failed (is it published for Fedora $(rpm -E %fedora) yet?)"; exit 1; }
    fi

    step "Core group + appstream metadata"
    run sudo dnf group upgrade -y core || warn "Group upgrade nonzero (usually harmless)"

    step "Verifying RPM Fusion repos"
    dnf repolist 2>/dev/null | grep -qi rpmfusion && ok "Confirmed" || { err "RPM Fusion not visible"; exit 1; }

    mark_done "stage_1"

    step "Kernel check"
    local running newest
    running=$(uname -r)
    newest=$(rpm -q kernel --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null | sort -V | tail -1)
    info "Running: $running | Installed: $newest"
    if [[ "$running" != "$newest" ]]; then
        warn "Kernel mismatch — reboot needed before the NVIDIA driver build."
        reboot_prompt
    fi
    ok "Kernel matches"
}

# =============================================================================
stage_2_nvidia() {
    if $SKIP_NVIDIA; then banner "STAGE 2 — NVIDIA (SKIPPED)"; mark_done "stage_2"; return; fi
    is_done "stage_2" && { banner "STAGE 2 — NVIDIA (done — skipping)"; return; }
    banner "STAGE 2 — NVIDIA DRIVER (OPEN KERNEL MODULE)"

    step "Checking for NVIDIA GPU"
    has_nvidia || { warn "No NVIDIA GPU. Skipping."; mark_done "stage_2"; return; }
    ok "Found: $(lspci | grep -i nvidia | head -1)"

    step "Installing akmod-nvidia-open + CUDA runtime"
    if rpm -q akmod-nvidia-open &>/dev/null; then skip "already installed"
    else run sudo dnf install -y akmod-nvidia-open xorg-x11-drv-nvidia-cuda && ok "Installed" || { err "Install failed"; exit 1; }
    fi

    step "Waiting for kernel module build (up to 5 min)"
    local w=0 built=false
    while [[ $w -lt 300 ]]; do
        modinfo -F version nvidia &>/dev/null && { ok "Built: $(modinfo -F version nvidia)"; built=true; break; }
        sleep 10; w=$((w+10)); info "  ...${w}s / 300s"
    done
    if ! $built; then
        warn "Module still building in the background. Reboot to load it."
        mark_done "stage_2"
        reboot_prompt
    fi

    step "Secure Boot check"
    local sb; sb=$(mokutil --sb-state 2>/dev/null || echo "unknown")
    info "Secure Boot: $sb"
    [[ "$sb" == *"enabled"* ]] && warn "MOK enrollment may be needed" || ok "No MOK needed"

    mark_done "stage_2"
}

# =============================================================================
stage_3_asus() {
    if $SKIP_ASUS; then banner "STAGE 3 — ASUS (SKIPPED)"; mark_done "stage_3"; return; fi
    is_done "stage_3" && { banner "STAGE 3 — ASUS (done — skipping)"; return; }
    banner "STAGE 3 — ASUS ROG HARDWARE STACK"

    step "Detecting ASUS hardware"
    grep -qi 'asus' /sys/class/dmi/id/board_vendor 2>/dev/null || { warn "Not ASUS. Skipping."; mark_done "stage_3"; return; }
    ok "Found: $(cat /sys/class/dmi/id/product_name 2>/dev/null)"

    step "Enabling asus-linux COPR"
    if dnf copr list --enabled 2>/dev/null | grep -q lukenukem/asus-linux; then skip "already enabled"
    else run sudo dnf copr enable -y lukenukem/asus-linux && ok "Enabled" \
        || { err "COPR enable failed (not published for this Fedora yet?). Skipping ASUS stage."; return; }
    fi

    step "Installing asusctl, ROG Control Center, supergfxctl"
    local pkgs=(asusctl asusctl-rog-gui supergfxctl) need=() p
    for p in "${pkgs[@]}"; do rpm -q "$p" &>/dev/null || need+=("$p"); done
    if [[ ${#need[@]} -eq 0 ]]; then skip "all installed"
    else run sudo dnf install -y "${need[@]}" && ok "Installed: ${need[*]}" \
        || { err "Install failed. Skipping ASUS stage."; return; }
    fi

    # asusd-user.service deliberately NOT created — crashes on this hardware
    step "Enabling supergfxd + asus-shutdown"
    run sudo systemctl daemon-reload
    local svc
    for svc in supergfxd.service asus-shutdown.service; do
        if systemctl list-unit-files "$svc" 2>/dev/null | grep -q "$svc"; then
            run sudo systemctl enable --now "$svc" && ok "Enabled $svc" || warn "Failed $svc"
        else skip "$svc not found"; fi
    done

    step "GPU mode: Hybrid"
    if command -v supergfxctl &>/dev/null; then
        local m; m=$(timeout 10 supergfxctl -g 2>/dev/null || echo "unknown")
        case "$m" in
            Hybrid)  skip "already Hybrid" ;;
            unknown) warn "supergfxctl not responding — set after reboot: sudo supergfxctl -m Hybrid" ;;
            *)       run sudo supergfxctl -m Hybrid && ok "Hybrid requested" || warn "May need reboot" ;;
        esac
    fi

    if [[ "$DE" == gnome ]]; then
        info "GNOME: there is a panel extension for GPU switching (supergfxctl-gex, extensions.gnome.org/extension/5344)."
        info "  Its listing only shows GNOME 45 support, so it is NOT auto-installed on GNOME 51. 'supergfxctl' on the command line works regardless."
    fi

    step "Reloading udev"
    run sudo udevadm control --reload; run sudo udevadm trigger; ok "Done"
    mark_done "stage_3"
}

# =============================================================================
stage_4_selinux() {
    is_done "stage_4" && { banner "STAGE 4 — SELINUX (done — skipping)"; return; }
    banner "STAGE 4 — SELINUX POLICY (only if needed)"

    step "Already loaded?"
    if sudo semodule -l 2>/dev/null | grep -q "^my-systemdlogind$"; then
        skip "my-systemdlogind already loaded"; mark_done "stage_4"; return
    fi

    step "Looking for the logind/DRM denial this boot"
    if ! $FORCE_SELINUX; then
        if ! sudo ausearch -m avc -ts boot 2>/dev/null | grep -q 'xserver_misc_device_t'; then
            skip "No such denial — module not needed on this $(de_label) install."
            info "  If login/seat problems appear later, re-run with --selinux. (Not marked done: re-checked next run.)"
            return
        fi
        ok "Denial found — the module is needed"
    else
        info "--selinux given: installing regardless"
    fi

    step "SELinux tooling"
    command -v checkmodule &>/dev/null && skip "present" \
        || run sudo dnf install -y policycoreutils-python-utils checkpolicy || warn "Failed"

    step "logind/DRM policy module"
    local d; d="$(mktemp -d)"
    cat > "$d/my-systemdlogind.te" <<'POLICY'
module my-systemdlogind 1.0;
require {
    type xserver_misc_device_t;
    type systemd_logind_t;
    class chr_file { read write };
}
allow systemd_logind_t xserver_misc_device_t:chr_file { read write };
POLICY
    ( cd "$d" \
      && run checkmodule -M -m -o my-systemdlogind.mod my-systemdlogind.te \
      && run semodule_package -o my-systemdlogind.pp -m my-systemdlogind.mod \
      && run sudo semodule -X 300 -i my-systemdlogind.pp ) \
        && ok "Installed at priority 300" || warn "Failed"
    rm -rf "$d"
    mark_done "stage_4"
}

# =============================================================================
# STAGE 5 — Docker. Matches the ros-containers README ("Host setup"):
#   * overlay2 store (containerd-snapshotter OFF) — much faster commits
#   * NVIDIA via CDI (nvidia-ctk cdi generate), not the legacy runtime hook
# =============================================================================
stage_5_docker() {
    is_done "docker" && { banner "STAGE 5 — DOCKER (done — skipping)"; return; }
    banner "STAGE 5 — DOCKER + COMPOSE + NVIDIA CDI"

    step "Docker CE repo"
    if [[ -f /etc/yum.repos.d/docker-ce.repo ]]; then skip "already configured"
    else
        run sudo dnf install -y dnf-plugins-core
        run sudo dnf config-manager addrepo --from-repofile=https://download.docker.com/linux/fedora/docker-ce.repo \
            && ok "Added" || { err "Could not add Docker repo"; return; }
    fi

    step "Docker CE + Compose + Buildx"
    if rpm -q docker-ce &>/dev/null; then skip "already installed"
    else
        run sudo dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin \
            && ok "Installed" \
            || { err "Install failed — Docker may not publish packages for Fedora $(rpm -E %fedora) yet (see $LOG_FILE)"; return; }
    fi

    step "Storage driver: classic overlay2 (containerd-snapshotter off)"
    local dj=/etc/docker/daemon.json
    command -v jq &>/dev/null || run sudo dnf install -y jq
    sudo mkdir -p /etc/docker
    [[ -f "$dj" ]] || echo '{}' | sudo tee "$dj" >/dev/null
    if sudo jq -e '.features["containerd-snapshotter"] == false' "$dj" &>/dev/null; then
        skip "already set"
    else
        sudo jq '.features = ((.features // {}) + {"containerd-snapshotter": false})' "$dj" \
            | sudo tee "$dj.new" >/dev/null \
            && sudo mv "$dj.new" "$dj" && ok "daemon.json updated" \
            || { err "Could not update $dj"; sudo rm -f "$dj.new"; }
        sudo systemctl is-active --quiet docker && run sudo systemctl restart docker
    fi

    step "Enable Docker"
    run sudo systemctl enable --now docker && ok "Running" || warn "Failed to start docker"
    info "Storage driver: $(sudo docker info --format '{{.Driver}}' 2>/dev/null || echo unknown) (want overlay2)"

    step "Add $USER to docker group"
    if id -nG "$USER" | grep -qw docker; then skip "already in group"
    else run sudo usermod -aG docker "$USER"; warn "Log out/in (or reboot) for the group to apply"; fi

    # ---- NVIDIA for containers (only on NVIDIA machines) ----
    if $SKIP_NVIDIA || ! has_nvidia; then
        skip "No NVIDIA GPU (or --skip-nvidia): skipping NVIDIA Container Toolkit"
        info "Remove ':compose.nvidia.yaml' from COMPOSE_FILE in the ros .env files on this machine"
    else
        step "NVIDIA Container Toolkit repo"
        if [[ -f /etc/yum.repos.d/nvidia-container-toolkit.repo ]]; then skip "already configured"
        else
            curl -fsSL https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo \
                | sudo tee /etc/yum.repos.d/nvidia-container-toolkit.repo >/dev/null \
                && ok "Added" || warn "Failed"
        fi

        step "NVIDIA Container Toolkit"
        if rpm -q nvidia-container-toolkit &>/dev/null; then skip "already installed"
        else run sudo dnf install -y nvidia-container-toolkit && ok "Installed" || warn "Failed"; fi

        step "CDI spec (/etc/cdi/nvidia.yaml)"
        if command -v nvidia-ctk &>/dev/null; then
            if nvidia-smi &>/dev/null; then
                sudo mkdir -p /etc/cdi
                run sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml \
                    && ok "Generated: $(nvidia-ctk cdi list 2>/dev/null | head -1)" || warn "CDI generate failed"
            else
                warn "NVIDIA driver not loaded yet (reboot first). After reboot run:"
                warn "  sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml"
            fi
            if systemctl list-unit-files 2>/dev/null | grep -q '^nvidia-cdi-refresh'; then
                run sudo systemctl enable nvidia-cdi-refresh.path nvidia-cdi-refresh.service \
                    && ok "nvidia-cdi-refresh enabled (regenerates after driver updates)" \
                    || warn "Could not enable nvidia-cdi-refresh"
            else
                warn "No nvidia-cdi-refresh unit: re-run 'sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml' after EVERY NVIDIA driver update"
            fi
        fi
    fi

    step "Host avahi (mDNS) for robot.local names inside containers"
    systemctl is-active --quiet avahi-daemon && ok "avahi-daemon running" \
        || { run sudo dnf install -y avahi && run sudo systemctl enable --now avahi-daemon && ok "avahi enabled" || warn "avahi not running"; }

    mark_done "docker"
}

# =============================================================================
stage_6_cli_baseline() {
    is_done "cli" && { banner "STAGE 6 — CLI + FONTS (done — skipping)"; return; }
    banner "STAGE 6 — CLI TOOLS + FONTS"

    step "CLI tools"
    run sudo dnf install -y "${CLI_PACKAGES[@]}" && ok "Installed" || warn "Partial failure"

    step "Programming fonts"
    run sudo dnf install -y "${FONT_PACKAGES[@]}" && ok "Installed" || warn "Partial failure"

    step "JetBrainsMono Nerd Font (icons in terminal tools, also for Neovim run inside containers — fonts must live on the host)"
    local dir="$HOME/.local/share/fonts/NerdFonts"
    if ls "$dir"/*.ttf &>/dev/null; then skip "already installed"
    else
        mkdir -p "$dir"
        local tmp; tmp="$(mktemp -d)"
        curl -fL -o "$tmp/jb.tar.xz" "https://github.com/ryanoasis/nerd-fonts/releases/latest/download/JetBrainsMono.tar.xz" \
            && tar -xf "$tmp/jb.tar.xz" -C "$dir" && fc-cache -f "$dir" \
            && ok "Installed — set your terminal font to 'JetBrainsMono Nerd Font' (Konsole: Edit Profile > Appearance; Ptyxis: Preferences > Profile > Custom Font)" \
            || warn "Failed — get it from https://www.nerdfonts.com"
        rm -rf "$tmp"
    fi
    mark_done "cli"
}

# =============================================================================
stage_7_extras() {
    is_done "extras" && { banner "STAGE 7 — STEAM + EXTRAS (done — skipping)"; return; }
    banner "STAGE 7 — STEAM + PROTONUP-QT + MONGODB COMPASS"

    step "Steam"
    rpm -q steam &>/dev/null && skip "already installed" || { run sudo dnf install -y steam && ok "Installed" || warn "Failed"; }

    step "steam-devices (controller udev rules)"
    rpm -q steam-devices &>/dev/null && skip "already installed" || { run sudo dnf install -y steam-devices && ok "Installed" || warn "Failed"; }

    step "Flathub (user)"
    if flatpak --user remotes --columns=name 2>/dev/null | grep -qx flathub; then skip "already configured"
    else run flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo && ok "Added" || warn "Failed"; fi

    step "ProtonUp-Qt"
    if flatpak info --user net.davidotek.pupgui2 &>/dev/null || flatpak info net.davidotek.pupgui2 &>/dev/null; then skip "already installed"
    else run flatpak install --user -y --noninteractive flathub net.davidotek.pupgui2 && ok "Installed" || warn "Failed"; fi

    step "MongoDB Compass"
    rpm -q mongodb-compass &>/dev/null && skip "already installed" \
        || { run sudo dnf install -y https://downloads.mongodb.com/compass/mongodb-compass-1.49.8.x86_64.rpm && ok "Installed" || warn "Failed"; }

    mark_done "extras"
}

# =============================================================================
# STAGE 8 — media. Clapper (Flatpak) is the pretty default player on both desktops;
# mpv is the power tool (frame stepping, rtsp:// camera streams). The full ffmpeg is
# needed because Fedora's ffmpeg-free cannot decode H.264/H.265 — what robot cameras record.
# =============================================================================
stage_8_media() {
    is_done "media" && { banner "STAGE 8 — MEDIA (done — skipping)"; return; }
    banner "STAGE 8 — CLAPPER + MPV + FULL CODECS"

    step "Full ffmpeg (H.264/H.265)"
    if rpm -q ffmpeg &>/dev/null; then skip "already installed"
    else run sudo dnf swap -y ffmpeg-free ffmpeg --allowerasing && ok "Swapped to full ffmpeg" || warn "Failed (read $LOG_FILE)"; fi

    step "mpv"
    rpm -q mpv &>/dev/null && skip "already installed" || { run sudo dnf install -y mpv && ok "Installed" || warn "Failed"; }

    step "Flathub (user)"
    if flatpak --user remotes --columns=name 2>/dev/null | grep -qx flathub; then skip "already configured"
    else run flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo && ok "Added" || warn "Failed"; fi

    step "Clapper (Flatpak)"
    if flatpak info --user com.github.rafostar.Clapper &>/dev/null || flatpak info com.github.rafostar.Clapper &>/dev/null; then skip "already installed"
    else run flatpak install --user -y --noninteractive flathub com.github.rafostar.Clapper && ok "Installed" || warn "Failed (check the app ID: flatpak search clapper)"; fi

    step "Make Clapper the default video/audio player"
    run xdg-mime default com.github.rafostar.Clapper.desktop \
        video/mp4 video/x-matroska video/webm video/quicktime video/x-msvideo \
        audio/mpeg audio/flac audio/x-wav audio/ogg audio/mp4 \
        && ok "Defaults set" || warn "Could not set defaults"

    mark_done "media"
}

# =============================================================================
# STAGE 9 — VS Code from Microsoft's RPM repo (not Flatpak: the Flatpak sandbox cannot
# reach the host's Docker, terminal toolchain or ROS containers, which is the whole
# point of using it here). Fedora 45 needs the OpenSSL-3 compat library or every
# extension install fails with "Signature verification failed".
# =============================================================================
stage_9_vscode() {
    is_done "vscode" && { banner "STAGE 9 — VS CODE (done — skipping)"; return; }
    banner "STAGE 9 — VS CODE"

    step "Microsoft repo"
    if [[ -f /etc/yum.repos.d/vscode.repo ]]; then skip "already configured"
    else
        run sudo rpm --import https://packages.microsoft.com/keys/microsoft.asc || warn "Key import failed (dnf will retry from the repo file)"
        printf '%s\n' '[code]' 'name=Visual Studio Code' 'baseurl=https://packages.microsoft.com/yumrepos/vscode' \
            'enabled=1' 'autorefresh=1' 'type=rpm-md' 'gpgcheck=1' 'gpgkey=https://packages.microsoft.com/keys/microsoft.asc' \
            | sudo tee /etc/yum.repos.d/vscode.repo >/dev/null && ok "Added" || { err "Could not write vscode.repo"; return; }
    fi

    step "VS Code"
    if rpm -q code &>/dev/null; then skip "already installed"
    else run sudo dnf install -y code && ok "Installed" || { err "Install failed (see $LOG_FILE)"; return; }; fi

    step "OpenSSL 3 compatibility (extension signature check)"
    if rpm -q openssl3-libs &>/dev/null || ldconfig -p 2>/dev/null | grep -q 'libssl.so.3'; then skip "libssl.so.3 present"
    else run sudo dnf install -y 'libssl.so.3()(64bit)' && ok "Installed" || warn "Failed — extension installs will fail until libssl.so.3 exists"; fi

    if [[ ${#VSCODE_EXTENSIONS[@]} -gt 0 ]]; then
        step "Extensions (${#VSCODE_EXTENSIONS[@]})"
        local have ext; have="$(code --list-extensions 2>/dev/null || true)"
        for ext in "${VSCODE_EXTENSIONS[@]}"; do
            grep -qix "$ext" <<<"$have" && { skip "$ext"; continue; }
            run code --install-extension "$ext" && ok "$ext" || warn "Failed: $ext (retry later: code --install-extension $ext)"
        done
    fi
    mark_done "vscode"
}

# =============================================================================
# STAGE 10 — GNOME only: "Dash in Panel" (fthx) puts the native GNOME dash (your pinned +
# running apps) into the top bar, so no separate dock is needed. Installed from
# extensions.gnome.org through GNOME Shell itself (one confirmation popup), plus the
# Extension Manager app for toggling/updating. Your tweaks (e.g. smaller size) are replayed
# from dash-in-panel.dconf if it sits next to this script; create it with --dash-export.
# New extensions on Wayland only load after the next login.
# =============================================================================
DASH_FILE="$SCRIPT_DIR/dash-in-panel.dconf"
DASH_UUID_GUESS="dash-in-panel@fthx"

dash_uuid() { gnome-extensions list 2>/dev/null | grep -i 'dash-in-panel' | head -1; }

# dconf path of the extension's settings, read from its own metadata (user extensions'
# schemas are not in the global gsettings list)
dash_dconf_path() {
    local u="$1" schema="" md
    for md in "$HOME/.local/share/gnome-shell/extensions/$u/metadata.json" "/usr/share/gnome-shell/extensions/$u/metadata.json"; do
        [[ -f "$md" ]] && schema="$(grep -oP '"settings-schema"\s*:\s*"\K[^"]+' "$md" | head -1)" && [[ -n "$schema" ]] && break
    done
    [[ -z "$schema" ]] && schema="org.gnome.shell.extensions.dash-in-panel"
    echo "/${schema//./\/}/"
}

dash_export() {
    local u p; u="$(dash_uuid)"
    [[ -z "$u" ]] && { err "Dash in Panel is not installed for this user (gnome-extensions list shows nothing)"; return 1; }
    p="$(dash_dconf_path "$u")"
    if dconf dump "$p" > "$DASH_FILE" && [[ -s "$DASH_FILE" ]]; then
        ok "Saved your Dash in Panel settings to $DASH_FILE ($(wc -l < "$DASH_FILE") lines, from $p)"
    else
        warn "Nothing to save at $p — you have not changed any settings (defaults in use)"; rm -f "$DASH_FILE"
    fi
    return 0
}

stage_10_gnome_dash() {
    if [[ "$DE" != "gnome" ]]; then banner "STAGE 10 — GNOME DASH IN PANEL (skipped: not GNOME)"; return; fi
    is_done "dash" && { banner "STAGE 10 — DASH IN PANEL (done — skipping)"; return; }
    banner "STAGE 10 — GNOME: DASH IN PANEL"

    step "Extension Manager (Flatpak)"
    if flatpak info com.mattjakeman.ExtensionManager &>/dev/null; then skip "already installed"
    else
        run flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
        run flatpak install --user -y flathub com.mattjakeman.ExtensionManager && ok "Installed" || warn "Install failed (retry: flatpak install flathub com.mattjakeman.ExtensionManager)"
    fi

    step "Dash in Panel extension"
    local u; u="$(dash_uuid)"
    if [[ -n "$u" ]]; then skip "already installed ($u)"
    elif [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]] || ! command -v gdbus &>/dev/null; then
        warn "No desktop session bus here — install it by hand: Extension Manager > Browse > Dash in Panel"
        return
    else
        info "GNOME Shell will show an Install popup — click Install (waiting up to 2 min)"
        local res
        res="$(timeout 120 gdbus call --session --dest org.gnome.Shell.Extensions --object-path /org/gnome/Shell/Extensions \
               --method org.gnome.Shell.Extensions.InstallRemoteExtension "$DASH_UUID_GUESS" 2>&1)"
        echo "$res" >> "$LOG_FILE"
        u="$(dash_uuid)"
        if [[ "$res" == *successful* && -n "$u" ]]; then ok "Installed ($u)"
        else warn "Not installed ($res). Do it by hand: Extension Manager > Browse > Dash in Panel, then re-run this script."; return; fi
    fi

    step "Enable (takes effect at next login on Wayland)"
    gsettings set org.gnome.shell disable-user-extensions false 2>/dev/null
    local cur new; cur="$(gsettings get org.gnome.shell enabled-extensions 2>/dev/null || echo '@as []')"
    if [[ "$cur" == *"'$u'"* ]]; then skip "already in the enabled list"
    else
        if [[ "$cur" == "@as []" || "$cur" == "[]" ]]; then new="['$u']"; else new="${cur%]}, '$u']"; fi
        gsettings set org.gnome.shell enabled-extensions "$new" && ok "Enabled $u" || warn "Could not enable — switch it on in Extension Manager"
    fi
    gnome-extensions enable "$u" &>/dev/null || true

    step "Your settings"
    if [[ -f "$DASH_FILE" ]]; then
        local p; p="$(dash_dconf_path "$u")"
        dconf load "$p" < "$DASH_FILE" && ok "Loaded $(basename "$DASH_FILE") into $p" || warn "dconf load failed"
    else
        skip "no $(basename "$DASH_FILE") next to the script (tune it in Extension Manager, then run ./$(basename "$0") --dash-export)"
    fi

    info "Log out and back in once so GNOME loads the extension."
    mark_done "dash"
}

# =============================================================================
# STAGE 11 — GNOME only: window buttons + keyboard shortcuts.
#  - Title bars get Minimize + Close (no Maximize: double-click the title bar or drag to the top).
#  - GNOME 51 has no built-in terminal shortcut (the media-keys "terminal" key is gone), so a
#    Ctrl+Alt+T custom shortcut running Ptyxis is created — unless you saved your own shortcuts.
#  - Saved settings (gnome/*.dconf, made by --gnome-export) are loaded and win over the default.
# =============================================================================
GNOME_DIR="$SCRIPT_DIR/gnome"
# file => dconf path
declare -A GNOME_FILES=(
    [media-keys]="/org/gnome/settings-daemon/plugins/media-keys/"
    [wm-keybindings]="/org/gnome/desktop/wm/keybindings/"
    [shell-keybindings]="/org/gnome/shell/keybindings/"
    [mutter]="/org/gnome/mutter/"                         # window tiling keys + the Super/Activities toggle (overlay-key)
    [input-sources]="/org/gnome/desktop/input-sources/"   # "Typing" shortcuts (switch keyboard layout) + layouts
)

gnome_export() {
    mkdir -p "$GNOME_DIR" || { err "Cannot create $GNOME_DIR"; return 1; }
    local f
    for f in "${!GNOME_FILES[@]}"; do
        dconf dump "${GNOME_FILES[$f]}" > "$GNOME_DIR/$f.dconf" 2>/dev/null
        if [[ -s "$GNOME_DIR/$f.dconf" ]]; then ok "Saved $f.dconf ($(wc -l < "$GNOME_DIR/$f.dconf") lines)"
        else skip "$f: nothing changed from defaults — not saved"; rm -f "$GNOME_DIR/$f.dconf"; fi
    done
    # Safety net: a full dump of everything under /org/gnome/ for reference. NOT replayed
    # automatically (it also holds app window sizes etc.) — grep it if a setting seems missing.
    dconf dump /org/gnome/ > "$GNOME_DIR/_reference-full-dump.dconf" 2>/dev/null \
        && ok "Saved _reference-full-dump.dconf ($(wc -l < "$GNOME_DIR/_reference-full-dump.dconf") lines, reference only)"
    [[ -n "$(dash_uuid)" ]] && dash_export
    return 0
}

# Create a Ctrl+Alt+T -> Ptyxis custom shortcut unless one already launches a terminal
gnome_default_terminal_shortcut() {
    command -v ptyxis &>/dev/null || { warn "ptyxis not installed — no terminal shortcut created"; return; }
    local base=/org/gnome/settings-daemon/plugins/media-keys cs="org.gnome.settings-daemon.plugins.media-keys.custom-keybinding"
    local list paths=() path n=0
    list="$(gsettings get org.gnome.settings-daemon.plugins.media-keys custom-keybindings 2>/dev/null || echo '@as []')"
    while read -r path; do
        [[ -z "$path" ]] && continue
        paths+=("$path"); n=$((n+1))
        if [[ "$(gsettings get "$cs:$path" command 2>/dev/null)" == *ptyxis* ]]; then skip "terminal shortcut already exists ($path)"; return; fi
    done < <(grep -oE "$base/custom-keybindings/[^']+/" <<<"$list")
    local new="$base/custom-keybindings/custom$n/" arr="" x
    while [[ " ${paths[*]} " == *" $new "* ]]; do n=$((n+1)); new="$base/custom-keybindings/custom$n/"; done
    paths+=("$new")
    for x in "${paths[@]}"; do arr+="${arr:+, }'$x'"; done
    gsettings set "$cs:$new" name 'Terminal' && gsettings set "$cs:$new" command 'ptyxis --new-window' \
        && gsettings set "$cs:$new" binding '<Primary><Alt>t' \
        && gsettings set org.gnome.settings-daemon.plugins.media-keys custom-keybindings "[$arr]" \
        && ok "Ctrl+Alt+T now opens Ptyxis" || warn "Could not create the terminal shortcut"
}

stage_11_gnome_prefs() {
    if [[ "$DE" != "gnome" ]]; then banner "STAGE 11 — GNOME BUTTONS + SHORTCUTS (skipped: not GNOME)"; return; fi
    if is_done "gnome_prefs" && ! $GNOME_APPLY; then banner "STAGE 11 — GNOME BUTTONS + SHORTCUTS (done — skipping; --gnome-apply to redo)"; return; fi
    banner "STAGE 11 — GNOME: WINDOW BUTTONS + SHORTCUTS"

    step "GNOME Tweaks (fonts, extra settings)"
    if rpm -q gnome-tweaks &>/dev/null; then skip "already installed"
    else run sudo dnf install -y gnome-tweaks && ok "Installed" || warn "Install failed (retry: sudo dnf install gnome-tweaks)"; fi

    step "Title-bar buttons: Minimize + Close"
    gsettings set org.gnome.desktop.wm.preferences button-layout 'appmenu:minimize,close' \
        && ok "Applied (takes effect immediately)" || warn "Could not set button-layout"

    step "Keyboard shortcuts"
    local f loaded=0
    for f in "${!GNOME_FILES[@]}"; do
        [[ -s "$GNOME_DIR/$f.dconf" ]] || continue
        dconf load "${GNOME_FILES[$f]}" < "$GNOME_DIR/$f.dconf" && { ok "Loaded $f.dconf"; loaded=$((loaded+1)); } || warn "Failed to load $f.dconf"
    done
    if [[ -s "$GNOME_DIR/media-keys.dconf" ]]; then
        skip "your saved shortcuts are in use — default terminal shortcut not added"
    else
        gnome_default_terminal_shortcut
        [[ $loaded -eq 0 ]] && info "When your shortcuts are set up, save them with: ./$(basename "$0") --gnome-export"
    fi
    mark_done "gnome_prefs"
}

# =============================================================================
finalize() {
    banner "SETUP COMPLETE"
    cat <<MSG | tee -a "$LOG_FILE"
${GREEN}${BOLD}Host setup finished.${NORMAL}  Log: $LOG_FILE   State: $STATE_DIR

${BOLD}Next (ROS containers):${NORMAL}
  sudo mkdir -p /opt/ros-containers && sudo chown "\$USER:\$USER" /opt/ros-containers
  # put the repo there, then for each of ros1 / ros2:
  cd /opt/ros-containers/ros1 && ./install.sh --enable && ./build.sh

${YELLOW}${BOLD}REBOOT required to:${NORMAL}
  - Activate the docker group for $USER
  - Load the NVIDIA module / apply Hybrid GPU mode
  After reboot, if the CDI spec was not generated:
    sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml

${BOLD}Then test GUI apps from a container${NORMAL} ($(de_label)${XDG_SESSION_TYPE:+, $XDG_SESSION_TYPE}): enter a ROS container and run rviz2 or xeyes.
MSG
    reboot_prompt
}

main() {
    $GNOME_EXPORT && { gnome_export; exit $?; }
    $DASH_EXPORT && { dash_export; exit $?; }
    banner "FEDORA ${MIN_FEDORA}+ ($(de_label)) — HOST BOOTSTRAP v6.2"
    info "Desktop: $DE | Verbose: $VERBOSE | Skip NVIDIA: $SKIP_NVIDIA | Skip ASUS: $SKIP_ASUS"
    preflight
    stage_1_system_and_rpmfusion
    stage_2_nvidia
    stage_3_asus
    stage_4_selinux
    stage_5_docker
    stage_6_cli_baseline
    stage_7_extras
    stage_8_media
    stage_9_vscode
    stage_10_gnome_dash
    stage_11_gnome_prefs
    finalize
}

main
