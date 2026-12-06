#!/usr/bin/env python3
# List every Shader object in Unity files: container file, PathID, name, platforms, passes, keywords, fallback.
# usage: shader_inventory.py <file>... [--json out.json]
import json
import os
import shutil
import sys

try:
    import UnityPy
except ModuleNotFoundError:
    if os.environ.get("_UMAC_UV_REEXEC") != "1" and shutil.which("uv"):
        env = dict(os.environ, _UMAC_UV_REEXEC="1")
        os.execvpe(
            "uv",
            ["uv", "run", "--no-project", "--quiet", "--with", "UnityPy", "python", "-I", os.path.abspath(__file__), *sys.argv[1:]],
            env,
        )
    raise

PLAT = {4: "d3d11", 14: "metal", 15: "glcore", 18: "vulkan"}
files = [a for a in sys.argv[1:] if not a.startswith("--")]
if "--json" in sys.argv:
    jidx = sys.argv.index("--json")
    out = sys.argv[jidx + 1]
    files = [a for i, a in enumerate(sys.argv[1:], start=1) if i not in (jidx, jidx + 1) and not a.startswith("--")]
else:
    out = None

rows = []
for f in files:
    env = UnityPy.load(f)
    for obj in env.objects:
        if obj.type.name != "Shader": continue
        try: tt = obj.read_typetree()
        except Exception as e: print("  !", f, obj.path_id, e); continue
        pf = tt["m_ParsedForm"]
        passes = sum(len(s["m_Passes"]) for s in pf["m_SubShaders"])
        rows.append({"file": f.split("/")[-1], "container": obj.assets_file.name, "path_id": obj.path_id,
                     "name": pf["m_Name"], "platforms": [PLAT.get(p, str(p)) for p in tt["platforms"]],
                     "props": [p["m_Name"] for p in pf["m_PropInfo"]["m_Props"]],
                     "subshaders": len(pf["m_SubShaders"]), "passes": passes,
                     "keywords": len(pf.get("m_KeywordNames", [])), "fallback": pf.get("m_FallbackName", ""),
                     "deps": len(tt.get("m_Dependencies", []))})
for r in sorted(rows, key=lambda r: (r["container"], r["name"])):
    print(f'{r["container"]:<28} {r["path_id"]:>6}  {r["name"]:<48} {",".join(str(x) for x in r["platforms"]):<14} pass={r["passes"]:<2} kw={r["keywords"]:<3} deps={r["deps"]} fb={r["fallback"]}')
print(len(rows), "shaders")
if out: json.dump(rows, open(out, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
