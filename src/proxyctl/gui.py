"""Desktop GUI for adding / selecting / connecting VLESS & VMess configs."""

from __future__ import annotations

import threading
import tkinter as tk
from tkinter import messagebox, ttk
from .parse import ParseError
from .runtime import RuntimeError_, is_running, start, status, stop
from .store import (
    add_config,
    get_connected_id,
    get_selected_id,
    list_configs,
    remove_config,
    set_selected,
)

# Status colors requested by the product UX
COLOR_BG = "#1a1d23"
COLOR_PANEL = "#242830"
COLOR_TEXT = "#e8eaed"
COLOR_MUTED = "#9aa0a6"
COLOR_SELECTED = "#2e7d32"  # green — selected config
COLOR_START = "#43a047"  # green start button
COLOR_STOP = "#c62828"  # red stop
COLOR_ADD_FAIL = "#f9a825"  # yellow — add config failure
COLOR_CONN_FAIL = "#ef6c00"  # orange — connection failure
COLOR_OK = "#66bb6a"
COLOR_BORDER = "#3c4048"


class ProxyGui(tk.Tk):
    def __init__(self) -> None:
        super().__init__()
        self.title("Proxy — VLESS / VMess")
        self.geometry("720x520")
        self.minsize(560, 420)
        self.configure(bg=COLOR_BG)

        self._busy = False
        self._row_widgets: dict[str, tk.Frame] = {}
        self._build()
        self.refresh()
        self.after(1500, self._poll_status)

    def _build(self) -> None:
        header = tk.Frame(self, bg=COLOR_BG)
        header.pack(fill="x", padx=20, pady=(18, 8))

        self._font_ui = ("Helvetica", 11)
        self._font_title = ("Helvetica", 20, "bold")
        self._font_small = ("Helvetica", 9)
        self._font_row = ("Helvetica", 12, "bold")

        tk.Label(
            header,
            text="Proxy",
            font=self._font_title,
            fg=COLOR_TEXT,
            bg=COLOR_BG,
        ).pack(side="left")

        tk.Label(
            header,
            text="VLESS · VMess",
            font=self._font_ui,
            fg=COLOR_MUTED,
            bg=COLOR_BG,
        ).pack(side="left", padx=(12, 0), pady=(8, 0))

        self.status_label = tk.Label(
            header,
            text="",
            font=self._font_small,
            fg=COLOR_MUTED,
            bg=COLOR_BG,
            anchor="e",
        )
        self.status_label.pack(side="right")

        # Toolbar: + add, Start / Stop
        bar = tk.Frame(self, bg=COLOR_BG)
        bar.pack(fill="x", padx=20, pady=(4, 10))

        self.add_btn = tk.Button(
            bar,
            text="＋",
            font=("Helvetica", 16, "bold"),
            width=3,
            fg=COLOR_TEXT,
            bg=COLOR_PANEL,
            activebackground=COLOR_BORDER,
            activeforeground=COLOR_TEXT,
            relief="flat",
            cursor="hand2",
            command=self._on_add,
        )
        self.add_btn.pack(side="left")

        self.remove_btn = tk.Button(
            bar,
            text="Remove",
            font=self._font_small,
            fg=COLOR_MUTED,
            bg=COLOR_PANEL,
            activebackground=COLOR_BORDER,
            relief="flat",
            cursor="hand2",
            command=self._on_remove,
        )
        self.remove_btn.pack(side="left", padx=(8, 0))

        self.action_btn = tk.Button(
            bar,
            text="▶  Start",
            font=("Helvetica", 11, "bold"),
            fg="#ffffff",
            bg=COLOR_START,
            activebackground="#388e3c",
            activeforeground="#ffffff",
            relief="flat",
            padx=18,
            pady=6,
            cursor="hand2",
            command=self._on_action,
        )
        self.action_btn.pack(side="right")
        self._toolbar = bar

        # Banner for yellow / orange failures (shown on demand)
        self.banner = tk.Label(
            self,
            text="",
            font=self._font_small,
            fg=COLOR_BG,
            bg=COLOR_BG,
            anchor="w",
            padx=12,
            pady=6,
        )

        # Config list
        list_wrap = tk.Frame(self, bg=COLOR_PANEL, highlightthickness=1, highlightbackground=COLOR_BORDER)
        list_wrap.pack(fill="both", expand=True, padx=20, pady=(4, 12))
        self._list_wrap = list_wrap

        canvas = tk.Canvas(list_wrap, bg=COLOR_PANEL, highlightthickness=0)
        scroll = ttk.Scrollbar(list_wrap, orient="vertical", command=canvas.yview)
        self.list_frame = tk.Frame(canvas, bg=COLOR_PANEL)
        self.list_frame.bind(
            "<Configure>",
            lambda e: canvas.configure(scrollregion=canvas.bbox("all")),
        )
        self._list_window = canvas.create_window((0, 0), window=self.list_frame, anchor="nw")
        canvas.bind(
            "<Configure>",
            lambda e: canvas.itemconfigure(self._list_window, width=e.width),
        )
        canvas.configure(yscrollcommand=scroll.set)
        canvas.pack(side="left", fill="both", expand=True)
        scroll.pack(side="right", fill="y")
        self._canvas = canvas

        foot = tk.Frame(self, bg=COLOR_BG)
        foot.pack(fill="x", padx=20, pady=(0, 14))
        self.hint = tk.Label(
            foot,
            text="Select a config (green), then Start. SOCKS 127.0.0.1:10808",
            font=self._font_small,
            fg=COLOR_MUTED,
            bg=COLOR_BG,
            anchor="w",
        )
        self.hint.pack(fill="x")

    # ── list rendering ────────────────────────────────────────────────────
    def refresh(self) -> None:
        for child in self.list_frame.winfo_children():
            child.destroy()
        self._row_widgets.clear()

        configs = list_configs()
        selected = get_selected_id()
        connected = get_connected_id() if is_running() else None

        if not configs:
            tk.Label(
                self.list_frame,
                text="No configs yet. Press ＋ to add a vless:// or vmess:// link.",
                font=self._font_ui,
                fg=COLOR_MUTED,
                bg=COLOR_PANEL,
                pady=40,
            ).pack()
        else:
            for cfg in configs:
                self._add_row(cfg.id, cfg.display_name, cfg.protocol, cfg.server_label, selected, connected)

        self._sync_action_button(connected)
        st = status()
        if st["running"] and connected:
            self.status_label.configure(text="Connected", fg=COLOR_OK)
        else:
            self.status_label.configure(text="Disconnected", fg=COLOR_MUTED)

    def _add_row(
        self,
        config_id: str,
        name: str,
        protocol: str,
        server: str,
        selected: str | None,
        connected: str | None,
    ) -> None:
        is_sel = config_id == selected
        bg = COLOR_SELECTED if is_sel else COLOR_PANEL
        fg = "#ffffff" if is_sel else COLOR_TEXT

        row = tk.Frame(self.list_frame, bg=bg, cursor="hand2")
        row.pack(fill="x", padx=6, pady=3)

        left = tk.Frame(row, bg=bg)
        left.pack(side="left", fill="x", expand=True, padx=12, pady=10)

        title = tk.Label(left, text=name, font=self._font_row, fg=fg, bg=bg, anchor="w")
        title.pack(fill="x")
        meta = f"{protocol.upper()}  ·  {server}"
        if config_id == connected:
            meta += "  ·  connected"
        sub = tk.Label(
            left,
            text=meta,
            font=self._font_small,
            fg=("#c8e6c9" if is_sel else COLOR_MUTED),
            bg=bg,
            anchor="w",
        )
        sub.pack(fill="x")

        def select(_event=None, cid=config_id) -> None:
            set_selected(cid)
            self._clear_banner()
            self.refresh()

        for w in (row, left, title, sub):
            w.bind("<Button-1>", select)

        self._row_widgets[config_id] = row

    def _sync_action_button(self, connected: str | None) -> None:
        if connected and is_running():
            self.action_btn.configure(
                text="■  Stop",
                bg=COLOR_STOP,
                activebackground="#b71c1c",
                command=self._on_stop,
            )
        else:
            self.action_btn.configure(
                text="▶  Start",
                bg=COLOR_START,
                activebackground="#388e3c",
                command=self._on_action,
            )

    # ── banners ───────────────────────────────────────────────────────────
    def _show_banner(self, text: str, color: str) -> None:
        self.banner.configure(text=text, bg=color, fg="#1a1d23")
        self.banner.pack(fill="x", padx=20, pady=(0, 6), before=self._list_wrap)

    def _clear_banner(self) -> None:
        self.banner.pack_forget()

    # ── actions ───────────────────────────────────────────────────────────
    def _on_add(self) -> None:
        dialog = AddDialog(self)
        self.wait_window(dialog)
        if dialog.result is None:
            return
        uri = dialog.result.strip()
        try:
            cfg = add_config(uri)
        except ParseError as exc:
            self._show_banner(f"Add failed: {exc}", COLOR_ADD_FAIL)
            return
        except Exception as exc:
            self._show_banner(f"Add failed: {exc}", COLOR_ADD_FAIL)
            return
        self._clear_banner()
        self.refresh()
        self.status_label.configure(text=f"Added {cfg.display_name}", fg=COLOR_OK)

    def _on_remove(self) -> None:
        selected = get_selected_id()
        if not selected:
            self._show_banner("Select a config to remove.", COLOR_ADD_FAIL)
            return
        if not messagebox.askyesno("Remove", "Remove the selected config?"):
            return
        try:
            if get_connected_id() == selected and is_running():
                stop()
            remove_config(selected)
        except Exception as exc:
            self._show_banner(f"Remove failed: {exc}", COLOR_ADD_FAIL)
            return
        self._clear_banner()
        self.refresh()

    def _on_action(self) -> None:
        if self._busy:
            return
        selected = get_selected_id()
        if not selected:
            self._show_banner("Select a config (click to highlight green) before starting.", COLOR_ADD_FAIL)
            return
        self._busy = True
        self.action_btn.configure(state="disabled", text="Connecting…")
        self._clear_banner()

        def work() -> None:
            try:
                result = start(selected, test=True)
                self.after(0, lambda: self._connect_done(result, None))
            except (RuntimeError_, KeyError, Exception) as exc:
                self.after(0, lambda: self._connect_done(None, str(exc)))

        threading.Thread(target=work, daemon=True).start()

    def _connect_done(self, result: dict | None, error: str | None) -> None:
        self._busy = False
        self.action_btn.configure(state="normal")
        if error:
            self._show_banner(f"Connection failed: {error}", COLOR_CONN_FAIL)
            self.refresh()
            return
        assert result is not None
        if not result.get("ok"):
            self._show_banner(
                result.get("error") or "Connection failed",
                COLOR_CONN_FAIL,
            )
            # Still show stop if local xray is up
            self.refresh()
            return
        self._clear_banner()
        ip = result.get("external_ip")
        msg = f"Connected · {result.get('name')}"
        if ip:
            msg += f" · IP {ip}"
        self.status_label.configure(text=msg, fg=COLOR_OK)
        self.refresh()

    def _on_stop(self) -> None:
        if self._busy:
            return
        self._busy = True
        try:
            stop()
        finally:
            self._busy = False
        self._clear_banner()
        self.status_label.configure(text="Disconnected", fg=COLOR_MUTED)
        self.refresh()

    def _poll_status(self) -> None:
        if not self._busy:
            running = is_running()
            connected = get_connected_id() if running else None
            self._sync_action_button(connected)
            if running and connected:
                if "Connected" not in self.status_label.cget("text"):
                    self.status_label.configure(text="Connected", fg=COLOR_OK)
            elif not running:
                cur = self.status_label.cget("text")
                if cur.startswith("Connected"):
                    self.status_label.configure(text="Disconnected", fg=COLOR_MUTED)
                    self._sync_action_button(None)
        self.after(2000, self._poll_status)


