#!/usr/bin/env bash
# =============================================================================
# install-jetbrains-font.sh — install JetBrains Mono system-wide and make it the default
# font on GNOME and KDE Plasma (whichever is present; both are configured if both exist).
#
# What it does
#   1. Unpacks your JetBrainsMono-*.zip (static TTFs only — the variable/web fonts in the
#      zip are skipped so apps never see duplicates) into /usr/local/share/fonts/jetbrains-mono/
#   2. Rebuilds the font cache (+ SELinux relabel).
#   3. Writes /etc/fonts/conf.d/58-jetbrains-mono-default.conf so every app that asks for
#      "sans-serif", "system-ui" or "monospace" gets JetBrains Mono (GTK, Qt, Flatpak, Electron).
#   4. GNOME: interface / document / monospace / title-bar fonts via gsettings.
#      KDE:   general / menu / toolbar / small / fixed / window-title fonts via kwriteconfig6.
#   5. Remembers what the fonts were before (first run only) so --revert can restore them.
#
# USAGE
#   ./install-jetbrains-font.sh                    use JetBrainsMono*.zip next to this script, else ~/Downloads
#   ./install-jetbrains-font.sh --zip /path/x.zip  use a specific zip
#   ./install-jetbrains-font.sh --mono-only        only the monospace/fixed font (UI text unchanged)
#   ./install-jetbrains-font.sh --mono-family 'JetBrainsMono Nerd Font'
#                                                  monospace font = the Nerd Font build instead
#                                                  (needed for icons in Neovim/LazyVim terminals)
#   ./install-jetbrains-font.sh --ui-size 10 --mono-size 11
#   ./install-jetbrains-font.sh --no-apply         install the files only, change no settings
#   ./install-jetbrains-font.sh --revert           restore the previous fonts, drop the fontconfig file
#                                                  (font files stay; delete /usr/local/share/fonts/jetbrains-mono to remove)
# =============================================================================
set -uo pipefail

ZIP=""; MONO_ONLY=false; APPLY=true; REVERT=false
UI_SIZE=10; MONO_SIZE=11
FAMILY="JetBrains Mono"
MONO_FAMILY=""
FONT_DIR=/usr/local/share/fonts/jetbrains-mono
CONF=/etc/fonts/conf.d/58-jetbrains-mono-default.conf
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/jetbrains-font"
PREV="$STATE_DIR/previous.env"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --zip)         ZIP="${2:-}"; shift ;;
        --mono-only)   MONO_ONLY=true ;;
        --mono-family) MONO_FAMILY="${2:-}"; shift ;;
        --ui-size)     UI_SIZE="${2:-10}"; shift ;;
        --mono-size)   MONO_SIZE="${2:-11}"; shift ;;
        --no-apply)    APPLY=false ;;
        --revert)      REVERT=true ;;
        -h|--help)     sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "Unknown flag: $1 (try --help)"; exit 1 ;;
    esac
    shift
done
[[ -z "$MONO_FAMILY" ]] && MONO_FAMILY="$FAMILY"

GREEN=$'\e[32m'; YELLOW=$'\e[33m'; RED=$'\e[31m'; BLUE=$'\e[34m'; BOLD=$'\e[1m'; NC=$'\e[0m'
info() { echo "${BLUE}${BOLD}[INFO]${NC} $*"; }
ok()   { echo "${GREEN}${BOLD}[ OK ]${NC} $*"; }
warn() { echo "${YELLOW}${BOLD}[WARN]${NC} $*"; }
err()  { echo "${RED}${BOLD}[FAIL]${NC} $*"; }

[[ $EUID -eq 0 ]] && { err "Run as your normal user (it uses sudo only for the system parts)."; exit 1; }

have_gnome() { command -v gsettings &>/dev/null && gsettings list-schemas 2>/dev/null | grep -qx org.gnome.desktop.interface; }
kde_write()  { command -v kwriteconfig6 &>/dev/null && echo kwriteconfig6 || { command -v kwriteconfig5 &>/dev/null && echo kwriteconfig5; }; }
kde_read()   { command -v kreadconfig6  &>/dev/null && echo kreadconfig6  || { command -v kreadconfig5  &>/dev/null && echo kreadconfig5; }; }

# Qt font string: family,size,-1,5,weight,italic,underline,strikeout,fixedpitch,...
qtfont() { echo "$1,$2,-1,5,${3:-400},0,0,0,0,0,0,0,0,0,0,1"; }

