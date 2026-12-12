#!/usr/bin/env bash
# =============================================================================
# 0-debloat.sh  —  Fedora Debloat for KDE Plasma AND GNOME  (v3.3)
# Run this BEFORE 1-host-setup.sh on a fresh Fedora 44/45 install.
#
# Detects your desktop and removes the pre-installed apps you don't need,
# then cleans the config/cache/data they leave behind.
#
# SAFETY: before removing each package, the script simulates the removal
# (dnf remove --assumeno) and SKIPS it if the removal would drag in a core
# desktop package (gnome-shell, gdm, nautilus, plasma-desktop, sddm, ...).
# Each package is handled on its own, so one protected package never blocks
# the rest.
#
# USAGE:
#   ./0-debloat.sh                 # interactive
#   ./0-debloat.sh --dry-run       # simulate everything, change nothing (do this first)
#   ./0-debloat.sh --yes           # no confirmation prompt
#   ./0-debloat.sh --de=gnome      # force desktop (kde|gnome) instead of auto-detect
#   ./0-debloat.sh --extra         # also remove the 'your call' apps (KDE: Kamoso, KWrite; GNOME: none right now)
#   ./0-debloat.sh --allow-big     # allow removals that take 40+ packages with them (default: skipped for review)
#   ./0-debloat.sh --keep-podman   # don't remove podman/toolbox/skopeo (default removes them: Docker only)
#
# CUSTOMIZATION: edit the REMOVE_* arrays below; comment out anything you want to keep.
# =============================================================================

set -uo pipefail

LOG_FILE="${LOG_FILE:-$HOME/fedora-debloat.log}"
AUTO_YES=false
DRY_RUN=false
EXTRA=false
ALLOW_BIG=false
KEEP_PODMAN=false
DE=""

for arg in "$@"; do
    case "$arg" in
        --yes|-y)       AUTO_YES=true ;;
        --dry-run)      DRY_RUN=true ;;
        --extra)        EXTRA=true ;;
        --allow-big)    ALLOW_BIG=true ;;
        --keep-podman)  KEEP_PODMAN=true ;;
        --de=*)         DE="${arg#--de=}" ;;
        --help|-h)      sed -n '2,28p' "$0"; exit 0 ;;
        *)  echo "Unknown flag: $arg" >&2; exit 1 ;;
    esac
done

if [[ -t 1 ]]; then
    BOLD=$'\e[1m'; DIM=$'\e[2m'; NORMAL=$'\e[0m'
    RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; BLUE=$'\e[34m'; CYAN=$'\e[36m'
else
    BOLD=""; DIM=""; NORMAL=""; RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""
fi

: > "$LOG_FILE"
info()  { echo -e "${BLUE}${BOLD}[INFO]${NORMAL}  $*" | tee -a "$LOG_FILE"; }
ok()    { echo -e "${GREEN}${BOLD}[ OK ]${NORMAL}  $*" | tee -a "$LOG_FILE"; }
warn()  { echo -e "${YELLOW}${BOLD}[WARN]${NORMAL}  $*" | tee -a "$LOG_FILE"; }
err()   { echo -e "${RED}${BOLD}[FAIL]${NORMAL}  $*" | tee -a "$LOG_FILE"; }
skip()  { echo -e "${CYAN}${BOLD}[SKIP]${NORMAL}  $*" | tee -a "$LOG_FILE"; }

# =============================================================================
# DESKTOP DETECTION
# =============================================================================
detect_de() {
    local d="${XDG_CURRENT_DESKTOP:-}${XDG_SESSION_DESKTOP:-}"
    d="${d,,}"
    if   [[ "$d" == *gnome* ]]; then echo gnome
    elif [[ "$d" == *kde* || "$d" == *plasma* ]]; then echo kde
    elif rpm -q gnome-shell &>/dev/null && ! rpm -q plasma-desktop &>/dev/null; then echo gnome
    elif rpm -q plasma-desktop &>/dev/null && ! rpm -q gnome-shell &>/dev/null; then echo kde
    else echo ""; fi
}
[[ -z "$DE" ]] && DE="$(detect_de)"
case "$DE" in
    kde|gnome) ;;
    *) echo "Could not detect KDE or GNOME. Re-run with --de=kde or --de=gnome." >&2; exit 1 ;;
