#!/usr/bin/env bash
# =============================================================================
# remote-access.sh — Tailscale + SSH + RDP remote access, for any role  (v2)
#
# Run the SAME script on every machine. Roles can swap at any time:
#   server  this machine will be connected TO   (sshd, RDP, stays awake)
#   client  this machine connects TO others     (RDP viewers, helper aliases)
#   both    recommended when machines swap roles
#
# Shared by every role: Tailscale install + login + firewall rule + a clear
# machine name (so two machines both called "fedora" don't get confused).
#
# Usage:
#   ./remote-access.sh                    # interactive
#   ./remote-access.sh --role both        # skip the role question
#   ./remote-access.sh --status           # what is set up right now?
#   ./remote-access.sh --undo-power       # restore sleep / lid behaviour
#   ./remote-access.sh --remove-polkit-fix
#   Flags: --role server|client|both  --name <tailscale-name>  --yes
#          --dry-run  --polkit-fix  --no-polkit-fix
#
# Needs sudo. Do NOT run as root. Safe to re-run.
#
# About --polkit-fix: on some GDM / gnome-remote-desktop versions, RDP "Remote
# Login" is cancelled right after you authenticate, and the journal shows
#   Not authorized for action ...displayfactory.manage-user-displays
# The rule this script can add allows ONLY the gnome-remote-desktop service to
# request that one action. Remove it (--remove-polkit-fix) once your distro
# ships a proper fix.
# =============================================================================
set -uo pipefail

ROLE=""; TS_NAME=""; ASSUME_YES=0; DRY=0; MODE="setup"; POLKIT="auto"
STATE_DIR="$HOME/.local/state/remote-access"
STATE_FILE="$STATE_DIR/previous.env"
LOGIND_DROPIN="/etc/systemd/logind.conf.d/50-remote-access.conf"
POLKIT_RULE="${POLKIT_RULE:-/etc/polkit-1/rules.d/45-grd-remote-login.rules}"
ALIAS_FILE="$HOME/.bashrc.d/remote-aliases.sh"
TS_REPO_URL="https://pkgs.tailscale.com/stable/fedora/tailscale.repo"
POLKIT_ERR='manage-user-displays'

if [[ -t 1 ]]; then
    B=$'\e[1m'; N=$'\e[0m'; R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; BL=$'\e[34m'; C=$'\e[36m'
else B=""; N=""; R=""; G=""; Y=""; BL=""; C=""; fi
info() { echo -e "${BL}${B}[INFO]${N}  $*"; }
ok()   { echo -e "${G}${B}[ OK ]${N}  $*"; }
warn() { echo -e "${Y}${B}[WARN]${N}  $*"; }
err()  { echo -e "${R}${B}[FAIL]${N}  $*"; }
step() { echo; echo -e "${B}${C}--> $*${N}"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --role)       ROLE="${2:-}"; shift ;;
        --name)       TS_NAME="${2:-}"; shift ;;
        --yes|-y)     ASSUME_YES=1 ;;
        --dry-run)    DRY=1 ;;
        --polkit-fix)    POLKIT="yes" ;;
        --no-polkit-fix) POLKIT="no" ;;
        --status)     MODE="status" ;;
        --undo-power) MODE="undo" ;;
        --remove-polkit-fix) MODE="rmpolkit" ;;
        -h|--help)    sed -n '2,34p' "$0"; exit 0 ;;
        *) err "Unknown flag: $1"; exit 1 ;;
    esac
    shift
done
case "$ROLE" in ""|server|client|both) ;; *) err "--role must be server, client or both"; exit 1 ;; esac
[[ $EUID -eq 0 ]] && { err "Run as your normal user (it uses sudo where needed), not root."; exit 1; }

act() { if (( DRY )); then echo "   [dry-run] $*"; return 0; fi; "$@"; }
ask() {   # ask "question" default(Y/N)
    local q="$1" d="${2:-Y}" a
    if (( ASSUME_YES )); then [[ "$d" =~ ^[Yy]$ ]]; return; fi
    read -r -p "$q [$d] " a; a="${a:-$d}"; [[ "$a" =~ ^[Yy]$ ]]
}
have() { command -v "$1" &>/dev/null; }

