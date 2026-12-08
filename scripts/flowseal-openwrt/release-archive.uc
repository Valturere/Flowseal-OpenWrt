#!/usr/bin/ucode
'use strict';
import { lstat, open, popen, unlink } from 'fs';

const limit = 16 * 1024 * 1024;
const chunk = 32768;
const archive = ARGV[0], wanted = ARGV[1], destination = ARGV[2];

function require(ok, message) {
	if (!ok) die(message + "\n");
}

function octal(text) {
	let result = 0, pos = 0, digits = 0;
	while (ord(text, pos) == 32) pos++;
	for (let ch; pos < length(text) && (ch = ord(text, pos)) >= 48 && ch <= 55; pos++) {
		result = result * 8 + ch - 48;
		digits++;
	}
	require(digits, "Invalid tar number");
	for (; pos < length(text); pos++)
		require(ord(text, pos) == 0 || ord(text, pos) == 32, "Invalid tar number");
	require(result <= limit, "Tar number exceeds the limit");
	return result;
}

function zero(text) {
	for (let i = 0; i < length(text); i++)
		if (ord(text, i) != 0) return false;
	return true;
}

function name_field(text) {
	let end = index(text, "\x00");
	if (end < 0) return text;
	require(zero(substr(text, end)), "Invalid tar name field");
	return substr(text, 0, end);
}

function temp_path(path) {
	return type(path) == "string" && match(path, /^\/tmp\/[A-Za-z0-9._/-]+$/) &&
		!match(path, /(^|\/)\.{1,2}(\/|$)/);
}

require(length(ARGV) == 3 && temp_path(archive) && temp_path(destination), "Expected temporary paths");
require(lstat(archive)?.type == "file" && lstat(archive).size <= 12582912 &&
	!lstat(destination), "Invalid input archive or output path");
require(match(wanted, /^zapret2-v[0-9]+\.[0-9]+\.[0-9]+\/binaries\/linux-arm64\/nfqws2$/),
	"Invalid expected archive member");

let input = popen("/bin/busybox gzip -dc " + archive, "r");
require(input, "Cannot open the gzip stream");
let consumed = 0, output = null, found = false, members = {};

function read(size) {
	require(size <= chunk && consumed + size <= limit, "Expanded archive exceeds 16 MiB");
	let data = input.read(size);
	require(length(data) == size, "Truncated tar archive");
	consumed += size;
	return data;
}

try {
	for (let count = 0; ; count++) {
		let head = read(512);
		if (zero(head)) {
			require(zero(read(512)), "Missing tar terminator");
			let extra;
			while (length(extra = input.read(chunk))) {
				consumed += length(extra);
				require(consumed <= limit && zero(extra), "Unexpected data after tar terminator");
			}
			break;
		}
		require(count < 512, "Too many archive members");
		let sum = 0;
		for (let i = 0; i < 512; i++) sum += i >= 148 && i < 156 ? 32 : ord(head, i);
		require(sum == octal(substr(head, 148, 8)), "Invalid tar header checksum");
		let magic = substr(head, 257, 8), kind = substr(head, 156, 1);
		require(magic == "ustar\x0000" || magic == "ustar  \x00", "Unsupported tar header");
		require(kind == "0" || kind == "\x00" || kind == "5", "Unexpected tar member type");
		let name = name_field(substr(head, 0, 100));
		if (magic == "ustar\x0000") {
			let prefix = name_field(substr(head, 345, 155));
			if (prefix) name = prefix + "/" + name;
		}
		if (kind == "5") name = replace(name, /\/$/, "");
		require(match(name, /^[A-Za-z0-9._-]+(\/[A-Za-z0-9._-]+)*$/) &&
			!match(name, /(^|\/)\.{1,2}(\/|$)/) && !(name in members),
			"Unsafe or duplicate tar member");
		members[name] = true;
		let size = octal(substr(head, 124, 12));
		require((kind != "5" || size == 0) && octal(substr(head, 100, 8)) <= 511,
			"Invalid tar member metadata");
		let extract = name == wanted;
		if (extract) {
			require(kind != "5" && size >= 64 && size <= 1048576, "Invalid nfqws2 member");
			output = open(destination, "w");
			require(output, "Cannot write checked member");
			found = true;
		}
		for (let remaining = size; remaining > 0; ) {
			let data = read(min(remaining, chunk));
			if (extract) require(output.write(data) == length(data), "Cannot write checked member");
			remaining -= length(data);
		}
		if (extract) {
			require(output.close(), "Cannot close checked member");
			output = null;
		}
		let padding = (512 - size % 512) % 512;
		if (padding) require(zero(read(padding)), "Invalid tar padding");
	}
	require(input.close() == 0 && found, "Invalid gzip stream or missing nfqws2");
} catch (error) {
	if (output) output.close();
	if (found) unlink(destination);
	die(error + "\n");
}
