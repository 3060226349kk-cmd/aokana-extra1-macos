#!/usr/bin/env python3
"""Minimal CIL disassembler on top of dnfile.
usage:
  ildump.py DLL --methods REGEX        disassemble methods whose "Ns.Type::Name" matches REGEX
  ildump.py DLL --refs REGEX           list methods whose body references a member/string matching REGEX
  ildump.py DLL --pinvoke REGEX        dump full signatures of matching P/Invoke declarations
"""
import os
import re
import shutil
import struct
import sys

try:
    import dnfile
except ModuleNotFoundError:
    if os.environ.get("_UMAC_UV_REEXEC") != "1" and shutil.which("uv"):
        env = dict(os.environ, _UMAC_UV_REEXEC="1")
        os.execvpe(
            "uv",
            ["uv", "run", "--no-project", "--quiet", "--with", "dnfile", "python", "-I", os.path.abspath(__file__), *sys.argv[1:]],
            env,
        )
    raise

ONE = {0x00:('nop',None),0x01:('break',None),0x02:('ldarg.0',None),0x03:('ldarg.1',None),0x04:('ldarg.2',None),0x05:('ldarg.3',None),
0x06:('ldloc.0',None),0x07:('ldloc.1',None),0x08:('ldloc.2',None),0x09:('ldloc.3',None),0x0A:('stloc.0',None),0x0B:('stloc.1',None),
0x0C:('stloc.2',None),0x0D:('stloc.3',None),0x0E:('ldarg.s','u1'),0x0F:('ldarga.s','u1'),0x10:('starg.s','u1'),0x11:('ldloc.s','u1'),
0x12:('ldloca.s','u1'),0x13:('stloc.s','u1'),0x14:('ldnull',None),0x15:('ldc.i4.m1',None),0x1F:('ldc.i4.s','i1'),0x20:('ldc.i4','i4'),
0x21:('ldc.i8','i8'),0x22:('ldc.r4','r4'),0x23:('ldc.r8','r8'),0x25:('dup',None),0x26:('pop',None),0x27:('jmp','tok'),0x28:('call','tok'),
0x29:('calli','tok'),0x2A:('ret',None),0x45:('switch','sw'),0x6F:('callvirt','tok'),0x70:('cpobj','tok'),0x71:('ldobj','tok'),
0x72:('ldstr','tok'),0x73:('newobj','tok'),0x74:('castclass','tok'),0x75:('isinst','tok'),0x76:('conv.r.un',None),0x79:('unbox','tok'),
0x7A:('throw',None),0x7B:('ldfld','tok'),0x7C:('ldflda','tok'),0x7D:('stfld','tok'),0x7E:('ldsfld','tok'),0x7F:('ldsflda','tok'),
0x80:('stsfld','tok'),0x81:('stobj','tok'),0x8C:('box','tok'),0x8D:('newarr','tok'),0x8E:('ldlen',None),0x8F:('ldelema','tok'),
0xA3:('ldelem','tok'),0xA4:('stelem','tok'),0xA5:('unbox.any','tok'),0xC2:('refanyval','tok'),0xC3:('ckfinite',None),0xC6:('mkrefany','tok'),
0xD0:('ldtoken','tok'),0xDC:('endfinally',None),0xDD:('leave','br4'),0xDE:('leave.s','br1')}
for i in range(9): ONE[0x16+i] = ('ldc.i4.%d' % i, None)
for i,n in enumerate('br brfalse brtrue beq bge bgt ble blt bne.un bge.un bgt.un ble.un blt.un'.split()):
    ONE[0x2B+i] = (n+'.s','br1'); ONE[0x38+i] = (n,'br4')
for i,n in enumerate('ldind.i1 ldind.u1 ldind.i2 ldind.u2 ldind.i4 ldind.u4 ldind.i8 ldind.i ldind.r4 ldind.r8 ldind.ref stind.ref stind.i1 stind.i2 stind.i4 stind.i8 stind.r4 stind.r8 add sub mul div div.un rem rem.un and or xor shl shr shr.un neg not conv.i1 conv.i2 conv.i4 conv.i8 conv.r4 conv.r8 conv.u4 conv.u8'.split()):
    ONE[0x46+i] = (n,None)
for i,n in enumerate('conv.ovf.i1.un conv.ovf.i2.un conv.ovf.i4.un conv.ovf.i8.un conv.ovf.u1.un conv.ovf.u2.un conv.ovf.u4.un conv.ovf.u8.un conv.ovf.i.un conv.ovf.u.un'.split()):
    ONE[0x82+i] = (n,None)
for i,n in enumerate('ldelem.i1 ldelem.u1 ldelem.i2 ldelem.u2 ldelem.i4 ldelem.u4 ldelem.i8 ldelem.i ldelem.r4 ldelem.r8 ldelem.ref stelem.i stelem.i1 stelem.i2 stelem.i4 stelem.i8 stelem.r4 stelem.r8 stelem.ref'.split()):
    ONE[0x90+i] = (n,None)
