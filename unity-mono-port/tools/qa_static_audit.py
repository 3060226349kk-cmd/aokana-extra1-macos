#!/usr/bin/env python3
"""Parameterized deterministic full-table static QA auditor for Unity (Mono) macOS ports.

Supports arbitrary Unity Mono games via --port-env (or auto-discovered ./port.env) and retains
4/4 reverse mutation self-tests (--self-test-mutation):
  1. missing_pinvoke
  2. bad_gfxapi
  3. missing_metal_shader
  4. broken_mount_font

Usage:
  python3 tools/qa_static_audit.py --port-env path/to/port.env --self-test-mutation
  python3 tools/qa_static_audit.py --port-env path/to/port.env --app path/to/App.app --out report.json
"""

import argparse
import ctypes
import datetime
import glob
import hashlib
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import xml.etree.ElementTree as ET

try:
    import UnityPy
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

TOOLS_DIR = os.path.dirname(os.path.abspath(__file__))
SHARED_ROOT = os.path.dirname(TOOLS_DIR)

METAL_SHADER_PLATFORM = 14
GFX_DEVICE_METAL = 16
METAL_GPU_PROGRAM_TYPES = {23, 24}  # 23 = MetalVS, 24 = MetalFS in Unity 2021.3
WIN_SHADER_PLATFORMS = {4: "d3d11", 18: "vulkan"}

LEAK_PATH_PREFIXES = ("/opt/homebrew", "/usr/local", "/Users/", "/tmp/", "/var/")
ARCHIVE_EXTENSIONS = (".zip", ".tar", ".tgz", ".gz", ".7z", ".rar", ".bz2", ".xz")

ALL_MUTATION_FAULTS = (
    "missing_pinvoke",
    "bad_gfxapi",
    "missing_metal_shader",
    "broken_mount_font",
)


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def fmt_mtime(ns: int) -> str:
    return datetime.datetime.fromtimestamp(ns / 1e9).strftime("%Y-%m-%d %H:%M:%S.%f")


def parse_port_env_file(env_path: str, proj_dir: str) -> dict[str, str]:
    cfg: dict[str, str] = {}
    home = os.path.expanduser("~")
    if not env_path or not os.path.isfile(env_path):
        return cfg

    with open(env_path, encoding="utf-8") as f:
        for raw_line in f:
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[7:].strip()
            m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", line)
            if not m:
                continue
            key, rhs = m.group(1), m.group(2).strip()
            if len(rhs) >= 2 and rhs[0] == "'" and rhs[-1] == "'":
                val = rhs[1:-1]
            elif len(rhs) >= 2 and rhs[0] == '"' and rhs[-1] == '"':
                val = rhs[1:-1]
            else:
                # Strip trailing inline comment on unquoted value
                val = re.sub(r"\s+#.*$", "", rhs).strip()

            def _repl(match: re.Match) -> str:
                vname = match.group(1) or match.group(2)
                if vname == "HOME":
                    return home
                if vname in ("PROJ", "PROJ_DIR"):
                    return proj_dir
                if vname in cfg:
                    return cfg[vname]
                return os.environ.get(vname, "")

            if not (len(rhs) >= 2 and rhs[0] == "'" and rhs[-1] == "'"):
                val = re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)", _repl, val)
            if val.startswith("~/"):
                val = os.path.join(home, val[2:])
            cfg[key] = val
    return cfg


def resolve_audit_config(args: argparse.Namespace) -> dict:
    port_env = args.port_env or os.environ.get("PORT_ENV")
    if not port_env:
        if args.project and os.path.isfile(os.path.join(args.project, "port.env")):
            port_env = os.path.join(args.project, "port.env")
        elif os.path.isfile(os.path.join(os.getcwd(), "port.env")):
            port_env = os.path.join(os.getcwd(), "port.env")
        else:
            port_env = os.path.join(SHARED_ROOT, "profiles", "aokana_extra2.env")
    port_env = os.path.abspath(port_env)

    if args.project:
        project_dir = os.path.abspath(args.project)
    elif os.path.basename(port_env) == "port.env":
        project_dir = os.path.dirname(port_env)
    elif os.path.isfile(os.path.join(os.getcwd(), "port.env")):
        project_dir = os.path.abspath(os.getcwd())
    else:
        project_dir = SHARED_ROOT

    raw = parse_port_env_file(port_env, project_dir)
    app_name = raw.get("APP_NAME", "苍之彼方的四重奏 EXTRA2")
    exec_name = raw.get("EXEC_NAME", "AokanaEXTRA2")
    bundle_id = raw.get("BUNDLE_ID", "io.github.aokana.extra2.macos")
    data_subdir = raw.get("DATA_SUBDIR", f"{exec_name}_Data")
    support_sub = raw.get("SUPPORT_DIR", exec_name)
    font_rel = raw.get("FONT_BUNDLE_REL", "")
    mount_extra = [x for x in raw.get("MOUNT_EXTRA_FILES", "").split() if x]
    port_profile = raw.get("PORT_PROFILE", "generic")

    game_dir = os.path.abspath(
        os.path.expanduser(args.game or os.environ.get("GAME") or raw.get("GAME_DIR_DEFAULT", ""))
    )
    support_dir = os.path.abspath(
        os.path.expanduser(args.support or f"~/Library/Application Support/{support_sub}")
    )

    app_path = args.app
    if not app_path:
        for cand in [
            os.environ.get("APP_BUNDLE", ""),
            os.environ.get("OUT", ""),
            os.path.join(project_dir, "out", f"{app_name}.app"),
        ]:
            if cand and os.path.isdir(cand):
                app_path = cand
                break
    if not app_path:
        built = sorted(glob.glob(os.path.join(project_dir, "build", "out", "*", f"{app_name}.app")))
        if built:
            app_path = built[-1]
        else:
            app_path = os.path.expanduser(f"~/Applications/{app_name}.app")
    app_path = os.path.abspath(os.path.expanduser(app_path))

    deps_dir = os.environ.get("DEPS_DIR") or raw.get("DEPS_DIR") or os.path.join(project_dir, "build", "deps")
    player_data_dir = os.environ.get("PLAYER_DATA_DIR") or raw.get("PLAYER_DATA_DIR", "")
    if player_data_dir:
        player_data_dir = os.path.abspath(os.path.expanduser(player_data_dir))
    use_player_data_dir = bool(player_data_dir and os.path.isfile(os.path.join(player_data_dir, "data.unity3d")))
    source_data_unity3d = (
        os.path.join(player_data_dir, "data.unity3d")
        if use_player_data_dir
        else os.path.join(game_dir, data_subdir, "data.unity3d")
    )

    return {
        "port_env": port_env,
        "project_dir": project_dir,
        "shared_root": SHARED_ROOT,
        "app_path": app_path,
        "app_name": app_name,
        "exec_name": exec_name,
        "bundle_id": bundle_id,
        "game_dir": game_dir,
        "data_subdir": data_subdir,
        "support_sub": support_sub,
        "support_dir": support_dir,
        "font_rel": font_rel,
        "mount_extra": mount_extra,
        "port_profile": port_profile,
        "deps_dir": deps_dir,
        "player_data_dir": player_data_dir,
        "use_player_data_dir": use_player_data_dir,
        "source_data_unity3d": source_data_unity3d,
    }


# ---------------------------------------------------------------------------
# Pure-Python ECMA-335 CLI Metadata Reader (zero external PE dependencies)
# ---------------------------------------------------------------------------

