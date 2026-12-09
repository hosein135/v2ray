#!/usr/bin/env bash
# Host preflight sourced by run.sh (adapted from ../librelane/scripts/host-prep.sh).
# Expects the caller to define info, warn, and error.

host_fs_free_bytes() {
    local kb
    kb="$(df -P -k "$1" 2>/dev/null | awk 'NR==2 { print $4 }')"
    if [ -z "${kb}" ] || ! [ "${kb}" -ge 0 ] 2>/dev/null; then
        return 1
    fi
    printf '%s' $((kb * 1024))
}

host_fmt_bytes() {
    awk -v b="$1" 'BEGIN {
        if (b >= 1073741824) printf "%.1f GiB", b / 1073741824
        else if (b >= 1048576) printf "%.0f MiB", b / 1048576
        else printf "%d B", b + 0
    }'
}

host_file_hash() {
    local f="$1" sum=""
    [ -f "${f}" ] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        sum="$(sha256sum "${f}" | awk '{print $1}')" || return 1
    elif command -v shasum >/dev/null 2>&1; then
        sum="$(shasum -a 256 "${f}" | awk '{print $1}')" || return 1
    elif command -v openssl >/dev/null 2>&1; then
        sum="$(openssl dgst -sha256 "${f}" | awk '{print $NF}')" || return 1
    else
        return 1
    fi
    [ -n "${sum}" ] || return 1
    printf '%s\n' "${sum}"
}

host_http_get() {
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fL --progress-bar -o "${out}" "${url}"
        return $?
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -O "${out}" "${url}"
        return $?
    fi
    error "Need curl or wget to download ${url}"
    return 1
}

host_is_nixos() {
    [ -f /etc/NIXOS ] || [ -d /run/current-system ]
}

host_as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        return 1
    fi
}

host_ensure_user_nix_dir() {
    mkdir -p "${HOME}/.local/state/nix" "${HOME}/.cache/nix" 2>/dev/null || true
}

# If invoked with sudo, re-exec as the real desktop user (keeps $HOME / Nix profile).
host_rerun_as_desktop_user() {
    local script="$1"
    shift
    if [ "$(id -u)" -ne 0 ]; then
        return 0
    fi
    local user="${SUDO_USER:-}"
    if [ -z "${user}" ] || [ "${user}" = "root" ]; then
        warn "Running as root with no SUDO_USER — continuing as root."
        return 0
    fi
    info "sudo detected — continuing as ${user}"
    if command -v runuser >/dev/null 2>&1; then
        exec runuser -u "${user}" -- "${script}" "$@"
    fi
    exec sudo -u "${user}" -H -- "${script}" "$@"
}

host_pkg_install() {
    local pkgs=("$@")
    if command -v apt-get >/dev/null 2>&1; then
        host_as_root apt-get update -qq || true
        host_as_root apt-get install -y "${pkgs[@]}"
        return $?
    fi
    if command -v dnf >/dev/null 2>&1; then
        host_as_root dnf install -y "${pkgs[@]}"
        return $?
    fi
    if command -v pacman >/dev/null 2>&1; then
        host_as_root pacman -Sy --noconfirm "${pkgs[@]}"
        return $?
    fi
    if command -v zypper >/dev/null 2>&1; then
        host_as_root zypper install -y "${pkgs[@]}"
        return $?
    fi
    if command -v brew >/dev/null 2>&1; then
        brew install "${pkgs[@]}"
        return $?
    fi
    return 1
}

host_ensure_git_and_curl() {
    local need=()
    command -v git >/dev/null 2>&1 || need+=(git)
    command -v curl >/dev/null 2>&1 || need+=(curl)
    if [ "${#need[@]}" -eq 0 ]; then
        return 0
    fi
    info "Installing missing tools: ${need[*]}"
    host_pkg_install "${need[@]}"
}

host_ensure_commands() {
    local missing=() c
    for c in "$@"; do
        command -v "${c}" >/dev/null 2>&1 || missing+=("${c}")
    done
    if [ "${#missing[@]}" -eq 0 ]; then
        return 0
    fi
    host_pkg_install "${missing[@]}"
}

host_nix_parse_version() {
    local bin="$1" ver
    ver="$("${bin}" --version 2>/dev/null | head -1 || true)"
    if [[ "${ver}" =~ ([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
        printf '%s %s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
        return 0
    fi
    return 1
}

host_nix_select_bin() {
    local cand
    for cand in \
        "$(command -v nix 2>/dev/null || true)" \
        "${HOME:-}/.nix-profile/bin/nix" \
        /nix/var/nix/profiles/default/bin/nix \
        /run/current-system/sw/bin/nix
    do
        [ -n "${cand}" ] && [ -x "${cand}" ] || continue
        if "${cand}" --version >/dev/null 2>&1; then
            printf '%s\n' "${cand}"
            return 0
        fi
    done
    return 1
}

host_check_free_space() {
    local quiet="${1:-false}"
    local need="${PROXY_NIX_FREE_BYTES:-$((2 * 1024 * 1024 * 1024))}"
    local path free
    if [ -d /nix/store ]; then
        path=/nix/store
    elif [ -d /nix ]; then
        path=/nix
    else
        path="${HOME:-/}"
    fi
    free="$(host_fs_free_bytes "${path}" || echo 0)"
    if [ "${free}" -lt "${need}" ] 2>/dev/null; then
        error "Need about $(host_fmt_bytes "${need}") free near ${path} (have $(host_fmt_bytes "${free}"))."
        error "Override with PROXY_NIX_FREE_BYTES=..."
        return 1
    fi
    if [ "${quiet}" != true ]; then
        info "Disk OK near ${path}: $(host_fmt_bytes "${free}") free"
    fi
    return 0
}

host_prepare_git() {
    local root="$1"
    [ -e "${root}/.git" ] || return 0
    command -v git >/dev/null 2>&1 || return 0
    (
        cd "${root}"
        git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
    )
}
