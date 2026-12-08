#!/bin/sh
set -eu
set -o pipefail
export LC_ALL=C
umask 077

TOOL=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
HOME_DIR=${FLOWSEAL_STATE:-/opt/zapret2/managed}
VOLATILE=${FLOWSEAL_VOLATILE:-/tmp/flowseal-manager}
LOCK=${FLOWSEAL_LOCK:-/var/lock/flowseal-lists/lock}
DRIVER=${FLOWSEAL_DRIVER:-$TOOL/service-driver.sh}
CONTRACT=$TOOL/contract.json
WORK=

. "$TOOL/store.sh"
. "$TOOL/capture.sh"
. "$TOOL/profiles.sh"

fail() { printf '%s\n' "$*" >&2; exit 1; }
adapt() { local command=$1; shift; ucode "$TOOL/flowseal.uc" "$command" "$CONTRACT" "$@"; }
setting() { jq -er --arg key "$1" '.[$key]' "$2/settings.json"; }
release_call() { FLOWSEAL_RELEASE_WORKSPACE=$WORK "$TOOL/release.sh" "$@"; }

lock_begin() {
	local parent
	parent=$(dirname -- "$LOCK")
	mkdir -p "$parent"
	[ ! -L "$parent" ] && [ "$(ucode "$TOOL/flowseal.uc" owner "$parent")" = 0 ] && [ ! -L "$LOCK" ] ||
		fail 'Недопустимый путь общей блокировки'
	exec 9>>"$LOCK"
	flock -n -x 9 || fail 'Обновление или переключение уже выполняется'
}

private_dir() {
	[ -d "$1" ] || mkdir -m "${2:-700}" -p "$1" || return 1
	[ ! -L "$1" ] && [ "$(ucode "$TOOL/flowseal.uc" owner "$1")" = 0 ] || return 1
	[ "$#" -eq 1 ] || [ -n "$(find "$1" -maxdepth 0 -perm "$2" -print)" ] || chmod "$2" "$1"
}

work_begin() {
	awk '/^MemAvailable:/ {exit !($2 >= 24576)}' /proc/meminfo || fail 'Недостаточно RAM'
	df -k /tmp | awk 'END {exit !($4>=8192)}' || fail 'Недостаточно места в /tmp'
	private_dir "$VOLATILE" 755 || fail 'Небезопасный временный каталог'
	for orphan in "$VOLATILE/work."*; do
		[ ! -d "$orphan" ] || rm -rf -- "$orphan"
	done
	WORK=$(mktemp -d "$VOLATILE/work.XXXXXX")
	chmod 755 "$WORK"
	trap 'rm -rf -- "$WORK"' EXIT
	trap 'exit 1' HUP INT TERM
}

render_image() {
	local image=$1 root=$2 ws game ipset name offload enabled capture
	name=$(setting preset "$image"); ws=$(setting ws "$image"); game=$(setting game "$image")
	ipset=$(setting ipset "$image"); offload=$(setting offload "$image")
	enabled=$(jq -er '.enabled | if type=="boolean" then (if . then 1 else 0 end) else error("enabled") end' "$image/settings.json")
	case "$offload" in software|hardware|none|donttouch) ;; *) fail 'Выберите режим ускорения маршрутизации.' ;; esac
	capture=$(capture_settings "$image/settings.json") || fail 'Проверьте режим перехвата, окна пакетов и YouTube WS.'
	local tcp udp
	tcp=$(jq -r '.game_tcp // ""' "$image/settings.json"); udp=$(jq -r '.game_udp // ""' "$image/settings.json")
	case "$name" in
		user-*) adapt render-custom "$image" "$image/custom-active.json" "$root" "$ws" "$game" "$ipset" "$tcp" "$udp" ;;
		*) adapt render "$image/catalog.json" "$name" "$root" "$ws" "$game" "$ipset" "$tcp" "$udp" ;;
	esac > "$WORK/render.json"
	{
		printf '%s\n' '--qnum=300' '--user=daemon' '--fwmark=0x40000000'
		jq -r '.argv[] | @sh' "$WORK/render.json"
	} > "$WORK/args"
	{
		printf '%s\n' 'FWTYPE=nftables' "NFQWS2_ENABLE=$enabled" "INIT_APPLY_FW=$enabled" \
			'DISABLE_IPV6=1' 'DISABLE_CUSTOM=1' 'MODE_FILTER=none' 'QNUM=300' \
			'POSTNAT=1' 'FILTER_TTL_EXPIRED_ICMP=1' 'DESYNC_MARK=0x40000000' 'DESYNC_MARK_POSTNAT=0x20000000' \
			"FLOWOFFLOAD=$offload" "NFQWS2=$root/nfq2/nfqws2" "NFQWS2_OPT=''" "FLOWSEAL_ARGSFILE=$root/active.args"
		render_capture "$capture" "$WORK/render.json"
	} > "$WORK/config"
}