def parse_cli_assembly(pe_path: str) -> dict:
    with open(pe_path, "rb") as f:
        data = f.read()
    if data[:2] != b"MZ":
        raise ValueError(f"Not a PE file: {pe_path}")
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    if data[e_lfanew : e_lfanew + 4] != b"PE\x00\x00":
        raise ValueError(f"Invalid PE signature in {pe_path}")
    coff_off = e_lfanew + 4
    num_sec = struct.unpack_from("<H", data, coff_off + 2)[0]
    opt_size = struct.unpack_from("<H", data, coff_off + 16)[0]
    opt_off = coff_off + 20
    magic = struct.unpack_from("<H", data, opt_off)[0]
    dd_off = opt_off + (112 if magic == 0x20B else 96)
    cli_rva, _ = struct.unpack_from("<II", data, dd_off + 14 * 8)
    if cli_rva == 0:
        return {"pinvokes": [], "typerefs": []}

    sec_off = opt_off + opt_size
    sections = []
    for i in range(num_sec):
        s = sec_off + i * 40
        vsize, vrva, rsize, roff = struct.unpack_from("<IIII", data, s + 8)
        sections.append((vrva, max(vsize, rsize), roff))

    def rva_to_off(rva: int) -> int:
        for vrva, sz, roff in sections:
            if vrva <= rva < vrva + sz:
                return roff + (rva - vrva)
        raise ValueError(f"Unmapped RVA {rva:#x} in {pe_path}")

    cli_off = rva_to_off(cli_rva)
    md_rva, _ = struct.unpack_from("<II", data, cli_off + 8)
    md_off = rva_to_off(md_rva)
    if data[md_off : md_off + 4] != b"BSJB":
        raise ValueError(f"Invalid CLI metadata signature in {pe_path}")
    ver_len = struct.unpack_from("<I", data, md_off + 12)[0]
    pos = md_off + 16 + ver_len
    if pos % 4:
        pos += 4 - (pos % 4)
    num_streams = struct.unpack_from("<H", data, pos + 2)[0]
    pos += 4
    streams = {}
    for _ in range(num_streams):
        s_off, s_sz = struct.unpack_from("<II", data, pos)
        pos += 8
        end = data.index(b"\x00", pos)
        sname = data[pos:end].decode("ascii")
        pos = (end + 4) & ~3
        streams[sname] = data[md_off + s_off : md_off + s_off + s_sz]

    strings = streams["#Strings"]

    def get_str(idx: int) -> str:
        if idx == 0:
            return ""
        end = strings.index(b"\x00", idx)
        return strings[idx:end].decode("utf-8", "replace")

    tilde = streams.get("#~") or streams.get("#-")
    heap_sizes = tilde[6]
    str_sz = 4 if (heap_sizes & 1) else 2
    guid_sz = 4 if (heap_sizes & 2) else 2
    blob_sz = 4 if (heap_sizes & 4) else 2
    valid, _ = struct.unpack_from("<QQ", tilde, 8)
    tpos = 24
    counts = [0] * 64
    for tid in range(64):
        if (valid >> tid) & 1:
            counts[tid] = struct.unpack_from("<I", tilde, tpos)[0]
            tpos += 4

    def simple_sz(tid: int) -> int:
        return 4 if counts[tid] >= 65536 else 2

    def coded_sz(bits: int, tids: list[int]) -> int:
        limit = 1 << (16 - bits)
        return 4 if any(counts[t] >= limit for t in tids) else 2

    def rd_idx(buf: bytes, off: int, sz: int) -> tuple[int, int]:
        if sz == 4:
            return struct.unpack_from("<I", buf, off)[0], off + 4
        return struct.unpack_from("<H", buf, off)[0], off + 2

    tdor_sz = coded_sz(2, [0x02, 0x01, 0x1B])
    hc_sz = coded_sz(2, [0x04, 0x08, 0x17])
    hca_sz = coded_sz(
        5,
        [
            0x06, 0x04, 0x01, 0x02, 0x08, 0x09, 0x0A, 0x00, 0x0E, 0x17, 0x14,
            0x11, 0x1A, 0x1B, 0x20, 0x23, 0x26, 0x27, 0x28, 0x2A, 0x2C, 0x2B,
        ],
    )
    hfm_sz = coded_sz(1, [0x04, 0x08])
    hds_sz = coded_sz(2, [0x02, 0x06, 0x20])
    mrp_sz = coded_sz(3, [0x02, 0x01, 0x1A, 0x06, 0x1B])
    hs_sz = coded_sz(1, [0x14, 0x17])
    mdor_sz = coded_sz(1, [0x06, 0x0A])
    mf_sz = coded_sz(1, [0x04, 0x06])
    cat_sz = coded_sz(3, [0x06, 0x0A])
    rs_sz = coded_sz(2, [0x00, 0x1A, 0x23, 0x01])

    row_sizes = {
        0x00: 2 + str_sz + guid_sz * 3,
        0x01: rs_sz + str_sz * 2,
        0x02: 4 + str_sz * 2 + tdor_sz + simple_sz(0x04) + simple_sz(0x06),
        0x03: simple_sz(0x04),
        0x04: 2 + str_sz + blob_sz,
        0x05: simple_sz(0x06),
        0x06: 4 + 2 + 2 + str_sz + blob_sz + simple_sz(0x08),
        0x07: simple_sz(0x08),
        0x08: 2 + 2 + str_sz,
        0x09: simple_sz(0x02) + tdor_sz,
        0x0A: mrp_sz + str_sz + blob_sz,
        0x0B: 2 + hc_sz + blob_sz,
        0x0C: hca_sz + cat_sz + blob_sz,
        0x0D: hfm_sz + blob_sz,
        0x0E: 2 + hds_sz + blob_sz,
        0x0F: 2 + 4 + simple_sz(0x02),
        0x10: 4 + simple_sz(0x04),
        0x11: blob_sz,
        0x12: simple_sz(0x02) + simple_sz(0x14),
        0x13: simple_sz(0x14),
        0x14: 2 + str_sz + tdor_sz,
        0x15: simple_sz(0x02) + simple_sz(0x17),
        0x16: simple_sz(0x17),
        0x17: 2 + str_sz + blob_sz,
        0x18: 2 + simple_sz(0x06) + hs_sz,
        0x19: simple_sz(0x02) + mdor_sz * 2,
        0x1A: str_sz,
        0x1B: blob_sz,
        0x1C: 2 + mf_sz + str_sz + simple_sz(0x1A),
    }

    table_offs = {}
    cur = tpos
    for tid in range(0x1D):
        if counts[tid]:
            table_offs[tid] = cur
            cur += counts[tid] * row_sizes[tid]

    typerefs = set()
    if counts[0x01]:
        off = table_offs[0x01]
        for _ in range(counts[0x01]):
            _, p = rd_idx(tilde, off, rs_sz)
            tn, p = rd_idx(tilde, p, str_sz)
            tns, _ = rd_idx(tilde, p, str_sz)
            full = (get_str(tns) + "." if get_str(tns) else "") + get_str(tn)
            typerefs.add(full)
            off += row_sizes[0x01]

    typedefs = []
    if counts[0x02]:
        off = table_offs[0x02]
        for _ in range(counts[0x02]):
            p = off + 4
            tn, p = rd_idx(tilde, p, str_sz)
            tns, p = rd_idx(tilde, p, str_sz)
            _, p = rd_idx(tilde, p, tdor_sz)
            _, p = rd_idx(tilde, p, simple_sz(0x04))
            ml, _ = rd_idx(tilde, p, simple_sz(0x06))
            full_t = (get_str(tns) + "." if get_str(tns) else "") + get_str(tn)
            typedefs.append((full_t, ml))
            off += row_sizes[0x02]

    meth_owner = {}
    for ti, (full_t, ml_start) in enumerate(typedefs):
        ml_end = typedefs[ti + 1][1] if ti + 1 < len(typedefs) else (counts[0x06] + 1)
        for mi in range(ml_start, ml_end):
            meth_owner[mi] = full_t

    methods = {}
    if counts[0x06]:
        off = table_offs[0x06]
        for mi in range(1, counts[0x06] + 1):
            mn, _ = rd_idx(tilde, off + 8, str_sz)
            methods[mi] = get_str(mn)
            off += row_sizes[0x06]

    modrefs = {}
    if counts[0x1A]:
        off = table_offs[0x1A]
        for i in range(1, counts[0x1A] + 1):
            mn, _ = rd_idx(tilde, off, str_sz)
            modrefs[i] = get_str(mn)
            off += row_sizes[0x1A]

    pinvokes = []
    if counts[0x1C]:
        off = table_offs[0x1C]
        for _ in range(counts[0x1C]):
            flags = struct.unpack_from("<H", tilde, off)[0]
            mf, p = rd_idx(tilde, off + 2, mf_sz)
            imp_name_idx, p = rd_idx(tilde, p, str_sz)
            scope_idx, _ = rd_idx(tilde, p, simple_sz(0x1A))
            mf_tag, mf_row = mf & 1, mf >> 1
            mname = methods.get(mf_row, "?") if mf_tag == 1 else f"Field#{mf_row}"
            owner = meth_owner.get(mf_row, "?") if mf_tag == 1 else "?"
            imp_name = get_str(imp_name_idx) or mname
            pinvokes.append(
                {
                    "module": modrefs.get(scope_idx, "?"),
                    "entrypoint": imp_name,
                    "managed_method": f"{owner}::{mname}",
                    "flags": flags,
                }
            )
            off += row_sizes[0x1C]

    return {"pinvokes": pinvokes, "typerefs": sorted(typerefs)}


# ---------------------------------------------------------------------------
# Mach-O / Symbol / Mono Config Helpers
# ---------------------------------------------------------------------------

def nm_defined_exports(binary_path: str) -> set[str]:
    r = subprocess.run(["nm", "-gU", binary_path], capture_output=True, text=True, check=True)
    syms = set()
    for line in r.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[1] in ("T", "D", "S", "R"):
            sym = parts[2]
            if sym.startswith("_"):
                syms.add(sym[1:])
            syms.add(sym)
    return syms


def otool_linked_libs(binary_path: str) -> list[str]:
    r = subprocess.run(["otool", "-L", binary_path], capture_output=True, text=True, check=True)
    libs = []
    for line in r.stdout.splitlines()[1:]:
        s = line.strip()
        if s:
            libs.append(s.split(" (", 1)[0].strip())
    return libs


def os_matches_osx(os_spec: str | None) -> bool:
    if not os_spec:
        return True
    clauses = [c.strip().lower() for c in os_spec.split(",") if c.strip()]
    pos = [c for c in clauses if not c.startswith("!")]
    neg = [c[1:] for c in clauses if c.startswith("!")]
    if "osx" in neg:
        return False
    if pos and "osx" not in pos:
        return False
    return True


def parse_mono_config(config_path: str) -> dict:
    tree = ET.parse(config_path)
    root = tree.getroot()
    dllmaps = []
    dllentries = []
    for dm in root.findall("dllmap"):
        if not os_matches_osx(dm.attrib.get("os")):
            continue
        src_dll = dm.attrib.get("dll", "")
        ci = src_dll.startswith("i:")
        pat = src_dll[2:] if ci else src_dll
        if "target" in dm.attrib:
            dllmaps.append(
                {
                    "dll": pat,
                    "case_insensitive": ci,
                    "name": dm.attrib.get("name"),
                    "target": dm.attrib["target"],
                }
            )
        for de in dm.findall("dllentry"):
            if not os_matches_osx(de.attrib.get("os")):
                continue
            dllentries.append(
                {
                    "src_dll": pat,
                    "case_insensitive": ci,
                    "name": de.attrib.get("name", ""),
                    "target_dll": de.attrib.get("dll", ""),
                    "target_sym": de.attrib.get("target") or de.attrib.get("name", ""),
                }
            )
    return {"dllmaps": dllmaps, "dllentries": dllentries}


