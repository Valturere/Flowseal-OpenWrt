#!/bin/sh
set -eu
set -o pipefail
umask 077
root=/opt/zapret2
saved=$root/manager-upgrade
lock=/var/lock/flowseal-lists/lock
gate=/etc/init.d/flowseal-upgrade
old_hook=etc/hotplug.d
fail() { printf '%s\n' "$*" >&2; exit 1; }

lock_begin() {
	local parent=${lock%/*}
	[ ! -L "$parent" ] || return 1
	mkdir -m 700 "$parent" 2>/dev/null || :
	[ -d "$parent" ] && [ "$(ls -ldn "$parent" | awk '{print $3}')" = 0 ] && [ ! -L "$lock" ] || return 1
	exec 9>>"$lock"
	flock -w 25 -x 9
}

write_path() {
	local from=$1 to=$2 staged
	mkdir -p "${to%/*}"
	staged=$(mktemp "${to%/*}/.flowseal-upgrade.XXXXXX")
	if [ -L "$from" ]; then
		rm -f -- "$staged"
		ln -s "$(readlink "$from")" "$staged" || return 1
	elif ! cp -p "$from" "$staged"; then
		rm -f -- "$staged"
		return 1
	fi
	if ! mv -fT "$staged" "$to"; then
		rm -f -- "$staged"
		return 1
	fi
}

hooks() {
	printf '%s\n' 'etc/init.d/flowseal-manager' \
		'etc/hotplug.d/iface/92-flowseal-rx-gro' 'etc/hotplug.d/net/92-flowseal-rx-gro'
}

remove_gate() {
	if [ -f "$gate" ]; then "$gate" disable; rm -f -- "$gate"; fi
}

rollback() {
	[ -f "$saved/pending" ] || return 0
	for path in $(cat "$saved/paths"); do
		if [ -f "$saved/previous/$path" ] || [ -L "$saved/previous/$path" ]; then
			write_path "$saved/previous/$path" "/$path"
		elif [ -f "/$path" ]; then
			rm -f -- "/$path"
		fi
	done
	[ -f /etc/init.d/flowseal-manager ] || rm -f -- /etc/rc.d/S19flowseal-manager
	sync
	rm -f "$saved/pending"
	remove_gate
	rm -rf -- "$saved"
	/etc/init.d/rpcd reload 9>&- || :
	printf '%s\n' 'MANAGER_ROLLED_BACK'
}

begin() {
	local source=$1 path dst
	[ -f "$root/manifest.json" ] && [ -f "$root/managed/state.json" ] &&
		[ ! -e "$root/cutover/pending" ] && [ ! -e "$root/managed/pending" ] ||
		fail 'ACTIVE_INSTALLATION_REQUIRED'
	case "$(jq -er .version "$root/flowseal/project.json")" in
		0.1.0|0.2.0) ;;
		0.2.1)
			[ "$(jq -er .name "$root/flowseal/project.json")" = Flowseal-OpenWrt ] &&
			jq -e '.name=="ZapretBridge" and .version=="0.2.1"' "$source/flowseal/project.json" >/dev/null ||
				fail 'UNSUPPORTED_MANAGER_VERSION'
			;;
		*) fail 'UNSUPPORTED_MANAGER_VERSION' ;;
	esac
	"$source/install.sh" verify
	[ "$(jq -er .runtime_sha256 "$root/manifest.json")" = "$(jq -er .runtime_sha256 "$source/manifest.json")" ] ||
		fail 'INCOMPATIBLE_RUNTIME'
	[ ! -e "$gate" ] && [ ! -L "$gate" ] && [ ! -e "$saved" ] && [ ! -L "$saved" ] ||
		fail 'MANAGER_UPGRADE_ALREADY_PENDING'
	df -k "$root" | awk 'END {exit !($4>=8192)}' || fail 'INSUFFICIENT_OVERLAY'
	mkdir -m 700 "$saved"
	trap 'if [ -e "$saved/pending" ]; then rollback; else remove_gate; rm -rf -- "$saved"; fi' EXIT
	trap 'exit 1' HUP INT TERM
	{
		(cd "$source"; find flowseal luci -type f | LC_ALL=C sort) | sed 's@^@opt/zapret2/@'
		(cd "$source/luci"; find usr www -type f | LC_ALL=C sort)
		printf '%s\n' 'opt/zapret2/manifest.json' 'opt/zapret2/install.sh'
		hooks
	} > "$saved/paths"
	# The two hooks below are the exact predecessor installed on this AX3000T.
	local previous_gro=071fb4226c43cfafaa98fffff5773955cdd94a7815fd17f5c7694f0850f9a188
	local adopt=false
	set -- "$old_hook/iface/91-rx-gro-list" "$old_hook/net/91-rx-gro-list"
	if [ -f "/$1" ] && [ -f "/$2" ] &&
	   [ "$(sha256sum "/$1" | cut -d' ' -f1)" = "$previous_gro" ] &&
	   [ "$(sha256sum "/$2" | cut -d' ' -f1)" = "$previous_gro" ] &&
	   [ ! -e "$root/managed/rx-gro.json" ]; then
		for dst in eth0 lan2 lan3 lan4 wan; do
			[ "$(ethtool -k "$dst" | sed -n 's/^rx-gro-list: //p')" = off ] || fail 'RX_GRO_ADOPTION_FAILED'
		done
		adopt=true
		printf '%s\n' "$@" 'opt/zapret2/managed/rx-gro.json' >> "$saved/paths"
	fi
	for path in $(cat "$saved/paths"); do
		if [ -L "/$path" ]; then
			[ "$adopt" = true ] && [ "$path" = "$old_hook/net/91-rx-gro-list" ] &&
				[ "$(readlink "/$path")" = ../iface/91-rx-gro-list ] ||
				fail "UNEXPECTED_SYMLINK: $path"
			mkdir -p "$saved/previous/${path%/*}"
			cp -Pp "/$path" "$saved/previous/$path"
		elif [ -f "/$path" ]; then
			mkdir -p "$saved/previous/${path%/*}"
			cp -p "/$path" "$saved/previous/$path"
		elif [ -e "/$path" ]; then
			fail 'UNEXPECTED_INSTALL_PATH'
		fi
	done
	cp -p "$source/flowseal/upgrade.sh" "$saved/guard.sh"
	cat > "$gate" <<'GATE'
#!/bin/sh /etc/rc.common
START=16
boot() { /opt/zapret2/manager-upgrade/guard.sh expire; }
GATE
	chmod 755 "$gate"
	"$gate" enable
	{
		printf '%s ' "$$"
		awk '{print $22}' "/proc/$$/stat"
	} > "$saved/pending"
	sync
	(trap '' HUP; sleep 180; exec "$saved/guard.sh" expire-timer) </dev/null >/dev/null 2>&1 9>&- &
	for path in $(cat "$saved/paths"); do
		case "$path" in
			etc/init.d/flowseal-manager) dst=$source/flowseal/boot.sh ;;
			etc/hotplug.d/*/92-flowseal-rx-gro) dst=$source/flowseal/rx-gro-hotplug.sh ;;
			etc/hotplug.d/*/91-rx-gro-list|opt/zapret2/managed/rx-gro.json) continue ;;
			opt/zapret2/*) dst=$source/${path#opt/zapret2/} ;;
			usr/*|www/*) dst=$source/luci/$path ;;
			*) return 1 ;;
		esac
		write_path "$dst" "/$path"
	done
	if [ "$adopt" = true ]; then
		jq -n '[ "eth0","lan2","lan3","lan4","wan" ] | map({key:.,value:{mode:"off",original:"on"}}) | from_entries' > "$saved/gro"
		write_path "$saved/gro" "$root/managed/rx-gro.json"
		rm -f -- "/$1" "/$2"
	fi
	/etc/init.d/flowseal-manager enable
	/etc/init.d/rpcd reload 9>&-
	sync
	trap - EXIT
	printf '%s\n' 'MANAGER_UPGRADE_PENDING'
}

case "$1" in
	begin) [ "$#" -eq 2 ]; lock_begin; begin "$2" ;;
	confirm)
		lock_begin
		[ -f "$saved/pending" ] || fail 'NO_PENDING_MANAGER_UPGRADE'
		[ "$(jq -er .version "$root/flowseal/project.json")" = 0.2.1 ]
		[ -x /etc/rc.d/S19flowseal-manager ]
		state=$root/managed/state.json
		[ "$(jq -er .binding "$state")" = "$("$root/flowseal/service-driver.sh" binding "$root/managed/active")" ]
		rm -f "$saved/pending"; sync
		remove_gate
		rm -rf -- "$saved"
		printf '%s\n' 'MANAGER_UPGRADE_CONFIRMED'
		;;
	expire)
		[ ! -f "$saved/pending" ] || { lock_begin; rollback; }
		;;
	expire-timer)
		[ -f "$saved/pending" ] || exit 0
		if ! lock_begin; then
			read -r installer started < "$saved/pending" || exit 1
			case "$installer:$started" in *[!0-9:]*|:*|*:) exit 1 ;; esac
			if [ "$installer" -gt 1 ] && [ "$(awk '{print $22}' "/proc/$installer/stat" 2>/dev/null || true)" = "$started" ]; then
				kill -KILL "$installer" 2>/dev/null || :
			fi
			lock_begin
		fi
		rollback
		;;
	*) exit 1 ;;
esac
