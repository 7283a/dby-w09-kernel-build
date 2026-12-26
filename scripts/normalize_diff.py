#!/usr/bin/env python3
"""Normalize the 'diff -ruN' patch (absolute build-server paths) into a git-style
patch with a/ b/ prefixes relative to the kernel tree root."""
import re
import sys


def main():
    path = sys.argv[1]
    out = []
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
        for line in f:
            if line.startswith("--- ") or line.startswith("+++ "):
                marker = line[:4]
                rest = line[4:].rstrip("\n")
                fn = rest.split("\t")[0].strip()
                if fn == "/dev/null":
                    out.append(marker + "/dev/null\n")
                    continue
                m = re.search(r"(?:drivers/kernelsu|SukiSU-Nova-main/kernel)/(.*)$", fn)
                if m:
                    p = "drivers/kernelsu/" + m.group(1)
                    side = "a/" if marker == "--- " else "b/"
                    out.append(marker + side + p + "\n")
                else:
                    out.append(line)
            elif line.startswith(("diff ", "Only in ", "Binary files ")):
                continue
            else:
                out.append(line)
    sys.stdout.write("".join(out))


if __name__ == "__main__":
    main()
