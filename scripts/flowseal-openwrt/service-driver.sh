#!/bin/sh
set -eu
set -o pipefail
export LC_ALL=C

[ "$#" -eq 2 ]
operation=$1
root=$2
tool=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
. "$tool/nft-state.sh"
. "$tool/capture.sh"
[ "$root" = /opt/zapret2/managed/active ] || exit 1
[ -f /opt/zapret2/managed-runtime-enabled ] && [ -x /etc/init.d/zapret2 ] || {
	printf '%s\n' 'Управляемая служба ещё не установлена' >&2
	exit 1
}
[ -z "$(pidof nfqws || true)" ] || {
	printf '%s\n' 'Обнаружен другой обработчик NFQUEUE (nfqws)' >&2
	exit 1
}

enabled=$(jq -er '.enabled|tostring|select(.=="true" or .=="false")' "$root/settings.json")
mode=$(jq -er '.offload' "$root/settings.json")

check_offload() {
	case "$mode" in
		hardware)
			tr '\000' '\n' </proc/device-tree/compatible | grep -Eq '^mediatek,mt79(81|86|88)$' ||
				{ printf '%s\n' 'Поддержка аппаратного ускорения для этого устройства не подтверждена.' >&2; return 1; } ;;
		software|none) ;;
		donttouch) return 0 ;;
		*) return 1 ;;
	esac
	if [ "$(uci -q get 'firewall.@defaults[0].flow_offloading' || true)" = 1 ]; then
		printf '%s\n' 'Общее ускорение включено в firewall OpenWrt. Zapret2 не меняет его настройки.' >&2
		return 1
	fi
}
service() {
	ZAPRET_CONFIG="$root/config" FLOWSEAL_INTERNAL_START=1 \
		ucode -e 'exit(system(["/etc/init.d/zapret2", ARGV[0]], 12000) == 0 ? 0 : 1)' -- "$1" 9>&-
}

process() {
	pid=$(pidof nfqws2) || return 1
	case "$pid" in ''|*[!0-9]*) return 1 ;; esac
	[ "/proc/$pid/exe" -ef "$root/nfq2/nfqws2" ]
}

table() { nft -j list table inet zapret2; }

verify_flowtable() {
	local data=$1 rendered
	printf '%s\n' "$data" | jq -e --arg mode "$mode" '
		[.nftables[] | .flowtable? // empty | select(.name=="ft")] |
		if $mode=="hardware" then length==1 and ((.[0].dev // [])|length)>0
		elif $mode=="software" then length==1
		else length==0 end' >/dev/null || return 1
	case "$mode" in
		hardware|software)
			# nft 1.1.6 omits flowtable flags in JSON.
			rendered=$(nft list flowtable inet zapret2 ft) || return 1
			if printf '%s\n' "$rendered" | grep -Eq '^[[:space:]]*flags[[:space:]]+.*offload([[:space:],;]|$)'; then
				[ "$mode" = hardware ]
			else
				[ "$mode" = software ]
			fi
			;;
	esac
}

verify() {
	if [ "$enabled" = false ]; then
		[ -z "$(pidof nfqws2 || true)" ] && table_quiescent zapret2
	else
		local data waits=0
		while ! { process && { [ "$operation" != verify-release ] ||
			awk '$1==300 {found=1} END {exit !found}' /proc/net/netfilter/nfnetlink_queue; }; }; do
			[ "$waits" -lt 4 ] || return 1
			sleep 1
			waits=$((waits+1))
		done
		data=$(table) || return 1
		local expected=true policy
		policy=$(capture_settings "$root/settings.json") || return 1
		if printf '%s\n' "$policy" | jq -e '.mode=="custom" and ([.tcp_out,.tcp_in,.udp_out,.udp_in]|all(.==0))' >/dev/null; then
			expected=false
		fi
		printf '%s\n' "$data" | jq -e --argjson expected "$expected" 'any(.nftables[] | .rule.expr[]?; .queue.num?==300)==$expected' >/dev/null &&
			verify_flowtable "$data"
	fi
}

case "$operation" in
	binding)
		[ "$enabled" = false ] || check_offload
		if [ "$enabled" = false ]; then
			table_quiescent zapret2 || exit 1
			data='{"nftables":[]}'
		else
			data=$(table) || exit 1
			verify_flowtable "$data" || exit 1
		fi
		{
			printf '%s\n' "$data" | jq -ceS '
				.nftables | map(select(has("metainfo")|not) |
				with_entries(.value |= (if type=="object" then del(.handle) else . end)) |
				if has("rule") then .rule.expr |= map(if has("counter") then {counter:null} else . end) else . end)'
			"$tool/cron-sync.sh" fingerprint
		} |
			sha256sum | cut -d' ' -f1
		;;
	stop) service stop ;;
	activate|restart)
		[ "$enabled" = false ] || check_offload
		"$tool/cron-sync.sh" sync "$root"
		[ "$enabled" = false ] || service start
		;;
	metadata) "$tool/cron-sync.sh" sync "$root" ;;
	boot-enable) /etc/init.d/zapret2 enable; /etc/init.d/zapret2 enabled ;;
	boot-disable) /etc/init.d/zapret2 disable; ! /etc/init.d/zapret2 enabled ;;
	dead) [ "$enabled" = true ] && [ -z "$(pidof nfqws2 || true)" ] ;;
	verify|verify-release) verify ;;
	*) exit 1 ;;
esac