def match_dll_name(rule_dll: str, ci: bool, query_dll: str) -> bool:
    q_variants = {query_dll}
    if not query_dll.lower().endswith(".dll"):
        q_variants.add(query_dll + ".dll")
    if ci:
        r_low = rule_dll.lower()
        return any(q.lower() == r_low for q in q_variants)
    return rule_dll in q_variants


def resolve_pinvoke_route(mono_cfg: dict, module: str, entrypoint: str) -> tuple[str | None, str]:
    for de in mono_cfg["dllentries"]:
        if match_dll_name(de["src_dll"], de["case_insensitive"], module) and de["name"] == entrypoint:
            return de["target_dll"], de["target_sym"]
    matched_target = None
    for dm in mono_cfg["dllmaps"]:
        if match_dll_name(dm["dll"], dm["case_insensitive"], module):
            if dm["name"] is None or dm["name"] == entrypoint:
                matched_target = dm["target"]
    return matched_target, entrypoint


# ---------------------------------------------------------------------------
# Core Audit Sections
# ---------------------------------------------------------------------------

def audit_gate1_binaries_and_freshness(cfg: dict, failures: list[str]) -> dict:
    app_path = cfg["app_path"]
    exec_name = cfg["exec_name"]
    project_dir = cfg["project_dir"]
    shared_root = cfg["shared_root"]
    port_profile = cfg["port_profile"]
    font_rel = cfg["font_rel"]

    exec_path = os.path.join(app_path, "Contents", "MacOS", exec_name)
    fw_dir = os.path.join(app_path, "Contents", "Frameworks")
    managed_dir = os.path.join(app_path, "Contents", "Resources", "Data", "Managed")
    data_dir = os.path.join(app_path, "Contents", "Resources", "Data")

    if not os.path.isfile(exec_path):
        failures.append(f"Missing main executable: {exec_path}")
        return {"passed": False}

    with open(exec_path, "rb") as f:
        head4 = f.read(4)
    is_shell = head4[:2] == b"#!"
    is_macho64 = head4 in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf")
    if is_shell or not is_macho64:
        failures.append(f"Main executable is not a native 64-bit Mach-O (head={head4!r})")

    macho_targets = [exec_path]
    if os.path.isdir(fw_dir):
        for fn in sorted(os.listdir(fw_dir)):
            if fn.endswith(".dylib"):
                macho_targets.append(os.path.join(fw_dir, fn))

    if len(macho_targets) < 2:
        failures.append(f"Zero-count guard: expected >=2 Mach-O binaries, got {len(macho_targets)}")

    arch_map = {}
    otool_deps = {}
    leaks = []
    total_dep_edges = 0
    for t in macho_targets:
        rel = os.path.relpath(t, app_path)
        lipo = subprocess.run(["lipo", "-archs", t], capture_output=True, text=True)
        archs = lipo.stdout.strip().split() if lipo.returncode == 0 else []
        arch_map[rel] = archs
        if "arm64" not in archs:
            failures.append(f"Mach-O missing arm64 slice: {rel} (archs={archs})")
        deps = otool_linked_libs(t)
        otool_deps[rel] = deps
        total_dep_edges += len(deps)
        for dep in deps:
            if any(dep.startswith(pfx) for pfx in LEAK_PATH_PREFIXES):
                leaks.append({"binary": rel, "dependency": dep})

    if leaks:
        failures.append(f"External dylib path leaks detected: {leaks}")

    is_legacy_bundle = (
        not os.path.isfile(os.path.join(fw_dir, "libunitymac.dylib"))
        and os.path.isfile(os.path.join(fw_dir, "libaokana.dylib"))
    )
    native_dylib_name = "libaokana.dylib" if is_legacy_bundle else "libunitymac.dylib"
    runtime_dll_name = (
        "AokanaMac.dll"
        if (is_legacy_bundle and os.path.isfile(os.path.join(managed_dir, "AokanaMac.dll")))
        else "UnityPortRuntime.dll"
    )
    has_steam_dylib = os.path.isfile(os.path.join(fw_dir, "libsteam_api.dylib"))

    bundle_artifacts = {
        exec_name: exec_path,
        native_dylib_name: os.path.join(fw_dir, native_dylib_name),
        runtime_dll_name: os.path.join(managed_dir, runtime_dll_name),
        "data.unity3d": os.path.join(data_dir, "data.unity3d"),
    }
    if has_steam_dylib:
        bundle_artifacts["libsteam_api.dylib"] = os.path.join(fw_dir, "libsteam_api.dylib")
    if font_rel:
        bundle_artifacts[font_rel] = os.path.join(data_dir, font_rel)

    artifact_meta = {}
    for k, p in bundle_artifacts.items():
        if not os.path.isfile(p):
            failures.append(f"Missing bundle artifact: {p}")
            continue
        st = os.stat(p)
        artifact_meta[k] = {
            "path": p,
            "size": st.st_size,
            "mtime_ns": st.st_mtime_ns,
            "mtime": fmt_mtime(st.st_mtime_ns),
            "sha256": sha256_file(p),
        }

    freshness_rules = []
    if is_legacy_bundle and os.path.isdir(os.path.join(project_dir, "native")):
        freshness_rules = [
            (exec_name, [os.path.join(project_dir, "native", "launcher.m"), os.path.join(project_dir, "native", "build_native.sh")]),
            (native_dylib_name, [os.path.join(project_dir, "native", "aokana_native.m"), os.path.join(project_dir, "native", "build_native.sh")]),
            (runtime_dll_name, [os.path.join(project_dir, "native", "AokanaMac.cs"), os.path.join(project_dir, "native", "build_native.sh")]),
        ]
    else:
        dylib_srcs = [
            os.path.join(shared_root, "core", "unity_mac_core.h"),
            os.path.join(shared_root, "core", "unity_mac_core.m"),
            os.path.join(shared_root, "build_native.sh"),
        ]
        dll_srcs = [
            os.path.join(shared_root, "core", "UnityMacCore.cs"),
            os.path.join(shared_root, "build_native.sh"),
        ]
        if port_profile == "aokana_sprite":
            dylib_srcs.extend([
                os.path.join(shared_root, "profiles", "aokana_sprite", "aokana_sprite_native.m"),
                os.path.join(shared_root, "profiles", "aokana_sprite", "build_deps.sh"),
            ])
            deps_lib = os.path.join(cfg["deps_dir"], "lib")
            if os.path.isdir(deps_lib):
                for a in ("libogg.a", "libopus.a", "libopusfile.a", "libsharpyuv.a", "libwebp.a"):
                    ap = os.path.join(deps_lib, a)
                    if os.path.isfile(ap):
                        dylib_srcs.append(ap)
            dll_srcs.append(os.path.join(shared_root, "profiles", "aokana_sprite", "AokanaSpriteProfile.cs"))

        exec_srcs = [
            os.path.join(shared_root, "core", "launcher.m"),
            os.path.join(shared_root, "build_native.sh"),
            os.path.join(shared_root, "build_app.sh"),
        ]
        if os.path.isfile(cfg["port_env"]) and os.path.dirname(cfg["port_env"]) == project_dir:
            exec_srcs.append(cfg["port_env"])

        data_u3d_srcs = [
            os.path.join(shared_root, "tools", "patch_data.py"),
            os.path.join(shared_root, "tools", "transplant_shaders.py"),
            os.path.join(shared_root, "tools", "gen_custom_shaders.py"),
        ]
        if cfg.get("use_player_data_dir") and os.path.isfile(cfg.get("source_data_unity3d", "")):
            data_u3d_srcs.append(cfg["source_data_unity3d"])

        freshness_rules = [
            (exec_name, exec_srcs),
            (native_dylib_name, dylib_srcs),
            (runtime_dll_name, dll_srcs),
            ("data.unity3d", data_u3d_srcs),
        ]
        if has_steam_dylib:
            freshness_rules.append(
                ("libsteam_api.dylib", [os.path.join(shared_root, "core", "gen_steam_stub.py"), os.path.join(shared_root, "build_native.sh")])
            )
        if font_rel:
            freshness_rules.append(
                (font_rel, [os.path.join(shared_root, "tools", "patch_font.py"), os.path.join(shared_root, "tools", "transplant_shaders.py")])
            )

    stale_items = []
    source_meta = {}
    for target_key, src_paths in freshness_rules:
        t_ns = artifact_meta.get(target_key, {}).get("mtime_ns", 0)
        for sp in src_paths:
            if not os.path.isfile(sp):
                failures.append(f"Missing expected build input for freshness check: {sp}")
                continue
            st = os.stat(sp)
            source_meta[sp] = {"mtime_ns": st.st_mtime_ns, "mtime": fmt_mtime(st.st_mtime_ns), "size": st.st_size}
            if st.st_mtime_ns > t_ns:
                stale_items.append(
                    {
                        "artifact": target_key,
                        "artifact_mtime": artifact_meta.get(target_key, {}).get("mtime"),
                        "newer_source": sp,
                        "source_mtime": fmt_mtime(st.st_mtime_ns),
                    }
                )
    if stale_items:
        failures.append(f"Stale bundle artifacts older than modified sources: {stale_items}")

    native_syms = nm_defined_exports(bundle_artifacts[native_dylib_name]) if native_dylib_name in artifact_meta else set()
    steam_syms = nm_defined_exports(bundle_artifacts["libsteam_api.dylib"]) if has_steam_dylib else set()

    if is_legacy_bundle:
        required_syms = {"aokana_mac_init", "aokana_calc_frame_cap", "aokana_filter_trackpad_scroll"}
    else:
        required_syms = {"umac_init", "umac_calc_frame_cap", "umac_filter_trackpad_scroll", "umac_atomic_write_file"}
    if port_profile == "aokana_sprite":
        required_syms |= {
            "decodewebp",
            "opdec_load",
            "opdec_info",
            "opdec_read",
            "opdec_seek",
            "opdec_free",
            "InitAspect",
            "op_open_memory",
            "opus_decode_float",
            "ogg_sync_init",
            "WebPDecodeRGBAInto",
        }
    missing_syms = sorted(required_syms - native_syms)
    if missing_syms:
        failures.append(f"{native_dylib_name} missing expected native/static-lib symbols: {missing_syms}")

    build_native_parity = {}
    check_bins = [(exec_name, exec_path), (native_dylib_name, bundle_artifacts[native_dylib_name])]
    if has_steam_dylib:
        check_bins.append(("libsteam_api.dylib", bundle_artifacts["libsteam_api.dylib"]))
    for bin_name, app_bin in check_bins:
        bn = os.path.join(project_dir, "build", "native", bin_name)
        if os.path.isfile(bn) and os.path.isfile(app_bin):
            diff_syms = sorted(nm_defined_exports(bn) ^ nm_defined_exports(app_bin))
            build_native_parity[bin_name] = {"symbol_diff_count": len(diff_syms), "diff": diff_syms[:10]}
            if diff_syms:
                failures.append(f"Symbol mismatch between build/native/{bin_name} and bundled {bin_name}: {diff_syms[:10]}")
    bn_dll = os.path.join(project_dir, "build", "native", runtime_dll_name)
    if os.path.isfile(bn_dll) and runtime_dll_name in artifact_meta:
        bn_sha = sha256_file(bn_dll)
        app_sha = artifact_meta[runtime_dll_name]["sha256"]
        build_native_parity[runtime_dll_name] = {"sha256_match": bn_sha == app_sha, "build_sha256": bn_sha}
        if bn_sha != app_sha:
            failures.append(f"{runtime_dll_name} inside .app differs from build/native/{runtime_dll_name}")

    cs = subprocess.run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", app_path], capture_output=True, text=True)
    if cs.returncode != 0:
        failures.append(f"codesign strict verify failed (rc={cs.returncode}): {cs.stderr.strip()}")

    return {
        "passed": len(leaks) == 0 and len(stale_items) == 0 and len(missing_syms) == 0 and cs.returncode == 0 and is_macho64 and not is_shell,
        "macho_binaries_scanned": len(macho_targets),
        "total_otool_dependency_edges": total_dep_edges,
        "external_leak_count": len(leaks),
        "external_leaks": leaks,
        "architectures": arch_map,
        "linked_dependencies": otool_deps,
        "bundle_artifacts": artifact_meta,
        "source_inputs_checked": len(source_meta),
        "stale_artifact_count": len(stale_items),
        "stale_artifacts": stale_items,
        "build_native_parity": build_native_parity,
        "verified_static_and_port_symbols": sorted(required_syms - set(missing_syms)),
        "native_dylib_name": native_dylib_name,
        "native_dylib_exported_symbols_count": len(native_syms) // 2,
        "libsteam_api_exported_symbols_count": len(steam_syms) // 2,
        "codesign_strict_rc": cs.returncode,
        "source_data_unity3d": cfg.get("source_data_unity3d"),
    }


