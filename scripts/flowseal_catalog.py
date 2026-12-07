"""Подготовить каталог Flowseal для штатной интеграции Zapret2 с OpenWrt."""

import argparse
import gzip
import io
import json
import re
import shlex
import sys
import tarfile
import tempfile
from pathlib import Path

from flowseal_sources import (
    CORE_BIN_SHA, CORE_LUA_COMPAT, LISTS, LUAJIT_COMMIT, CatalogError, archive_files, load_sources,
    require, sha256,
)

BASE = "/opt/zapret2"
SCHEMA = 1
WS_MODES = ("disabled", "ws-disorder", "ws-disorder2", "ws-fake")
GAME_MODES = ("disabled", "all", "tcp", "udp")
IPSET_MODES = ("loaded", "none", "any")
OPTIONS = {
    "blob", "filter-l7", "filter-tcp", "filter-udp", "hostlist", "hostlist-domains",
    "hostlist-exclude", "hostlist-exclude-domains", "import", "in-range", "ipcache-hostname",
    "ipcache-lifetime", "ipset", "ipset-exclude", "lua-desync", "lua-init", "name", "new",
    "out-range", "payload", "template", "wf-tcp-empty", "wf-tcp-out", "wf-udp-out",
}
LUA_ACTIONS = {
    "fake": "blob ip_id payload repeats tcp_ack tcp_seq tcp_ts tcp_ts_up tls_mod",
    "fakedsplit": "ip_id nofake4 payload pos repeats seqovl tcp_ack tcp_seq tcp_ts tcp_ts_up",
    "hostfakesplit": "host ip_id midhost repeats tcp_md5 tcp_ts",
    "multidisorder": "ip_id payload pos",
    "multisplit": "ip_id payload pos seqovl seqovl_pattern",
    "quic_upgrade": "",
    "send": "dir ip_id repeats",
    "syndata": "",
    "udplen": "increment max min pattern",
    "wssize": "wsize scale",
    "wssize_compensate": "",
    "wssize_first_retry": "",
}
FILTER_L7 = {"discord", "stun", "quic", "unknown"}
PAYLOADS = {"all", "discord_ip_discovery", "http_req", "quic_initial", "stun", "tls_client_hello", "unknown"}
PREAMBLE = {
    "@echo off", "chcp 65001 > nul", 'cd /d "%~dp0"', "cd /d %bin%", "echo:",
    "call service.bat status_zapret", "call service.bat check_updates",
    "call service.bat load_game_filter", "call service.bat load_youtube_ws",
    "call service.bat load_user_lists",
    'set "bin=%~dp0bin\\"', 'set "lists=%~dp0lists\\"', 'set "lua=%~dp0lua\\"',
}
START = re.compile(r'^start\s+"zapret: %~n0"\s+/min\s+"%BIN%winws2\.exe"\s+(.+)$', re.I)
IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_.-]*")
SAFE_VALUE = re.compile(r"[A-Za-z0-9_.,:/=@()+\-]+")
LABEL = re.compile(r"[A-Za-z0-9_ .-]{1,80}")
PATH_OPTIONS = {"hostlist", "hostlist-exclude", "ipset", "ipset-exclude"}
LIST_NAMES = {
    "list-general.txt": LISTS["lists/list-general.txt"],
    "list-google.txt": LISTS["lists/list-google.txt"],
    "list-exclude.txt": LISTS["lists/list-exclude.txt"],
    "ipset-exclude.txt": LISTS["lists/ipset-exclude.txt"],
    "list-general-user.txt": "zapret-hosts-user.txt",
    "list-exclude-user.txt": "zapret-hosts-user-exclude.txt",
    "ipset-exclude-user.txt": "zapret-ip-user-exclude.txt",
}
CUSTOM_LISTS = (
    "zapret-hosts-user.txt", "zapret-hosts-google.txt",
    "zapret-hosts-user-exclude.txt", "zapret-ip-user-exclude.txt",
)
GAME_TCP = "%GameFilterTCP%"
GAME_UDP = "%GameFilterUDP%"
WS_OPTIONS = "%YoutubeWSOptions%"
WS_PROFILE = "%YoutubeWSProfile%"
IPSET_TOKEN = "{flowseal-ipset}"
INLINE_LUA = "zero256=string.rep(string.char(0),256)"

