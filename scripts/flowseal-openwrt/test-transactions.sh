#!/bin/sh
set -eu
export LC_ALL=C
root=$(pwd -P)
case "$root" in /tmp/flowseal3-test.*) ;; *) exit 1 ;; esac

export FLOWSEAL_STATE=$root/store FLOWSEAL_VOLATILE=$root/volatile FLOWSEAL_LOCK=$root/shared/lock
export FLOWSEAL_SEED=$root/seed FLOWSEAL_DRIVER=$root/driver FLOWSEAL_SIM=$root/sim
export FLOWSEAL_TEST_WATCHDOG=off FLOWSEAL_JOBS=$root/jobs FLOWSEAL_RPC_TOOL=$root/tools
mkdir -p "$FLOWSEAL_SIM"
cat > "$FLOWSEAL_DRIVER" <<'DRIVER'
#!/bin/sh
set -eu
settings=$2/settings.json
sim=$FLOWSEAL_SIM
case "$1" in
	binding)
		[ -f "$sim/nft" ] || printf '%s\n' disabled > "$sim/nft"
		sha256sum "$sim/nft" | cut -d' ' -f1
		;;
	stop)
		if [ -f "$sim/cut-before" ]; then rm "$sim/cut-before"; kill -KILL "$PPID"; fi
		;;
	activate|restart)
		if [ -f "$sim/refuse-generation" ] && [ "$(cat "$sim/refuse-generation")" = "$(readlink "$2")" ]; then
			exit 1
		fi
		rm -f "$sim/dead"
		jq -c '{offload,enabled,preset,ws,game,ipset}' "$settings" > "$sim/nft"
		if [ -f "$sim/cut-after" ]; then rm "$sim/cut-after"; kill -KILL "$PPID"; fi
		;;
	reload|metadata) : ;;
	verify|verify-release)
		[ ! -f "$sim/dead" ] || exit 1
		if [ -f "$sim/fail-once" ]; then rm "$sim/fail-once"; exit 1; fi
		[ -s "$2/active.args" ]
		;;
	dead) [ -f "$sim/dead" ] ;;
	*) exit 1 ;;
esac
DRIVER
chmod 755 "$FLOWSEAL_DRIVER"

# Нормализуем модель начального состояния, чтобы возможный возврат
# к нему проверял тот же fingerprint.
printf '%s\n' '{"offload":"software","enabled":false,"preset":"general","ws":"disabled","game":"disabled","ipset":"loaded"}' > "$FLOWSEAL_SIM/nft"
manager() { "$root/tools/manager.sh" "$@"; }
active() { jq -er '.active' "$FLOWSEAL_STATE/state.json"; }
same() {
	[ "$(active)" = "$1" ] && [ "$(readlink "$FLOWSEAL_STATE/active")" = "generations/$1" ] &&
		[ ! -e "$FLOWSEAL_STATE/pending" ]
}
reject() { if "$@" > "$root/expected.log" 2>&1; then printf '%s\n' "Ожидается отказ: $*" >&2; exit 1; fi; }

manager bootstrap
manager capture-policy compatibility
first=$(active)
[ "$(manager update-lists)" = 'NO_CHANGE files=5' ]
manager select 'general (ALT3)' ws-fake udp none
second=$(active)
[ "$first" != "$second" ]
binary=$FLOWSEAL_STATE/active/nfq2/nfqws2
[ "$binary" -ef "$FLOWSEAL_STATE/generations/$first/nfq2/nfqws2" ]
grep -q 'ws-fake' "$FLOWSEAL_STATE/active/settings.json"
grep -q 'FLOWOFFLOAD=software' "$FLOWSEAL_STATE/active/config"

mkdir -m 700 "$FLOWSEAL_VOLATILE/pending-flow"
jq 'del(.presets["general (ALT3)"])' "$FLOWSEAL_STATE/active/catalog.json" > "$FLOWSEAL_VOLATILE/pending-flow/catalog.json"
(cd "$FLOWSEAL_VOLATILE/pending-flow"; sha256sum ./catalog.json > SHA256SUMS)
artifact=$(sha256sum "$FLOWSEAL_VOLATILE/pending-flow/SHA256SUMS" | cut -d' ' -f1)
jq -n --arg base "$second" --arg artifact "$artifact" '{base:$base,artifact:$artifact}' > "$FLOWSEAL_VOLATILE/pending-flow/ready.json"
confirmation=$(sha256sum "$FLOWSEAL_VOLATILE/pending-flow/ready.json" | cut -d' ' -f1)
reject manager apply-flow "$confirmation"
same "$second"

before=$(active)
touch "$FLOWSEAL_SIM/fail-once"
reject manager offload none
same "$before"

touch "$FLOWSEAL_SIM/cut-before"
reject manager offload none
[ -f "$FLOWSEAL_STATE/pending" ]
manager recover
same "$before"

touch "$FLOWSEAL_SIM/cut-after"
reject manager offload none
[ -f "$FLOWSEAL_STATE/pending" ]
[ "$(readlink "$FLOWSEAL_STATE/active")" != "generations/$before" ]
rm -rf -- "$FLOWSEAL_VOLATILE"
rm -f -- "$FLOWSEAL_SIM/nft"
manager before-start
same "$before"
"$FLOWSEAL_DRIVER" activate "$FLOWSEAL_STATE/active"
manager recover

manager offload none
grep -q 'FLOWOFFLOAD=none' "$FLOWSEAL_STATE/active/config"
manager revert
same "$before"
grep -q 'FLOWOFFLOAD=software' "$FLOWSEAL_STATE/active/config"