def _is_bundled_player_file(name: str) -> bool:
    if name in ("data.unity3d", "boot.config", "app.info", "ScriptingAssemblies.json", "RuntimeInitializeOnLoads.json"):
        return True
    return any(name.startswith(p) for p in ("globalgamemanagers", "sharedassets", "resources.assets", "level"))


def audit_gate3a_mount_and_assets(cfg: dict, inject_fault: str | None, failures: list[str]) -> dict:
    app_path = cfg["app_path"]
    game_dir = cfg["game_dir"]
    data_subdir = cfg["data_subdir"]
    font_rel = cfg["font_rel"]
    mount_extra = set(cfg["mount_extra"])
    support_dir = cfg["support_dir"]

    gd = os.path.join(game_dir, data_subdir)
    app_data = os.path.join(app_path, "Contents", "Resources", "Data")
    bundled_font = os.path.join(app_data, font_rel) if font_rel else None

    if not os.path.isdir(gd):
        failures.append(f"Missing game data directory: {gd}")
        return {"passed": False}

    launcher_candidates = [
        os.path.join(cfg["shared_root"], "core", "launcher.m"),
        os.path.join(cfg["project_dir"], "native", "launcher.m"),
    ]
    launcher_path = next((p for p in launcher_candidates if os.path.isfile(p)), "")
    if not launcher_path:
        failures.append("Missing launcher.m source file for BuildMount verification")
    else:
        launcher_src = open(launcher_path, encoding="utf-8").read()
        has_dat_rule = 'isEqualToString:@"dat"' in launcher_src
        has_font_rule = ("kFontBundleRel" in launcher_src) or ('@"Data/font"' in launcher_src)
        if not (has_dat_rule and has_font_rule):
            failures.append(f"launcher.m BuildMount missing expected rules (dat={has_dat_rule}, font={has_font_rule})")

    all_files = []
    unreadable_files = []
    for root, _, files in os.walk(gd):
        for fn in sorted(files):
            full = os.path.join(root, fn)
            rel = os.path.relpath(full, gd).replace(os.sep, "/")
            all_files.append(rel)
            if not os.access(full, os.R_OK):
                unreadable_files.append(rel)

    if len(all_files) == 0:
        failures.append(f"Zero-count guard: scanned 0 files in {data_subdir}")
    if unreadable_files:
        failures.append(f"Unreadable files in {data_subdir}: {unreadable_files}")

    mount_exts = {".dat", ".bundle", ".ab", ".assetbundle", ".pak", ".arc", ".pck"}
    expected_mount = {}
    for name in sorted(os.listdir(gd)):
        if name.startswith("."):
            continue
        full = os.path.join(gd, name)
        if os.path.isdir(full):
            if name == "StreamingAssets":
                expected_mount[name] = full
            continue
        if not os.path.isfile(full) or _is_bundled_player_file(name):
            continue
        _, ext = os.path.splitext(name.lower())
        if (font_rel and name == font_rel) or (name in mount_extra) or (ext in mount_exts):
            if font_rel and name == font_rel and bundled_font:
                expected_mount[name] = full if inject_fault == "broken_mount_font" else bundled_font
            else:
                expected_mount[name] = full

    if inject_fault == "broken_mount_font" and not font_rel:
        if expected_mount:
            first_mount_key = sorted(expected_mount.keys())[0]
            expected_mount[first_mount_key] = os.path.join(gd, "__mutated_broken_mount_target__")
        else:
            failures.append("BuildMount simulated broken_mount_font mutation fault triggered")

    if len(expected_mount) == 0:
        failures.append("Zero-count guard: BuildMount matched 0 entries")

    broken_mount_targets = []
    for mname, mtarget in sorted(expected_mount.items()):
        if not os.path.exists(mtarget) or not os.access(mtarget, os.R_OK):
            broken_mount_targets.append({"entry": mname, "target": mtarget})
    if broken_mount_targets:
        failures.append(f"BuildMount target(s) missing or unreadable: {broken_mount_targets}")

    if font_rel and bundled_font:
        if expected_mount.get(font_rel) != bundled_font:
            failures.append(
                f"BuildMount '{font_rel}' target does not point to bundled Metal-patched font: "
                f"got {expected_mount.get(font_rel)}, expected {bundled_font}"
            )
        if not os.path.isfile(bundled_font):
            failures.append(f"Bundled Metal font file missing: {bundled_font}")
        else:
            win_font = os.path.join(gd, font_rel)
            if os.path.isfile(win_font) and sha256_file(bundled_font) == sha256_file(win_font):
                failures.append("Bundled font is identical to unpatched Windows font (Metal TMP patch missing)")

    use_player_data_dir = bool(cfg.get("use_player_data_dir"))
    has_bundled_data_u3d = os.path.isfile(os.path.join(app_data, "data.unity3d"))

    classified = {
        "mounted_runtime": [],
        "bundled_player_data": [],
        "superseded_by_player_data_dir": [],
        "bundled_managed_dll": [],
        "replaced_native_plugin": [],
        "replaced_default_resources": [],
        "excluded_metadata_or_backup": [],
        "unaccounted": [],
    }
    for rel in all_files:
        if "/" not in rel:
            if rel.startswith("."):
                classified["excluded_metadata_or_backup"].append(rel)
            elif rel in expected_mount:
                classified["mounted_runtime"].append(rel)
            elif _is_bundled_player_file(rel):
                if os.path.isfile(os.path.join(app_data, rel)):
                    classified["bundled_player_data"].append(rel)
                elif use_player_data_dir and has_bundled_data_u3d:
                    classified["superseded_by_player_data_dir"].append(rel)
                else:
                    classified["unaccounted"].append(rel)
            elif use_player_data_dir and has_bundled_data_u3d and rel.endswith((".assets", ".resS", ".resource")):
                classified["superseded_by_player_data_dir"].append(rel)
            else:
                classified["unaccounted"].append(rel)
        elif rel.startswith("StreamingAssets/") and "StreamingAssets" in expected_mount:
            classified["mounted_runtime"].append(rel)
        elif rel.startswith("Managed/") and rel.endswith(".dll"):
            dll_name = os.path.basename(rel)
            if os.path.isfile(os.path.join(app_data, "Managed", dll_name)):
                classified["bundled_managed_dll"].append(rel)
            else:
                classified["unaccounted"].append(rel)
        elif rel.startswith("Managed/") and rel.lower().endswith((".pdb", ".mdb", ".xml", ".config")):
            classified["excluded_metadata_or_backup"].append(rel)
        elif rel.startswith("Plugins/"):
            classified["replaced_native_plugin"].append(rel)
        elif rel in ("Resources/unity default resources", "Resources/unity_builtin_extra"):
            base_res = os.path.basename(rel)
            if os.path.isfile(os.path.join(app_path, "Contents", "Resources", base_res)) or os.path.isfile(os.path.join(app_data, rel)):
                classified["replaced_default_resources"].append(rel)
            else:
                classified["unaccounted"].append(rel)
        elif rel.startswith("原版备份/") or os.path.basename(rel).startswith("."):
            classified["excluded_metadata_or_backup"].append(rel)
        else:
            classified["unaccounted"].append(rel)

    if classified["unaccounted"]:
        failures.append(f"Unaccounted files in {data_subdir} not covered by BuildMount or .app bundle: {classified['unaccounted']}")

    win_mscorlib = os.path.join(gd, "Managed", "mscorlib.dll")
    mac_mscorlib = os.path.join(app_data, "Managed", "mscorlib.dll")
    mscorlib_swapped = os.path.isfile(mac_mscorlib) and (
        not os.path.isfile(win_mscorlib) or sha256_file(win_mscorlib) != sha256_file(mac_mscorlib)
    )
    if not mscorlib_swapped:
        failures.append("Contents/Resources/Data/Managed/mscorlib.dll matches Windows unityjit-win32 copy!")

    installed_default_app = os.path.expanduser(f"~/Applications/{cfg['app_name']}.app")
    default_live_support = os.path.expanduser(f"~/Library/Application Support/{cfg['support_sub']}")
    is_staged_app_vs_live_support = (
        os.path.realpath(app_path) != os.path.realpath(installed_default_app)
        and os.path.realpath(support_dir) == os.path.realpath(default_live_support)
    )

    live_mount_dir = os.path.join(support_dir, "Mount")
    live_mount_check = {
        "present": os.path.isdir(live_mount_dir),
        "belongs_to_installed_app": is_staged_app_vs_live_support,
        "mismatches": [],
        "verified_links": 0,
    }
    if live_mount_check["present"]:
        actual_names = sorted(n for n in os.listdir(live_mount_dir) if not n.startswith("."))
        for name, exp_target in sorted(expected_mount.items()):
            lp = os.path.join(live_mount_dir, name)
            if not os.path.islink(lp):
                live_mount_check["mismatches"].append(f"{name}: missing or not symlink")
            else:
                got = os.readlink(lp)
                if inject_fault == "broken_mount_font" and font_rel and name == font_rel:
                    got = exp_target
                acceptable = {os.path.abspath(bundled_font if (font_rel and name == font_rel and bundled_font) else exp_target)}
                if is_staged_app_vs_live_support and font_rel and name == font_rel and inject_fault != "broken_mount_font":
                    installed_font = os.path.join(installed_default_app, "Contents", "Resources", "Data", font_rel)
                    acceptable.add(os.path.abspath(installed_font))
                if os.path.abspath(got) not in acceptable:
                    live_mount_check["mismatches"].append(f"{name}: got {got}")
                else:
                    live_mount_check["verified_links"] += 1
        extra = sorted(set(actual_names) - set(expected_mount.keys()))
        if extra:
            live_mount_check["mismatches"].append(f"unexpected entries in Mount/: {extra}")
        if live_mount_check["mismatches"]:
            failures.append(f"Live Support/Mount symlink mismatches: {live_mount_check['mismatches']}")

    font_ok = (not font_rel) or (expected_mount.get(font_rel) == bundled_font)
    return {
        "passed": (
            len(classified["unaccounted"]) == 0
            and font_ok
            and not unreadable_files
            and not broken_mount_targets
            and not live_mount_check["mismatches"]
        ),
        "game_data_files_total": len(all_files),
        "unreadable_game_data_files": unreadable_files,
        "broken_mount_targets": broken_mount_targets,
        "mounted_entries_count": len(expected_mount),
        "mounted_font_target": expected_mount.get(font_rel) if font_rel else None,
        "mounted_entries": expected_mount,
        "classification_counts": {k: len(v) for k, v in classified.items()},
        "unaccounted_files": classified["unaccounted"],
        "mscorlib_macos_bcl_verified": mscorlib_swapped,
        "live_mount_verification": live_mount_check,
    }


