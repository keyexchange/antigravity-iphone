#!/usr/bin/env python3
# Copyright 2026 KeyExchange
# SPDX-License-Identifier: Apache-2.0
#
# Checks every relative link and #anchor in the repository's Markdown files.
# Anchors follow GitHub's heading slug rules. Exit 1 on any broken link.
import re, sys, pathlib

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
IGNORE_DIRS = {".build", ".git", ".jj", ".swiftpm", "DerivedData", "node_modules"}
files = sorted(
    p
    for p in root.rglob("*.md")
    if not any(part in IGNORE_DIRS or part.endswith(".xcodeproj") for part in p.relative_to(root).parts)
    and p.relative_to(root).parts[:2] != ("ios", "build")
)
if not files:
    print("ERROR: no Markdown files found", file=sys.stderr)
    sys.exit(2)

def slugs(path):
    out, seen, fence = set(), {}, None
    for line in path.read_text(encoding="utf-8").splitlines():
        stripped = line.strip()
        if fence is None and (stripped.startswith("```") or stripped.startswith("~~~")):
            fence = stripped[:3]
            continue
        if fence is not None:
            if stripped.startswith(fence):
                fence = None
            continue
        m = re.match(r"^(#{1,6})\s+(.*?)\s*#*\s*$", line)
        if not m:
            continue
        text = re.sub(r"`([^`]*)`", r"\1", m.group(2))
        text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
        slug = re.sub(r"[^\w\- ]", "", text.lower()).replace(" ", "-")
        n = seen.get(slug, 0)
        seen[slug] = n + 1
        out.add(slug if n == 0 else f"{slug}-{n}")
    return out

broken, checked = [], 0
for f in files:
    text = f.read_text(encoding="utf-8")
    text_nocode = re.sub(r"```.*?```|~~~.*?~~~", "", text, flags=re.S)
    text_nocode = re.sub(r"`[^`\n]+`", "", text_nocode)
    for m in re.finditer(r"(?<!!)\[[^\]]*\]\(([^)\s]+)\)", text_nocode):
        target = m.group(1)
        if re.match(r"^[A-Za-z][A-Za-z0-9+.-]*:", target):
            continue
        checked += 1
        path_part, _, anchor = target.partition("#")
        dest = (f.parent / path_part).resolve() if path_part else f
        if not dest.exists():
            broken.append(f"{f.relative_to(root)}: missing file {target}")
            continue
        if anchor and dest.suffix == ".md" and anchor not in slugs(dest):
            broken.append(f"{f.relative_to(root)}: missing anchor {target}")

print(f"files={len(files)} relative_links_checked={checked} broken={len(broken)}")
for b in broken:
    print("BROKEN", b)
sys.exit(1 if broken else 0)