runtime_check() {
	local check=$1; shift
	if [ "$check" = run-approved-check ]; then
		(ulimit -t 8 && ulimit -f 128 && ulimit -v 131072 && ulimit -u 32 && ulimit -c 0 &&
			exec ucode "$TOOL/flowseal.uc" "$check" "$@") </dev/null 9>&-
	else
		ucode "$TOOL/flowseal.uc" "$check" "$@" 9>&-
	fi
}
validate_args() {
	local image=$1 check=$2
	if [ "$check" = run-approved-check ]; then
		runtime_check "$check" "$image/nfq2/nfqws2" dry > "$WORK/dry.log" 2>&1 || fail 'nfqws2 dry-run не прошёл'
		return
	fi
	{
		printf '%s\n' --intercept=0
		cat "$WORK/args"
	} > "$WORK/lua.args"
	{ head -n 1 "$WORK/lua.args"; printf '%s\n' --dry-run; tail -n +2 "$WORK/lua.args"; } > "$WORK/dry.args"
	runtime_check "$check" "$image/nfq2/nfqws2" "@$WORK/dry.args" > "$WORK/dry.log" 2>&1 ||
		fail 'nfqws2 dry-run не прошёл'
	runtime_check "$check" "$image/nfq2/nfqws2" "@$WORK/lua.args" > "$WORK/lua.log" 2>&1 ||
		fail 'nfqws2 Lua init не прошёл'
}
core_version() {
	local metadata=$1/core.json tag commit abi
	tag=$(jq -er '.tag|strings' "$metadata") && commit=$(jq -er '.commit|strings' "$metadata") &&
		abi=$(jq -er '.lua_abi|numbers' "$metadata") || return 1
	[ "$abi" = "$(jq .coreabi "$CONTRACT")" ] &&
		printf '%s\n' "$tag" | grep -Exq 'v[0-9]+\.[0-9]+\.[0-9]+' &&
		printf '%s\n' "$commit" | grep -Exq '[a-f0-9]{40}' || return 1
	case "$tag:$commit" in *[!a-z0-9.:]*) return 1 ;; esac
	printf 'github version %s (%s) lua_compat_ver %s\n' "$tag" "$commit" "$abi"
}
validate_static() {
	local image=$1 hash_expected
	find "$image" -type d -exec chmod 755 {} \;
	find "$image" -type f ! -path '*/nfq2/nfqws2' -exec chmod 644 {} \;
	chmod 755 "$image/nfq2/nfqws2"
	hash_expected=$(read_id binary_sha256 "$image/core.json")
	[ "$(hash "$image/nfq2/nfqws2")" = "$hash_expected" ] || fail 'Неверный SHA-256 ядра'
	core_version "$image" >/dev/null || fail 'Недопустимые метаданные ядра'
	stage_fakes "$image"
}
validate_runtime() {
	local image=$1 check=${2:-run-installed-check} version runtime=$1 inside=$1 placement=$WORK
	validate_static "$image"
	version=$(core_version "$image")
	if [ "$check" = run-approved-check ]; then
		placement=$WORK/jail
		mkdir -m 755 "$placement"
		runtime=$placement/checked
		inside=/checked
		cp -pR "$image" "$runtime"
	fi
	runtime_check "$check" "$runtime/nfq2/nfqws2" --version > "$WORK/version.log" 2>&1 ||
		fail 'Проверка версии и Lua ABI ядра не прошла'
	[ "$(grep '^github version ' "$WORK/version.log")" = "$version" ] ||
		fail 'Версию и Lua ABI ядра не удалось подтвердить'
	render_image "$image" "$inside"
	validate_args "$runtime" "$check"
	render_image "$image" "$HOME_DIR/active"
	mv -f "$WORK/config" "$image/config"
	mv -f "$WORK/args" "$image/active.args"
}