# Проверяются только секции service.bat, задающие семантику режимов в адаптере.
# Изменение управляющей логики требует явной поддержки новой формы.
SERVICE_CONTRACT = {
    "load_user_lists": "0a209c8f1f1384e6cc2f32923f30e66473edee56027074f6572b804e87520fff",
    "game_switch_status": "9dec7eb550b82af97ef985548b030bdf9bda1e7e6b4da499b86d28e50b8bd6e7",
    "validate_game_filter_range": "9ad87a299b5d08181f22f77231311a3a802062078c0a529713c84f532459f0d4",
    "youtube_ws_status": "ba705b42dc47e3d2d0c8a73b5cf7023028070842438a5beea97e42d9d6441ac1",
    "youtube_ws_mode": "baebd0eb1dce229727d67474f56dd07f0d010e600102ecff7b2634f8d117319f",
    "ipset_switch_status": "ae461593ee2515ad484f8519dbd4e1d20ea5e171aa805d531e9030de67b4ee96",
    "ipset_switch": "1e8f39cf8f8815f82ab91d1253d8bc481e7f587508e96b126faf581944495fac",
}
CORE_RUNTIME = (
    "common/base.sh", "common/custom.sh", "common/fwtype.sh", "common/ipt.sh",
    "common/linux_daemons.sh", "common/linux_fw.sh", "common/linux_iphelper.sh",
    "common/list.sh", "common/nft.sh", "init.d/openwrt/90-zapret2",
    "init.d/openwrt/firewall.zapret2", "init.d/openwrt/functions",
    "init.d/openwrt/zapret2", "ipset/create_ipset.sh", "ipset/def.sh",
)


def json_bytes(data):
    return (json.dumps(data, ensure_ascii=False, sort_keys=True, indent=2) + "\n").encode()


def port_list(value):
    require(len(value) <= 180 and re.fullmatch(r"[0-9]+(?:-[0-9]+)?(?:,[0-9]+(?:-[0-9]+)?)*", value),
            f"Недопустимый список портов {value}")
    for port in value.split(","):
        start, _, end = port.partition("-")
        require(1 <= int(start) <= int(end or start) <= 65535, f"Недопустимый диапазон {port}")
    return value


def service_modes(data):
    lines = data.decode("utf-8-sig").splitlines()
    markers = [(i, s[1:]) for i, s in enumerate(lines) if re.fullmatch(r":[a-z_]+", s)]
    markers.append((len(lines), ""))
    sections = {name: "\n".join(lines[i+1:j])
                for (i, name), (j, _) in zip(markers, markers[1:]) if name in SERVICE_CONTRACT}
    for name, digest in SERVICE_CONTRACT.items():
        require(name in sections and sha256(sections[name].encode()) == digest,
                f"Изменилась логика service.bat в секции {name}")
    ws = sections["youtube_ws_status"]
    options = re.search(r'^set "YoutubeWSOptions=(.+)"$', ws, re.M)[1]
    profile = re.search(r'^set "YoutubeWSProfile=(.+)"$', ws, re.M)[1]
    modes = {}
    for row in re.findall(r"^call :youtube_ws_mode (.+)$", ws, re.M):
        mode, *extra = shlex.split(row)
        if mode == "disabled":
            modes[mode] = {"options": [], "profile": []}
            continue
        actions, *global_options = extra
        modes[mode] = {
            "options": shlex.split(options) + global_options,
            "profile": shlex.split(profile.replace("%YoutubeWSActions%", actions)),
        }
    require(tuple(sorted(modes)) == tuple(sorted(WS_MODES)), "Состав режимов YouTube WS изменился")
    game = sections["game_switch_status"]
    default_port = re.search(r'^set "GameFilterTCP=(\d+)"$', game, re.M)[1]
    ranges = {proto.lower(): re.search(rf'^set "GameFilter{proto}Range=(.+)"$', game, re.M)[1]
              for proto in ("TCP", "UDP")}
    none = re.search(r"^[ \t]*echo (\d+\.\d+\.\d+\.\d+/\d+)$", sections["ipset_switch"], re.M)[1]
    return {"ws": modes, "game_disabled": default_port, "game_ranges": ranges, "ipset_none": none}