def _count_metal_shader_programs(tt: dict) -> tuple[int, int, int]:
    plats = tt.get("platforms", [])
    if METAL_SHADER_PLATFORM not in plats:
        return 0, 0, 0
    idx = plats.index(METAL_SHADER_PLATFORM)
    blob = bytes(tt.get("compressedBlob", b""))
    offs = tt["offsets"][idx]
    clens = tt["compressedLengths"][idx]
    dlens = tt["decompressedLengths"][idx]
    segs = [CompressionHelper.decompress_lz4(blob[o : o + c], d) for o, c, d in zip(offs, clens, dlens)]
    if not segs or len(segs[0]) < 4:
        return 0, 0, 0
    table = segs[0]
    n_entries = struct.unpack_from("<i", table, 0)[0]
    entries = []
    for i in range(n_entries):
        off, ln, seg_idx = struct.unpack_from("<iii", table, 4 + 12 * i)
        entries.append(segs[seg_idx][off : off + ln])

    n_sp = 0
    nonempty_code = 0
    for sub in tt["m_ParsedForm"]["m_SubShaders"]:
        for ps in sub["m_Passes"]:
            for sk in ("progVertex", "progFragment", "progGeometry", "progHull", "progDomain", "progRayTracing"):
                prog = ps.get(sk)
                if not prog:
                    continue
                for tier in prog.get("m_PlayerSubPrograms", []):
                    for sp in tier:
                        if sp.get("m_GpuProgramType") not in METAL_GPU_PROGRAM_TYPES:
                            continue
                        n_sp += 1
                        bidx = sp.get("m_BlobIndex", -1)
                        if not (0 <= bidx < len(entries)):
                            continue
                        entry = entries[bidx]
                        if len(entry) < 28:
                            continue
                        _, ptype = struct.unpack_from("<ii", entry, 0)
                        if ptype not in METAL_GPU_PROGRAM_TYPES:
                            continue
                        pos = 24
                        nkw = struct.unpack_from("<i", entry, pos)[0]
                        pos += 4
                        if nkw < 0 or nkw > 4096:
                            continue
                        ok_kw = True
                        for _ in range(nkw):
                            if pos + 4 > len(entry):
                                ok_kw = False
                                break
                            kln = struct.unpack_from("<i", entry, pos)[0]
                            if kln < 0 or pos + 4 + ((kln + 3) & ~3) > len(entry):
                                ok_kw = False
                                break
                            pos += 4 + ((kln + 3) & ~3)
                        if not ok_kw or pos + 4 > len(entry):
                            continue
                        cln = struct.unpack_from("<i", entry, pos)[0]
                        pos += 4
                        if cln >= 8 and pos + cln <= len(entry):
                            code = entry[pos : pos + cln]
                            magic = struct.unpack_from("<I", code, 0)[0]
                            if magic == 0xF00DCAFE or b"metal" in code:
                                nonempty_code += 1
    return n_entries, nonempty_code, n_sp


