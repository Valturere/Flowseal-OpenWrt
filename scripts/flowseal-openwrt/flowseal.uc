#!/usr/bin/ucode
'use strict';

import { readfile, lsdir, lstat, writefile } from 'fs';
import { sha1, sha256 } from 'digest';

function check(test, why) {
	if (!test) die(why + "\n");
}

function load(path, limit) {
	let data = readfile(path, limit + 1);
	check(data != null && length(data) <= limit, "Файл недоступен или слишком велик: " + path);
	return data;
}

function jsonfile(path, limit) {
	return json(load(path, limit));
}

function lines(data) {
	return split(replace(replace(data, /^\xEF\xBB\xBF/, ""), /\r\n/g, "\n"), "\n");
}

function ports(value) {
	check(type(value) == "string" && length(value) <= 180 &&
	      match(value, /^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$/), "Некорректные порты");
	for (let item in split(value, ",")) {
		let range = split(item, "-");
		let a = +range[0], b = range[1] == null ? a : +range[1];
		check(a >= 1 && a <= b && b <= 65535, "Некорректный диапазон портов");
	}
	return value;
}

// Поддерживаемая форма кавычек BAT, без вычисления переменных или метасимволов.
function words(input) {
	let result = [], word = "", quote = null, started = false;
	for (let i = 0; i < length(input); i++) {
		let ch = substr(input, i, 1);
		if (!quote && (ch == " " || ch == "\t")) {
			if (started) push(result, word);
			word = "";
			started = false;
			continue;
		}
		started = true;
		if ((ch == "'" || ch == '"') && !quote) {
			quote = ch;
		} else if (ch == quote) {
			quote = null;
		} else if (ch == "\\" && quote != "'") {
			let next = substr(input, i + 1, 1);
			if (quote == '"' && next != '"' && next != "\\") {
				word += ch;
			} else {
				check(next != "", "Незавершённое экранирование BAT");
				word += next;
				i++;
			}
		} else {
			word += ch;
		}
	}
	check(!quote, "Незакрытые кавычки BAT");
	if (started) push(result, word);
	return result;
}

function need_mode_sections(data, contract) {
	let sections = {}, name = null;
	let ls = lines(data);
	if (ls[length(ls) - 1] == "") pop(ls);
	for (let line in ls) {
		let label = match(line, /^:([a-z_]+)$/);
		if (label) {
			name = label[1];
			check(!(name in sections), "Повторная секция service.bat: " + name);
			sections[name] = [];
		} else if (name != null) {
			push(sections[name], line);
		}
	}
	for (let label in keys(contract.service_hashes))
		check(sections[label] != null && sha256(join("\n", sections[label])) == contract.service_hashes[label],
		      "Изменилась логика service.bat: " + label);
}

function bat(data, contract) {
	let body = [], started = false;
	for (let raw in lines(data)) {
		let line = trim(raw);
		if (!line) continue;
		if (!started) {
			let entry = match(line, /^start[ \t]+"zapret: %~n0"[ \t]+\/min[ \t]+"%BIN%winws2\.exe"[ \t]+(.+)$/i);
			if (entry) {
				push(body, entry[1]);
				started = true;
			} else {
				check(substr(line, 0, 2) == "::" || lc(line) in contract.preamble,
				      "Неподдерживаемая строка BAT: " + substr(line, 0, 90));
			}
		} else {
			let prior = length(body) - 1;
			check(substr(body[prior], -1) == "^", "Команда после блока запуска BAT");
			body[prior] = trim(substr(body[prior], 0, -1));
			push(body, line);
		}
	}
	check(started, "Нет блока запуска winws2");
	let command = join(" ", body);
	check(!match(command, /[\^\r\n&|<>!;]/), "Управляющий символ в блоке запуска BAT");
	let argv = words(command), counts = {};
	for (let token in argv) counts[token] = (counts[token] || 0) + 1;
	check(counts["%YoutubeWSOptions%"] == 1 && counts["%YoutubeWSProfile%"] == 1,
	      "Позиции подстановки YouTube WS изменились");
	return argv;
}

function pair(token, separator) {
	let i = index(token, separator);
	return i < 0 ? [token, null] : [substr(token, 0, i), substr(token, i + 1)];
}