def bat_args(data):
    """Разобрать один разрешённый блок start и проверить остальной BAT."""
    lines = data.decode("utf-8-sig").splitlines()
    starts = [(i, START.fullmatch(s.strip())) for i, s in enumerate(lines)]
    starts = [(i, m) for i, m in starts if m]
    require(len(starts) == 1, "Ожидается один известный блок запуска winws2")
    index, start = starts[0]
    for raw in lines[:index]:
        line = raw.strip()
        require(not line or line.startswith("::") or line.lower() in PREAMBLE,
                f"Неподдерживаемая строка BAT перед запуском: {line[:100]}")
    launch = [start[1], *[s.strip() for s in lines[index+1:] if s.strip()]]
    require(all(line.endswith("^") for line in launch[:-1]) and not launch[-1].endswith("^"),
            "Неподдерживаемое продолжение строки BAT или команда после запуска")
    command = " ".join(line[:-1].rstrip() for line in launch[:-1]) + " " + launch[-1]
    require(not any(c in command for c in "^\r\n&|<>!;"), "Управляющий символ в блоке запуска BAT")
    argv = shlex.split(command)
    require(argv.count(WS_OPTIONS) == argv.count(WS_PROFILE) == 1,
            "Позиции подстановки YouTube WS не совпадают с поддерживаемой формой")
    return argv


def argument(token):
    name, separator, value = token.partition("=")
    require(name.startswith("--") and name[2:] in OPTIONS, f"Неизвестный параметр {name}")
    require((name == "--new" and not separator) or (name != "--new" and separator and value),
            f"Некорректное значение параметра {name}")
    return name[2:], value


def linux_token(name, value, *, user_google):
    if name in PATH_OPTIONS:
        require(value.startswith("%LISTS%"), f"Неизвестный путь списка {value}")
        source = value.removeprefix("%LISTS%")
        if source == "ipset-all.txt" and name == "ipset":
            return [f"--{name}={IPSET_TOKEN}"]
        require(source in LIST_NAMES, f"Неизвестный список {source}")
        target = LIST_NAMES[source]
        tokens = [f"--{name}={BASE}/ipset/{target}"]
        if user_google and name == "hostlist" and target == "zapret-hosts-user.txt":
            tokens.append(f"--hostlist={BASE}/ipset/zapret-hosts-google.txt")
        return tokens
    if name == "lua-init":
        if value == INLINE_LUA:
            return [f"--lua-init={INLINE_LUA}"]
        lua = re.fullmatch(r"@(?:%LUA%|\.\.\\lua\\)([a-zA-Z0-9_-]+\.lua)", value)
        require(lua, f"Неподдерживаемая инициализация Lua {value}")
        return [f"--lua-init=@{BASE}/lua/{lua[1]}"]
    if name == "new":
        return ["--new"]
    if name == "name":
        require(LABEL.fullmatch(value), f"Недопустимое имя профиля {value}")
        return [f"--name={value}"]
    require(SAFE_VALUE.fullmatch(value), f"Неподдерживаемый аргумент --{name}={value}")
    if name in ("filter-tcp", "filter-udp"):
        port_list(value)
    if name in ("filter-l7", "payload"):
        require(set(value.split(",")) <= (FILTER_L7 if name == "filter-l7" else PAYLOADS),
                f"Непроверенный тип трафика --{name}={value}")
    if name.endswith("-range"):
        require(re.fullmatch(r"a|x|-?[nbsd][0-9]+", value), f"Непроверенный диапазон --{name}={value}")
    if name == "ipcache-hostname":
        require(value in ("0", "1"), "Некорректный ipcache-hostname")
    if name == "ipcache-lifetime":
        require(value.isdecimal() and int(value) <= 2147483647, "Некорректный ipcache-lifetime")
    if name == "lua-desync":
        action, *options = value.split(":")
        require(action in LUA_ACTIONS, f"Неподдерживаемое действие Lua {action}")
        keys = [option.partition("=")[0] for option in options]
        require(set(keys) <= set(LUA_ACTIONS[action].split()) and len(set(keys)) == len(keys),
                f"Неизвестные или повторяющиеся аргументы действия Lua {action}: {keys}")
    return [f"--{name}={value}"]


