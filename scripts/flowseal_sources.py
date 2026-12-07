"""Проверенные исходные материалы для подготовки каталога на ПК."""

import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import tarfile
from pathlib import Path, PurePosixPath
from urllib.request import Request, urlopen

FLOWSEAL = "Flowseal/zapret-discord-youtube"
ZAPRET2 = "bol-van/zapret2"
CORE_TAG = "v1.0.8"
CORE_COMMIT = "93fbe9af8110107f44b70dba1ee956a0902f65b6"
CORE_ARCHIVE_SHA = "b3bda750758816f3d31147cdda3226321e5caf8d8ec7e23ae06c5ea96db4e43b"
CORE_BIN_SHA = "46d2dc2ddb20d103a3675727531068e7c98f637ae69add5ff4d9b0df04915fea"
CORE_LUA_COMPAT = 6
LUAJIT_COMMIT = "dcc9c9ee67e1a5d3d636bd7745e95ddb4a1c70bc"
LUAJIT_LICENSE_SHA = "36b00e5abea3e5f61725c6d825df14ae77af9fc9b36118d19de46d719d094f91"
FLOWSEAL_200 = "7c8937de28e0cf6534e565f2ee3820450018e7f0"
FLOWSEAL_200_SHA = "9227bf569827cb7deb9b36a0fcc63f1616539d252b3e18d1a1307e9c3f2366e3"
LISTS = {
    "lists/list-general.txt": "flowseal-general.txt",
    "lists/list-google.txt": "flowseal-google.txt",
    "lists/list-exclude.txt": "flowseal-exclude.txt",
    ".service/ipset-service.txt": "flowseal-ip4.txt",
    "lists/ipset-exclude.txt": "flowseal-ip-exclude4.txt",
}


class CatalogError(ValueError):
    pass


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def require(condition, reason):
    if not condition:
        raise CatalogError(reason)


def request(url, limit=8 << 20):
    req = Request(url, headers={"User-Agent": "openwrt-flowseal-catalog"})
    with urlopen(req, timeout=30) as response:
        data = response.read(limit + 1)
    require(len(data) <= limit, f"Превышен размер источника {url}")
    return data


def api(repo, path):
    return json.loads(request(f"https://api.github.com/repos/{repo}/{path}"))


def official_release(repo, tag, asset_name):
    release = api(repo, f"releases/tags/{tag}")
    require(release["tag_name"] == tag and not release["prerelease"] and not release["draft"],
            f"{repo} {tag}: требуется стабильный релиз")
    asset = next((a for a in release["assets"] if a["name"] == asset_name), None)
    digest = asset.get("digest") if asset else None
    require(re.fullmatch(r"sha256:[a-f0-9]{64}", digest or ""),
            f"{repo} {tag}: отсутствует SHA-256 официального архива")
    commit = api(repo, f"commits/{tag}")["sha"]
    require(re.fullmatch(r"[a-f0-9]{40}", commit), f"{repo} {tag}: недопустимый commit")
    return {"repository": repo, "tag": tag, "commit": commit, "archive": asset_name,
            "sha256": digest.removeprefix("sha256:")}


def verified_archive(cache, release):
    asset = release["archive"]
    path = cache / asset
    if path.exists():
        require(path.stat().st_size <= 16 << 20, f"Слишком большой архив {asset}")
        data = path.read_bytes()
    else:
        url = f'https://github.com/{release["repository"]}/releases/download/{release["tag"]}/{asset}'
        data = request(url, 16 << 20)
    require(sha256(data) == release["sha256"], f"SHA-256 архива {asset} не совпадает")
    if not path.exists():
        path.write_bytes(data)
    return archive_files(data, strip_root=True)


def archive_files(data, *, strip_root=False, fake_links=False):
    """Читать только обычные файлы в память, без извлечения архивных путей."""
    files = {}
    roots = set()
    total = 0
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        for member in archive:
            parts = PurePosixPath(member.name).parts
            require(parts and not member.name.startswith("/") and "\\" not in member.name
                    and ".." not in parts, "Недопустимый путь внутри архива")
            roots.add(parts[0])
            if member.isdir():
                continue
            name = "/".join(parts[1:] if strip_root else parts)
            total += member.size
            require(name and name not in files and total <= 40 << 20 and len(files) < 2048,
                    f"Дубликат или превышен лимит архива {member.name}")
            if member.isfile():
                files[name] = archive.extractfile(member).read()
            else:
                target = member.linkname
                require(fake_links and member.islnk() and member.size == 0 and target in files
                        and all(re.fullmatch(r"bin/[A-Za-z0-9_.-]+\.bin", p) for p in (name, target)),
                        f"Недопустимая ссылка в архиве {member.name}")
                files[name] = files[target]
    require(not strip_root or len(roots) == 1, "Ожидается один корень релизного архива")
    return files


