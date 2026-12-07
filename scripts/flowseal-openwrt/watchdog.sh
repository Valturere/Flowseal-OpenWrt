#!/bin/sh
set -eu
tool=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
state=${FLOWSEAL_STATE:-/opt/zapret2/managed}
lock=${FLOWSEAL_LOCK:-/var/lock/flowseal-lists/lock}
nonce=$1 pid=$2 birth=$3
matches() { [ "$(jq -r '.nonce // ""' "$state/pending" 2>/dev/null || true)" = "$nonce" ]; }
same_process() { [ "$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null || true)" = "$birth" ]; }
checks=0
while matches && same_process && [ "$checks" -lt 40 ]; do
	sleep 1
	checks=$((checks+1))
done
matches || exit 0
if same_process; then kill -KILL "$pid" || true; fi
checks=0
[ -f "$lock" ] && [ ! -L "$lock" ] || exit 1
exec 8<"$lock"
while matches && [ "$checks" -lt 12 ]; do
	if flock -n -x 8; then
		exec 8>&-
		"$tool/manager.sh" recover && exit 0
		break
	fi
	sleep 1
	checks=$((checks+1))
done
matches && logger -t flowseal 'NEEDS_REVIEW: восстановление оставило проверяемый pending'
exit 0