detect_de() {
    local d="${XDG_CURRENT_DESKTOP:-}"; d="${d,,}"
    case "$d" in *kde*|*plasma*) echo kde ;; *gnome*) echo gnome ;; *) echo other ;; esac
}
DE="$(detect_de)"

ts_up()  { have tailscale && tailscale ip -4 &>/dev/null; }
listening() { ss -tln 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$1\$"; }
polkit_error_seen() {
    sudo journalctl -u gnome-remote-desktop -b --no-pager 2>/dev/null | grep -q "$POLKIT_ERR"
}

# ----------------------------------------------------------------------------
# --status
# ----------------------------------------------------------------------------
if [[ "$MODE" == "status" ]]; then
    echo; echo -e "${B}Remote access status${N}  (desktop: $DE)"
    if have tailscale; then
        if ts_up; then ok "Tailscale connected: $(tailscale ip -4 | head -1)"; else warn "Tailscale installed but not logged in (sudo tailscale up)"; fi
        echo; tailscale status 2>/dev/null | head -20
    else warn "Tailscale not installed"; fi
    echo
    systemctl is-active --quiet sshd 2>/dev/null && ok "sshd running" || warn "sshd not running"
    listening 3389 && ok "Port 3389 listening (RDP: Remote Login)" || warn "Nothing on 3389 (Remote Login off?)"
    listening 3390 && ok "Port 3390 listening (RDP: Desktop Sharing)" || warn "Nothing on 3390 (Desktop Sharing off?)"
    if have grdctl; then
        s="$(sudo -n grdctl --system status 2>/dev/null | grep -E 'Status:|Username:' | head -2 | tr -s '\t ' ' ' | tr '\n' ';')"
        [[ -n "$s" ]] && info "Remote Login (system): $s" || info "Remote Login details need sudo:  sudo grdctl --system status"
    fi
    [[ -f "$POLKIT_RULE" ]] && warn "Polkit workaround present: $POLKIT_RULE  (remove with --remove-polkit-fix when a fix ships)" \
                            || info "No polkit workaround installed"
    [[ -f "$LOGIND_DROPIN" ]] && ok "Lid-close is ignored on AC (logind drop-in present)" || info "Lid-close behaviour is the default"
    if have gsettings; then
        info "AC auto-suspend: $(gsettings get org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 2>/dev/null || echo n/a)"
    fi
    echo; exit 0
fi

# ----------------------------------------------------------------------------
# --undo-power / --remove-polkit-fix
# ----------------------------------------------------------------------------
if [[ "$MODE" == "undo" ]]; then
    step "Restoring sleep and lid behaviour"
    if [[ -f "$LOGIND_DROPIN" ]]; then
        sudo rm -f "$LOGIND_DROPIN" && sudo systemctl kill -s HUP systemd-logind && ok "Lid-close behaviour restored"
    else info "No lid drop-in found"; fi
    if [[ -f "$STATE_FILE" ]] && have gsettings; then
        # shellcheck disable=SC1090
        source "$STATE_FILE"
        [[ -n "${PREV_SLEEP_AC:-}" ]] && gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type "$PREV_SLEEP_AC" \
            && ok "Auto-suspend restored to $PREV_SLEEP_AC"
    else info "No saved auto-suspend value"; fi
    exit 0
fi
if [[ "$MODE" == "rmpolkit" ]]; then
    step "Removing the polkit workaround"
    if [[ -f "$POLKIT_RULE" ]]; then
        sudo rm -f "$POLKIT_RULE" && ok "Removed $POLKIT_RULE"
        sudo systemctl restart gnome-remote-desktop.service && ok "gnome-remote-desktop restarted"
        info "Test Remote Login again. If it is cancelled, the fix has not shipped yet; re-add with --polkit-fix."
    else info "No polkit workaround found at $POLKIT_RULE"; fi
    exit 0
fi

# ----------------------------------------------------------------------------
# Banner, role, policy check
# ----------------------------------------------------------------------------
echo
echo -e "${B}================================================================${N}"
echo -e "${B}  REMOTE ACCESS SETUP  ($DE)${N}"
echo -e "${B}================================================================${N}"

if [[ -z "$ROLE" ]]; then
    echo "What will this machine do?"
    echo "  1) server  - others connect TO this machine (keeps it awake, SSH + RDP)"
    echo "  2) client  - this machine connects to others"
    echo "  3) both    - recommended if the two machines may swap roles"
    read -r -p "Choose [3]: " r
    case "${r:-3}" in 1) ROLE=server ;; 2) ROLE=client ;; *) ROLE=both ;; esac