esac

# =============================================================================
# CORE PACKAGES — a removal that would take any of these with it is skipped.
# =============================================================================
# Core desktop + system packages, PLUS the apps and disk tools you chose to keep.
CORE_RE='^(gnome-shell|gnome-shell-common|gdm|gnome-session.*|mutter|nautilus|gnome-control-center|gnome-settings-daemon|gnome-desktop.*|ptyxis|xdg-desktop-portal.*|plasma-desktop|plasma-workspace.*|plasma-nm|plasma-pa|sddm.*|kwin.*|dolphin|konsole|kscreen|systemsettings|NetworkManager|NetworkManager-wifi|systemd|systemd-udev|kernel|kernel-core|kernel-modules.*|dnf5?|dnf5-plugins|rpm|sudo|polkit|dbus-broker|pipewire|wireplumber|flatpak|selinux-policy.*|glibc|bash|coreutils|grub2-.*|shim-.*|fedora-release.*|docker-ce.*|containerd.io|nvidia-.*|akmod-nvidia.*|xorg-x11-server-Xwayland|openssh.*|git|git-core|libreoffice-core|libreoffice-calc|libreoffice-writer|gnome-connections|gnome-software|gnome-calendar|baobab|mediawriter|ibus|mpv|vlc|udisks2|udisks2-.*|gnome-disk-utility|btrfs-progs|e2fsprogs|xfsprogs|dosfstools|exfatprogs|ntfs-3g|cryptsetup|lvm2)$'

# =============================================================================
# PACKAGES TO REMOVE — shared by both desktops
# =============================================================================

# ---- Office suite extras (Impress, Draw, Math, offline help) ~55 MB ----
# Calc + Writer (and the libreoffice-core engine) are KEPT on purpose:
# vendor datasheets, BOMs and calibration tables arrive as .xlsx/.docx.
REMOVE_OFFICE=( libreoffice-impress libreoffice-draw libreoffice-math libreoffice-help-en )

# ---- Database server ~70 MB ----
REMOVE_DATABASE=( mariadb mariadb-server mariadb-backup )

# ---- Printer drivers (no printer) ~65 MB. CUPS itself is kept ----
REMOVE_PRINTER=( hplip gutenprint )

# ---- Accessibility / speech ~100 MB ----
REMOVE_ACCESSIBILITY=( orca speech-dispatcher speech-dispatcher-utils espeak-ng brltty )

# ---- VM guest tools (pointless on bare metal; they also autostart) ----
REMOVE_VM=(
    open-vm-tools-desktop open-vm-tools
    virtualbox-guest-additions
    spice-vdagent spice-webdavd qemu-guest-agent
    hyperv-daemons hypervkvpd hypervfcopyd hypervvssd
)

# ---- Server bits you don't need on a workstation ----
REMOVE_SERVER_BITS=( stratisd stratis-cli stratisd-dracut )

# ---- Installer / live-image leftovers ----
# Fedora Media Writer is KEPT (flashing images to SD cards / USB).
REMOVE_INSTALLER=( anaconda-core anaconda-live anaconda-webui anaconda-install-env-deps livesys-scripts )

# ---- Stock media players (replaced by Clapper + mpv, installed by 1-host-setup.sh) ----
# GNOME: Showtime (video), Decibels (audio), Totem, Rhythmbox.  KDE: Elisa, Dragon Player.
REMOVE_PLAYERS=( showtime decibels totem rhythmbox elisa-player elisa dragon dragonplayer )

# ---- Podman stack (you use Docker only). Skipped with --keep-podman ----
REMOVE_PODMAN=( podman toolbox skopeo buildah )


