# Proxyctl — VLESS / VMess (Nix + GUI)

Manage **VLESS** and **VMess** share links with **xray-core**. Nix setup follows the same pattern as [`../librelane`](../librelane): `devops/flake.nix` on **Nixpkgs 25.05**, cached `nix develop`, and `./run.sh` bootstrap.

## Quick start

```bash
chmod +x run.sh
./run.sh                 # desktop GUI
./run.sh --cli -- list   # CLI inside the Nix env
./run.sh --prep-only     # fetch packages only
./run.sh --force-setup   # rebuild cached Nix env
```

`./run.sh` installs Nix **2.28.5** if needed (same pin as LibreLane / NixOS 25.05), then provides `xray`, `jq`, Python + Tk, `proxyctl`, and `proxy-gui`.

### GUI

1. Press **＋** and paste a `vless://…` or `vmess://…` link  
2. Click a config to **select** it (row turns **green**)  
3. Press the **green Start** button to connect  
4. After a successful connect, the button becomes a **red Stop** control  
5. Status colors:
   - **Yellow** — failed to add a config  
   - **Orange** — connection / tunnel failure  
   - **Green** — selected config / Start  
   - **Red** — Stop  

Local endpoints: SOCKS5 `127.0.0.1:10808`, HTTP `127.0.0.1:10809`. Configs and runtime state live under `.proxy-data/` (or `PROXY_DATA_DIR`).

### CLI

```bash
./run.sh --cli -- add "vless://uuid@host:443?type=ws&security=tls#name"
./run.sh --cli -- add "vmess://BASE64_JSON"
./run.sh --cli -- list
./run.sh --cli -- select name
./run.sh --cli -- start
./run.sh --cli -- stop
./run.sh --cli -- status
./run.sh --cli -- test
```

Or enter the shell:

```bash
nix develop devops --accept-flake-config
proxyctl list
proxy-gui
```

## Layout

```
run.sh                 # Nix bootstrap + GUI/CLI launch
scripts/host-prep.sh   # host preflight (from LibreLane pattern)
devops/flake.nix       # Nixpkgs 25.05 + apps
devops/app-shell.nix   # proxyctl / proxy-gui wrappers
src/proxyctl/          # Python CLI + GUI + parsers
```

## Protocols

| Scheme | Notes |
|--------|--------|
| `vless://` | UUID `@` host, query `type`, `security` (`tls` / `reality`), `flow`, `pbk`, `sid`, … |
| `vmess://` | Standard base64 JSON (`add`, `port`, `id`, `net`, `tls`, `path`, …); URL-style also accepted |
