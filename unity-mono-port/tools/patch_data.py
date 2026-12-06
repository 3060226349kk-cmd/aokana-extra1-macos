#!/usr/bin/env python3
# Produce the port's data.unity3d from the game's original (read-only input).
# usage: patch_data.py <original data.unity3d> <output data.unity3d> [metal_shaders_dir]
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

src, dst = sys.argv[1], sys.argv[2]
metal_dir = sys.argv[3] if len(sys.argv) > 3 else None
env = UnityPy.load(src)
n = 0
for obj in env.objects:
    if obj.type.name == "BuildSettings":
        tt = obj.read_typetree()
        tt["m_GraphicsAPIs"] = [16]  # GfxDeviceRenderer 16 = Metal
        obj.save_typetree(tt)
        n += 1
assert n == 1, "BuildSettings not found"
if metal_dir:
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from transplant_shaders import transplant
    transplant(env, metal_dir)
open(dst, "wb").write(env.file.save(packer="lz4"))
print("wrote", dst)