fi
info "Role: $ROLE"

echo
warn "Tailscale's free Personal plan is for non-commercial use. If this is a"
warn "company machine, check your employer's policy (and Tailscale's terms) first."
(( ASSUME_YES )) || ask "Continue?" Y || { info "Cancelled."; exit 0; }

(( DRY )) || { info "Checking sudo access..."; sudo -v || { err "sudo is required"; exit 1; }; }

# ----------------------------------------------------------------------------
# 1. Tailscale (every role)
# ----------------------------------------------------------------------------
step "1. Tailscale"
if ! have tailscale; then
    if [[ ! -f /etc/yum.repos.d/tailscale.repo ]]; then
        info "Adding the Tailscale repository"
        if dnf config-manager --help 2>&1 | grep -q addrepo; then
            act sudo dnf config-manager addrepo --from-repofile="$TS_REPO_URL" || { err "Could not add repo"; exit 1; }
        else
            act sudo dnf config-manager --add-repo "$TS_REPO_URL" || { err "Could not add repo"; exit 1; }
        fi
    fi
    act sudo dnf install -y tailscale || { err "Tailscale install failed"; exit 1; }
    ok "Tailscale installed"
else ok "Tailscale already installed"; fi

act sudo systemctl enable --now tailscaled && ok "tailscaled enabled and running"

if (( DRY )); then info "[dry-run] would run: sudo tailscale up"
elif ts_up; then ok "Already logged in: $(tailscale ip -4 | head -1)"
else
    info "Logging in. Open the link it prints and sign in with the SAME account on every machine."
    sudo tailscale up || { err "tailscale up failed"; exit 1; }
    ok "Connected: $(tailscale ip -4 | head -1)"
fi

# readable machine name
if [[ -z "$TS_NAME" ]] && (( ! ASSUME_YES )); then
    cur="$(hostname -s)"
    echo
    info "This machine appears on your Tailscale network as '$cur'."
    info "If both machines are called '$cur', give each a distinct name (e.g. fedora-home, fedora-work)."
    read -r -p "Tailscale name for this machine [keep $cur]: " TS_NAME
fi
if [[ -n "$TS_NAME" ]]; then
    TS_NAME="$(echo "$TS_NAME" | tr 'A-Z_' 'a-z-' | tr -cd 'a-z0-9-')"
    act sudo tailscale set --hostname="$TS_NAME" && ok "Tailscale name set to: $TS_NAME"
fi

# firewall
if systemctl is-active --quiet firewalld 2>/dev/null; then
    if ! sudo firewall-cmd --permanent --zone=trusted --query-interface=tailscale0 &>/dev/null; then
        act sudo firewall-cmd --permanent --zone=trusted --add-interface=tailscale0 \
            && act sudo firewall-cmd --reload && ok "tailscale0 added to the trusted firewall zone"
    else ok "Firewall already trusts tailscale0"; fi
else info "firewalld not active; nothing to open"; fi

