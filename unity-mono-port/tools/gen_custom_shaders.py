#!/usr/bin/env python3
# Rebuild compilable ShaderLab sources for a game's own shaders from their Vulkan programs.
# usage: gen_custom_shaders.py <unity file> <out dir> <name-regex>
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
TOOLS = os.path.dirname(os.path.abspath(__file__))
VULKAN, SPIRV = 18, 25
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
    n = struct.unpack_from("<i", segs[0], 0)[0]
    out = []
    for i in range(n):
        off, ln, seg = struct.unpack_from("<iii", segs[0], 4 + 12 * i)
        out.append(segs[seg][off:off + ln])
    return out


def program_code(entry):
    pos = 8 + 16
    nkw = struct.unpack_from("<i", entry, pos)[0]; pos += 4
    for _ in range(nkw):
        ln = struct.unpack_from("<i", entry, pos)[0]; pos += 4 + ((ln + 3) & ~3)
    ln = struct.unpack_from("<i", entry, pos)[0]; pos += 4
    return entry[pos:pos + ln]


def stage_spirv(code, stage_index, td):
    off, size = struct.unpack_from("<ii", code, 4 + 8 * stage_index)
    sm_path = os.path.join(td, f"s{stage_index}.smolv")
    spv_path = os.path.join(td, f"s{stage_index}.spv")
    open(sm_path, "wb").write(code[off:off + size])
    subprocess.run([smolv_bin(), sm_path, spv_path], check=True)
    return spv_path


def cross(spv, *args):
    r = subprocess.run(["spirv-cross", spv, *args], capture_output=True, text=True, check=True)
    return r.stdout


def params(ps, key):
    names = {v: k for k, v in ps["m_NameIndices"]}
    cp = ps[key]["m_CommonParameters"]
    tex = {t["m_Index"]: (names[t["m_NameIndex"]], t["m_SamplerIndex"]) for t in cp["m_TextureParams"]}
    vec = {}
    for cb in cp["m_ConstantBuffers"]:
        for v in cb["m_VectorParams"]: vec[v["m_Index"]] = names[v["m_NameIndex"]]
        for m in cb["m_MatrixParams"]: vec[m["m_Index"]] = names[m["m_NameIndex"]]
    for v in cp["m_VectorParams"]: vec.setdefault(v["m_Index"], names[v["m_NameIndex"]])
    return tex, vec


def vk_cbuffers(blob):
    def rstr(pos):
        n = struct.unpack_from("<i", blob, pos)[0]
        if not 0 < n < 128 or pos + 4 + n > len(blob): return None, pos
        raw = blob[pos + 4:pos + 4 + n]
        if not re.fullmatch(rb"[A-Za-z_$][A-Za-z0-9_$]*", raw): return None, pos
        return raw.decode(), pos + 4 + ((n + 3) & ~3)
    found = {}
    for start in range(0, len(blob) - 12, 4):
        name, pos = rstr(start)
        if not name or pos + 8 > len(blob): continue
        size, count = struct.unpack_from("<ii", blob, pos); pos += 8
        if not (0 < size <= 65536 and 0 < count <= 64): continue
        members, ok = {}, True
        for _ in range(count):
            mname, pos = rstr(pos)
            if not mname or pos + 24 > len(blob): ok = False; break
            off = struct.unpack_from("<6i", blob, pos)[5]; pos += 24
            if not 0 <= off < size: ok = False; break
            members[off] = mname
        if ok: found[name] = members
    return found


