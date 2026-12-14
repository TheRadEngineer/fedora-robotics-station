#!/usr/bin/env bash
# =============================================================================
# install-claude-code.sh — Claude Code on the host (Fedora and Ubuntu/Debian,
# GNOME or KDE). Install, configure, check, update and remove.
# Lives at: robotics-workstation/host/install-claude-code.sh
#
#   ./install-claude-code.sh                 interactive: asks what to set up
#   ./install-claude-code.sh --yes           defaults, no questions
#   ./install-claude-code.sh --status        what is installed and configured
#   ./install-claude-code.sh --uninstall     remove Claude Code (--purge also removes ~/.claude, after a backup)
#   ./install-claude-code.sh --dry-run       show what would happen, change nothing
#
# Install options
#   --method native|package   native = official installer, per user, updates itself (default)
#                             package = signed apt / dnf repository, system-wide, updated by your system upgrade
#   --channel stable|latest   stable = about a week behind, skips bad releases (default); latest = newest
#   --version X.Y.Z           pin an exact version (native only)
# Extras (each asked about when not given; --yes uses the default shown)
#   --vscode  / --no-vscode   VS Code extension, when `code` exists                          (default: on)
#   --config  / --no-config   ~/.claude/settings.json (safe defaults) and a starter CLAUDE.md (default: on)
#   --statusline              status line: model, folder, git branch, context %                      (default: off)
#   --desktop                 Claude Desktop app (Ubuntu/Debian only, beta)                  (default: off)
#
# Safe to re-run. It never overwrites your settings: new keys are added, existing ones are kept,
# and settings.json is backed up first. Run as your normal user (sudo is used where needed).
# Signing in is the one step it cannot do for you: run `claude` afterwards.
# =============================================================================
set -uo pipefail

# ---- output -------------------------------------------------------------------
if [[ -t 1 ]]; then B=$'\e[1m'; N=$'\e[0m'; G=$'\e[32m'; Y=$'\e[33m'; BL=$'\e[34m'; R=$'\e[31m'
else B=""; N=""; G=""; Y=""; BL=""; R=""; fi
info() { echo -e "${BL}${B}[INFO]${N}  $*"; }
ok()   { echo -e "${G}${B}[ OK ]${N}  $*"; }
warn() { echo -e "${Y}${B}[WARN]${N}  $*"; }
err()  { echo -e "${R}${B}[FAIL]${N}  $*" >&2; }
step() { echo; echo -e "${B}== $* ==${N}"; }
die()  { err "$*"; exit 1; }

# ---- options ------------------------------------------------------------------
METHOD=""; CHANNEL=""; PIN_VERSION=""
VSCODE=""; CONFIG=""; STATUSLINE=""; DESKTOP=""
YES=0; DRY=0; ACTION="install"; PURGE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --method)       METHOD="${2:-}"; shift ;;
        --channel)      CHANNEL="${2:-}"; shift ;;
        --version)      PIN_VERSION="${2:-}"; shift ;;
        --vscode)       VSCODE=1 ;;    --no-vscode)  VSCODE=0 ;;
        --config)       CONFIG=1 ;;    --no-config)  CONFIG=0 ;;
        --statusline)   STATUSLINE=1 ;;
        --desktop)      DESKTOP=1 ;;
        --yes|-y)       YES=1 ;;
        --dry-run)      DRY=1 ;;
        --status)       ACTION="status" ;;
        --uninstall)    ACTION="uninstall" ;;
        --purge)        PURGE=1 ;;
        -h|--help)      awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
        *)              die "Unknown option: $1 (see --help)" ;;
    esac
    shift
