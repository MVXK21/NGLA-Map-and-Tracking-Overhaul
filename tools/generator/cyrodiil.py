"""NGLA's map of Cyrodiil, for "Cyrodiil for OpenMW" (CyrodiilWorld.esm).

The province is a worldspace of its own, in Oblivion's file format, next to
Morrowind's. Its walled cities stand in the province itself; before version 0.7
of that mod they were further worldspaces sharing the province's coordinates.
One map covers them all either way. The result is one "land" folder that NGLA
finds by itself:

    <out>/scripts/NGLA/lands/cyrodiil/data.lua       frame, tiles, locations, worlds, gates
    <out>/scripts/NGLA/lands/cyrodiil/interiors.lua  compass data for interiors
    <out>/textures/NGLA/map_cyrodiil/                map tile pyramid

Everything is made from the player's own converted game files, on their PC. Do
not publish the output: it is derived from Oblivion's data.
"""
from __future__ import annotations

import math
import re
import struct
import time
from collections import Counter, defaultdict
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter

import esm4
import export
import landtex
import render
from export import lua_str

MASTER = "CyrodiilWorld.esm"
TAMRIEL = 0x3C
CELL = 4096.0                      # units per cell: half of Morrowind's
PX = 32                            # pixels per cell = one per height vertex; 64 per 8192 units
NORTH_MARKER = 0x3
DEFAULT_GROUND = "landscape/terrainhddirt01.dds"
ROAD = re.compile(r"road|path0|cobblestone|street", re.I)
FOREST = re.compile(r"(^|/)f/[^/]*(tree|palm|cypress|pine)", re.I)
VOID_RGB = (34, 32, 30)            # beyond the edge of the land
CANOPY = np.array([50, 80, 42], np.float32)
BEYOND_RGB = np.array([112, 106, 92], np.float32)   # neighbouring lands, past the province border

# map marker types (TNAM): 1 camp, 2 cave, 3 city, 4 Ayleid ruin, 5 fort, 6 mine,
# 7 landmark, 8 inn or stable, 9 settlement, 10 Daedric shrine, 11 Oblivion gate
CITY, SETTLEMENT, GATE_MARKER = 3, 9, 11
ANVIL_CASTLE = 0x38D48             # called "City of Anvil" too
UNIVERSITY, PRISON, PALACE = 0x2C107, 0x2C10E, 0x2C10F
# the Imperial City is a hexagon: the palace grounds in the middle, six districts around them
PALACE_R, RING_R = 4500, 10300     # from the middle to the inner and the outer wall
OUTSIDE_MARKERS = {"Castle Skingrad"}   # near a city, but not within its walls
WILD = re.compile(r"\b(cave|cavern|caverns|mine|sewers?)\b", re.I)
SKIP_MARKERS = {"A Strange Door"}  # stands for a quest that isn't in the mod


@dataclass
class Place:
    name: str
    x: float
    y: float
    kind: str                      # "e" entrance | "l" named place
    world: int
    town: bool = False
    arrive: tuple | None = None    # x, y, z, z rotation, in `world`
    reach: int | None = None       # a city's size: this close to its middle counts as being there


