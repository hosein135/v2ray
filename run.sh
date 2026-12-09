#!/usr/bin/env bash
# =============================================================================
# run.sh — Nix setup-or-start for the VLESS/VMess proxy GUI (Linux / macOS / WSL)
#
# Pattern adapted from ../librelane/run.sh:
#   host prep → pin Nix 2.28.5 → cache `nix develop devops` → launch GUI
#
# Usage:
#   ./run.sh                # GUI
#   ./run.sh --cli          # interactive hint / drop to shell tools
#   ./run.sh --cli -- list  # run proxyctl with args
#   ./run.sh --force-setup
#   ./run.sh --prep-only
#   ./run.sh --help
# =============================================================================
set -euo pipefail

RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[proxy]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[proxy]${NC}  $*"; }
error() { echo -e "${RED}[proxy]${NC} $*" >&2; }
step()  { echo -e "${CYAN}[proxy]${NC}  $*"; }

sanitize_shell_file() {
    local f="$1"
    [ -f "${f}" ] || return 0
    if ! grep -q $'\r' "${f}" 2>/dev/null; then
        return 0
    fi
    warn "Fixing Windows (CRLF) line endings in $(basename "${f}") ..."
    local tmp="${f}.lf.$$"
    tr -d '\r' < "${f}" > "${tmp}" && mv -f "${tmp}" "${f}"
}

sanitize_shell_file "${BASH_SOURCE[0]}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"
READY_MARKER="${SCRIPT_DIR}/.proxy-nix-ready"
BOOTSTRAP_DIR="${SCRIPT_DIR}/.proxy-bootstrap"
BOOTSTRAP_BIN="${BOOTSTRAP_DIR}/bin"
FLAKE_DIR="${SCRIPT_DIR}/devops"
sanitize_shell_file "${SCRIPT_DIR}/scripts/host-prep.sh"
# shellcheck source=scripts/host-prep.sh
. "${SCRIPT_DIR}/scripts/host-prep.sh"

NIX_PIN_VERSION="2.28.5"
NIX_PIN_MAJOR=2
NIX_PIN_MINOR=28
NIX_PIN_PATCH=5
NIX_INSTALL_URL="https://releases.nixos.org/nix/nix-${NIX_PIN_VERSION}/install"
SYSTEM_CACHE_ROOT="${XDG_CACHE_HOME:-${HOME}/.cache}/proxyctl-nix"
SYSTEM_CACHE=""
SYSTEM_PROFILE=""
SYSTEM_DEVENV=""
SYSTEM_READY=""
SYSTEM_LOCK=""

FORCE_SETUP=false
PREP_ONLY=false
DO_LAUNCH=false
WANT_CLI=false
CLI_ARGS=()
RUN_SH_ARGS=()

for arg in "$@"; do
    case "$arg" in
        --help|-h)
            cat <<'EOF'
VLESS / VMess proxy manager — Nix setup or start (Linux / macOS / WSL).

  ./run.sh                 launch the GUI
  ./run.sh --cli           print CLI usage (tools on PATH inside Nix)
  ./run.sh --cli -- list   run: proxyctl list
  ./run.sh --force-setup   rebuild the cached Nix env
  ./run.sh --prep-only     install Nix packages only

Uses Nix 2.28.5 (NixOS 25.05) and devops/flake.nix (xray, jq, Python/Tk).
sudo ./run.sh continues as the user who invoked sudo.
EOF
            exit 0 ;;
        --__launch)    DO_LAUNCH=true ;;
        --force-setup) FORCE_SETUP=true ;;
        --prep-only)   PREP_ONLY=true ;;
        --cli)         WANT_CLI=true ;;
        --) ;;
        *)
            if [ "${WANT_CLI}" = true ]; then
                CLI_ARGS+=("$arg")
            else
                warn "Unknown argument: $arg"
            fi
            ;;
    esac
done

# Re-parse so `--cli -- list` works cleanly
if [ "${WANT_CLI}" = true ]; then
    CLI_ARGS=()
    saw_cli=false
    for arg in "$@"; do
        if [ "${arg}" = "--cli" ]; then
            saw_cli=true
            continue
        fi
        if [ "${saw_cli}" = true ] && [ "${arg}" = "--" ]; then
            continue
        fi
        if [ "${saw_cli}" = true ]; then
            case "${arg}" in
                --force-setup|--prep-only|--__launch|--help|-h) ;;
                *) CLI_ARGS+=("$arg") ;;
            esac
        fi
    done
fi