# ----------------------------------------------------------------------------
# 2. Server role
# ----------------------------------------------------------------------------
if [[ "$ROLE" == server || "$ROLE" == both ]]; then
    step "2. Server: SSH"
    rpm -q openssh-server &>/dev/null || act sudo dnf install -y openssh-server
    act sudo systemctl enable --now sshd && ok "sshd enabled and running"

    step "3. Server: stay awake"
    mkdir -p "$STATE_DIR"
    if have gsettings && [[ "$DE" == gnome ]]; then
        if [[ ! -f "$STATE_FILE" ]]; then
            echo "PREV_SLEEP_AC=$(gsettings get org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 2>/dev/null | tr -d "'")" > "$STATE_FILE"
        fi
        act gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing' \
            && ok "No auto-suspend while plugged in"
    else
        info "Not GNOME: set 'never suspend on AC' in your Power settings manually."
    fi
    if ask "Ignore lid-close while plugged in / docked (so a closed laptop stays reachable)?" Y; then
        if (( DRY )); then echo "   [dry-run] write $LOGIND_DROPIN"; else
            sudo mkdir -p "$(dirname "$LOGIND_DROPIN")"
            printf '[Login]\nHandleLidSwitchExternalPower=ignore\nHandleLidSwitchDocked=ignore\n' | sudo tee "$LOGIND_DROPIN" >/dev/null
            sudo systemctl kill -s HUP systemd-logind && ok "Lid-close ignored on AC power (undo: --undo-power)"
        fi
    fi

    step "4. Server: RDP (graphical desktop)"
    if [[ "$DE" == gnome ]]; then
        rpm -q gnome-remote-desktop &>/dev/null || act sudo dnf install -y gnome-remote-desktop
        cat <<EOF
   Turn these on once, in the GUI (it sets the RDP usernames and passwords):
     Settings > System > Remote Desktop
       - Remote Login    (works after a reboot, nobody logged in)  -> port 3389
       - Desktop Sharing (continue the session already on screen)  -> port 3390
   Each has its OWN RDP username and password. They are NOT your Linux login.
   Remote Login then shows the normal login screen: sign in there with your
   Linux login (second step).
EOF
        if (( ! ASSUME_YES )) && (( ! DRY )); then
            read -r -p "Press Enter when done, and I will check the ports..." _
            listening 3389 && ok "3389 is listening" || warn "3389 not listening (Remote Login off?)"
            listening 3390 && ok "3390 is listening" || info "3390 not listening (Desktop Sharing off?)"
            sudo grdctl --system status 2>/dev/null | grep -E 'Status:|Username:' | sed 's/^/   /'
        fi

        step "4b. Server: Remote Login authorization fix (only if needed)"
        if [[ -f "$POLKIT_RULE" ]]; then
            ok "Polkit workaround already present ($POLKIT_RULE)"
        else
            seen=0; (( DRY )) || { polkit_error_seen && seen=1; }
            if [[ "$POLKIT" == "no" ]]; then
                info "Skipping the polkit fix (--no-polkit-fix)."
            elif [[ "$POLKIT" == "yes" ]] || { (( seen )) && (( ASSUME_YES )); }; then
                APPLY_POLKIT=1
            else
                if (( seen )); then
                    warn "The journal shows 'Not authorized for action ...manage-user-displays':"
                    warn "Remote Login is being refused by GDM. The workaround below should fix it."
                    ask "Add the narrow polkit rule for gnome-remote-desktop?" Y && APPLY_POLKIT=1
                else
                    info "No authorization error in the journal. Test Remote Login from the client first."
                    info "If it is cancelled right after login, re-run with --polkit-fix."
                fi
            fi
            if [[ "${APPLY_POLKIT:-0}" == 1 ]]; then
                if (( DRY )); then echo "   [dry-run] write $POLKIT_RULE"; else
                    sudo tee "$POLKIT_RULE" >/dev/null <<'RULE'
// Added by remote-access.sh. Lets ONLY the gnome-remote-desktop service ask GDM
// to create a remote display (needed for RDP "Remote Login" on affected GDM
// versions). Remove with: ./remote-access.sh --remove-polkit-fix
polkit.addRule(function(action, subject) {
    if (action.id == "org.gnome.displaymanager.displayfactory.manage-user-displays" &&
        subject.user == "gnome-remote-desktop" &&
        subject.system_unit == "gnome-remote-desktop.service") {
        return polkit.Result.YES;
    }
});
RULE
                    sudo systemctl restart gnome-remote-desktop.service
                    ok "Polkit workaround installed and gnome-remote-desktop restarted"
                    warn "Temporary: remove it once your distro ships a fix (--remove-polkit-fix)."
                fi
            fi
        fi
    elif [[ "$DE" == kde ]]; then
        act sudo dnf install -y krdp
        echo "   Plasma: System Settings > Remote Desktop, enable it and set a user/password (port 3389)."
        echo "   (KDE path is untested by this script.)"
    else
        info "Unknown desktop: set up your desktop's RDP/VNC sharing manually."
    fi
