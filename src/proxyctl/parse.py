"""Parse vless:// and vmess:// share links into structured configs."""

from __future__ import annotations

import base64
import json
import re
import uuid
from dataclasses import asdict, dataclass, field
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse


class ParseError(ValueError):
    """Raised when a share URI cannot be parsed."""


@dataclass
class ProxyConfig:
    id: str
    protocol: str  # vless | vmess
    name: str
    uri: str
    host: str
    port: int
    uuid: str
    network: str = "tcp"
    security: str = "none"
    encryption: str = "none"
    flow: str = ""
    sni: str = ""
    host_header: str = ""
    path: str = "/"
    fingerprint: str = ""
    public_key: str = ""
    short_id: str = ""
    # vmess-only
    alter_id: int = 0
    cipher: str = "auto"
    extra: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "ProxyConfig":
        known = {f.name for f in cls.__dataclass_fields__.values()}  # type: ignore[attr-defined]
        filtered = {k: v for k, v in data.items() if k in known}
        return cls(**filtered)

    @property
    def server_label(self) -> str:
        return f"{self.host}:{self.port}"

    @property
    def display_name(self) -> str:
        return self.name or f"{self.protocol}-{self.host}"


def _safe_tag(name: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9_-]", "_", name or "proxy")[:40]
    return cleaned or "proxy"


def _urldecode(value: str) -> str:
    return unquote(value.replace("+", " "))


def _b64decode(data: str) -> bytes:
    padded = data.strip() + "=" * (-len(data.strip()) % 4)
    for decoder in (base64.urlsafe_b64decode, base64.b64decode):
        try:
            return decoder(padded)
        except Exception:
            continue
    raise ParseError("Invalid base64 payload in URI")


def parse_uri(uri: str) -> ProxyConfig:
    raw = (uri or "").strip()
    if not raw:
        raise ParseError("Empty URI")
    lower = raw.lower()
    if lower.startswith("vless://"):
        return _parse_vless(raw)
    if lower.startswith("vmess://"):
        return _parse_vmess(raw)
    raise ParseError("URI must start with vless:// or vmess://")


def _parse_vless(uri: str) -> ProxyConfig:
    # vless://uuid@host:port?query#name
    if "#" in uri:
        body, frag = uri.split("#", 1)
        name = _urldecode(frag) or "vless-proxy"
    else:
        body, name = uri, "vless-proxy"

    rest = body[len("vless://") :]
    if "@" not in rest:
        raise ParseError("Invalid VLESS URI — missing '@'")
    user, authority = rest.split("@", 1)
    user_id = user.strip()
    try:
        uuid.UUID(user_id)
    except ValueError as exc:
        raise ParseError(f"Invalid VLESS UUID: {user_id}") from exc

    if "?" in authority:
        host_port, qs = authority.split("?", 1)
        query = {k: v[-1] for k, v in parse_qs(qs, keep_blank_values=True).items()}
    else:
        host_port, query = authority, {}

    host, port = _split_host_port(host_port, default_port=443)
    net = query.get("type", "tcp") or "tcp"
    sec = query.get("security", "none") or "none"
    host_header = query.get("host") or host
    sni = query.get("sni") or host_header
    path = query.get("path") or "/"
    if net == "grpc" and "serviceName" in query:
        path = query["serviceName"]

    return ProxyConfig(
        id=str(uuid.uuid4()),
        protocol="vless",
        name=name,
        uri=uri.strip(),
        host=host,
        port=port,
        uuid=user_id,
        network=net,
        security=sec,
        encryption=query.get("encryption", "none") or "none",
        flow=query.get("flow", "") or "",
        sni=sni,
        host_header=host_header,
        path=path,
        fingerprint=query.get("fp", "") or "",
        public_key=query.get("pbk", "") or "",
        short_id=query.get("sid", "") or "",
    )


def _parse_vmess(uri: str) -> ProxyConfig:
    payload = uri[len("vmess://") :].strip()
    # Standard: base64(JSON). Also accept vmess://uuid@host:port?... (rare).
    if "@" in payload and not payload.startswith("{") and "://" not in payload[:20]:
        # Try JSON first via base64; if that fails, treat as URL-style.
        try:
            decoded = _b64decode(payload).decode("utf-8")
            if decoded.lstrip().startswith("{"):
                return _vmess_from_json(uri, json.loads(decoded))
        except Exception:
            pass
        return _parse_vmess_url_style(uri, payload)

    try:
        decoded = _b64decode(payload).decode("utf-8")
        data = json.loads(decoded)
    except Exception as exc:
        raise ParseError(f"Invalid VMess URI — expected base64 JSON: {exc}") from exc
    return _vmess_from_json(uri, data)


