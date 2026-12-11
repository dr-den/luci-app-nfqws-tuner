#!/usr/bin/env python3
"""
po2lmo.py - compile a gettext .po file into a LuCI .lmo translation catalog.

Pure-Python re-implementation of LuCI's po2lmo (modules/luci-base/src), so the
Russian UI can be installed without the OpenWrt SDK. The SDK build does not
use this script: luci.mk compiles po/ itself.

Usage: po2lmo.py input.po output.lmo
       po2lmo.py --dump file.lmo          # list hashes/values (debugging)

LMO layout: concatenated values (each padded to 4 bytes), then an index of
big-endian uint32 quadruples (key_id, val_id, offset, length) sorted by
key_id, then a big-endian uint32 with the index offset.
key_id = SuperFastHash of the canonicalised "msgctxt\\1msgid[\\2plural]".
"""
import struct
import sys


def _get16(b, i):
    return b[i] | (b[i + 1] << 8)


def _s8(x):
    return x - 256 if x > 127 else x


def sfh_hash(data: bytes, init: int) -> int:
    M = 0xFFFFFFFF
    h = init & M
    n = len(data)
    if n == 0:
        return 0
    rem = n & 3
    i = 0
    for _ in range(n >> 2):
        h = (h + _get16(data, i)) & M
        tmp = ((_get16(data, i + 2) << 11) ^ h) & M
        h = ((h << 16) ^ tmp) & M
        i += 4
        h = (h + (h >> 11)) & M
    if rem == 3:
        h = (h + _get16(data, i)) & M
        h ^= (h << 16) & M
        h ^= (_s8(data[i + 2]) << 18) & M
        h = (h + (h >> 11)) & M
    elif rem == 2:
        h = (h + _get16(data, i)) & M
        h ^= (h << 11) & M
        h = (h + (h >> 17)) & M
    elif rem == 1:
        h = (h + _s8(data[i])) & M
        h ^= (h << 10) & M
        h = (h + (h >> 1)) & M
    h ^= (h << 3) & M
    h = (h + (h >> 5)) & M
    h ^= (h << 4) & M
    h = (h + (h >> 17)) & M
    h ^= (h << 25) & M
    h = (h + (h >> 6)) & M
    return h


def _canon(s: bytes) -> bytes:
    out = bytearray()
    prev_space = True
    for c in s:
        sp = c in b' \t\n\r\v\f'
        if sp:
            if not prev_space:
                out.append(0x20)
        else:
            out.append(c)
        prev_space = sp
    if out and out[-1] == 0x20:
        out.pop()
    return bytes(out)


def canon_hash(msgid: str, ctx: str = None, plural: int = -1) -> int:
    res = b''
    if ctx:
        res = _canon(ctx.encode()) + b'\x01'
    res += _canon(msgid.encode())
    if plural > -1:
        res += b'\x02' + str(plural).encode()
    return sfh_hash(res, len(res))


def _unquote(s):
    s = s.strip()
    assert s.startswith('"') and s.endswith('"'), s
    s = s[1:-1]
    out, i = [], 0
    esc = {'n': '\n', 't': '\t', '"': '"', '\\': '\\', 'r': '\r'}
    while i < len(s):
        if s[i] == '\\' and i + 1 < len(s):
            out.append(esc.get(s[i + 1], s[i + 1])); i += 2
        else:
            out.append(s[i]); i += 1
    return ''.join(out)


def parse_po(path):
    """Yield (ctx, msgid, plural_index, msgstr)."""
    entries, cur, last = [], {}, None

    def flush():
        if 'msgid' in cur and cur['msgid']:
            for k, v in cur.items():
                if k.startswith('msgstr') and v:
                    idx = -1
                    if k != 'msgstr':
                        idx = int(k[7:-1])
                    entries.append((cur.get('msgctxt'), cur['msgid'], idx if 'msgid_plural' in cur else -1, v))
        cur.clear()

    for line in open(path, encoding='utf-8'):
        line = line.rstrip('\n')
        if not line.strip() or line.startswith('#'):
            if not line.strip():
                flush(); last = None
            continue
        if line.startswith('"'):
            cur[last] += _unquote(line)
            continue
        key, _, rest = line.partition(' ')
        if key in ('msgid', 'msgctxt') and key in cur and cur.get('msgstr') is not None:
            flush()
        cur[key] = _unquote(rest)
        last = key
    flush()
    return entries


def compile_lmo(entries, out_path, plural_forms=None):
    data = bytearray()
    index = []
    seen_vals = {}

    def put(val):
        if val in seen_vals:
            return seen_vals[val]
        off = len(data)
        seen_vals[val] = off
        data.extend(val)
        data.extend(b'\0' * ((4 - len(data) % 4) % 4))
        return off

    if plural_forms:
        v = plural_forms.encode()
        index.append((0, 0, put(v), len(v)))
    for ctx, msgid, plural, msgstr in entries:
        key_id = canon_hash(msgid, ctx, plural)
        val = msgstr.encode()
        # LuCI stores 1 for singular strings (verified against shipped .lmo)
        val_id = plural + 1 if plural > -1 else 1
        index.append((key_id, val_id, put(val), len(val)))
    index.sort(key=lambda e: e[0])
    idx_off = len(data)
    for e in index:
        data += struct.pack('>IIII', *e)
    data += struct.pack('>I', idx_off)
    with open(out_path, 'wb') as f:
        f.write(data)
    return len(index)


def dump(path):
    b = open(path, 'rb').read()
    idx_off = struct.unpack('>I', b[-4:])[0]
    for i in range(idx_off, len(b) - 4, 16):
        k, v, off, ln = struct.unpack('>IIII', b[i:i + 16])
        print('%08x %08x %s' % (k, v, b[off:off + ln].decode('utf-8', 'replace')))


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] == '--dump':
        dump(sys.argv[2])
    elif len(sys.argv) == 3:
        pf = None
        for line in open(sys.argv[1], encoding='utf-8'):
            if line.startswith('"Plural-Forms:'):
                pf = _unquote(line).split(':', 1)[1].strip().replace('\\n', '').rstrip('\n')
                break
        n = compile_lmo(parse_po(sys.argv[1]), sys.argv[2], pf)
        print('%s: %d messages' % (sys.argv[2], n))
    else:
        print(__doc__)
        sys.exit(1)
