#!/usr/bin/env bash
# install-vless.sh — Run this ONCE to install the `vless` command system-wide.
# Fully OFFLINE: installs xray-core and jq from the local ./assets folder.
# (Populate ./assets on an internet-connected machine with: bash download-assets.sh)
# After that, just use: vless add / start / stop / restart / list / remove / status / test
set -euo pipefail

RED='\033[0;31m'; GRN='\033[0;32m'; YLW='\033[1;33m'; BLU='\033[0;34m'; NC='\033[0m'
ok()   { echo -e "  ${GRN}✔${NC}  $*"; }
fail() { echo -e "  ${RED}✗${NC}  $*"; exit 1; }
warn() { echo -e "  ${YLW}⚠${NC}  $*"; }
hdr()  { echo -e "\n${BLU}▶${NC} $*"; }

[[ $EUID -eq 0 ]] || fail "Run as root: sudo bash install-vless.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASSETS="$SCRIPT_DIR/assets"

# ── 1. Install xray-core (from local assets, no internet) ────────────────────
hdr "xray-core (offline)"
install_xray_dats() {
    # geoip/geosite are needed for the "geoip:private" routing rule
    local src="$1"
    mkdir -p /usr/local/share/xray
    [[ -f "$src/geoip.dat"   ]] && install -m 644 "$src/geoip.dat"   /usr/local/share/xray/
    [[ -f "$src/geosite.dat" ]] && install -m 644 "$src/geosite.dat" /usr/local/share/xray/
    return 0
}

if [[ -x /usr/local/bin/xray ]]; then
    ok "already installed: $(/usr/local/bin/xray version 2>/dev/null | head -1)"
else
    XRAY_ZIP=$(ls "$ASSETS"/Xray-*.zip 2>/dev/null | head -1 || true)
    if [[ -f "$ASSETS/xray" ]]; then
        # preferred: pre-extracted files — needs no extra tools at all
        install -m 755 "$ASSETS/xray" /usr/local/bin/xray
        install_xray_dats "$ASSETS"
        ok "xray-core installed from local binary"
    elif [[ -n "$XRAY_ZIP" ]]; then
        # fallback: official release zip (requires unzip)
        command -v unzip >/dev/null 2>&1 || fail "unzip is required to extract $(basename "$XRAY_ZIP")
       (tip: pre-extract it so no unzip is needed — see download-assets.sh)"
        TMP=$(mktemp -d)
        unzip -oq "$XRAY_ZIP" -d "$TMP" || { rm -rf "$TMP"; fail "could not extract $XRAY_ZIP"; }
        [[ -f "$TMP/xray" ]] || { rm -rf "$TMP"; fail "no 'xray' binary inside $XRAY_ZIP"; }
        install -m 755 "$TMP/xray" /usr/local/bin/xray
        install_xray_dats "$TMP"
        rm -rf "$TMP"
        ok "xray-core installed from $(basename "$XRAY_ZIP")"
    else
        fail "xray not found in $ASSETS/
       Place the raw 'xray' binary (+ geoip.dat / geosite.dat) there, or the
       official release zip (e.g. Xray-linux-64.zip).
       On an internet-connected machine you can run: bash download-assets.sh"
    fi
fi

# ── 2. Install jq from local assets (needed by the vless CLI) ────────────────
hdr "jq (offline)"
if command -v jq >/dev/null 2>&1; then
    ok "already installed: $(jq --version)"
elif [[ -f "$ASSETS/jq" ]]; then
    install -m 755 "$ASSETS/jq" /usr/local/bin/jq
    ok "jq installed from local assets: $(jq --version)"
else
    fail "jq not found — place a static linux jq binary at $ASSETS/jq
       On an internet-connected machine you can run: bash download-assets.sh"
fi

# ── 3. Ensure correct config path ────────────────────────────────────────────
hdr "config directory"
mkdir -p /usr/local/etc/xray
CONFIG="/usr/local/etc/xray/config.json"
if [[ ! -f "$CONFIG" ]]; then
    cat > "$CONFIG" <<'EOF'
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "socks-in",
      "port": 10808,
      "listen": "127.0.0.1",
      "protocol": "socks",
      "settings": { "auth": "noauth", "udp": true }
    },
    {
      "tag": "http-in",
      "port": 10809,
      "listen": "127.0.0.1",
      "protocol": "http"
    }
  ],
  "outbounds": [
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block",  "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "type": "field", "outboundTag": "direct", "ip": ["geoip:private"] }
    ]
  }
}
EOF
    ok "base config written → $CONFIG"