def audit_gate3b_unity_metal_and_shaders(
    cfg: dict,
    inject_fault: str | None,
    failures: list[str],
    warnings: list[dict],
) -> dict:
    app_path = cfg["app_path"]
    font_rel = cfg["font_rel"]

    data_u3d = os.path.join(app_path, "Contents", "Resources", "Data", "data.unity3d")
    default_res = os.path.join(app_path, "Contents", "Resources", "unity default resources")
    containers = [("data.unity3d", data_u3d)]
    if font_rel:
        containers.append((font_rel, os.path.join(app_path, "Contents", "Resources", "Data", font_rel)))
    containers.append(("unity default resources", default_res))

    gfx_apis = None
    bs_count = 0
    shader_rows = []
    material_shader_refs = set()
    materials_count = {}
    mutated_one_shader = False

    for label, fpath in containers:
        if not os.path.isfile(fpath):
            failures.append(f"Missing Unity asset container: {fpath}")
            continue
        env = UnityPy.load(fpath)
        mat_n = 0
        for obj in env.objects:
            if obj.type.name == "BuildSettings":
                tt = obj.read_typetree()
                bs_count += 1
                gfx_apis = list(tt.get("m_GraphicsAPIs", []))
            elif obj.type.name == "Material":
                mat_n += 1
                tt = obj.read_typetree()
                sh_ptr = tt.get("m_Shader") or {}
                if sh_ptr.get("m_PathID"):
                    material_shader_refs.add((label, sh_ptr.get("m_FileID", 0), sh_ptr["m_PathID"]))
            elif obj.type.name == "Shader":
                tt = obj.read_typetree()
                name = tt["m_ParsedForm"]["m_Name"]
                plats = list(tt.get("platforms", []))
                n_entries, nonempty_code, n_sp = _count_metal_shader_programs(tt)
                if (
                    inject_fault == "missing_metal_shader"
                    and not mutated_one_shader
                    and not name.startswith("Hidden/VR/")
                    and name != "Hidden/VideoDecodeOSX"
                ):
                    mutated_one_shader = True
                    plats = [4, 18]
                    n_entries, nonempty_code, n_sp = 0, 0, 0
                shader_rows.append(
                    {
                        "bundle": label,
                        "container": obj.assets_file.name,
                        "path_id": obj.path_id,
                        "name": name,
                        "platforms": plats,
                        "metal_blob_entries": n_entries,
                        "metal_nonempty_entries": nonempty_code,
                        "metal_subprograms": n_sp,
                    }
                )
        materials_count[label] = mat_n

    if inject_fault == "bad_gfxapi":
        gfx_apis = [2, 21]

    if bs_count != 1:
        failures.append(f"Expected exactly 1 BuildSettings in data.unity3d, found {bs_count}")
    if gfx_apis != [GFX_DEVICE_METAL]:
        failures.append(f"BuildSettings.m_GraphicsAPIs must be [16] (Metal only), got {gfx_apis}")

    if len(shader_rows) == 0:
        failures.append("Zero-count guard: scanned 0 Shader objects across Unity bundles")

    missing_metal_platform = []
    win_leftover_shaders = []
    empty_metal_active_shaders = []
    engine_vr_stubs = []

    for r in shader_rows:
        plats = r["platforms"]
        if METAL_SHADER_PLATFORM not in plats:
            missing_metal_platform.append(r)
        if any(wp in plats for wp in WIN_SHADER_PLATFORMS):
            win_leftover_shaders.append(r)
        if r["metal_blob_entries"] <= 0 or r["metal_nonempty_entries"] <= 0 or r["metal_subprograms"] <= 0:
            is_unused_nonmetal_builtin = (
                (r["name"].startswith("Hidden/VR/") or r["name"] == "Hidden/VideoDecodeOSX")
                and METAL_SHADER_PLATFORM in plats
                and not any(pid == r["path_id"] for _, _, pid in material_shader_refs)
            )
            if is_unused_nonmetal_builtin:
                engine_vr_stubs.append(r)
            else:
                empty_metal_active_shaders.append(r)

    if missing_metal_platform:
        failures.append(
            f"{len(missing_metal_platform)} shader(s) missing Metal platform 14: "
            f"{[r['name'] for r in missing_metal_platform]}"
        )
    if win_leftover_shaders:
        failures.append(
            f"{len(win_leftover_shaders)} shader(s) still carry Windows D3D11/Vulkan platforms: "
            f"{[(r['name'], r['platforms']) for r in win_leftover_shaders]}"
        )
    if empty_metal_active_shaders:
        failures.append(
            f"{len(empty_metal_active_shaders)} active shader(s) have 0 compiled Metal subprograms: "
            f"{[r['name'] for r in empty_metal_active_shaders]}"
        )

    if engine_vr_stubs:
        warnings.append(
            {
                "code": "UNITY_BUILTIN_VR_GEOMETRY_STUB",
                "severity": "info",
                "detail": (
                    f"{len(engine_vr_stubs)} unused Unity built-in VR geometry shader(s) "
                    f"({[r['name'] for r in engine_vr_stubs]}) have platforms=[14] with 0 Metal subprograms "
                    "(Unity 2021 Metal does not compile VR geometry shaders; 0 Material references in game)."
                ),
            }
        )

    by_bundle = {}
    for label, _ in containers:
        sub = [r for r in shader_rows if r["bundle"] == label]
        by_bundle[label] = {
            "total_shaders": len(sub),
            "with_nonempty_metal_subprograms": sum(1 for r in sub if r["metal_subprograms"] > 0),
            "total_metal_subprograms": sum(r["metal_subprograms"] for r in sub),
        }

    src_data_u3d = cfg.get("source_data_unity3d") or os.path.join(cfg["game_dir"], cfg["data_subdir"], "data.unity3d")
    src_shader_names = set()
    missing_source_shaders = []
    if os.path.isfile(src_data_u3d):
        src_env = UnityPy.load(src_data_u3d)
        for obj in src_env.objects:
            if obj.type.name == "Shader":
                tt = obj.read_typetree()
                sname = (tt.get("m_ParsedForm") or {}).get("m_Name")
                if sname:
                    src_shader_names.add(sname)
        bundled_data_shader_names = {r["name"] for r in shader_rows if r["bundle"] == "data.unity3d"}
        missing_source_shaders = sorted(src_shader_names - bundled_data_shader_names)
        if missing_source_shaders:
            failures.append(
                f"Bundled data.unity3d missing {len(missing_source_shaders)} shader(s) from baseline "
                f"{src_data_u3d}: {missing_source_shaders}"
            )
    else:
        failures.append(f"Missing baseline source data.unity3d: {src_data_u3d}")

    active_total = len(shader_rows) - len(engine_vr_stubs)
    active_with_metal = sum(1 for r in shader_rows if r["metal_subprograms"] > 0)
    total_metal_subprograms = sum(r["metal_subprograms"] for r in shader_rows)

    return {
        "passed": (
            bs_count == 1
            and gfx_apis == [GFX_DEVICE_METAL]
            and not missing_metal_platform
            and not win_leftover_shaders
            and not empty_metal_active_shaders
            and not missing_source_shaders
            and os.path.isfile(src_data_u3d)
            and len(shader_rows) > 0
        ),
        "source_data_unity3d": src_data_u3d,
        "source_data_unity3d_shaders_count": len(src_shader_names),
        "missing_source_shaders": missing_source_shaders,
        "build_settings_count": bs_count,
        "m_GraphicsAPIs": gfx_apis,
        "shaders_total": len(shader_rows),
        "active_shaders_total": active_total,
        "active_shaders_with_metal": active_with_metal,
        "shaders_with_nonempty_metal": active_with_metal,
        "total_metal_subprograms": total_metal_subprograms,
        "shaders_by_bundle": by_bundle,
        "materials_by_bundle": materials_count,
        "d3d11_or_vulkan_leftover_count": len(win_leftover_shaders),
        "missing_metal_platform_count": len(missing_metal_platform),
        "empty_active_metal_shader_count": len(empty_metal_active_shaders),
        "engine_vr_geometry_shader_stubs": engine_vr_stubs,
    }


def _is_engine_or_bcl_dll(fn: str) -> bool:
    if fn in ("mscorlib.dll", "netstandard.dll"):
        return True
    return fn.startswith(("UnityEngine.", "Unity.", "System.", "Mono.")) or fn == "UnityEngine.dll" or fn == "System.dll"