copy_image() {
	ACTIVE=$(state_active)
	check_state "$ACTIVE" || fail 'NEEDS_REVIEW: изменилась фактическая привязка или файлы'
	IMAGE=$WORK/image
	mkdir -m 755 "$IMAGE"
	cp -R "$HOME_DIR/active/." "$IMAGE/"
	rm -f "$IMAGE/manifest"
	find "$IMAGE" -type d -exec chmod 755 {} \;
	find "$IMAGE" -type f ! -path '*/nfq2/nfqws2' -exec chmod 644 {} \;
}

apply_image() {
	local id verification
	[ "${2:-}" != run-approved-check ] || verification=release
	validate_runtime "$IMAGE" "${2:-run-installed-check}"
	[ "$#" -lt 3 ] || [ "$(make_manifest "$IMAGE" | sha256sum | cut -d' ' -f1)" = "$3" ] ||
		fail 'Содержимое кандидата изменилось во время проверки'
	id=$(publish_image "$IMAGE") || fail 'Не удалось сохранить проверенное поколение'
	if ! switch_generation "$id" "$1" "${verification:-}"; then
		[ -e "$HOME_DIR/pending" ] || prune || true
		fail 'Применение не подтверждено'
	fi
	prune
}

bootstrap() {
	local seed image id binding
	seed=${FLOWSEAL_SEED:-/opt/zapret2/seed}
	[ ! -e "$HOME_DIR/state.json" ] && [ ! -e "$HOME_DIR/pending" ] && [ ! -L "$HOME_DIR/active" ] ||
		fail 'Рабочее поколение уже существует'
	work_begin
	image=$WORK/image
	mkdir -m 755 "$image"
	for file in catalog.json ipset bin lua nfq2 licenses; do
		[ -e "$seed/$file" ] || continue
		cp -R "$seed/$file" "$image/"
	done
	find "$image" -type d -exec chmod 755 {} \;
	jq -n --arg preset "${FLOWSEAL_INITIAL_PRESET:-general}" \
		'{preset:$preset,ws:"disabled",game:"disabled",ipset:"loaded",offload:"software",capture_policy:"performance",auto_lists:true,update_at:"05:30",schedule_zone:"system",auto_releases:true,release_at:"05:45",enabled:false}' \
		> "$image/settings.json"
	jq '{tag:.known.core.tag,commit:.known.core.commit,binary_sha256:.known.core.binary_sha256,lua_abi:.coreabi}' \
		"$CONTRACT" > "$image/core.json"
	jq '{commit:.flowseal.commit}' "$image/catalog.json" > "$image/lists.json"
	jq -r '.custom_lists[]' "$CONTRACT" > "$WORK/custom-names"
	while IFS= read -r name; do
		[ -f "$image/ipset/$name" ] || (umask 022; : > "$image/ipset/$name")
	done < "$WORK/custom-names"
	validate_runtime "$image"
	id=$(publish_image "$image") || fail 'Не удалось сохранить начальное поколение'
	atomic_pointer "$id"
	driver_call verify "$HOME_DIR/active"
	binding=$(driver_call binding "$HOME_DIR/active")
	hexid "$binding"
	write_state "$id" '' "$binding"
	flush_store
	prune
}

prepare() {
	local kind=$1 tag=$2 dest artifact
	work_begin
	chmod 700 "$WORK"
	dest=$WORK/candidate
	release_call "prepare-$kind" "$tag" "$dest"
	if [ "$kind" = flow ]; then
		"$TOOL/release.sh" compare "$HOME_DIR/active/catalog.json" "$dest/catalog.json"
	fi
	copy_image
	overlay_release "$kind" "$dest"
	validate_static "$IMAGE"
	validate_library
	adapt matrix "$IMAGE/catalog.json" "$IMAGE" >/dev/null
	render_image "$IMAGE" "$HOME_DIR/active"
	mv -f "$WORK/config" "$IMAGE/config"
	mv -f "$WORK/args" "$IMAGE/active.args"
	make_manifest "$IMAGE" > "$IMAGE/manifest"
	artifact=$(hash "$IMAGE/manifest")
	verify_image_tree "$IMAGE" "$artifact" || fail 'Не удалось зафиксировать проверенного кандидата'
	rm -rf -- "$dest"
	mkdir -m 700 "$dest"
	mv "$IMAGE" "$dest/image"
	jq -n --arg base "$ACTIVE" --arg artifact "$artifact" --arg kind "$kind" --arg tag "$tag" \
		'{base:$base,artifact:$artifact,kind:$kind,tag:$tag,validation:"static-v1"}' > "$dest/ready.json"
	rm -rf -- "$VOLATILE/pending-$kind"
	mv "$dest" "$VOLATILE/pending-$kind"
	hash "$VOLATILE/pending-$kind/ready.json"
}

