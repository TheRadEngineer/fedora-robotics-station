#!/usr/bin/env bash
# =============================================================================
# setup.sh — one entry point for the whole host setup (robotics-workstation/host)
#
# Shows every script in the recommended order, remembers which ones you have
# already run, and runs the ones you pick. It only launches the existing
# scripts (each one is still interactive and can be run by itself).
#
# Usage:
#   ./setup.sh               menu: pick stages by number
#   ./setup.sh --list        show the stages and what is done
#   ./setup.sh 2 4           run stages 2 and 4 directly
#   ./setup.sh --all         run every recommended stage that is not done yet
#   ./setup.sh --force ...   run stages even if they are marked done
#   ./setup.sh --reset       forget what is marked done
#   ./setup.sh --help
#
# "Done" means the script finished without an error, not that you answered
# every prompt. Re-running a stage is safe; every script skips finished work.
# Run as your normal user, not root.
# =============================================================================
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${SETUP_STATE_DIR:-$HOME/.local/state/fedora-robotics-station}"

if [[ -t 1 ]]; then
    B=$'\e[1m'; N=$'\e[0m'; R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; BL=$'\e[34m'; C=$'\e[36m'; D=$'\e[2m'
else B=""; N=""; R=""; G=""; Y=""; BL=""; C=""; D=""; fi
info() { echo -e "${BL}${B}[INFO]${N}  $*"; }
ok()   { echo -e "${G}${B}[ OK ]${N}  $*"; }
warn() { echo -e "${Y}${B}[WARN]${N}  $*"; }
err()  { echo -e "${R}${B}[FAIL]${N}  $*"; }

# id | title | command (relative to this folder) | kind | note
#   kind: rec = recommended, opt = optional
#   note starting with "REBOOT:" stops the queue so you can reboot before continuing
STAGES=(
  "debloat|Remove preinstalled apps you do not want|0-debloat.sh|rec|Run first, right after installing Fedora."
  "host|Host setup: NVIDIA, ASUS, Docker, tools, VS Code, GNOME extras|1-host-setup.sh|rec|REBOOT: it may need reboots itself; re-run it until it finishes."
  "font|JetBrains Mono as the system font (GNOME + KDE)|install-jetbrains-font.sh|rec|Needs the JetBrainsMono zip next to the script."
  "aliases|Shell aliases (git, docker, ROS, ssh helpers)|setup-aliases.sh|rec|Writes ~/.bashrc.d/host-aliases.sh"
  "ssh|GitHub SSH keys + git profiles + robot SSH|ssh-manager.sh setup|rec|Interactive: asks for emails and names."
  "remote|Remote access: Tailscale, SSH, RDP, helpers|remote-access.sh|rec|Use the same Tailscale account on every machine."
  "claude|Claude Code: CLI, safe settings, VS Code extension|install-claude-code.sh|opt|Asks what to set up. Sign in afterwards by running: claude"
  "zen|Replace Firefox with Zen Browser|remove-firefox-install-zen.sh|opt|Best on a fresh install; backs up your profile first."
  "lazyvim|Neovim + LazyVim|install-lazyvim.sh|opt|Optional; you decided against it on the host."
  "survey|Desktop environment survey (diagnostic only)|de-survey.sh|opt|Read-only report."
)

FORCE=0; ALL=0; MODE="menu"; PICKS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --list|-l)  MODE="list" ;;
        --all)      ALL=1; MODE="run" ;;
        --force|-f) FORCE=1 ;;
        --reset)    MODE="reset" ;;
        -h|--help)  sed -n '2,22p' "$0"; exit 0 ;;
        [0-9]*)     PICKS+=("$1"); MODE="run" ;;
        *) err "Unknown argument: $1"; exit 1 ;;
    esac
    shift
done
[[ $EUID -eq 0 ]] && { err "Run as your normal user (the scripts use sudo where needed), not root."; exit 1; }

field() { local IFS='|'; local -a a=($1); echo "${a[$2]}"; }   # field "<stage>" <index>
is_done() { [[ -f "$STATE_DIR/$1.done" ]]; }
mark_done() { mkdir -p "$STATE_DIR"; date +%FT%T > "$STATE_DIR/$1.done"; }