done
[[ -z "$METHOD"  || "$METHOD"  =~ ^(native|package)$ ]] || die "--method must be native or package"
[[ -z "$CHANNEL" || "$CHANNEL" =~ ^(stable|latest)$  ]] || die "--channel must be stable or latest"
[[ -z "$PIN_VERSION" || "$PIN_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--version must look like 2.1.89"
[[ "$EUID" -ne 0 ]] || die "Run as your normal user, not root (sudo is used where needed)."

# ---- helpers ------------------------------------------------------------------
TMPS=()
mktmp() { local d; d="$(mktemp -d)"; TMPS+=("$d"); printf -v "$1" %s "$d"; }   # mktmp VAR (no subshell, so cleanup sees it)
trap 'for d in "${TMPS[@]:-}"; do [[ -n "$d" ]] && rm -rf "$d"; done' EXIT

run() { if (( DRY )); then echo "   [dry-run] $*"; return 0; fi; "$@"; }

# ask "question" default(Y|N) -> 0 for yes. With --yes or no terminal: the default.
ask() {
    local q="$1" def="$2" a hint="[y/N]"
    [[ "$def" == Y ]] && hint="[Y/n]"
    if (( YES )) || [[ ! -t 0 ]]; then [[ "$def" == Y ]]; return; fi
    read -r -p "$q $hint " a || a=""
    [[ -z "$a" ]] && a="$def"
    [[ "$a" =~ ^[Yy] ]]
}

# resolve_flag VAR "question" default
resolve_flag() {
    local var="$1" q="$2" def="$3"
    [[ -n "${!var}" ]] && return 0
    if ask "$q" "$def"; then printf -v "$var" 1; else printf -v "$var" 0; fi
}

# ---- system -------------------------------------------------------------------
OS_ID=""; OS_LIKE=""; OS_NAME="this system"; FAMILY="other"
OSREL="${CLAUDE_OS_RELEASE:-/etc/os-release}"   # overridable for tests
if [[ -r "$OSREL" ]]; then
    # source it in a subshell: os-release defines VERSION, NAME, ID ... which must not overwrite our variables
    { IFS= read -r OS_ID; IFS= read -r OS_LIKE; IFS= read -r OS_NAME; } < <(
        . "$OSREL"; printf '%s\n' "${ID:-}" "${ID_LIKE:-}" "${PRETTY_NAME:-${ID:-this system}}")
fi
case " $OS_ID $OS_LIKE " in
    *" fedora "*|*" rhel "*|*" centos "*) FAMILY="fedora" ;;
    *" debian "*|*" ubuntu "*)            FAMILY="debian" ;;
esac
ARCH="$(uname -m)"
DE="${XDG_CURRENT_DESKTOP:-unknown}"

pkg_install() {   # pkg_install pkg...
    case "$FAMILY" in
        fedora) run sudo dnf install -y "$@" ;;
        debian) run sudo apt-get install -y "$@" ;;
        *)      warn "Unknown distribution: install these yourself: $*"; return 1 ;;
    esac
}
need_sudo() { (( DRY )) && return 0; sudo -v || die "sudo is needed for this step"; }

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
LOCAL_BIN="$HOME/.local/bin"
CLAUDE_HOME="$HOME/.claude"
SETTINGS="${CLAUDE_SETTINGS:-$CLAUDE_HOME/settings.json}"
RPM_REPO=/etc/yum.repos.d/claude-code.repo
APT_LIST=/etc/apt/sources.list.d/claude-code.list
APT_KEY=/etc/apt/keyrings/claude-code.asc
DESKTOP_LIST=/etc/apt/sources.list.d/claude-desktop.list
FPR="31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
KEY_URL=https://downloads.claude.ai/keys/claude-code.asc

# which install is present: native | package | npm | none
detect_install() {
    local found=()
    [[ -e "$LOCAL_BIN/claude" || -d "$HOME/.local/share/claude" ]] && found+=(native)
    if [[ "$FAMILY" == fedora ]] && rpm -q claude-code &>/dev/null; then found+=(package)
    elif [[ "$FAMILY" == debian ]] && dpkg -s claude-code &>/dev/null 2>&1; then found+=(package); fi
    command -v npm &>/dev/null && npm ls -g --depth=0 @anthropic-ai/claude-code 2>/dev/null | grep -q claude-code && found+=(npm)
    echo "${found[*]:-none}"
}

claude_bin() { command -v claude 2>/dev/null || { [[ -x "$LOCAL_BIN/claude" ]] && echo "$LOCAL_BIN/claude"; } || true; }

# fingerprint of the first key in an armored/binary key file
key_fpr() { gpg --show-keys --with-colons "$1" 2>/dev/null | awk -F: '/^fpr/{print $10; exit}'; }