overlay_release() {
	local kind=$1 candidate=$2 selected path
	if [ "$kind" = flow ]; then
		selected=$(setting preset "$IMAGE")
		case "$selected" in
			user-*) ;;
			*) jq -e --arg p "$selected" '.presets[$p] != null' "$candidate/catalog.json" >/dev/null ||
				fail 'Активная стратегия отсутствует в новом выпуске.' ;;
		esac
		rm -rf -- "$IMAGE/lua" "$IMAGE/bin"
		for path in catalog.json lua bin licenses/Flowseal-LICENSE.txt ipset/flowseal-ipset-none.txt ipset/flowseal-ipset-any.txt; do
			cp -R "$candidate/$path" "$IMAGE/$path"
		done
	else
		cp -f "$candidate/core.json" "$IMAGE/core.json"
		cp -f "$candidate/nfq2/nfqws2" "$IMAGE/nfq2/nfqws2"
	fi
}

apply_release() {
	local kind=$1 key=$2 candidate artifact ready active sealed
	hexid "$key" || fail 'Требуется подтверждённый SHA-256'
	candidate=$VOLATILE/pending-$kind
	work_begin
	chmod 700 "$WORK"
	ready=$candidate/ready.json
	[ -d "$candidate" ] && [ ! -L "$candidate" ] && [ -n "$(find "$candidate" -maxdepth 0 -user root -perm 700)" ] &&
		[ -f "$ready" ] && [ ! -L "$ready" ] && [ "$(wc -c < "$ready")" -le 4096 ] &&
		[ "$(hash "$ready")" = "$key" ] || fail 'Подготовленный выпуск изменился'
	sealed=$WORK/approved
	mv -T "$candidate" "$sealed"
	ready=$sealed/ready.json
	[ -f "$ready" ] && [ ! -L "$ready" ] && [ "$(hash "$ready")" = "$key" ] ||
		fail 'Подготовленный выпуск изменился'
	jq -e --arg kind "$kind" '.validation=="static-v1" and .kind==$kind' "$ready" >/dev/null ||
		fail 'Подготовьте выпуск заново'
	active=$(state_active)
	check_state "$active" && [ "$(read_id base "$ready")" = "$active" ] ||
		fail 'Активное поколение изменилось. Подготовьте выпуск заново'
	artifact=$(read_id artifact "$ready")
	[ "$(du -sk "$sealed/image" | awk 'NR==1 {print $1}')" -le 6144 ] || fail 'Комплект превышает лимит 6 МиБ'
	verify_image_tree "$sealed/image" "$artifact" || fail 'Изменилось содержимое подготовленного выпуска'
	IMAGE=$WORK/image
	mv -T "$sealed/image" "$IMAGE"
	rm -f "$IMAGE/manifest"
	[ -x /sbin/ujail ] || fail 'Для установки обновления требуется штатный procd-ujail'
	apply_image restart run-approved-check "$artifact"
}

