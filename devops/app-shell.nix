# SPDX-License-Identifier: MIT
# Dev shell and wrapped CLI/GUI using Nix-store tools only.
{
  pkgs,
  lib,
  projectRoot, # flake eval hint; scripts resolve PROXY_ROOT at runtime
}:
let
  pythonEnv = pkgs.python3.withPackages (
    ps: with ps; [
      tkinter
    ]
  );

  resolveRoot = ''
    resolve_proxy_root() {
      if [ -n "''${PROXY_ROOT:-}" ] && [ -f "''${PROXY_ROOT}/src/proxyctl/__main__.py" ]; then
        printf '%s\n' "''${PROXY_ROOT}"
        return 0
      fi
      local dir="''${PWD}"
      while [ -n "$dir" ] && [ "$dir" != "/" ]; do
        if [ -f "$dir/src/proxyctl/__main__.py" ]; then
          printf '%s\n' "$dir"
          return 0
        fi
        dir="$(dirname "$dir")"
      done
      echo "proxyctl: could not find project root (src/proxyctl/__main__.py)" >&2
      echo "Set PROXY_ROOT to the repo root or run from the project tree." >&2
      return 1
    }
  '';

  exportAppEnv = ''
    ${resolveRoot}
    PROXY_ROOT="$(resolve_proxy_root)"
    export PROXY_ROOT
    export PYTHONPATH="''${PROXY_ROOT}/src''${PYTHONPATH:+:$PYTHONPATH}"
    export PYTHONNOUSERSITE=1
    if [ -z "''${PROXY_DATA_DIR:-}" ]; then
      if [ -d "''${PROXY_ROOT}/.proxy-data" ] || [ -w "''${PROXY_ROOT}" ]; then
        export PROXY_DATA_DIR="''${PROXY_ROOT}/.proxy-data"
      else
        export PROXY_DATA_DIR="''${XDG_DATA_HOME:-$HOME/.local/share}/proxyctl"
      fi
    fi
    mkdir -p "''${PROXY_DATA_DIR}"
    export PATH="${pythonEnv}/bin:${pkgs.xray}/bin:${pkgs.jq}/bin:${pkgs.curl}/bin:$PATH"
  '';

  proxyctl = pkgs.writeShellScriptBin "proxyctl" ''
    set -euo pipefail
    ${exportAppEnv}
    exec "${pythonEnv}/bin/python" -m proxyctl "$@"
  '';

  proxy-gui = pkgs.writeShellScriptBin "proxy-gui" ''
    set -euo pipefail
    ${exportAppEnv}
    exec "${pythonEnv}/bin/python" -m proxyctl.gui "$@"
  '';

  shell = pkgs.mkShell {
    packages = [
      pythonEnv
      proxyctl
      proxy-gui
      pkgs.xray
      pkgs.jq
      pkgs.curl
      pkgs.git
      pkgs.coreutils
      pkgs.gnumake
    ];

    shellHook = ''
      ${exportAppEnv}
      export PROXY_NIX=1
      echo "Proxy shell — Python: ${pythonEnv}/bin/python"
      echo "  Repo root: $PROXY_ROOT"
      echo "  Data dir:  $PROXY_DATA_DIR"
      echo "  proxyctl   — CLI (vless + vmess)"
      echo "  proxy-gui  — desktop GUI"
      echo "  xray: $(command -v xray)"
    '';
  };
in
{
  inherit pythonEnv proxyctl proxy-gui shell;
}