else
    ok "config already exists"
fi

# ── 4. systemd service ────────────────────────────────────────────────────────
hdr "systemd service"
cat > /etc/systemd/system/xray.service <<EOF
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls/xray-core
After=network.target nss-lookup.target

[Service]
User=root
Environment=XRAY_LOCATION_ASSET=/usr/local/share/xray
ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable xray
ok "xray.service enabled"

# ── 5. Write the `vless` CLI tool to /usr/local/bin/vless ────────────────────
hdr "installing 'vless' command"

cat > /usr/local/bin/vless <<'VLESS_EOF'
#!/usr/bin/env bash
# vless — manage VLESS proxies via xray-core
#
# Commands:
#   vless add    "vless://..."     add (and activate) a VLESS proxy
#   vless list                     list all configured proxies
#   vless remove <tag>             remove a proxy by tag
#   vless start                    start xray + enable system proxy
#   vless stop                     stop xray + disable system proxy
#   vless restart                  restart xray + re-enable system proxy
#   vless status                   show service status
#   vless test                     test proxy connectivity

CONFIG="/usr/local/etc/xray/config.json"
SOCKS_PORT=10808
HTTP_PORT=10809

# ── Colour helpers ────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
    GRN=$'\033[32m'; RED=$'\033[31m'; YLW=$'\033[33m'; BLU=$'\033[34m'; NC=$'\033[0m'
else
    GRN=""; RED=""; YLW=""; BLU=""; NC=""
fi
ok()   { echo "  ${GRN}✔${NC}  $*"; }
fail() { echo "  ${RED}✗${NC}  $*"; exit 1; }
warn() { echo "  ${YLW}⚠${NC}  $*"; }
hdr()  { echo; echo "${BLU}▶${NC} $*"; }

need_root() {
    [[ $EUID -eq 0 ]] || fail "This command needs sudo.  Run: sudo vless ${ORIG_ARGS[*]}"
}

# ── Helpers ───────────────────────────────────────────────────────────────────
urldecode() {
    local s="${1//+/ }"
    printf '%b' "${s//%/\\x}"
}

safe_tag() {
    local t
    t=$(printf '%s' "$1" | sed 's/[^A-Za-z0-9_-]/_/g' | cut -c1-40)
    printf '%s' "${t:-vless_proxy}"
}