change_settings() {
	local command=$1 action=restart
	shift
	work_begin
	copy_image
	case "$command" in
		configure-v2)
			[ "$#" -eq 0 ]
			read_profile_draft
			jq -e --arg base "$ACTIVE" '.base==$base' "$WORK/preview" >/dev/null ||
				fail 'Настройки изменились. Обновите страницу.'
			merge_profile_draft
			select_profile "$(jq -er .preset "$WORK/settings")" "$IMAGE"
			;;
		configure)
			[ "$#" -eq 7 ] || [ "$#" -eq 9 ] || fail 'Проверьте параметры стратегии.'
			case "$5" in software|hardware|none|donttouch) ;; *) fail 'Выберите режим ускорения маршрутизации.' ;; esac
			jq --arg p "$1" --arg ws "$2" --arg game "$3" --arg ips "$4" --arg offload "$5" \
				--arg tcp "$6" --arg udp "$7" --arg d "${8-}" --arg g "${9-}" \
				'.+{preset:$p,ws:$ws,game:$game,ipset:$ips,offload:$offload,game_tcp:$tcp,game_udp:$udp} |
				 if $d=="" or ($d=="original" and $g=="original" and .fakes==null) then .
				 else .fakes={discord:$d,game:$g} end' \
				"$IMAGE/settings.json" > "$WORK/settings"
			select_profile "$1" "$IMAGE"
			;;
		select)
			[ "$#" -eq 4 ] || [ "$#" -eq 6 ] || fail 'select: стратегия WS Game IPSet [TCP UDP]'
			jq --arg p "$1" --arg ws "$2" --arg game "$3" --arg ips "$4" --arg tcp "${5:-}" --arg udp "${6:-}" \
				'.+{preset:$p,ws:$ws,game:$game,ipset:$ips,game_tcp:$tcp,game_udp:$udp}' \
				"$IMAGE/settings.json" > "$WORK/settings"
			select_profile "$1" "$IMAGE"
			;;
		offload)
			[ "$#" -eq 1 ]
			case "$1" in software|hardware|none|donttouch) ;; *) fail 'Выберите режим ускорения маршрутизации.' ;; esac
			jq --arg value "$1" '.offload=$value' "$IMAGE/settings.json" > "$WORK/settings"
			;;
		capture-policy)
			[ "$#" -eq 1 ] || fail 'Укажите режим перехвата.'
			case "$1" in
				performance) jq '.capture_policy="performance"' "$IMAGE/settings.json" > "$WORK/settings" ;;
				compatibility) jq 'del(.capture_policy)' "$IMAGE/settings.json" > "$WORK/settings" ;;
				custom) jq '.capture_policy="custom" | .capture_windows //= {tcp_out:20,tcp_in:10,udp_out:5,udp_in:3}' "$IMAGE/settings.json" > "$WORK/settings" ;;
				*) fail 'Неизвестный режим перехвата.' ;;
			esac
			;;
		enable|auto-lists)
			[ "$#" -eq 1 ]
			case "$1" in true|false) ;; *) fail 'Ожидается true или false' ;; esac
			local key=enabled
			[ "$command" != auto-lists ] || { key=auto_lists; action=metadata; }
			jq --arg key "$key" --argjson value "$1" '.[$key]=$value' "$IMAGE/settings.json" > "$WORK/settings"
			;;
		schedule)
			[ "$#" -eq 1 ] || [ "$#" -eq 2 ]
			printf '%s\n' "$1" | grep -Eq '^([01][0-9]|2[0-3]):[0-5][0-9]$' || fail 'Укажите время по Самаре в формате ЧЧ:ММ.'
			local enabled=null
			if [ "$#" -eq 2 ]; then
				case "$2" in true|false) enabled=$2 ;; *) fail 'Недопустимый режим автообновления.' ;; esac
			fi
			jq --arg time "$1" --argjson enabled "$enabled" \
				'.update_at=$time | if $enabled==null then . else .auto_lists=$enabled end' \
				"$IMAGE/settings.json" > "$WORK/settings"
			action=metadata
			;;
	esac
	mv -f "$WORK/settings" "$IMAGE/settings.json"
	apply_image "$action"
}

validate_user_list() {
	local name=$1 source=$2 mode=host
	[ "$(wc -c < "$source")" -le 262144 ] || fail "Список $name превышает 256 КиБ."
	[ "$name" != zapret-ip-user-exclude.txt ] || mode=ip4
	if grep -qvE '^[[:space:]]*(#.*)?$' "$source"; then
		awk -v MODE="$mode" -f "$TOOL/flowseal-validate.awk" "$source" > /dev/null ||
			fail "Проверьте записи в списке $name."
	fi
}