def render(preset, settings, *, ws="disabled", game="disabled", ipset="loaded",
           game_tcp=None, game_udp=None, user_google=True):
    require(ws in WS_MODES and game in GAME_MODES and ipset in IPSET_MODES, "Неизвестный режим")
    disabled = settings["game_disabled"]
    tcp = port_list(game_tcp or settings["game_ranges"]["tcp"]) if game in ("all", "tcp") else disabled
    udp = port_list(game_udp or settings["game_ranges"]["udp"]) if game in ("all", "udp") else disabled
    args = [f"--chdir={BASE}"]
    capture = {"tcp_empty_windows": False}
    ipset_name = {"loaded": "flowseal-ip4.txt", "none": "flowseal-ipset-none.txt",
                  "any": "flowseal-ipset-any.txt"}[ipset]
    expansion = {WS_OPTIONS: settings["ws"][ws]["options"], WS_PROFILE: settings["ws"][ws]["profile"]}
    for original in preset:
        for token in expansion.get(original, [original]):
            name, value = argument(token)
            if name in ("wf-tcp-out", "wf-udp-out", "filter-tcp", "filter-udp"):
                replacement = (GAME_TCP, tcp) if name.endswith(("tcp", "tcp-out")) else (GAME_UDP, udp)
                value = value.replace(*replacement)
            if name in ("wf-tcp-out", "wf-udp-out"):
                protocol = name.split("-")[1]
                require(protocol not in capture, f"Повторный глобальный фильтр захвата {name}")
                capture[protocol] = port_list(value)
            elif name == "wf-tcp-empty":
                require(value == "1" and not capture["tcp_empty_windows"], "Неизвестная настройка TCP ACK")
                capture["tcp_empty_windows"] = True
            else:
                args.extend(option.replace(IPSET_TOKEN, f"{BASE}/ipset/{ipset_name}")
                            for option in linux_token(name, value, user_google=user_google))
    require(capture.keys() >= {"tcp", "udp"} and capture["tcp_empty_windows"] == (ws != "disabled"),
            "Неполное описание перехвата трафика")
    # WinDivert всегда получает обратные TCP SYN/FIN/RST. Штатный Linux
    # per-direction keepalive включает эти пакеты и дополнительный трафик порта.
    capture["tcp_reply"] = "keepalive"
    capture["udp_reply"] = "0"
    return args, capture


def dependencies(args, flow_files, list_names):
    available = {"fake_default_tls"}  # встроенный blob Linux nfqws2 v1.0.8
    actions, blobs, templates, files = set(), set(), set(), set()
    functions = set()
    for token in args:
        name, _, value = token.partition("=")
        if name == "--lua-init" and value.startswith("@"):
            path = value.removeprefix(f"@{BASE}/")
            source = flow_files[path]
            files.add(path)
            functions.update(re.findall(rb"(?m)^\s*function\s+([A-Za-z0-9_]+)\s*\(", source))
            if path == "lua/blobs.lua":
                table = re.search(rb"(?ms)^local blobs = \{\n(.*?)^\}", source.replace(b"\r\n", b"\n"))
                require(table, "Изменился формат таблицы fake в blobs.lua")
                for row in table[1].splitlines():
                    match = re.fullmatch(rb'\s*([A-Za-z0-9_]+)\s*=\s*"([A-Za-z0-9_.-]+\.bin)",\s*', row)
                    require(match, "Неподдерживаемая запись таблицы fake в blobs.lua")
                    blob, filename = (field.decode() for field in match.groups())
                    require(blob not in available and flow_files.get(f"bin/{filename}"),
                            f"Дубликат или отсутствует fake {filename}")
                    available.add(blob)
                    files.add(f"bin/{filename}")
        elif name == "--lua-init" and value == INLINE_LUA:
            available.add("zero256")
        elif name == "--blob":
            blob, separator, hex_data = value.partition(":")
            require(IDENTIFIER.fullmatch(blob) and separator and re.fullmatch(r"0x(?:[a-fA-F0-9]{2})+", hex_data),
                    f"Неподдерживаемый формат blob {value}")
            available.add(blob)
        elif name == "--lua-desync":
            action, *options = value.split(":")
            actions.add(action.encode())
            blobs.update(arg.partition("=")[2] for arg in options
                         if arg.partition("=")[0] in {"blob", "pattern", "seqovl_pattern"}
                         and not arg.partition("=")[2].startswith("0x")
                         and not arg.partition("=")[2].isdigit())
        elif name in ("--template", "--import"):
            require(IDENTIFIER.fullmatch(value), f"Недопустимое имя шаблона {value}")
            if name == "--template":
                require(value not in templates, f"Повторный шаблон {value}")
                templates.add(value)
            else:
                require(value in templates, f"Шаблон {value} импортирован до определения")
        elif name[2:] in PATH_OPTIONS:
            path = value.removeprefix(f"{BASE}/")
            require(path.startswith("ipset/") and path[6:] in list_names, f"Отсутствует список {path}")
            files.add(path)
    require(actions <= functions, f"Нет Lua-функций {sorted(actions - functions)}")
    require(blobs <= available, f"Нет fake или blob {sorted(blobs - available)}")
    return {"files": sorted(files), "lua_actions": sorted(x.decode() for x in actions),
            "blobs": sorted(blobs)}


