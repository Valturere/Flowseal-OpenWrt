#!/bin/sh
set -eu
root=$(pwd -P)
case "$root" in /tmp/flowseal3-test.*) ;; *) exit 1 ;; esac
export FLOWSEAL_STATE=$root/store FLOWSEAL_VOLATILE=$root/volatile FLOWSEAL_LOCK=$root/lock
export FLOWSEAL_SEED=$root/seed FLOWSEAL_DRIVER=$root/driver FLOWSEAL_TEST_WATCHDOG=off
export FLOWSEAL_JOBS=$root/jobs FLOWSEAL_RPC_TOOL=$root/tools
export FLOWSEAL_PSTORE=$root/pstore
cat > "$FLOWSEAL_DRIVER" <<'DRIVER'
#!/bin/sh
case "$1" in
	binding) echo baseline | sha256sum | cut -d' ' -f1 ;;
	stop|activate|verify|restart|metadata) : ;;
	*) exit 1 ;;
esac
DRIVER
chmod 755 "$FLOWSEAL_DRIVER"
manager() { tools/manager.sh "$@"; }
active() { jq -er .active "$FLOWSEAL_STATE/state.json"; }
config=$FLOWSEAL_STATE/active/config
check() { grep -Fx "$1" "$config"; }
reject() { if "$@"; then echo "Unexpected acceptance: $*" >&2; exit 1; fi; }

manager bootstrap
first=$(active)
jq -e '.capture_policy=="performance" and .schedule_zone=="system"' "$FLOWSEAL_STATE/active/settings.json"
for pair in TCP_PKT_OUT=20 TCP_PKT_IN=10 UDP_PKT_OUT=5 UDP_PKT_IN=3; do check "NFQWS2_$pair"; done

draft() {
	jq -nc --arg base "$(active)" --arg ws "$1" --arg capture "$2" --argjson windows "$3" '
		{base:$base,preset:"general (ALT3)",ws:$ws,game:"all",ipset:"loaded",offload:"software",game_tcp:"",
		game_udp:"",fakes:{discord:"original",game:"original"},capture_policy:$capture,capture_windows:$windows}'
}
custom='{"tcp_out":0,"tcp_in":"keepalive","udp_out":7,"udp_in":0}'
draft disabled custom "$custom" | manager configure-v2
check NFQWS2_TCP_PKT_OUT=0
check NFQWS2_TCP_PKT_IN=keepalive
check NFQWS2_UDP_PKT_OUT=7
check NFQWS2_UDP_PKT_IN=0
draft disabled custom "$custom" | manager preview | jq -e '.capture|contains("NFQWS2_UDP_PKT_OUT=7")'
second=$(active)
draft ws-disorder custom "$custom" | reject manager configure-v2
draft ws-disorder performance '{}' | reject manager configure-v2
draft disabled custom '{"tcp_out":0,"tcp_in":2,"udp_out":0,"udp_in":65536}' | reject manager configure-v2
[ "$(active)" = "$second" ]
draft ws-disorder compatibility '{}' | manager configure-v2
check NFQWS2_TCP_PKT_IN=keepalive
reject manager capture-policy performance
manager revert
[ "$(active)" = "$second" ]
draft disabled performance '{}' | manager configure-v2
jq -e '.capture_policy=="performance"' "$FLOWSEAL_STATE/active/settings.json"

mkdir "$FLOWSEAL_PSTORE"
dd if=/dev/zero of="$FLOWSEAL_PSTORE/dmesg-ramoops-0" bs=1024 count=100 2>/dev/null
printf '\nlast line\n' >> "$FLOWSEAL_PSTORE/dmesg-ramoops-0"
tools/pstore.sh
dump=$FLOWSEAL_STATE/last-crash.txt
[ "$(wc -c < "$dump")" -le 65536 ]
grep -aq 'last line' "$dump"
grep -aqF '[truncated:' "$dump"
before=$(ls -i "$dump")
tools/pstore.sh
[ "$before" = "$(ls -i "$dump")" ]
test -s "$FLOWSEAL_PSTORE/dmesg-ramoops-0"
printf '{}' | ucode tools/flowseal-rpc.uc call diagnostics | jq -e '.crash.bytes > 0'
printf '{}' | ucode tools/flowseal-rpc.uc call crash | jq -er .data |
	ucode -e 'import { readfile } from "fs"; print(b64dec(trim(readfile("/dev/stdin"))));' | cmp - "$dump"
printf '%s' '{"action":"rx-gro","args":{"name":"../wan","mode":"off"}}' |
	ucode tools/flowseal-rpc.uc call start | jq -e '.error=="RX_GRO_UNAVAILABLE"'
echo PERFORMANCE_RELEASE_REGRESSION_OK
