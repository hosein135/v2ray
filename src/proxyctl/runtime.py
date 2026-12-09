"""Start / stop a local xray process for the selected proxy."""

from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import time
from pathlib import Path
from typing import Any

from .parse import ProxyConfig, build_outbound
from .store import get_config, get_connected_id, runtime_dir, set_connected

SOCKS_PORT = int(os.environ.get("PROXY_SOCKS_PORT", "10808"))
HTTP_PORT = int(os.environ.get("PROXY_HTTP_PORT", "10809"))


class RuntimeError_(RuntimeError):
    """Connection / process failures."""


def _xray_bin() -> str:
    env = os.environ.get("XRAY_BIN")
    if env and Path(env).exists():
        return env
    found = shutil.which("xray")
    if found:
        return found
    raise RuntimeError_("xray binary not found on PATH (enter the Nix shell or install xray)")


def pid_file() -> Path:
    return runtime_dir() / "xray.pid"


def config_file() -> Path:
    return runtime_dir() / "config.json"


def log_file() -> Path:
    return runtime_dir() / "xray.log"


def build_xray_config(cfg: ProxyConfig) -> dict[str, Any]:
    outbound = build_outbound(cfg)
    tag = outbound["tag"]
    return {
        "log": {"loglevel": "warning", "access": str(log_file().with_name("access.log"))},
        "inbounds": [
            {
                "tag": "socks-in",
                "port": SOCKS_PORT,
                "listen": "127.0.0.1",
                "protocol": "socks",
                "settings": {"auth": "noauth", "udp": True},
            },
            {
                "tag": "http-in",
                "port": HTTP_PORT,
                "listen": "127.0.0.1",
                "protocol": "http",
            },
        ],
        "outbounds": [
            outbound,
            {"tag": "direct", "protocol": "freedom"},
            {"tag": "block", "protocol": "blackhole"},
        ],
        "routing": {
            "domainStrategy": "IPIfNonMatch",
            "rules": [
                {"type": "field", "outboundTag": "direct", "ip": ["geoip:private"]},
                {"type": "field", "network": "tcp,udp", "outboundTag": tag},
            ],
        },
    }


def is_running() -> bool:
    pid = read_pid()
    if pid is None:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def read_pid() -> int | None:
    path = pid_file()
    if not path.exists():
        return None
    try:
        return int(path.read_text(encoding="utf-8").strip())
    except ValueError:
        return None


def gnome_proxy(enable: bool) -> str | None:
    """Best-effort GNOME system proxy. Returns a warning string if skipped."""
    if not shutil.which("gsettings"):
        return "gsettings not available — set proxy manually if needed"
    try:
        if enable:
            subprocess.run(
                ["gsettings", "set", "org.gnome.system.proxy", "mode", "manual"],
                check=False,
                capture_output=True,
            )
            subprocess.run(
                ["gsettings", "set", "org.gnome.system.proxy.socks", "host", "127.0.0.1"],
                check=False,
                capture_output=True,
            )
            subprocess.run(
                ["gsettings", "set", "org.gnome.system.proxy.socks", "port", str(SOCKS_PORT)],
                check=False,
                capture_output=True,
            )
            subprocess.run(
                [
                    "gsettings",
                    "set",
                    "org.gnome.system.proxy",
                    "ignore-hosts",
                    "['localhost','127.0.0.1']",
                ],
                check=False,
                capture_output=True,
            )
        else:
            subprocess.run(
                ["gsettings", "set", "org.gnome.system.proxy", "mode", "none"],
                check=False,
                capture_output=True,
            )
    except Exception as exc:
        return f"could not update GNOME proxy: {exc}"
    return None


def stop() -> None:
    gnome_proxy(False)
    pid = read_pid()
    if pid is not None:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
        for _ in range(20):
            try:
                os.kill(pid, 0)
            except OSError:
                break
            time.sleep(0.1)
        else:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
    if pid_file().exists():
        pid_file().unlink(missing_ok=True)
    set_connected(None)


def start(config_id: str, *, test: bool = True) -> dict[str, Any]:
    cfg = get_config(config_id)
    if is_running():
        stop()

    xray_cfg = build_xray_config(cfg)
    cfg_path = config_file()
    cfg_path.write_text(json.dumps(xray_cfg, indent=2) + "\n", encoding="utf-8")

    log_path = log_file()
    xray = _xray_bin()
    with log_path.open("ab") as logfh:
        proc = subprocess.Popen(
            [xray, "run", "-config", str(cfg_path)],
            stdout=logfh,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
    pid_file().write_text(str(proc.pid) + "\n", encoding="utf-8")

    # Wait until SOCKS port accepts connections
    up = False
    for _ in range(30):
        if proc.poll() is not None:
            tail = _tail_log(40)
            set_connected(None)
            raise RuntimeError_(f"xray exited early (code {proc.returncode}).\n{tail}")
        if _port_open("127.0.0.1", SOCKS_PORT):
            up = True
            break
        time.sleep(0.2)

    if not up:
        stop()
        raise RuntimeError_("xray did not open the local SOCKS port")

    warn = gnome_proxy(True)
    set_connected(cfg.id)

    result: dict[str, Any] = {
        "ok": True,
        "config_id": cfg.id,
        "name": cfg.display_name,
        "socks": f"127.0.0.1:{SOCKS_PORT}",
        "http": f"127.0.0.1:{HTTP_PORT}",
        "pid": proc.pid,
        "warning": warn,
        "external_ip": None,
    }
    if test:
        ip = test_tunnel()
        result["external_ip"] = ip
        if not ip:
            # Local listener is up but tunnel failed — still connected locally;
            # surface as soft failure for the GUI (orange).
            result["ok"] = False
            result["error"] = "tunnel test failed — server unreachable or blocked"
    return result


def test_tunnel(timeout: float = 10.0) -> str | None:
    curl = shutil.which("curl")
    if not curl:
        return None
    try:
        out = subprocess.check_output(
            [
                curl,
                "-s",
                "--max-time",
                str(int(timeout)),
                "--socks5-hostname",
                f"127.0.0.1:{SOCKS_PORT}",
                "https://api.ipify.org",
            ],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=timeout + 2,
        )
    except Exception:
        return None
    ip = (out or "").strip()
    if ip.count(".") == 3 and all(p.isdigit() for p in ip.split(".")):
        return ip
    return None


def status() -> dict[str, Any]:
    running = is_running()
    return {
        "running": running,
        "pid": read_pid() if running else None,
        "connected_id": get_connected_id(),
        "socks": f"127.0.0.1:{SOCKS_PORT}",
        "http": f"127.0.0.1:{HTTP_PORT}",
        "config": str(config_file()) if config_file().exists() else None,
    }


def _port_open(host: str, port: int) -> bool:
    import socket

    try:
        with socket.create_connection((host, port), timeout=0.3):
            return True
    except OSError:
        return False


def _tail_log(n: int = 40) -> str:
    path = log_file()
    if not path.exists():
        return "(no log)"
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        return "\n".join(lines[-n:])
    except OSError:
        return "(could not read log)"
