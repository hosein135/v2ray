"""Command-line interface for proxyctl."""

from __future__ import annotations

import argparse
import json
import sys

from . import __version__
from .parse import ParseError
from .runtime import RuntimeError_, start, status, stop, test_tunnel
from .store import (
    add_config,
    find_by_name,
    get_selected_id,
    list_configs,
    remove_config,
    set_selected,
)


def _ok(msg: str) -> None:
    print(f"  ✔  {msg}")


def _fail(msg: str, code: int = 1) -> None:
    print(f"  ✗  {msg}", file=sys.stderr)
    raise SystemExit(code)


def cmd_add(args: argparse.Namespace) -> None:
    try:
        cfg = add_config(args.uri)
    except ParseError as exc:
        _fail(str(exc))
    _ok(f"added {cfg.protocol} → {cfg.display_name} ({cfg.server_label})")
    print(f"     id: {cfg.id}")
    print(f"     selected (use: proxyctl start)")


def cmd_list(_: argparse.Namespace) -> None:
    configs = list_configs()
    selected = get_selected_id()
    st = status()
    connected = st.get("connected_id")
    if not configs:
        print("  No proxies configured.")
        print('  Add one: proxyctl add "vless://..."  or  proxyctl add "vmess://..."')
        return
    print()
    print(f"  {'#':<4}{'PROTO':<8}{'NAME':<28}{'SERVER':<28}{'STATUS'}")
    print("  " + "─" * 78)
    for i, cfg in enumerate(configs, 1):
        marks = []
        if cfg.id == selected:
            marks.append("selected")
        if cfg.id == connected and st.get("running"):
            marks.append("connected")
        status_s = ", ".join(marks) if marks else "—"
        print(
            f"  {i:<4}{cfg.protocol:<8}{cfg.display_name[:27]:<28}"
            f"{cfg.server_label[:27]:<28}{status_s}"
        )
    print()
    print(f"  SOCKS5 → {st['socks']}")
    print(f"  HTTP   → {st['http']}")
    print()


def cmd_select(args: argparse.Namespace) -> None:
    try:
        cfg = find_by_name(args.name) if not _looks_like_uuid(args.name) else None
        if cfg is None:
            from .store import get_config

            cfg = get_config(args.name)
    except KeyError as exc:
        _fail(str(exc))
    set_selected(cfg.id)
    _ok(f"selected → {cfg.display_name}")


def cmd_remove(args: argparse.Namespace) -> None:
    try:
        if _looks_like_uuid(args.name):
            remove_config(args.name)
            _ok(f"removed {args.name}")
            return
        cfg = find_by_name(args.name)
        remove_config(cfg.id)
        _ok(f"removed {cfg.display_name}")
    except KeyError as exc:
        _fail(str(exc))


def cmd_start(args: argparse.Namespace) -> None:
    selected = get_selected_id()
    if args.name:
        try:
            cfg = find_by_name(args.name) if not _looks_like_uuid(args.name) else None
            if cfg is None:
                from .store import get_config

                cfg = get_config(args.name)
            set_selected(cfg.id)
            selected = cfg.id
        except KeyError as exc:
            _fail(str(exc))
    if not selected:
        _fail("No config selected. Add one or: proxyctl select <name>")
    try:
        result = start(selected, test=not args.no_test)
    except (RuntimeError_, KeyError) as exc:
        _fail(str(exc))
    if result.get("ok"):
        _ok(f"connected → {result['name']}")
        if result.get("external_ip"):
            _ok(f"external IP via VPN: {result['external_ip']}")
    else:
        print(f"  ⚠  {result.get('error', 'connection problem')}")
        raise SystemExit(2)
    if result.get("warning"):
        print(f"  ⚠  {result['warning']}")


def cmd_stop(_: argparse.Namespace) -> None:
    stop()
    _ok("stopped")


def cmd_status(_: argparse.Namespace) -> None:
    st = status()
    print()
    print(f"  running     : {'yes' if st['running'] else 'no'}")
    print(f"  pid         : {st.get('pid') or '—'}")
    print(f"  connected   : {st.get('connected_id') or '—'}")
    print(f"  socks       : {st['socks']}")
    print(f"  http        : {st['http']}")
    print()


def cmd_test(args: argparse.Namespace) -> None:
    st = status()
    if not st["running"]:
        _fail("xray is not running — start a connection first")
    if args.local:
        _ok(f"listening on {st['socks']}")
        return
    ip = test_tunnel()
    if ip:
        _ok(f"external IP via VPN: {ip}")
    else:
        _fail("tunnel test failed")


def cmd_export_json(_: argparse.Namespace) -> None:
    from .store import load_state

    print(json.dumps(load_state(), indent=2, ensure_ascii=False))


def _looks_like_uuid(value: str) -> bool:
    import re

    return bool(re.fullmatch(r"[0-9a-fA-F-]{36}", value or ""))


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="proxyctl",
        description="Manage VLESS / VMess proxies via xray-core",
    )
    p.add_argument("--version", action="version", version=f"proxyctl {__version__}")
    sub = p.add_subparsers(dest="command")

    add = sub.add_parser("add", help="add a vless:// or vmess:// URI")
    add.add_argument("uri")
    add.set_defaults(func=cmd_add)

    lst = sub.add_parser("list", help="list saved proxies")
    lst.set_defaults(func=cmd_list)

    sel = sub.add_parser("select", help="select a proxy by name or id")
    sel.add_argument("name")
    sel.set_defaults(func=cmd_select)

    rm = sub.add_parser("remove", help="remove a proxy by name or id")
    rm.add_argument("name")
    rm.set_defaults(func=cmd_remove)

    st = sub.add_parser("start", help="connect using the selected proxy")
    st.add_argument("name", nargs="?", help="optional name/id to select first")
    st.add_argument("--no-test", action="store_true", help="skip external IP check")
    st.set_defaults(func=cmd_start)

    sp = sub.add_parser("stop", help="disconnect")
    sp.set_defaults(func=cmd_stop)

    ss = sub.add_parser("status", help="show connection status")
    ss.set_defaults(func=cmd_status)

    tt = sub.add_parser("test", help="test proxy connectivity")
    tt.add_argument("--local", action="store_true")
    tt.set_defaults(func=cmd_test)

    ej = sub.add_parser("export", help="print configs JSON")
    ej.set_defaults(func=cmd_export_json)

    return p


def main(argv: list[str] | None = None) -> None:
    argv = list(sys.argv[1:] if argv is None else argv)
    # Allow: proxyctl "vless://..." / proxyctl "vmess://..."
    if argv and (argv[0].startswith("vless://") or argv[0].startswith("vmess://")):
        argv = ["add", argv[0]]
    parser = build_parser()
    args = parser.parse_args(argv)
    if not getattr(args, "command", None):
        parser.print_help()
        raise SystemExit(0)
    args.func(args)


if __name__ == "__main__":
    main()
