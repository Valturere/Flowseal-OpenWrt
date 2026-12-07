# Правила отбора соответствуют действующему updater Zapret1.
coverage() {
	awk -F'[/ .]' '{v=(($1*256+$2)*256+$3)*256+$4; printf "%.0f %.0f\n",v,v+2^(32-$5)-1}' "$1" |
		sort -n -k1,1 -k2,2 |
		awk 'NR==1{s=$1;e=$2;next} $1<=e+1{if($2>e)e=$2;next} {n+=e-s+1;s=$1;e=$2} END{if(NR)n+=e-s+1;printf "%.0f\n",n}'
}

safe_diff() {
	local name=$1 old=$2 new=$3 before after
	awk 'NR==FNR{o[$0]=1;n++;next} {if(!($0 in o))a++;else delete o[$0];m++} END{for(k in o)r++; if(m<n*.8 || m>n*1.2 || a+r>n*.25)exit 1}' "$old" "$new" ||
		{ printf '%s\n' 'large_record_diff'; return 1; }
	case "$name" in
		flowseal-ip*)
			awk 'NR==FNR{o[$0]=1;next} {if(!($0 in o)){split($0,p,"/");if(p[2]<16)bad=1}else delete o[$0]} END{for(k in o){split(k,p,"/");if(p[2]<16)bad=1}exit bad}' "$old" "$new" ||
				{ printf '%s\n' 'large_prefix_change'; return 1; }
			before=$(coverage "$old")
			after=$(coverage "$new")
			awk -v a="$before" -v b="$after" 'BEGIN{exit !(b>=a*.9 && b<=a*1.1)}' ||
				{ printf '%s\n' 'large_address_coverage_diff'; return 1; }
			;;
	esac
}

list_summary() {
	local name=$1 old=$2 new=$3 reason=$4 stats
	stats=$(awk 'NR==FNR {a[$0]=1; before++; next}
		{after++; if ($0 in a) delete a[$0]; else added++}
		END {for(k in a)removed++; printf "[%d,%d,%d,%d]",before,after,added,removed}' "$old" "$new")
	jq -cn --arg name "$name" --arg reason "$reason" --argjson counts "$stats" \
		'{name:$name,before:$counts[0],after:$counts[1],added:$counts[2],removed:$counts[3],reason:$reason}'
}

save_review() {
	local candidate=$WORK/downloaded name confirmed
	(cd "$candidate"; sha256sum lists.json; jq -r '.official_lists[]' "$CONTRACT" |
		while IFS= read -r name; do sha256sum "ipset/$name"; done) > "$candidate/SHA256SUMS"
	jq -n --arg base "$ACTIVE" --arg commit "$(jq -er .commit "$candidate/lists.json")" \
		--arg set "$(hash "$candidate/SHA256SUMS")" --slurpfile changes "$WORK/diff.jsonl" \
		'{base:$base,commit:$commit,manifest:$set,changes:$changes}' > "$candidate/review.json"
	confirmed=$(hash "$candidate/review.json")
	rm -rf -- "$VOLATILE/pending-lists"
	mv "$candidate" "$VOLATILE/pending-lists"
	printf 'NEEDS_REVIEW %s\n' "$confirmed"
}

update_lists() {
	local changed=0 exclusions=0 review=0 name current new reason
	[ "${1:-manual}" != scheduled ] || [ "$(jq -er '.auto_lists|tostring' "$HOME_DIR/active/settings.json")" = true ] || {
		printf '%s\n' DISABLED; return 0
	}
	work_begin
	copy_image
	"$TOOL/release.sh" prepare-lists "$WORK/downloaded"
	jq -r '.official_lists[]' "$CONTRACT" > "$WORK/list-names"
	: > "$WORK/diff.jsonl"
	while IFS= read -r name; do
		current=$IMAGE/ipset/$name
		new=$WORK/downloaded/ipset/$name
		if ! cmp -s "$current" "$new"; then
			if reason=$(safe_diff "$name" "$current" "$new"); then :; else review=1; fi
			list_summary "$name" "$current" "$new" "$reason" >> "$WORK/diff.jsonl"
			cp -f "$new" "$current"
			changed=$((changed+1))
			case "$name" in *exclude*) exclusions=$((exclusions+1)) ;; esac
		fi
	done < "$WORK/list-names"
	if [ "$exclusions" -gt 0 ] && [ "$changed" -gt 1 ]; then
		printf '%s\n' '{"reason":"dependent_include_exclude_changes"}' >> "$WORK/diff.jsonl"
		review=1
	fi
	[ "$changed" -ne 0 ] || { rm -rf -- "$VOLATILE/pending-lists"; printf '%s\n' 'NO_CHANGE files=5'; return 0; }
	if [ "$review" -eq 1 ]; then save_review; return 0; fi
	cp -f "$WORK/downloaded/lists.json" "$IMAGE/lists.json"
	apply_image restart
	rm -rf -- "$VOLATILE/pending-lists"
}

apply_lists() {
	local confirmed=$1 candidate=$VOLATILE/pending-lists name mode
	hexid "$confirmed" || fail 'Требуется SHA-256 рассмотренного набора'
	[ "$(hash "$candidate/review.json")" = "$confirmed" ] || fail 'Предложение изменилось'
	work_begin
	copy_image
	[ "$(jq -er '.base' "$candidate/review.json")" = "$ACTIVE" ] || fail 'Активное поколение изменилось. Проверьте списки заново'
	[ "$(hash "$candidate/SHA256SUMS")" = "$(jq -er '.manifest' "$candidate/review.json")" ] ||
		fail 'Хэши списка изменились'
	(cd "$candidate"; sha256sum -c SHA256SUMS >/dev/null) || fail 'Проверка SHA-256 не прошла'
	jq -r '.official_lists[]' "$CONTRACT" > "$WORK/list-names"
	while IFS= read -r name; do
		mode=host
		case "$name" in flowseal-ip*) mode=ip4 ;; esac
		[ -s "$candidate/ipset/$name" ] &&
			awk -v MODE="$mode" -f "$TOOL/flowseal-validate.awk" "$candidate/ipset/$name" > "$WORK/list.checked" ||
			fail "Некорректный список: $name"
		sort -u "$WORK/list.checked" > "$WORK/list.sorted"
		cmp -s "$WORK/list.sorted" "$candidate/ipset/$name" || fail "Ненормализованный список: $name"
		if ! cmp -s "$IMAGE/ipset/$name" "$candidate/ipset/$name"; then
			cp -f "$candidate/ipset/$name" "$IMAGE/ipset/$name"
		fi
	done < "$WORK/list-names"
	cp -f "$candidate/lists.json" "$IMAGE/lists.json"
	apply_image restart
	rm -rf -- "$candidate"
}
