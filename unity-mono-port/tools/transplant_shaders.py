#!/usr/bin/env python3
# Swap every Shader in an open UnityPy environment for the Metal build of the same name.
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

METAL = 14  # ShaderCompilerPlatform


def load_metal(metal_dir):
    data = os.path.join(metal_dir, "Contents", "Resources", "Data") if metal_dir.rstrip("/").endswith(".app") else metal_dir
    env = UnityPy.load(data)
    shaders, gfx = {}, None
    for obj in env.objects:
        if obj.type.name == "Shader":
            tt = obj.read_typetree()
            if METAL in tt["platforms"]: shaders[tt["m_ParsedForm"]["m_Name"]] = tt
        elif obj.type.name == "GraphicsSettings":
            gfx = obj.read_typetree()
    return shaders, gfx


def transplant(env, metal_dir, log=print):
    shaders, gfx = load_metal(metal_dir)
    replaced, missing, prop_diffs = [], [], []
    for obj in env.objects:
        if obj.type.name == "Shader":
            tt = obj.read_typetree()
            name = tt["m_ParsedForm"]["m_Name"]
            metal = shaders.get(name)
            if metal is None: missing.append(name); continue
            old_props = [p["m_Name"] for p in tt["m_ParsedForm"]["m_PropInfo"]["m_Props"]]
            new_props = [p["m_Name"] for p in metal["m_ParsedForm"]["m_PropInfo"]["m_Props"]]
            if set(old_props) - set(new_props): prop_diffs.append((name, sorted(set(old_props) - set(new_props))))
            new = dict(metal)
            for keep in ("m_Name", "m_Dependencies", "m_NonModifiableTextures"):
                if keep in tt: new[keep] = tt[keep]
            obj.save_typetree(new)
            replaced.append(name)
        elif obj.type.name == "GraphicsSettings" and gfx is not None:
            tt = obj.read_typetree()
            defs = [d for d in tt["m_ShaderDefinesPerShaderCompiler"] if d["shaderPlatform"] != METAL]
            defs += [d for d in gfx["m_ShaderDefinesPerShaderCompiler"] if d["shaderPlatform"] == METAL]
            tt["m_ShaderDefinesPerShaderCompiler"] = defs
            obj.save_typetree(tt)
    log(f"shaders replaced with Metal builds: {len(replaced)}; without a Metal build: {missing or 'none'}")
    for name, props in prop_diffs:
        log(f"  note: {name} loses properties {props} (not in the Metal build's source)")
    return replaced, missing


if __name__ == "__main__":
    env = UnityPy.load(sys.argv[1])
    transplant(env, sys.argv[2])
