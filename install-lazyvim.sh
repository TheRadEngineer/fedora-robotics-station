#!/usr/bin/env bash
# =============================================================================
# install-lazyvim.sh — Neovim + LazyVim, full install. Standalone and OPTIONAL: nothing in
# 0-debloat.sh / 1-host-setup.sh calls it.
#
# Works on:  Fedora (dnf) and Debian/Ubuntu (apt) — so the same script runs on a Fedora
#            desktop (GNOME or KDE) and inside a ROS container (Ubuntu), as a normal user
#            with sudo, or as root (typical in containers).
#
# What it does
#   1. Installs the tools LazyVim wants: git curl gcc/make tar unzip ripgrep fd fzf
#      nodejs/npm python3(+pip/venv) wl-clipboard xclip lazygit tree-sitter-cli
#   2. Neovim >= 0.11.2: uses the distro package if it is new enough, otherwise the official
#      GitHub tarball in /opt/nvim (symlinked to /usr/local/bin/nvim); falls back to the
#      older-glibc build for old distros such as Ubuntu 20.04 (ROS Noetic).
#   3. Installs the LazyVim starter into ~/.config/nvim (any existing nvim config and plugin data are moved
#      to *.bak-<timestamp>, never deleted) and runs a headless plugin sync.
#   4. Enables robotics-friendly LazyVim extras (C/C++ clangd, CMake, Python, Docker, YAML,
#      JSON, TOML, Markdown, Git) — only those that exist in the installed LazyVim.
#   5. Desktop only: installs JetBrainsMono Nerd Font if it is missing (icons need it, and the
#      font must live where the terminal runs — the host, not the container).
#
# USAGE
#   ./install-lazyvim.sh                  everything above
#   ./install-lazyvim.sh --no-extras      plain LazyVim starter
#   ./install-lazyvim.sh --extras lang.clangd,lang.python     your own extras (names after 'extras.')
#   ./install-lazyvim.sh --no-font        skip the Nerd Font
#   ./install-lazyvim.sh --no-sync        skip the headless plugin sync (it then happens at first launch)
#   ./install-lazyvim.sh --tarball        force the official Neovim tarball even if the distro one is fine
#   ./install-lazyvim.sh --force          redo config even if LazyVim is already installed (old one is backed up)
#
# Afterwards, open nvim once and run  :checkhealth lazyvim  — first launch finishes
# Treesitter parsers and Mason tools in the background (needs internet).
# For C++ intelligence in ROS workspaces, clangd needs a compile_commands.json
# (colcon build --cmake-args -DCMAKE_EXPORT_COMPILE_COMMANDS=ON) and must run where the
# ROS headers exist — i.e. inside the container.
# =============================================================================
set -uo pipefail

MIN_NVIM="0.11.2"
EXTRAS_DEFAULT="lang.clangd,lang.cmake,lang.python,lang.docker,lang.yaml,lang.json,lang.toml,lang.markdown,lang.git"
EXTRAS="$EXTRAS_DEFAULT"; DO_FONT=auto; DO_SYNC=true; FORCE_TARBALL=false; FORCE=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-extras) EXTRAS="" ;;
        --extras)    EXTRAS="${2:-}"; shift ;;
        --no-font)   DO_FONT=false ;;
        --no-sync)   DO_SYNC=false ;;
        --tarball)   FORCE_TARBALL=true ;;
        --force)     FORCE=true ;;
        -h|--help)   sed -n '2,38p' "$0"; exit 0 ;;
        *) echo "Unknown flag: $1 (try --help)"; exit 1 ;;
    esac
    shift
done

GREEN=$'\e[32m'; YELLOW=$'\e[33m'; RED=$'\e[31m'; BLUE=$'\e[34m'; BOLD=$'\e[1m'; NC=$'\e[0m'
info() { echo "${BLUE}${BOLD}[INFO]${NC} $*"; }
ok()   { echo "${GREEN}${BOLD}[ OK ]${NC} $*"; }
warn() { echo "${YELLOW}${BOLD}[WARN]${NC} $*"; }
err()  { echo "${RED}${BOLD}[FAIL]${NC} $*"; }
step() { echo; echo "${BOLD}--> $*${NC}"; }