function translate(contract, root, name, value, ipset) {
	let flag = "--" + name + "=";
	if (name in contract.paths) {
		check(substr(value, 0, 7) == "%LISTS%", "Неизвестный путь списка");
		let source = substr(value, 7);
		if (name == "ipset" && source == "ipset-all.txt") return [flag + root + "/ipset/" + ipset];
		let target = contract.list_names[source];
		check(target, "Неизвестный список: " + source);
		let args = [flag + root + "/ipset/" + target];
		if (name == "hostlist" && target == "zapret-hosts-user.txt")
			push(args, flag + root + "/ipset/zapret-hosts-google.txt");
		return args;
	}
	if (name == "lua-init") {
		if (value == contract.inline_lua) return [flag + value];
		let lua = match(value, /^@(%LUA%|\.\.\\lua\\)([a-zA-Z0-9_-]+\.lua)$/);
		check(lua, "Неподдерживаемая инициализация Lua");
		return [flag + "@" + root + "/lua/" + lua[2]];
	}
	if (name == "new") return ["--new"];
	if (name == "name") {
		check(match(value, /^[A-Za-z0-9_ .-]{1,80}$/), "Недопустимое имя профиля");
		return [flag + value];
	}
	check(match(value, /^[A-Za-z0-9_.,:\/=@()+\-]+$/), "Неподдерживаемый аргумент " + flag + value);
	if (name == "filter-tcp" || name == "filter-udp") ports(value);
	if (name == "filter-l7" || name == "payload")
		for (let item in split(value, ","))
			check(item in (name == "filter-l7" ? contract.filter_l7 : contract.payload), "Неизвестный тип трафика");
	if (name == "in-range" || name == "out-range")
		check(match(value, /^(a|x|-?[nbsd][0-9]+)$/), "Неподдерживаемый диапазон");
	if (name == "ipcache-hostname") check(value == "0" || value == "1", "Некорректный hostname cache");
	if (name == "ipcache-lifetime")
		check(match(value, /^[0-9]+$/) && +value <= 2147483647, "Некорректный срок hostname cache");
	if (name == "lua-desync") {
		let opts = split(value, ":"), action = shift(opts), used = {};
		check(action in contract.actions, "Неизвестное действие Lua: " + action);
		for (let opt in opts) {
			let key = pair(opt, "=")[0];
			check(key in contract.actions[action] && !(key in used), "Неизвестный или повторный аргумент Lua: " + key);
			used[key] = true;
		}
	}
	return [flag + value];
}

let translations = {};

function render(contract, argv, root, ws, game, ipset, tcp, udp) {
	check(ws in contract.modes.ws && game in contract.modes.game && ipset in contract.modes.ipset,
	      "Неизвестный режим Flowseal");
	check(match(root, /^\/[a-zA-Z0-9_\/.+-]+$/), "Недопустимый корень комплекта");
	let settings = contract.settings, disabled = settings.game_disabled;
	tcp = game == "all" || game == "tcp" ? ports(tcp || settings.game_ranges.tcp) : disabled;
	udp = game == "all" || game == "udp" ? ports(udp || settings.game_ranges.udp) : disabled;
	let args = ["--chdir=" + root], capture = { tcp_empty_windows: false };
	let mappings = { loaded: "flowseal-ip4.txt", none: "flowseal-ipset-none.txt", any: "flowseal-ipset-any.txt" };
	for (let orig in argv) {
		let tokens = orig == "%YoutubeWSOptions%" ? settings.ws[ws].options :
		             orig == "%YoutubeWSProfile%" ? settings.ws[ws].profile : [orig];
		for (let token in tokens) {
			let item = pair(token, "="), name = substr(item[0], 2), value = item[1];
			check(substr(item[0], 0, 2) == "--" && name in contract.options, "Неизвестный параметр " + token);
			check(name == "new" ? value == null : !!value, "Некорректный аргумент " + token);
			if (name == "wf-tcp-out" || name == "filter-tcp") value = replace(value, /%GameFilterTCP%/g, tcp);
			if (name == "wf-udp-out" || name == "filter-udp") value = replace(value, /%GameFilterUDP%/g, udp);
			if (name == "wf-tcp-out" || name == "wf-udp-out") {
				let proto = substr(name, 3, 3);
				check(!(proto in capture), "Повторный глобальный фильтр захвата");
				capture[proto] = ports(value);
			} else if (name == "wf-tcp-empty") {
				check(value == "1" && !capture.tcp_empty_windows, "Неизвестная настройка TCP ACK");
				capture.tcp_empty_windows = true;
			} else {
				let key = root + "|" + name + "=" + value + (name == "ipset" ? "|" + ipset : "");
				if (!(key in translations))
					translations[key] = translate(contract, root, name, value, mappings[ipset]);
				for (let arg in translations[key]) push(args, arg);
			}
		}
	}
	check(capture.tcp && capture.udp && capture.tcp_empty_windows == (ws != "disabled"),
	      "Неполное описание перехвата трафика");
	capture.tcp_reply = "keepalive";
	capture.udp_reply = "0";
	return { argv: args, capture: capture };
}

