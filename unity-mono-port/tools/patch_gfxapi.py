#!/usr/bin/env python3
# usage: patch_gfxapi.py <in data.unity3d> <out data.unity3d> -- set BuildSettings.m_GraphicsAPIs to [Metal]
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
env = UnityPy.load(src)
done = 0
for obj in env.objects:
    if obj.type.name == "BuildSettings":
        tt = obj.read_typetree()
        print("before:", tt["m_GraphicsAPIs"])
        tt["m_GraphicsAPIs"] = [16]
        obj.save_typetree(tt)
        done += 1
assert done == 1, done
data = env.file.save(packer="lz4")
open(dst, "wb").write(data)
chk = UnityPy.load(dst)
for obj in chk.objects:
    if obj.type.name == "BuildSettings":
        print("after:", obj.read_typetree()["m_GraphicsAPIs"], "| bytes:", len(data))