for i,n in enumerate('conv.ovf.i1 conv.ovf.u1 conv.ovf.i2 conv.ovf.u2 conv.ovf.i4 conv.ovf.u4 conv.ovf.i8 conv.ovf.u8'.split()):
    ONE[0xB3+i] = (n,None)
for i,n in enumerate('conv.u2 conv.u1 conv.i conv.ovf.i conv.ovf.u add.ovf add.ovf.un mul.ovf mul.ovf.un sub.ovf sub.ovf.un'.split()):
    ONE[0xD1+i] = (n,None)
ONE[0xDF] = ('stind.i',None); ONE[0xE0] = ('conv.u',None)
TWO = {0x00:('arglist',None),0x01:('ceq',None),0x02:('cgt',None),0x03:('cgt.un',None),0x04:('clt',None),0x05:('clt.un',None),
0x06:('ldftn','tok'),0x07:('ldvirtftn','tok'),0x09:('ldarg','u2'),0x0A:('ldarga','u2'),0x0B:('starg','u2'),0x0C:('ldloc','u2'),
0x0D:('ldloca','u2'),0x0E:('stloc','u2'),0x0F:('localloc',None),0x11:('endfilter',None),0x12:('unaligned.','u1'),0x13:('volatile.',None),
0x14:('tail.',None),0x15:('initobj','tok'),0x16:('constrained.','tok'),0x17:('cpblk',None),0x18:('initblk',None),0x19:('no.','u1'),
0x1A:('rethrow',None),0x1C:('sizeof','tok'),0x1D:('refanytype',None),0x1E:('readonly.',None)}

pe = dnfile.dnPE(sys.argv[1]); md = pe.net.mdtables
us = {}
data = b""
for s in pe.net.metadata.streams_list:
    if s.struct.Name.rstrip(b'\0') == b'#US': data = s.__data__
i = 1
while i < len(data):
    off = i; b = data[i]
    if b & 0x80 == 0: n = b; i += 1
    elif b & 0xC0 == 0x80: n = ((b & 0x3F) << 8) | data[i+1]; i += 2
    else: n = ((b & 0x1F) << 24) | (data[i+1] << 16) | (data[i+2] << 8) | data[i+3]; i += 4
    if n: us[off] = data[i:i+n-1].decode('utf-16le', 'replace')
    i += n
def tname(row):
    ns = str(getattr(row, 'TypeNamespace', '') or ''); nm = str(getattr(row, 'TypeName', '') or '')
    return (ns + '.' if ns else '') + nm
meth_owner, field_owner = {}, {}
tds = list(md.TypeDef) if md.TypeDef else []
for ti, td in enumerate(tds):
    for m in (td.MethodList or []): meth_owner[m.row_index] = tname(td)
    for f in (td.FieldList or []): field_owner[f.row_index] = tname(td)
def coded(ci):
    r = ci.row; tbl = getattr(ci.table, "name", ci.table)
    if tbl in ('TypeRef', 'TypeDef'): return tname(r)
    if tbl == 'TypeSpec': return 'TypeSpec#%d' % ci.row_index
    if tbl == 'ModuleRef': return str(r.Name)
    if tbl == 'MethodDef': return meth_owner.get(ci.row_index, '?') + '::' + str(r.Name)
    return '%s#%d' % (tbl, ci.row_index)
def tok(t):
    tb, ix = t >> 24, t & 0xFFFFFF
    try:
        if tb == 0x70: return repr(us.get(ix, '?'))
        if tb == 0x06: return meth_owner.get(ix, '?') + '::' + str(md.MethodDef[ix-1].Name)
        if tb == 0x0A:
            r = md.MemberRef[ix-1]; return coded(r.Class) + '::' + str(r.Name)
        if tb == 0x04: return field_owner.get(ix, '?') + '::' + str(md.Field[ix-1].Name)
        if tb == 0x01: return tname(md.TypeRef[ix-1])
        if tb == 0x02: return tname(md.TypeDef[ix-1])
        if tb == 0x1B: return 'TypeSpec#%d' % ix
        if tb == 0x2B:
            r = md.MethodSpec[ix-1]; return coded(r.Method) + '<...>'
        if tb == 0x11: return 'StandAloneSig#%d' % ix
    except Exception as e:
        return 'tok%08x(%s)' % (t, e)
    return 'tok%08x' % t
def body(rva):
    hdr = pe.get_data(rva, 12)
    if hdr[0] & 3 == 2: size = hdr[0] >> 2; return pe.get_data(rva + 1, size)
    size = struct.unpack_from('<I', hdr, 4)[0]; hs = (hdr[1] >> 4) * 4
    return pe.get_data(rva + hs, size)
