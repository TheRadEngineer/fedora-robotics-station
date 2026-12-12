#!/usr/bin/env bash
# =============================================================================
# de-survey.sh — READ-ONLY system survey for a Fedora desktop (GNOME or KDE)
#
# Collects what's needed to make the setup scripts desktop-aware:
#   - desktop/session/display variables (for GUI forwarding into containers)
#   - every installed GUI app with the package that owns it and its size
#   - which removals are SAFE: runs `dnf remove --assumeno` per package (a pure
#     simulation — NOTHING is removed) and records if it would drag in gnome-shell,
#     gdm, plasma, etc.
#   - hardware, services, autostart entries, SELinux denials, Docker/NVIDIA state
#
# Changes nothing on your system. Uses sudo only for read-only checks
# (dnf dry-runs, ausearch). Writes one text file in your home directory.
#
# USAGE:
#   ./de-survey.sh           full survey (the dry-run step takes several minutes)
#   ./de-survey.sh --quick   skip the removal dry-runs
#
# The report has your username/hostname and your installed-software list, but no
# passwords or keys. Skim it before sharing if you like.
# =============================================================================

set -uo pipefail

QUICK=false
for a in "$@"; do
    case "$a" in
        --quick) QUICK=true ;;
        -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
        *) echo "Unknown flag: $a" >&2; exit 1 ;;
    esac
done

OUT="$HOME/de-survey-$(hostname -s 2>/dev/null || echo host)-$(date +%Y%m%d-%H%M).txt"
: > "$OUT"

say()  { echo "$*" | tee -a "$OUT" >/dev/null; }
sect() { { echo; echo "=============================================================================="; echo "== $*"; echo "=============================================================================="; } >> "$OUT"; echo "  -> $*"; }
# run a command, record it and its output
show() { { echo "\$ $*"; "$@" 2>&1 || echo "(exit status $?)"; echo; } >> "$OUT"; }
# same for a pipeline given as one string
showsh() { { echo "\$ $1"; bash -c "$1" 2>&1 || echo "(exit status $?)"; echo; } >> "$OUT"; }
have() { command -v "$1" &>/dev/null; }

echo "de-survey: writing $OUT"
HAVE_SUDO=false
if have sudo; then
    echo "sudo is used only for read-only checks (dnf simulation, audit log)."
    sudo -v 2>/dev/null && HAVE_SUDO=true
fi
$HAVE_SUDO || echo "(no sudo — the dry-run and SELinux sections will be skipped)"
SUDO=""; $HAVE_SUDO && SUDO="sudo -n"

# ---------------------------------------------------------------------------
sect "1. Identity"
showsh 'cat /etc/os-release'
show uname -r
showsh 'echo "user=$(id -un) uid=$(id -u) groups=$(id -nG)"'
showsh 'cat /sys/class/dmi/id/product_name /sys/class/dmi/id/board_vendor 2>/dev/null'
showsh 'echo "date=$(date -Is)"'

# ---------------------------------------------------------------------------
sect "2. Desktop, session and display (needed for GUI apps in containers)"
for v in XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP XDG_SESSION_TYPE GDMSESSION DESKTOP_SESSION \
         DISPLAY WAYLAND_DISPLAY XAUTHORITY XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS \
         QT_QPA_PLATFORM GDK_BACKEND; do
    echo "$v=${!v:-<unset>}" >> "$OUT"
done
echo >> "$OUT"
show ls -la "${XAUTHORITY:-/nonexistent}"
show ls -la /tmp/.X11-unix
showsh 'ls -A "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"'
showsh 'pgrep -a Xwayland'
showsh 'loginctl show-session "${XDG_SESSION_ID:-auto}" -p Type -p Desktop -p Class -p Remote 2>/dev/null'
have gnome-shell   && show gnome-shell --version
have plasmashell   && show plasmashell --version
have mutter        && show mutter --version
showsh 'rpm -q ptyxis gnome-terminal gnome-console konsole kgx 2>&1 | grep -v "not installed"'
showsh 'rpm -q gdm sddm plasma-login-manager 2>&1 | grep -v "not installed"'
if have gsettings; then
    showsh 'gsettings get org.gnome.shell enabled-extensions 2>&1'
    showsh 'gsettings get org.gnome.shell favorite-apps 2>&1'
