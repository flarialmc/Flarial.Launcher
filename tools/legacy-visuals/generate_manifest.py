#!/usr/bin/env python3
"""Generate src/Flarial.Runtime/Resources/LegacyVisuals.json for Flarial V3's Legacy Visuals.

The manifest lists paths and SHA-256 hashes only. The launcher downloads each
file at launch from Mojang's vanilla resource packs, as mirrored at a pinned
commit, so no game content is stored in this repository or the launcher.

  --v116     vanilla resource pack 1.16.40 (ZtechNetwork/MCBVanillaResourcePack 9e715f0)
  --v118     vanilla resource pack 1.18.0  (ZtechNetwork/MCBVanillaResourcePack 681c5b1)
  --current  vanilla resource pack the client targets (Mojang/bedrock-samples 8f675ac, resource_pack/)

A file is listed only when the same path exists in the current pack and
differs, so the client replaces files instead of adding new ones. Textures also
need the same image size, because a redrawn model can use a different UV layout.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import struct
from pathlib import Path

SOURCES = {
    "1.16.40": "https://raw.githubusercontent.com/ZtechNetwork/MCBVanillaResourcePack/9e715f08142b972bacfdc2230db1965335ad7b25/",
    "1.18.0": "https://raw.githubusercontent.com/ZtechNetwork/MCBVanillaResourcePack/681c5b1d804c84879775e1341c5a9eec3e0640f4/",
    # Mojang/bedrock-samples v1.26.70.3: the game itself keeps its packs in an archive.
    "current": "https://raw.githubusercontent.com/Mojang/bedrock-samples/8f675ac1018d3c170a8cc1027421275c7867ad2b/resource_pack/",
}

THIRD_PERSON_118 = [
    "animation.humanoid.damage_nearby_mobs", "animation.humanoid.move", "animation.humanoid.riding.legs",
    "animation.humanoid.sneaking", "animation.humanoid.swimming", "animation.player.glide",
    "animation.player.move.legs", "animation.player.move.legs.inverted", "animation.player.move.legs.single",
    "animation.player.move.legs.stationary", "animation.player.riding.legs", "animation.player.sneaking",
    "animation.player.sneaking.inverted", "animation.player.swim", "animation.player.swim.legs",
    "animation.player.swim.legs.single", "animation.player.swim.legs.stationary",
    "animation.player.attack.rotations",
]
FIRST_PERSON_118 = [
    "animation.player.first_person.breathing_bob", "animation.player.first_person.swap_item",
    "animation.shield.wield_off_hand_first_person_blocking", "animation.shield.wield_main_hand_first_person_blocking",
    "animation.bow.wield", "animation.bow.wield_first_person_pull",
]
SWING_116 = ["animation.player.first_person.attack_rotation"]
HAND_BOB_116 = ["animation.player.first_person.walk"]
BASE_POSE = ["animation.player.first_person.base_pose"]
PARTICLES_118 = ["basic_crit", "critical_hit", "totem", "totem_manual", "breaking_item_icon", "breaking_item_terrain"]


def load_json(path: Path) -> dict:
    text = path.read_text(encoding="utf-8-sig")
    text = re.sub(r"(?m)^\s*//.*$", "", text)
    return json.loads(text)


def animation_files(root: Path) -> dict[str, str]:
    found: dict[str, str] = {}
    for path in sorted((root / "animations").glob("*.json")):
        try:
            for identifier in load_json(path).get("animations", {}):
                found.setdefault(identifier, path.relative_to(root).as_posix())
        except (ValueError, UnicodeDecodeError):
            pass
    return found


def image_size(data: bytes, suffix: str):
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return struct.unpack(">II", data[16:24])
    if suffix == ".tga" and len(data) > 18:
        return struct.unpack("<HH", data[12:16])
    return None


def changed_files(old: Path, current: Path, folder: str, same_size: bool) -> list[str]:
    result = []
    for path in sorted((old / folder).rglob("*")):
        if not path.is_file():
            continue
        relative = path.relative_to(old).as_posix()
        now = current / relative
        if not now.is_file():
            continue
        old_bytes, new_bytes = path.read_bytes(), now.read_bytes()
        if old_bytes == new_bytes:
            continue
        if same_size and image_size(old_bytes, path.suffix) != image_size(new_bytes, now.suffix):
            continue
        result.append(relative)
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--v116", type=Path, required=True)
    parser.add_argument("--v118", type=Path, required=True)
    parser.add_argument("--current", type=Path, required=True)
    parser.add_argument("--out", type=Path,
                        default=Path(__file__).resolve().parents[2] / "src/Flarial.Runtime/Resources/LegacyVisuals.json")
    args = parser.parse_args()

    roots = {"1.16.40": args.v116, "1.18.0": args.v118, "current": args.current}
    current = animation_files(args.current)
    located = {version: animation_files(root) for version, root in roots.items()}
    files: dict[tuple[str, str], None] = {}
    features: dict = {}

    def animations(version: str, identifiers: list[str]) -> dict[str, str]:
        picked = {}
        for identifier in identifiers:
            path = located[version].get(identifier)
            if path and identifier in current:
                picked[identifier] = version
                files[(version, path)] = None
        return picked

    def whole(version: str, paths: list[str]) -> list[dict]:
        for path in paths:
            files[(version, path)] = None
        return [{"source": version, "path": path} for path in paths]

    v118 = args.v118
    textures = []
    for folder in ("textures/blocks", "textures/items", "textures/entity"):
        textures += changed_files(v118, args.current, folder, same_size=True)
    particles = [f"particles/{name}.json" for name in PARTICLES_118
                 if (v118 / f"particles/{name}.json").is_file() and (args.current / f"particles/{name}.json").is_file()]
    features["look118"] = {"animations": animations("1.18.0", THIRD_PERSON_118), "files": whole("1.18.0", textures + particles)}

    sky = changed_files(v118, args.current, "fogs", same_size=False)
    sky += [p for p in changed_files(v118, args.current, "textures/environment", same_size=True) if p.endswith("/clouds.png")]
    features["sky118"] = {"animations": {}, "files": whole("1.18.0", sky)}

    features["firstPerson118"] = {"animations": animations("1.18.0", FIRST_PERSON_118), "files": []}
    features["swing116"] = {"animations": animations("1.16.40", SWING_116), "files": []}
    features["handBob116"] = {"animations": animations("1.16.40", HAND_BOB_116) | animations("current", BASE_POSE),
                              "files": []}

    entries = []
    total = 0
    for version, path in sorted(files):
        data = (roots[version] / path).read_bytes()
        total += len(data)
        entries.append({"source": version, "path": path, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()})

    manifest = {"version": 1, "sources": SOURCES, "features": features, "files": entries}
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(manifest, indent=1) + "\n", encoding="utf-8")
    print(f"{len(entries)} files, {total} bytes -> {args.out}")


if __name__ == "__main__":
    main()
