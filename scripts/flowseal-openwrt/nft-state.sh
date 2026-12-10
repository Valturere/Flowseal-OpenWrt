# Штатная остановка Zapret2 может оставить пустую таблицу с наборами.
table_quiescent() {
	local name=$1 data
	[ "$name" = zapret2 ] || return 1
	if data=$(nft -j list table inet "$name" 2>/dev/null); then
		printf '%s\n' "$data" | jq -e 'all(.nftables[]; (.chain.hook?==null) and
			(.flowtable?==null) and (all(.rule.expr[]?; has("queue")|not)))' >/dev/null
	else
		nft -j list tables | jq -e --arg name "$name" 'all(.nftables[]; .table.name? != $name or .table.family? != "inet")' >/dev/null
	fi
}

no_nfqueue_conflict() {
	local queues=/proc/net/netfilter/nfnetlink_queue
	[ -z "$(pidof nfqws nfqws2 || true)" ] || return 1
	if [ -e "$queues" ] && ! awk 'NF {exit 1}' "$queues"; then return 1; fi
	nft -j list ruleset |
		jq -e 'all(.nftables[]; all(.rule.expr[]?; has("queue")|not))' >/dev/null
}
