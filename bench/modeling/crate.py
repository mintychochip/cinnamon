"""Tiny OpenUSD binary crate for exercising TOC, value reps, paths and LZ4."""
import struct


def layer():
    def q(n):
        return struct.pack('<Q', n)

    def block(raw):
        # One final literal-only LZ4 sequence, prefixed by the crate chunk count.
        remaining = max(0, len(raw) - 15)
        extra = bytes([255]) * (remaining // 255) + bytes([remaining % 255]) if len(raw) >= 15 else b''
        data = bytes([0, min(15, len(raw)) << 4]) + extra + raw
        return q(len(data)) + data

    def column(values):
        codes = bytearray((len(values) + 3) // 4)
        deltas = bytearray()
        prev = 0
        for i, n in enumerate(values):
            codes[i//4] |= 1 << (2*(i%4))
            deltas += struct.pack('<b', n-prev)
            prev = n
        return block(struct.pack('<i', 0) + codes + deltas)

    crate = bytearray(b'PXR-USDC\0\x08' + bytes(78))
    sections = []

    def add(name, data):
        sections.append(struct.pack('<16sQQ', name, len(crate), len(data)))
        crate.extend(data)

    def array(kind, count, data, compressed=False):
        value = (1 << 63) | (int(compressed) << 61) | (kind << 48) | len(crate)
        crate.extend(q(count) + data)
        return value

    def token(n):
        return (1 << 62) | (11 << 48) | n

    tokens = ['', 'Z', 'Mesh', 'Plate', 'points', 'faceVertexCounts', 'faceVertexIndices',
              'typeName', 'default', 'upAxis', 'metersPerUnit', 'point3f[]', 'int[]', 'specifier']
    names = b''.join(t.encode()+b'\0' for t in tokens)
    points = struct.pack('<12f', 0,0,0, 2,0,0, 2,1,0, 0,1,0)
    entries = [(9, token(1)), (10, (1 << 62) | (9 << 48) | 0x3f800000), (7, token(2)),
               (13, (1 << 62) | (42 << 48)), (7, token(11)), (7, token(12)),
               (8, array(24, 4, points)), (8, array(3, 1, struct.pack('<i', 4))),
               (8, array(3, 4, struct.pack('<4i', 0, 1, 2, 3)))]
    add(b'TOKENS', q(len(tokens)) + q(len(names)) + block(names))
    add(b'STRINGS', q(0))
    add(b'FIELDS', q(len(entries)) + column([e[0] for e in entries]) + block(b''.join(q(e[1]) for e in entries)))
    sets = [0,1,-1, 2,3,-1, 4,6,-1, 5,7,-1, 5,8,-1]
    add(b'FIELDSETS', q(len(sets)) + column(sets))
    order = list(range(5))
    add(b'PATHS', q(5) + q(5) + column(order) + column([0,3,-4,-5,-6]) + column([-1,-1,0,0,-2]))
    add(b'SPECS', q(5) + column(order) + column([0,3,6,9,12]) + column([7,6,1,1,1]))
    crate[16:24] = q(len(crate))
    return bytes(crate) + q(len(sections)) + b''.join(sections)