printf '%s\n' 'stage3.example' | manager set-user-list zapret-hosts-user.txt
grep -qx 'stage3.example' "$FLOWSEAL_STATE/active/ipset/zapret-hosts-user.txt"
manager set-user-list zapret-hosts-user.txt < /dev/null
[ ! -s "$FLOWSEAL_STATE/active/ipset/zapret-hosts-user.txt" ]
reject manager set-user-list ../../etc/passwd
reject manager select 'неизвестная стратегия' disabled disabled loaded
manager auto-lists false
[ "$(manager update-lists scheduled)" = DISABLED ]

held=$(active)
(flock -x 8; reject manager offload none) 8>>"$FLOWSEAL_LOCK"
same "$held"
cp "$FLOWSEAL_SIM/nft" "$FLOWSEAL_SIM/before"
printf 'foreign change\n' > "$FLOWSEAL_SIM/nft"
reject manager offload none
same "$held"
mv -f "$FLOWSEAL_SIM/before" "$FLOWSEAL_SIM/nft"
manager recover

touch "$FLOWSEAL_SIM/dead"
[ "$(manager recover)" = 'RECOVERED active' ]
same "$held"

touch "$FLOWSEAL_SIM/dead"
readlink "$FLOWSEAL_STATE/active" > "$FLOWSEAL_SIM/refuse-generation"
fallback=$(jq -er '.previous' "$FLOWSEAL_STATE/state.json")
manager recover
same "$fallback"

confirmation=$(manager prepare-core v1.0.8 | tail -n 1)
jq -e '.validation=="static-v1"' "$FLOWSEAL_VOLATILE/pending-core/ready.json" >/dev/null
manager apply-core "$confirmation"

base=$(active)
before_list=$FLOWSEAL_STATE/generations/$base/ipset/flowseal-general.txt
before_list_sha=$(sha256sum "$before_list" | cut -d' ' -f1)
list_candidate=$FLOWSEAL_VOLATILE/pending-lists
mkdir -p "$list_candidate/ipset"
cp "$FLOWSEAL_STATE/active/lists.json" "$list_candidate/"
for file in flowseal-general.txt flowseal-google.txt flowseal-exclude.txt flowseal-ip4.txt flowseal-ip-exclude4.txt; do
	cp "$FLOWSEAL_STATE/active/ipset/$file" "$list_candidate/ipset/$file"
done
{ cat "$before_list"; printf '%s\n' 'stage4-acceptance.example'; } |
	sort -u > "$list_candidate/ipset/flowseal-general.txt.next"
mv -f "$list_candidate/ipset/flowseal-general.txt.next" "$list_candidate/ipset/flowseal-general.txt"
(cd "$list_candidate"; sha256sum lists.json ipset/*.txt > SHA256SUMS)
manifest=$(sha256sum "$list_candidate/SHA256SUMS" | cut -d' ' -f1)
jq -n --arg base "$base" --arg manifest "$manifest" '{base:$base,manifest:$manifest}' > "$list_candidate/review.json"
confirmation=$(sha256sum "$list_candidate/review.json" | cut -d' ' -f1)
touch "$FLOWSEAL_SIM/fail-once"
reject manager apply-lists "$confirmation"
same "$base"
manager apply-lists "$confirmation"
[ "$(sha256sum "$before_list" | cut -d' ' -f1)" = "$before_list_sha" ]
grep -qx 'stage4-acceptance.example' "$FLOWSEAL_STATE/active/ipset/flowseal-general.txt"
cmp -s "$FLOWSEAL_STATE/active/ipset/zapret-hosts-user.txt" "$FLOWSEAL_STATE/generations/$base/ipset/zapret-hosts-user.txt"

around=$(active)
export FLOWSEAL_TEST_WATCHDOG=on
touch "$FLOWSEAL_SIM/cut-after"
reject manager offload none
attempt=0
while [ -f "$FLOWSEAL_STATE/pending" ] && [ "$attempt" -lt 12 ]; do
	sleep 1
	attempt=$((attempt+1))
done
same "$around"

rpc() { ucode tools/flowseal-rpc.uc "$@"; }
rpc list | jq -e 'keys==["crash","diagnostics","get_list","get_strategy","job","start","status"]' >/dev/null
printf '{}' | rpc call status | jq -e '.initialized and (.presets|length)==24' >/dev/null
printf '%s' '{"name":"../../etc/passwd"}' | rpc call get_list | jq -e '.error' >/dev/null
printf '%s' '{"action":"apply-core","args":{"sha256":"unexpected"},"contents":""}' |
	rpc call start | jq -e '.error' >/dev/null
printf '%s' '{"action":"configure;false","args":{},"contents":""}' |
	rpc call start | jq -e '.error' >/dev/null
printf '%s' '{"action":"schedule","args":{"time":"05:42"},"contents":""}' |
	rpc call start | jq -e '.id' >/dev/null
attempt=0
while [ "$attempt" -lt 30 ]; do
	status=$(printf '{}' | rpc call job | jq -er '.job.state')
	[ "$status" = running ] || break
	sleep 1
	attempt=$((attempt+1))
done
[ "$status" = ok ]
[ "$(jq -er .update_at "$FLOWSEAL_STATE/active/settings.json")" = 05:42 ]

[ "$(find "$FLOWSEAL_STATE/generations" -mindepth 1 -maxdepth 1 -type d | wc -l)" -eq 2 ]
du -sk "$FLOWSEAL_STATE" "$FLOWSEAL_VOLATILE"
printf '%s\n' 'Проверены пять списков, SIGKILL, восстановление без RAM и watchdog, переключение, ядро, четыре RPC-метода и отказ на опасных аргументах'
