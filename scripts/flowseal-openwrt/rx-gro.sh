#!/bin/sh
set -eu
set -o pipefail
umask 077
state=${FLOWSEAL_STATE:-/opt/zapret2/managed}
sys=${FLOWSEAL_NET_SYSFS:-/sys/class/net}
file=$state/rx-gro.json
eth=${FLOWSEAL_ETHTOOL:-$(command -v ethtool || true)}

valid_name() {
	case "$1" in ''|*[!A-Za-z0-9_.-]*|.*) return 1 ;; esac
	[ "${#1}" -le 15 ]
}

physical() {
	[ -e "$sys/$1/device" ] || [ -n "$(cat "$sys/$1/phys_switch_id" 2>/dev/null || true)" ]
}

feature() {
	[ -n "$eth" ] && "$eth" -k "$1" 2>/dev/null |
		sed -n 's/^rx-gro-list: //p'
}

read_policy() {
	if [ -f "$file" ] && [ ! -L "$file" ]; then cat "$file"; else printf '%s\n' '{}'; fi
}

write_policy() {
	local temp
	[ -d "$state" ] && [ ! -L "$state" ]
	temp=$(mktemp "$state/.rx-gro.XXXXXX")
	if ! cat > "$temp" || ! mv -f "$temp" "$file"; then
		rm -f -- "$temp"
		return 1
	fi
	sync
}

apply_feature() {
	local name=$1 desired=$2 actual
	actual=$(feature "$name")
	[ "$actual" = "$desired" ] && return 0
	case "$actual" in on|off) ;; *) return 1 ;; esac
	"$eth" -K "$name" rx-gro-list "$desired" && [ "$(feature "$name")" = "$desired" ]
}

operation=$1; shift
if [ "$operation" = status ]; then
	[ "$#" -eq 0 ]
	[ -n "$eth" ] || { printf '%s\n' '[]'; exit 0; }
	policy=$(read_policy)
	for path in "$sys/"*; do
		name=${path##*/}
		valid_name "$name" && physical "$name" || continue
		actual=$(feature "$name")
		case "$actual" in on|off|'on [fixed]'|'off [fixed]') ;; *) actual=unavailable ;; esac
		jq -nc --arg name "$name" --arg actual "$actual" --argjson policy "$policy" \
			'{name:$name,actual:$actual,mode:($policy[$name].mode // "default")}'
	done | jq -sc .
	exit
fi

[ -d "$state" ] && [ ! -L "$state" ] && [ ! -L "$state/.rx-gro-lock" ] || exit 1
exec 5>>"$state/.rx-gro-lock"
flock -w 8 -x 5
for prior in "$state/".rx-gro.??????; do
	[ -f "$prior" ] || continue
	rm -f -- "$prior"
done
policy=$(read_policy)

case "$operation" in
	apply)
		[ "$#" -eq 0 ]
		rc=0
		for name in $(printf '%s\n' "$policy" | jq -r 'keys[]'); do
			valid_name "$name" && physical "$name" || continue
			desired=$(printf '%s\n' "$policy" | jq -er --arg name "$name" '.[$name].mode|select(.=="on" or .=="off")')
			apply_feature "$name" "$desired" || rc=1
		done
		exit "$rc"
		;;
	set)
		[ "$#" -eq 2 ]
		name=$1; desired=$2
		valid_name "$name" && physical "$name" || { echo RX_GRO_UNAVAILABLE >&2; exit 1; }
		actual=$(feature "$name")
		case "$actual" in on|off) ;; *) echo RX_GRO_UNAVAILABLE >&2; exit 1 ;; esac
		original=$(printf '%s\n' "$policy" | jq -r --arg name "$name" '.[$name].original // ""')
		case "$desired" in
			default)
				[ -n "$original" ] || exit 0
				apply_feature "$name" "$original" || { echo RX_GRO_APPLY_FAILED >&2; exit 1; }
				if ! printf '%s\n' "$policy" | jq -c --arg name "$name" 'del(.[$name])' | write_policy; then
					apply_feature "$name" "$actual" || :
					exit 1
				fi
				;;
			on|off)
				next=$(printf '%s\n' "$policy" |
					jq -c --arg name "$name" --arg mode "$desired" --arg original "${original:-$actual}" \
						'.[$name]={mode:$mode,original:$original}')
				apply_feature "$name" "$desired" || { echo RX_GRO_APPLY_FAILED >&2; exit 1; }
				if [ "$policy" != "$next" ] && ! printf '%s\n' "$next" | write_policy; then
					apply_feature "$name" "$actual" || :
					exit 1
				fi
				;;
			*) exit 1 ;;
		esac
		;;
	*) exit 1 ;;
esac
