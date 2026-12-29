#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Console ANSI color, width-aware truncation, progress bar, and prompt helpers."""

import os
import shutil
import sys
import unicodedata


class C:
    RESET = "\033[0m"
    BOLD = "\033[1m"
    DIM = "\033[2m"
    RED = "\033[31m"
    GREEN = "\033[32m"
    YELLOW = "\033[33m"
    BLUE = "\033[34m"
    CYAN = "\033[36m"
    WHITE = "\033[97m"
    GRAY = "\033[90m"


def use_color() -> bool:
    return sys.stdout.isatty() and os.environ.get("NO_COLOR") is None


def cprint(text: str, color: str = "", end: str = "\n") -> None:
    if color and use_color():
        sys.stdout.write(f"{color}{text}{C.RESET}{end}")
    else:
        sys.stdout.write(f"{text}{end}")
    sys.stdout.flush()


def clear_screen() -> None:
    if sys.stdout.isatty():
        sys.stdout.write("\033[2J\033[H")
        sys.stdout.flush()


def display_width(text: str) -> int:
    w = 0
    for ch in text:
        w += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    return w


def limit_display_text(text: str, max_cols: int) -> str:
    if max_cols <= 0:
        return ""
    if display_width(text) <= max_cols:
        return text
    out = []
    w = 0
    lim = max(1, max_cols - 3)
    for ch in text:
        cw = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        if w + cw > lim:
            break
        out.append(ch)
        w += cw
    if max_cols >= 4:
        out.append("...")
    return "".join(out)


def render_progress_bar(label: str, pct: float, detail: str, completed: bool = False) -> None:
    pct = max(0.0, min(100.0, pct))
    if not sys.stdout.isatty():
        cprint(f"[{label}] {pct:5.1f}% | {detail}")
        return
    cols = shutil.get_terminal_size((100, 24)).columns
    bar_len = 20 if cols >= 96 else (14 if cols >= 76 else 10)
    filled = max(0, min(bar_len, round((pct / 100.0) * bar_len)))
    empty = bar_len - filled
    pct_str = f"{pct:5.1f}%"
    prefix_cols = display_width(f"[{label}] ") + bar_len + 3 + len(pct_str) + 3
    detail_out = limit_display_text(detail, max(8, cols - 1 - prefix_cols))
    bar_col = C.GREEN if (completed or pct >= 100.0) else C.CYAN
    line = (
        f"\r{C.CYAN}[{label}] {C.GRAY}[{bar_col}{'█' * filled}{C.GRAY}{'░' * empty}] "
        f"{C.WHITE}{pct_str}{C.RESET}{C.GRAY} | {detail_out}{C.RESET}\033[K"
    )
    sys.stdout.write(line)
    if completed:
        sys.stdout.write("\n")
    sys.stdout.flush()


def clear_progress_line() -> None:
    if sys.stdout.isatty():
        sys.stdout.write("\r\033[K")
        sys.stdout.flush()


def read_yes_no(prompt: str, default_yes: bool = True) -> bool:
    suffix = "[Y/n]" if default_yes else "[y/N]"
    if not sys.stdin.isatty():
        return default_yes
    try:
        ans = input(f"{prompt} {suffix}: ").strip().lower()
    except EOFError:
        return default_yes
    if not ans:
        return default_yes
    return ans in ("y", "yes", "1", "是")