script_path() {   # first word of the command, resolved in this folder
    local cmd="$1"; echo "$DIR/${cmd%% *}"
}

list_stages() {
    echo
    echo -e "${B}robotics-workstation / host — stages${N}"
    echo
    local i=0 s id title cmd kind note mark tag
    for s in "${STAGES[@]}"; do
        i=$((i+1))
        id="$(field "$s" 0)"; title="$(field "$s" 1)"; cmd="$(field "$s" 2)"; kind="$(field "$s" 3)"; note="$(field "$s" 4)"
        if is_done "$id"; then mark="${G}[done]${N}"; else mark="[    ]"; fi
        tag=""; [[ "$kind" == opt ]] && tag="${D} (optional)${N}"
        [[ -f "$(script_path "$cmd")" ]] || tag="$tag ${R}(script missing)${N}"
        printf '  %2d) %b %s%b\n' "$i" "$mark" "$title" "$tag"
        printf '      %b%s%b\n' "$D" "${note#REBOOT: }" "$N"
    done
    echo
}

run_stage() {   # run_stage <index 1-based>
    local idx="$1" s id title cmd note path
    s="${STAGES[$((idx-1))]:-}"
    [[ -z "$s" ]] && { err "No stage number $idx"; return 2; }
    id="$(field "$s" 0)"; title="$(field "$s" 1)"; cmd="$(field "$s" 2)"; note="$(field "$s" 4)"
    path="$(script_path "$cmd")"
    if [[ ! -f "$path" ]]; then err "Script not found: ${cmd%% *} (expected in $DIR)"; return 2; fi
    if is_done "$id" && (( ! FORCE )); then info "Skipping $idx) $title (already done; use --force to re-run)"; return 0; fi

    echo; echo -e "${B}${C}================================================================${N}"
    echo -e "${B}${C}  $idx) $title${N}"
    echo -e "${B}${C}================================================================${N}"
    # run the script with its arguments; word-splitting of $cmd's args is intended
    # shellcheck disable=SC2086
    ( cd "$DIR" && bash "$path" ${cmd#"${cmd%% *}"} )
    local rc=$?
    if (( rc == 0 )); then
        mark_done "$id"; ok "$title: finished"
        [[ "$note" == REBOOT:* ]] && return 10    # signal: pause the queue
        return 0
    fi
    err "$title: exited with code $rc"
    return 1
}

run_list() {   # run_list <index>...
    local i rc
    for i in "$@"; do
        run_stage "$i"; rc=$?
        if (( rc == 10 )); then
            warn "Reboot if the stage asked you to (NVIDIA/kernel), then run ./setup.sh again to continue."
            return 0
        elif (( rc != 0 )); then
            read -r -p "Continue with the remaining stages? [y/N] " a
            [[ "$a" =~ ^[Yy]$ ]] || return 1
        fi
    done
}

case "$MODE" in
    list)  list_stages; exit 0 ;;
    reset) rm -rf "$STATE_DIR"; ok "Forgot all 'done' marks ($STATE_DIR)"; exit 0 ;;
    run)
        if (( ALL )); then
            PICKS=(); i=0
            for s in "${STAGES[@]}"; do i=$((i+1)); [[ "$(field "$s" 3)" == rec ]] && PICKS+=("$i"); done
        fi
        run_list "${PICKS[@]}"; exit $? ;;
    menu)
        list_stages
        echo "Type stage numbers to run (e.g. '2 4'), 'a' for all recommended, or 'q' to quit."
        read -r -p "> " ans
        case "$ans" in
            q|Q|"") exit 0 ;;
            a|A) PICKS=(); i=0; for s in "${STAGES[@]}"; do i=$((i+1)); [[ "$(field "$s" 3)" == rec ]] && PICKS+=("$i"); done ;;
            *) read -r -a PICKS <<< "$ans" ;;
        esac
        for p in "${PICKS[@]}"; do [[ "$p" =~ ^[0-9]+$ ]] || { err "'$p' is not a stage number"; exit 1; }; done
        run_list "${PICKS[@]}"; exit $? ;;
esac
