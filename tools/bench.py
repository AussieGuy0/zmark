#!/usr/bin/env python3
"""Compares zmark's speed and memory use with cmark's.

Usage: python3 tools/bench.py [--zmark PATH] [--cmark PATH]

Build zmark first with `zig build -Doptimize=ReleaseFast`; cmark must be
installed (e.g. `apt install cmark`). Peak memory is measured with GNU time
(/usr/bin/time) when it's available.
"""

import argparse
import os
import random
import subprocess
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def synthetic_doc():
    """A mixed document: headings, lists, code, quotes and inline markup."""
    rng = random.Random(1)
    words = "lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor".split()

    def para():
        out = []
        for _ in range(rng.randint(20, 60)):
            w = rng.choice(words)
            r = rng.random()
            if r < 0.05:
                w = f"*{w}*"
            elif r < 0.08:
                w = f"**{w}**"
            elif r < 0.10:
                w = f"`{w}`"
            elif r < 0.12:
                w = f"[{w}](http://example.com/{w})"
            elif r < 0.13:
                w = f"&amp;{w}"
            out.append(w)
        return " ".join(out)

    blocks = []
    for _ in range(4000):
        r = rng.random()
        if r < 0.1:
            blocks.append("## " + para()[:40])
        elif r < 0.2:
            blocks.append("\n".join("- " + para()[:80] for _ in range(5)))
        elif r < 0.25:
            blocks.append("```python\n" + "\n".join("x = %d" % j for j in range(10)) + "\n```")
        elif r < 0.3:
            blocks.append("> " + para())
        else:
            blocks.append(para())
    return "\n\n".join(blocks) + "\n"


def large_inputs():
    spec = open(os.path.join(ROOT, "tests", "spec.txt"), encoding="utf-8").read()
    return {
        "spec.txt x200 (41 MB)": spec * 200,
        "synthetic doc x40 (43 MB)": synthetic_doc() * 40,
    }


def small_inputs():
    return {
        "nested block quotes (50k)": ">" * 50000 + " a\n",
        "nested lists (1k deep)": "".join("  " * i + "* a\n" for i in range(1000)),
        "unclosed emphasis (300k)": "*a _b " * 50000,
        "nested brackets (100k)": "[" * 50000 + "a" + "]" * 50000,
        "unclosed links (200k)": "[a](b " * 40000,
        "backticks (2 MB)": "".join("e" + "`" * i for i in range(1, 2000)),
        "nested emphasis (20k)": "*" * 10000 + "a" + "*" * 10000,
        "many references (50k)": "".join(f"[{i}]: /u{i}\n" for i in range(50000)) + "[49999]\n",
    }


def run(cmd, path):
    with open(path, "rb") as f:
        subprocess.run(cmd, stdin=f, stdout=subprocess.DEVNULL, check=True)


def best_time(cmd, path, runs, batch=1):
    """Best average wall time over `runs` batches of `batch` runs."""
    best = float("inf")
    for _ in range(runs):
        t = time.perf_counter()
        for _ in range(batch):
            run(cmd, path)
        best = min(best, (time.perf_counter() - t) / batch)
    return best


def peak_mb(cmd, path):
    # Measured by GNU time: a child of this Python process would report
    # Python's own high-water mark too
    if not os.path.exists("/usr/bin/time"):
        return None
    with tempfile.NamedTemporaryFile("r") as out, open(path, "rb") as f:
        subprocess.run(["/usr/bin/time", "-f", "%M", "-o", out.name, *cmd], stdin=f,
                       stdout=subprocess.DEVNULL, check=True)
        return int(out.read().split()[-1]) / 1024


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--zmark", default=os.path.join(ROOT, "zig-out", "bin", "zmark"))
    ap.add_argument("--cmark", default="cmark")
    args = ap.parse_args()

    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "input.md")

        print("Large documents (best of 5 runs)\n")
        print("| Input | Output | cmark | zmark |")
        print("|---|---|---|---|")
        for name, text in large_inputs().items():
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)
            for fmt in ("html", "commonmark"):
                cells = []
                for prog in (args.cmark, args.zmark):
                    cmd = [prog, "-t", fmt]
                    t = best_time(cmd, path, 5)
                    mb = peak_mb(cmd, path)
                    cells.append(f"{t * 1000:.0f} ms" + (f", {mb:.0f} MB" if mb else ""))
                print(f"| {name} | {fmt} | {cells[0]} | {cells[1]} |", flush=True)

        print("\nSmall and pathological inputs, HTML output (mean of 20 runs, best of 3)\n")
        print("| Input | cmark | zmark |")
        print("|---|---|---|")
        for name, text in small_inputs().items():
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)
            times = [best_time([prog], path, 3, batch=20) for prog in (args.cmark, args.zmark)]
            print(f"| {name} | {times[0] * 1000:.1f} ms | {times[1] * 1000:.1f} ms |", flush=True)


if __name__ == "__main__":
    main()