def args_file(args):
    # nfqws2 передаёт @файл в wordexp(WRDE_NOCMD).
    return "\n".join(shlex.quote(arg) for arg in [
        "--qnum=300", "--user=daemon", "--fwmark=0x40000000", *args,
    ]) + "\n"


def openwrt_config(capture, *, enabled=False, offload="software"):
    require(offload in ("software", "none", "hardware", "donttouch"), "Неизвестное состояние offload")
    return "\n".join([
        "FWTYPE=nftables", f"NFQWS2_ENABLE={int(enabled)}", f"INIT_APPLY_FW={int(enabled)}",
        "DISABLE_IPV6=1", "DISABLE_CUSTOM=1", "MODE_FILTER=none", "QNUM=300",
        f"FLOWOFFLOAD={offload}", "NFQWS2_OPT=''", f"FLOWSEAL_ARGSFILE={BASE}/active.args",
        "NFQWS2_PORTS_TCP=''", "NFQWS2_PORTS_UDP=''",
        f"NFQWS2_PORTS_TCP_KEEPALIVE='{port_list(capture['tcp'])}'",
        f"NFQWS2_PORTS_UDP_KEEPALIVE='{port_list(capture['udp'])}'",
        f"NFQWS2_TCP_PKT_IN={capture['tcp_reply']}", f"NFQWS2_UDP_PKT_IN={capture['udp_reply']}",
        "",
    ])