class AddDialog(tk.Toplevel):
    def __init__(self, master: tk.Tk) -> None:
        super().__init__(master)
        self.title("Add config")
        self.configure(bg=COLOR_BG)
        self.resizable(True, False)
        self.result: str | None = None
        self.transient(master)
        self.grab_set()

        tk.Label(
            self,
            text="Paste a vless:// or vmess:// link",
            font=("Helvetica", 11),
            fg=COLOR_TEXT,
            bg=COLOR_BG,
        ).pack(anchor="w", padx=16, pady=(16, 8))

        self.text = tk.Text(
            self,
            height=5,
            width=64,
            font=("Courier", 10),
            bg=COLOR_PANEL,
            fg=COLOR_TEXT,
            insertbackground=COLOR_TEXT,
            relief="flat",
            wrap="char",
        )
        self.text.pack(fill="both", expand=True, padx=16, pady=(0, 12))
        self.text.focus_set()

        btns = tk.Frame(self, bg=COLOR_BG)
        btns.pack(fill="x", padx=16, pady=(0, 16))

        tk.Button(
            btns,
            text="Cancel",
            font=("Helvetica", 10),
            fg=COLOR_MUTED,
            bg=COLOR_PANEL,
            relief="flat",
            command=self.destroy,
        ).pack(side="left")

        tk.Button(
            btns,
            text="Add",
            font=("Helvetica", 10, "bold"),
            fg="#ffffff",
            bg=COLOR_START,
            relief="flat",
            padx=16,
            command=self._submit,
        ).pack(side="right")

        self.bind("<Escape>", lambda _e: self.destroy())
        self.protocol("WM_DELETE_WINDOW", self.destroy)

        self.update_idletasks()
        x = master.winfo_rootx() + (master.winfo_width() - self.winfo_width()) // 2
        y = master.winfo_rooty() + (master.winfo_height() - self.winfo_height()) // 3
        self.geometry(f"+{x}+{y}")

    def _submit(self) -> None:
        uri = self.text.get("1.0", "end").strip()
        if not uri:
            return
        self.result = uri
        self.destroy()


def main() -> None:
    app = ProxyGui()
    app.mainloop()


if __name__ == "__main__":
    main()
