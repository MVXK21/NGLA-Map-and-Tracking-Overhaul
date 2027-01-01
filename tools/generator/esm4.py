"""Minimal reader for TES4-format masters (CyrodiilWorld.esm of "Cyrodiil for OpenMW").

Only what the map needs; read-only. Unlike Morrowind's format, records sit in
nested groups that say which worldspace and cell they belong to, and subrecord
sizes are 16-bit.
"""
from __future__ import annotations

import struct
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Iterator

COMPRESSED = 0x40000
DISABLED = 0x800


def is_esm4(path: Path) -> bool:
    with open(path, "rb") as f:
        return f.read(4) == b"TES4"


def zstr(b: bytes | None) -> str:
    return (b or b"").split(b"\0")[0].decode("cp1252", errors="replace")


@dataclass
class Rec:
    type: bytes
    flags: int
    id: int
    world: int | None      # form ID of the worldspace it lies in; None = interior or not placed
    cell: int | None       # form ID of its cell
    raw: bytes

    def subs(self) -> Iterator[tuple[bytes, bytes]]:
        b = self.raw
        if self.flags & COMPRESSED:
            b = zlib.decompress(b[4:])
        p, big = 0, None
        while p + 6 <= len(b):
            t, n = b[p:p + 4], struct.unpack_from("<H", b, p + 4)[0]
            p += 6
            if t == b"XXXX":       # the next subrecord is larger than 64 KB
                big = struct.unpack_from("<I", b, p)[0]
                p += n
                continue
            if big is not None:
                n, big = big, None
            yield t, b[p:p + n]
            p += n

    def first(self) -> dict[bytes, bytes]:
        out: dict[bytes, bytes] = {}
        for t, d in self.subs():
            out.setdefault(t, d)
        return out


def iter_records(path: Path, wanted: set[bytes]) -> Iterator[Rec]:
    d = Path(path).read_bytes()
    stack = [(0, len(d), None, None)]
    while stack:
        p, end, world, cell = stack.pop()
        while p < end:
            t = d[p:p + 4]
            size, flags, fid = struct.unpack_from("<III", d, p + 4)
            if t == b"GRUP":
                label, gtype = struct.unpack_from("<Ii", d, p + 8)
                if size < 20 or p + size > end:
                    raise ValueError(f"{path}: broken group at offset {p}")
                stack.append((p + size, end, world, cell))          # continue here afterwards
                world = label if gtype == 1 else world
                cell = label if gtype in (6, 8, 9, 10) else cell
                p, end = p + 20, p + size
                continue
            if t in wanted:
                yield Rec(t, flags, fid, world, cell, d[p + 20:p + 20 + size])
            p += 20 + size