source_nix_profile() {
    if [ -f /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh ]; then
        # shellcheck source=/dev/null
        . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
    elif [ -f "${HOME}/.nix-profile/etc/profile.d/nix.sh" ]; then
        # shellcheck source=/dev/null
        . "${HOME}/.nix-profile/etc/profile.d/nix.sh"
    elif [ -f /etc/profile.d/nix.sh ]; then
        # shellcheck source=/dev/null
        . /etc/profile.d/nix.sh
    fi
}

enable_flakes() {
    export NIX_PATH=""
    export NIX_CONFIG="${NIX_CONFIG:-}
experimental-features = nix-command flakes
substituters = https://cache.nixos.org
trusted-public-keys = cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=
tarball-ttl = 31536000
warn-dirty = false
"
}

nix_cmd() {
    "${NIX_BIN:-nix}" --accept-flake-config "$@"
}

file_hash() {
    host_file_hash "$1"
}

init_system_cache_paths() {
    local key
    if [ ! -f "${FLAKE_DIR}/flake.nix" ]; then
        error "flake.nix missing in ${FLAKE_DIR}"
        exit 1
    fi
    key="$(file_hash "${FLAKE_DIR}/flake.nix")-$(file_hash "${FLAKE_DIR}/app-shell.nix" 2>/dev/null || echo none)-$(file_hash "${FLAKE_DIR}/flake.lock" 2>/dev/null || echo none)"
    SYSTEM_CACHE="${SYSTEM_CACHE_ROOT}/${key}"
    SYSTEM_PROFILE="${SYSTEM_CACHE}/profile"
    SYSTEM_DEVENV="${SYSTEM_CACHE}/devenv.sh"
    SYSTEM_READY="${SYSTEM_CACHE}/ready"
    SYSTEM_LOCK="${SYSTEM_CACHE}/flake.lock"
}

prepend_bootstrap_path() {
    if [ -d "${BOOTSTRAP_BIN}" ]; then
        case ":${PATH}:" in
            *":${BOOTSTRAP_BIN}:"*) ;;
            *) export PATH="${BOOTSTRAP_BIN}:${PATH}" ;;
        esac
    fi
}

nix_present() {
    source_nix_profile || true
    if command -v nix >/dev/null 2>&1; then
        return 0
    fi
    if [ -x /nix/var/nix/profiles/default/bin/nix ]; then
        export PATH="/nix/var/nix/profiles/default/bin:${PATH}"
        command -v nix >/dev/null 2>&1 && return 0
    fi
    if [ -x "${HOME}/.nix-profile/bin/nix" ]; then
        export PATH="${HOME}/.nix-profile/bin:${PATH}"
        command -v nix >/dev/null 2>&1 && return 0
    fi
    return 1
}

nix_activate_bin() {
    local bin="$1" dir
    NIX_BIN="${bin}"
    export NIX_BIN
    dir="$(dirname "${bin}")"
    case ":${PATH}:" in
        *":${dir}:"*) ;;
        *) export PATH="${dir}:${PATH}" ;;
    esac
    hash -r 2>/dev/null || true
}

nix_version_is_pinned() {
    [ "$1" -eq "${NIX_PIN_MAJOR}" ] \
        && [ "$2" -eq "${NIX_PIN_MINOR}" ] \
        && [ "$3" -eq "${NIX_PIN_PATCH}" ]
}

is_wsl() {
    if [ -n "${WSL_DISTRO_NAME:-}" ] || [ -n "${WSL_INTEROP:-}" ]; then
        return 0
    fi
    if [ -r /proc/version ] && grep -qiE '(microsoft|wsl)' /proc/version 2>/dev/null; then
        return 0
    fi
    return 1
}

is_macos() { [ "$(uname -s)" = Darwin ]; }
is_linux() { [ "$(uname -s)" = Linux ]; }

systemd_running() {
    [ -d /run/systemd/system ] || return 1
    command -v systemctl >/dev/null 2>&1 || return 1
    case "$(systemctl is-system-running 2>/dev/null || true)" in
        running|degraded) return 0 ;;
        *) return 1 ;;
    esac
}

can_install_nix_daemon() {
    [ "$(id -u)" -eq 0 ] || command -v sudo >/dev/null 2>&1
}

detect_nix_install_mode() {
    if is_macos; then echo "daemon"; return; fi
    if is_wsl; then echo "no-daemon"; return; fi
    if is_linux; then
        if systemd_running && can_install_nix_daemon; then
            echo "daemon"
        else
            echo "no-daemon"
        fi
        return
    fi
    echo "no-daemon"
}

ensure_curl() {
    prepend_bootstrap_path
    if command -v curl >/dev/null 2>&1; then
        return 0
    fi
    host_ensure_git_and_curl || true
    command -v curl >/dev/null 2>&1
}