# download_key <url> <dest-tmpfile>; verifies the Anthropic fingerprint
fetch_verified_key() {
    local url="$1" out="$2" got
    command -v gpg &>/dev/null || pkg_install "$([[ $FAMILY == fedora ]] && echo gnupg2 || echo gnupg)" >/dev/null || true
    curl -fsSL "$url" -o "$out" || { err "Could not download the signing key from $url"; return 1; }
    got="$(key_fpr "$out")"
    if [[ "$got" != "$FPR" ]]; then
        err "Signing key fingerprint is '$got', expected $FPR. Not trusting it."
        return 1
    fi
    ok "Signing key fingerprint matches Anthropic's ($FPR)"
}

# ===========================================================================
# status
# ===========================================================================
do_status() {
    step "Claude Code status"
    echo "System:        $OS_NAME ($ARCH), desktop: $DE"
    local inst bin; inst="$(detect_install)"; bin="$(claude_bin)"
    echo "Install type:  $inst"
    if [[ -n "$bin" ]]; then
        echo "Binary:        $bin"
        echo "Version:       $("$bin" --version 2>/dev/null || echo 'cannot run')"
    else
        echo "Binary:        not found"
    fi
    [[ "$inst" == *" "* ]] && warn "More than one install found ($inst). Keep one: ./install-claude-code.sh --uninstall"
    if [[ -f "$RPM_REPO" ]]; then echo "dnf repo:      $(grep -o 'rpm/[a-z]*' "$RPM_REPO" | head -1)"; fi
    if [[ -f "$APT_LIST" ]]; then echo "apt repo:      $(grep -o 'apt/[a-z]*' "$APT_LIST" | head -1)"; fi
    echo "Settings:      $([[ -f "$SETTINGS" ]] && echo "$SETTINGS" || echo 'none')"
    echo "CLAUDE.md:     $([[ -f "$CLAUDE_HOME/CLAUDE.md" ]] && echo "$CLAUDE_HOME/CLAUDE.md" || echo 'none')"
    echo "Status line:   $([[ -x "$CLAUDE_HOME/statusline.sh" ]] && echo yes || echo no)"
    local dep; for dep in rg jq git gh python3; do
        printf '  %-8s %s\n' "$dep" "$(command -v "$dep" &>/dev/null && echo present || echo missing)"
    done
    if command -v code &>/dev/null; then
        echo "VS Code ext.:  $(code --list-extensions 2>/dev/null | grep -qix 'anthropic.claude-code' && echo installed || echo 'not installed')"
    else echo "VS Code ext.:  (VS Code not installed)"; fi
    if [[ "$FAMILY" == debian ]]; then echo "Desktop app:   $(dpkg -s claude-desktop &>/dev/null && echo installed || echo 'not installed')"; fi
    if [[ -n "$bin" ]]; then
        echo; info "claude doctor:"; timeout 60 "$bin" doctor 2>&1 | sed 's/^/   /' || true
    fi
}

# ===========================================================================
# uninstall
# ===========================================================================
do_uninstall() {
    step "Uninstall Claude Code"
    local inst; inst="$(detect_install)"
    [[ "$inst" == none ]] && info "No Claude Code install found."
    (( YES )) || ask "Remove Claude Code ($inst) from this machine?" N || die "Cancelled, nothing changed."

    if [[ "$inst" == *native* ]]; then
        run rm -f "$LOCAL_BIN/claude"; run rm -rf "$HOME/.local/share/claude"; ok "Removed the native install"
    fi
    if [[ "$inst" == *package* ]]; then
        need_sudo
        if [[ "$FAMILY" == fedora ]]; then run sudo dnf remove -y claude-code; run sudo rm -f "$RPM_REPO"
        else run sudo apt-get remove -y claude-code; run sudo rm -f "$APT_LIST" "$APT_KEY"; fi
        ok "Removed the package and its repository"
    fi
    [[ "$inst" == *npm* ]] && { run npm uninstall -g @anthropic-ai/claude-code && ok "Removed the npm install"; }
    if [[ "$FAMILY" == debian ]] && dpkg -s claude-desktop &>/dev/null; then
        ask "Also remove the Claude Desktop app?" N && { need_sudo; run sudo apt-get remove -y claude-desktop; run sudo rm -f "$DESKTOP_LIST"; }
    fi

    if (( PURGE )); then
        if [[ -d "$CLAUDE_HOME" || -f "$HOME/.claude.json" ]]; then
            warn "--purge deletes settings, MCP servers and session history (~/.claude, ~/.claude.json)."
            local bk="$HOME/claude-config-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
            if (( YES )) || ask "Back them up to $bk and delete them?" N; then
                run tar -czf "$bk" -C "$HOME" .claude .claude.json 2>/dev/null || true
                run rm -rf "$CLAUDE_HOME" "$HOME/.claude.json"; ok "Config removed (backup: $bk)"
            fi
        fi
    else
        info "Your settings and history in ~/.claude were kept (add --purge to remove them, with a backup)."
    fi
    command -v code &>/dev/null && code --list-extensions 2>/dev/null | grep -qix 'anthropic.claude-code' \
        && info "The VS Code extension was kept: code --uninstall-extension anthropic.claude-code"
}

