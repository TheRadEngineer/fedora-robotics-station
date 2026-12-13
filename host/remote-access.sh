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
#   ./remote-access.sh --rdp-settings     # change RDP resolution / scaling only
#   ./remote-access.sh --ssh-keys <machine> [--user <name>]   # key login to another machine
#   ./remote-access.sh --harden-ssh       # THIS machine: keys only, no SSH passwords
#   ./remote-access.sh --unharden-ssh     # undo that
#   ./remote-access.sh --remove-watchdog  # remove the self-healing timer
#   Flags: --role server|client|both  --name <tailscale-name>  --yes
#          --dry-run  --polkit-fix  --no-polkit-fix
#          --resolution 1920x1080  --scale 100     (RDP viewer defaults)
#          --watchdog  --no-watchdog               (self-healing timer, server role)
#
# Helpers installed for the client role (open a new terminal after setup):
#   rpeers | rssh <m> | rrdp <m> [port] [user] | rcheck <m> | rsend <files> <m>[:dir] | rfetch <m>:<path> [dir]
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
RDP_CONF="$HOME/.config/remote-access/rdp.conf"
RES_ARG=""; SCALE_ARG=""; SSH_TARGET=""; SSH_USER=""; WATCHDOG="auto"
WD_BIN="${WD_BIN:-/usr/local/sbin/remote-access-watchdog}"
WD_SERVICE="${WD_SERVICE:-/etc/systemd/system/remote-access-watchdog.service}"
WD_TIMER="${WD_TIMER:-/etc/systemd/system/remote-access-watchdog.timer}"
SSHD_DROPIN="${SSHD_DROPIN:-/etc/ssh/sshd_config.d/40-remote-access.conf}"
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
        --resolution) RES_ARG="${2:-}"; shift ;;
        --scale)      SCALE_ARG="${2:-}"; shift ;;
        --rdp-settings) MODE="rdpset" ;;
        --ssh-keys)   MODE="sshkeys"; SSH_TARGET="${2:-}"; shift ;;
        --user)       SSH_USER="${2:-}"; shift ;;
        --harden-ssh)   MODE="harden" ;;
        --unharden-ssh) MODE="unharden" ;;
        --remove-watchdog) MODE="rmwatchdog" ;;
        --watchdog)    WATCHDOG="yes" ;;
        --no-watchdog) WATCHDOG="no" ;;
        --status)     MODE="status" ;;
        --undo-power) MODE="undo" ;;
        --remove-polkit-fix) MODE="rmpolkit" ;;
        -h|--help)    sed -n '2,40p' "$0"; exit 0 ;;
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
# Resolution + scaling used by the rrdp helper. Defaults: 1920x1080 at 100%.
# Saved to ~/.config/remote-access/rdp.conf and read each time rrdp runs, so
# changing it later never needs the script's aliases to be regenerated.
configure_rdp() {
    local res="1920x1080" scale="100" in_res in_scale
    if [[ -f "$RDP_CONF" ]]; then
        # shellcheck disable=SC1090
        source "$RDP_CONF"; res="${RRDP_SIZE:-$res}"; scale="${RRDP_SCALE:-$scale}"
    fi
    [[ -n "$RES_ARG"   ]] && res="$RES_ARG"
    [[ -n "$SCALE_ARG" ]] && scale="$SCALE_ARG"
    if (( ! ASSUME_YES )) && [[ -z "$RES_ARG" || -z "$SCALE_ARG" ]]; then
        echo
        info "RDP viewer settings (used by 'rrdp' when this machine connects to another)."
        info "Common sizes: 1920x1080, 2560x1440, 1366x768, 3840x2160"
        if [[ -z "$RES_ARG" ]]; then
            read -r -p "Resolution WxH [$res]: " in_res; res="${in_res:-$res}"
        fi
        if [[ -z "$SCALE_ARG" ]]; then
            read -r -p "Scaling percent (100, 125, 150, 200) [$scale]: " in_scale; scale="${in_scale:-$scale}"
        fi
    fi
    if [[ ! "$res" =~ ^[0-9]{3,5}x[0-9]{3,5}$ ]]; then
        warn "'$res' is not a valid WxH size; using 1920x1080"; res="1920x1080"
    fi
    if [[ ! "$scale" =~ ^[0-9]{2,3}$ ]] || (( scale < 100 || scale > 500 )); then
        warn "'$scale' is not a valid percentage (100-500); using 100"; scale="100"
    fi
    if (( DRY )); then echo "   [dry-run] write $RDP_CONF ($res at $scale%)"; return 0; fi
    mkdir -p "$(dirname "$RDP_CONF")"
    printf 'RRDP_SIZE=%s\nRRDP_SCALE=%s\n' "$res" "$scale" > "$RDP_CONF"
    ok "RDP viewer defaults saved: $res at $scale%  ($RDP_CONF)"
}
install_watchdog() {
    if (( DRY )); then echo "   [dry-run] install $WD_BIN + remote-access-watchdog.service/.timer"; return 0; fi
    sudo tee "$WD_BIN" >/dev/null <<'WDSCRIPT'
#!/bin/bash
# Installed by remote-access.sh. Runs every 5 minutes; restarts Tailscale or
# sshd when they are down. It never logs you in or changes any settings.
log() { logger -t remote-access-watchdog "$*"; }
if systemctl is-enabled --quiet tailscaled 2>/dev/null && ! systemctl is-active --quiet tailscaled; then
    log "tailscaled was down; restarting"; systemctl restart tailscaled
else
    state="$(tailscale status --json 2>/dev/null | grep -m1 '"BackendState"' | sed 's/.*: *"\(.*\)".*/\1/')"
    case "$state" in
        Running|"") ;;                       # fine, or cannot tell: leave alone
        NeedsLogin|NeedsMachineAuth) log "Tailscale state $state: needs a login (sudo tailscale up) or admin approval" ;;
        Stopped) log "Tailscale is stopped (tailscale down?); leaving it" ;;
        *) log "Tailscale state $state; restarting tailscaled"; systemctl restart tailscaled ;;
    esac
