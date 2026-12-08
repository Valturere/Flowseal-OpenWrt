"""Собрать воспроизводимый установочный архив из проверенного комплекта этапа 3."""

import argparse
import gzip
import io
import tarfile
from pathlib import Path

from flowseal_catalog import CORE_RUNTIME, json_bytes, publish
from flowseal_sources import require, sha256
from luci_catalog import compile_lmo

RUNTIME_SHA = "466f9a36a3f8816d8fbaf7c11b2909adce6e6df0c1212e0c4211765125b0cbbe"
TOOLS = ("contract.json", "project.json", "flowseal.uc", "manager.sh", "release.sh", "service-driver.sh",
         "store.sh", "lists.sh", "profiles.sh", "watchdog.sh", "cron-sync.sh", "scheduled.sh", "job.sh", "cutover-init.sh",
         "nft-state.sh", "capture.sh", "rx-gro.sh", "rx-gro-hotplug.sh", "pstore.sh", "boot.sh", "upgrade.sh",
         "release-archive.uc", "bundle-check.uc")


def build(seed):
    source = seed.read_bytes()
    with tarfile.open(fileobj=io.BytesIO(source), mode="r:gz") as archive:
        files = {item.name: archive.extractfile(item).read() for item in archive
                 if item.name.startswith(("common/", "init.d/", "ipset/", "seed/"))}
    require(sha256(json_bytes({name: sha256(value) for name, value in files.items()})) == RUNTIME_SHA,
            "SHA-256 исходных файлов среды не совпадает")
    scripts = Path(__file__).parent
    app = scripts / "flowseal-openwrt"
    for name in TOOLS:
        files[f"flowseal/{name}"] = (app / name).read_bytes().replace(b"\r\n", b"\n")
    root = scripts.parent
    files["flowseal/licenses/Flowseal-OpenWrt-LICENSE.txt"] = (root / "LICENSE").read_bytes()
    files["flowseal/licenses/THIRD_PARTY_NOTICES.md"] = (root / "THIRD_PARTY_NOTICES.md").read_bytes()
    for path in (root / "licenses").iterdir():
        if path.is_file():
            files[f"flowseal/licenses/{path.name}"] = path.read_bytes()
    files["flowseal/flowseal-validate.awk"] = (scripts / "flowseal-validate.awk").read_bytes().replace(b"\r\n", b"\n")
    files["install.sh"] = (app / "install.sh").read_bytes().replace(b"\r\n", b"\n")
    for item in (app / "luci").rglob("*"):
        if item.is_file():
            files[item.relative_to(app).as_posix()] = item.read_bytes().replace(b"\r\n", b"\n")
    rpc = "luci/usr/libexec/rpcd/flowseal"
    files[rpc] = (app / "flowseal-rpc.uc").read_bytes().replace(b"\r\n", b"\n")
    files["luci/usr/lib/lua/luci/i18n/flowseal.ru.lmo"] = compile_lmo(app / "po/ru/flowseal.po")
    files["manifest.json"] = json_bytes({
        "format": 1, "architecture": "aarch64_cortex-a53", "runtime_sha256": RUNTIME_SHA,
        "files": {name: {"sha256": sha256(contents), "bytes": len(contents)}
                  for name, contents in sorted(files.items())},
    })
    output = io.BytesIO()
    with gzip.GzipFile(fileobj=output, mode="wb", mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as tgz:
            for name, contents in sorted(files.items()):
                item = tarfile.TarInfo(name)
                item.mode = 0o755 if name in (*CORE_RUNTIME, rpc) or name.endswith((".sh", "/nfqws2")) else 0o644
                item.size = len(contents)
                tgz.addfile(item, io.BytesIO(contents))
    return output.getvalue(), sum(map(len, files.values())), len(files)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("seed", type=Path)
    cli.add_argument("output", type=Path)
    opts = cli.parse_args()
    data, size, count = build(opts.seed)
    publish(opts.output, data)
    print(f"{count} paths, {size} logical bytes, {len(data)} compressed bytes, SHA-256 {sha256(data)}")