# ===========================================================================
# install pieces
# ===========================================================================
prereqs() {
    step "Prerequisites"
    local need=()
    command -v curl &>/dev/null || need+=(curl)
    command -v git  &>/dev/null || need+=(git)
    command -v python3 &>/dev/null || need+=(python3)
    command -v rg   &>/dev/null || need+=(ripgrep)      # bundled, but a system copy is the documented fallback
    (( STATUSLINE == 1 )) && ! command -v jq &>/dev/null && need+=(jq)
    if (( ${#need[@]} )); then
        info "Installing: ${need[*]}"; need_sudo; pkg_install "${need[@]}" || warn "Some packages failed; continuing"
    else ok "curl, git, python3, ripgrep present"; fi
    command -v gh &>/dev/null || warn "GitHub CLI 'gh' is not installed. Claude Code uses it for pull requests and issues (Fedora: sudo dnf install gh; Ubuntu: see cli.github.com)."
    local mem; mem="$(awk '/MemTotal/{printf "%d", $2/1048576}' /proc/meminfo 2>/dev/null || echo 0)"
    (( mem >= 3 )) || warn "Only ~${mem} GB RAM. Claude Code needs 4 GB or more."
    case "$ARCH" in x86_64|aarch64|arm64) ;; *) die "Unsupported CPU: $ARCH (x64 or ARM64 only)";; esac
}

install_native() {
    step "Install Claude Code (native installer, $( [[ -n $PIN_VERSION ]] && echo "version $PIN_VERSION" || echo "$CHANNEL channel"))"
    local tmp; mktmp tmp
    info "Downloading the installer (not piped into a shell, so a failed download runs nothing)"
    if (( DRY )); then echo "   [dry-run] curl -fsSL https://claude.ai/install.sh -> bash install.sh ${PIN_VERSION:-$CHANNEL}"; return 0; fi
    curl -fsSL https://claude.ai/install.sh -o "$tmp/install.sh" || { err "Download failed (network, or claude.ai blocked?)"; return 1; }
    head -c 2 "$tmp/install.sh" | grep -q '#!' || { err "The download is not a shell script (a captive portal or proxy page?)"; return 1; }
    bash "$tmp/install.sh" "${PIN_VERSION:-$CHANNEL}" || { err "The installer failed"; return 1; }
    ok "Native install finished"
}

install_package() {
    step "Install Claude Code ($FAMILY package, $CHANNEL channel)"
    need_sudo
    local tmp key; mktmp tmp; key="$tmp/claude-code.asc"
    case "$FAMILY" in
        fedora)
            (( DRY )) || fetch_verified_key "$KEY_URL" "$key" || return 1
            info "Writing $RPM_REPO"
            if (( DRY )); then echo "   [dry-run] write $RPM_REPO (rpm/$CHANNEL)"; else
                sudo tee "$RPM_REPO" >/dev/null <<EOF
[claude-code]
name=Claude Code
baseurl=https://downloads.claude.ai/claude-code/rpm/$CHANNEL
enabled=1
gpgcheck=1
gpgkey=$KEY_URL
EOF
                sudo rpm --import "$key" || { err "rpm --import failed"; return 1; }
            fi
            run sudo dnf install -y claude-code || return 1
            ;;
        debian)
            command -v gpg &>/dev/null || pkg_install curl gnupg
            (( DRY )) || fetch_verified_key "$KEY_URL" "$key" || return 1
            local suite="$CHANNEL"
            run sudo install -d -m 0755 /etc/apt/keyrings
            if (( DRY )); then echo "   [dry-run] install key -> $APT_KEY; write $APT_LIST (apt/$CHANNEL $suite main)"; else
                sudo install -m 0644 "$key" "$APT_KEY"
                echo "deb [signed-by=$APT_KEY] https://downloads.claude.ai/claude-code/apt/$CHANNEL $suite main" | sudo tee "$APT_LIST" >/dev/null
            fi
            run sudo apt-get update || return 1
            run sudo apt-get install -y claude-code || return 1
            ;;
        *) err "The package method supports Fedora/RHEL and Debian/Ubuntu only. Use --method native."; return 1 ;;
    esac
    ok "Package installed. Update it with your normal system upgrade (dnf upgrade / apt upgrade)."
}

