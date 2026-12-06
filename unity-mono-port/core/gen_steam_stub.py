#!/usr/bin/env python3
"""Auto-detect Steamworks.NET P/Invoke declarations under Managed/ and emit steam_api_stub.c.

Scans Assembly-CSharp-firstpass.dll, com.rlabrecque.steamworks.net.dll, Steamworks.NET.dll (or a single DLL path)
using a pure-Python ECMA-335 ImplMap reader (zero external dependencies).
If steam_api P/Invokes exist, writes steam_api_stub.c (including optional sdkencryptedappticket stubs).
If none exist, removes any stale output file and exits 0 cleanly so build_native.sh skips libsteam_api.dylib.
"""

import os
import struct
import sys

CANDIDATE_ASSEMBLIES = (
    "Assembly-CSharp-firstpass.dll",
    "com.rlabrecque.steamworks.net.dll",
    "Steamworks.NET.dll",
    "Assembly-CSharp.dll",
)

STEAM_CORE_MODULES = {"steam_api", "steam_api.dll", "steam_api64", "steam_api64.dll"}
STEAM_EXTRA_MODULES = {
    "sdkencryptedappticket",
    "sdkencryptedappticket.dll",
    "sdkencryptedappticket64",
    "sdkencryptedappticket64.dll",
}

RETURN_ONE = {
    "SteamAPI_Init",
    "SteamAPI_InitSafe",
    "SteamAPI_InitEx",
    "SteamAPI_GetHSteamPipe",
    "SteamAPI_GetHSteamUser",
    "SteamAPI_IsSteamRunning",
    "SteamGameServer_Init",
}
RETURN_ZERO = {
    "SteamAPI_RestartAppIfNecessary",
}


def read_cli_implmap(pe_path: str) -> list[tuple[str, str]]:
    with open(pe_path, "rb") as f:
        data = f.read()
    if len(data) < 0x40 or data[:2] != b"MZ":
        return []
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    if e_lfanew + 24 > len(data) or data[e_lfanew : e_lfanew + 4] != b"PE\x00\x00":
        return []
    coff_off = e_lfanew + 4
    num_sec = struct.unpack_from("<H", data, coff_off + 2)[0]
    opt_size = struct.unpack_from("<H", data, coff_off + 16)[0]
    opt_off = coff_off + 20
    magic = struct.unpack_from("<H", data, opt_off)[0]
    dd_off = opt_off + (112 if magic == 0x20B else 96)
    cli_rva, _ = struct.unpack_from("<II", data, dd_off + 14 * 8)
    if cli_rva == 0:
        return []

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
        raise ValueError(f"Unmapped RVA {rva:#x}")

    cli_off = rva_to_off(cli_rva)
    md_rva, _ = struct.unpack_from("<II", data, cli_off + 8)
    md_off = rva_to_off(md_rva)
    if data[md_off : md_off + 4] != b"BSJB":
        return []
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
        sname = data[pos:end].decode("ascii", "replace")
        pos = (end + 4) & ~3
        streams[sname] = data[md_off + s_off : md_off + s_off + s_sz]

    strings = streams.get("#Strings", b"")
    tilde = streams.get("#~") or streams.get("#-")
    if not tilde:
        return []

    def get_str(idx: int) -> str:
        if idx == 0 or idx >= len(strings):
            return ""
        end = strings.index(b"\x00", idx)
        return strings[idx:end].decode("utf-8", "replace")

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
    if not counts[0x1C] or not counts[0x1A]:
        return []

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

    methods = {}
    if counts[0x06]:
        off = table_offs[0x06]
        for mi in range(1, counts[0x06] + 1):
            mn, _ = rd_idx(tilde, off + 8, str_sz)
            methods[mi] = get_str(mn)
            off += row_sizes[0x06]

    modrefs = {}
    off = table_offs[0x1A]
    for i in range(1, counts[0x1A] + 1):
        mn, _ = rd_idx(tilde, off, str_sz)
        modrefs[i] = get_str(mn)
        off += row_sizes[0x1A]

    out = []
    off = table_offs[0x1C]
    for _ in range(counts[0x1C]):
        mf, p = rd_idx(tilde, off + 2, mf_sz)
        imp_name_idx, p = rd_idx(tilde, p, str_sz)
        scope_idx, _ = rd_idx(tilde, p, simple_sz(0x1A))
        mf_tag, mf_row = mf & 1, mf >> 1
        mname = methods.get(mf_row, "") if mf_tag == 1 else ""
        imp_name = get_str(imp_name_idx) or mname
        mod_name = modrefs.get(scope_idx, "")
        if mod_name and imp_name:
            out.append((mod_name, imp_name))
        off += row_sizes[0x1C]
    return out


def main() -> int:
    if len(sys.argv) < 3:
        print(f"Usage: {sys.argv[0]} <managed_dir_or_dll> <out_steam_stub.c>", file=sys.stderr)
        return 2

    target, out_c = sys.argv[1], sys.argv[2]
    dll_paths = []
    if os.path.isfile(target):
        dll_paths.append(target)
    elif os.path.isdir(target):
        for name in CANDIDATE_ASSEMBLIES:
            p = os.path.join(target, name)
            if os.path.isfile(p):
                dll_paths.append(p)
    else:
        print(f"[gen_steam_stub] path not found: {target}", file=sys.stderr)
        return 1

    has_core_steam = False
    names_set = set()
    matched_dlls = []
    all_steam_mods = STEAM_CORE_MODULES | STEAM_EXTRA_MODULES

    for dll in dll_paths:
        rows = read_cli_implmap(dll)
        dll_hit = False
        for mod, ep in rows:
            mlow = mod.lower()
            if mlow in STEAM_CORE_MODULES:
                has_core_steam = True
                names_set.add(ep)
                dll_hit = True
            elif mlow in all_steam_mods:
                names_set.add(ep)
                dll_hit = True
        if dll_hit:
            matched_dlls.append(os.path.basename(dll))

    if not has_core_steam or not names_set:
        if os.path.exists(out_c):
            os.remove(out_c)
        print(f"[gen_steam_stub] no steam_api P/Invoke found in {target}; skipping libsteam_api.dylib")
        return 0

    names = sorted(names_set)
    lines = [
        f"// generated by gen_steam_stub.py from {', '.join(matched_dlls)}",
        "#include <stdint.h>",
        "static char dummy_iface[4096];",
        '#define EXPORT __attribute__((visibility("default")))',
    ]
    iface_count = 0
    for n in names:
        if n in RETURN_ZERO:
            body = "return 0;"
        elif n in RETURN_ONE:
            body = "return 1;"
        elif n == "SteamInternal_CreateInterface" or n.startswith("SteamAPI_ISteamClient_GetISteam") or n == "SteamClient":
            body = "return (intptr_t)dummy_iface;"
            iface_count += 1
        else:
            body = "return 0;"
        lines.append(f"EXPORT intptr_t {n}(void);")
        lines.append(f"EXPORT intptr_t {n}(void) {{ {body} }}")

    os.makedirs(os.path.dirname(os.path.abspath(out_c)), exist_ok=True)
    with open(out_c, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    print(f"[gen_steam_stub] {len(names)} stubs ({iface_count} iface-returning) from {', '.join(matched_dlls)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