# --------------------------------------------------------------------------- environment
if [[ $EUID -eq 0 ]]; then SUDO=""; else
    command -v sudo &>/dev/null || { err "Not root and sudo is missing."; exit 1; }
    SUDO="sudo"; sudo -v || { err "sudo is required"; exit 1; }
fi
if   command -v dnf     &>/dev/null; then PM=dnf
elif command -v apt-get &>/dev/null; then PM=apt
else err "Only Fedora (dnf) and Debian/Ubuntu (apt) are supported."; exit 1; fi

case "$(uname -m)" in
    x86_64)        ARCH=x86_64; LG_ARCH=x86_64 ;;
    aarch64|arm64) ARCH=arm64;  LG_ARCH=arm64 ;;
    *) err "Unsupported CPU: $(uname -m)"; exit 1 ;;
esac
IN_CONTAINER=false; [[ -f /.dockerenv || -f /run/.containerenv ]] && IN_CONTAINER=true
info "Package manager: $PM | arch: $ARCH | container: $IN_CONTAINER | user: $(id -un)"

pm_install() {   # one package at a time so a missing name never aborts the rest
    local p
    for p in "$@"; do
        if [[ $PM == dnf ]]; then
            rpm -q "$p" &>/dev/null && continue
            $SUDO dnf install -y "$p" >/dev/null 2>&1 && ok "$p" || warn "Not available: $p"
        else
            dpkg -s "$p" &>/dev/null && continue
            $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "$p" >/dev/null 2>&1 && ok "$p" || warn "Not available: $p"
        fi
    done
}
ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }   # ver_ge A B  => A >= B
nvim_version() { command -v nvim &>/dev/null && nvim --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1; }
sha_of() { sha256sum "$1" | cut -d' ' -f1; }

# --------------------------------------------------------------------------- 1. tools
step "Tools"
if [[ $PM == dnf ]]; then
    pm_install git curl gcc gcc-c++ make tar gzip unzip ripgrep fd-find fzf nodejs npm python3 python3-pip wl-clipboard xclip lazygit tree-sitter-cli
else
    $SUDO apt-get update -qq >/dev/null 2>&1
    pm_install git curl ca-certificates build-essential make tar gzip unzip ripgrep fd-find fzf nodejs npm python3 python3-pip python3-venv wl-clipboard xclip
fi
# Debian/Ubuntu ship fd as "fdfind"
if ! command -v fd &>/dev/null && command -v fdfind &>/dev/null; then
    $SUDO ln -sf "$(command -v fdfind)" /usr/local/bin/fd && ok "fd -> fdfind"
fi