# =============================================================================
# KDE-ONLY
# =============================================================================
REMOVE_KDE_PIM=(
    kmail kmail-libs kmail-account-wizard kmailtransport kontact kontactinterface
    kontact-libs korganizer korganizer-libs kaddressbook kaddressbook-libs
    akregator akregator-libs akonadi-calendar akonadi-contacts akonadi-import-wizard
    akonadi-mime akonadi-search akonadi-server kdepim-runtime kdepim-runtime-libs
    kdepim-addons libkdepim libksieve grantlee-editor pim-data-exporter
    pim-sieve-editor messagelib
)
REMOVE_KDE_GAMES=( kmahjongg kmines kpat libkdegames libkmahjongg libkmahjongg-data )
# KCalc is KEPT (hex/bit-mask math for CAN IDs and registers).
REMOVE_KDE_APPS=(
    kmouth kolourpaint kolourpaint-libs kcharselect skanpage
    khelpcenter neochat kleopatra qrca kdebugsettings
)
# Only with --extra (webcam check / small GUI editor: depends on your habits)
REMOVE_KDE_EXTRA=( kamoso kwrite )
# On KDE nothing needs ibus, so all of it can go. (On GNOME it must stay.)
REMOVE_KDE_INPUT=(
    ibus ibus-anthy ibus-chewing ibus-hangul ibus-libpinyin ibus-m17n ibus-panel
    ibus-setup ibus-table ibus-typing-booster im-chooser imsettings imsettings-plasma
    anthy-unicode libpinyin-data
)

# =============================================================================
# GNOME-ONLY
# =============================================================================
# KEPT on purpose (your choice): Connections (VNC/RDP to robots), Characters, Font Viewer,
# Logs, Camera, Rygel, File Sharing, Software, Calendar, Disk Usage Analyzer,
# and the ibus language engines. ibus itself must stay on GNOME anyway.
REMOVE_GNOME_APPS=(
    gnome-boxes            # VMs — also drops the whole qemu/libvirt stack (~140 pkgs)
    gnome-maps
    gnome-clocks
    simple-scan
    yelp                   # help browser
    gnome-user-docs        # 64 MB of manuals
    malcontent-control     # parental controls
    gnome-initial-setup    # first-run wizard
    gnome-tour gnome-contacts gnome-weather cheese
)
# Only with --extra: nothing on GNOME right now (every 'your call' row was resolved)
REMOVE_GNOME_EXTRA=()

# =============================================================================
# LEFTOVER TRACES  (relative to ~/.config, ~/.local/share, ~/.cache)
# =============================================================================
# libreoffice user data is NOT cleaned: Calc and Writer stay installed.
CONFIG_SHARED=( mariadb )
DATA_SHARED=( mariadb mysql )
CACHE_SHARED=( mariadb )

CONFIG_KDE=(
    akonadi akonadi-migrationagent akonadiconsole kaddressbookrc kmail2rc kmailrc
    kontact kontactrc korganizer korganizerrc akregator akregatorrc
    akonadi_newmailnotifier_agentrc akonadi_archivemail_agentrc akonadi_followupreminder_agentrc
    akonadi_mailfilter_agentrc akonadi_sendlater_agentrc akonadi_unifiedmailbox_agentrc
    kmahjonggrc kminesrc kpatrc dragonplayerrc kmouthrc kolourpaintrc
    elisarc elisa-playerrc neochatrc kleopatrarc skanpagerc kcharselectrc
    kdebugsettingsrc krdcrc krfbrc ibus
)
DATA_KDE=(
    akonadi akonadi_migration_agent kmail2 kontact korganizer kaddressbook akregator
    pim-data-exporter pim-sieve-editor kmahjongg kmines kpat dragon kmouth
    kolourpaint elisa neochat kleopatra skanpage kcharselect krdc krfb
    qrca ibus plasma-welcome
)
CACHE_KDE=( akonadi kmail2 kontact korganizer akregator elisa neochat dragon kolourpaint skanpage kleopatra ibus )

# GNOME: ~/.config/ibus and ~/.config/evolution are NOT touched (still in use).
CONFIG_GNOME=( gnome-boxes libvirt )
DATA_GNOME=( gnome-boxes libvirt gnome-maps gnome-contacts gnome-weather gnome-clocks )
CACHE_GNOME=( gnome-boxes gnome-maps gnome-contacts gnome-weather )

