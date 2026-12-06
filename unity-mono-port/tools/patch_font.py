#!/usr/bin/env python3
# Produce a Metal-patched copy of a game's TextMeshPro font AssetBundle (read-only input).
# usage: patch_font.py <original font bundle> <output font bundle> <metal_shaders_dir>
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

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from transplant_shaders import METAL, transplant

src, dst, metal_dir = sys.argv[1], sys.argv[2], sys.argv[3]
env = UnityPy.load(src)
replaced, missing = transplant(env, metal_dir)
assert len(replaced) > 0, "no Shader objects found in font bundle"
assert not missing, f"missing Metal shaders for font bundle: {missing}"
out_bytes = env.file.save(packer="lz4")
with open(dst, "wb") as f:
    f.write(out_bytes)

verify_env = UnityPy.load(dst)
verified = 0
for obj in verify_env.objects:
    if obj.type.name == "Shader":
        tt = obj.read_typetree()
        assert METAL in tt["platforms"], f"shader {tt['m_ParsedForm']['m_Name']} missing Metal platform 14"
        verified += 1
assert verified == len(replaced), f"expected {len(replaced)} shaders after write, got {verified}"
print(f"wrote {dst} ({verified} Metal TMP shader(s), {len(out_bytes) / 1048576:.1f} MB)")