if ! command -v lazygit &>/dev/null; then
    info "lazygit not in the distro repos — fetching the official release"
    LG_TAG="$(curl -sI https://github.com/jesseduffield/lazygit/releases/latest 2>/dev/null | grep -i '^location:' | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
    [[ -z "$LG_TAG" ]] && LG_TAG="$(curl -fsSL https://api.github.com/repos/jesseduffield/lazygit/releases/latest 2>/dev/null | grep -oE '"tag_name": *"v[^"]+"' | head -1 | grep -oE 'v[0-9.]+')"
    if [[ -n "$LG_TAG" ]]; then
        LGTMP="$(mktemp -d)"
        if curl -fsSL -o "$LGTMP/lg.tgz" "https://github.com/jesseduffield/lazygit/releases/download/$LG_TAG/lazygit_${LG_TAG#v}_Linux_${LG_ARCH}.tar.gz" \
           && tar -xzf "$LGTMP/lg.tgz" -C "$LGTMP" lazygit && $SUDO install -m 755 "$LGTMP/lazygit" /usr/local/bin/lazygit; then ok "lazygit $LG_TAG"
        else warn "lazygit download failed (optional — only the <leader>gg window needs it)"; fi
        rm -rf -- "$LGTMP"
    else warn "Could not look up the latest lazygit (optional)"; fi
fi

if ! command -v tree-sitter &>/dev/null; then
    if command -v npm &>/dev/null; then
        info "tree-sitter-cli via npm (LazyVim's Treesitter needs it)"
        if [[ -n "$SUDO" || $EUID -eq 0 ]]; then $SUDO npm install -g tree-sitter-cli >/dev/null 2>&1 && ok "tree-sitter-cli" || warn "npm install tree-sitter-cli failed"
        else npm install -g --prefix "$HOME/.local" tree-sitter-cli >/dev/null 2>&1 && ok "tree-sitter-cli (in ~/.local/bin)" || warn "npm install tree-sitter-cli failed"; fi
    else warn "No tree-sitter CLI and no npm — Treesitter parsers may fail to build"; fi
fi

# --------------------------------------------------------------------------- 2. neovim
step "Neovim (>= $MIN_NVIM)"
nv="$(nvim_version)"
if [[ -z "$nv" ]] && ! $FORCE_TARBALL; then pm_install neovim; nv="$(nvim_version)"; fi

install_tarball() {   # $1 = base URL (…/releases/latest/download)
    local base="$1" T f="nvim-linux-${ARCH}.tar.gz" want got
    T="$(mktemp -d)"
    curl -fsSL -o "$T/$f" "$base/$f" || { rm -rf -- "$T"; return 1; }
    want="$(curl -fsSL "$base/shasum.txt" 2>/dev/null | grep " $f\$" | cut -d' ' -f1)"
    got="$(sha_of "$T/$f")"
    if [[ -n "$want" && "$want" != "$got" ]]; then err "Checksum mismatch for $f"; rm -rf -- "$T"; return 1
    elif [[ -z "$want" ]]; then warn "No checksum file found — skipping verification"; fi
    $SUDO rm -rf /opt/nvim && $SUDO mkdir -p /opt/nvim && $SUDO tar -xzf "$T/$f" -C /opt/nvim --strip-components=1 || { rm -rf -- "$T"; return 1; }
    $SUDO ln -sf /opt/nvim/bin/nvim /usr/local/bin/nvim
    rm -rf -- "$T"
    hash -r
    /opt/nvim/bin/nvim --version &>/dev/null
}

if $FORCE_TARBALL || [[ -z "$nv" ]] || ! ver_ge "$nv" "$MIN_NVIM"; then
    [[ -n "$nv" ]] && info "Distro Neovim is $nv (too old) — using the official build"
    if install_tarball "https://github.com/neovim/neovim/releases/latest/download"; then :
    else
        warn "Official build did not run here (old glibc?) — trying the older-glibc build"
        install_tarball "https://github.com/neovim/neovim-releases/releases/latest/download" || { err "Could not install a working Neovim"; exit 1; }
    fi
    nv="$(nvim_version)"
fi
[[ -n "$nv" ]] && ver_ge "$nv" "$MIN_NVIM" && ok "Neovim $nv ($(command -v nvim))" || { err "Neovim ${nv:-missing}: LazyVim needs >= $MIN_NVIM"; exit 1; }

# --------------------------------------------------------------------------- 3. LazyVim
step "LazyVim starter"
CFG="$HOME/.config/nvim"; TS="$(date +%Y%m%d-%H%M%S)"
already=false; [[ -f "$CFG/lua/config/lazy.lua" ]] && grep -q 'LazyVim/LazyVim' "$CFG/lua/config/lazy.lua" 2>/dev/null && already=true
if $already && ! $FORCE; then
    skip_msg="LazyVim already installed in $CFG (use --force to redo)"; info "$skip_msg"
else
    for d in "$HOME/.config/nvim" "$HOME/.local/share/nvim"; do   # config + plugin data (state/cache are disposable)
        [[ -n "$(ls -A "$d" 2>/dev/null)" ]] && { mv "$d" "$d.bak-$TS" && info "Backed up $d -> $d.bak-$TS"; }
    done
    mkdir -p "$HOME/.config"
    git clone --depth 1 https://github.com/LazyVim/starter "$CFG" >/dev/null 2>&1 \
        && rm -rf -- "$CFG/.git" && ok "Starter cloned into $CFG" || { err "git clone of LazyVim/starter failed"; exit 1; }
fi

if $DO_SYNC; then
    step "Installing plugins (headless — a few minutes)"
    nvim --headless "+Lazy! sync" +qa >/dev/null 2>&1; echo
    [[ -d "$HOME/.local/share/nvim/lazy/LazyVim" ]] && ok "Plugins installed" || warn "Plugin sync did not complete — it will finish on first launch"
fi

# --------------------------------------------------------------------------- 4. extras
if [[ -n "$EXTRAS" ]]; then
    step "LazyVim extras"
    EDIR="$HOME/.local/share/nvim/lazy/LazyVim/lua/lazyvim/plugins/extras"
    LAZYLUA="$CFG/lua/config/lazy.lua"
    if [[ ! -d "$EDIR" ]]; then
        warn "LazyVim not downloaded yet (sync skipped/failed) — enable extras later with :LazyExtras"
    elif ! grep -q '{ "LazyVim/LazyVim", import = "lazyvim.plugins" }' "$LAZYLUA" 2>/dev/null; then
        warn "Unrecognised lazy.lua layout — enable extras with :LazyExtras instead"
    else
        add=""
        IFS=',' read -ra want <<<"$EXTRAS"
        for e in "${want[@]}"; do
            e="${e#extras.}"; f="$EDIR/${e//./\/}.lua"
            if [[ ! -f "$f" ]]; then warn "No such extra in this LazyVim: $e"
            elif grep -q "lazyvim.plugins.extras.$e\"" "$LAZYLUA"; then info "$e already enabled"
            else add+="    { import = \"lazyvim.plugins.extras.$e\" },\n"; ok "$e"; fi
        done
        if [[ -n "$add" ]]; then
            python3 - "$LAZYLUA" "$add" <<'PYEOF'
import sys
p, add = sys.argv[1], sys.argv[2].replace("\\n", "\n")
s = open(p).read()
key = '{ "LazyVim/LazyVim", import = "lazyvim.plugins" },\n'
i = s.index(key) + len(key)
open(p, "w").write(s[:i] + add + s[i:])
PYEOF
            $DO_SYNC && { info "Syncing the extras' plugins"; nvim --headless "+Lazy! sync" +qa >/dev/null 2>&1; echo; }
        fi
    fi
fi

# --------------------------------------------------------------------------- 5. font
if [[ "$DO_FONT" == auto ]]; then DO_FONT=true; $IN_CONTAINER && DO_FONT=false; fi
if $DO_FONT; then
    step "JetBrainsMono Nerd Font"
    if fc-list 2>/dev/null | grep -qi 'JetBrainsMono Nerd Font'; then info "Already installed"
    else
        FD="$HOME/.local/share/fonts/NerdFonts"; FT="$(mktemp -d)"; mkdir -p "$FD"
        if curl -fsSL -o "$FT/jb.tar.xz" "https://github.com/ryanoasis/nerd-fonts/releases/latest/download/JetBrainsMono.tar.xz" \
           && tar -xJf "$FT/jb.tar.xz" -C "$FD" && fc-cache -f "$FD" >/dev/null 2>&1; then
            ok "Installed — set your terminal's font to 'JetBrainsMono Nerd Font' (Ptyxis: Preferences > Profile; Konsole: Edit Profile > Appearance)"
        else warn "Download failed — get it from https://www.nerdfonts.com"; fi
        rm -rf -- "$FT"
    fi
else
    info "Skipping the font (container or --no-font). Icons render with the font of the terminal you connect from."
fi

echo; ok "Done. Run: nvim    then   :checkhealth lazyvim"
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) [[ -x "$HOME/.local/bin/tree-sitter" ]] && warn "Add ~/.local/bin to your PATH for tree-sitter" ;; esac