# --------------------------------------------------------------------------- revert
if $REVERT; then
    info "Reverting font settings"
    [[ -f "$PREV" ]] || warn "No saved previous settings ($PREV) — only removing the fontconfig file"
    if [[ -f "$PREV" ]]; then
        # shellcheck disable=SC1090
        source "$PREV"
        if have_gnome; then
            [[ -n "${G_FONT:-}"  ]] && gsettings set org.gnome.desktop.interface font-name "$G_FONT"
            [[ -n "${G_MONO:-}"  ]] && gsettings set org.gnome.desktop.interface monospace-font-name "$G_MONO"
            [[ -n "${G_DOC:-}"   ]] && gsettings set org.gnome.desktop.interface document-font-name "$G_DOC"
            [[ -n "${G_TITLE:-}" ]] && gsettings set org.gnome.desktop.wm.preferences titlebar-font "$G_TITLE"
            ok "GNOME fonts restored"
        fi
        kw="$(kde_write)"
        if [[ -n "$kw" ]]; then
            for pair in "General:font:K_FONT" "General:menuFont:K_MENU" "General:toolBarFont:K_TOOLBAR" \
                        "General:smallestReadableFont:K_SMALL" "General:fixed:K_FIXED" "WM:activeFont:K_WM"; do
                IFS=: read -r grp key var <<<"$pair"
                val="${!var:-}"
                if [[ -n "$val" ]]; then $kw --file kdeglobals --group "$grp" --key "$key" "$val"
                else $kw --file kdeglobals --group "$grp" --key "$key" --delete; fi
            done
            ok "KDE fonts restored"
        fi
        mv "$PREV" "$PREV.reverted-$(date +%s)"
    fi
    if [[ -f "$CONF" ]]; then sudo rm -f "$CONF" && sudo fc-cache -f >/dev/null 2>&1 && ok "Removed $CONF"; fi
    info "Log out and back in to finish."
    exit 0
fi

# --------------------------------------------------------------------------- find zip
if [[ -z "$ZIP" ]]; then   # next to this script first (so it lives in your repo), then ~/Downloads
    SD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    for d in "$SD" "$HOME/Downloads"; do
        ZIP="$(ls -t "$d"/JetBrainsMono*.zip 2>/dev/null | head -1)"; [[ -n "$ZIP" ]] && break
    done
fi
[[ -n "$ZIP" && -f "$ZIP" ]] || { err "No JetBrainsMono*.zip found next to the script or in ~/Downloads (use --zip /path/to/file.zip)"; exit 1; }
info "Using $ZIP"

command -v fc-cache &>/dev/null || { err "fontconfig (fc-cache) is missing: sudo dnf install fontconfig"; exit 1; }
sudo -v || { err "sudo is required"; exit 1; }

# --------------------------------------------------------------------------- unpack
TMP="$(mktemp -d)"; trap 'rm -rf -- "$TMP"' EXIT
if command -v unzip &>/dev/null; then unzip -q -o "$ZIP" -d "$TMP" || { err "unzip failed"; exit 1; }
else python3 -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$ZIP" "$TMP" || { err "extract failed"; exit 1; }; fi