lists_config() {
	local name action=metadata time zone enabled release_at auto_releases
	work_begin
	copy_image
	head -c 6291457 > "$WORK/lists-input.json"
	[ "$(wc -c < "$WORK/lists-input.json")" -le 6291456 ] || fail 'Слишком большой набор списков.'
	local input=$WORK/lists-input.json
	jq -e --arg base "$ACTIVE" --slurpfile contract "$CONTRACT" '
		.base==$base and (.enabled|type)=="boolean" and (.time|type)=="string" and
		(.zone|type)=="string" and (.lists|type)=="object" and
		((has("release_at")|not) or (.release_at|type)=="string") and
		((has("auto_releases")|not) or (.auto_releases|type)=="boolean") and
		((.lists|keys_unsorted)-$contract[0].custom_lists|length)==0 and
		(all(.lists[]; type=="string" and (contains("\u0000")|not)))
	' "$input" >/dev/null || fail 'Настройки списков изменились или не прошли проверку. Черновик сохранён в LuCI.'
	time=$(jq -er '.time' "$input"); zone=$(jq -er '.zone' "$input"); enabled=$(jq -r '.enabled' "$input")
	release_at=$(jq -r '.release_at // ""' "$input")
	auto_releases=$(jq -c '.auto_releases' "$input")
	for name in "$time" "${release_at:-05:45}"; do
		printf '%s\n' "$name" | grep -Eq '^([01][0-9]|2[0-3]):[0-5][0-9]$' || fail 'Укажите время обновления в формате ЧЧ:ММ.'
	done
	printf '%s\n' "$zone" | grep -Eq '^(system|[+-](0[0-9]|1[0-3]):[0-5][0-9]|[+-]14:00)$' ||
		fail 'Выберите системный часовой пояс или укажите смещение вида +04:00.'
	jq -r '.lists|keys[]' "$input" > "$WORK/list-names"
	while IFS= read -r name; do
		jq -j --arg name "$name" '.lists[$name]' "$input" > "$WORK/user-list"
		validate_user_list "$name" "$WORK/user-list"
		if ! cmp -s "$WORK/user-list" "$IMAGE/ipset/$name"; then
			cp -f "$WORK/user-list" "$IMAGE/ipset/$name"
			action=restart
		fi
	done < "$WORK/list-names"
	jq --arg time "$time" --arg zone "$zone" --argjson enabled "$enabled" \
		--arg release "$release_at" --argjson check "$auto_releases" '
		.update_at=$time | .auto_lists=$enabled |
		(if $zone=="+04:00" and .schedule_zone==null then . else .schedule_zone=$zone end) |
		(if $release=="" or ($release=="05:45" and .release_at==null) then . else .release_at=$release end) |
		if $check==null then . else .auto_releases=$check end
	' "$IMAGE/settings.json" > "$WORK/settings"
	mv -f "$WORK/settings" "$IMAGE/settings.json"
	apply_image "$action"
}

user_list() {
	local name=$1
	jq -e --arg name "$name" '.custom_lists | index($name)!=null' "$CONTRACT" >/dev/null ||
		fail 'Неизвестный пользовательский список'
	work_begin
	copy_image
	head -c 262145 > "$WORK/user-list"
	validate_user_list "$name" "$WORK/user-list"
	cp -f "$WORK/user-list" "$IMAGE/ipset/$name"
	apply_image restart
}

check_release() {
	work_begin
	local flow core
	flow=$(release_call latest flowseal)
	core=$(release_call latest core)
	jq -n --arg flowseal "$flow" --arg core "$core" --arg at "$(date -u +%FT%TZ)" \
		'{flowseal:$flowseal,core:$core,at:$at}' > "$WORK/checked"
	mv -f "$WORK/checked" "$VOLATILE/available.json"
	cat "$VOLATILE/available.json"
}

repair_service() {
	local active previous
	active=$(state_active)
	verify_image "$active" && [ "$(readlink "$HOME_DIR/active")" = "generations/$active" ] ||
		fail 'NEEDS_REVIEW: нарушена целостность поколения'
	if driver_call verify "$HOME_DIR/active"; then
		check_state "$active" || fail 'NEEDS_REVIEW: внешний drift'
		return
	fi
	driver_call dead "$HOME_DIR/active" || fail 'NEEDS_REVIEW: служба запущена с неожиданными параметрами'
	if driver_call activate "$HOME_DIR/active" && driver_call verify "$HOME_DIR/active" && check_state "$active"; then
		printf '%s\n' 'RECOVERED active'
		return
	fi
	previous=$(state_previous)
	hexid "$previous" && switch_generation "$previous" restart repair && prune ||
		fail 'Не удалось поднять последнее или предыдущее поколение'
}

[ "$#" -gt 0 ] || fail 'Требуется команда'
command=$1; shift
lock_begin
private_dir "$HOME_DIR" 755 && private_dir "$HOME_DIR/generations" 755 && private_dir "$HOME_DIR/objects" ||
	fail 'Небезопасный каталог состояния'