fi

# ----------------------------------------------------------------------------
# 3. Client role
# ----------------------------------------------------------------------------
if [[ "$ROLE" == client || "$ROLE" == both ]]; then
    step "5. Client: RDP viewers and helpers"
    if [[ "$DE" == kde ]]; then
        rpm -q remmina &>/dev/null || act sudo dnf install -y remmina
    else
        rpm -q gnome-connections &>/dev/null || act sudo dnf install -y gnome-connections
    fi
    have xfreerdp || have xfreerdp3 || act sudo dnf install -y freerdp   # command-line client with clear error messages
    have ssh || act sudo dnf install -y openssh-clients

    if ask "Add helper aliases (rpeers, rssh, rrdp) to ~/.bashrc.d/remote-aliases.sh?" Y; then
        if (( DRY )); then echo "   [dry-run] write $ALIAS_FILE"; else
            mkdir -p "$(dirname "$ALIAS_FILE")"
            cat > "$ALIAS_FILE" <<'ALIASES'
# Remote access helpers — generated by remote-access.sh
[[ -n "${CONTAINER_NAME:-}" || -f /.dockerenv ]] && return 0
alias rpeers='tailscale status'
# rssh <machine> [user]            — SSH to a Tailscale machine
rssh() { [[ -z "${1:-}" ]] && { echo "Usage: rssh <machine> [user]"; return 1; }; ssh "${2:-$USER}@$1"; }
# rrdp <machine> [port] [rdp-user] — RDP. 3389 = Remote Login, 3390 = Desktop Sharing.
#   The RDP user/password are the ones set in Settings > System > Remote Desktop.
rrdp() {
    local host="${1:-}" port="${2:-3389}" user="${3:-}"
    [[ -z "$host" ]] && { echo "Usage: rrdp <machine> [3389|3390] [rdp-user]"; return 1; }
    local fx; fx="$(command -v xfreerdp3 || command -v xfreerdp || true)"
    if [[ -n "$fx" ]]; then
        [[ -z "$user" ]] && read -r -p "RDP username for $host:$port: " user
        # /cert:tofu = trust the server's certificate on first use, warn if it changes
        "$fx" "/v:$host:$port" "/u:$user" /cert:tofu /dynamic-resolution +clipboard
    elif command -v remmina &>/dev/null; then
        remmina -c "rdp://$host:$port"
    elif command -v gnome-connections &>/dev/null; then
        echo "Opening GNOME Connections; if it does not prefill, add: $host  port $port"
        xdg-open "rdp://$host:$port" 2>/dev/null || gnome-connections &
    else
        echo "No RDP client found. Connect your RDP app to $host:$port"
    fi
}
ALIASES
            ok "Aliases written (open a new terminal, or: source ~/.bashrc)"
        fi
    fi
fi

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
step "Done"
ME="$(have tailscale && tailscale ip -4 2>/dev/null | head -1)"
MYNAME="$(have tailscale && tailscale status --self=true --peers=false 2>/dev/null | awk 'NR==1{print $2}')"
echo "  This machine: ${MYNAME:-?}  (${ME:-no address yet})"
[[ "$ROLE" == server || "$ROLE" == both ]] && echo "  Others can reach it with:  ssh $USER@${MYNAME:-<name>}   or RDP to ${MYNAME:-<name>}:3389 / :3390"
[[ "$ROLE" == client || "$ROLE" == both ]] && echo "  Connect to another machine: rpeers, then  rssh <name>  or  rrdp <name> [port] [rdp-user]"
echo
warn "Do these by hand in the Tailscale admin console (https://login.tailscale.com/admin/machines):"
echo "   - Machine menu > 'Disable key expiry' for EACH machine (else it drops off after ~180 days)."
echo "   - Turn on 2FA for the account you log in with."
echo "   - Both machines must be logged in with the SAME Tailscale account."
echo
info "Re-check any time:  ./remote-access.sh --status"
info "Test while both machines are in the same place, before you travel."