ensure_bootstrap_tools() {
    if ! command -v git >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
        host_ensure_git_and_curl \
            || warn "Could not install missing git/curl with the system package manager."
    fi
    ensure_curl || {
        error "curl is required to install Nix."
        exit 1
    }
}

nix_install_pinned() {
    local installer flags mode
    if host_is_nixos; then
        error "Nix is not available on this NixOS system generation."
        return 1
    fi
    ensure_curl || return 1
    export USER="${USER:-$(id -un 2>/dev/null || echo root)}"
    export NIX_INSTALLER_YES=1
    export NIX_INSTALLER_NO_CHANNEL_ADD=1
    mkdir -p "${BOOTSTRAP_DIR}/tmp"
    installer="${BOOTSTRAP_DIR}/tmp/nix-installer.sh"
    host_http_get "${NIX_INSTALL_URL}" "${installer}" || return 1
    chmod +x "${installer}"
    mode="$(detect_nix_install_mode)"
    case "${mode}" in
        daemon) flags="--daemon --yes --no-channel-add" ;;
        *) flags="--no-daemon --yes --no-channel-add" ;;
    esac
    info "Installing Nix ${NIX_PIN_VERSION} (${flags})"
    if [ "${mode}" != "daemon" ]; then
        host_ensure_user_nix_dir || return 1
    fi
    # shellcheck disable=SC2086
    if ! sh "${installer}" ${flags}; then
        if [ "${mode}" = "daemon" ]; then
            warn "Daemon install failed — retrying single-user"
            host_ensure_user_nix_dir || return 1
            sh "${installer}" --no-daemon --yes --no-channel-add || return 1
        else
            return 1
        fi
    fi
    rm -f "${installer}"
    source_nix_profile || true
    local best
    best="$(host_nix_select_bin)" || {
        error "Nix installed but not on PATH. Open a new terminal and re-run."
        return 1
    }
    nix_activate_bin "${best}"
    info "Nix installed: $("${NIX_BIN}" --version 2>/dev/null || true)"
}

ensure_nix() {
    source_nix_profile || true
    enable_flakes
    local best maj min pat
    if nix_present || host_nix_select_bin >/dev/null 2>&1; then
        best="$(host_nix_select_bin)" || true
        if [ -n "${best}" ]; then
            nix_activate_bin "${best}"
            if read -r maj min pat < <(host_nix_parse_version "${NIX_BIN}"); then
                if ! nix_version_is_pinned "${maj}" "${min}" "${pat}"; then
                    warn "Nix ${maj}.${min}.${pat} found (pinned target is ${NIX_PIN_VERSION}). Continuing."
                else
                    info "Nix ${maj}.${min}.${pat}"
                fi
            fi
            return 0
        fi
    fi
    step "Nix not found — installing Nix ${NIX_PIN_VERSION} ..."
    nix_install_pinned || exit 1
}

nix_env_ready() {
    source_nix_profile || true
    enable_flakes
    command -v nix >/dev/null 2>&1 || return 1
    [ -f "${FLAKE_DIR}/flake.nix" ] || return 1
    [ -n "${SYSTEM_READY}" ] && [ -f "${SYSTEM_READY}" ] || return 1
    [ -e "${SYSTEM_PROFILE}" ] || return 1
    [ -f "${FLAKE_DIR}/flake.lock" ] || return 1
    return 0
}

invalidate_system_nix_cache() {
    rm -f "${READY_MARKER}" "${SYSTEM_READY}" "${SYSTEM_DEVENV}"
    if [ -n "${SYSTEM_PROFILE}" ]; then
        rm -f "${SYSTEM_PROFILE}" "${SYSTEM_PROFILE}"-*-link 2>/dev/null || true
        rm -rf "${SYSTEM_PROFILE}" 2>/dev/null || true
    fi
}

realize_nix_shell() {
    mkdir -p "${SYSTEM_CACHE}"
    source_nix_profile || true
    enable_flakes
    step "Fetching Nix packages (xray, Python/Tk, jq) …"
    nix_cmd develop "${FLAKE_DIR}" \
        --profile "${SYSTEM_PROFILE}" \
        --print-build-logs \
        --no-update-lock-file \
        --command true
    if nix_cmd print-dev-env "${FLAKE_DIR}" --offline --no-update-lock-file \
        2>/dev/null | tr -d '\r' > "${SYSTEM_DEVENV}.tmp"; then
        mv -f "${SYSTEM_DEVENV}.tmp" "${SYSTEM_DEVENV}"
        sanitize_shell_file "${SYSTEM_DEVENV}"
    else
        rm -f "${SYSTEM_DEVENV}.tmp"
        warn "nix print-dev-env failed — later runs will use nix develop --offline"
    fi
    cp -f "${FLAKE_DIR}/flake.lock" "${SYSTEM_LOCK}" 2>/dev/null || true
    date -u +"%Y-%m-%dT%H:%M:%SZ" > "${SYSTEM_READY}"
    date -u +"%Y-%m-%dT%H:%M:%SZ" > "${READY_MARKER}"
    info "Nix packages cached → ${SYSTEM_CACHE}"
}