fi
if systemctl is-enabled --quiet sshd 2>/dev/null && ! systemctl is-active --quiet sshd; then
    log "sshd was down; restarting"; systemctl restart sshd
fi
exit 0
WDSCRIPT
    sudo chmod 755 "$WD_BIN"
    sudo tee "$WD_SERVICE" >/dev/null <<'EOF'
[Unit]
Description=Remote access watchdog (Tailscale + sshd)

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/remote-access-watchdog
EOF
    sudo tee "$WD_TIMER" >/dev/null <<'EOF'
[Unit]
Description=Run the remote access watchdog every 5 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF
    sudo systemctl daemon-reload
    sudo systemctl enable --now remote-access-watchdog.timer && ok "Watchdog timer enabled (every 5 min). Log: journalctl -t remote-access-watchdog"
}

remove_watchdog() {
    sudo systemctl disable --now remote-access-watchdog.timer 2>/dev/null
    sudo rm -f "$WD_BIN" "$WD_SERVICE" "$WD_TIMER"
    sudo systemctl daemon-reload
    ok "Watchdog removed"
}

setup_ssh_keys() {
    local target="$SSH_TARGET" user="${SSH_USER:-$USER}" key="$HOME/.ssh/id_ed25519"
    [[ -z "$target" ]] && { err "Usage: ./remote-access.sh --ssh-keys <machine> [--user <name>]"; exit 1; }
    have ssh-keygen || act sudo dnf install -y openssh-clients
    mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
    if [[ ! -f "$key" ]]; then
        info "No SSH key yet. Creating $key (you will be asked for a passphrase)."
        act ssh-keygen -t ed25519 -f "$key" -C "$USER@$(hostname -s)" || { err "Key creation failed"; exit 1; }
    else ok "Using existing key $key"; fi
    info "Copying the key to $user@$target (asks that account's password once)."
    act ssh-copy-id -i "$key.pub" "$user@$target" || { err "ssh-copy-id failed. Is $target on, and is sshd running there?"; exit 1; }
    if (( DRY )); then return 0; fi
    if ssh -o BatchMode=yes -o PasswordAuthentication=no -o ConnectTimeout=8 "$user@$target" true 2>/dev/null; then
        ok "Key login to $user@$target works"
        info "On $target you can now run:  ./remote-access.sh --harden-ssh   (keys only, no SSH passwords)"
    else
        warn "Key login could not be confirmed. If the key has a passphrase, load it first:  ssh-add"
    fi
}