def build(flow, core, flow_files, core_files, lists, licenses):
    abi = re.search(rb"(?m)^\s*NFQWS2_COMPAT_VER_REQUIRED\s*=\s*(\d+)\s*$",
                    flow_files["lua/zapret-lib.lua"])
    require(abi and int(abi[1]) == CORE_LUA_COMPAT,
            f"Lua Flowseal требует другой ABI. Подготовленный nfqws2 поддерживает ABI {CORE_LUA_COMPAT}")
    settings = service_modes(flow_files["service.bat"])
    ipsets = {"flowseal-ipset-none.txt": (settings["ipset_none"] + "\n").encode(),
              "flowseal-ipset-any.txt": b""}
    list_names = set(lists) | set(ipsets) | set(CUSTOM_LISTS)
    presets, shared = {}, set()
    batch_files = sorted(n for n in flow_files if n.lower().endswith(".bat") and n != "service.bat")
    require(batch_files, "Официальный архив не содержит стратегий")
    for name in batch_files:
        try:
            require("/" not in name, "Вложенный BAT требует проверки")
            raw = flow_files[name]
            preset = bat_args(raw)
            status = set()
            functions, blobs = set(), set()
            for ws in WS_MODES:
                for game in GAME_MODES:
                    for ipset in IPSET_MODES:
                        args, _ = render(preset, settings, ws=ws, game=game, ipset=ipset)
                        deps = dependencies(args, flow_files, list_names)
                        status.update(deps["files"])
                        functions.update(deps["lua_actions"])
                        blobs.update(deps["blobs"])
            shared.update(path for path in status if not path.startswith("ipset/"))
            presets[Path(name).stem] = {
                "source": name, "sha256": sha256(raw), "argv_windows": preset,
                "dependencies": {"files": sorted(status), "lua_actions": sorted(functions),
                                 "blobs": sorted(blobs)},
            }
        except (CatalogError, ValueError, KeyError) as error:
            raise CatalogError(f"{name}: {error}") from error
    if flow["tag"] == "2.0.0":
        require(len(presets) == 24 and "general" in presets, "В Flowseal 2.0.0 ожидается 24 стратегии")
    binary = core_files["binaries/linux-arm64/nfqws2"]
    require(sha256(binary) == CORE_BIN_SHA, "Неверный ARM64-бинарник nfqws2")
    files = {path: core_files[path] for path in CORE_RUNTIME}
    # @файл сохраняет пробелы в именах профилей и порядок Lua. В штатной
    # ветке procd оставляем исходное разбиение аргументов и Lua-префикс.
    init = "init.d/openwrt/zapret2"
    needle = b'\trun_daemon $1 "$NFQWS2" "$NFQWS2_OPT_BASE $2"'
    require(files[init].count(needle) == 1, "Изменилась интеграция procd Zapret2")
    files[init] = files[init].replace(needle, b'''\tif [ -n "$FLOWSEAL_ARGSFILE" ]; then
\t\t[ -r "$FLOWSEAL_ARGSFILE" ] || return 1
\t\trun_daemon "$1" "$NFQWS2" "@$FLOWSEAL_ARGSFILE"
\telse
\t\trun_daemon $1 "$NFQWS2" "$NFQWS2_OPT_BASE $2"
\tfi''')
    files.update({path: flow_files[path] for path in shared})
    files.update({f"ipset/{name}": data for name, data in (lists | ipsets).items()})
    files.update(licenses)
    catalog = {"schema": SCHEMA, "flowseal": flow, "core": core, "settings": settings, "presets": presets,
               "external_files": [f"ipset/{name}" for name in CUSTOM_LISTS]}
    files["catalog.json"] = json_bytes(catalog)
    files["nfq2/nfqws2"] = binary
    files["init-user-lists"] = Path(__file__).with_name("flowseal-init-user-lists.sh").read_bytes().replace(b"\r\n", b"\n")
    default = presets.get("general", next(iter(presets.values())))
    args, capture = render(default["argv_windows"], settings)
    files["config"] = openwrt_config(capture).encode()
    files["active.args"] = args_file(args).encode()
    files["manifest.json"] = json_bytes({
        "schema": SCHEMA, "flowseal": flow, "core": core, "architecture": "aarch64_cortex-a53",
        "lua_compat_ver": CORE_LUA_COMPAT,
        "luajit": {"repository": "openresty/luajit2", "tag": "v2.1-20250826", "commit": LUAJIT_COMMIT},
        "runtime_dependencies": ["procd", "firewall4", "nftables-json", "kmod-nft-queue", "kmod-nfnetlink-queue"],
        "validation": "static", "preset_count": len(presets), "external_files": catalog["external_files"],
        "files": {name: {"sha256": sha256(data), "bytes": len(data)} for name, data in sorted(files.items())},
    })
    return files


