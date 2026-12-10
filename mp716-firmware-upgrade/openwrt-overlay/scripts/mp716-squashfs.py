#!/usr/bin/env python3
"""Compare lossless SquashFS layouts using the target's compression settings."""

import os
import stat
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path


def write_priorities(root, sort_file, size_order=None):
    groups = defaultdict(list)
    by_size = []
    for path in sorted(root.rglob("*")):
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode):
            continue
        name = path.relative_to(root).as_posix()
        # A sort file is line-oriented. Other names are still packed by mkfs
        # at its default priority, with their original names and contents.
        if not name.isascii() or any(c.isspace() or c in "#\\" for c in name):
            continue
        with path.open("rb") as stream:
            prefix = stream.read(512)
        parent = path.parent.relative_to(root).as_posix()
        if prefix.startswith(b"\x7fELF"):
            category = "ko" if path.suffix == ".ko" else "so" if ".so" in path.name else "exec"
            group = ("elf", category, parent)
            # The MP716 uses ELF32. Its e_flags field distinguishes MIPS instruction sets.
            flags = prefix[36:40] if prefix[4:5] == b"\x01" and len(prefix) >= 40 else b""
            family = ("elf", flags, category, parent)
        else:
            kind = "binary" if b"\0" in prefix else "text"
            group = family = (kind, path.suffix, parent)
        groups[group].append(name)
        if size_order is not None:
            by_size.append((family, -info.st_size, name))
    with sort_file.open("w", encoding="ascii", newline="\n") as output:
        for index, group in enumerate(sorted(groups)):
            for name in groups[group]:
                output.write(f"{name} {max(1, 32000 - index)}\n")
    if size_order is not None:
        with size_order.open("w", encoding="ascii", newline="\n") as output:
            for index, (_, _, name) in enumerate(sorted(by_size)):
                output.write(f"{name} {max(1, 32000 - index)}\n")


def pack(tool, root, destination, options):
    with tempfile.TemporaryDirectory(dir=destination.parent) as temporary:
        work = Path(temporary)
        baseline = work / "original"
        grouped = work / "grouped"
        priorities = work / "priorities"
        xz = ("-comp", "xz") in zip(options, options[1:])
        size_order = work / "size-order" if xz else None
        write_priorities(root, priorities, size_order)
        subprocess.run([tool, root, baseline, *options], check=True)
        extra = ["-Xtry-contexts"] if xz else []
        subprocess.run([tool, root, grouped, *options, "-sort", priorities, *extra], check=True)
        images = [baseline, grouped]
        if size_order is not None:
            ordered = work / "ordered"
            subprocess.run([tool, root, ordered, *options, "-sort", size_order, *extra], check=True)
            images.append(ordered)
        sizes = {image: image.stat().st_size for image in images}
        chosen = min(images, key=sizes.__getitem__)
        os.replace(chosen, destination)
        measurements = " ".join(f"{image.name}={size}" for image, size in sizes.items())
        print(f"MP716 SquashFS: {measurements} selected={chosen.name}")


if __name__ == "__main__":
    pack(sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4:])