install_vscode_ext() {
    step "VS Code extension"
    if ! command -v code &>/dev/null; then info "VS Code ('code') not found; skipping. Install it first (host/1-host-setup.sh stage 9)."; return 0; fi
    if code --list-extensions 2>/dev/null | grep -qix 'anthropic.claude-code'; then ok "Already installed"; return 0; fi
    run code --install-extension anthropic.claude-code && ok "Installed anthropic.claude-code (needs VS Code 1.98+; reload the window)" \
        || warn "Failed. Retry: code --install-extension anthropic.claude-code"
    info "The extension carries its own CLI for its panel; the CLI installed here is for terminals."
}

install_desktop() {
    step "Claude Desktop app"
    if [[ "$FAMILY" != debian ]]; then
        warn "The Linux desktop app supports Ubuntu 22.04+/Debian 12+ only. On $OS_NAME use the CLI (done) or the VS Code extension."
        return 0
    fi
    case "$ARCH" in x86_64|aarch64) ;; *) warn "Desktop app: amd64/arm64 only"; return 0 ;; esac
    need_sudo
    local tmp key="/usr/share/keyrings/claude-desktop-archive-keyring.asc"; mktmp tmp
    (( DRY )) || fetch_verified_key https://downloads.claude.ai/claude-desktop/key.asc "$tmp/key.asc" || return 1
    if (( DRY )); then echo "   [dry-run] key -> $key; write $DESKTOP_LIST; apt install claude-desktop"; return 0; fi
    sudo install -m 0644 "$tmp/key.asc" "$key"
    echo "deb [arch=amd64,arm64 signed-by=$key] https://downloads.claude.ai/claude-desktop/apt/stable stable main" | sudo tee "$DESKTOP_LIST" >/dev/null
    sudo apt-get update && sudo apt-get install -y claude-desktop || { err "Desktop install failed"; return 1; }
    ok "Installed. Start it from the app launcher or with: claude-desktop"
    info "It signs in through your keyring: KDE uses KDE Wallet, GNOME uses GNOME Keyring. Do not install both."
    info "Cowork inside it needs KVM: sudo usermod -aG kvm \$USER, then log out and in."
}