setup_first_time() {
    step "Preparing Nix environment …"
    ensure_bootstrap_tools
    ensure_nix
    realize_nix_shell
}

export_runtime_env() {
    export PROXY_ROOT="${SCRIPT_DIR}"
    if [ -z "${PROXY_DATA_DIR:-}" ]; then
        case "${SCRIPT_DIR}" in
            /mnt/*)
                export PROXY_DATA_DIR="${HOME}/.local/share/proxyctl"
                ;;
            *)
                export PROXY_DATA_DIR="${SCRIPT_DIR}/.proxy-data"
                ;;
        esac
    fi
    mkdir -p "${PROXY_DATA_DIR}"
}

launch_app() {
    export_runtime_env
    if [ "${PREP_ONLY}" = true ]; then
        info "Prep-only — Nix env ready."
        return 0
    fi
    if [ "${WANT_CLI}" = true ]; then
        if [ "${#CLI_ARGS[@]}" -eq 0 ]; then
            info "CLI ready. Examples:"
            info "  proxyctl add \"vless://...\""
            info "  proxyctl add \"vmess://...\""
            info "  proxyctl list"
            info "  proxyctl select <name>"
            info "  proxyctl start"
            info "  proxyctl stop"
            info "  proxy-gui"
            exec bash
        fi
        exec proxyctl "${CLI_ARGS[@]}"
    fi
    step "Starting GUI …"
    exec proxy-gui
}

run_inside_nix() {
    step "Nix environment ready — launching …"
    if [ -f "${SYSTEM_DEVENV}" ]; then
        info "Using cached Nix env"
        sanitize_shell_file "${SYSTEM_DEVENV}"
        set +u
        # shellcheck disable=SC1090
        . "${SYSTEM_DEVENV}"
        set -u
        cd "${SCRIPT_DIR}"
        launch_app
    else
        nix_cmd develop "${FLAKE_DIR}" \
            --profile "${SYSTEM_PROFILE}" \
            --offline \
            --command bash "${SCRIPT_DIR}/run.sh" --__launch "$@"
    fi
}

main() {
    if [ "${DO_LAUNCH}" = true ]; then
        # Re-apply flags for nested launch
        for arg in "$@"; do
            case "$arg" in
                --prep-only) PREP_ONLY=true ;;
                --cli) WANT_CLI=true ;;
            esac
        done
        if [ "${WANT_CLI}" = true ]; then
            CLI_ARGS=()
            saw=false
            for arg in "$@"; do
                if [ "${arg}" = "--cli" ]; then saw=true; continue; fi
                if [ "${saw}" = true ]; then
                    case "${arg}" in
                        --prep-only|--__launch|--force-setup) ;;
                        --) ;;
                        *) CLI_ARGS+=("$arg") ;;
                    esac
                fi
            done
        fi
        launch_app
        exit 0
    fi

    RUN_SH_ARGS=("$@")
    host_rerun_as_desktop_user "${SCRIPT_DIR}/run.sh" "$@" || exit 1
    case "$(uname -s)" in
        Linux|Darwin) ;;
        *) error "Unsupported OS: $(uname -s). Use Linux, macOS, or WSL."; exit 1 ;;
    esac
    init_system_cache_paths
    export_runtime_env
    ensure_bootstrap_tools
    host_prepare_git "${SCRIPT_DIR}" || true
    if [ "${FORCE_SETUP}" = true ]; then
        invalidate_system_nix_cache
    fi
    host_check_free_space || exit 1
    ensure_nix

    if [ "${FORCE_SETUP}" = true ]; then
        invalidate_system_nix_cache
        setup_first_time
    elif nix_env_ready; then
        info "Nix environment already cached — starting."
        source_nix_profile || true
        enable_flakes
    else
        setup_first_time
    fi

    if [ "${PREP_ONLY}" = true ]; then
        run_inside_nix --prep-only
        exit 0
    fi

    if [ "${WANT_CLI}" = true ]; then
        run_inside_nix --cli -- "${CLI_ARGS[@]+"${CLI_ARGS[@]}"}"
        exit 0
    fi

    run_inside_nix
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    main "$@"
fi
