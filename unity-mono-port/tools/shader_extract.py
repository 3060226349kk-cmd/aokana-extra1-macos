#!/usr/bin/env python3
# Export shaders (Unity 2021.2+ serialized format) as annotated ShaderLab with decompiled Vulkan stages.
# usage: shader_extract.py <unity file> <outdir> <name-regex> [glsl|hlsl]
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

try:
    import UnityPy
    from UnityPy.export import ShaderConverter as SC
    from UnityPy.helpers import CompressionHelper
except ModuleNotFoundError:
    if os.environ.get("_UMAC_UV_REEXEC") != "1" and shutil.which("uv"):
        env = dict(os.environ, _UMAC_UV_REEXEC="1")
        os.execvpe(
            "uv",
            ["uv", "run", "--no-project", "--quiet", "--with", "UnityPy", "python", "-I", os.path.abspath(__file__), *sys.argv[1:]],
            env,
        )
    raise

src, outdir, pat = sys.argv[1], sys.argv[2], re.compile(sys.argv[3])
lang = sys.argv[4] if len(sys.argv) > 4 else "glsl"
TOOLS = os.path.dirname(os.path.abspath(__file__))
VULKAN, SPIRV = 18, 25
STAGES = ["vertex", "fragment", "hull", "domain", "geometry", "raytracing"]
os.makedirs(outdir, exist_ok=True)


def smolv_bin() -> str:
    cand = os.environ.get("SMOLV_DECODE_BIN", "")
    if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
        return cand
    local = os.path.join(TOOLS, "smolv_decode")
    if os.path.isfile(local) and os.access(local, os.X_OK):
        return local
    tmp_bin = os.path.join(tempfile.gettempdir(), "unity-mono-port", "bin", "smolv_decode")
    if not (os.path.isfile(tmp_bin) and os.access(tmp_bin, os.X_OK)):
        subprocess.run(
            [os.path.join(TOOLS, "build_smolv_decode.sh")],
            env=dict(os.environ, SMOLV_OUT=tmp_bin),
            check=True,
        )
    return tmp_bin


def platform_entries(tt, platform):
    p = tt["platforms"].index(platform)
    blob = bytes(tt["compressedBlob"])
    segs = [CompressionHelper.decompress_lz4(blob[o:o + c], d)
            for o, c, d in zip(tt["offsets"][p], tt["compressedLengths"][p], tt["decompressedLengths"][p])]
    table = segs[0]
    n = struct.unpack_from("<i", table, 0)[0]
    out = []
    for i in range(n):
        off, ln, seg = struct.unpack_from("<iii", table, 4 + 12 * i)
        out.append(segs[seg][off:off + ln])
    return out


def program_code(entry):
    ver, typ = struct.unpack_from("<ii", entry, 0)
    _ = ver
    pos = 8 + 16
    nkw = struct.unpack_from("<i", entry, pos)[0]; pos += 4
    for _ in range(nkw):
        ln = struct.unpack_from("<i", entry, pos)[0]; pos += 4 + ((ln + 3) & ~3)
    ln = struct.unpack_from("<i", entry, pos)[0]; pos += 4
    return typ, entry[pos:pos + ln]


def decompile_vulkan(code: bytes) -> str:
    out, pos, first = [], 4, len(code)
    for stage in STAGES:
        if pos + 8 > first: break
        off, size = struct.unpack_from("<ii", code, pos); pos += 8
        if size <= 0 or off + size > len(code): continue
        first = min(first, off)
        with tempfile.TemporaryDirectory() as td:
            sm, spv = os.path.join(td, "s.smolv"), os.path.join(td, "s.spv")
            open(sm, "wb").write(code[off:off + size])
            r = subprocess.run([smolv_bin(), sm, spv], capture_output=True, text=True)
            if r.returncode: out.append(f"// {stage}: smolv decode failed: {r.stderr.strip()}"); continue
            args = ["spirv-cross", spv] + (["--hlsl", "--shader-model", "50"] if lang == "hlsl" else ["--version", "450"])
            r = subprocess.run(args, capture_output=True, text=True)
            out.append(f"// ---- {stage} ({lang}) ----\n" + (r.stdout if r.returncode == 0 else "// spirv-cross failed: " + r.stderr))
    return "\n".join(out)


env = UnityPy.load(src)
for obj in env.objects:
    if obj.type.name != "Shader": continue
    tt = obj.read_typetree()
    pf = tt["m_ParsedForm"]
    name = pf["m_Name"]
    if not pat.search(name) or VULKAN not in tt["platforms"]: continue
    sh = obj.read()
    entries = platform_entries(tt, VULKAN)
    kwnames = pf["m_KeywordNames"]
    lines = [f'Shader "{name}" {{', SC.ConvertSerializedProperties(sh.m_ParsedForm.m_PropInfo)]
    for si, sub in enumerate(pf["m_SubShaders"]):
        osub = sh.m_ParsedForm.m_SubShaders[si]
        lines.append(f"SubShader {{  // LOD {sub['m_LOD']}")
        lines.append(SC.ConvertSerializedTagMap(osub.m_Tags, 1))
        for pi, ps in enumerate(sub["m_Passes"]):
            ops = osub.m_Passes[pi]
            lines.append(f" Pass {{  // type {ps['m_Type']} name '{ps['m_State'].get('m_Name', '')}'")
            if ps["m_Type"] == 0:
                lines.append(SC.ConvertSerializedShaderState(ops.m_State))
            for stage_key in ("progVertex", "progFragment"):
                for tier, subs in enumerate(ps[stage_key]["m_PlayerSubPrograms"]):
                    for sp in subs:
                        if sp["m_GpuProgramType"] != SPIRV: continue
                        kws = [kwnames[i] for i in sp["m_KeywordIndices"]]
                        typ, code = program_code(entries[sp["m_BlobIndex"]])
                        lines.append(f"  // ===== {stage_key} tier-list {tier} blob {sp['m_BlobIndex']} keywords: {' '.join(kws) or '(none)'}")
                        lines.append(decompile_vulkan(code))
            lines.append(" }")
        lines.append("}")
    lines.append(f'Fallback "{pf["m_FallbackName"]}"' if pf["m_FallbackName"] else "")
    lines.append("}")
    text = "\n".join(lines)
    fn = os.path.join(outdir, re.sub(r"[^A-Za-z0-9_.-]+", "_", name) + ".shader.txt")
    open(fn, "w", encoding="utf-8").write(text)
    print(f"{name:<30} -> {fn.split('/')[-1]}  ({len(text)} chars)")