def _vmess_from_json(uri: str, data: dict[str, Any]) -> ProxyConfig:
    host = str(data.get("add") or data.get("host") or "").strip()
    if not host:
        raise ParseError("VMess JSON missing server address (add)")
    try:
        port = int(data.get("port") or 443)
    except (TypeError, ValueError) as exc:
        raise ParseError("VMess JSON has invalid port") from exc
    user_id = str(data.get("id") or "").strip()
    if not user_id:
        raise ParseError("VMess JSON missing id (UUID)")
    name = str(data.get("ps") or data.get("remark") or "vmess-proxy")
    net = str(data.get("net") or "tcp")
    tls = str(data.get("tls") or "").lower()
    security = "tls" if tls in ("tls", "xtls", "1", "true") else "none"
    if str(data.get("security") or "").lower() == "reality":
        security = "reality"
    path = str(data.get("path") or "/")
    host_header = str(data.get("host") or host)
    sni = str(data.get("sni") or data.get("peer") or host_header)
    try:
        alter_id = int(data.get("aid") or data.get("alterId") or 0)
    except (TypeError, ValueError):
        alter_id = 0
    cipher = str(data.get("scy") or data.get("security") or "auto")
    if cipher.lower() in ("tls", "xtls", "reality", "none", ""):
        cipher = "auto"

    return ProxyConfig(
        id=str(uuid.uuid4()),
        protocol="vmess",
        name=name,
        uri=uri.strip(),
        host=host,
        port=port,
        uuid=user_id,
        network=net,
        security=security,
        encryption="auto",
        flow="",
        sni=sni,
        host_header=host_header,
        path=path or "/",
        fingerprint=str(data.get("fp") or ""),
        public_key=str(data.get("pbk") or ""),
        short_id=str(data.get("sid") or ""),
        alter_id=alter_id,
        cipher=cipher or "auto",
        extra={"type": data.get("type", "none"), "v": data.get("v", "2")},
    )


def _parse_vmess_url_style(uri: str, rest: str) -> ProxyConfig:
    """Fallback: vmess://uuid@host:port?net=ws&tls=tls&...#name"""
    if "#" in rest:
        body, frag = rest.split("#", 1)
        name = _urldecode(frag) or "vmess-proxy"
    else:
        body, name = rest, "vmess-proxy"
    if "@" not in body:
        raise ParseError("Invalid VMess URL-style URI — missing '@'")
    user_id, authority = body.split("@", 1)
    if "?" in authority:
        host_port, qs = authority.split("?", 1)
        query = {k: v[-1] for k, v in parse_qs(qs, keep_blank_values=True).items()}
    else:
        host_port, query = authority, {}
    host, port = _split_host_port(host_port, default_port=443)
    tls = (query.get("tls") or query.get("security") or "").lower()
    security = "tls" if tls in ("tls", "xtls", "1", "true") else "none"
    return ProxyConfig(
        id=str(uuid.uuid4()),
        protocol="vmess",
        name=name,
        uri=uri.strip(),
        host=host,
        port=port,
        uuid=user_id.strip(),
        network=query.get("type") or query.get("net") or "tcp",
        security=security,
        path=query.get("path") or "/",
        host_header=query.get("host") or host,
        sni=query.get("sni") or query.get("host") or host,
        fingerprint=query.get("fp") or "",
        alter_id=int(query.get("aid") or 0),
        cipher=query.get("scy") or "auto",
    )


def _split_host_port(host_port: str, default_port: int) -> tuple[str, int]:
    host_port = host_port.strip()
    if host_port.startswith("["):
        # IPv6 [::1]:443
        if "]" not in host_port:
            raise ParseError(f"Invalid IPv6 host: {host_port}")
        host = host_port[1 : host_port.index("]")]
        rest = host_port[host_port.index("]") + 1 :]
        port = int(rest[1:]) if rest.startswith(":") and rest[1:] else default_port
        return host, port
    if host_port.count(":") == 1:
        host, port_s = host_port.rsplit(":", 1)
        if not port_s.isdigit():
            raise ParseError(f"Invalid port: {port_s}")
        return host, int(port_s)
    return host_port, default_port


def build_outbound(cfg: ProxyConfig) -> dict[str, Any]:
    """Build an xray outbound object for this config."""
    tag = _safe_tag(cfg.name)
    stream: dict[str, Any] = {"network": cfg.network or "tcp"}

    if cfg.network == "ws":
        stream["wsSettings"] = {
            "path": cfg.path or "/",
            "headers": {"Host": cfg.host_header or cfg.host},
        }
    elif cfg.network == "grpc":
        service = (cfg.path or "").lstrip("/") or "GunService"
        stream["grpcSettings"] = {"serviceName": service}
    elif cfg.network == "h2" or cfg.network == "http":
        stream["network"] = "h2"
        stream["httpSettings"] = {
            "path": cfg.path or "/",
            "host": [cfg.host_header or cfg.host],
        }

    fp = cfg.fingerprint or "chrome"
    if cfg.security == "tls":
        stream["security"] = "tls"
        stream["tlsSettings"] = {
            "serverName": cfg.sni or cfg.host,
            "fingerprint": fp,
            "allowInsecure": False,
        }
    elif cfg.security == "reality":
        stream["security"] = "reality"
        stream["realitySettings"] = {
            "serverName": cfg.sni or cfg.host,
            "fingerprint": fp,
            "publicKey": cfg.public_key,
            "shortId": cfg.short_id,
        }
    else:
        stream["security"] = "none"

    if cfg.protocol == "vless":
        user: dict[str, Any] = {
            "id": cfg.uuid,
            "encryption": cfg.encryption or "none",
        }
        if cfg.flow:
            user["flow"] = cfg.flow
        return {
            "tag": tag,
            "protocol": "vless",
            "settings": {
                "vnext": [
                    {
                        "address": cfg.host,
                        "port": cfg.port,
                        "users": [user],
                    }
                ]
            },
            "streamSettings": stream,
        }

    if cfg.protocol == "vmess":
        return {
            "tag": tag,
            "protocol": "vmess",
            "settings": {
                "vnext": [
                    {
                        "address": cfg.host,
                        "port": cfg.port,
                        "users": [
                            {
                                "id": cfg.uuid,
                                "alterId": cfg.alter_id,
                                "security": cfg.cipher or "auto",
                            }
                        ],
                    }
                ]
            },
            "streamSettings": stream,
        }

    raise ParseError(f"Unsupported protocol: {cfg.protocol}")