def pinned_blob(cache, repo, commit, path, tree):
    git_hash = tree[path]["sha"]
    key = f"{commit}-{Path(path).name}"
    destination = cache / key
    data = (destination.read_bytes() if destination.exists()
            else request(f"https://raw.githubusercontent.com/{repo}/{commit}/{path}", 2 << 20))
    require(hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest() == git_hash,
            f"Git blob не совпадает для {path}")
    if not destination.exists():
        destination.write_bytes(data)
    return data


def release_tree(repo, commit):
    tree = api(repo, f"git/trees/{commit}?recursive=1")
    require(not tree.get("truncated"), f"GitHub вернул неполное дерево {commit}")
    return {entry["path"]: entry for entry in tree["tree"] if entry["type"] == "blob"}


def normalized_lists(lists):
    awk = shutil.which("awk")
    if awk is None and (git := shutil.which("git")):
        candidate = Path(git).parent.parent / "usr/bin/awk.exe"
        awk = str(candidate) if candidate.is_file() else None
    require(awk, "Для проверки списков на ПК нужен awk (в Windows входит в Git for Windows)")
    validator = Path(__file__).with_name("flowseal-validate.awk")
    validated = {}
    for name, data in lists.items():
        require(0 < len(data) <= 2 << 20, f"Недопустимый размер списка {name}")
        mode = "ip4" if name.startswith("flowseal-ip") else "host"
        result = subprocess.run([awk, "-v", f"MODE={mode}", "-f", str(validator)], input=data,
                                capture_output=True, timeout=15, env={**os.environ, "LC_ALL": "C"})
        require(result.returncode == 0 and result.stdout, f"Некорректный список {name}")
        validated[name] = b"\n".join(sorted(set(result.stdout.splitlines()))) + b"\n"
    return validated


def load_sources(cache, tag):
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", tag), "Ожидается тег формата 2.0.0")
    cache.mkdir(parents=True, exist_ok=True)
    flow = official_release(FLOWSEAL, tag, f"zapret-discord-youtube-{tag}.tar.gz")
    if tag == "2.0.0":
        require((flow["commit"], flow["sha256"]) == (FLOWSEAL_200, FLOWSEAL_200_SHA),
                "Координаты проверенного Flowseal 2.0.0 изменились")
    core = official_release(ZAPRET2, CORE_TAG, f"zapret2-{CORE_TAG}-openwrt-embedded.tar.gz")
    require((core["commit"], core["sha256"]) == (CORE_COMMIT, CORE_ARCHIVE_SHA),
            "Координаты проверенного Zapret2 изменились")
    flow_files = verified_archive(cache, flow)
    core_files = verified_archive(cache, core)
    flow_tree = release_tree(FLOWSEAL, flow["commit"])
    core_tree = release_tree(ZAPRET2, CORE_COMMIT)
    expected_bats = {name for name in flow_tree if name.lower().endswith(".bat") and "/" not in name}
    archive_bats = {name for name in flow_files if name.lower().endswith(".bat") and "/" not in name}
    require(expected_bats == archive_bats and "service.bat" in archive_bats,
            "BAT в архиве и дереве официального релиза различаются")
    lists = normalized_lists({
        target: pinned_blob(cache, FLOWSEAL, flow["commit"], source, flow_tree)
        for source, target in LISTS.items()
    })
    licenses = {
        "licenses/Flowseal-LICENSE.txt": pinned_blob(cache, FLOWSEAL, flow["commit"], "LICENSE.txt", flow_tree),
        "licenses/Zapret2-LICENSE.txt": pinned_blob(cache, ZAPRET2, CORE_COMMIT, "docs/LICENSE.txt", core_tree),
    }
    copyright_path = cache / f"{LUAJIT_COMMIT}-COPYRIGHT"
    copyright_data = (copyright_path.read_bytes() if copyright_path.exists() else
                      request(f"https://raw.githubusercontent.com/openresty/luajit2/{LUAJIT_COMMIT}/COPYRIGHT"))
    require(sha256(copyright_data) == LUAJIT_LICENSE_SHA, "SHA-256 лицензии LuaJIT не совпадает")
    if not copyright_path.exists():
        copyright_path.write_bytes(copyright_data)
    licenses["licenses/LuaJIT-COPYRIGHT"] = copyright_data
    return flow, core, flow_files, core_files, lists, licenses