harden_ssh() {
    if [[ ! -s "$HOME/.ssh/authorized_keys" ]]; then
        err "~/.ssh/authorized_keys is empty for $USER. Disabling passwords now would lock you out."
        err "From the OTHER machine run:  ./remote-access.sh --ssh-keys $(hostname -s) --user $USER"
        exit 1
    fi
    warn "This turns OFF password login for SSH on this machine. Only key logins will work."
    warn "Keep this terminal open, and test a key login from another one BEFORE you close it."
    warn "Only your key in ~/.ssh/authorized_keys is checked here; other users' keys are not."
    (( ASSUME_YES )) || ask "Disable SSH password login?" N || { info "Cancelled."; exit 0; }
    if (( DRY )); then echo "   [dry-run] write $SSHD_DROPIN"; exit 0; fi
    sudo mkdir -p "$(dirname "$SSHD_DROPIN")"
    printf '# Added by remote-access.sh (undo: --unharden-ssh)\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' | sudo tee "$SSHD_DROPIN" >/dev/null
    if sudo sshd -t 2>/dev/null; then
        sudo systemctl reload sshd && ok "SSH password login disabled (keys only). Test from another terminal now."
    else
        sudo rm -f "$SSHD_DROPIN"; err "sshd rejected the config; change reverted. Nothing was changed."; exit 1
    fi
}

unharden_ssh() {
    if [[ -f "$SSHD_DROPIN" ]]; then
        sudo rm -f "$SSHD_DROPIN" && sudo systemctl reload sshd && ok "SSH password login restored"
    else info "No SSH hardening found ($SSHD_DROPIN)"; fi
}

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
    systemctl is-active --quiet remote-access-watchdog.timer 2>/dev/null && ok "Watchdog timer active (restarts Tailscale/sshd if down)" || info "Watchdog timer not installed"
    [[ -f "$SSHD_DROPIN" ]] && ok "SSH is keys-only (password login disabled)" || info "SSH password login is allowed"
    [[ -f "$POLKIT_RULE" ]] && warn "Polkit workaround present: $POLKIT_RULE  (remove with --remove-polkit-fix when a fix ships)" \
                            || info "No polkit workaround installed"
    if [[ -f "$RDP_CONF" ]]; then
        # shellcheck disable=SC1090
        ( source "$RDP_CONF"; info "RDP viewer defaults: ${RRDP_SIZE:-1920x1080} at ${RRDP_SCALE:-100}%" )
    else info "RDP viewer defaults: 1920x1080 at 100% (not customised)"; fi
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