fi
have gnome-extensions && show gnome-extensions list

# ---------------------------------------------------------------------------
sect "3. Hardware"
showsh 'lspci -nn | grep -Ei "vga|3d|display"'
have nvidia-smi   && show nvidia-smi -L
have supergfxctl  && showsh 'timeout 10 supergfxctl -g'
have asusctl      && showsh 'timeout 10 asusctl --version'
showsh 'lsmod | grep -E "^(nvidia|nouveau|amdgpu|i915|asus)" '
showsh 'mokutil --sb-state'
showsh 'rpm -qa | grep -Ei "asusctl|supergfx|akmod-nvidia|nvidia-container|rog-control"'

# ---------------------------------------------------------------------------
sect "4. Docker / NVIDIA containers / network"
have docker && showsh 'docker info --format "driver={{.Driver}} server={{.ServerVersion}}" 2>&1'
showsh 'ls -la /etc/cdi /var/run/cdi 2>&1'
showsh 'systemctl is-active docker avahi-daemon NetworkManager systemd-resolved 2>&1'
have nmcli && show nmcli -t -f NAME,TYPE,DEVICE connection show --active
have resolvectl && showsh 'resolvectl status | head -30'

# ---------------------------------------------------------------------------
sect "5. SELinux"
show getenforce
showsh 'semodule -l 2>/dev/null | grep -E "^my-"'
if $HAVE_SUDO && have ausearch; then
    showsh "$SUDO ausearch -m avc -ts boot 2>/dev/null | grep -o 'scontext=[^ ]* tcontext=[^ ]* tclass=[^ ]*' | sort | uniq -c | sort -rn | head -25"
else
    say "(skipped: needs sudo + ausearch)"
fi

# ---------------------------------------------------------------------------
sect "6. Package overview"
showsh 'echo "installed RPMs: $(rpm -qa | wc -l)"'
showsh 'ls /etc/dnf/protected.d/ 2>&1 && cat /etc/dnf/protected.d/*.conf 2>/dev/null'
showsh 'dnf group list --installed 2>&1 | head -40'
showsh 'rpm -qa --qf "%{SIZE}\t%{NAME}\n" | sort -rn | head -60 | awk "{printf \"%6d MB  %s\n\", \$1/1048576, \$2}"'
showsh 'rpm -q --whatrequires ibus 2>&1 | head'
showsh 'rpm -q --requires gnome-shell 2>&1 | head -80'