active_tag() {
    jq -r '[.routing.rules[]? | select(.network and .outboundTag)]
           | (last // {}) | .outboundTag // empty' "$CONFIG"
}

save_config() {
    # stdin → $CONFIG (only written if jq produced valid output)
    local new
    new=$(cat)
    [[ -n "$new" ]] || fail "failed to update config"
    printf '%s\n' "$new" > "$CONFIG"
    ok "config saved → $CONFIG"
}

# ── VLESS URI parser ──────────────────────────────────────────────────────────
# Sets: P_NAME P_UUID P_HOST P_PORT P_ENC P_NET P_SEC P_SNI P_WSHOST P_WSPATH
#       P_FLOW P_FP P_PBK P_SID
parse_uri() {
    local uri name body uuid rest host_port qs="" host port kv k v
    read -r uri <<< "$1"   # trim surrounding whitespace
    [[ "$uri" == vless://* ]] || fail "Not a valid VLESS URI — must start with vless://"

    if [[ "$uri" == *#* ]]; then
        name=$(urldecode "${uri#*#}")
    else
        name="vless-proxy"
    fi
    body="${uri%%#*}"
    body="${body#vless://}"
    [[ "$body" == *@* ]] || fail "Invalid VLESS URI — missing '@'"
    uuid="${body%%@*}"
    rest="${body#*@}"

    if [[ "$rest" == *\?* ]]; then
        host_port="${rest%%\?*}"
        qs="${rest#*\?}"
    else
        host_port="$rest"
    fi

    if [[ "$host_port" == \[* ]]; then          # IPv6: [::1]:443
        host="${host_port%%]*}"; host="${host#\[}"
        port="${host_port##*]}"; port="${port#:}"
    elif [[ "$host_port" == *:* ]]; then
        host="${host_port%:*}"
        port="${host_port##*:}"
    else
        host="$host_port"
        port=443
    fi
    [[ "$port" =~ ^[0-9]+$ ]] || fail "Invalid port in URI: '$port'"

    declare -gA Q=()
    local -a pairs=()
    IFS='&' read -ra pairs <<< "$qs"
    for kv in "${pairs[@]}"; do
        [[ -z "$kv" ]] && continue
        k="${kv%%=*}"
        [[ "$kv" == *=* ]] && v="${kv#*=}" || v=""
        Q[$k]=$(urldecode "$v")
    done

    P_NAME="$name"; P_UUID="$uuid"; P_HOST="$host"; P_PORT="$port"
    P_ENC="${Q[encryption]:-none}"
    P_NET="${Q[type]:-tcp}"
    P_SEC="${Q[security]:-none}"
    P_WSHOST="${Q[host]:-$host}"
    P_SNI="${Q[sni]:-$P_WSHOST}"
    P_WSPATH="${Q[path]:-/}"
    P_FLOW="${Q[flow]:-}"
    P_FP="${Q[fp]:-}"
    P_PBK="${Q[pbk]:-}"
    P_SID="${Q[sid]:-}"
}

build_outbound() {
    jq -n \
        --arg tag "$(safe_tag "$P_NAME")" \
        --arg host "$P_HOST" --argjson port "$P_PORT" \
        --arg uuid "$P_UUID" --arg enc "$P_ENC" --arg flow "$P_FLOW" \
        --arg net "$P_NET" --arg sec "$P_SEC" --arg sni "$P_SNI" \
        --arg wshost "$P_WSHOST" --arg path "$P_WSPATH" \
        --arg fp "$P_FP" --arg pbk "$P_PBK" --arg sid "$P_SID" '
        {
          tag: $tag,
          protocol: "vless",
          settings: { vnext: [ { address: $host, port: $port,
                                 users: [ { id: $uuid, encryption: $enc, flow: $flow } ] } ] },
          streamSettings: (
            { network: $net }
            + (if $net == "ws" then
                 { wsSettings: { path: $path, headers: { Host: $wshost } } }
               elif $net == "grpc" then
                 { grpcSettings: { serviceName: ($path | sub("^/+"; "")) } }
               else {} end)
            + (if $sec == "tls" then
                 { security: "tls",
                   tlsSettings: { serverName: $sni,
                                  fingerprint: (if $fp == "" then "chrome" else $fp end),
                                  allowInsecure: false } }
               elif $sec == "reality" then
                 { security: "reality",
                   realitySettings: { serverName: $sni,
                                      fingerprint: (if $fp == "" then "chrome" else $fp end),
                                      publicKey: $pbk, shortId: $sid } }
               else { security: "none" } end)
          )
        }'
}

# ── Commands ──────────────────────────────────────────────────────────────────
cmd_add() {
    need_root
    parse_uri "$1"
    local ob tag
    ob=$(build_outbound) || fail "failed to build outbound config"
    tag=$(jq -r '.tag' <<< "$ob")

    hdr "Adding proxy: $P_NAME"
    echo "  server  : $P_HOST:$P_PORT"
    echo "  network : $P_NET  path=$P_WSPATH  host=$P_WSHOST"
    echo "  security: $P_SEC"

    # replace same-tag outbound, ensure fallbacks, route all traffic through it
    jq --argjson ob "$ob" --arg tag "$tag" '
        .outbounds = ([$ob] + [ .outbounds[] | select(.tag != $tag) ])
        | (if any(.outbounds[]; .tag == "direct") then .
           else .outbounds += [{tag:"direct", protocol:"freedom"}] end)
        | (if any(.outbounds[]; .tag == "block") then .
           else .outbounds += [{tag:"block", protocol:"blackhole"}] end)
        | .routing.rules = (
            [ .routing.rules[]?
              | select( (((.network // "") != "") and ((.outboundTag // "") != "direct")) | not ) ]
            + [ {type:"field", network:"tcp,udp", outboundTag:$tag} ])
    ' "$CONFIG" | save_config
    ok "active proxy → $tag"
    systemctl restart xray 2>/dev/null
    cmd_test
}

cmd_list() {
    local cur rows i=1 tag srv net act
    cur=$(active_tag)
    rows=$(jq -r '.outbounds[]? | select(.protocol == "vless")
        | [ .tag,
            (.settings.vnext[0].address + ":" + (.settings.vnext[0].port | tostring)),
            (.streamSettings.network // "tcp") ] | @tsv' "$CONFIG")
    if [[ -z "$rows" ]]; then
        echo "  No VLESS proxies configured."
        echo "  Add one: vless add \"vless://...\""
        return
    fi
    printf '\n  %-4s%-36s%-30s%-6s  %s\n' "#" "TAG" "SERVER" "NET" "STATUS"
    echo "  $(printf '─%.0s' {1..78})"
    while IFS=$'\t' read -r tag srv net; do
        if [[ "$tag" == "$cur" ]]; then act="${GRN}● active${NC}"; else act="○"; fi
        printf '  %-4s%-36s%-30s%-6s  %s\n' "$i" "$tag" "$srv" "$net" "$act"
        ((i++))
    done <<< "$rows"
    echo
    echo "  SOCKS5 → 127.0.0.1:$SOCKS_PORT"
    echo "  HTTP   → 127.0.0.1:$HTTP_PORT"
    echo
}

cmd_remove() {
    need_root
    local name="$1" tag matches n
    tag=$(safe_tag "$name")
    if [[ $(jq --arg tag "$tag" '[.outbounds[]? | select(.tag == $tag)] | length' "$CONFIG") -eq 0 ]]; then
        # try partial (case-insensitive) match
        matches=$(jq -r --arg n "$name" '
            .outbounds[]? | .tag // empty
            | select(ascii_downcase | contains($n | ascii_downcase))' "$CONFIG")
        n=$(grep -c . <<< "$matches" || true)
        [[ "$n" -eq 0 ]] && fail "No proxy found matching '$name'"
        [[ "$n" -gt 1 ]] && fail "Multiple matches: $(tr '\n' ' ' <<< "$matches")— be more specific"
        tag="$matches"
    fi
    jq --arg tag "$tag" '
        .outbounds = [ .outbounds[] | select(.tag != $tag) ]
        | .routing.rules = [ .routing.rules[]? | select(.outboundTag != $tag) ]
    ' "$CONFIG" | save_config
    systemctl restart xray 2>/dev/null
    ok "removed: $tag"
}

gnome_proxy() {
    # Enable or disable the GNOME system-wide proxy (best-effort).
    if ! command -v gsettings >/dev/null 2>&1; then
        warn "gsettings not available — set proxy manually in your network settings"
        return
    fi
    if [[ "$1" == "on" ]]; then
        gsettings set org.gnome.system.proxy mode 'manual'            2>/dev/null
        gsettings set org.gnome.system.proxy.socks host '127.0.0.1'   2>/dev/null
        gsettings set org.gnome.system.proxy.socks port "$SOCKS_PORT" 2>/dev/null
        gsettings set org.gnome.system.proxy ignore-hosts "['localhost','127.0.0.1']" 2>/dev/null
        ok "system proxy ON  → 127.0.0.1:$SOCKS_PORT"
    else
        gsettings set org.gnome.system.proxy mode 'none' 2>/dev/null
        ok "system proxy OFF"
    fi
}

cmd_start() {
    need_root
    hdr "Starting VPN"
    systemctl start xray
    ok "xray service started"
    gnome_proxy on
    cmd_test
}

cmd_stop() {
    need_root
    hdr "Stopping VPN"
    gnome_proxy off
    systemctl stop xray
    ok "xray service stopped"
}

cmd_restart() {
    need_root
    hdr "Restarting VPN"
    systemctl restart xray
    ok "xray service restarted"
    gnome_proxy on
    cmd_test
}

cmd_status() {
    local state proxy
    state=$(systemctl is-active xray 2>/dev/null || true)
    proxy=$(gsettings get org.gnome.system.proxy mode 2>/dev/null | tr -d "'" || true)
    echo
    if [[ "$state" == "active" ]]; then
        echo "  xray service : ${GRN}running${NC}"
    else
        echo "  xray service : ${RED}${state:-unknown}${NC}"
    fi
    if [[ "$proxy" == "manual" ]]; then
        echo "  system proxy : ${GRN}on${NC}"
    else
        echo "  system proxy : off"
    fi
    echo
    systemctl status xray --no-pager -l || true
}

cmd_test() {
    hdr "Proxy test"
    local i ip up=0

    # 1) local check — no internet needed: is xray listening on the SOCKS port?
    for i in {1..6}; do
        if timeout 0.5 bash -c "exec 3<>/dev/tcp/127.0.0.1/$SOCKS_PORT" 2>/dev/null; then
            up=1; break
        fi
        sleep 0.5
    done
    if [[ $up -eq 1 ]]; then
        ok "xray is listening on 127.0.0.1:$SOCKS_PORT"
    else
        warn "nothing listening on 127.0.0.1:$SOCKS_PORT — is xray running?"
        echo "  check logs: sudo journalctl -u xray -n 30"
        return
    fi

    # 2) tunnel check — goes through the VPN itself (skipped with: vless test --local)
    if [[ "${1:-}" == "--local" ]]; then
        ok "local-only test done (skipped external IP check)"
        return
    fi
    ip=$(curl -s --max-time 10 --socks5 "127.0.0.1:$SOCKS_PORT" https://api.ipify.org || true)
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ok "connected!  external IP via VPN: ${GRN}${ip}${NC}"
    else
        warn "tunnel test failed — server unreachable or no internet"
        echo "  check logs: sudo journalctl -u xray -n 30"
    fi
}

usage() {
    cat <<'USAGE'
usage: vless command ...

Manage VLESS proxies via xray-core

commands:
  add "vless://..."   add a vless:// proxy
  list                list configured proxies
  remove <tag>        remove a proxy by tag (or partial name)
  start               start xray + enable system proxy
  stop                disable system proxy + stop xray
  restart             restart xray + re-enable system proxy
  status              show service + proxy status
  test [--local]      test proxy (--local skips the external IP check)

examples:
  sudo vless add "vless://uuid@host:port?type=ws&...#name"
  sudo vless start      # starts xray AND enables system proxy
  sudo vless stop       # disables system proxy AND stops xray
  sudo vless restart
       vless status
       vless list
  sudo vless remove my-proxy
       vless test
USAGE
}

# ── Dispatch ──────────────────────────────────────────────────────────────────
ORIG_ARGS=("$@")

# allow passing a URI directly: vless "vless://..."
if [[ "${1:-}" == vless://* ]]; then
    set -- add "$@"
fi

case "${1:-}" in
    add)     [[ -n "${2:-}" ]] || fail "usage: vless add \"vless://...\""; cmd_add "$2" ;;
    list)    cmd_list ;;
    remove)  [[ -n "${2:-}" ]] || fail "usage: vless remove <tag>"; cmd_remove "$2" ;;
    start)   cmd_start ;;
    stop)    cmd_stop ;;
    restart) cmd_restart ;;
    status)  cmd_status ;;
    test)    cmd_test "${2:-}" ;;
    ""|-h|--help|help) usage ;;
    *)       usage; exit 1 ;;
esac
VLESS_EOF

chmod +x /usr/local/bin/vless
ok "'vless' command installed → /usr/local/bin/vless"

# ── 6. Start service ──────────────────────────────────────────────────────────
hdr "starting xray"
systemctl restart xray
sleep 1
STATUS=$(systemctl is-active xray 2>/dev/null || echo "failed")
if [[ "$STATUS" == "active" ]]; then
    ok "xray is running"
else
    warn "xray didn't start — check: sudo journalctl -u xray -n 20"
fi

# ── Done ──────────────────────────────────────────────────────────────────────
echo ""
echo -e "  ${GRN}Installation complete!${NC}"
echo ""
echo "  Now add your first proxy:"
echo -e "    ${BLU}sudo vless add \"vless://...\"${NC}"
echo ""
echo "  All available commands:"
echo "    sudo vless add \"vless://...\"   # add a proxy"
echo "    sudo vless list                # list proxies"
echo "    sudo vless remove <tag>        # remove a proxy"
echo "    sudo vless start               # start xray + enable system proxy"
echo "    sudo vless stop                # disable system proxy + stop xray"
echo "    sudo vless restart             # restart xray + re-enable system proxy"
echo "         vless status              # show service + proxy status"
echo "         vless test                # test connectivity"
echo ""