def dis(code):
    i = 0; out = []
    while i < len(code):
        at = i; op = code[i]; i += 1
        if op == 0xFE: op = code[i]; i += 1; name, kind = TWO.get(op, ('fe%02x' % op, None))
        else: name, kind = ONE.get(op, ('op%02x' % op, None))
        arg = ''
        if kind == 'u1': arg = str(code[i]); i += 1
        elif kind == 'i1': arg = str(struct.unpack_from('<b', code, i)[0]); i += 1
        elif kind == 'u2': arg = str(struct.unpack_from('<H', code, i)[0]); i += 2
        elif kind == 'i4': arg = str(struct.unpack_from('<i', code, i)[0]); i += 4
        elif kind == 'i8': arg = str(struct.unpack_from('<q', code, i)[0]); i += 8
        elif kind == 'r4': arg = str(struct.unpack_from('<f', code, i)[0]); i += 4
        elif kind == 'r8': arg = str(struct.unpack_from('<d', code, i)[0]); i += 8
        elif kind == 'tok': arg = tok(struct.unpack_from('<I', code, i)[0]); i += 4
        elif kind == 'br1': d = struct.unpack_from('<b', code, i)[0]; i += 1; arg = 'IL_%04x' % (i + d)
        elif kind == 'br4': d = struct.unpack_from('<i', code, i)[0]; i += 4; arg = 'IL_%04x' % (i + d)
        elif kind == 'sw':
            n = struct.unpack_from('<I', code, i)[0]; i += 4
            tg = [struct.unpack_from('<i', code, i + 4*k)[0] for k in range(n)]; i += 4*n
            arg = ','.join('IL_%04x' % (i + d) for d in tg)
        out.append((at, name, arg))
    return out
mode, pat = sys.argv[2], re.compile(sys.argv[3])
for mi, m in enumerate(md.MethodDef or [], start=1):
    full = meth_owner.get(mi, '?') + '::' + str(m.Name)
    if not m.Rva: continue
    try: ins = dis(body(m.Rva))
    except Exception: continue
    if mode == '--methods' and pat.search(full):
        print('\n=== ' + full)
        for at, n, a in ins: print('  IL_%04x  %-12s %s' % (at, n, a))
    elif mode == '--refs':
        hits = sorted({a for at, n, a in ins if a and pat.search(a)})
        if hits: print(full, '->', '; '.join(hits))

PRIM = {0x01:'void',0x02:'bool',0x03:'char',0x04:'sbyte',0x05:'byte',0x06:'short',0x07:'ushort',0x08:'int',0x09:'uint',
        0x0A:'long',0x0B:'ulong',0x0C:'float',0x0D:'double',0x0E:'string',0x18:'IntPtr',0x19:'UIntPtr',0x1C:'object'}
def cuint(b, i):
    x = b[i]
    if x & 0x80 == 0: return x, i+1
    if x & 0xC0 == 0x80: return ((x & 0x3F) << 8) | b[i+1], i+2
    return ((x & 0x1F) << 24) | (b[i+1] << 16) | (b[i+2] << 8) | b[i+3], i+4
def typedeforref(code):
    tag, ix = code & 3, code >> 2
    try:
        if tag == 0: return tname(md.TypeDef[ix-1])
        if tag == 1: return tname(md.TypeRef[ix-1])
    except Exception: pass
    return 'TypeSpec#%d' % ix
def sigtype(b, i):
    t = b[i]; i += 1
    if t in PRIM: return PRIM[t], i
    if t == 0x0F: s, i = sigtype(b, i); return s + '*', i
    if t == 0x10: s, i = sigtype(b, i); return 'ref ' + s, i
    if t == 0x1D: s, i = sigtype(b, i); return s + '[]', i
    if t in (0x11, 0x12): c, i = cuint(b, i); return typedeforref(c), i
    if t == 0x1F or t == 0x20: c, i = cuint(b, i); s, i = sigtype(b, i); return s, i
    return 'T%02x' % t, i
def blob(x):
    for a in ('value', '__data__', 'raw_data'):
        v = getattr(x, a, None)
        if isinstance(v, (bytes, bytearray)): return bytes(v)
    return bytes(x)
if mode == '--pinvoke':
    for r in (md.ImplMap or []):
        mi = r.MemberForwarded.row_index; m = r.MemberForwarded.row
        mod = r.ImportScope.row.Name if r.ImportScope and r.ImportScope.row else '?'
        if not pat.search(str(mod) + '!' + str(r.ImportName)): continue
        b = blob(m.Signature); i = 1
        n, i = cuint(b, i); ret, i = sigtype(b, i); args = []
        for k in range(n): a, i = sigtype(b, i); args.append(a)
        names = {}
        pl = m.ParamList or []
        for p in pl:
            pr = p.row
            if pr is not None and pr.Sequence: names[pr.Sequence] = str(pr.Name)
        argstr = ', '.join(a + ' ' + names.get(k+1, 'a%d' % k) for k, a in enumerate(args))
        print(f"{mod}!{r.ImportName}: {ret} {meth_owner.get(mi,'?')}::{m.Name}({argstr})")