# ---------------------------------------------------------------------------
sect "7. GUI apps and the package that owns each (debloat candidates)"
{
    echo "# package | size MB | desktop file | app name"
    for f in /usr/share/applications/*.desktop; do
        [ -f "$f" ] || continue
        pkg=$(rpm -qf --qf '%{NAME}' "$f" 2>/dev/null) || pkg="?"
        size=$(rpm -q --qf '%{SIZE}' "$pkg" 2>/dev/null) || size=0
        nm=$(grep -m1 '^Name=' "$f" | cut -d= -f2)
        nd=$(grep -m1 '^NoDisplay=' "$f" | cut -d= -f2)
        printf '%s | %s | %s | %s%s\n' "$pkg" "$((size/1048576))" "$(basename "$f")" "$nm" "${nd:+ [NoDisplay=$nd]}"
    done | sort -t'|' -k1,1
    echo
} >> "$OUT"
show flatpak list --columns=application,name,installation
showsh 'ls /etc/xdg/autostart 2>&1'
showsh 'ls ~/.config/autostart 2>&1'

# ---------------------------------------------------------------------------
sect "8. Services"
showsh 'systemctl list-units --type=service --state=running --no-pager --plain | head -80'
showsh 'systemctl --user list-units --type=service --state=running --no-pager --plain | head -40'

# ---------------------------------------------------------------------------
sect "9. Per-user config/data names (trace-cleanup candidates)"
showsh 'ls -A ~/.config | head -150'
showsh 'ls -A ~/.local/share | head -100'

# ---------------------------------------------------------------------------
if $QUICK || ! $HAVE_SUDO; then
    sect "10. Removal dry-runs (SKIPPED)"
else
    sect "10. Removal dry-runs — simulation only, nothing is removed"
    CORE='^(gnome-shell|gdm|gnome-session|gnome-session-wayland-session|mutter|nautilus|gnome-control-center|gnome-settings-daemon|plasma-desktop|plasma-workspace|sddm|kwin|kwin-wayland|systemd|kernel|kernel-core|dnf5?|fedora-release.*|NetworkManager|sudo)$'
    SUSPECTS="ibus orca speech-dispatcher espeak-ng mariadb mariadb-server hplip gutenprint libreoffice-core open-vm-tools-desktop spice-vdagent anaconda-core anaconda-live mediawriter gnome-abrt abrt-gui toolbox gnome-tour gnome-software cheese totem showtime snapshot papers loupe gnome-maps gnome-weather gnome-contacts gnome-clocks gnome-calendar gnome-characters gnome-connections gnome-boxes simple-scan rhythmbox gnome-text-editor gnome-calculator baobab gnome-logs gnome-system-monitor gnome-font-viewer yelp gnome-user-docs fedora-workstation-backgrounds kmail akonadi-server kdepim-runtime"
    # candidates = owners of .desktop apps + the suspects, only if installed
    CANDS=$( { rpm -qf --qf '%{NAME}\n' /usr/share/applications/*.desktop 2>/dev/null; for p in $SUSPECTS; do echo "$p"; done; } \
             | sort -u | while read -r p; do rpm -q "$p" &>/dev/null && echo "$p"; done )
    N=$(echo "$CANDS" | grep -c .)
    echo "  $N packages to simulate (a few seconds each)..."
    echo "# package | packages that would be removed | verdict" >> "$OUT"
    first=true; i=0
    for p in $CANDS; do
        i=$((i+1)); printf '\r  %d/%d %-40s' "$i" "$N" "$p"
        raw=$(timeout 180 $SUDO dnf remove --assumeno "$p" 2>&1)
        if $first; then
            { echo; echo "--- raw sample (format check) for: $p ---"; echo "$raw" | head -40; echo "--- end sample ---"; echo; } >> "$OUT"
            first=false
        fi
        pk=$(echo "$raw" | awk '/^Transaction Summary/{r=0} r && /^ [^ ]/ {print $1} /^(Removing|Removing dependent packages|Removing unused dependencies):/{r=1}' | sort -u)
        cnt=$(echo "$pk" | grep -c .)
        hit=$(echo "$pk" | grep -E "$CORE" | tr '\n' ',' | sed 's/,$//')
        if echo "$raw" | grep -qi 'protected'; then verdict="PROTECTED (dnf refuses)"
        elif [ -n "$hit" ]; then verdict="UNSAFE: would remove core -> $hit"
        elif [ "$cnt" -eq 0 ]; then verdict="? (could not parse)"
        else verdict="safe"; fi
        echo "$p | $cnt | $verdict" >> "$OUT"
    done
    echo
fi

# ---------------------------------------------------------------------------
sect "APPENDIX. All installed packages (name, size MB, summary)"
rpm -qa --qf '%{NAME}\t%{SIZE}\t%{SUMMARY}\n' 2>/dev/null | sort | awk -F'\t' '{printf "%s | %d | %s\n",$1,$2/1048576,$3}' >> "$OUT"

echo
echo "Done. Report: $OUT  ($(du -h "$OUT" | cut -f1))"
echo "Send me that file."