def audit_gate3c_pinvoke_and_symbols(
    cfg: dict,
    inject_fault: str | None,
    failures: list[str],
    warnings: list[dict],
) -> dict:
    app_path = cfg["app_path"]
    game_dir = cfg["game_dir"]
    data_subdir = cfg["data_subdir"]

    managed_dir = os.path.join(app_path, "Contents", "Resources", "Data", "Managed")
    fw_dir = os.path.join(app_path, "Contents", "Frameworks")
    mono_cfg_path = os.path.join(app_path, "Contents", "MonoBleedingEdge", "etc", "mono", "config")
    plugins_root = os.path.join(game_dir, data_subdir, "Plugins")

    mono_cfg = parse_mono_config(mono_cfg_path)
    win_shipped_dlls = set()
    if os.path.isdir(plugins_root):
        for dp, _, fns in os.walk(plugins_root):
            _ = dp
            for fn in fns:
                if fn.lower().endswith(".dll"):
                    win_shipped_dlls.add(fn[:-4].lower())
                    win_shipped_dlls.add(fn.lower())

    dylib_exports: dict[str, set[str]] = {}
    if os.path.isdir(fw_dir):
        for fn in sorted(os.listdir(fw_dir)):
            if not fn.endswith(".dylib"):
                continue
            full_dylib = os.path.join(fw_dir, fn)
            exps = nm_defined_exports(full_dylib)
            dylib_exports[f"@executable_path/../Frameworks/{fn}"] = exps
            dylib_exports[f"@rpath/{fn}"] = exps
            dylib_exports[fn] = exps
    mono_lib = os.path.join(fw_dir, "libmonobdwgc-2.0.dylib")
    if os.path.isfile(mono_lib):
        dylib_exports["__Internal"] = nm_defined_exports(mono_lib)

    scanned_assemblies = {}
    game_typerefs = set()
    all_decls = []
    if os.path.isdir(managed_dir):
        for fn in sorted(os.listdir(managed_dir)):
            if not fn.lower().endswith(".dll") or _is_engine_or_bcl_dll(fn):
                continue
            parsed = parse_cli_assembly(os.path.join(managed_dir, fn))
            scanned_assemblies[fn] = len(parsed["pinvokes"])
            if fn in ("Assembly-CSharp.dll", "UnityPortRuntime.dll", "AokanaMac.dll"):
                game_typerefs |= set(parsed["typerefs"])
            for item in parsed["pinvokes"]:
                all_decls.append({"assembly": fn, **item})

    if inject_fault == "missing_pinvoke":
        all_decls.append(
            {
                "assembly": "UnityPortRuntime.dll",
                "module": "unitymac",
                "entrypoint": "__mutated_missing_export_qa__",
                "managed_method": "UnityMacBootstrap::__mutated_missing_export_qa__",
                "flags": 0,
            }
        )

    if len(all_decls) == 0:
        failures.append("Zero-count guard: scanned 0 P/Invoke declarations")

    win32_sys_dlls = {
        "user32.dll", "user32", "kernel32.dll", "kernel32", "comdlg32.dll", "comdlg32",
        "gdiplus", "gdiplus.dll", "gdi32", "gdi32.dll",
    }

    resolved = []
    unresolved_active = []
    unshipped_dead = []

    for d in all_decls:
        mod = d["module"]
        ep = d["entrypoint"]
        target_lib, target_sym = resolve_pinvoke_route(mono_cfg, mod, ep)
        exports = dylib_exports.get(target_lib or "")
        if target_lib and exports is not None and target_sym in exports:
            resolved.append({**d, "target_lib": target_lib, "target_sym": target_sym})
            continue

        mod_low = mod.lower()
        is_primary_asm = d["assembly"] in ("Assembly-CSharp.dll", "UnityPortRuntime.dll", "AokanaMac.dll")
        is_shipped_or_win32 = (mod_low in win_shipped_dlls) or (mod_low in win32_sys_dlls)
        is_dead_encrypted_ticket = (
            d["assembly"] in ("Assembly-CSharp-firstpass.dll", "com.rlabrecque.steamworks.net.dll")
            and mod_low in ("sdkencryptedappticket", "sdkencryptedappticket64")
            and not is_shipped_or_win32
            and "Steamworks.SteamEncryptedAppTicket" not in game_typerefs
        )
        if is_dead_encrypted_ticket and not is_primary_asm:
            unshipped_dead.append({**d, "target_lib": target_lib, "target_sym": target_sym})
        else:
            unresolved_active.append({**d, "target_lib": target_lib, "target_sym": target_sym})

    if unresolved_active:
        failures.append(
            f"{len(unresolved_active)} unresolved active P/Invoke symbol(s): "
            f"{[(u['assembly'], u['module'], u['entrypoint'], u['target_lib']) for u in unresolved_active[:10]]}"
        )

    if unshipped_dead:
        warnings.append(
            {
                "code": "UNSHIPPED_OPTIONAL_STEAM_TICKET_PINVOKE",
                "severity": "P2",
                "detail": (
                    f"{len(unshipped_dead)} P/Invokes to 'sdkencryptedappticket' are unshipped and unreferenced."
                ),
            }
        )

    required_gdip_syms = {
        "GdiplusStartup",
        "GdiplusShutdown",
        "GdipCreateBitmapFromScan0",
        "GdipDisposeImage",
        "GdipGetImageGraphicsContext",
        "GdipDeleteGraphics",
        "GdipSetInterpolationMode",
        "GdipSetPixelOffsetMode",
        "GdipSetSmoothingMode",
        "GdipDrawImageRectI",
        "GdipGetImageEncodersSize",
        "GdipGetImageEncoders",
        "GdipSaveImageToDelegate_linux",
    }
    port_dylib_exports = (
        dylib_exports.get("libunitymac.dylib")
        or dylib_exports.get("libaokana.dylib")
        or set()
    )
    missing_gdip = sorted(required_gdip_syms - port_dylib_exports)
    if missing_gdip:
        failures.append(f"Port dylib missing required System.Drawing GDI+ shim exports: {missing_gdip}")

    return {
        "passed": len(unresolved_active) == 0 and len(missing_gdip) == 0 and len(all_decls) > 0,
        "pinvokes_scanned_total": len(all_decls),
        "by_assembly": scanned_assemblies,
        "resolved_count": len(resolved),
        "unresolved_active_count": len(unresolved_active),
        "unresolved_active": unresolved_active,
        "unshipped_dead_pinvokes_count": len(unshipped_dead),
        "unshipped_dead_pinvokes": unshipped_dead,
        "Assembly_CSharp_resolved_table": [r for r in resolved if r["assembly"] == "Assembly-CSharp.dll"],
        "UnityPortRuntime_resolved_table": [
            r for r in resolved if r["assembly"] in ("UnityPortRuntime.dll", "AokanaMac.dll")
        ],
        "gdiplus_shim_required_verified": len(required_gdip_syms) - len(missing_gdip),
    }


def audit_bundle_hygiene_and_immutability(cfg: dict, failures: list[str]) -> dict:
    app_path = cfg["app_path"]
    app_name = cfg["app_name"]
    exec_name = cfg["exec_name"]
    bundle_id = cfg["bundle_id"]
    game_dir = cfg["game_dir"]
    project_dir = cfg["project_dir"]
    support_dir = cfg["support_dir"]

    plist_path = os.path.join(app_path, "Contents", "Info.plist")
    strings_path = os.path.join(app_path, "Contents", "Resources", "zh-Hans.lproj", "InfoPlist.strings")

    plist_data = {}
    if not os.path.isfile(plist_path):
        failures.append(f"Missing Info.plist: {plist_path}")
    else:
        with open(plist_path, "rb") as f:
            plist_data = plistlib.load(f)
        expected_plist = {
            "CFBundleExecutable": exec_name,
            "CFBundleIdentifier": bundle_id,
            "CFBundleDevelopmentRegion": "zh_CN",
            "CFBundleDisplayName": app_name,
            "CFBundleName": app_name,
            "NSHighResolutionCapable": True,
        }
        for k, exp in expected_plist.items():
            if plist_data.get(k) != exp:
                failures.append(f"Info.plist[{k}] expected {exp!r}, got {plist_data.get(k)!r}")

    strings_ok = False
    if not os.path.isfile(strings_path):
        failures.append(f"Missing zh-Hans InfoPlist.strings: {strings_path}")
    else:
        strings_content = open(strings_path, encoding="utf-8").read()
        esc_name = re.escape(app_name.replace("\\", "\\\\").replace('"', '\\"'))
        has_name = bool(re.search(rf'CFBundleName\s*=\s*"{esc_name}"\s*;', strings_content))
        has_disp = bool(re.search(rf'CFBundleDisplayName\s*=\s*"{esc_name}"\s*;', strings_content))
        strings_ok = has_name and has_disp
        if not strings_ok:
            failures.append("zh-Hans.lproj/InfoPlist.strings missing matching CFBundleName or CFBundleDisplayName")

    app_real = os.path.realpath(app_path)
    bundle_entries = 0
    symlinks_in_bundle = []
    escaped_symlinks = []
    quarantine_paths = []
    bundled_archives = []

    _libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    _libc.listxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int]
    _libc.listxattr.restype = ctypes.c_ssize_t
    XATTR_NOFOLLOW = 0x0001

    def list_xattrs_macos(p: str) -> list[str]:
        bpath = os.fsencode(p)
        sz = _libc.listxattr(bpath, None, 0, XATTR_NOFOLLOW)
        if sz <= 0:
            return []
        buf = ctypes.create_string_buffer(sz)
        got = _libc.listxattr(bpath, buf, sz, XATTR_NOFOLLOW)
        if got <= 0:
            return []
        return [x.decode("utf-8", "replace") for x in buf.raw[:got].split(b"\x00") if x]

    def check_xattr(p: str) -> None:
        xattrs = list_xattrs_macos(p)
        if "com.apple.quarantine" in xattrs:
            quarantine_paths.append(os.path.relpath(p, app_path))

    check_xattr(app_path)
    for root, dirs, files in os.walk(app_path, followlinks=False):
        for n in dirs + files:
            bundle_entries += 1
            p = os.path.join(root, n)
            rel = os.path.relpath(p, app_path)
            check_xattr(p)
            if os.path.islink(p):
                target_raw = os.readlink(p)
                target_real = os.path.realpath(p)
                symlinks_in_bundle.append({"path": rel, "target": target_raw})
                if not (target_real == app_real or target_real.startswith(app_real + os.sep)):
                    escaped_symlinks.append({"path": rel, "target": target_raw, "resolved": target_real})
            elif os.path.isfile(p) and n.lower().endswith(ARCHIVE_EXTENSIONS):
                bundled_archives.append({"path": rel, "size": os.path.getsize(p)})

    if bundle_entries == 0:
        failures.append("Zero-count guard: scanned 0 entries inside .app bundle")
    if escaped_symlinks:
        failures.append(f"Symlinks escaping .app bundle: {escaped_symlinks}")
    if quarantine_paths:
        failures.append(f"com.apple.quarantine xattr present on {len(quarantine_paths)} item(s): {quarantine_paths[:10]}")

    baseline_path = os.path.join(project_dir, "state", "baseline_hashes.json")
    immutability = {"baseline_loaded": False, "game_diffs": [], "support_diffs": [], "game_entries": 0, "support_entries": 0}
    if os.path.isfile(baseline_path):
        base = json.load(open(baseline_path, encoding="utf-8"))
        immutability["baseline_loaded"] = True

        def compare_tree(root_dir: str, expected_tree: dict) -> list[str]:
            diffs = []
            actual = {}
            for dp, dns, fns in os.walk(root_dir, followlinks=False):
                for dname in list(dns):
                    full_d = os.path.join(dp, dname)
                    if os.path.islink(full_d):
                        rel_d = os.path.relpath(full_d, root_dir).replace(os.sep, "/")
                        actual[rel_d] = {"type": "symlink", "target": os.readlink(full_d)}
                        dns.remove(dname)
                for fname in fns:
                    full_f = os.path.join(dp, fname)
                    rel_f = os.path.relpath(full_f, root_dir).replace(os.sep, "/")
                    if os.path.islink(full_f):
                        actual[rel_f] = {"type": "symlink", "target": os.readlink(full_f)}
                    else:
                        st = os.lstat(full_f)
                        actual[rel_f] = {"type": "file", "size": st.st_size, "mtime_ns": st.st_mtime_ns}
            for k in sorted(set(expected_tree.keys()) | set(actual.keys())):
                if k not in expected_tree:
                    diffs.append(f"added: {k}")
                elif k not in actual:
                    diffs.append(f"removed: {k}")
                else:
                    e, a = expected_tree[k], actual[k]
                    if e.get("type") != a.get("type"):
                        diffs.append(f"type_changed: {k}")
                    elif e.get("type") == "symlink":
                        if e.get("target") != a.get("target"):
                            diffs.append(f"symlink_target_changed: {k}")
                    else:
                        if e.get("size") != a.get("size") or e.get("mtime_ns") != a.get("mtime_ns"):
                            diffs.append(
                                f"modified: {k} (size {e.get('size')}->{a.get('size')}, mtime {e.get('mtime_ns')}->{a.get('mtime_ns')})"
                            )
            return diffs

        immutability["game_entries"] = len(base.get("game_tree", {}))
        immutability["support_entries"] = len(base.get("support_tree", {}))
        immutability["game_diffs"] = compare_tree(game_dir, base.get("game_tree", {}))
        if os.path.isdir(support_dir):
            immutability["support_diffs"] = compare_tree(support_dir, base.get("support_tree", {}))
        if immutability["game_diffs"]:
            failures.append(f"Read-only source game directory modified: {immutability['game_diffs']}")
        if immutability["support_diffs"]:
            failures.append(f"Protected player Support directory modified: {immutability['support_diffs']}")

    return {
        "passed": (
            bool(plist_data)
            and strings_ok
            and not escaped_symlinks
            and not quarantine_paths
            and not immutability["game_diffs"]
            and not immutability["support_diffs"]
        ),
        "info_plist_verified_keys": {
            k: plist_data.get(k)
            for k in (
                "CFBundleExecutable",
                "CFBundleIdentifier",
                "CFBundleDevelopmentRegion",
                "CFBundleDisplayName",
                "CFBundleName",
                "LSMinimumSystemVersion",
                "NSHighResolutionCapable",
            )
        },
        "zh_hans_infoplist_strings_ok": strings_ok,
        "bundle_entries_scanned": bundle_entries,
        "symlinks_in_bundle_count": len(symlinks_in_bundle),
        "escaped_symlinks_count": len(escaped_symlinks),
        "escaped_symlinks": escaped_symlinks,
        "quarantine_xattr_count": len(quarantine_paths),
        "bundled_archives_count": len(bundled_archives),
        "bundled_archives": bundled_archives,
        "immutability_vs_baseline": immutability,
    }


