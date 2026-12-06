#!/usr/bin/env python3
"""Stage Upgraded.app/Contents/Resources/Data -> build/upgraded_data with Assembly-CSharp restoration."""
import glob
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

PORT_DIR = os.environ.get("PROJ_DIR", os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
GAME_DATA = os.path.join(os.environ.get("GAME", os.path.expanduser("~/Projects/Gal/Aokana EXTRA1")), "AokanaEXTRA1_Data")
BUILD_DIR = os.path.join(PORT_DIR, "build")
UP_DATA = os.path.join(BUILD_DIR, "upgraded_player", "Upgraded.app", "Contents", "Resources", "Data")
OUT_DIR = os.path.join(BUILD_DIR, "upgraded_data")
PATCHED_AC = os.path.join(BUILD_DIR, "patched_dlls", "Assembly-CSharp.dll")

ASM_RENAME = {
    "AokanaGame.dll": "Assembly-CSharp.dll",
    "AokanaFirstpass.dll": "Assembly-CSharp-firstpass.dll",
}


def main():
    assert os.path.isdir(UP_DATA), f"Missing Upgraded.app Data dir: {UP_DATA}"
    assert os.path.isfile(PATCHED_AC), f"Missing retargeted Assembly-CSharp.dll: {PATCHED_AC}"

    if os.path.exists(OUT_DIR):
        shutil.rmtree(OUT_DIR)
    os.makedirs(os.path.join(OUT_DIR, "Managed"), exist_ok=True)

    # 1. Rewrite data.unity3d: map build-only AokanaGame.dll / AokanaFirstpass.dll back to Assembly-CSharp*.dll
    src_u3d = os.path.join(UP_DATA, "data.unity3d")
    dst_u3d = os.path.join(OUT_DIR, "data.unity3d")
    env = UnityPy.load(src_u3d)
    renamed_scripts = 0
    for obj in env.objects:
        if obj.type.name == "MonoScript":
            tt = obj.read_typetree()
            asm = tt.get("m_AssemblyName", "")
            if asm in ASM_RENAME:
                tt["m_AssemblyName"] = ASM_RENAME[asm]
                obj.save_typetree(tt)
                renamed_scripts += 1
        elif obj.type.name == "BuildSettings":
            tt = obj.read_typetree()
            assert tt["m_Version"] == "2021.3.15f1", f"Unexpected version: {tt['m_Version']}"
            assert tt["m_GraphicsAPIs"] == [16], f"Unexpected gfx APIs: {tt['m_GraphicsAPIs']}"
    assert renamed_scripts > 0, "Expected at least one AokanaGame.dll MonoScript to rename"
    with open(dst_u3d, "wb") as f:
        f.write(env.file.save(packer="lz4"))
    print(f"[stage] wrote {dst_u3d} ({os.path.getsize(dst_u3d):,} bytes, renamed {renamed_scripts} MonoScripts)")

    # 2. Rewrite ScriptingAssemblies.json
    sa_src = os.path.join(UP_DATA, "ScriptingAssemblies.json")
    sa = json.load(open(sa_src, encoding="utf-8"))
    sa["names"] = [ASM_RENAME.get(n, n) for n in sa["names"]]
    assert "Assembly-CSharp.dll" in sa["names"], "Assembly-CSharp.dll missing in ScriptingAssemblies.json"
    assert "Assembly-CSharp-firstpass.dll" in sa["names"], "Assembly-CSharp-firstpass.dll missing in ScriptingAssemblies.json"
    assert "AokanaGame.dll" not in sa["names"] and "AokanaFirstpass.dll" not in sa["names"]
    with open(os.path.join(OUT_DIR, "ScriptingAssemblies.json"), "w", encoding="utf-8") as f:
        json.dump(sa, f, separators=(",", ":"))
    print("[stage] wrote ScriptingAssemblies.json (Assembly-CSharp.dll + Assembly-CSharp-firstpass.dll)")

    # 3. Copy runtime data files (RuntimeInitializeOnLoads.json, sharedassets0.resource, boot.config, app.info, *.resS)
    for fn in ("RuntimeInitializeOnLoads.json", "sharedassets0.resource", "boot.config", "app.info"):
        sp = os.path.join(UP_DATA, fn)
        if os.path.isfile(sp):
            shutil.copy2(sp, os.path.join(OUT_DIR, fn))
            print(f"[stage] copied {fn}")
    for rf in sorted(glob.glob(os.path.join(UP_DATA, "*.resS"))):
        shutil.copy2(rf, os.path.join(OUT_DIR, os.path.basename(rf)))
        print(f"[stage] copied {os.path.basename(rf)}")

    # 4. Stage Managed/ DLLs:
    #    - retargeted Assembly-CSharp.dll (exact original IL + UnityEngine.Input -> InputLegacyModule)
    #    - original Assembly-CSharp-firstpass.dll & NVorbis.dll
    #    - Unity 2021.3.15f1 UPM compiled UnityEngine.UI.dll & Unity.TextMeshPro.dll
    managed_dst = os.path.join(OUT_DIR, "Managed")
    shutil.copy2(PATCHED_AC, os.path.join(managed_dst, "Assembly-CSharp.dll"))
    shutil.copy2(os.path.join(GAME_DATA, "Managed", "Assembly-CSharp-firstpass.dll"), os.path.join(managed_dst, "Assembly-CSharp-firstpass.dll"))
    shutil.copy2(os.path.join(GAME_DATA, "Managed", "NVorbis.dll"), os.path.join(managed_dst, "NVorbis.dll"))
    shutil.copy2(os.path.join(UP_DATA, "Managed", "UnityEngine.UI.dll"), os.path.join(managed_dst, "UnityEngine.UI.dll"))
    shutil.copy2(os.path.join(UP_DATA, "Managed", "Unity.TextMeshPro.dll"), os.path.join(managed_dst, "Unity.TextMeshPro.dll"))
    print("[stage] staged Managed/ DLLs:", sorted(os.listdir(managed_dst)))


if __name__ == "__main__":
    main()
