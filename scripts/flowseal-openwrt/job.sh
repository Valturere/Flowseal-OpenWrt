#!/bin/sh
set -eu
set -o pipefail
umask 077
tool=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
ram=${FLOWSEAL_JOBS:-/tmp/flowseal-jobs}

valid_action() {
	case "$1" in
		configure|configure-v2|enable|restart|revert|recover|auto-lists|schedule|set-user-list|lists-config|update-lists|apply-lists|check-release|prepare-flow|prepare-core|apply-flow|apply-core|cancel-flow|cancel-core|preview|strategy-save|strategy-delete|autostart|rx-gro) return 0 ;;
	esac
	return 1
}

run_job() {
	local action=$1 rc=0 at state summary reference limit=8192
	shift
	[ "$action" != preview ] || limit=262144
	"$tool/manager.sh" "$action" "$@" 8>&- 2>&1 | tail -c "$limit" > "$job/log" || rc=$?
	at=$(date -u +%FT%TZ)
	state=ok
	[ "$rc" -eq 0 ] || state=error
	if grep -q '^NEEDS_REVIEW ' "$job/log"; then state=review; fi
	reference=
	case "$action:$state" in
		prepare-flow:ok|prepare-core:ok) reference=$(tail -n 1 "$job/log") ;;
		update-lists:review) reference=$(awk '$1=="NEEDS_REVIEW"{print $2}' "$job/log" | tail -n 1) ;;
	esac
	printf '%s\n' "$reference" | grep -Eq '^[a-f0-9]{64}$' || reference=
	summary=$(tail -n 1 "$job/log")
	if [ "$action:$state" = check-release:ok ]; then summary='Версии проверены'; fi
	if [ "$action:$state" = preview:ok ]; then summary='Предпросмотр готов'; fi
	comparison=null
	if [ "$action" = prepare-flow ]; then
		comparison=$(grep '^{' "$job/log" | jq -cs '[.[] | select(.added|type=="array")] | last // null' || printf null)
	fi
	jq -n --arg id "$(basename "$job")" --arg action "$action" --arg at "$at" --arg state "$state" \
		--arg summary "$summary" --arg reference "$reference" --argjson rc "$rc" --argjson comparison "$comparison" \
		'{id:$id,action:$action,at:$at,state:$state,rc:$rc,summary:$summary,reference:$reference,comparison:$comparison}' \
		> "$job/result.new"
	mv -f "$job/result.new" "$job/result"
	case "$action" in
		update-lists|apply-lists) cp "$job/result" "$ram/lists.new"; mv -f "$ram/lists.new" "$ram/lists" ;;
		prepare-flow|prepare-core) cp "$job/result" "$ram/$action.new"; mv -f "$ram/$action.new" "$ram/$action" ;;
	esac
	rm -f "$job/input"
}

[ "$#" -ge 2 ] && [ "$1" = start ] || exit 1
shift
input=
if [ "$1" = --input ]; then
	[ "$#" -ge 3 ] || exit 1
	input=$2
	printf '%s\n' "$input" | grep -Eq '^/proc/[1-9][0-9]*/fd/[0-9]+$' || exit 1
	[ -f "$input" ] && readlink "$input" | grep -Eq '^/tmp/flowseal-rpc\.[A-Za-z0-9]{6} \(deleted\)$' || exit 1
	shift 2
	case "$1" in
		set-user-list) limit=262144 ;;
		lists-config) limit=6291456 ;;
		preview|strategy-save|configure-v2) limit=65536 ;;
		*) exit 1 ;;
	esac
	[ "$(wc -c < "$input")" -le "$limit" ] || exit 1
fi
valid_action "$1" || exit 1
mkdir -p "$ram"
[ ! -L "$ram" ] && [ "$(ucode "$tool/flowseal.uc" owner "$ram")" = 0 ] || exit 1
chmod 700 "$ram"
[ ! -L "$ram/lock" ] || exit 1
exec 8>>"$ram/lock"
if ! flock -n -x 8; then
	printf '%s\n' '{"error":"Уже выполняется другая операция"}'
	exit 0
fi
for prior in "$ram/job."*; do
	[ ! -d "$prior" ] || rm -rf -- "$prior"
done
job=$(mktemp -d "$ram/job.XXXXXX")
if [ -n "$input" ]; then cp "$input" "$job/input"; else : > "$job/input"; fi
jq -n --arg id "$(basename "$job")" --arg action "$1" '{id:$id,action:$action,state:"running"}' > "$job/result"
printf '%s\n' "$(basename "$job")" > "$ram/current.new"
mv -f "$ram/current.new" "$ram/current"
(trap '' HUP; run_job "$@") < "$job/input" >/dev/null 2>&1 &
cat "$job/result"