class Land:
    """Everything the map needs out of CyrodiilWorld.esm."""

    def __init__(self, path: Path, log=print):
        self.worlds: dict[int, str] = {}
        parents: dict[int, int] = {}
        self.cells: dict[int, str] = {}            # interior form ID -> name
        self.cell_of_world: dict[int, int] = {}    # any cell of each worldspace
        self.water: dict[tuple, float] = {}
        self.land: dict[tuple, esm4.Rec] = {}
        self.ltex: dict[int, tuple[str, str]] = {}
        self.models: dict[int, str] = {}
        refs = []
        self.filled: Counter = Counter()           # province cell -> placed objects
        kinds = {b"WRLD", b"CELL", b"LAND", b"LTEX", b"STAT", b"TREE", b"REFR"}
        for r in esm4.iter_records(path, kinds):
            if r.type == b"REFR":
                refs.append(r)
                if r.world == TAMRIEL and r.id & 0xFFFFFF < 0x800000:   # not the mod's own added plants
                    self.filled[r.cell] += 1
            elif r.type == b"LAND":
                if r.world == TAMRIEL:
                    self.land[r.cell] = r
            else:
                s = r.first()
                if r.type == b"WRLD":
                    self.worlds[r.id] = esm4.zstr(s.get(b"FULL")) or esm4.zstr(s.get(b"EDID"))
                    parents[r.id] = struct.unpack("<I", s[b"WNAM"])[0] if b"WNAM" in s else 0
                elif r.type == b"CELL":
                    if r.world is None:
                        self.cells[r.id] = esm4.zstr(s.get(b"EDID")) or esm4.zstr(s.get(b"FULL"))
                    elif b"XCLC" in s:
                        self.cell_of_world.setdefault(r.world, r.id)
                        if r.world == TAMRIEL:
                            self.water[r.id] = (struct.unpack_from("<ii", s[b"XCLC"]),
                                                struct.unpack("<f", s[b"XCLW"])[0] if b"XCLW" in s else 0.0)
                elif r.type == b"LTEX":
                    self.ltex[r.id] = (esm4.zstr(s.get(b"EDID")), esm4.zstr(s.get(b"ICON")))
                else:
                    self.models[r.id] = esm4.zstr(s.get(b"MODL")).replace("\\", "/").lower()
        self.city_squares = _city_squares(path)    # old city world -> squares its pieces stand in
        # the worlds on this map: the province and everything inside it
        self.group = [TAMRIEL] + sorted(w for w, p in parents.items() if p == TAMRIEL)
        group = set(self.group)
        forest = {i for i, m in self.models.items() if FOREST.search(m)}

        self.doors: dict[int, tuple] = {}          # ref -> (world, cell, pos6, dest ref, arrival6)
        self.markers, self.trees, self.north = [], [], {}
        for r in refs:
            base = struct.unpack_from("<I", r.raw, r.raw.index(b"NAME") + 6)[0] if not r.flags & esm4.COMPRESSED \
                else struct.unpack("<I", r.first()[b"NAME"])[0]
            tree = base in forest and r.world == TAMRIEL
            if not (tree or base == NORTH_MARKER or b"XTEL" in r.raw or b"XMRK" in r.raw or r.flags & esm4.COMPRESSED):
                continue
            s = r.first()
            pos = struct.unpack("<6f", s[b"DATA"])
            if tree:
                self.trees.append(pos[:3])
            elif base == NORTH_MARKER and r.world is None:
                self.north[self.cells[r.cell]] = pos[5]
            elif b"XTEL" in s:
                x = struct.unpack("<I6f", s[b"XTEL"][:28])
                self.doors[r.id] = (r.world, r.cell, pos, x[0], x[1:])
            elif b"XMRK" in s and r.world in group:
                self.markers.append((esm4.zstr(s.get(b"FULL")).strip(), s.get(b"TNAM", b"\0")[0], r.world, pos, r.id))
        # Cyrodiil 0.7 and later keep the cities' old worlds as empty shells
        used = {d[0] for d in self.doors.values()} | {m[2] for m in self.markers}
        self.group = [w for w in self.group if w == TAMRIEL or w in used]
        log(f"  {path.name}: {len(self.worlds)} worlds ({len(self.group)} on the map), {len(self.land)} land, "
            f"{len(self.cells)} interiors, {len(self.doors)} doors, {len(self.markers)} map markers, {len(self.trees)} trees")

    # ------------------------------------------------------------ terrain

    def frame(self) -> render.MapFrame:
        g = [self.water[c][0] for c in self.land]
        x0, x1 = min(x for x, _ in g), max(x for x, _ in g)
        y0, y1 = min(y for _, y in g), max(y for _, y in g)
        # in squares of 8192 units, NGLA's unit on every map
        mx0, mx1 = math.floor(x0 / 2) - 1, math.floor(x1 / 2) + 1
        my0, my1 = math.floor(y0 / 2) - 1, math.floor(y1 / 2) + 1
        return render.MapFrame(mx0, my1, mx1 - mx0 + 1, my1 - my0 + 1, 2 * PX)

    def draw(self, frame, vfs, log=print) -> Image.Image:
        Hpx, Wpx = frame.rows * frame.px, frame.cols * frame.px
        H = np.zeros((Hpx, Wpx), np.float32)
        V = np.full((Hpx, Wpx, 3), 255, np.uint8)
        G = np.zeros((Hpx, Wpx, 3), np.float32)
        R = np.zeros((Hpx, Wpx), np.float32)       # how much of the ground is road
        W = np.zeros((Hpx, Wpx), np.float32)
        void = np.ones((Hpx, Wpx), bool)
        colour, road = self._textures(vfs, log)
        top = (frame.max_y + 1) * 2 - 1            # northmost 4096 row
        for cid, rec in self.land.items():
            (cx, cy), water = self.water[cid]
            r, c = (top - cy) * PX, (cx - frame.min_x * 2) * PX
            h, v, g, rd = _decode(rec, colour, road)
            if h is None:
                continue
            H[r:r + PX, c:c + PX] = h[:PX, :PX][::-1]            # row 0 is the south edge
            V[r:r + PX, c:c + PX] = v[:PX, :PX][::-1]
            G[r:r + PX, c:c + PX] = g[::-1]
            R[r:r + PX, c:c + PX] = rd[::-1]
            W[r:r + PX, c:c + PX] = water
            void[r:r + PX, c:c + PX] = False
        V = np.asarray(Image.fromarray(V).filter(ImageFilter.GaussianBlur(render.VC_BLUR * frame.px)))
        G = np.stack([_blur(G[..., i], 1.2) for i in range(3)], axis=-1)
        G = self._forest(G, frame, H > W)
        beyond = self._beyond(frame)[..., None]
        G = G * (1 - 0.78 * beyond) + BEYOND_RGB * 0.78 * beyond
        frame.roads = _roads(R, frame)
        log(f"Roads: {len(frame.roads)} paths")
        return render.paint(H, V, np.clip(G, 1, 255), frame.px, water_level=W, void=void, void_rgb=VOID_RGB)

    def _textures(self, vfs, log):
        raw, missing = {}, []
        for fid, (_, icon) in list(self.ltex.items()) + [(0, ("", ""))]:
            data = vfs.read_texture("landscape/" + icon.replace("\\", "/") if icon else DEFAULT_GROUND)
            rgb = landtex._mean_rgb(data) if data else None
            if rgb is None:
                missing.append(icon)
                rgb = landtex.FALLBACK_RGB
            raw[fid] = rgb
        log(f"Land textures: {len(raw)} decoded, {len(missing)} missing or unreadable" + (f": {missing[:6]}" if missing else ""))
        pal = np.array(list(raw.values()), np.float32)
        lum = pal.mean(axis=1, keepdims=True) + 1e-3        # the same brightness curve as Morrowind's map
        new = 225.0 * (1 - np.exp(-lum / render.TEX_KNEE))
        pal = np.clip(new + (pal * new / lum - new) * render.TEX_SATURATION, 0, 255)
        colour = dict(zip(raw, pal))
        road = {fid for fid, (e, i) in self.ltex.items() if ROAD.search(e + " " + i)}
        return colour, road

    def _beyond(self, frame):
        """0 inside the province, 1 past its border. The game only furnishes land
        the player can reach; what lies beyond is bare and often half painted."""
        rows, cols = frame.rows * 2, frame.cols * 2
        top, left = (frame.max_y + 1) * 2 - 1, frame.min_x * 2
        full = np.zeros((rows, cols), np.float32)
        for cid in self.land:
            x, y = self.water[cid][0]
            full[top - y, x - left] = self.filled[cid] >= 6
        near = _blur(full, 1.6)                               # share of furnished cells around
        img = Image.fromarray((np.clip((near - 0.18) / 0.34, 0, 1) * 255).astype(np.uint8))
        img = img.resize((cols * PX, rows * PX), Image.BICUBIC)
        return 1 - np.asarray(img, np.float32) / 255.0

    def _forest(self, G, frame, dry):
        """Tint the ground where trees stand: they are objects, not land, but a
        jungle province without its forests would look like a desert."""
        T = np.zeros(G.shape[:2], np.float32)
        k = frame.px / 8192.0
        for x, y, _ in self.trees:
            c, r = int((x - frame.min_x * 8192.0) * k), int(((frame.max_y + 1) * 8192.0 - y) * k)
            if 0 <= r < T.shape[0] and 0 <= c < T.shape[1]:
                T[r, c] += 1
        cover = _blur(T, 3.0) * (2 * math.pi * 3.0 ** 2)      # ~trees within a crown's reach
        # crowns: a soft base plus a little grain from the individual trees
        a = np.clip(cover / 2.2, 0, 1) * 0.62
        grain = np.clip(_blur(T, 1.0) * 6.0, 0, 1) * 0.35
        a = np.where(dry, np.clip(a + grain * 0.5, 0, 0.8), 0)[..., None]
        return G * (1 - a) + CANOPY * a * (0.75 + 0.5 * G.mean(axis=-1, keepdims=True) / 140.0)

    # ------------------------------------------------------------ places

    def city_name(self, w):
        return "Castle Anvil" if w == ANVIL_CASTLE else self.worlds[w]

    def city_at(self, x, y):
        """The walled city or Imperial City district around a spot in the province,
        as the number of the world it used to be; None in the countryside."""
        def within(w):
            a = self.city_squares.get(w)
            return a and a[0] <= x // CELL <= a[2] and a[1] <= y // CELL <= a[3]
        if PALACE in self.city_squares:
            a = self.city_squares[PALACE]
            dx, dy = x - (a[0] + a[2] + 1) * CELL / 2, y - (a[1] + a[3] + 1) * CELL / 2
            side = round(math.degrees(math.atan2(dy, dx)) / 60) % 6
            out = dx * math.cos(side * math.pi / 3) + dy * math.sin(side * math.pi / 3)
            if out < PALACE_R:
                return PALACE
            if out < RING_R:
                return self._ring().get(side)
        # Castle Anvil's few squares lie within reach of the city's: the smaller area wins
        hits = [w for w in self.city_squares if (w in (UNIVERSITY, PRISON) or not self._imperial(w)) and within(w)]
        return min(hits, key=lambda w: (self.city_squares[w][2] - self.city_squares[w][0] + 1)
                   * (self.city_squares[w][3] - self.city_squares[w][1] + 1), default=None)

    def _imperial(self, w):
        return self.worlds[w].startswith("Imperial City")

    def _ring(self):
        """Which district lies on which side of the palace: 0 = east, then counterclockwise."""
        if not hasattr(self, "_sides"):
            def mid(w):
                a = self.city_squares[w]
                return (a[0] + a[2]) / 2, (a[1] + a[3]) / 2
            cx, cy = mid(PALACE)
            self._sides = {}
            for w in self.city_squares:
                if self._imperial(w) and w not in (PALACE, UNIVERSITY, PRISON):
                    x, y = mid(w)
                    self._sides[round(math.degrees(math.atan2(y - cy, x - cx)) / 60) % 6] = w
        return self._sides

    def _belongs(self, name, w):
        """Whether an interior is named after city w ("Bruma Mages Guild", "Castle Kvatch Passageway")."""
        return not WILD.search(name) and self.worlds[w].split(",")[0].replace("City of ", "").lower() in name.lower()

    def places(self) -> list[Place]:
        group = set(self.group)
        out: list[Place] = []
        by_target = defaultdict(list)
        for rid, (w, _, pos, dest, _a) in self.doors.items():
            if w in group and dest in self.doors and self.doors[dest][0] is None:
                back = self.doors[dest]
                # where its inner door lets you out; only if that is on this map
                spot = None
                if back[3] in self.doors and self.doors[back[3]][0] in group:
                    a = back[4]
                    spot = ((a[0], a[1], a[2], a[5]), self.doors[back[3]][0])
                by_target[self.cells[back[1]]].append((w, pos, spot))
        settlements = {n.lower() for n, t, *_ in self.markers if t in (CITY, SETTLEMENT)}
        prefixes = Counter(n.split(",")[0].lower() for n in by_target if "," in n)
        for name, doors in sorted(by_target.items()):
            clusters: list[list] = []
            for d in doors:
                for cl in clusters:
                    if cl[0][0] == d[0] and math.dist(cl[0][1][:2], d[1][:2]) < 4096:
                        cl.append(d)
                        break
                else:
                    clusters.append([d])
            p = name.split(",")[0].lower()
            for cl in clusters:
                w = cl[0][0]
                x, y = (sum(d[1][i] for d in cl) / len(cl) for i in (0, 1))
                spots = [d[2] for d in cl if d[2] and d[2][1] == w]
                city = self.city_at(x, y) if w == TAMRIEL else None
                town = w != TAMRIEL or (city is not None and self._belongs(name, city)) or ("," in name and (prefixes[p] >= 5 or p in settlements))
                out.append(Place(name, x, y, "e", w, town, spots[0][0] if spots else None))
        entrances = list(out)

        # named places: the game's own map markers, unless an entrance of that name is right there
        def key(s):
            return re.sub(r"[^a-z]", "", s.lower())
        cities = self._open_cities(entrances)
        for name, kind, w, pos, _ in self.markers:
            if kind == GATE_MARKER or name in SKIP_MARKERS or w != TAMRIEL:
                continue
            # a city has one marker of its own instead of one per gate; Kvatch's stands in the camp far below the city
            if any(key(c.name) == key(name) and math.dist((c.x, c.y), pos[:2]) < 24000 for c in cities):
                continue
            if cities and kind == CITY and name not in OUTSIDE_MARKERS and (c := self.city_at(*pos[:2])) and self._belongs(name, c):
                continue
            near = [e for e in entrances if math.dist((e.x, e.y), pos[:2]) < 6000]
            if any(key(e.name) == key(name) for e in near):
                continue
            out.append(Place(name, pos[0], pos[1], "l", w, False, self._stand(pos, near)))
        out += cities
        # the same for cities that are worlds of their own: one marker each, arriving just inside a gate
        for w in self.group[1:]:
            inside = [e for e in entrances if e.world == w]
            gates = [(d[4], d[2]) for d in self._gates_into(w)]
            if not inside or not gates:
                continue
            x, y = (sum(getattr(e, a) for e in inside) / len(inside) for a in ("x", "y"))
            a = min(gates, key=lambda g: math.dist(g[0][:2], (x, y)))[0]
            out.append(Place(self.city_name(w), x, y, "l", w, False, (a[0], a[1], a[2], a[5])))
        # one dot per name: a city and its marker (Kvatch), or two worlds of one city
        seen, unique = {}, []
        for p in out:
            k = (key(p.name), p.kind)
            if p.kind == "l" and k in seen and math.dist((p.x, p.y), (seen[k].x, seen[k].y)) < 16000:
                if p.world != TAMRIEL and seen[k].world == TAMRIEL:
                    seen[k].__dict__.update(p.__dict__)
                continue
            seen[k] = p
            unique.append(p)
        return unique

    def _open_cities(self, entrances) -> list[Place]:
        """One place for each city that stands in the province: in the middle of its
        buildings, arriving at one of its gates."""
        groups = defaultdict(set)                  # Kvatch used to be three worlds
        for w in self.city_squares:
            groups[self.city_name(w)].add(w)
        ways = [(d[2], d[4]) for d in self.doors.values()
                if d[0] == TAMRIEL and d[3] in self.doors and self.doors[d[3]][0] == TAMRIEL]
        out = []
        for name, ws in sorted(groups.items()):
            w = min(ws)
            inside = [e for e in entrances if e.world == TAMRIEL and self.city_at(e.x, e.y) in ws and self._belongs(e.name, w)]
            if not inside:
                continue
            x, y = (sum(getattr(e, a) for e in inside) / len(inside) for a in ("x", "y"))
            middle = lambda p: math.dist(p[:2], (x, y))
            # doors through the city wall, else the game's markers at the gates, else a building's door
            spots = [(a[0], a[1], a[2], a[5]) for p, a in ways
                     if self.city_at(*a[:2]) in ws and (self.city_at(*p[:2]) not in ws or middle(p) > middle(a))]
            if not spots:
                marks = [(n, (p[0], p[1], p[2], p[5])) for n, kind, mw, p, _ in self.markers
                         if mw == TAMRIEL and kind == CITY and self.city_at(*p[:2]) in ws
                         and self._belongs(n, w) and self._clear(*p[:2])]
                spots = [p for n, p in marks if "castle" not in n.lower()] or [p for _, p in marks]
            spots = spots or [e.arrive for e in inside if e.arrive]
            if not spots:
                continue
            # rather one that looks into the city than at the gate one came through
            spots = [s for s in spots if math.sin(s[3]) * (x - s[0]) + math.cos(s[3]) * (y - s[1]) > 0] or spots
            a = min(spots, key=middle)
            out.append(Place(name, x, y, "l", TAMRIEL, False, a, round(middle(a)) + 300))
        return out

    def _gates_into(self, w):
        """Doors standing in another outdoor world that lead into w: their arrival is in w."""
        for d in self.doors.values():
            if d[0] is not None and d[0] != w and d[3] in self.doors and self.doors[d[3]][0] == w:
                yield d

    def _stand(self, pos, near):
        """Where to arrive at a map marker: the game's own spot, moved clear of the
        trees this mod adds, or the nearest door's arrival if that is close."""
        doors = [e.arrive for e in near if e.arrive and e.world == TAMRIEL and math.dist(e.arrive[:2], pos[:2]) < 1500]
        if doors:
            return min(doors, key=lambda a: math.dist(a[:2], pos[:2]))
        for ring in range(0, 900, 100):
            for k in range(1 if ring == 0 else 12):
                x, y = pos[0] + ring * math.cos(k * math.pi / 6), pos[1] + ring * math.sin(k * math.pi / 6)
                g = self.height(x, y)
                if g is None or not self._clear(x, y):
                    continue
                z = max(pos[2], g) if ring == 0 else g
                if g > self.water_at(x, y) + 8 and self._flat(x, y):
                    return (x, y, z, pos[5])
        return (pos[0], pos[1], max(pos[2], self.height(pos[0], pos[1]) or pos[2]), pos[5])

    def _clear(self, x, y):
        """No tree within a few steps."""
        if not hasattr(self, "_tree_grid"):
            self._tree_grid = defaultdict(list)
            for tx, ty, _ in self.trees:
                self._tree_grid[(int(tx // 512), int(ty // 512))].append((tx, ty))
        gx, gy = int(x // 512), int(y // 512)
        return all(math.dist((x, y), t) > 140 for i in (-1, 0, 1) for j in (-1, 0, 1)
                   for t in self._tree_grid.get((gx + i, gy + j), ()))

    def _flat(self, x, y):
        h = [self.height(x + dx, y + dy) for dx, dy in ((-96, 0), (96, 0), (0, -96), (0, 96))]
        return None not in h and max(h) - min(h) < 140

    def _cell_at(self, x, y):
        if not hasattr(self, "_grid"):
            self._grid = {g: c for c, (g, _) in self.water.items()}
        return self._grid.get((math.floor(x / CELL), math.floor(y / CELL)))

    def water_at(self, x, y):
        c = self._cell_at(x, y)
        return self.water[c][1] if c else 0.0

    def height(self, x, y):
        c = self._cell_at(x, y)
        if c not in self.land:
            return None
        if not hasattr(self, "_heights"):
            self._heights = {}
        if c not in self._heights:
            self._heights[c] = _heights(self.land[c].first().get(b"VHGT"))
        H = self._heights[c]
        if H is None:
            return None
        fx, fy = (x % CELL) / 128, (y % CELL) / 128
        i, j = min(31, int(fx)), min(31, int(fy))
        u, v = fx - i, fy - j
        return float(H[j, i] * (1 - u) * (1 - v) + H[j, i + 1] * u * (1 - v) + H[j + 1, i] * (1 - u) * v + H[j + 1, i + 1] * u * v)

    # ------------------------------------------------------------ ways

    def interiors(self) -> tuple[dict, dict]:
        """(exits, route) like Morrowind's, but an exit also names its world."""
        group = set(self.group)
        exits, into = defaultdict(list), defaultdict(list)
        for _, (w, c, pos, dest, arr) in self.doors.items():
            if w is not None or dest not in self.doors:
                continue
            dw, dc = self.doors[dest][:2]
            here = self.cells[c].lower()
            if dw in group:
                exits[here].append((round(pos[0]), round(pos[1]), round(arr[0]), round(arr[1]), self.group.index(dw) + 1))
            elif dw is None and dc != c:
                into[self.cells[dc].lower()].append((here, pos))
        route, frontier, done = {}, list(exits), set(exits)
        while frontier:
            nxt = []
            for b in frontier:
                for a, p in into.get(b, ()):
                    if a not in done:
                        done.add(a)
                        route[a] = (round(p[0]), round(p[1]), b)
                        nxt.append(a)
            frontier = nxt
        return dict(exits), route

    def gates(self) -> list[tuple]:
        """Ways between worlds, like city gates: (from world, x, y, to world, x, y) as 1-based world numbers."""
        n = {w: i + 1 for i, w in enumerate(self.group)}
        return sorted((n[w], round(p[0]), round(p[1]), n[self.doors[d][0]], round(a[0]), round(a[1]))
                      for w, _, p, d, a in self.doors.values() if w in n and d in self.doors and self.doors[d][0] in n and self.doors[d][0] != w)


def _city_squares(master: Path) -> dict[int, tuple]:
    """Where Cyrodiil 0.7 and later put the cities that used to be worlds of their
    own: {old world: (x0, y0, x1, y1)} in squares of 4096 units. The mod lists them,
    with a margin of two squares, to bring old saves over. Empty for older versions."""
    f = master.parent / "scripts" / "cyrodiil" / "cities.lua"
    if not f.is_file():
        return {}
    found = re.findall(r"\['([0-9a-f]{6})'\]\s*=\s*\{(-?\d+),(-?\d+),(-?\d+),(-?\d+),\s*cell", f.read_text(encoding="utf-8"))
    return {int(w, 16): (int(a) + 2, int(b) + 2, int(c) - 2, int(d) - 2) for w, a, b, c, d in found}


def _blur(a, radius):
    """Gaussian blur of a float array (Pillow only blurs 8-bit images)."""
    r = max(1, int(radius * 3))
    k = np.exp(-0.5 * (np.arange(-r, r + 1) / radius) ** 2).astype(np.float32)
    k /= k.sum()
    for axis in (0, 1):
        pad = [(r, r) if i == axis else (0, 0) for i in (0, 1)]
        p = np.pad(a, pad, mode="edge")
        a = sum(w * (p[i:i + a.shape[0]] if axis == 0 else p[:, i:i + a.shape[1]]) for i, w in enumerate(k))
    return a


def _heights(vhgt):
    if vhgt is None or len(vhgt) < 4 + 33 * 33:
        return None
    d = np.frombuffer(vhgt, np.int8, 33 * 33, 4).reshape(33, 33).astype(np.float32)
    d[:, 0] = struct.unpack_from("<f", vhgt)[0] + np.cumsum(d[:, 0])
    return np.cumsum(d, axis=1) * 8.0


def _decode(rec, colour, road):
    """One LAND record: heights and vertex colours (33x33), ground colour and road share (32x32), south first."""
    h, v = None, np.full((33, 33, 3), 255, np.uint8)
    g = np.zeros((32, 32, 3), np.float32)
    g[:] = colour[0]
    rd = np.zeros((32, 32), np.float32)
    layer = None
    for t, d in rec.subs():
        if t == b"VHGT":
            h = _heights(d)
        elif t == b"VCLR" and len(d) >= 3267:
            v = np.frombuffer(d, np.uint8, 3267).reshape(33, 33, 3)
        elif t in (b"BTXT", b"ATXT"):
            fid, quad = struct.unpack_from("<IB", d)
            q = (slice(16 * (quad >> 1), 16 * (quad >> 1) + 16), slice(16 * (quad & 1), 16 * (quad & 1) + 16))
            if t == b"BTXT":
                g[q] = colour.get(fid, colour[0])
                rd[q] = 1.0 if fid in road else 0.0
            else:
                layer = (fid, q)
        elif t == b"VTXT" and layer:
            fid, q = layer
            e = np.frombuffer(d, np.dtype([("p", "<u2"), ("x", "<u2"), ("o", "<f4")]))
            a = np.zeros(17 * 17, np.float32)
            a[e["p"][e["p"] < 289]] = e["o"][e["p"] < 289]
            a = np.clip(a.reshape(17, 17)[:16, :16], 0, 1)
            g[q] = g[q] * (1 - a[..., None]) + colour.get(fid, colour[0]) * a[..., None]
            rd[q] = rd[q] * (1 - a) + (a if fid in road else 0)
            layer = None
    return h, v, g, rd


def _roads(R, frame):
    """Centre lines of the painted roads, in the renderer's 16-per-8192 squares."""
    f = 2                                                   # 256-unit squares: roads here are narrower
    s = R.reshape(R.shape[0] // f, f, R.shape[1] // f, f).mean(axis=(1, 3)) > 0.42
    k = frame.px / f / render.TEX_PER_CELL
    return [p / k for p in render._road_paths(s)]


def _export(out: Path, land: Land, frame, img, places, log) -> None:
    lua = out / "scripts" / "NGLA" / "lands" / "cyrodiil"
    lua.mkdir(parents=True, exist_ok=True)
    levels = export.write_pyramid(out / "textures" / "NGLA" / "map_cyrodiil", img, frame, empty=VOID_RGB)
    n = {w: i + 1 for i, w in enumerate(land.group)}
    s = export.LOGICAL_PX
    rows = ["-- GENERATED by NGLA's map generator from your own CyrodiilWorld.esm. Do not edit, do not publish.",
            "return {", f"  key = \"cyrodiil\", title = \"Cyrodiil\", master = {lua_str(MASTER)},",
            f"  tileDir = \"textures/NGLA/map_cyrodiil/\",",
            f"  minCellX = {frame.min_x}, maxCellY = {frame.max_y}, cols = {frame.cols}, rows = {frame.rows},",
            f"  pxPerCell = {s}, tileSize = {export.TILE}, mapWidth = {frame.cols * s}, mapHeight = {frame.rows * s},",
            "  oceanColor = {" + ", ".join(f"{v / 255:.3f}" for v in VOID_RGB) + "},",
            "  levels = {",
            *(f"    {{px = {px}, tiles = {{" + ", ".join(f"{{{c},{r}}}" for c, r in t) + "}}," for px, t in levels), "  },",
            "  -- worldspaces on this map: form ID, a cell in it (to travel there), name. The first is the province itself.",
            "  worlds = {",
            *(f"    {{id = 0x{w:06x}, cell = 0x{land.cell_of_world[w]:06x}, name = {lua_str(land.worlds[w])}}}," for w in land.group),
            "  },", "  -- ways between them: from world, x, y, to world, x, y", "  gates = {",
            *("    {" + ",".join(map(str, g)) + "}," for g in land.gates()), "  },",
            "  -- as in generated/data.lua; w = number of the world it stands in (none = 1), r = a city's size", "  locations = {"]
    for p in places:
        parts = [f"n={lua_str(p.name)}", f"x={round(p.x)}", f"y={round(p.y)}", f"k={lua_str(p.kind)}"]
        if p.town:
            parts.append("t=true")
        if p.world != TAMRIEL:
            parts.append(f"w={n[p.world]}")
        if p.reach:
            parts.append(f"r={p.reach}")
        if p.arrive:
            x, y, z, r = p.arrive
            parts.append(f"a={{{x:.1f},{y:.1f},{z + 5:.1f},{r:.3f}}}")
        rows.append("    {" + ", ".join(parts) + "},")
    (lua / "data.lua").write_text("\n".join(rows + ["  },", "}", ""]), encoding="utf-8")
    exits, route = land.interiors()
    rows = ["-- GENERATED by NGLA's map generator from your own CyrodiilWorld.esm. Do not edit, do not publish.",
            "-- as in generated/interiors.lua; an exit's 5th number is the world it leads to, a route's 3rd value the next cell",
            "return {", "  north = {",
            *(f"    [{lua_str(c.lower())}] = {r:.4f}," for c, r in sorted(land.north.items()) if abs(r) > 1e-4), "  },", "  exits = {",
            *(f"    [{lua_str(c)}] = {{" + ", ".join("{%d,%d,%d,%d,%d}" % e for e in v) + "}," for c, v in sorted(exits.items())), "  },",
            "  route = {", *(f"    [{lua_str(c)}] = {{{x},{y},{lua_str(b)}}}," for c, (x, y, b) in sorted(route.items())), "  },", "}", ""]
    (lua / "interiors.lua").write_text("\n".join(rows), encoding="utf-8")
    log(f"Wrote {sum(len(t) for _, t in levels)} map tiles; per level: " + ", ".join(f"{px}px {len(t)}" for px, t in levels))
    log(f"Interior compass data: {len(exits)} cells with outdoor doors, {len(route)} with a route out")


def build(master: Path, vfs, out: Path, log=print, preview: Path | None = None) -> dict:
    t0 = time.time()
    land = Land(master, log)
    frame = land.frame()
    img = land.draw(frame, vfs, log)
    places = land.places()
    kinds = Counter("town" if p.town else p.kind for p in places)
    log(f"Cyrodiil: {kinds['e']} entrances, {kinds['town']} town buildings, {kinds['l']} named places; "
        f"fast travel landings for {sum(p.arrive is not None for p in places)} of {len(places)}")
    _export(out, land, frame, img, places, log)
    if preview:
        preview.mkdir(parents=True, exist_ok=True)
        render.draw_roads(img, frame).save(preview / "cyrodiil.png")
    log(f"Cyrodiil done in {time.time() - t0:.1f}s")
    return {"places": places, "land": land, "frame": frame}