def run_full_audit(cfg: dict, inject_fault: str | None) -> dict:
    failures: list[str] = []
    warnings: list[dict] = []

    exec_path = os.path.join(cfg["app_path"], "Contents", "MacOS", cfg["exec_name"])
    build_sha256 = sha256_file(exec_path) if os.path.isfile(exec_path) else "missing"
    exec_st = os.stat(exec_path) if os.path.isfile(exec_path) else None

    s1 = audit_gate1_binaries_and_freshness(cfg, failures)
    s2 = audit_gate3a_mount_and_assets(cfg, inject_fault, failures)
    s3 = audit_gate3b_unity_metal_and_shaders(cfg, inject_fault, failures, warnings)
    s4 = audit_gate3c_pinvoke_and_symbols(cfg, inject_fault, failures, warnings)
    s5 = audit_bundle_hygiene_and_immutability(cfg, failures)

    counts = {
        "macho_binaries_scanned": s1.get("macho_binaries_scanned", 0),
        "otool_dependency_edges": s1.get("total_otool_dependency_edges", 0),
        "game_data_files_total": s2.get("game_data_files_total", 0),
        "mounted_entries_total": s2.get("mounted_entries_count", 0),
        "shaders_total": s3.get("shaders_total", 0),
        "active_shaders_total": s3.get("active_shaders_total", 0),
        "active_shaders_with_metal": s3.get("active_shaders_with_metal", 0),
        "shaders_with_nonempty_metal": s3.get("shaders_with_nonempty_metal", 0),
        "metal_subprograms_total": s3.get("total_metal_subprograms", 0),
        "materials_total": sum((s3.get("materials_by_bundle") or {}).values()),
        "pinvokes_scanned_total": s4.get("pinvokes_scanned_total", 0),
        "pinvokes_resolved_count": s4.get("resolved_count", 0),
        "pinvokes_unresolved_active_count": s4.get("unresolved_active_count", 0),
        "pinvokes_unshipped_dead_count": s4.get("unshipped_dead_pinvokes_count", 0),
        "native_dylib_exported_symbols": s1.get("native_dylib_exported_symbols_count", 0),
        "libsteam_api_exported_symbols": s1.get("libsteam_api_exported_symbols_count", 0),
        "bundle_entries_scanned": s5.get("bundle_entries_scanned", 0),
        "baseline_game_entries_verified": s5.get("immutability_vs_baseline", {}).get("game_entries", 0),
        "baseline_support_entries_verified": s5.get("immutability_vs_baseline", {}).get("support_entries", 0),
    }

    zero_guards_ok = all(
        counts[k] > 0
        for k in (
            "macho_binaries_scanned",
            "game_data_files_total",
            "mounted_entries_total",
            "shaders_total",
            "pinvokes_scanned_total",
            "bundle_entries_scanned",
        )
    )
    if not zero_guards_ok:
        failures.append(f"Zero-count guard triggered in counts: {counts}")

    return {
        "schema_version": "2.0",
        "scanned_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "port_env": cfg["port_env"],
        "port_profile": cfg["port_profile"],
        "target_app": cfg["app_path"],
        "build_sha256": build_sha256,
        "exec_mtime": fmt_mtime(exec_st.st_mtime_ns) if exec_st else None,
        "exec_mtime_ns": exec_st.st_mtime_ns if exec_st else None,
        "injected_fault": inject_fault,
        "overall_passed": len(failures) == 0 and zero_guards_ok,
        "zero_count_guards_passed": zero_guards_ok,
        "failed_checks_count": len(failures),
        "failed_checks": failures,
        "warnings_count": len(warnings),
        "warnings": warnings,
        "counts": counts,
        "sections": {
            "gate1_binaries_and_freshness": s1,
            "gate3a_mount_and_assets": s2,
            "gate3b_unity_metal_and_shaders": s3,
            "gate3c_pinvoke_and_symbols": s4,
            "gate1_5_bundle_hygiene_and_immutability": s5,
        },
    }


def run_mutation_self_tests(cfg: dict) -> dict:
    cases = []
    all_caught = True
    script_path = os.path.abspath(__file__)
    for fault in ALL_MUTATION_FAULTS:
        cmd = [
            sys.executable,
            "-I",
            script_path,
            "--port-env",
            cfg["port_env"],
            "--app",
            cfg["app_path"],
            "--game",
            cfg["game_dir"],
            "--project",
            cfg["project_dir"],
            "--support",
            cfg["support_dir"],
            "--inject-fault",
            fault,
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True)
        parsed = {}
        try:
            parsed = json.loads(proc.stdout)
        except Exception:
            pass
        caught = proc.returncode != 0 and parsed.get("overall_passed") is False and len(parsed.get("failed_checks", [])) > 0
        if not caught:
            all_caught = False
        cases.append(
            {
                "fault": fault,
                "expected_nonzero_exit": True,
                "actual_returncode": proc.returncode,
                "caught": caught,
                "failed_checks": parsed.get("failed_checks", []),
                **(
                    {"stderr": proc.stderr.strip()[-500:]}
                    if not caught and proc.stderr.strip()
                    else {}
                ),
            }
        )
    return {
        "passed": all_caught and len(cases) == len(ALL_MUTATION_FAULTS),
        "mutations_tested": len(cases),
        "mutations_caught": sum(1 for c in cases if c["caught"]),
        "cases": cases,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Parameterized static full-table QA auditor for Unity (Mono) macOS ports")
    ap.add_argument("--port-env", default=None, help="Path to port.env (auto-detected if omitted)")
    ap.add_argument("--app", default=None, help="Path to target .app bundle")
    ap.add_argument("--game", default=None, help="Path to original Windows game directory")
    ap.add_argument("--project", default=None, help="Path to port project directory")
    ap.add_argument("--support", default=None, help="Path to Application Support/<SUPPORT_DIR> directory")
    ap.add_argument("--out", default=None, help="Write full JSON audit output to path")
    ap.add_argument("--inject-fault", choices=ALL_MUTATION_FAULTS, default=None)
    ap.add_argument("--self-test-mutation", action="store_true", help="Run 4/4 reverse mutation checks and verify non-zero failure detection")
    ap.add_argument("--include-mutation-check", action="store_true", help="Embed reverse mutation self-test proof in --out report")
    args = ap.parse_args()

    cfg = resolve_audit_config(args)

    if args.self_test_mutation and not args.out:
        mres = run_mutation_self_tests(cfg)
        print(json.dumps(mres, ensure_ascii=False, indent=2))
        return 0 if mres["passed"] else 2

    mutation_proof = None
    if args.self_test_mutation or args.include_mutation_check:
        mutation_proof = run_mutation_self_tests(cfg)
        if not mutation_proof["passed"]:
            print(json.dumps({"error": "Mutation self-test failed to catch injected faults!", "mutation_self_test": mutation_proof}, ensure_ascii=False, indent=2))
            return 2

    report = run_full_audit(cfg, args.inject_fault)
    if mutation_proof is not None:
        report["mutation_self_test"] = mutation_proof

    out_text = json.dumps(report, ensure_ascii=False, indent=2)
    if args.out:
        os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
        tmp_path = args.out + ".tmp"
        with open(tmp_path, "w", encoding="utf-8") as f:
            f.write(out_text + "\n")
        os.replace(tmp_path, args.out)
        print(
            f"[qa_static_audit] overall_passed={report['overall_passed']} "
            f"sha256={report['build_sha256'][:12]} "
            f"counts={json.dumps(report['counts'])} "
            f"warnings={report['warnings_count']} -> {args.out}"
        )
    else:
        print(out_text)

    return 0 if report["overall_passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