def fragment(hlsl, tex, vec, pix_cb):
    (void_vec := vec)
    _ = void_vec
    rename = {}
    regs = re.findall(r"Texture2D<float4> (\w+) : register\(t(\d+)\);", hlsl)
    samps = re.findall(r"SamplerState (\w+) : register\(s(\d+)\);", hlsl)
    nsamp = len(samps)
    sampler_owner = {si: name for _, (name, si) in tex.items()}
    for var, t in regs: rename[var] = tex[int(t) - nsamp][0]
    for var, s in samps: rename[var] = "sampler" + sampler_owner[int(s)]
    for cbvar, body in re.findall(r"cbuffer (\w+) : register\(b\d+\)\s*\{(.*?)\};", hlsl, re.S):
        for mem, c, comp in re.findall(r"\w+ (\w+) : packoffset\(c(\d+)(?:\.(\w))?\);", body):
            off = int(c) * 16 + ("xyzw".index(comp) * 4 if comp else 0)
            rename[mem] = pix_cb[off]
    decls = []
    for var, t in regs: decls.append(f"Texture2D {rename[var]};")
    for var, s in samps: decls.append(f"SamplerState {rename[var]};")
    for cbvar, body in re.findall(r"cbuffer (\w+) : register\(b\d+\)\s*\{(.*?)\};", hlsl, re.S):
        for typ, mem in re.findall(r"(\w+) (\w+) : packoffset", body): decls.append(f"{typ} {rename[mem]};")
    code = re.sub(r"cbuffer \w+ : register\(b\d+\)\s*\{.*?\};", "", hlsl, flags=re.S)
    code = re.sub(r"(Texture2D<float4>|SamplerState) \w+ : register\(\w\d+\);\n", "", code)
    inputs = re.findall(r"(\w+) (\w+) : TEXCOORD(\d+);", re.search(r"struct SPIRV_Cross_Input\s*\{(.*?)\};", code, re.S).group(1))
    output = re.search(r"struct SPIRV_Cross_Output\s*\{\s*\w+ (\w+) : SV_Target0;", code, re.S).group(1)
    code = re.sub(r"struct SPIRV_Cross_(Input|Output)\s*\{.*?\};", "", code, flags=re.S)
    code = re.sub(r"SPIRV_Cross_Output main\(.*", "", code, flags=re.S)
    for a, b in sorted(rename.items(), key=lambda kv: -len(kv[0])):
        code = re.sub(rf"\b{re.escape(a)}\b", b, code)
    return decls, code.strip(), inputs, output


def vertex_outputs(glsl, vec):
    ins = {n: int(l) for l, n in re.findall(r"layout\(location = (\d+)\) in vec4 (\w+);", glsl)}
    outs = {n: int(l) for l, t, n in re.findall(r"layout\(location = (\d+)\) out (\w+) (\w+);", glsl)}
    body = glsl[glsl.index("void main()"):]
    st_name = next((n for n in vec.values() if n.endswith("_ST")), None)
    uv_inputs = set()
    exprs = {}
    for name, loc in outs.items():
        lines = [l.strip() for l in body.splitlines() if re.match(rf"\s*{name}\b\s*=", l)]
        rhs = " ".join(lines)
        m = re.search(r"\((\w+)\.xy \* _\d+\._m\d+\.xy\) \+ _\d+\._m\d+\.zw", rhs)
        if m: uv_inputs.add(m.group(1)); exprs[loc] = ("st", m.group(1)); continue
        if re.search(r"_9\.zw", rhs): exprs[loc] = ("grab", None); continue
        m = re.search(rf"{name} = (\w+)\.w \* ([0-9.]+);", rhs)
        if m: exprs[loc] = ("wk", m.group(1), m.group(2)); continue
        m = re.search(rf"{name} = (\w+)(\.xy)?;", rhs)
        if m and m.group(1) in ins:
            if name.startswith("vs_TEXCOORD"): uv_inputs.add(m.group(1))
            exprs[loc] = ("pass", m.group(1), m.group(2) or ""); continue
        raise SystemExit(f"unclassified vertex output {name}: {rhs}")
    pos_in = next(n for n, l in ins.items() if l == 0)
    sem = {n: ("POSITION" if n == pos_in else "TEXCOORD0" if n in uv_inputs else "COLOR") for n in ins}
    field = {"POSITION": "vertex", "TEXCOORD0": "texcoord", "COLOR": "color"}
    def unity(e):
        if e[0] == "st": return f"TRANSFORM_TEX(v.{field[sem[e[1]]]}.xy, {st_name[:-3]})"
        if e[0] == "grab": return "ComputeGrabScreenPos(o.pos)"
        if e[0] == "wk": return f"v.{field[sem[e[1]]]}.w * {e[2]}"
        return f"v.{field[sem[e[1]]]}{e[2]}"
    appdata = sorted({sem[n] for n in ins}, key=["POSITION", "TEXCOORD0", "COLOR"].index)
    return {loc: unity(e) for loc, e in exprs.items()}, [(field[s], s) for s in appdata], st_name


