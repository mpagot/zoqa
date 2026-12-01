#!/usr/bin/env python3
"""Validate the repository Makefile structure.

Called by `make utility-makefile-lint`. Checks:
  1. every target is listed in .PHONY
  2. every target (except `help`) is documented in `make help`
  3. every target name starts with a known family prefix
     (`zig-`, `e2e`, `manual-`, `fuzz-`, `utility-`; `help` and `lint` exempt)
  4. every make variable referenced in a recipe is UPPER_CASE, and each
     target reads at most ~3 of them
  5. every target has a comment block above it with a one-line summary and a
     `Manually:` line; `Options:` is required when the recipe reads a make
     variable (template in docs/BUILDSYSTEM.md)
"""

import re
import sys
from pathlib import Path

MAKEFILE = Path(__file__).resolve().parent.parent / "Makefile"

FAMILY_PREFIXES = ("zig-", "e2e", "manual-", "fuzz-", "utility-")
EXEMPT_TARGETS = {"help", "lint"}
MAX_VARS_PER_TARGET = 3

TARGET_RE = re.compile(r"^([A-Za-z0-9_.-]+):(\s+.*)?$")
HELP_NAME_RE = re.compile(r'^@echo "  ([a-z0-9_.-]+)\s')
MAKE_VAR_RE = re.compile(r"\$\(([A-Za-z_][A-Za-z0-9_]*)\)")
MANUALLY_RE = re.compile(r"^#\s*Manually:\s*\S")
OPTIONS_RE = re.compile(r"^#\s*Options:\s*\S")
SEPARATOR_RE = re.compile(r"^#\s*-{3,}")


def parse(lines):
    """Return (phony, targets, help_names, target_lines).

    targets maps name -> list of recipe lines (tab-prefixed).
    target_lines maps name -> 0-based line index of the target definition.
    """
    phony = set()
    targets = {}
    help_names = set()
    target_lines = {}
    current = None
    for idx, raw in enumerate(lines):
        line = raw.rstrip("\n")
        if line.startswith(".PHONY:"):
            phony.update(line.split(":", 1)[1].split())
            current = None
            continue
        m = TARGET_RE.match(line)
        if m:
            current = m.group(1)
            targets[current] = []
            target_lines[current] = idx
            continue
        if line.startswith("\t"):
            if current is not None:
                recipe = line.lstrip("\t")
                targets[current].append(recipe)
                if current == "help":
                    hm = HELP_NAME_RE.match(recipe)
                    if hm:
                        help_names.add(hm.group(1))
            continue
        # A variable definition or directive ends the current recipe; blank
        # lines and comments may sit between a target and its recipe.
        if line.strip() and not line.startswith("#"):
            current = None
    return phony, targets, help_names, target_lines


def comment_block(lines, target_line):
    """Return the comment lines immediately above a target definition.

    Blank lines between the block and the target are skipped; the walk stops
    at the first non-comment line above.
    """
    idx = target_line - 1
    while idx >= 0 and not lines[idx].strip():
        idx -= 1
    block = []
    while idx >= 0 and lines[idx].lstrip().startswith("#"):
        block.append(lines[idx].strip())
        idx -= 1
    block.reverse()
    return block


def main():
    lines = MAKEFILE.read_text().splitlines()
    phony, targets, help_names, target_lines = parse(lines)
    failures = []

    for name in sorted(targets):
        if name not in phony:
            failures.append(f"{name}: missing from .PHONY")
        if name != "help" and name not in help_names:
            failures.append(f"{name}: not documented in `make help`")
        if name not in EXEMPT_TARGETS and not name.startswith(FAMILY_PREFIXES):
            failures.append(f"{name}: unknown family prefix")

        vars_read = set()
        for recipe in targets[name]:
            for var in MAKE_VAR_RE.findall(recipe):
                if var != var.upper():
                    failures.append(f"{name}: lowercase make variable $({var})")
                else:
                    vars_read.add(var)
        if len(vars_read) > MAX_VARS_PER_TARGET:
            failures.append(
                f"{name}: reads {len(vars_read)} make variables "
                f"({', '.join(sorted(vars_read))}); keep it to about "
                f"{MAX_VARS_PER_TARGET}"
            )

        block = comment_block(lines, target_lines[name])
        summary = [
            ln
            for ln in block
            if not SEPARATOR_RE.match(ln)
            and not MANUALLY_RE.match(ln)
            and not OPTIONS_RE.match(ln)
        ]
        if not summary:
            failures.append(f"{name}: missing comment block (summary line)")
        if not any(MANUALLY_RE.match(ln) for ln in block):
            failures.append(f"{name}: comment block missing `# Manually: <command>`")
        if vars_read and not any(OPTIONS_RE.match(ln) for ln in block):
            failures.append(
                f"{name}: comment block missing `# Options:` "
                f"(recipe reads {', '.join(sorted(vars_read))})"
            )

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        sys.exit(1)
    print(f"OK  Makefile structure ({len(targets)} targets)")


if __name__ == "__main__":
    main()