[ "$command" != bootstrap ] || { [ "$#" -eq 0 ]; bootstrap; exit; }
if [ "$command" = before-start ]; then
	[ "$#" -eq 0 ]
	mode=boot
	[ -z "$(pidof nfqws2 || true)" ] || mode=running
	recover_pending "$mode" && verify_image "$(state_active)" &&
		[ "$(readlink "$HOME_DIR/active")" = "generations/$(state_active)" ] || fail 'Восстановление прервало запуск'
	"$TOOL/cron-sync.sh" sync "$HOME_DIR/active"
	exit
fi
if [ "$command" = preview ]; then
	[ "$#" -eq 0 ] && [ ! -f "$HOME_DIR/pending" ] || fail 'Дождитесь завершения переключения.'
	preview_profile
	exit
fi
recover_pending running || fail 'Не удалось восстановить последнее подтверждённое поколение'
prune_scratch || fail 'Не удалось очистить временные файлы хранилища'
case "$command" in
	status)
		[ "$#" -eq 0 ]
		available=$VOLATILE/available.json
		[ -f "$available" ] || available=/dev/null
		jq -n --slurpfile state "$HOME_DIR/state.json" --slurpfile settings "$HOME_DIR/active/settings.json" \
			--slurpfile catalog "$HOME_DIR/active/catalog.json" --slurpfile core "$HOME_DIR/active/core.json" \
			--slurpfile available "$available" \
			'{state:$state[0],settings:$settings[0],installed:{flowseal:$catalog[0].flowseal.tag,core:$core[0].tag},available:$available[0]}'
		;;
	check-release) [ "$#" -eq 0 ]; check_release ;;
	prepare-flow|prepare-core) [ "$#" -eq 1 ]; prepare "${command#prepare-}" "$1" ;;
	apply-flow|apply-core) [ "$#" -eq 1 ]; apply_release "${command#apply-}" "$1" ;;
	cancel-flow|cancel-core)
		[ "$#" -eq 0 ]
		rm -rf -- "$VOLATILE/pending-${command#cancel-}"
		;;
	rx-gro)
		[ "$#" -eq 2 ]
		"$TOOL/rx-gro.sh" set "$1" "$2"
		;;
	select|configure|configure-v2|offload|enable|auto-lists|schedule|capture-policy) change_settings "$command" "$@" ;;
	set-user-list) [ "$#" -eq 1 ]; user_list "$1" ;;
	lists-config) [ "$#" -eq 0 ]; lists_config ;;
	strategy-save) [ "$#" -eq 0 ]; strategy_save ;;
	strategy-delete) [ "$#" -eq 1 ]; strategy_delete "$1" ;;
	autostart)
		[ "$#" -eq 1 ] || fail 'Укажите режим автозапуска.'
		case "$1" in true) operation=boot-enable ;; false) operation=boot-disable ;; *) fail 'Укажите режим автозапуска.' ;; esac
		driver_call "$operation" "$HOME_DIR/active"
		printf '%s\n' 'Настройка автозапуска сохранена.'
		;;
	update-lists)
		{ [ "$#" -eq 0 ] || { [ "$#" -eq 1 ] && [ "$1" = scheduled ]; }; } || fail 'Недопустимый режим updater'
		repair_service; prune; . "$TOOL/lists.sh"; update_lists "$@"
		;;
	apply-lists) [ "$#" -eq 1 ]; repair_service; . "$TOOL/lists.sh"; apply_lists "$1" ;;
	recover) [ "$#" -eq 0 ]; repair_service ;;
	restart)
		[ "$#" -eq 0 ]
		check_state "$(state_active)" || fail 'NEEDS_REVIEW: изменилась фактическая привязка'
		[ "$(jq '.enabled' "$HOME_DIR/active/settings.json")" = true ] || fail 'Служба отключена'
		if ! { driver_call stop "$HOME_DIR/active" && driver_call activate "$HOME_DIR/active" &&
		       driver_call verify "$HOME_DIR/active" && check_state "$(state_active)"; }; then
			repair_service
		fi
		;;
	revert)
		[ "$#" -eq 0 ]
		previous=$(state_previous); hexid "$previous" || fail 'Предыдущее поколение отсутствует'
		switch_generation "$previous" restart && prune
		;;
	*) fail 'Неизвестная команда применителя' ;;
esac
