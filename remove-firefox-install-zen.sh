#!/usr/bin/env bash
# =============================================================================
# remove-firefox-install-zen.sh — Replace Firefox with Zen Browser (Flatpak), GNOME or KDE
#
# What it does
#   1. Removes the Firefox RPM (and an old Firefox Flatpak if present).
#   2. Backs up your Firefox profile to ~/firefox-backup-<time>.tar.gz, then deletes the leftovers
#      (~/.mozilla, ~/.cache/mozilla, ...). Skipped with --keep-data.
#   3. Shows what `dnf autoremove` WOULD remove and only runs it if it touches no core desktop/system
#      package and you confirm (or --yes). Never runs blind.
#   4. Installs Zen Browser from Flathub (per-user install, same as the other scripts here).
#   5. Makes Zen the default browser, and swaps a pinned Firefox for Zen in the GNOME dash if it was pinned.
#   6. Refreshes the app menu database (KDE: kbuildsycoca; GNOME: update-desktop-database).
#
# USAGE
#   ./remove-firefox-install-zen.sh               interactive
#   ./remove-firefox-install-zen.sh --dry-run     show what would happen, change nothing
#   ./remove-firefox-install-zen.sh --yes         no prompts (autoremove still skipped if it touches core packages)
#   ./remove-firefox-install-zen.sh --keep-data   don't delete the Firefox profile/cache
#   ./remove-firefox-install-zen.sh --de=gnome|kde   force the desktop instead of auto-detecting
# =============================================================================
set -uo pipefail

AUTO_YES=false; DRY_RUN=false; KEEP_DATA=false; DE=""
for arg in "$@"; do
    case "$arg" in
        --yes|-y)    AUTO_YES=true ;;
        --dry-run)   DRY_RUN=true ;;
        --keep-data) KEEP_DATA=true ;;
        --de=*)      DE="${arg#--de=}" ;;
        -h|--help)   sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "Unknown flag: $arg (try --help)"; exit 1 ;;
    esac
done

if [[ $EUID -eq 0 ]]; then echo "Don't run as root. The script uses sudo internally." >&2; exit 1; fi

if [[ -t 1 ]]; then
    BOLD=$'\e[1m'; NORMAL=$'\e[0m'; RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; BLUE=$'\e[34m'; CYAN=$'\e[36m'
else BOLD=""; NORMAL=""; RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; fi
info() { echo -e "${BLUE}${BOLD}[INFO]${NORMAL}  $*"; }
ok()   { echo -e "${GREEN}${BOLD}[ OK ]${NORMAL}  $*"; }
warn() { echo -e "${YELLOW}${BOLD}[WARN]${NORMAL}  $*"; }
err()  { echo -e "${RED}${BOLD}[FAIL]${NORMAL}  $*"; }
step() { echo; echo -e "${CYAN}--> $*${NORMAL}"; }

# Run a command, or just print it with --dry-run
act() { if $DRY_RUN; then echo "   (dry-run) $*"; return 0; else "$@"; fi; }
confirm() { $AUTO_YES && return 0; $DRY_RUN && return 0; local a; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy]$ ]]; }

detect_de() {
    local d="${XDG_CURRENT_DESKTOP:-}${XDG_SESSION_DESKTOP:-}"; d="${d,,}"
    if   [[ "$d" == *gnome* ]]; then echo gnome
    elif [[ "$d" == *kde* || "$d" == *plasma* ]]; then echo kde
    elif rpm -q gnome-shell &>/dev/null; then echo gnome
    elif rpm -q plasma-desktop &>/dev/null; then echo kde
    else echo other; fi
}
[[ -z "$DE" ]] && DE="$(detect_de)"
case "$DE" in gnome) DE_LABEL="GNOME" ;; kde) DE_LABEL="KDE Plasma" ;; *) DE_LABEL="your desktop" ;; esac