# static fonts only: skip variable fonts ([wght]) and the webfonts folder
mapfile -t FILES < <(find "$TMP" -type f \( -iname '*.ttf' -o -iname '*.otf' \) ! -ipath '*webfonts*' ! -iname '*\[*' | sort)
[[ ${#FILES[@]} -gt 0 ]] || { err "No static .ttf/.otf files found in the zip"; exit 1; }
# prefer the ttf set if both ttf and otf are present (avoids duplicate families)
mapfile -t TTF < <(printf '%s\n' "${FILES[@]}" | grep -i '\.ttf$' || true)
[[ ${#TTF[@]} -gt 0 ]] && FILES=("${TTF[@]}")
info "${#FILES[@]} font files found"

sudo install -d -m 755 "$FONT_DIR" || { err "Cannot create $FONT_DIR"; exit 1; }
for f in "${FILES[@]}"; do sudo install -m 644 "$f" "$FONT_DIR/$(basename "$f")"; done
lic="$(find "$TMP" -type f -iname 'OFL.txt' | head -1)"; [[ -n "$lic" ]] && sudo install -m 644 "$lic" "$FONT_DIR/OFL.txt"
command -v restorecon &>/dev/null && sudo restorecon -R "$FONT_DIR" 2>/dev/null
sudo fc-cache -f "$FONT_DIR" >/dev/null 2>&1
if fc-list : family | grep -qi "^$FAMILY"; then ok "Installed to $FONT_DIR — fontconfig sees \"$FAMILY\""
else err "Installed but fontconfig doesn't list \"$FAMILY\" (check: fc-list | grep -i jetbrains)"; exit 1; fi
rpm -q jetbrains-mono-fonts-all &>/dev/null || rpm -q jetbrains-mono-fonts &>/dev/null \
    && info "Fedora's jetbrains-mono-fonts RPM is also installed (same family name — harmless, this zip's copy is used where both exist)"

$APPLY || { ok "Done (--no-apply: settings untouched)"; exit 0; }

# --------------------------------------------------------------------------- fontconfig default
info "Writing $CONF"
MONO_EXTRA=""; [[ "$MONO_FAMILY" != "$FAMILY" ]] && MONO_EXTRA="<family>$FAMILY</family>"
{
cat <<XML
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<!-- Written by install-jetbrains-font.sh. Remove with: ./install-jetbrains-font.sh --revert -->
<fontconfig>
  <alias binding="same"><family>monospace</family><prefer><family>$MONO_FAMILY</family>${MONO_EXTRA}</prefer></alias>
XML
if ! $MONO_ONLY; then cat <<XML
  <alias binding="same"><family>sans-serif</family><prefer><family>$FAMILY</family></prefer></alias>
  <alias binding="same"><family>system-ui</family><prefer><family>$FAMILY</family></prefer></alias>
XML
fi
echo "</fontconfig>"
} | sudo tee "$CONF" >/dev/null && sudo fc-cache -f >/dev/null 2>&1 && ok "fontconfig defaults set" || warn "Could not write $CONF"

# --------------------------------------------------------------------------- remember previous
mkdir -p "$STATE_DIR"
if [[ ! -f "$PREV" ]]; then
    {
        if have_gnome; then
            echo "G_FONT='$(gsettings get org.gnome.desktop.interface font-name 2>/dev/null | tr -d "'")'"
            echo "G_MONO='$(gsettings get org.gnome.desktop.interface monospace-font-name 2>/dev/null | tr -d "'")'"
            echo "G_DOC='$(gsettings get org.gnome.desktop.interface document-font-name 2>/dev/null | tr -d "'")'"
            echo "G_TITLE='$(gsettings get org.gnome.desktop.wm.preferences titlebar-font 2>/dev/null | tr -d "'")'"
        fi
        kr="$(kde_read)"
        if [[ -n "$kr" ]]; then
            echo "K_FONT='$($kr --file kdeglobals --group General --key font)'"
            echo "K_MENU='$($kr --file kdeglobals --group General --key menuFont)'"
            echo "K_TOOLBAR='$($kr --file kdeglobals --group General --key toolBarFont)'"
            echo "K_SMALL='$($kr --file kdeglobals --group General --key smallestReadableFont)'"
            echo "K_FIXED='$($kr --file kdeglobals --group General --key fixed)'"
            echo "K_WM='$($kr --file kdeglobals --group WM --key activeFont)'"
        fi
    } > "$PREV"
    ok "Saved previous fonts to $PREV (for --revert)"
fi

# --------------------------------------------------------------------------- GNOME
if have_gnome; then
    info "Applying to GNOME"
    gs() { gsettings set "$@" || warn "gsettings set $1 $2 failed (no session bus? run this from a GNOME terminal)"; }
    gs org.gnome.desktop.interface monospace-font-name "$MONO_FAMILY $MONO_SIZE"
    if ! $MONO_ONLY; then
        gs org.gnome.desktop.interface font-name          "$FAMILY $UI_SIZE"
        gs org.gnome.desktop.interface document-font-name "$FAMILY $UI_SIZE"
        gs org.gnome.desktop.wm.preferences titlebar-font "$FAMILY Bold $UI_SIZE"
    fi
    ok "GNOME fonts set (live)"
else
    info "GNOME not detected — skipped"
fi

# --------------------------------------------------------------------------- KDE
kw="$(kde_write)"
if [[ -n "$kw" ]]; then
    info "Applying to KDE Plasma"
    $kw --file kdeglobals --group General --key fixed "$(qtfont "$MONO_FAMILY" "$MONO_SIZE")"
    if ! $MONO_ONLY; then
        $kw --file kdeglobals --group General --key font                 "$(qtfont "$FAMILY" "$UI_SIZE")"
        $kw --file kdeglobals --group General --key menuFont             "$(qtfont "$FAMILY" "$UI_SIZE")"
        $kw --file kdeglobals --group General --key toolBarFont          "$(qtfont "$FAMILY" "$UI_SIZE")"
        $kw --file kdeglobals --group General --key smallestReadableFont "$(qtfont "$FAMILY" "$((UI_SIZE-1))")"
        $kw --file kdeglobals --group WM      --key activeFont           "$(qtfont "$FAMILY" "$UI_SIZE" 700)"
    fi
    ok "KDE fonts written to kdeglobals (applies after you log out and back in)"
else
    info "KDE tools not found — skipped (re-run this script after installing Plasma)"
fi

echo
ok "All done. Log out and back in so every app picks it up."
if [[ "$MONO_FAMILY" == "$FAMILY" ]] && fc-list : family | grep -qi 'JetBrainsMono Nerd Font'; then
    info "Neovim/LazyVim icons need a Nerd Font in the terminal. Either set the terminal profile font to"
    info "  'JetBrainsMono Nerd Font', or re-run with:  --mono-family 'JetBrainsMono Nerd Font'"
fi