# ---------------------------------------------------------------------------
# configuration
# ---------------------------------------------------------------------------
# Merge keys into settings.json: add what is missing, never change what is there.
# args: IS_NATIVE(0|1) STATUSLINE(0|1)
merge_settings() {
    local native="$1" sl="$2"
    step "Settings ($SETTINGS)"
    run mkdir -p "$(dirname "$SETTINGS")"
    if (( DRY )); then echo "   [dry-run] merge safe defaults into $SETTINGS"; return 0; fi
    python3 -I - "$SETTINGS" "$native" "$sl" "$CLAUDE_HOME/statusline.sh" "$CHANNEL" <<'PY'
import json, os, shutil, sys, time
path, native, sl, sl_path, channel = sys.argv[1:6]
native, sl = native == "1", sl == "1"
data = {}
if os.path.exists(path):
    try:
        with open(path) as f:
            txt = f.read().strip()
        data = json.loads(txt) if txt else {}
        if not isinstance(data, dict): raise ValueError("top level is not an object")
    except Exception as e:
        print(f"SKIP: {path} is not valid JSON ({e}); left untouched. Fix it, then re-run.")
        sys.exit(3)
    bak = f"{path}.bak-{time.strftime('%Y%m%d-%H%M%S')}"
    shutil.copy2(path, bak)
    print(f"backup: {bak}")
added = []
def setdefault(d, k, v, label):
    if k not in d:
        d[k] = v; added.append(label)
setdefault(data, "$schema", "https://json.schemastore.org/claude-code-settings.json", "$schema")
if native:
    setdefault(data, "autoUpdatesChannel", channel, f"autoUpdatesChannel={channel}")
perms = data.setdefault("permissions", {})
if not isinstance(perms, dict): perms = data["permissions"] = {}
deny = perms.setdefault("deny", [])
# Secrets this setup creates or uses: .env files; the private SSH keys ssh-manager.sh makes
# (id_ed25519_github_<profile>; ~/.ssh/config stays readable); the GitHub CLI token; Docker registry logins; GPG keys.
for rule in ["Read(./.env)", "Read(./.env.*)", "Read(~/.ssh/id_*)", "Read(~/.config/gh/**)", "Read(~/.docker/config.json)", "Read(~/.gnupg/**)"]:
    if rule not in deny:
        deny.append(rule); added.append(f"deny {rule}")
# No "Co-Authored-By: Claude" in commits and no "Generated with Claude Code" in PR text; no claude.ai session link trailer.
attr = data.setdefault("attribution", {})
if isinstance(attr, dict):
    setdefault(attr, "commit", "", "attribution.commit=\"\"")
    setdefault(attr, "pr", "", "attribution.pr=\"\"")
    setdefault(attr, "sessionUrl", False, "attribution.sessionUrl=false")
# Always prompt for these, even if a broader allow rule or "don't ask again" would otherwise let them through
# (rules are evaluated deny, then ask, then allow). Everything else keeps the normal default prompts.
ask = perms.setdefault("ask", [])
for rule in ["Bash(sudo *)", "Bash(dnf install *)", "Bash(dnf remove *)", "Bash(dnf upgrade *)",
             "Bash(apt install *)", "Bash(apt remove *)", "Bash(apt-get install *)", "Bash(apt-get remove *)",
             "Bash(docker run *)", "Bash(docker exec *)", "Bash(docker rm *)", "Bash(docker rmi *)",
             "Bash(docker system *)", "Bash(docker compose *)",
             "Bash(ssh *)", "Bash(scp *)", "Bash(rsync *)", "Bash(git push *)", "Bash(rm -rf *)"]:
    if rule not in ask:
        ask.append(rule); added.append(f"ask {rule}")
if sl:
    setdefault(data, "statusLine", {"type": "command", "command": sl_path}, "statusLine")
tmp = path + ".tmp"
with open(tmp, "w") as f:                     # write aside, then replace: never leaves a half-written file
    json.dump(data, f, indent=2); f.write("\n")
os.replace(tmp, path)
print("added: " + (", ".join(added) if added else "nothing (already set)"))
PY
    local rc=$?
    case $rc in 0) ok "Settings merged" ;; 3) warn "Settings not changed (invalid JSON)" ;; *) warn "Settings merge failed (code $rc)" ;; esac
}

write_claude_md() {
    local f="$CLAUDE_HOME/CLAUDE.md"
    step "User memory ($f)"
    if [[ -f "$f" ]]; then ok "Exists; left untouched"; return 0; fi
    if (( DRY )); then echo "   [dry-run] write $f"; return 0; fi
    mkdir -p "$CLAUDE_HOME"
    local repo; repo="$(cd "$SCRIPT_DIR/.." && pwd)"
    {
        echo "# When something needs my approval"
        echo "- Before any command or edit that will ask me to approve it (sudo, installing or removing packages, docker run/exec/rm, ssh/scp/rsync, git push, deleting files, anything under /etc or systemd, reading a file outside the current project folder), first say in one or two plain sentences: what it does, why this task needs it, and what will change."
        echo "- Put the same short reason in the command's description field, so it shows in the approval prompt."
        echo "- Inside the current project folder I am happy for you to read anything. Outside it, ask first and say which file and why."
        echo "- Keep it brief. Do not explain commands that need no approval."
        echo
        echo "# This machine"
        echo "- OS: $OS_NAME; desktop: $DE; package manager: $([[ $FAMILY == fedora ]] && echo "dnf" || echo "apt")."
        command -v nvidia-smi &>/dev/null && echo "- NVIDIA GPU (proprietary driver); containers get it through CDI (/etc/cdi/nvidia.yaml)."
        echo "- Docker is the only container tool (no Podman or Distrobox)."
        echo
        if [[ -d "$repo/host" && -d "$repo/ros-containers" ]]; then
            echo "# Setup repo ($repo)"
            echo "- host/ sets up this machine; ros-containers/ defines the ROS containers and is copied to /opt/ros-containers."
            echo "- Scripts for the host (host/) must work on both GNOME and KDE: never assume one desktop."
            echo "- Anything for ros1/ros2 or run inside those containers is Ubuntu-based (Noetic on 20.04, Jazzy on 24.04) and has no desktop-environment concern. Follow ROS conventions there."
            echo "- On the host, shell aliases live in host/setup-aliases.sh and drop-ins in ~/.bashrc.d/; keep ~/.bashrc clean and check existing alias names before adding one."
            echo "- Match the style of the neighbouring scripts: usage header, --yes and --dry-run where it makes sense, safe to re-run."
            echo
        fi
        if [[ -d /opt/ros-containers ]] || command -v 1 &>/dev/null || command -v 2 &>/dev/null; then
            echo "# ROS"
            echo "- ROS is not installed on the host. ROS 1 and ROS 2 run in Docker containers from /opt/ros-containers."
            echo "- \`1\` / \`2\` open a shell in the ROS 1 / ROS 2 container; \`1 <cmd>\` / \`2 <cmd>\` run one command there. systemd units: ros1, ros2."
            echo "- Run ros, colcon, catkin and rosdep commands inside the container, not on the host."
        fi
    } > "$f"
    ok "Wrote a starter file with how I want to be asked, plus facts about this machine and repo. Edit it freely; /memory opens it."
}