def package(files):
    stream = io.BytesIO()
    executables = set(CORE_RUNTIME) | {"nfq2/nfqws2", "init-user-lists"}
    fake_storage = {}
    with gzip.GzipFile(fileobj=stream, mode="wb", mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            for name, data in sorted(files.items()):
                entry = tarfile.TarInfo(name)
                entry.mode = 0o755 if name in executables else 0o644
                if name.startswith("bin/") and name.endswith(".bin"):
                    first = fake_storage.setdefault(data, name)
                    if first != name:
                        entry.type = tarfile.LNKTYPE
                        entry.linkname = first
                        archive.addfile(entry)
                        continue
                entry.size = len(data)
                archive.addfile(entry, io.BytesIO(data))
    return stream.getvalue()


def read_catalog(path):
    require(path.stat().st_size <= 16 << 20, "Слишком большой комплект")
    files = archive_files(path.read_bytes(), fake_links=True)
    manifest = json.loads(files.pop("manifest.json"))
    require(manifest["schema"] == SCHEMA, "Неизвестный формат manifest")
    require(manifest["files"] == {name: {"sha256": sha256(data), "bytes": len(data)}
                                 for name, data in files.items()}, "Комплект не соответствует manifest")
    return json.loads(files["catalog.json"])


def compare(previous, current):
    old, new = previous["presets"], current["presets"]
    return {
        "added": sorted(new.keys() - old.keys()),
        "removed": sorted(old.keys() - new.keys()),
        "changed": sorted(name for name in new.keys() & old.keys()
                          if new[name]["argv_windows"] != old[name]["argv_windows"]),
        "source_changed": sorted(name for name in new.keys() & old.keys()
                                 if new[name]["sha256"] != old[name]["sha256"]),
        "modes_changed": previous["settings"] != current["settings"],
    }


def publish(path, data):
    if path.exists():
        require(not path.is_symlink() and path.is_file() and path.stat().st_size == len(data)
                and path.read_bytes() == data,
                "Выходной комплект уже существует. Выберите новое имя выпуска")
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temporary:
        name = Path(temporary.name)
        try:
            temporary.write(data)
            temporary.close()
            # Hard link публикует завершённый файл и отказывается затереть имя.
            path.hardlink_to(name)
        finally:
            temporary.close()
            name.unlink()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    prepare = commands.add_parser("build")
    prepare.add_argument("--flowseal", default="2.0.0")
    prepare.add_argument("--cache", type=Path, required=True)
    prepare.add_argument("--output", type=Path, required=True)
    prepare.add_argument("--previous", type=Path)
    compare_parser = commands.add_parser("compare")
    compare_parser.add_argument("previous", type=Path)
    compare_parser.add_argument("current", type=Path)
    generate = commands.add_parser("render")
    generate.add_argument("bundle", type=Path)
    generate.add_argument("preset")
    generate.add_argument("--ws", choices=WS_MODES, default="disabled")
    generate.add_argument("--game", choices=GAME_MODES, default="disabled")
    generate.add_argument("--ipset", choices=IPSET_MODES, default="loaded")
    generate.add_argument("--game-tcp")
    generate.add_argument("--game-udp")
    generate.add_argument("--format", choices=("args", "config", "json"), default="args")
    generate.add_argument("--output", type=Path)
    generate.add_argument("--offload", choices=("software", "none", "hardware", "donttouch"), default="software")
    generate.add_argument("--enable", action="store_true", help="включить службу в конфиге стенда")
    args = parser.parse_args(argv)
    try:
        if args.command == "build":
            files = build(*load_sources(args.cache, args.flowseal))
            data = package(files)
            catalog = json.loads(files["catalog.json"])
            if args.previous:
                print(json.dumps(compare(read_catalog(args.previous), catalog), ensure_ascii=False))
            publish(args.output, data)
            print(f"{len(catalog['presets'])} presets, {len(data)} bytes, SHA-256 {sha256(data)}")
        elif args.command == "compare":
            print(json.dumps(compare(read_catalog(args.previous), read_catalog(args.current)), ensure_ascii=False))
        else:
            catalog = read_catalog(args.bundle)
            require(args.preset in catalog["presets"], f"Неизвестная стратегия {args.preset}")
            options, capture = render(catalog["presets"][args.preset]["argv_windows"], catalog["settings"],
                                      ws=args.ws, game=args.game, ipset=args.ipset,
                                      game_tcp=args.game_tcp, game_udp=args.game_udp)
            if args.format == "args":
                rendered = args_file(options)
            elif args.format == "config":
                rendered = openwrt_config(capture, enabled=args.enable, offload=args.offload)
            else:
                rendered = json.dumps({"argv": options, "capture": capture}, ensure_ascii=False) + "\n"
            if args.output:
                publish(args.output, rendered.encode())
            else:
                print(rendered, end="")
    except (ValueError, KeyError, OSError, tarfile.TarError) as error:
        print(f"Ошибка подготовки: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
