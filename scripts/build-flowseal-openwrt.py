"""Подготовить начальный автономный комплект для лаборатории OpenWrt."""

import argparse
import gzip
import io
import tarfile
from pathlib import Path

from flowseal_catalog import CORE_RUNTIME, json_bytes, publish, read_catalog
from flowseal_sources import archive_files, require, sha256

INSERT_BOOT = b'''if [ -f "$ZAPRET_BASE/managed-runtime-enabled" ]; then
	case "$action" in
		start|boot|restart|reload)
			[ "$FLOWSEAL_INTERNAL_START" = 1 ] || "$ZAPRET_BASE/flowseal/manager.sh" before-start || exit 1
			;;
	esac
	ZAPRET_CONFIG="$ZAPRET_BASE/managed/active/config"
fi
'''


def build(seed_path):
    read_catalog(seed_path)
    seed_data = seed_path.read_bytes()
    seed = archive_files(seed_data, fake_links=True)
    files = {path: seed[path] for path in CORE_RUNTIME}
    init = "init.d/openwrt/zapret2"
    anchor = b'. "$ZAPRET_BASE/init.d/openwrt/functions"'
    require(files[init].count(anchor) == 1, "Неожиданный init Zapret2")
    files[init] = files[init].replace(anchor, INSERT_BOOT + anchor)
    marker = b'\tprocd_set_param pidfile $PIDDIR/${DAEMONBASE}_$1.pid'
    require(files[init].count(marker) == 1, "Неожиданный блок procd")
    files[init] = files[init].replace(marker, marker +
                                    b'\n\t[ -z "$FLOWSEAL_ARGSFILE" ] || procd_set_param respawn 60 5 3')
    for path, data in seed.items():
        if (path in ("catalog.json", "nfq2/nfqws2")
                or path.startswith(("lua/", "bin/", "licenses/"))
                or (path.startswith("ipset/") and path.endswith(".txt"))):
            files["seed/" + path] = data
    scripts = Path(__file__).parent
    for name in ("contract.json", "flowseal.uc", "manager.sh", "release.sh", "service-driver.sh",
                 "store.sh", "lists.sh"):
        files["flowseal/" + name] = (scripts / "flowseal-openwrt" / name).read_bytes().replace(b"\r\n", b"\n")
    files["flowseal/flowseal-validate.awk"] = (scripts / "flowseal-validate.awk").read_bytes().replace(b"\r\n", b"\n")
    files["manifest.json"] = json_bytes({
        "format": 1, "seed_sha256": sha256(seed_data),
        "files": {name: {"sha256": sha256(content), "bytes": len(content)} for name, content in sorted(files.items())},
    })
    output = io.BytesIO()
    blobs = {}
    with gzip.GzipFile(fileobj=output, mode="wb", mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            for name, content in sorted(files.items()):
                item = tarfile.TarInfo(name)
                item.mode = 0o755 if name in CORE_RUNTIME or name.endswith((".sh", "/nfqws2")) else 0o644
                if name.startswith("seed/bin/"):
                    alias = blobs.setdefault(content, name)
                    if alias != name:
                        item.type, item.linkname = tarfile.LNKTYPE, alias
                        tar.addfile(item)
                        continue
                item.size = len(content)
                tar.addfile(item, io.BytesIO(content))
    return output.getvalue(), sum(map(len, files.values())), len(files)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("seed", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    data, size, count = build(args.seed)
    publish(args.output, data)
    print(f"{count} paths, {size} logical bytes, {len(data)} compressed bytes, SHA-256 {sha256(data)}")