function load_lua(sources, contract) {
	let database = {}, names = lsdir(sources + "/lua");
	check(names, "Отсутствует каталог Lua");
	for (let file in names) {
		check(match(file, /^[A-Za-z0-9_-]+\.lua$/), "Неизвестный путь Lua");
		let path = "lua/" + file, source = load(sources + "/" + path, 262144);
		let entry = { functions: {}, blobs: {} };
		let inside = false, closed = false, count = 0;
		for (let row in lines(source)) {
			let fun = match(row, /^[ \t]*function[ \t]+([A-Za-z0-9_]+)[ \t]*\(/);
			if (fun) entry.functions[fun[1]] = true;
			if (file == "zapret-lib.lua" && match(row, /^[ \t]*NFQWS2_COMPAT_VER_REQUIRED/)) {
				let abi = match(row, /^[ \t]*NFQWS2_COMPAT_VER_REQUIRED[ \t]*=[ \t]*([0-9]+)[ \t]*$/);
				check(abi && +abi[1] == contract.coreabi && !count++, "Несовместимый Lua ABI");
			}
			if (file == "blobs.lua") {
				if (row == "local blobs = {") {
					check(!inside && !closed, "Повторная таблица fake");
					inside = true;
				} else if (inside && row == "}") {
					inside = false;
					closed = true;
				} else if (inside) {
					let blob = match(row, /^[ \t]*([A-Za-z0-9_]+)[ \t]*=[ \t]*"([A-Za-z0-9_.-]+\.bin)",[ \t]*$/);
					check(blob && !(blob[1] in entry.blobs) && blob[1] != "fake_default_tls", "Неизвестная запись fake");
					let binary = "bin/" + blob[2];
					check(length(load(sources + "/" + binary, 131072)), "Пустой fake: " + binary);
					entry.blobs[blob[1]] = binary;
				}
			}
		}
		if (file == "zapret-lib.lua") check(count == 1, "Lua не объявляет ABI");
		if (file == "blobs.lua") check(closed && length(keys(entry.blobs)), "Нет таблицы fake");
		database[path] = entry;
	}
	check(database["lua/zapret-lib.lua"], "Отсутствует zapret-lib.lua");
	return database;
}

function dependencies(contract, args, lua, result) {
	let globals = {}, blobs = { fake_default_tls: true }, used = {}, templates = {}, actions = {};
	for (let arg in args) {
		let item = pair(arg, "="), name = substr(item[0], 2), value = item[1], ref;
		if (name == "lua-init" && substr(value, 0, 1) == "@") {
			let path = substr(value, length("@/opt/zapret2/"));
			let info = lua[path];
			check(info, "Отсутствует Lua: " + path);
			result.files[path] = true;
			for (let fun in keys(info.functions)) globals[fun] = true;
			for (let blob in keys(info.blobs)) {
				blobs[blob] = true;
				result.files[info.blobs[blob]] = true;
			}
		} else if (name == "lua-init" && value == contract.inline_lua) {
			blobs.zero256 = true;
		} else if (name == "blob") {
			ref = pair(value, ":");
			check(match(ref[0], /^[A-Za-z_][A-Za-z0-9_.-]*$/) && match(ref[1], /^0x([a-fA-F0-9]{2})+$/),
			      "Неподдерживаемый blob");
			blobs[ref[0]] = true;
		} else if (name == "lua-desync") {
			let args = split(value, ":");
			actions[shift(args)] = true;
			for (let opt in args) {
				ref = pair(opt, "=");
				if (ref[0] in ["blob", "pattern", "seqovl_pattern"] && ref[1] != null &&
				    !match(ref[1], /^(0x|[0-9]+$)/)) used[ref[1]] = true;
			}
		} else if (name == "template" || name == "import") {
			check(match(value, /^[A-Za-z_][A-Za-z0-9_.-]*$/), "Недопустимое имя шаблона");
			if (name == "template") {
				check(!(value in templates), "Повторный шаблон: " + value);
				templates[value] = true;
			} else check(value in templates, "Импорт до определения: " + value);
		} else if (name in contract.paths) {
			let path = substr(value, length("/opt/zapret2/"));
			check(substr(path, 0, 6) == "ipset/", "Недопустимый путь списка");
			result.files[path] = true;
		}
	}
	for (let action in keys(actions)) {
		check(action in globals, "Нет функции Lua: " + action);
		result.lua_actions[action] = true;
	}
	for (let blob in keys(used)) {
		check(blob in blobs, "Нет fake или blob: " + blob);
		result.blobs[blob] = true;
	}
}

function compile(contract, dir, tag, commit) {
	check(match(tag, /^[0-9]+\.[0-9]+\.[0-9]+$/) && match(commit, /^[0-9a-f]{40}$/), "Недопустимая версия");
	need_mode_sections(load(dir + "/service.bat", 131072), contract);
	let lua = load_lua(dir, contract), presets = {};
	let valid_lists = [ "flowseal-ipset-none.txt", "flowseal-ipset-any.txt", ...contract.custom_lists ];
	for (let name in keys(contract.official_lists)) push(valid_lists, contract.official_lists[name]);
	for (let file in sort(lsdir(dir))) {
		if (!match(file, /\.bat$/i) || file == "service.bat") continue;
		check(match(file, /^[a-zA-Z0-9][a-zA-Z0-9 ()_-]{0,89}\.bat$/), "Недопустимое имя BAT");
		let raw = load(dir + "/" + file, 65536), argv = bat(raw, contract);
		let deps = { files: {}, lua_actions: {}, blobs: {} };
		// WS меняет Lua и набор профилей. Game меняет только порты,
		// а IPSet — только путь к одному из трёх уже известных списков.
		for (let ws in contract.modes.ws)
			dependencies(contract, render(contract, argv, "/opt/zapret2", ws, "all", "loaded").argv, lua, deps);
		if ("ipset/flowseal-ip4.txt" in deps.files) {
			deps.files["ipset/flowseal-ipset-none.txt"] = true;
			deps.files["ipset/flowseal-ipset-any.txt"] = true;
		}
		for (let path in keys(deps.files))
			if (substr(path, 0, 6) == "ipset/")
				check(substr(path, 6) in valid_lists, "Неизвестный файл списка: " + path);
		let name = substr(file, 0, -4);
		presets[name] = { source: file, sha256: sha256(raw), argv_windows: argv,
		                  dependencies: { files: sort(keys(deps.files)), lua_actions: sort(keys(deps.lua_actions)),
		                                  blobs: sort(keys(deps.blobs)) } };
	}
	let count = length(keys(presets));
	check(count > 0 && count <= 96, "Недопустимое количество стратегий");
	if (tag == contract.known.flowseal.tag)
		check(commit == contract.known.flowseal.commit && count == contract.known.flowseal.presets,
		      "Изменился закреплённый выпуск Flowseal");
	return { schema: 1, flowseal: { tag: tag, commit: commit }, settings: contract.settings,
	         presets: presets, external_files: map(contract.custom_lists, n => "ipset/" + n) };
}

function selected(contract, catalog, name, root, ws, game, ipset, tcp, udp) {
	check(name in catalog.presets, "Неизвестная стратегия: " + name);
	return render(contract, catalog.presets[name].argv_windows, root, ws, game, ipset, tcp, udp);
}

function editor_text(contract, args) {
	return join("\n", map(args, function(arg) {
		let a = pair(arg, "="), name = substr(a[0], 2), value = a[1];
		if (name in contract.paths) {
			let source = substr(value, 7);
			value = "ipset/" + (source == "ipset-all.txt" ? "selected.txt" : contract.list_names[source]);
		} else if (name == "lua-init") {
			value = value == contract.inline_lua ? "@zero256" :
				"@lua/" + match(value, /([A-Za-z0-9_-]+\.lua)$/)[1];
		}
		return value == null ? arg : a[0] + "=" + value;
	})) + "\n";
}

function custom_render(contract, image, config, root, ws, game, ipset, tcp, udp) {
	check(type(config.text) == "string" && length(config.text) <= 16384 &&
	      index(config.text, "\x00") < 0, "Текст стратегии отсутствует или слишком велик.");
	let args = [], mode = { YoutubeWSOptions: 0, YoutubeWSProfile: 0, tcp: 0, udp: 0 },
	    lists = { "ipset/selected.txt": "ipset-all.txt" };
	for (let source in keys(contract.list_names))
		lists["ipset/" + contract.list_names[source]] = source;
	for (let line in lines(config.text)) {
		if (!line || substr(line, 0, 1) == "#") continue;
		if (line in ["%YoutubeWSOptions%", "%YoutubeWSProfile%"]) {
			let key = substr(line, 1, -1);
			check(++mode[key] == 1, "Повторяются служебные строки YouTube WS.");
			push(args, line);
			continue;
		}
		let a = pair(line, "="), name = substr(a[0], 2), value = a[1];
		check(substr(a[0], 0, 2) == "--" && name in contract.options &&
		      (name == "new" ? value == null : !!value) && name != "wf-tcp-empty",
		      "Параметр не разрешён: " + a[0]);
		if (name in contract.paths) {
			check(value in lists && (value != "ipset/selected.txt" || name == "ipset"),
			      "Выберите список из каталога ipset.");
			value = "%LISTS%" + lists[value];
		} else if (name == "lua-init") {
			let path = match(value, /^@lua\/(zapret-lib|zapret-antidpi|zapret-auto|blobs)\.lua$/);
			check(path || value == "@zero256", "Можно использовать только проверенные файлы Lua.");
			value = path ? "@%LUA%" + path[1] + ".lua" : contract.inline_lua;
		} else if (name == "blob") {
			check(match(value, /^[A-Za-z_][A-Za-z0-9_.-]*:0x([0-9a-fA-F]{2})+$/), "Укажите blob в HEX.");
		} else if (name == "template" || name == "import") {
			check(match(value, /^[A-Za-z_][A-Za-z0-9_.-]*$/), "Укажите имя шаблона без пути.");
		} else if (name == "filter-tcp" || name == "filter-udp") {
			let proto = substr(name, 7);
			if (index(value, proto == "tcp" ? "%GameFilterTCP%" : "%GameFilterUDP%") >= 0)
				mode[proto]++;
		}
		push(args, value == null ? a[0] : a[0] + "=" + value);
	}
	check(length(args) <= 300 && mode.YoutubeWSOptions == mode.YoutubeWSProfile, "Неполный шаблон стратегии.");
	check(ws == "disabled" || mode.YoutubeWSOptions, "Добавьте обе служебные строки YouTube WS или выключите режим.");
	check(!(game in ["all", "tcp"]) || mode.tcp, "Добавьте профиль Game Filter TCP или выключите режим.");
	check(!(game in ["all", "udp"]) || mode.udp, "Добавьте профиль Game Filter UDP или выключите режим.");
	check(ipset == "loaded" || index(config.text, "--ipset=ipset/selected.txt") >= 0,
	      "Для этого режима IPSet добавьте --ipset=ipset/selected.txt.");
	let result = render(contract, args, root, ws, game, ipset, tcp, udp);
	let deps = {files:{}, lua_actions:{}, blobs:{}};
	let canonical = map(result.argv, arg => replace(arg, root + "/", "/opt/zapret2/"));
	dependencies(contract, canonical, load_lua(image, contract), deps);
	for (let path in keys(deps.files))
		check(lstat(image + "/" + path)?.type == "file", "Не найден файл стратегии: " + path);
	return result;
}

function little(data, offset, count) {
	let value = 0;
	while (count > 0) value = value * 256 + ord(data, offset + --count);
	return value;
}

function static_arm64(file) {
	let elf = load(file, 1048576);
	check(length(elf) >= 64 && substr(elf, 0, 7) == "\x7fELF\x02\x01\x01" && little(elf, 18, 2) == 183,
	      "Требуется ARM64 ELF64 LE");
	let start = little(elf, 32, 4), size = little(elf, 54, 2), count = little(elf, 56, 2);
	check(little(elf, 36, 4) == 0 && start >= 64 && size == 56 && count > 0 && count <= 32 &&
	      start + size * count <= length(elf), "Повреждённые заголовки ELF");
	for (let i = 0; i < count; i++) {
		let segment = little(elf, start + size * i, 4);
		check(segment != 2 && segment != 3, "Требуется статический nfqws2");
	}
}

let cmd = shift(ARGV);
if (cmd == "git-sha") {
	let bytes = load(ARGV[0], 2097152);
	print(sha1("blob " + length(bytes) + "\x00" + bytes), "\n");
	exit(0);
}
if (cmd == "check-elf") {
	static_arm64(ARGV[0]);
	exit(0);
}
if (cmd == "run-installed-check") {
	check(length(ARGV) == 2 && match(ARGV[0], /^\/tmp\/[A-Za-z0-9_.\/-]+\/nfqws2$/) &&
	      (ARGV[1] == "--version" || match(ARGV[1], /^@\/tmp\/[A-Za-z0-9_.\/-]+\.args$/)),
	      "Недопустимая проверка запуска");
	if (ARGV[1] != "--version") {
		let content = load(substr(ARGV[1], 1), 65536);
		check(substr(content, 0, 14) == "--intercept=0\n", "Проверка запуска требует --intercept=0");
	}
	exit(system(ARGV, 8000) == 0 ? 0 : 1);
}
if (cmd == "run-approved-check") {
	let jail = match(ARGV[0], /^(\/tmp\/[A-Za-z0-9_.\/-]+\/work\.([0-9A-Za-z]{6}))\/jail\/checked\/nfq2\/nfqws2$/);
	check(length(ARGV) == 2 && jail && lstat("/sbin/ujail"), "Для проверки обновления нужен procd-ujail");
	let step = ARGV[1], args = ["/checked/nfq2/nfqws2"];
	if (step == "--version") {
		step = "version";
		push(args, "--version");
	} else {
		check(step == "dry", "Неизвестный шаг проверки запуска");
		push(args, "--intercept=0", "--dry-run", "--qnum=300", "--fwmark=0x40000000");
		let rendered = jsonfile(jail[1] + "/render.json", 65536).argv;
		check(type(rendered) == "array" && length(rendered), "Нет аргументов проверки выпуска");
		for (let arg in rendered) {
			check(type(arg) == "string" && substr(arg, 0, 2) == "--", "Недопустимый аргумент проверки выпуска");
			push(args, arg);
		}
	}
	let spec = {
		ociVersion: "1.0.2",
		root: { path: "jail", readonly: true },
		mounts: [],
		process: {
			args, cwd: "/", user: { uid: 65534, gid: 65534 },
			noNewPrivileges: true,
			capabilities: { bounding: [], effective: [], inheritable: [], permitted: [], ambient: [] }
		},
		linux: {
			namespaces: [{ type: "mount" }, { type: "pid" }, { type: "ipc" }],
			seccomp: {
				defaultAction: "SCMP_ACT_ALLOW",
				syscalls: [{ names: ["socket", "socketcall", "socketpair", "io_uring_setup"], action: "SCMP_ACT_ERRNO" }]
			}
		}
	};
	check(writefile(jail[1] + "/config.json", sprintf("%J\n", spec)), "Не удалось записать профиль проверки");
	// Wait for ujail without masking SIGCHLD. On timeout, let it stop the PID namespace first.
	let supervisor = `
pidfile=$1
shift
"$@" &
runner=$!
(
	trap 'kill "$timer" 2>/dev/null; exit 0' TERM
	sleep 8 & timer=$!
	wait "$timer" || exit 1
	: > "$pidfile.expired"
	kill -TERM "$runner" 2>/dev/null || exit 0
	sleep 2 & timer=$!
	wait "$timer" || exit 1
	if [ -f "$pidfile" ] && read -r child < "$pidfile"; then
		kill -KILL "$child" 2>/dev/null
	fi
	kill -KILL "$runner" 2>/dev/null
) &
guard=$!
wait "$runner"
status=$?
kill "$guard" 2>/dev/null
wait "$guard" 2>/dev/null
[ ! -e "$pidfile.expired" ] && exit "$status"
exit 1
`;
	let pidfile = jail[1] + "/" + step + ".pid";
	let argv = ["/bin/sh", "-c", supervisor, "flowseal-jail", pidfile, "/sbin/ujail", "-E", "-t", "1",
	        "-n", "flowseal-check-" + jail[2] + "-" + step, "-P", pidfile, "-i", "-J", jail[1]];
	exit(system(argv) == 0 ? 0 : 1);
}
if (cmd == "owner") {
	let info = lstat(ARGV[0]);
	check(info, "Путь отсутствует");
	print(info.uid, "\n");
	exit(0);
}
if (cmd == "unused-objects") {
	let dir = ARGV[0];
	for (let name in lsdir(dir)) {
		if (!match(name, /^([a-f0-9]{64}\.(444|555)|\.new\.[A-Za-z0-9]+)$/)) continue;
		let info = lstat(dir + "/" + name);
		if (info && info.type == "file" && info.nlink == 1) print(name, "\n");
	}
	exit(0);
}
let contract = jsonfile(shift(ARGV), 32768);
check(contract.schema == 1, "Неизвестная версия контракта адаптера");
if (cmd == "compile") {
	printf("%J\n", compile(contract, ...ARGV));
} else if (cmd == "render") {
	let catalog = jsonfile(shift(ARGV), 2097152);
	printf("%J\n", selected(contract, catalog, ...ARGV));
} else if (cmd == "editor") {
	let catalog = jsonfile(ARGV[0], 2097152);
	check(ARGV[1] in catalog.presets, "Неизвестная стратегия.");
	print(editor_text(contract, catalog.presets[ARGV[1]].argv_windows));
} else if (cmd == "render-custom") {
	let image = shift(ARGV), config = jsonfile(shift(ARGV), 65536);
	printf("%J\n", custom_render(contract, image, config, ...ARGV));
} else if (cmd == "validation-args") {
	let catalog = jsonfile(shift(ARGV), 2097152), root = ARGV[0];
	for (let name in sort(keys(catalog.presets)))
		for (let ws in contract.modes.ws)
			printf("%J\n", [name, ws, selected(contract, catalog, name, root, ws, "disabled", "loaded").argv]);
} else if (cmd == "matrix") {
	let catalog = jsonfile(shift(ARGV), 2097152), root = ARGV[0];
	for (let name in sort(keys(catalog.presets)))
		for (let ws in contract.modes.ws)
			for (let game in contract.modes.game)
				for (let ipset in contract.modes.ipset)
					printf("%J\n", [name, ws, game, ipset, selected(contract, catalog, name, root, ws, game, ipset)]);
} else if (cmd == "compare") {
	let previous = jsonfile(ARGV[0], 2097152), next = jsonfile(ARGV[1], 2097152);
	let old = previous.presets, fresh = next.presets;
	let added = [], changed = [], removed = [], source_changed = [];
	for (let name in sort(keys(fresh))) {
		if (!(name in old)) push(added, name);
		else {
			if (sprintf("%J", old[name].argv_windows) != sprintf("%J", fresh[name].argv_windows)) push(changed, name);
			if (old[name].sha256 != fresh[name].sha256) push(source_changed, name);
		}
	}
	for (let name in sort(keys(old))) if (!(name in fresh)) push(removed, name);
	printf("%J\n", { added, changed, removed, source_changed,
	                 modes_changed: sprintf("%J", previous.settings) != sprintf("%J", next.settings) });
} else {
	die("Неизвестная команда адаптера\n");
}