BLEND = ["Zero", "One", "DstColor", "SrcColor", "OneMinusDstColor", "SrcAlpha", "OneMinusSrcColor", "DstAlpha",
         "OneMinusDstAlpha", "SrcAlphaSaturate", "OneMinusSrcAlpha"]
BLENDOP = ["Add", "Sub", "RevSub", "Min", "Max"]
CMP = ["Disabled", "Never", "Less", "Equal", "LEqual", "Greater", "NotEqual", "GEqual", "Always"]
STENCILOP = ["Keep", "Zero", "Replace", "IncrSat", "DecrSat", "Invert", "IncrWrap", "DecrWrap"]


def fv(x, table=None):
    if x["name"] and x["name"] != "<noninit>": return f"[{x['name']}]"
    v = int(x["val"]) if float(x["val"]).is_integer() else x["val"]
    return table[v] if table else str(v)


def state_lines(st):
    out, b = [], st["rtBlend0"]
    src, dst = fv(b["srcBlend"], BLEND), fv(b["destBlend"], BLEND)
    srca, dsta = fv(b["srcBlendAlpha"], BLEND), fv(b["destBlendAlpha"], BLEND)
    if (src, dst, srca, dsta) != ("One", "Zero", "One", "Zero"):
        out.append(f"  Blend {src} {dst}" + ("" if (srca, dsta) == (src, dst) else f", {srca} {dsta}"))
    op, opa = fv(b["blendOp"], BLENDOP), fv(b["blendOpAlpha"], BLENDOP)
    if (op, opa) != ("Add", "Add"): out.append(f"  BlendOp {op}" + ("" if opa == op else f", {opa}"))
    cm = b["colMask"]
    if cm["name"] and cm["name"] != "<noninit>": out.append(f"  ColorMask [{cm['name']}]")
    elif int(cm["val"]) != 15:
        m = int(cm["val"]); out.append("  ColorMask " + ("".join(c for c, bit in zip("RGBA", (8, 4, 2, 1)) if m & bit) or "0"))
    zt = fv(st["zTest"], CMP)
    if zt != "LEqual": out.append("  ZTest " + ("Off" if zt == "Disabled" else zt))
    zw = st["zWrite"]
    if zw["name"] and zw["name"] != "<noninit>": out.append(f"  ZWrite [{zw['name']}]")
    elif int(zw["val"]) != 1: out.append("  ZWrite Off")
    cu = st["culling"]
    if cu["name"] and cu["name"] != "<noninit>": out.append(f"  Cull [{cu['name']}]")
    elif int(cu["val"]) != 2: out.append("  Cull " + ["Off", "Front", "Back"][int(cu["val"])])
    if fv(st["offsetFactor"]) != "0" or fv(st["offsetUnits"]) != "0":
        out.append(f"  Offset {fv(st['offsetFactor'])}, {fv(st['offsetUnits'])}")
    if int(st["alphaToMask"]["val"]) > 0 or st["alphaToMask"]["name"] not in ("", "<noninit>"):
        out.append(f"  AlphaToMask {fv(st['alphaToMask']) if st['alphaToMask']['name'] not in ('', '<noninit>') else 'On'}")
    so = st["stencilOp"]
    stencil_used = (fv(st["stencilRef"]) != "0" or fv(st["stencilReadMask"]) != "255" or fv(st["stencilWriteMask"]) != "255"
                    or fv(so["comp"], CMP) != "Always" or any(fv(so[k], STENCILOP) != "Keep" for k in ("pass", "fail", "zFail")))
    if stencil_used:
        out += ["  Stencil {", f"   Ref {fv(st['stencilRef'])}", f"   ReadMask {fv(st['stencilReadMask'])}",
                f"   WriteMask {fv(st['stencilWriteMask'])}", f"   Comp {fv(so['comp'], CMP)}", f"   Pass {fv(so['pass'], STENCILOP)}",
                f"   Fail {fv(so['fail'], STENCILOP)}", f"   ZFail {fv(so['zFail'], STENCILOP)}", "  }"]
    return out