SYSTEM_DIRS_TO_CLEAN=( /var/lib/mysql /var/lib/mariadb /var/log/mariadb /etc/my.cnf.d )
[[ "$DE" == kde ]] && SYSTEM_DIRS_TO_CLEAN+=( /var/lib/akonadi /etc/xdg/autostart/org.kde.kmail2.desktop )

# =============================================================================
# BUILD THE GROUP LIST FOR THIS DESKTOP
# Each entry is "Label|ARRAY_NAME".
# =============================================================================
GROUPS_TO_RUN=(
    "Office (LibreOffice)|REMOVE_OFFICE"
    "Database server|REMOVE_DATABASE"
    "Printer drivers|REMOVE_PRINTER"
    "Accessibility / speech|REMOVE_ACCESSIBILITY"
    "VM guest tools|REMOVE_VM"
    "Server bits|REMOVE_SERVER_BITS"
    "Installer leftovers|REMOVE_INSTALLER"
    "Stock media players|REMOVE_PLAYERS"
)
$KEEP_PODMAN || GROUPS_TO_RUN+=( "Podman stack (Docker only)|REMOVE_PODMAN" )

CONFIG_DIRS=( "${CONFIG_SHARED[@]}" ); DATA_DIRS=( "${DATA_SHARED[@]}" ); CACHE_DIRS=( "${CACHE_SHARED[@]}" )
if [[ "$DE" == kde ]]; then
    GROUPS_TO_RUN=( "KDE PIM (mail/calendar)|REMOVE_KDE_PIM" "KDE games|REMOVE_KDE_GAMES"
                    "KDE apps|REMOVE_KDE_APPS" "Input methods (ibus)|REMOVE_KDE_INPUT" "${GROUPS_TO_RUN[@]}" )
    $EXTRA && GROUPS_TO_RUN+=( "KDE extras (--extra)|REMOVE_KDE_EXTRA" )
    CONFIG_DIRS+=( "${CONFIG_KDE[@]}" ); DATA_DIRS+=( "${DATA_KDE[@]}" ); CACHE_DIRS+=( "${CACHE_KDE[@]}" )
else
    GROUPS_TO_RUN=( "GNOME apps|REMOVE_GNOME_APPS" "${GROUPS_TO_RUN[@]}" )
    $EXTRA && GROUPS_TO_RUN+=( "GNOME extras (--extra)|REMOVE_GNOME_EXTRA" )
    CONFIG_DIRS+=( "${CONFIG_GNOME[@]}" ); DATA_DIRS+=( "${DATA_GNOME[@]}" ); CACHE_DIRS+=( "${CACHE_GNOME[@]}" )
fi

# =============================================================================
# SAFETY CHECK — simulate a removal; print the names it would remove
# =============================================================================
# dnf5 output: sections "Removing:", "Removing dependent packages:",
# "Removing unused dependencies:", each line " name arch version repo size".
plan_removal() {            # $@ = packages; prints affected package names
    sudo dnf remove --assumeno "$@" 2>&1 | awk '
        /^Transaction Summary/ {r=0}
        /^(Removing|Removing dependent packages|Removing unused dependencies):/ {r=1; next}
        r && /^ [^ ]/ {print $1}' | sort -u
}
# returns 0 if safe; sets VERDICT / ALSO_COUNT
check_pkg() {
    local pkg="$1" out core raw
    raw="$(sudo dnf remove --assumeno "$pkg" 2>&1)"
    if grep -qi 'protected' <<<"$raw"; then VERDICT="dnf-protected"; ALSO_COUNT=0; return 1; fi
    out="$(awk '
        /^Transaction Summary/ {r=0}
        /^(Removing|Removing dependent packages|Removing unused dependencies):/ {r=1; next}
        r && /^ [^ ]/ {print $1}' <<<"$raw" | sort -u)"
    ALSO_COUNT=$(( $(grep -c . <<<"$out") - 1 )); [[ $ALSO_COUNT -lt 0 ]] && ALSO_COUNT=0
    # full list of what would go, for review in the log
    [[ -n "$out" ]] && printf 'PLAN %s => %s\n' "$pkg" "$(tr '\n' ' ' <<<"$out")" >> "$LOG_FILE"
    core="$(grep -E "$CORE_RE" <<<"$out" | grep -vx "$pkg" | tr '\n' ' ')"
    # the package itself being core also blocks
    grep -qE "$CORE_RE" <<<"$pkg" && core="$pkg $core"
    if [[ -n "${core// /}" ]]; then VERDICT="would remove core: ${core% }"; return 1; fi
    # a removal that drags 40+ packages along must be reviewed (gnome-boxes is expected to be big)
    if [[ $ALSO_COUNT -ge 40 && "$pkg" != gnome-boxes ]] && ! $ALLOW_BIG; then
        VERDICT="would remove $((ALSO_COUNT+1)) packages — review first: grep 'PLAN $pkg ' $LOG_FILE  (or --allow-big)"
        return 1
    fi
    VERDICT="ok"; return 0
}

