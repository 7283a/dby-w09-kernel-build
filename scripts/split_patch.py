#!/usr/bin/env python3
"""Filter a unified diff, keeping only sections whose path matches a substring.

usage: split_patch.py <in.patch> <out.patch> <keep-substring> [<keep-substring> ...]
"""
import sys


def main():
    src, dst, *keeps = sys.argv[1], sys.argv[2], sys.argv[3:]
    sections = []
    cur = None
    for line in open(src, "r", encoding="utf-8", errors="surrogateescape"):
        if line.startswith("diff --git "):
            if cur is not None:
                sections.append(cur)
            cur = [line]
        elif line.startswith(("--- ", "+++ ")) and cur is None:
            cur = [line]
        elif cur is not None:
            cur.append(line)
    if cur is not None:
        sections.append(cur)

    out = []
    for sec in sections:
        head = sec[0]
        if not keeps or any(k in head for k in keeps):
            out.extend(sec)
    with open(dst, "w", encoding="utf-8", errors="surrogateescape") as f:
        f.writelines(out)
    print(f"split_patch: {len(sections)} sections -> {len(out) > 0 and 'kept' or 'empty'} ({dst})")


if __name__ == "__main__":
    main()
