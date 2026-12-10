#!/usr/bin/ucode
'use strict';

import { readfile, lstat, stat, lsdir, mkstemp, readlink, popen } from 'fs';
import { sha256 } from 'digest';

const state = getenv("FLOWSEAL_STATE") || "/opt/zapret2/managed";
const data = getenv("FLOWSEAL_VOLATILE") || "/tmp/flowseal-manager";
const jobs = getenv("FLOWSEAL_JOBS") || "/tmp/flowseal-jobs";
const tools = getenv("FLOWSEAL_RPC_TOOL") || "/opt/zapret2/flowseal";
const active = state + "/active";
const custom = ["zapret-hosts-user.txt", "zapret-hosts-google.txt",
	"zapret-hosts-user-exclude.txt", "zapret-ip-user-exclude.txt"];
const official = ["flowseal-general.txt", "flowseal-google.txt", "flowseal-exclude.txt",
	"flowseal-ip4.txt", "flowseal-ip-exclude4.txt"];

function bounded(path, limit) {
	let contents = readfile(path, limit + 1);
	return contents != null && length(contents) <= limit ? contents : null;
}

function object(path, limit) {
	let raw = bounded(path, limit);
	if (!raw) return null;
	try { return json(raw); } catch (e) { return null; }
}

function command(argv, limit, close_fd) {
	// OpenWrt's ucode fs.popen accepts a command string. Quote every argument.
	let shell = join(" ", map(argv, arg => "'" + replace(arg, /'/g, "'\\''") + "'"));
	if (close_fd != null) shell += " " + close_fd + "<&-";
	let p = popen(shell, "r");
	if (!p) return null;
	let result = p.read(limit + 1);
	let rc = p.close();
	return rc == 0 && result != null && length(result) <= limit ? result : null;
}

function process_info(settings) {
	let pid = trim(command(["/bin/pidof", "nfqws2"], 128) || ""), expected = stat(active + "/nfq2/nfqws2");
	let found = match(pid, /^[0-9]+$/) ? stat("/proc/" + pid + "/exe") : null;
	let same = !!(found && expected && found.inode == expected.inode &&
	              found.dev.major == expected.dev.major && found.dev.minor == expected.dev.minor);
	let rss = same ? match(bounded("/proc/" + pid + "/status", 16384) || "", /(^|\n)VmRSS:[ \t]+([0-9]+)/) : null;
	return { state: same ? "running" : (settings?.enabled || pid ? "error" : "stopped"),
	         pid: same ? +pid : null, rss: rss ? +rss[2] : null };
}

function job_status(with_log) {
	let id = trim(bounded(jobs + "/current", 64) || "");
	if (!match(id, /^job\.[A-Za-z0-9]{6}$/)) return null;
	let result = object(jobs + "/" + id + "/result", 16384);
	if (result && with_log) {
		if (result.action == "preview" && result.state == "ok")
			result.preview = object(jobs + "/" + id + "/log", 262144);
		else result.log = bounded(jobs + "/" + id + "/log", 8192) || "";
	}
	return result;
}

function candidate_status(kind) {
	let result = object(jobs + "/prepare-" + kind, 16384);
	if (result?.state == "ok" &&
	    object(data + "/pending-" + kind + "/ready.json", 4096)?.validation != "static-v1") return null;
	return result;
}
function crash_info() {
	let info = lstat(state + "/last-crash.txt");
	if (info?.type != "file" || info.size > 65536) return null;
	let head = readfile(state + "/last-crash.txt", 512) || "";
	let time = match(head, /\ncaptured_utc=([0-9T:Z-]+)\n/);
	return { bytes:info.size, at:time?.[1] };
}
function diagnosis() {
	let usage = stat("/opt/zapret2") ? command(["/usr/bin/du", "-sk", "/opt/zapret2"], 256) : null;
	let amount = match(usage || "", /^[0-9]+/);
	let offloaded = stat("/proc/net/nf_conntrack") ?
		command(["/usr/bin/awk", "/\\[OFFLOAD\\]/ { n++ } END { print n+0 }", "/proc/net/nf_conntrack"], 32) : null;
	let grooves = command([tools + "/rx-gro.sh", "status"], 8192);
	let scratch = lsdir(data) || [];
	return {
		size:amount ? +amount[0] : null,
		generations:length(filter(lsdir(state + "/generations") || [], n => match(n, /^[0-9a-f]{64}$/))),
		temporary:length(filter(scratch, n => match(n, /^(pending-|work\.)/))),
		offloaded:offloaded != null ? +trim(offloaded) : null,
		rx_gro:grooves ? json(grooves) : [],
		crash:crash_info()
	};
}

function preset_order(presets) {
	let order = {};
	for (let name in presets) {
		// A base strategy precedes its variants. Digit runs are ordered by length, then value.
		order[name] = replace(replace(name, /\)$/, ""), /[0-9]+/g, digits => {
			let number = replace(digits, /^0+/, "") || "0";
			return replace(number, /./g, "1") + "0" + number;
		});
	}
	return sort(keys(presets), (a, b) => order[a] < order[b] ? -1 : order[a] > order[b] ? 1 : a < b ? -1 : a > b ? 1 : 0);
}

function status() {
	let saved = object(state + "/state.json", 16384), settings = object(active + "/settings.json", 16384);
	let catalog = object(active + "/catalog.json", 2097152), core = object(active + "/core.json", 16384);
	let lists = object(active + "/lists.json", 16384);
	let library = object(state + "/custom.json", 524288) || {};
	let selected = object(active + "/custom-active.json", 65536);
	if (selected && !(selected.id in library)) library[selected.id] = selected;
	let fakeMatches = filter(lsdir(active + "/bin") || [], name => match(name, /^(quic_initial_[A-Za-z0-9_.-]+|stun2?)\.bin$/));
	let project = object(tools + "/project.json", 4096);
	let mem = match(bounded("/proc/meminfo", 8192) || "", /(^|\n)MemAvailable:[ \t]+([0-9]+)/);
	let diskLine = pop(split(trim(command(["/bin/df", "-k", "/overlay"], 4096) || ""), "\n"));
	let disk = match(diskLine, /[ \t]([0-9]+)[ \t]+[0-9]+%[ \t]+\/overlay$/);
	let review = object(data + "/pending-lists/review.json", 32768);
	if (review?.base == saved?.active && review) {
		review.ref = sha256(bounded(data + "/pending-lists/review.json", 32768) || "");
	} else review = null;
	return { initialized: !!(saved && settings && catalog && core), settings,
	         presets: catalog?.presets ? preset_order(catalog.presets) : [], installed: { flowseal: catalog?.flowseal?.tag, core: core?.tag },
	         strategies: map(sort(keys(library)), id => ({id, name:library[id].name, description:library[id].description,
			 modified: selected?.id == id && selected.text != library[id].text})),
	         project, fakes:sort(fakeMatches), router_zone:trim(command(["/bin/date", "+%z"], 32) || "+0000"),
	         hardware:length(filter(split(bounded("/proc/device-tree/compatible", 1024) || "", "\x00"),
	                 name => match(name, /^mediatek,mt79(81|86|88)$/))) > 0,
	         autostart:!!lstat("/etc/rc.d/S21zapret2"),
	         available: object(data + "/available.json", 4096), process: process_info(settings),
	         resources: { memory: mem ? +mem[2] : null, overlay: disk ? +disk[1] : null },
	         lists: map(official, name => ({ name, bytes: lstat(active + "/ipset/" + name)?.size })),
	         lists_commit: lists?.commit, custom, last_lists: object(jobs + "/lists", 16384),
	         prepared: { flow: candidate_status("flow"), core: candidate_status("core") },
	         manifest: saved?.active, previous: saved?.previous, pending: !!lstat(state + "/pending"),
	         review, job: job_status(false) };
}

function valid(value, expression) {
	return type(value) == "string" && length(value) < 200 && index(value, "\x00") < 0 &&
		!match(value, /[\r\n]/) && match(value, expression);
}

function start(input) {
	if (lstat("/opt/zapret2/cutover/pending")) return {error:"Сначала подтвердите переключение установки"};
	let action = input.action, a = input.args || {}, argv, content = null;
	if (type(a) != "object" || type(action) != "string") return {error:"Некорректный запрос"};
	switch (action) {
	case "configure":
		let catalog = object(active + "/catalog.json", 2097152);
		let ports = /^([0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*)?$/;
		if (!valid(a.preset, /^[A-Za-z0-9_ ()-]+$/) || !catalog ||
		    (!(a.preset in catalog.presets) && !match(a.preset, /^user-[a-f0-9]{16}$/)) ||
		    !(a.ws in ["disabled", "ws-disorder", "ws-disorder2", "ws-fake"]) ||
		    !(a.game in ["disabled", "all", "tcp", "udp"]) || !(a.ipset in ["loaded", "none", "any"]) ||
		    !(a.offload in ["software", "hardware", "none", "donttouch"]) || !valid(a.tcp || "", ports) || !valid(a.udp || "", ports))
			return {error:"Проверьте стратегию, режимы и диапазоны портов"};
		argv = [action, a.preset, a.ws, a.game, a.ipset, a.offload, a.tcp || "", a.udp || ""];
		if (a.discord != null || a.game_fake != null) {
			let fake = /^(original|(quic_initial_[A-Za-z0-9_.-]+|stun2?)\.bin)$/;
			if (!valid(a.discord, fake) || !valid(a.game_fake, fake)) return {error:"Выберите доступный UDP fake."};
			push(argv, a.discord, a.game_fake);
		}
		break;
	case "enable": case "auto-lists": case "autostart":
		if (type(a.value) != "bool") return {error:action == "enable" ?
			"Не удалось изменить состояние Zapret2. Обновите страницу и повторите действие." :
			"Не удалось изменить автообновление. Обновите страницу и повторите действие."};
		argv = [action, a.value ? "true" : "false"]; break;
	case "schedule":
		if (!valid(a.time, /^([01][0-9]|2[0-3]):[0-5][0-9]$/)) return {error:"Укажите время по Самаре в формате ЧЧ:ММ."};
		argv = [action, a.time];
		if ("enabled" in a) {
			if (type(a.enabled) != "bool") return {error:"Не удалось сохранить режим автообновления. Обновите страницу и попробуйте снова."};
			push(argv, a.enabled ? "true" : "false");
		}
		break;
	case "lists-config": case "strategy-save": case "preview": case "configure-v2":
		if (type(input.contents) != "string" ||
		    length(input.contents) > (action == "lists-config" ? 6291456 : 65536) ||
		    index(input.contents, "\x00") >= 0)
			return {error:"Объём данных превышает допустимый размер."};
		argv = [action]; content = input.contents; break;
	case "strategy-delete":
		if (!valid(a.id, /^user-[a-f0-9]{16}$/)) return {error:"Выберите пользовательскую стратегию."};
		argv = [action, a.id]; break;
	case "set-user-list":
		if (!(a.name in custom) || type(input.contents) != "string" || length(input.contents) > 262144 ||
		    index(input.contents, "\x00") >= 0) return {error:"Недопустимый пользовательский список"};
		argv = [action, a.name]; content = input.contents; break;
	case "prepare-flow": case "prepare-core":
		if (!valid(a.tag, action == "prepare-flow" ? /^[0-9]+\.[0-9]+\.[0-9]+$/ : /^v[0-9]+\.[0-9]+\.[0-9]+$/))
			return {error:"Недопустимый тег релиза"};
		argv = [action, a.tag]; break;
	case "apply-flow": case "apply-core": case "apply-lists":
		if (!valid(a.sha256, /^[0-9a-f]{64}$/)) return {error:"Требуется хэш подтверждённого набора"};
		argv = [action, a.sha256]; break;
	case "rx-gro":
		if (!valid(a.name, /^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$/) || !(a.mode in ["on","off","default"]))
			return {error:"RX_GRO_UNAVAILABLE"};
		argv = [action, a.name, a.mode]; break;
	case "check-release": case "update-lists": case "restart": case "revert": case "recover":
	case "cancel-flow": case "cancel-core":
		argv = [action]; break;
	default:
		return {error:"Неизвестная операция"};
	}
	let input_file = null, fd = null, prefix = [tools + "/job.sh", "start"];
	let result = {error:"Не удалось сохранить входные данные"};
	try {
		if (content != null) {
			input_file = mkstemp("/tmp/flowseal-rpc.XXXXXX");
			if (input_file && input_file.write(content) == length(content) && input_file.flush()) {
				let pid = readlink("/proc/self"), file_fd = input_file.fileno();
				if (pid && file_fd != null) {
					fd = file_fd;
					push(prefix, "--input", "/proc/" + pid + "/fd/" + fd);
				}
			}
		}
		if (content == null || fd != null) {
			let response = command([...prefix, ...argv], 16384, fd);
			result = response ? json(response) : {error:"Не удалось запустить операцию"};
		}
	} catch (e) {
		result = {error:"Не удалось запустить операцию"};
	}
	if (input_file) input_file.close();
	return result;
}

if (ARGV[0] == "list") {
	printf("%J\n", {status:{}, job:{}, diagnostics:{}, crash:{}, get_list:{name:""}, get_strategy:{id:""}, start:{action:"",args:{},contents:""}});
	exit(0);
}
let result = {error:"Неизвестный метод RPC"};
try {
	if (ARGV[0] == "call") {
		let input = object("/dev/stdin", 12582912) || {};
		switch (ARGV[1]) {
		case "status": result = status(); break;
		case "job": result = {job:job_status(true)}; break;
		case "diagnostics": result = diagnosis(); break;
		case "crash":
			let info = crash_info();
			let contents = info && bounded(state + "/last-crash.txt", 65536);
			result = contents ? {data:b64enc(contents)} : {error:"CRASH_UNAVAILABLE"};
			break;
		case "get_list":
			if (input.name in custom) {
				let contents = bounded(active + "/ipset/" + input.name, 262144);
				result = contents == null ? {error:"Файл недоступен"} : {contents};
			} else result = {error:"Неизвестный файл"};
			break;
		case "get_strategy":
			if (valid(input.id, /^user-[a-f0-9]{16}$/)) {
				let found = object(state + "/custom.json", 524288)?.[input.id];
				let selected = object(active + "/custom-active.json", 65536);
				if (!found && selected?.id == input.id) found = selected;
				result = found ? found : {error:"Стратегия отсутствует."};
			} else result = {error:"Выберите пользовательскую стратегию."};
			break;
		case "start": result = start(input); break;
		}
	}
} catch (e) {
	result = {error:"Некорректный или недоступный запрос"};
}
printf("%J\n", result);