ZEN_ID="app.zen_browser.zen"
CORE_RE='^(gnome-shell|gdm|gnome-session.*|nautilus|gnome-control-center|mutter|gnome-software|ptyxis|gnome-terminal|plasma-.*|kwin.*|sddm|dolphin|konsole|systemd.*|NetworkManager|NetworkManager-libnm|NetworkManager-wifi|kernel.*|glibc.*|dnf.*|rpm.*|flatpak.*|selinux-policy.*|grub2.*|dracut.*|akmod.*|xorg-x11-drv-nvidia.*|docker.*|containerd.*)$'

echo
echo -e "${BOLD}${BLUE}================================================================${NORMAL}"
echo -e "${BOLD}${BLUE}  FIREFOX -> ZEN BROWSER  ($DE_LABEL)${NORMAL}"
echo -e "${BOLD}${BLUE}================================================================${NORMAL}"
$DRY_RUN && info "Dry run: nothing will be changed."
info "Checking sudo access..."
sudo -v || { err "Sudo access required."; exit 1; }

# =============================================================================
# 1. Remove Firefox (RPM + old Flatpak)
# =============================================================================
step "Removing Firefox"
removed_rpm=false
if rpm -q firefox &>/dev/null; then
    info "Simulating removal of the 'firefox' RPM..."
    plan="$(sudo dnf remove --assumeno firefox 2>&1 || true)"
    if grep -qi "protected" <<<"$plan"; then
        err "dnf says removing firefox would remove a protected package. Not removing."; echo "$plan" | tail -15; exit 1
    fi
    # package names the removal would take with it (besides firefox itself)
    mapfile -t drag < <(awk '/^(Removing|Removing dependent packages|Removing unused dependencies):/{on=1;next} /^Transaction Summary/{on=0} on && /^ [^ ]/{print $1}' <<<"$plan" | grep -vx firefox)
    if printf '%s\n' "${drag[@]:-}" | grep -Eq "$CORE_RE"; then
        err "Removing firefox would also remove core packages: $(printf '%s ' "${drag[@]}")"; exit 1
    fi
    [[ ${#drag[@]} -gt 0 ]] && info "It will also remove: $(printf '%s ' "${drag[@]}")"
    if act sudo dnf remove -y firefox; then ok "Firefox RPM removed"; removed_rpm=true; else warn "Could not remove the RPM cleanly"; fi
else
    info "Firefox RPM not installed."
fi

if command -v flatpak &>/dev/null; then
    for inst in --user --system; do
        if flatpak list $inst --app --columns=application 2>/dev/null | grep -qx org.mozilla.firefox; then
            info "Removing the Firefox Flatpak ($inst)..."
            act flatpak uninstall $inst -y org.mozilla.firefox >/dev/null 2>&1 && ok "Removed" || warn "Could not remove it ($inst)"
        fi
    done
fi

# =============================================================================
# 2. Back up, then delete profile + leftovers
# =============================================================================
step "Firefox profile and leftovers"
DATA=( "$HOME/.mozilla" "$HOME/.cache/mozilla" "$HOME/.var/app/org.mozilla.firefox" )
DESKTOPS=( "$HOME/.local/share/applications/firefox.desktop" "$HOME/.local/share/applications/org.mozilla.firefox.desktop" )
if $KEEP_DATA; then
    info "--keep-data: profile and caches left alone."
else
    present=(); for t in "${DATA[@]}"; do [[ -e "$t" ]] && present+=("$t"); done
    if [[ ${#present[@]} -gt 0 ]]; then
        BK="$HOME/firefox-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
        info "Backing up ${#present[@]} folder(s) to $BK"
        if $DRY_RUN; then echo "   (dry-run) tar -czf $BK ${present[*]}"
        elif tar -czf "$BK" "${present[@]}" 2>/dev/null; then ok "Backup written ($(du -h "$BK" | cut -f1)) — delete it when you are sure you don't need it"
        else err "Backup failed — leaving your Firefox data in place."; present=(); fi
        for t in "${present[@]}"; do act rm -rf -- "$t" && ok "Removed $t"; done
    else info "No Firefox profile found."; fi
fi
for t in "${DESKTOPS[@]}"; do [[ -e "$t" ]] && act rm -f -- "$t" && ok "Removed $t"; done

# =============================================================================
# 3. Orphaned dependencies — preview first, never blind
# =============================================================================
if $removed_rpm || $DRY_RUN; then
    step "Unused dependencies (dnf autoremove preview)"
    plan="$(sudo dnf autoremove --assumeno 2>&1 || true)"
    mapfile -t orphans < <(awk '/^(Removing|Removing dependent packages|Removing unused dependencies):/{on=1;next} /^Transaction Summary/{on=0} on && /^ [^ ]/{print $1}' <<<"$plan")
    if [[ ${#orphans[@]} -eq 0 ]]; then
        ok "Nothing to autoremove"
    elif printf '%s\n' "${orphans[@]}" | grep -Eq "$CORE_RE"; then
        warn "Autoremove would touch core packages, so it is SKIPPED: $(printf '%s\n' "${orphans[@]}" | grep -E "$CORE_RE" | tr '\n' ' ')"
        info "Review with:  sudo dnf autoremove --assumeno"
    else
        info "Would remove ${#orphans[@]} package(s): $(printf '%s ' "${orphans[@]}")"
        if confirm "Remove them?"; then act sudo dnf autoremove -y >/dev/null 2>&1 && ok "Autoremove complete" || warn "Autoremove reported a problem"
        else info "Skipped."; fi
    fi
fi

# =============================================================================
# 4. Zen Browser (Flatpak, per-user)
# =============================================================================
step "Installing Zen Browser"
if ! command -v flatpak &>/dev/null; then
    info "Installing flatpak..."; act sudo dnf install -y flatpak || { err "Could not install flatpak"; exit 1; }
fi
if flatpak info "$ZEN_ID" &>/dev/null; then
    ok "Zen Browser is already installed"
else
    act flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
    info "Downloading Zen from Flathub..."
    if act flatpak install --user -y flathub "$ZEN_ID"; then ok "Zen Browser installed"
    else err "Failed to install Zen Browser."; exit 1; fi
fi

# =============================================================================
# 5. Default browser + pinned launcher
# =============================================================================
step "Default browser"
if command -v xdg-settings &>/dev/null; then
    act xdg-settings set default-web-browser "$ZEN_ID.desktop" && ok "Zen is now the default browser" \
        || warn "Could not set it — open Zen once and accept its 'make default' prompt"
else warn "xdg-settings missing — set the default in your desktop's settings"; fi

if [[ "$DE" == gnome ]] && command -v gsettings &>/dev/null; then
    favs="$(gsettings get org.gnome.shell favorite-apps 2>/dev/null || true)"
    if [[ "$favs" == *firefox*.desktop* ]]; then
        new="$(sed -E "s/'(org\.mozilla\.firefox|firefox)\.desktop'/'$ZEN_ID.desktop'/" <<<"$favs")"
        act gsettings set org.gnome.shell favorite-apps "$new" && ok "Pinned Firefox replaced by Zen in the dash/panel"
    fi
elif [[ "$DE" == kde ]]; then
    info "KDE: if Firefox was pinned in the taskbar, right-click Zen in the menu > Pin to Task Manager."
fi

# =============================================================================
# 6. App menu databases
# =============================================================================
step "Refreshing application database"
if command -v update-desktop-database &>/dev/null; then
    act update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
    act sudo update-desktop-database /usr/share/applications 2>/dev/null || true
fi
if   command -v kbuildsycoca6 &>/dev/null; then act kbuildsycoca6 --noincremental &>/dev/null; ok "KDE app database rebuilt"
elif command -v kbuildsycoca5 &>/dev/null; then act kbuildsycoca5 --noincremental &>/dev/null; ok "KDE app database rebuilt"
else ok "Done"; fi

echo
echo -e "${BOLD}${BLUE}  FIREFOX REPLACED BY ZEN BROWSER ($DE_LABEL)${NORMAL}"
if [[ "$DE" == kde ]]; then info "Find Zen in the application menu; if it isn't there yet, log out and back in."
else info "Find Zen in Activities / the app grid; if it isn't there yet, log out and back in."; fi
