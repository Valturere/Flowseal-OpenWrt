# Штатная остановка Zapret может оставить пустую таблицу с наборами.
table_quiescent() {
	local name=$1 data
	case "$name" in zapret|zapret2) ;; *) return 1 ;; esac
	if data=$(nft -j list table inet "$name" 2>/dev/null); then
		printf '%s\n' "$data" | jq -e 'all(.nftables[]; (.chain.hook?==null) and
			(.flowtable?==null) and (all(.rule.expr[]?; has("queue")|not)))' >/dev/null
	else
		nft -j list tables | jq -e --arg name "$name" 'all(.nftables[]; .table.name? != $name or .table.family? != "inet")' >/dev/null
	fi
}
