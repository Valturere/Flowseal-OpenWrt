#!/bin/sh
set -eu
set -o pipefail
umask 077
state=${FLOWSEAL_STATE:-/opt/zapret2/managed}
pstore=${FLOWSEAL_PSTORE:-/sys/fs/pstore}
file=$state/last-crash.txt
limit=65536
[ -d "$pstore" ] && [ -d "$state" ] && [ ! -L "$state" ] || exit 0
lock=/var/lock/flowseal-pstore
[ ! -L "$lock" ]
exec 4>>"$lock"
flock -w 10 -x 4
for prior in "$state"/.pstore.??????; do
	[ -f "$prior" ] || continue
	rm -f -- "$prior"
done

fingerprint() {
	local path
	for path in "$pstore"/dmesg-* "$pstore"/console-* "$pstore"/pmsg-* "$pstore"/ftrace-*; do
		[ -f "$path" ] && [ ! -L "$path" ] || continue
		case "${path##*/}" in *[!A-Za-z0-9_.-]*) continue ;; esac
		sha256sum "$path" || return 1
	done
}

first=$(fingerprint)
[ -n "$first" ] || exit 0
digest=$(printf '%s' "$first" | sha256sum | cut -d' ' -f1)
[ "$(head -n 1 "$file" 2>/dev/null || true)" != "sha256=$digest" ] || exit 0
count=$(printf '%s\n' "$first" | wc -l)
chunk=$(((limit - 1024) / count - 1024))
[ "$chunk" -gt 0 ] || chunk=0
temp=$(mktemp "$state/.pstore.XXXXXX")
trap 'rm -f -- "$temp"' EXIT
trap 'exit 1' HUP INT TERM
{
	printf 'sha256=%s\ncaptured_utc=%s\nboot_id=%s\n' "$digest" "$(date -u +%FT%TZ)" "$(cat /proc/sys/kernel/random/boot_id)"
	watchdog=$(cat /sys/class/watchdog/watchdog0/bootstatus 2>/dev/null || true)
	printf 'watchdog_bootstatus=%s\n' "${watchdog:-unavailable}"
	printf '%s\n' "$first" | while read -r hash path; do
		size=$(wc -c < "$path")
		printf '\n--- %s (%s bytes, sha256 %s) ---\n' "${path##*/}" "$size" "$hash"
		if [ "$size" -gt "$chunk" ]; then
			printf '[truncated: last %s bytes]\n' "$chunk"
			tail -c "$chunk" "$path"
		else
			cat "$path"
		fi
		printf '\n'
	done
} > "$temp"
[ "$first" = "$(fingerprint)" ] && [ "$(wc -c < "$temp")" -le "$limit" ]
mv -f "$temp" "$file"
sync
