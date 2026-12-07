#!/bin/sh
set -eu
root=$(pwd -P)
case "$root" in /tmp/flowseal3-test.*) ;; *) exit 1 ;; esac

export FLOWSEAL_STATE=$root/store FLOWSEAL_VOLATILE=$root/volatile FLOWSEAL_LOCK=$root/lock
export FLOWSEAL_SEED=$root/seed FLOWSEAL_DRIVER=$root/driver FLOWSEAL_TEST_WATCHDOG=off
export FLOWSEAL_JOBS=$root/jobs FLOWSEAL_RPC_TOOL=$root/tools
export FLOWSEAL_TEST_ROOT=$root
cat > "$FLOWSEAL_DRIVER" <<'DRIVER'
#!/bin/sh
set -eu
case "$1" in
	binding) printf '%s\n' driver | sha256sum | cut -d' ' -f1 ;;
	stop) printf '%s\n' stop >> "$FLOWSEAL_TEST_ROOT/driver.log" ;;
	activate|restart|metadata|verify|boot-enable|boot-disable) : ;;
	*) exit 1 ;;
esac
DRIVER
chmod 755 "$FLOWSEAL_DRIVER"

manager() { "$root/tools/manager.sh" "$@"; }
active() { jq -er .active "$FLOWSEAL_STATE/state.json"; }
reject() { if "$@" > "$root/expected.log" 2>&1; then echo "Ожидался отказ: $*" >&2; exit 1; fi; }

manager bootstrap
first=$(active)
jq -n --arg base "$first" '{base:$base,time:"05:31",zone:"+04:00",enabled:true,lists:{}}' |
	manager lists-config
[ ! -e "$root/driver.log" ]
next=$(active)
jq -n --arg base "$next" '{base:$base,time:"05:30",zone:"+04:00",enabled:true,
	lists:{"zapret-hosts-user.txt":"test.example\n","zapret-hosts-google.txt":""}}' |
	manager lists-config
[ "$(grep -c stop "$root/driver.log")" -eq 1 ]
grep -qx test.example "$FLOWSEAL_STATE/active/ipset/zapret-hosts-user.txt"
[ ! -s "$FLOWSEAL_STATE/active/ipset/zapret-hosts-google.txt" ]
jq -n --arg base "$next" '{base:$base,time:"05:30",zone:"+04:00",enabled:true,lists:{}}' |
	reject manager lists-config

snapshot=$(active)
jq -nc '{preset:"general (ALT3)",ws:"disabled",game:"disabled",ipset:"loaded",offload:"software",game_tcp:"",game_udp:"",
	fakes:{discord:"original",game:"original"}}' | manager preview > preview.json
jq -e '(.active|contains("--qnum=300")) and (.draft|contains("/active/ipset/")) and (.editor|contains("ipset/selected.txt"))' preview.json >/dev/null
jq -nc '{action:"preview",args:{},contents:({preset:"general (ALT3)",ws:"disabled",game:"disabled",ipset:"loaded",
	offload:"software",game_tcp:"",game_udp:"",fakes:{discord:"original",game:"original"}}|tojson)}' |
	ucode tools/flowseal-rpc.uc call start | jq -e '.id' >/dev/null
attempt=0
while [ "$attempt" -lt 12 ]; do
	if printf '{}' | ucode tools/flowseal-rpc.uc call job | jq -e '.job.preview.draft|contains("--qnum=300")' >/dev/null 2>&1; then break; fi
	sleep 1
	attempt=$((attempt+1))
done
[ "$attempt" -lt 12 ]
jq -n --slurpfile p preview.json '{name:"Проверка ALT3",description:"Изолированная копия",text:$p[0].editor}' |
	manager strategy-save
[ "$snapshot" = "$(active)" ]
id=$(jq -er 'keys[0]' "$FLOWSEAL_STATE/custom.json")
jq -n '{name:"Ошибка",description:"",text:"--wf-tcp-out=443\n--wf-udp-out=443\n--hostlist=/etc/passwd\n"}' |
	reject manager strategy-save
jq -n '{name:"Lua",description:"",text:"--wf-tcp-out=443\n--wf-udp-out=443\n--lua-init=print(1)\n"}' |
	reject manager strategy-save
manager configure "$id" disabled disabled loaded software '' '' quic_initial_www_google_com.bin original
cmp "$FLOWSEAL_STATE/active/bin/ACTIVE_DISCORD_UDP.bin" "$FLOWSEAL_STATE/active/bin/quic_initial_www_google_com.bin"
reject manager strategy-delete "$id"
manager revert
[ "$snapshot" = "$(active)" ]
manager strategy-delete "$id"
jq -e 'length==0' "$FLOWSEAL_STATE/custom.json" >/dev/null
for mode in hardware none donttouch software; do
	manager offload "$mode"
	grep -qx "FLOWOFFLOAD=$mode" "$FLOWSEAL_STATE/active/config"
done
manager autostart true
manager autostart false
printf '%s\n' 'Пакет списков, конфликт поколений, предпросмотр, пользовательская стратегия, fake, offloading и автозапуск прошли стенд.'
