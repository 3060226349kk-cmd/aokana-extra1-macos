#!/usr/bin/env python3
import os
import shutil
import sys

try:
    import dnfile
except ModuleNotFoundError:
    if os.environ.get("_UMAC_UV_REEXEC") != "1" and shutil.which("uv"):
        env = dict(os.environ, _UMAC_UV_REEXEC="1")
        os.execvpe(
            "uv",
            ["uv", "run", "--no-project", "--quiet", "--with", "dnfile", "python", "-I", os.path.abspath(__file__), *sys.argv[1:]],
            env,
        )
    raise

for path in sys.argv[1:]:
    pe = dnfile.dnPE(path)
    t = pe.net.mdtables
    mods = [str(r.Name) for r in t.ModuleRef] if t.ModuleRef else []
    rows = []
    for r in (t.ImplMap or []):
        mod = r.ImportScope.row.Name if hasattr(r.ImportScope, "row") and r.ImportScope.row else "?"
        rows.append((str(mod), str(r.ImportName)))
    print("==", path.split("/")[-1], "| modules:", mods, "| P/Invokes:", len(rows))
    if "firstpass" not in path:
        for m, n in sorted(set(rows)):
            print(f"   {m:<16} {n}")
