#!/usr/bin/env python3
"""ncurses viewer for the latest MI50 bring-up run."""
from __future__ import annotations

import argparse
import curses
import json
from pathlib import Path
import sys

DEFAULT_ROOT = Path("/var/log/mi50-bringup")


def latest_run(root: Path) -> Path | None:
    latest = root / "latest"
    if not latest.is_symlink():
        return None
    try:
        target = latest.resolve(strict=True)
        if target.parent != root.resolve(strict=True):
            return None
        return target
    except (OSError, RuntimeError):
        return None


def load_document(root: Path) -> dict:
    run_dir = latest_run(root)
    if run_dir is None:
        raise FileNotFoundError(f"No diagnostic run exists under {root}")
    path = run_dir / "results.json"
    document = json.loads(path.read_text(encoding="utf-8"))
    if document.get("schema") != "mi50-bringup-results-v1":
        raise ValueError(f"Unsupported diagnostic schema in {path}")
    return document


def detail_lines(check: dict) -> list[str]:
    lines = [check.get("message", "")]
    details = check.get("details")
    if isinstance(details, dict):
        for key, value in details.items():
            lines.append(f"{key}: {value}")
    return lines


def draw(stdscr, root: Path) -> None:
    curses.curs_set(0)
    curses.start_color()
    curses.use_default_colors()
    curses.init_pair(1, curses.COLOR_GREEN, -1)
    curses.init_pair(2, curses.COLOR_RED, -1)
    curses.init_pair(3, curses.COLOR_YELLOW, -1)
    stdscr.keypad(True)
    stdscr.timeout(1000)
    selected = 0
    while True:
        stdscr.erase()
        height, width = stdscr.getmaxyx()
        stdscr.addnstr(0, 0, "MI50 PLATFORM BRING-UP", max(0, width - 1), curses.A_BOLD)
        try:
            document = load_document(root)
        except (OSError, ValueError, json.JSONDecodeError) as exc:
            stdscr.addnstr(2, 0, str(exc), max(0, width - 1))
            stdscr.addnstr(4, 0, "Run: sudo mi50-bringup-collect", max(0, width - 1))
            stdscr.addnstr(5, 0, "Q: quit", max(0, width - 1))
            stdscr.refresh()
            key = stdscr.getch()
            if key in (ord("q"), ord("Q")):
                return
            continue

        host = document.get("host", {})
        counts = document.get("counts", {})
        gpu = document.get("gpu") or {}
        summary = (
            f"{host.get('device_tree_model') or 'unknown board'} | "
            f"{host.get('kernel') or 'unknown kernel'} | "
            f"{gpu.get('bdf', 'GPU not detected')}"
        )
        stdscr.addnstr(1, 0, summary, max(0, width - 1))
        count_line = "  ".join(f"{key}: {counts.get(key, 0)}" for key in ("PASS", "WARN", "FAIL"))
        stdscr.addnstr(2, 0, count_line, max(0, width - 1), curses.A_BOLD)

        checks = document.get("checks", [])
        selected = max(0, min(selected, max(0, len(checks) - 1)))
        split = max(30, width * 2 // 3)
        for index, item in enumerate(checks):
            y = 4 + index
            if y >= height - 5:
                break
            status = item.get("status", "WARN")
            color = {"PASS": 1, "FAIL": 2, "WARN": 3}.get(status, 0)
            attr = curses.color_pair(color) | (curses.A_BOLD if index == selected else curses.A_NORMAL)
            marker = ">" if index == selected else " "
            stdscr.addnstr(y, 0, f"{marker} [{status:4}] {item.get('message', '')}", max(0, split - 1), attr)

        selected_item = checks[selected] if checks else {}
        detail = detail_lines(selected_item)
        stdscr.addnstr(4, split, "DETAILS", max(0, width - split - 1), curses.A_BOLD)
        for index, line in enumerate(detail):
            y = 5 + index
            if y >= height - 5:
                break
            stdscr.addnstr(y, split, line, max(0, width - split - 1))
        footer_y = max(0, height - 3)
        stdscr.addnstr(footer_y, 0, f"Run: {document.get('run_id', '')}", max(0, width - 1))
        stdscr.addnstr(footer_y + 1, 0, "Up/Down: select  R/F5: refresh  Q: quit", max(0, width - 1))
        stdscr.refresh()

        key = stdscr.getch()
        if key in (ord("q"), ord("Q")):
            return
        if key in (curses.KEY_UP, ord("k")):
            selected = max(0, selected - 1)
        elif key in (curses.KEY_DOWN, ord("j")):
            selected = min(max(0, len(checks) - 1), selected + 1)
        elif key in (ord("r"), ord("R"), curses.KEY_F5):
            continue


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    args = parser.parse_args()
    try:
        curses.wrapper(draw, args.root)
    except (curses.error, OSError) as exc:
        print(f"mi50-bringup-dashboard: cannot open terminal dashboard: {exc}", file=sys.stderr)
        print("Run mi50-bringup-collect for a text summary.", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