if [[ "$MODE" == "sshkeys" ]]; then step "SSH key login to ${SSH_TARGET:-?}"; setup_ssh_keys; exit 0; fi
if [[ "$MODE" == "harden" ]]; then step "SSH: keys only"; harden_ssh; exit 0; fi
if [[ "$MODE" == "unharden" ]]; then step "SSH: restore password login"; unharden_ssh; exit 0; fi
if [[ "$MODE" == "rmwatchdog" ]]; then step "Removing the watchdog"; remove_watchdog; exit 0; fi
if [[ "$MODE" == "rdpset" ]]; then
    step "RDP viewer settings"
    configure_rdp
    info "Takes effect the next time you run: rrdp <machine>"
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

    step "3b. Server: self-healing watchdog"
    if [[ "$WATCHDOG" == "no" ]]; then info "Skipping the watchdog (--no-watchdog)."
    elif [[ "$WATCHDOG" == "yes" ]] || ask "Install a timer that restarts Tailscale/sshd if they stop (every 5 min)?" Y; then
        install_watchdog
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

    configure_rdp

    if ask "Add helper aliases (rpeers, rssh, rrdp, rcheck, rsend, rfetch) to ~/.bashrc.d/remote-aliases.sh?" Y; then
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
#   Resolution/scaling: ~/.config/remote-access/rdp.conf (change: remote-access.sh --rdp-settings),
#   or per call:  RRDP_SIZE=2560x1440 RRDP_SCALE=150 rrdp <machine>
rrdp() {
    local host="${1:-}" port="${2:-3389}" user="${3:-}"
    local _conf="$HOME/.config/remote-access/rdp.conf"
    local _size="${RRDP_SIZE:-}" _scale="${RRDP_SCALE:-}"   # per-call override wins
    if [[ -f "$_conf" ]]; then   # read without sourcing, so no shell variables leak
        [[ -z "$_size"  ]] && _size="$(sed -n 's/^RRDP_SIZE=//p' "$_conf" | head -1)"
        [[ -z "$_scale" ]] && _scale="$(sed -n 's/^RRDP_SCALE=//p' "$_conf" | head -1)"
    fi
    _size="${_size:-1920x1080}"; _scale="${_scale:-100}"
    [[ -z "$host" ]] && { echo "Usage: rrdp <machine> [3389|3390] [rdp-user]"; return 1; }
    local fx; fx="$(command -v xfreerdp3 || command -v xfreerdp || true)"
    if [[ -n "$fx" ]]; then
        [[ -z "$user" ]] && read -r -p "RDP username for $host:$port: " user
        # /cert:tofu = trust the server's certificate on first use, warn if it changes
        "$fx" "/v:$host:$port" "/u:$user" /cert:tofu "/size:$_size" "/scale-desktop:$_scale" /dynamic-resolution +clipboard
    elif command -v remmina &>/dev/null; then
        remmina -c "rdp://$host:$port"
    elif command -v gnome-connections &>/dev/null; then
        echo "Opening GNOME Connections; if it does not prefill, add: $host  port $port"
        xdg-open "rdp://$host:$port" 2>/dev/null || gnome-connections &
    else
        echo "No RDP client found. Connect your RDP app to $host:$port"
    fi
}
# rcheck <machine> [user] — is the other machine reachable, and how? (Tailscale, SSH, RDP ports)
rcheck() {
    local host="${1:-}" user="${2:-$USER}" out p
    [[ -z "$host" ]] && { echo "Usage: rcheck <machine> [user]"; return 1; }
    echo "Checking $host ..."
    out="$(tailscale ping --c 3 --timeout 3s "$host" 2>&1)"
    if echo "$out" | grep -q '^pong'; then
        if echo "$out" | grep -q 'via DERP'; then echo "  [ok] Tailscale: reachable, but RELAYED (works, slower)"
        else echo "  [ok] Tailscale: reachable, direct connection"; fi
        echo "$out" | grep '^pong' | tail -1 | sed 's/^/        /'
    else
        echo "  [!!] Tailscale: no reply. Is $host on, awake, and logged into the same account? (rpeers)"
        echo "$out" | tail -2 | sed 's/^/        /'; return 1
    fi
    for p in "22:SSH" "3389:RDP Remote Login" "3390:RDP Desktop Sharing"; do
        if timeout 4 bash -c "</dev/tcp/$host/${p%%:*}" 2>/dev/null; then echo "  [ok] port ${p%%:*}  (${p#*:})"
        else echo "  [!!] port ${p%%:*}  (${p#*:}) closed. Service off, or sharing not enabled there"; fi
    done
    if timeout 8 ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new "$user@$host" true 2>/dev/null; then
        echo "  [ok] SSH key login works"
    else echo "  [--] SSH key login not set up (password login may still work). Set up: remote-access.sh --ssh-keys $host"; fi
}
# rsend <file|dir>... <machine>[:dir] — copy TO another machine (rsync over SSH; resumable)
rsend() {
    [[ $# -lt 2 ]] && { echo "Usage: rsend <file|dir>... <machine>[:remote-dir]"; return 1; }
    local dest="${!#}"; local srcs=("${@:1:$#-1}")
    [[ "$dest" == *:* ]] || dest="$dest:"
    if command -v rsync &>/dev/null; then rsync -avh --partial --progress -e ssh "${srcs[@]}" "$dest"
    else scp -r "${srcs[@]}" "$dest"; fi
}
# rfetch <machine>:<path>... [local-dir] — copy FROM another machine
rfetch() {
    [[ $# -lt 1 ]] && { echo "Usage: rfetch <machine>:<path>... [local-dir]"; return 1; }
    local dest="." srcs=("$@")
    if [[ $# -ge 2 && "${!#}" != *:* ]]; then dest="${!#}"; srcs=("${@:1:$#-1}"); fi
    if command -v rsync &>/dev/null; then rsync -avh --partial --progress -e ssh "${srcs[@]}" "$dest"
    else scp -r "${srcs[@]}" "$dest"; fi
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
[[ "$ROLE" == client || "$ROLE" == both ]] && echo "  Connect to another machine: rpeers, rcheck <name>, then  rssh <name>  or  rrdp <name> [port] [rdp-user]"
[[ "$ROLE" == client || "$ROLE" == both ]] && echo "  Copy files: rsend <files> <name>:<dir>   rfetch <name>:<path> [dir]"
[[ "$ROLE" == client || "$ROLE" == both ]] && echo "  Key logins (no passwords): ./remote-access.sh --ssh-keys <name>"
[[ "$ROLE" == client || "$ROLE" == both ]] && echo "  RDP viewer size/scale can be changed any time: ./remote-access.sh --rdp-settings"
echo
warn "Do these by hand in the Tailscale admin console (https://login.tailscale.com/admin/machines):"
echo "   - Machine menu > 'Disable key expiry' for EACH machine (else it drops off after ~180 days)."
echo "   - Turn on 2FA for the account you log in with."
echo "   - Both machines must be logged in with the SAME Tailscale account."
echo
info "Re-check any time:  ./remote-access.sh --status"
info "Test while both machines are in the same place, before you travel."
