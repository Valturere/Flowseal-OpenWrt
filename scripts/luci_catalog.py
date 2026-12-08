"""Compile this project's singular gettext entries to the native LuCI LMO format."""

import json
import struct
from pathlib import Path


MASK = 0xFFFFFFFF


def sfh(data):
    """SuperFastHash by Paul Hsieh, as used for keys by LuCI."""
    value = len(data)
    remaining = len(data) % 4
    bulk = len(data) - remaining
    for low, high in struct.iter_unpack("<HH", data[:bulk]):
        value = (value + low) & MASK
        upper = (high << 11) ^ value
        value = ((value << 16) ^ upper) & MASK
        value = (value + (value >> 11)) & MASK

    tail = data[bulk:]
    if remaining >= 2:
        value = (value + int.from_bytes(tail[:2], "little")) & MASK
    if remaining == 3:
        last = int.from_bytes(tail[2:], "little", signed=True)
        value = (value ^ (value << 16) ^ (last << 18)) & MASK
        value = (value + (value >> 11)) & MASK
    elif remaining == 2:
        value = (value ^ (value << 11)) & MASK
        value = (value + (value >> 17)) & MASK
    elif remaining == 1:
        value = (value + int.from_bytes(tail, "little", signed=True)) & MASK
        value = (value ^ (value << 10)) & MASK
        value = (value + (value >> 1)) & MASK

    for left, right in ((3, 5), (4, 17), (25, 6)):
        value = (value ^ (value << left)) & MASK
        value = (value + (value >> right)) & MASK
    return value


def translation_pairs(path: Path):
    key = None
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("msgid "):
            key = json.loads(line[6:])
        elif line.startswith("msgstr ") and key:
            yield key, json.loads(line[7:])
            key = None


def compile_lmo(path: Path):
    # Native po2lmo stores the translation strings, an ordered index, and its offset.
    # https://github.com/openwrt/luci/tree/openwrt-25.12/modules/luci-base/src
    contents = bytearray()
    entries = {}
    for key, translation in translation_pairs(path):
        key_id = sfh(b" ".join(key.encode("utf-8").split()))
        if key_id in entries:
            raise ValueError(f"Duplicate LuCI translation key: {key}")
        encoded = translation.encode("utf-8")
        entries[key_id] = (key_id, 1, len(contents), len(encoded))
        contents.extend(encoded)
        contents.extend(b"\0" * (-len(encoded) % 4))

    offset = len(contents)
    for key_id in sorted(entries):
        contents.extend(struct.pack(">IIII", *entries[key_id]))
    contents.extend(struct.pack(">I", offset))
    return bytes(contents)
