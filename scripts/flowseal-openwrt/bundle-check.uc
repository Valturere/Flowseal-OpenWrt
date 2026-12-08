#!/usr/bin/ucode
'use strict';
import { lstat, lsdir, readfile } from 'fs';

const root = ARGV[0];
const roots = ["common", "init.d", "ipset", "flowseal", "seed", "luci", "install.sh"];
const files = {};
let bytes = 0;

function require(ok, message) {
	if (!ok) die(message + "\n");
}

function inspect(path, depth) {
	let info = lstat(root + "/" + path);
	require(info?.uid == 0 && !info?.perm?.group_write && !info?.perm?.other_write &&
		!info?.perm?.setuid && !info?.perm?.setgid, "Unsafe installer file permissions.");
	if (info.type == "directory") {
		require(depth < 10, "Installer path is too deep.");
		for (let name in lsdir(root + "/" + path)) {
			require(match(name, /^[A-Za-z0-9._-]+$/) && name != "." && name != "..",
				"Invalid installer path.");
			inspect(path + "/" + name, depth + 1);
		}
		return;
	}
	require(info.type == "file" && info.nlink == 1, "Installer files must be ordinary files without links.");
	bytes += info.size;
	require(bytes <= 8 * 1024 * 1024, "Installer exceeds the size limit.");
	files[path] = info.size;
}

require(length(ARGV) == 1 && lstat(root)?.type == "directory", "Invalid installer directory.");
let info = lstat(root + "/manifest.json");
require(info?.type == "file" && info.uid == 0 && info.nlink == 1 &&
	!info.perm.group_write && !info.perm.other_write && info.size <= 32768, "Invalid installer manifest.");
let manifest = json(readfile(root + "/manifest.json", 32768));
require(manifest?.format == 1 && type(manifest.files) == "object", "Unsupported installer manifest.");
for (let path in roots) inspect(path, 0);
let names = sort(keys(files));
require(length(names) <= 256 && join("\n", names) == join("\n", sort(keys(manifest.files))),
	"Installer contents do not match its manifest.");
for (let path in names) {
	let item = manifest.files[path];
	require(item?.bytes == files[path] && type(item?.sha256) == "string" &&
		match(item.sha256, /^[a-f0-9]{64}$/), "Invalid installer manifest entry.");
	printf("%s  %s\n", item.sha256, path);
}
