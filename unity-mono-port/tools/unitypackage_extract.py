#!/usr/bin/env python3
# Extract the assets under one path prefix from a .unitypackage into a Unity project.
# usage: unitypackage_extract.py <package.tgz | x.unitypackage> <member inside the .tgz, or -> <project dir> <prefix>
import io
import os
import sys
import tarfile

src, member, proj, prefix = sys.argv[1:5]
if member == "-":
    data = open(src, "rb").read()
else:
    with tarfile.open(src, "r:gz") as outer:
        data = outer.extractfile(member).read()

entries = {}
with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as pkg:
    for m in pkg.getmembers():
        if not m.isfile() or m.name.count("/") != 1:
            continue
        guid, part = m.name.split("/")
        entries.setdefault(guid, {})[part] = pkg.extractfile(m).read()

root = os.path.realpath(proj)
n = 0
for guid, parts in sorted(entries.items()):
    if "pathname" not in parts:
        continue
    path = parts["pathname"].decode("utf-8").splitlines()[0].strip()
    if not path.startswith(prefix) and path + "/" != prefix:
        continue
    dst = os.path.realpath(os.path.join(root, path))
    if not path.startswith("Assets/") or not dst.startswith(root + os.sep):
        sys.exit(f"refusing to write outside the project: {path}")
    if "asset" in parts:
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        open(dst, "wb").write(parts["asset"])
        n += 1
    else:
        os.makedirs(dst, exist_ok=True)
    if "asset.meta" in parts:
        open(dst + ".meta", "wb").write(parts["asset.meta"])
print(f"extracted {n} file(s) under {prefix} into {proj}")
