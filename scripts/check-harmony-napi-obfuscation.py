#!/usr/bin/env python3
"""Fail if HarmonyOS release obfuscation can rename native NAPI exports."""

from __future__ import annotations

import re
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
DTS = ROOT / "client/harmony/entry/src/main/ets/libphantom_harmony.so.d.ts"
RULES = ROOT / "client/harmony/entry/obfuscation-rules.txt"


def main() -> int:
    declarations = set(re.findall(r"\bfunction\s+(phantomHarmony\w+)\s*\(", DTS.read_text()))
    rules = RULES.read_text().splitlines()

    kept: set[str] = set()
    collecting = False
    for raw in rules:
        line = raw.strip()
        if line == "-keep-property-name":
            collecting = True
            continue
        if collecting:
            if not line or line.startswith("#"):
                continue
            if line.startswith("-"):
                break
            kept.add(line)

    missing = sorted(declarations - kept)
    if missing:
        print(
            "ERROR: ArkGuard may obfuscate native NAPI exports: " + ", ".join(missing),
            file=sys.stderr,
        )
        print(f"Add them under -keep-property-name in {RULES.relative_to(ROOT)}", file=sys.stderr)
        return 1

    print(f"Harmony NAPI obfuscation guard: {len(declarations)} exports preserved")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