write_statusline() {
    step "Status line"
    local f="$CLAUDE_HOME/statusline.sh"
    if [[ -e "$f" ]]; then ok "$f exists; left untouched"; return 0; fi
    if (( DRY )); then echo "   [dry-run] write $f"; return 0; fi
    mkdir -p "$CLAUDE_HOME"
    cat > "$f" <<'EOF'
#!/usr/bin/env bash
# Claude Code status line: model | folder | git branch | context used.
# Claude Code runs this and sends session JSON on stdin; whatever it prints is shown.
input="$(cat)"
model="$(jq -r '.model.display_name // "Claude"' <<<"$input" 2>/dev/null || echo Claude)"
dir="$(jq -r '.workspace.current_dir // .cwd // ""' <<<"$input" 2>/dev/null)"
ctx="$(jq -r '.context_window.used_percentage // empty' <<<"$input" 2>/dev/null)"
[ -n "$dir" ] || dir="$PWD"
branch="$(git -C "$dir" symbolic-ref --short HEAD 2>/dev/null)"
printf '%s | %s' "$model" "${dir/#$HOME/~}"
[ -n "$branch" ] && printf ' | %s' "$branch"
[ -n "$ctx" ] && printf ' | ctx %.0f%%' "$ctx"
EOF
    chmod +x "$f"
    ok "Wrote $f (needs jq)"
}

verify() {
    step "Verify"
    (( DRY )) && { echo "   [dry-run] claude --version; claude doctor"; return 0; }
    local bin; bin="$(claude_bin)"
    if [[ -z "$bin" ]]; then err "claude was not found. Open a new terminal (PATH) and run: claude --version"; return 1; fi
    ok "claude $("$bin" --version 2>/dev/null)  ($bin)"
    case ":$PATH:" in *":$LOCAL_BIN:"*) ;; *) [[ "$bin" == "$LOCAL_BIN/claude" ]] && \
        warn "$LOCAL_BIN is not on PATH in this shell yet. Open a new terminal (Fedora's default .bashrc adds it) or log out and in (Ubuntu's .profile adds it). Nothing was added to your .bashrc." ;; esac
    timeout 60 "$bin" doctor 2>&1 | sed 's/^/   /' || true
}

# ===========================================================================
# main
# ===========================================================================
case "$ACTION" in status) do_status; exit 0 ;; uninstall) do_uninstall; exit 0 ;; esac

echo -e "${B}Claude Code setup${N}  ($OS_NAME, $DE, $ARCH)"
(( DRY )) && info "Dry run: nothing will be changed."

existing="$(detect_install)"
[[ "$existing" == *" "* ]] && warn "More than one install exists ($existing). Remove extras with --uninstall to avoid conflicts."