# =============================================================================
# MAIN
# =============================================================================
echo
echo -e "${BOLD}${BLUE}================================================================${NORMAL}"
echo -e "${BOLD}${BLUE}  FEDORA DEBLOAT (v3.3)  —  desktop: ${DE^^}${NORMAL}"
echo -e "${BOLD}${BLUE}================================================================${NORMAL}"
echo

if [[ $EUID -eq 0 ]]; then err "Don't run as root. The script uses sudo internally."; exit 1; fi
command -v rpm &>/dev/null && command -v dnf &>/dev/null || { err "rpm/dnf not found — is this Fedora?"; exit 1; }

info "Checking sudo access (used for the dnf safety simulation too)..."
sudo -v || { err "Need sudo."; exit 1; }

# Installed candidates per group
INSTALLED_ALL=()
echo -e "${BOLD}Installed packages in the removal lists:${NORMAL}" | tee -a "$LOG_FILE"
for entry in "${GROUPS_TO_RUN[@]}"; do
    label="${entry%%|*}"; arr="${entry##*|}"
    declare -n _a="$arr"
    found=()
    for p in "${_a[@]}"; do rpm -q "$p" &>/dev/null && found+=("$p"); done
    unset -n _a
    [[ ${#found[@]} -eq 0 ]] && continue
    echo -e "  ${CYAN}${BOLD}$label${NORMAL}" | tee -a "$LOG_FILE"
    for p in "${found[@]}"; do
        sz=$(rpm -q --qf '%{SIZE}' "$p" 2>/dev/null || echo 0)
        echo -e "    $p  ${DIM}($((sz/1024/1024)) MB)${NORMAL}" | tee -a "$LOG_FILE"
        INSTALLED_ALL+=("$p")
    done
done
echo | tee -a "$LOG_FILE"

TRACE_COUNT=0
for d in "${CONFIG_DIRS[@]}"; do [[ -e "$HOME/.config/$d" ]] && TRACE_COUNT=$((TRACE_COUNT+1)); done
for d in "${DATA_DIRS[@]}";   do [[ -e "$HOME/.local/share/$d" ]] && TRACE_COUNT=$((TRACE_COUNT+1)); done
for d in "${CACHE_DIRS[@]}";  do [[ -e "$HOME/.cache/$d" ]] && TRACE_COUNT=$((TRACE_COUNT+1)); done

if [[ ${#INSTALLED_ALL[@]} -eq 0 && $TRACE_COUNT -eq 0 ]]; then
    ok "Nothing to do — everything listed is already gone."; exit 0
fi
echo -e "${BOLD}Packages: ${#INSTALLED_ALL[@]}   Leftover trace dirs: ${TRACE_COUNT}${NORMAL}" | tee -a "$LOG_FILE"
echo

# --- Dry run: run the safety check on everything and report ---
if $DRY_RUN; then
    info "Dry run — simulating each removal (nothing is changed)..."
    echo
    for p in "${INSTALLED_ALL[@]}"; do
        if check_pkg "$p"; then
            echo -e "  ${GREEN}✓${NORMAL} $p ${DIM}(+${ALSO_COUNT} dependents)${NORMAL}" | tee -a "$LOG_FILE"
        else
            echo -e "  ${YELLOW}✗${NORMAL} $p ${DIM}— would be skipped: ${VERDICT}${NORMAL}" | tee -a "$LOG_FILE"
        fi
    done
    echo
    if [[ $TRACE_COUNT -gt 0 ]]; then
        echo -e "${BOLD}Trace directories that would be cleaned:${NORMAL}" | tee -a "$LOG_FILE"
        for d in "${CONFIG_DIRS[@]}"; do [[ -e "$HOME/.config/$d" ]] && echo "    ~/.config/$d" | tee -a "$LOG_FILE"; done
        for d in "${DATA_DIRS[@]}";   do [[ -e "$HOME/.local/share/$d" ]] && echo "    ~/.local/share/$d" | tee -a "$LOG_FILE"; done
        for d in "${CACHE_DIRS[@]}";  do [[ -e "$HOME/.cache/$d" ]] && echo "    ~/.cache/$d" | tee -a "$LOG_FILE"; done
    fi
    echo; info "Dry run complete — nothing was changed. Log: $LOG_FILE"
    exit 0
fi

# --- Confirmation ---
if ! $AUTO_YES; then
    echo -e "${YELLOW}${BOLD}This will:${NORMAL}"
    echo "  1. Remove up to ${#INSTALLED_ALL[@]} packages, each after a safety simulation"
    echo "  2. Autoremove orphaned dependencies (only if the simulation shows no core package)"
    echo "  3. Delete config/cache/data left behind by removed apps"
    echo "  4. Rebuild menu/icon caches"
    echo
    echo -e "${YELLOW}Your core ${DE^^} desktop is protected and will not be touched.${NORMAL}"
    echo -e "${DIM}Tip: run with --dry-run first to see exactly what would happen.${NORMAL}"
    echo
    read -r -p "Proceed? [y/N] " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { info "Cancelled."; exit 0; }
fi

# =============================================================================
# PHASE 1: Stop services (KDE only; GNOME/dnf scriptlets stop their own)
# =============================================================================
echo | tee -a "$LOG_FILE"
echo -e "${CYAN}--> Phase 1: Stopping services${NORMAL}" | tee -a "$LOG_FILE"
if [[ "$DE" == kde ]]; then
    command -v akonadictl &>/dev/null && { akonadictl stop >> "$LOG_FILE" 2>&1 || true; ok "Akonadi stopped"; }
    systemctl --user is-active ibus &>/dev/null 2>&1 && { systemctl --user stop ibus >> "$LOG_FILE" 2>&1 || true; ok "ibus stopped"; }
fi
systemctl is-active mariadb &>/dev/null && { sudo systemctl disable --now mariadb >> "$LOG_FILE" 2>&1; ok "MariaDB stopped"; }
[[ "$DE" == gnome ]] && skip "Nothing to stop on GNOME"

# =============================================================================
# PHASE 2: Remove packages (each one simulated first, then removed alone)
# =============================================================================
echo | tee -a "$LOG_FILE"
echo -e "${CYAN}--> Phase 2: Removing packages${NORMAL}" | tee -a "$LOG_FILE"

total_removed=0; total_skipped=0; kept=()
for entry in "${GROUPS_TO_RUN[@]}"; do
    label="${entry%%|*}"; arr="${entry##*|}"
    declare -n _a="$arr"
    has=false; for p in "${_a[@]}"; do rpm -q "$p" &>/dev/null && { has=true; break; }; done
    if ! $has; then unset -n _a; continue; fi
    echo -e "  ${BOLD}$label${NORMAL}" | tee -a "$LOG_FILE"
    for p in "${_a[@]}"; do
        rpm -q "$p" &>/dev/null || continue            # may already be gone as a dependent
        if ! check_pkg "$p"; then
            echo -e "    ${YELLOW}✗${NORMAL} $p ${DIM}(kept — ${VERDICT})${NORMAL}" | tee -a "$LOG_FILE"
            kept+=("$p"); total_skipped=$((total_skipped+1)); continue
        fi
        if sudo dnf remove -y "$p" >> "$LOG_FILE" 2>&1; then
            extra=""; [[ $ALSO_COUNT -gt 0 ]] && extra=" ${DIM}(+${ALSO_COUNT} dependents)${NORMAL}"
            echo -e "    ${GREEN}✓${NORMAL} $p$extra" | tee -a "$LOG_FILE"
            total_removed=$((total_removed+1))
        else
            echo -e "    ${YELLOW}✗${NORMAL} $p ${DIM}(dnf refused, kept)${NORMAL}" | tee -a "$LOG_FILE"
            kept+=("$p"); total_skipped=$((total_skipped+1))
        fi
    done
    unset -n _a
    echo | tee -a "$LOG_FILE"
done
echo -e "${BOLD}Removed: $total_removed   Kept: $total_skipped${NORMAL}" | tee -a "$LOG_FILE"
[[ ${#kept[@]} -gt 0 ]] && info "Kept (protected by the desktop): ${kept[*]}"

# =============================================================================
# PHASE 3: Autoremove orphans — only if it would not touch a core package
# =============================================================================
echo | tee -a "$LOG_FILE"
echo -e "${CYAN}--> Phase 3: Orphaned dependencies${NORMAL}" | tee -a "$LOG_FILE"
orph="$(sudo dnf autoremove --assumeno 2>&1 | awk '
    /^Transaction Summary/ {r=0}
    /^(Removing|Removing dependent packages|Removing unused dependencies):/ {r=1; next}
    r && /^ [^ ]/ {print $1}' | sort -u)"
core_hit="$(grep -E "$CORE_RE" <<<"$orph" | tr '\n' ' ')"
if [[ -z "${orph// /}" ]]; then
    skip "No orphans"
elif [[ -n "${core_hit// /}" ]]; then
    warn "Autoremove skipped — it would remove core package(s): ${core_hit% }"
else
    sudo dnf autoremove -y >> "$LOG_FILE" 2>&1 && ok "Autoremove complete ($(grep -c . <<<"$orph") packages)" || warn "Autoremove had issues"
fi

# =============================================================================
# PHASE 4: Clean leftover traces
# =============================================================================
echo | tee -a "$LOG_FILE"
echo -e "${CYAN}--> Phase 4: Cleaning leftover traces${NORMAL}" | tee -a "$LOG_FILE"
cleaned=0
for d in "${CONFIG_DIRS[@]}"; do t="$HOME/.config/$d";      [[ -n "$d" && -e "$t" ]] && { rm -rf -- "$t"; cleaned=$((cleaned+1)); echo "    Removed ~/.config/$d" >> "$LOG_FILE"; }; done
for d in "${DATA_DIRS[@]}";   do t="$HOME/.local/share/$d"; [[ -n "$d" && -e "$t" ]] && { rm -rf -- "$t"; cleaned=$((cleaned+1)); echo "    Removed ~/.local/share/$d" >> "$LOG_FILE"; }; done
for d in "${CACHE_DIRS[@]}";  do t="$HOME/.cache/$d";       [[ -n "$d" && -e "$t" ]] && { rm -rf -- "$t"; cleaned=$((cleaned+1)); echo "    Removed ~/.cache/$d" >> "$LOG_FILE"; }; done
for d in "${SYSTEM_DIRS_TO_CLEAN[@]}"; do
    sudo test -e "$d" 2>/dev/null && { sudo rm -rf -- "$d"; cleaned=$((cleaned+1)); echo "    Removed $d (system)" >> "$LOG_FILE"; }
done
for f in "$HOME/.config/autostart/"*; do          # stale user autostart entries
    [[ -f "$f" ]] || continue
    exec_line=$(grep -oP '^Exec=\K\S+' "$f" 2>/dev/null || echo "")
    if [[ -n "$exec_line" ]] && ! command -v "$(basename "$exec_line")" &>/dev/null; then
        rm -f -- "$f"; cleaned=$((cleaned+1)); echo "    Removed stale autostart: $(basename "$f")" >> "$LOG_FILE"
    fi
done
ok "Cleaned $cleaned leftover directories/files"

# =============================================================================
# PHASE 5: Stale user systemd units
# =============================================================================
echo | tee -a "$LOG_FILE"
echo -e "${CYAN}--> Phase 5: Stale user systemd units${NORMAL}" | tee -a "$LOG_FILE"
stale_units=0
for unit_dir in "$HOME/.config/systemd/user" "$HOME/.local/share/systemd/user"; do
    [[ -d "$unit_dir" ]] || continue
    for unit_file in "$unit_dir"/*; do
        [[ -f "$unit_file" ]] || continue
        exec_line=$(grep -oP '^ExecStart=\K\S+' "$unit_file" 2>/dev/null || echo "")
        if [[ -n "$exec_line" && ! -x "$exec_line" ]]; then
            systemctl --user disable --now "$(basename "$unit_file")" 2>/dev/null || true
            rm -f -- "$unit_file"; stale_units=$((stale_units+1))
        fi
    done
done
systemctl --user daemon-reload 2>/dev/null || true
[[ $stale_units -gt 0 ]] && ok "Removed $stale_units stale user units" || skip "No stale user units"

# =============================================================================
# PHASE 6: Rebuild caches
# =============================================================================
echo | tee -a "$LOG_FILE"
echo -e "${CYAN}--> Phase 6: Rebuilding caches${NORMAL}" | tee -a "$LOG_FILE"
command -v update-desktop-database &>/dev/null && {
    update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
    sudo update-desktop-database /usr/share/applications >> "$LOG_FILE" 2>&1 || true
    ok "Desktop database rebuilt"
}
command -v update-mime-database &>/dev/null && {
    mkdir -p "$HOME/.local/share/mime/packages"
    update-mime-database "$HOME/.local/share/mime" 2>/dev/null || true
    ok "MIME database rebuilt"
}
command -v gtk-update-icon-cache &>/dev/null && {
    for t in /usr/share/icons/*/; do
        [[ -f "${t}index.theme" ]] || continue
        sudo gtk-update-icon-cache -f -t "$t" >> "$LOG_FILE" 2>&1 || true
    done
    ok "Icon cache rebuilt"
}
if [[ "$DE" == kde ]]; then
    if   command -v balooctl6 &>/dev/null; then balooctl6 purge 2>/dev/null || true; ok "Baloo index purged"
    elif command -v balooctl  &>/dev/null; then balooctl  purge 2>/dev/null || true; ok "Baloo index purged"; fi
    if   command -v kbuildsycoca6 &>/dev/null; then kbuildsycoca6 --noincremental >> "$LOG_FILE" 2>&1 || true; ok "KDE app database rebuilt (KSycoca6)"
    elif command -v kbuildsycoca5 &>/dev/null; then kbuildsycoca5 --noincremental >> "$LOG_FILE" 2>&1 || true; ok "KDE app database rebuilt (KSycoca5)"; fi
else
    # GNOME Shell re-reads the app grid on its own; nothing extra to rebuild.
    skip "GNOME app grid refreshes itself"
fi

# =============================================================================
# DONE
# =============================================================================
echo | tee -a "$LOG_FILE"
echo -e "${BOLD}${BLUE}================================================================${NORMAL}" | tee -a "$LOG_FILE"
echo -e "${BOLD}${BLUE}  DEBLOAT COMPLETE  (${DE^^})${NORMAL}" | tee -a "$LOG_FILE"
echo -e "${BOLD}${BLUE}================================================================${NORMAL}" | tee -a "$LOG_FILE"
echo "  Packages removed:      $total_removed" | tee -a "$LOG_FILE"
echo "  Kept (protected):      $total_skipped" | tee -a "$LOG_FILE"
echo "  Trace dirs cleaned:    $cleaned" | tee -a "$LOG_FILE"
echo "  Log:                   $LOG_FILE" | tee -a "$LOG_FILE"
echo | tee -a "$LOG_FILE"
info "Log out and back in so the app grid/menu refreshes."
info "Next step: ./1-host-setup.sh --verbose"
