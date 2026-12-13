"""Generate deterministic uncompressed RGGB DNG, with known normalized signal."""
import argparse
import hashlib
import math
import pathlib
import struct

NAMES = """Acros 100
Agfa Vista 200
Astia 100F
Early iPhone
Ektachrome 100VS
Ektar 100
HP5 Plus 400
Kodachrome 64
Portra 160
Portra 400
Portra 800
Pro 400H
Provia 100F
Reala 100
Superia 400
Tri-X 400
Velvia 50""".splitlines()


def verify():
    folder = pathlib.Path("LUTs")
    assert sorted(p.stem for p in folder.glob("*.cube")) == sorted(NAMES)
    manifest = dict(line.strip().split("  ", 1) for line in pathlib.Path(
        "Tools/imaging-tests/luts.sha256").read_text().splitlines())
    assert len(manifest) == len(NAMES)
    for filename in sorted(folder.glob("*.cube")):
        data = filename.read_bytes()
        assert manifest[hashlib.sha256(data).hexdigest()] == str(filename)
        dim = 0
        count = 0
        for row in data.decode("utf-8").splitlines():
            fields = row.split("#", 1)[0].split()
            if not fields:
                continue
            if fields[0] == "LUT_3D_SIZE":
                dim = int(fields[1])
            elif fields[0] not in {"TITLE", "DOMAIN_MIN", "DOMAIN_MAX"}:
                assert len(fields) == 3 and all(math.isfinite(float(x)) for x in fields)
                count += 1
        assert dim in {33, 64} and count == dim ** 3, filename
        print(f"{filename.name}: {dim}³, {count:,} rows, SHA-256 matches")


def fixture(path, patches):
    width, height = 1536, 1152
    tags = {}

    def add(key, kind, values):
        codes = {1: "B", 3: "H", 4: "I", 5: "II", 10: "ii"}
        packed = values if kind == 2 else struct.pack("<" + codes[kind] * len(values),
                     *(item for pair in values for item in pair)) if kind in (5, 10) else struct.pack(
                         "<" + codes[kind] * len(values), *values)
        tags[key] = kind, len(values), packed

    add(254, 4, [0])
    add(256, 4, [width]); add(257, 4, [height])
    add(258, 3, [16]); add(259, 3, [1]); add(262, 3, [32803])
    add(271, 2, b"ZeroSharp Lab\0"); add(272, 2, b"Synthetic RGGB\0")
    add(273, 4, [0]); add(274, 3, [1]); add(277, 3, [1])
    add(278, 4, [height]); add(279, 4, [width * height * 2]); add(284, 3, [1])
    add(33421, 3, [2, 2]); add(33422, 1, [0, 1, 1, 2])
    add(50706, 1, [1, 4, 0, 0]); add(50707, 1, [1, 3, 0, 0])
    add(50708, 2, b"ZeroSharp Synthetic RGGB\0")
    add(50710, 1, [0, 1, 2]); add(50711, 3, [1])
    add(50713, 3, [1, 1]); add(50714, 4, [64]); add(50717, 4, [4095])
    add(50719, 4, [0, 0]); add(50720, 4, [width, height])
    add(50721, 10, [(i, 10000) for i in [32405, -15371, -4985,
                                          -9693, 18760, 416, 557, -2040, 10572]])
    add(50728, 5, [(1, 1)] * 3); add(50730, 10, [(0, 1)]); add(50778, 3, [21])
    add(50829, 4, [0, 0, height, width])
    end = 8 + 2 + 12 * len(tags) + 4
    offsets = {}
    free = end
    for key, (_, _, data) in sorted(tags.items()):
        if len(data) > 4:
            offsets[key] = free
            free += (len(data) + 1) // 2 * 2
    add(273, 4, [free])
    output = bytearray(b"II" + struct.pack("<HIH", 42, 8, len(tags)))
    for key, (kind, count, data) in sorted(tags.items()):
        output += struct.pack("<HHI", key, kind, count)
        output += struct.pack("<I", offsets[key]) if key in offsets else data.ljust(4, b"\0")
    output += b"\0" * 4
    for key, offset in offsets.items():
        output += b"\0" * (offset - len(output)) + tags[key][2]
    output += b"\0" * (free - len(output))
    even_rows, odd_rows = bytearray(), bytearray()
    for x in range(width):
        rgb = patches[min(len(patches) - 1, x * len(patches) // width)]
        even_rows += struct.pack("<H", round(64 + 4031 * rgb[x % 2]))
        odd_rows += struct.pack("<H", round(64 + 4031 * rgb[1 + x % 2]))
    output += (even_rows + odd_rows) * (height // 2)
    path.write_bytes(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", nargs="?", type=pathlib.Path)
    parser.add_argument("--verify-luts", action="store_true")
    args = parser.parse_args()
    if args.verify_luts:
        verify()
    if args.directory:
        args.directory.mkdir(parents=True, exist_ok=True)
        fixture(args.directory / "steps.dng", [(x, x, x) for x in (0.02, 0.09, 0.18, 0.38, 0.68, 0.92)])
        fixture(args.directory / "color.dng", [(0.6, 0.15, 0.08), (0.11, 0.42, 0.13), (0.12, 0.24, 0.62)])
        fixture(args.directory / "mixed-light.dng", [(0.30, 0.2, 0.07), (0.60, 0.4, 0.14),
                  (0.18, 0.18, 0.18), (0.11, 0.2, 0.37), (0.22, 0.4, 0.74), (0.82, 0.82, 0.82)])
        fixture(args.directory / "backlit.dng", [(0.97, 0.94, 0.88), (0.82, 0.82, 0.82),
                  (0.02, 0.018, 0.015), (0.12, 0.08, 0.06), (0.74, 0.74, 0.74), (0.96, 0.96, 0.96)])
        fixture(args.directory / "night.dng", [(0.006, 0.006, 0.009), (0.022, 0.015, 0.011),
                  (0.045, 0.038, 0.03), (0.97, 0.62, 0.16), (0.016, 0.018, 0.024), (0.08, 0.07, 0.06)])
        fixture(args.directory / "high-key.dng", [(x, x, x) for x in (0.58, 0.66, 0.74, 0.82, 0.9, 0.98)])