# --- decide what to do -----------------------------------------------------------
if [[ -z "$METHOD" ]]; then
    METHOD=native
    if [[ "$existing" == package ]]; then METHOD=package
    elif [[ "$FAMILY" != other ]] && (( ! YES )) && [[ -t 0 ]]; then
        echo
        echo "How should Claude Code be installed?"
        echo "  1) native  - official installer, in your home folder, updates itself (recommended)"
        echo "  2) package - signed $([[ $FAMILY == fedora ]] && echo dnf || echo apt) repository, system-wide, updated by '$([[ $FAMILY == fedora ]] && echo "dnf upgrade" || echo "apt upgrade")'"
        read -r -p "Choose [1]: " m; [[ "$m" == 2 ]] && METHOD=package
    fi
fi
[[ "$METHOD" == package && "$FAMILY" == other ]] && die "No apt/dnf on this system; use --method native."
[[ "$METHOD" == package && -n "$PIN_VERSION" ]] && die "--version works with the native method only."
[[ -z "$CHANNEL" ]] && CHANNEL=stable

resolve_flag CONFIG  "Write safe defaults to ~/.claude (settings.json, starter CLAUDE.md)?" Y
if command -v code &>/dev/null; then resolve_flag VSCODE "Install the VS Code extension?" Y; else VSCODE=0; fi
[[ "$CONFIG" == 1 ]] && resolve_flag STATUSLINE "Add a status line (model | folder | git branch | context %)?" N
[[ -z "$STATUSLINE" ]] && STATUSLINE=0
if [[ "$FAMILY" == debian ]]; then resolve_flag DESKTOP "Also install the Claude Desktop app (beta)?" N; else DESKTOP=0; fi

echo
info "Plan: $METHOD install ($([[ -n $PIN_VERSION ]] && echo "version $PIN_VERSION" || echo "$CHANNEL channel")); config=$CONFIG vscode=$VSCODE statusline=$STATUSLINE desktop=$DESKTOP"

# --- do it -------------------------------------------------------------------------
prereqs

FAILED=0
if [[ "$existing" == *"$METHOD"* && "$existing" != *npm* ]]; then
    info "A $METHOD install already exists; updating it."
    if [[ "$METHOD" == native ]]; then
        b="$(claude_bin)"; [[ -n "$b" ]] && run "$b" update || install_native || FAILED=1
    else install_package || FAILED=1; fi
else
    if [[ "$METHOD" == native ]]; then install_native || FAILED=1; else install_package || FAILED=1; fi
fi
(( FAILED )) && die "The install did not finish. Fix the error above and run the script again (it is safe to re-run)."

(( CONFIG == 1 )) && {
    merge_settings "$([[ $METHOD == native ]] && echo 1 || echo 0)" "$STATUSLINE"
    (( STATUSLINE == 1 )) && write_statusline
    write_claude_md
}
(( VSCODE == 1 ))  && install_vscode_ext
(( DESKTOP == 1 )) && install_desktop
verify

step "Next steps"
cat <<EOF
  1. Open a new terminal, go to a project and run:   claude
     The first run opens a browser to sign in (Pro, Max, Team, Enterprise or a Console account).
     Or use an API key:  export ANTHROPIC_API_KEY=...   (keep it out of git)
  2. Inside Claude Code:   /init (project CLAUDE.md)   /config   /memory   /mcp   /permissions   /status   /plugin
  3. Check or change this setup later:   ./install-claude-code.sh --status   (also runs claude doctor)
EOF
if [[ "$METHOD" == native ]]; then
    echo "  Updates: automatic in the background ($CHANNEL channel). Manual: claude update"
    echo "  To hold a version: set env DISABLE_AUTOUPDATER=1 in ~/.claude/settings.json (installing a version alone does not stop updates)."
else
    echo "  Updates: with your system upgrade (on Fedora the 'update' alias from setup-aliases.sh already runs dnf upgrade)."
fi
echo "  Prompts: sudo, package installs, docker run/exec/rm/compose, ssh/scp/rsync, git push and rm -rf always ask, even if you"
echo "  choose 'don't ask again' elsewhere. CLAUDE.md tells Claude to explain each such request in a sentence or two (an instruction, not a guarantee)."
echo "  The deny rules cover only Claude's file-reading tool; a shell command (cat, docker, ssh) is governed by the prompts. Your ROS"
echo "  containers are privileged with the Docker socket, so think before approving commands that run in them ('1', '2', docker exec)."
echo "  Verify attribution once: make a test commit with Claude and check 'git log -1' has no Co-Authored-By line."
