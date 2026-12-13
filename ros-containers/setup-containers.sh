#!/usr/bin/env bash
# setup-containers.sh — put this folder at /opt/ros-containers and say what to do next.
#
#   ./setup-containers.sh             copy to /opt/ros-containers (asks before replacing files)
#   ./setup-containers.sh --dry-run   show what would be copied, change nothing
#   ./setup-containers.sh --yes       no questions
#
# Run it from the clone of the repo, as your user (sudo is used for /opt).
# It only copies files. It does not install, build or start anything.
# Safe to re-run: use it again after editing the repo, to push the changes to /opt.
# Files that exist only in /opt (for example a hand-made file) are never deleted.
set -euo pipefail

TARGET="${ROS_CONTAINERS_TARGET:-/opt/ros-containers}"
SRC="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m  %s\n' "$*"; }
warn() { printf '\033[1;33mwarn\033[0m  %s\n' "$*"; }
die()  { printf '\033[1;31mfail\033[0m  %s\n' "$*" >&2; exit 1; }

yes=false; dry=false
for arg in "$@"; do
    case "${arg}" in
        --yes|-y)   yes=true ;;
        --dry-run)  dry=true ;;
        -h|--help)  sed -n '2,10s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)          die "unknown option: ${arg} (see --help)" ;;
    esac
done
[ "${EUID}" -ne 0 ] || die "run as your normal user, not root (sudo is used where needed)"
compgen -G "${SRC}/*/compose.yaml" >/dev/null || die "no ros1/ros2 folders next to this script (${SRC})"

# run a command with sudo only when it is needed for this path
as_owner() { if [ -w "$1" ] || { [ ! -e "$1" ] && [ -w "$(dirname "$1")" ]; }; then shift; "$@"; else shift; sudo "$@"; fi; }

# containers in this repo (folders with a compose.yaml)
names=(); for d in "${SRC}"/*/; do [ -f "${d}compose.yaml" ] && names+=("$(basename "${d}")"); done

# --- already in place? --------------------------------------------------------
if [ "$(readlink -f "${TARGET}" 2>/dev/null || true)" = "${SRC}" ]; then
    ok "this folder already is ${TARGET}; nothing to copy"
    copied=false
else
    info "Copying ${SRC}/  ->  ${TARGET}/"
    command -v docker >/dev/null || warn "docker is not installed yet; the next steps need it (host/setup.sh installs it)"
    if [ -d "${TARGET}" ] && [ -n "$(ls -A "${TARGET}" 2>/dev/null)" ]; then
        if command -v rsync >/dev/null; then
            changes="$(rsync -a --dry-run --itemize-changes --exclude=.git/ "${SRC}/" "${TARGET}/" | grep -v '^\.d' || true)"
            if [ -z "${changes}" ]; then ok "${TARGET} is already up to date"; copied=false
            else
                echo "${changes}" | sed 's/^/    /' | head -40
                [ "$(echo "${changes}" | wc -l)" -le 40 ] || echo "    ... and more"
                copied=true
            fi
        else
            warn "rsync is missing; every file would be overwritten (sudo dnf install rsync to see a diff first)"
            copied=true
        fi
        "${copied}" && warn "Files that differ in ${TARGET} will be overwritten. Files only in ${TARGET} are kept."
    else
        copied=true
        echo "    (${TARGET} is new or empty)"
    fi
    if "${copied}"; then
        if "${dry}"; then
            info "dry run: nothing copied"
        else
            if ! "${yes}"; then
                read -r -p "Continue? [y/N] " a; [[ "${a}" =~ ^[Yy]$ ]] || die "cancelled, nothing changed"
            fi
            as_owner "${TARGET}" mkdir -p "${TARGET}"
            as_owner "${TARGET}" chown "$(id -u):$(id -g)" "${TARGET}"
            if command -v rsync >/dev/null; then rsync -a --exclude=.git/ "${SRC}/" "${TARGET}/"
            else cp -a "${SRC}/." "${TARGET}/"; fi
            ok "copied to ${TARGET}"
        fi
    fi
fi
"${dry}" && exit 0

# --- what to do next ------------------------------------------------------------
echo
info "Next steps"
if ! command -v docker >/dev/null || ! docker info >/dev/null 2>&1; then
    echo "  0. Docker must work for your user first. Run host/setup.sh (reboot when it asks), then try: docker info"
    echo "     If the NVIDIA GPU is used: ls /etc/cdi/nvidia.yaml  (else: sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml)"
    echo
fi
echo "  A fresh machine, build from scratch:"
for n in "${names[@]}"; do
    echo "      cd ${TARGET}/${n} && ./install.sh --enable && ./build.sh"
done
echo
echo "  A machine you are restoring from a backup (drive or copied folder):"
echo "      bash <backup>/ros-containers/sync.sh import       # restores images + data, runs install.sh itself"
echo
echo "  Then start and enter (after install.sh --enable they start at boot):"
for n in "${names[@]}"; do
    case "${n}" in ros1) cmd=1 ;; ros2) cmd=2 ;; *) cmd="" ;; esac
    echo "      sudo systemctl start ${n}${cmd:+ && ${cmd}}"
done
echo
echo "  Backups later:  ${TARGET}/sync.sh export"
echo "  After you edit files in the repo, run ./setup-containers.sh again to update ${TARGET}."