env = UnityPy.load(src)
for obj in env.objects:
    if obj.type.name != "Shader": continue
    tt = obj.read_typetree(); pf = tt["m_ParsedForm"]; name = pf["m_Name"]
    if not pat.search(name): continue
    sh = obj.read(); entries = platform_entries(tt, VULKAN)
    out = ["// Rebuilt for Metal from the game's Vulkan program (tools/gen_custom_shaders.py).",
           f'Shader "{name}" {{', SC.ConvertSerializedProperties(sh.m_ParsedForm.m_PropInfo)]
    for si, sub in enumerate(pf["m_SubShaders"]):
        osub = sh.m_ParsedForm.m_SubShaders[si]
        out += ["SubShader {", SC.ConvertSerializedTagMap(osub.m_Tags, 1)]
        for pi, ps in enumerate(sub["m_Passes"]):
            if ps["m_Type"] == 2:
                out.append(f' GrabPass {{ "{ps["m_TextureName"]}" }}' if ps["m_TextureName"] else " GrabPass { }")
                continue
            pv = ps["progVertex"]
            tier, k = next((t, j) for t, subs in enumerate(pv["m_PlayerSubPrograms"]) for j, s in enumerate(subs) if s["m_GpuProgramType"] == SPIRV)
            sp = pv["m_PlayerSubPrograms"][tier][k]
            code = program_code(entries[sp["m_BlobIndex"]])
            with tempfile.TemporaryDirectory() as td:
                vs_glsl = cross(stage_spirv(code, 0, td), "--version", "450")
                fs_hlsl = cross(stage_spirv(code, 1, td), "--hlsl", "--shader-model", "50")
            ftex, fvec = params(ps, "progFragment")
            _, vvec = params(ps, "progVertex")
            vparam_blob = entries[pv["m_ParameterBlobIndices"][tier][k]]
            for n in re.findall(rb"([A-Za-z_][A-Za-z0-9_]*_ST)\x00", vparam_blob):
                vvec.setdefault(-1 - len(vvec), n.decode())
            pix_cb = {}
            for cbname, members in vk_cbuffers(vparam_blob).items():
                if cbname.startswith("PGlobals"): pix_cb.update(members)
            decls, fcode, finputs, fout = fragment(fs_hlsl, ftex, fvec, pix_cb)
            vexpr, appdata, st = vertex_outputs(vs_glsl, vvec)
            st_decl = [f"float4 {st};"] if st else []
            v2f = [f"    {t} {n} : TEXCOORD{l};" for t, n, l in finputs]
            assigns = [f"    o.{n} = {vexpr[int(l)]};" for t, n, l in finputs]
            copies = [f"    {n} = i.{n};" for t, n, l in finputs]
            out += [" Pass {", SC.ConvertSerializedTagMap(osub.m_Passes[pi].m_State.m_Tags, 2), *state_lines(ps["m_State"]),
                    "  CGPROGRAM", "  #pragma vertex vert", "  #pragma fragment frag", "  #pragma target 3.5", '  #include "UnityCG.cginc"',
                    *decls, *st_decl,
                    "struct appdata {", *[f"    float4 {f} : {s};" for f, s in appdata], "};",
                    "struct v2f {", "    float4 pos : SV_POSITION;", *v2f, "};",
                    fcode,
                    "v2f vert(appdata v) {", "    v2f o;", "    o.pos = UnityObjectToClipPos(v.vertex);", *assigns, "    return o;", "}",
                    "float4 frag(v2f i) : SV_Target {", *copies, "    frag_main();", f"    return {fout};", "}",
                    "  ENDCG", " }"]
        out.append("}")
    if pf["m_FallbackName"]: out.append(f'Fallback "{pf["m_FallbackName"]}"')
    out.append("}")
    fn = os.path.join(outdir, re.sub(r"[^A-Za-z0-9_.-]+", "_", name) + ".shader")
    open(fn, "w", encoding="utf-8").write("\n".join(l for l in out if l is not None) + "\n")
    print("wrote", fn.split("/")[-1])
