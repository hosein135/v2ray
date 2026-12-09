"""Persist the list of proxy configs and selection state."""

from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path
from typing import Any

from .parse import ProxyConfig, parse_uri


def data_dir() -> Path:
    raw = os.environ.get("PROXY_DATA_DIR")
    if raw:
        path = Path(raw)
    else:
        root = os.environ.get("PROXY_ROOT")
        if root and (Path(root) / ".proxy-data").exists():
            path = Path(root) / ".proxy-data"
        elif root and os.access(root, os.W_OK):
            path = Path(root) / ".proxy-data"
        else:
            xdg = os.environ.get("XDG_DATA_HOME") or str(Path.home() / ".local" / "share")
            path = Path(xdg) / "proxyctl"
    path.mkdir(parents=True, exist_ok=True)
    return path


def configs_path() -> Path:
    return data_dir() / "configs.json"


def runtime_dir() -> Path:
    path = data_dir() / "runtime"
    path.mkdir(parents=True, exist_ok=True)
    return path


def _atomic_write(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=".tmp-", suffix=".json")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, indent=2, ensure_ascii=False)
            fh.write("\n")
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def load_state() -> dict[str, Any]:
    path = configs_path()
    if not path.exists():
        return {"configs": [], "selected_id": None, "connected_id": None}
    with path.open(encoding="utf-8") as fh:
        data = json.load(fh)
    data.setdefault("configs", [])
    data.setdefault("selected_id", None)
    data.setdefault("connected_id", None)
    return data


def save_state(state: dict[str, Any]) -> None:
    _atomic_write(configs_path(), state)


def list_configs() -> list[ProxyConfig]:
    state = load_state()
    return [ProxyConfig.from_dict(item) for item in state["configs"]]


def get_selected_id() -> str | None:
    return load_state().get("selected_id")


def get_connected_id() -> str | None:
    return load_state().get("connected_id")


def set_selected(config_id: str | None) -> None:
    state = load_state()
    if config_id is not None:
        ids = {c["id"] for c in state["configs"]}
        if config_id not in ids:
            raise KeyError(f"Unknown config id: {config_id}")
    state["selected_id"] = config_id
    save_state(state)


def set_connected(config_id: str | None) -> None:
    state = load_state()
    state["connected_id"] = config_id
    save_state(state)


def add_config(uri: str) -> ProxyConfig:
    cfg = parse_uri(uri)
    state = load_state()
    # Replace same name+server if user re-adds
    existing = [
        c
        for c in state["configs"]
        if not (
            c.get("protocol") == cfg.protocol
            and c.get("host") == cfg.host
            and c.get("port") == cfg.port
            and c.get("uuid") == cfg.uuid
        )
    ]
    existing.append(cfg.to_dict())
    state["configs"] = existing
    state["selected_id"] = cfg.id
    save_state(state)
    return cfg


def remove_config(config_id: str) -> None:
    state = load_state()
    before = len(state["configs"])
    state["configs"] = [c for c in state["configs"] if c.get("id") != config_id]
    if len(state["configs"]) == before:
        raise KeyError(f"Unknown config id: {config_id}")
    if state.get("selected_id") == config_id:
        state["selected_id"] = state["configs"][0]["id"] if state["configs"] else None
    if state.get("connected_id") == config_id:
        state["connected_id"] = None
    save_state(state)


def get_config(config_id: str) -> ProxyConfig:
    for cfg in list_configs():
        if cfg.id == config_id:
            return cfg
    raise KeyError(f"Unknown config id: {config_id}")


def find_by_name(name: str) -> ProxyConfig:
    needle = name.lower()
    matches = [c for c in list_configs() if needle in c.name.lower() or needle in c.id.lower()]
    if not matches:
        raise KeyError(f"No config matching '{name}'")
    if len(matches) > 1:
        tags = ", ".join(m.name for m in matches)
        raise KeyError(f"Multiple matches: {tags}")
    return matches[0]
