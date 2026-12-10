#!/bin/sh
set -eu
set -o pipefail
umask 077

root=/opt/zapret2
tool=$root/flowseal
old=/etc/init.d/zapret
next=/etc/init.d/zapret2
hotplug=/etc/hotplug.d/iface/90-zapret2
gate=/etc/init.d/flowseal-cutover
saved=$root/cutover
cron=/etc/crontabs/root
lock=/var/lock/flowseal-lists/lock
ui_paths='usr/libexec/rpcd/flowseal usr/share/luci/menu.d/luci-app-flowseal.json usr/share/rpcd/acl.d/luci-app-flowseal.json www/luci-static/resources/view/flowseal/manager.js www/luci-static/resources/view/flowseal/manager.css usr/lib/lua/luci/i18n/flowseal.ru.lmo'

fail() { printf '%s\n' "$*" >&2; exit 1; }
exists() { [ -e "$1" ] || [ -L "$1" ]; }
cutover_lock() {
	[ -d "$root" ] && [ ! -L "$root" ] && [ ! -L "$root/.cutover-lock" ]
	exec 7>>"$root/.cutover-lock"
	flock -x 7
}

updater_lock() {
	local parent=${lock%/*}
	[ ! -L "$parent" ] || fail 'Недопустимый каталог блокировки'
	mkdir -m 700 "$parent" 2>/dev/null || :
	[ -d "$parent" ] && [ "$(ls -ldn "$parent" | awk '{print $3}')" = 0 ] && [ ! -L "$lock" ] ||
		fail 'Недопустимая общая блокировка'
	exec 9>>"$lock"
	wait_lock 9 "$1"
}

wait_lock() {
	local fd=$1 left=$2
	until flock -n -x "$fd"; do
		[ "$left" -gt 0 ] || return 1
		left=$((left - 1))
		sleep 1
	done
}

birth() {
	awk '{print $22}' "/proc/$1/stat" 2>/dev/null
}

verify_bundle() {
	local source=$1
	[ "$(uname -m)" = aarch64 ] || fail 'Требуется OpenWrt ARM64'
	ucode "$source/flowseal/bundle-check.uc" "$source" |
	( cd "$source"; sha256sum -c - >/dev/null )
	[ -x "$source/seed/nfq2/nfqws2" ] &&
		[ "$(jq '.presets|length' "$source/seed/catalog.json")" -eq 24 ] || fail 'Повреждён исходный комплект'
}

stage() {
	local source tmp orphan
	source=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
	verify_bundle "$source"
	updater_lock 0 || fail 'Updater или установщик занят'
	! exists "$root" || fail 'Каталог /opt/zapret2 уже существует'
	for orphan in /opt/.flowseal-stage.??????; do
		exists "$orphan" || continue
		rm -rf -- "$orphan"
	done
	df -k / | awk 'END {exit !($4>=8192)}' || fail 'Недостаточно места в overlay'
	mkdir -p -m 755 /opt
	tmp=$(mktemp -d /opt/.flowseal-stage.XXXXXX)
	trap 'rm -rf -- "$tmp"' EXIT
	trap 'exit 1' HUP INT TERM
	(cd "$source"; tar -cf - common init.d ipset flowseal seed luci install.sh manifest.json) |
		(cd "$tmp"; tar -xf -)
	verify_bundle "$tmp"
	chmod 755 "$tmp"
	mv -T "$tmp" "$root"
	trap - EXIT
	sync
	printf '%s\n' 'Комплект размещён. Для переключения требуется отдельная команда activate.'
}

links_remove() {
	local p target
	for p in "$next" "$hotplug" "$root/config" "$gate"; do
		case "$p" in
			"$next") target=$root/init.d/openwrt/zapret2 ;;
			"$hotplug") target=$root/init.d/openwrt/90-zapret2 ;;
			"$gate") target=$tool/cutover-init.sh ;;
			*) target=$root/managed/active/config ;;
		esac
		if [ -L "$p" ] && [ "$(readlink "$p")" = "$target" ]; then rm -f "$p"; fi
	done
	for p in $ui_paths; do
		if [ -f "/$p" ] && [ ! -L "/$p" ] && cmp -s "/$p" "$root/luci/$p"; then rm -f "/$p"; fi
	done
	if [ -f /etc/init.d/flowseal-manager ] && cmp -s /etc/init.d/flowseal-manager "$tool/boot.sh"; then
		/etc/init.d/flowseal-manager disable
		rm -f -- /etc/init.d/flowseal-manager
	fi
	for p in /etc/hotplug.d/iface/92-flowseal-rx-gro /etc/hotplug.d/net/92-flowseal-rx-gro; do
		if [ -f "$p" ] && cmp -s "$p" "$tool/rx-gro-hotplug.sh"; then rm -f -- "$p"; fi
	done
}
install_ui() {
	local p kind
	for p in $ui_paths; do
		mkdir -p "/${p%/*}"
		cp -p "$root/luci/$p" "/$p"
	done
	chmod 755 /www/luci-static/resources/view/flowseal
	cp -p "$tool/boot.sh" /etc/init.d/flowseal-manager
	/etc/init.d/flowseal-manager enable
	for kind in iface net; do
		mkdir -p "/etc/hotplug.d/$kind"
		cp -p "$tool/rx-gro-hotplug.sh" "/etc/hotplug.d/$kind/92-flowseal-rx-gro"
	done
	/etc/init.d/rpcd reload
}
check_install_paths() {
	local p
	for p in $ui_paths; do ! exists "/$p" || fail "Путь уже занят: /$p"; done
	for p in /etc/init.d/flowseal-manager /etc/hotplug.d/iface/92-flowseal-rx-gro /etc/hotplug.d/net/92-flowseal-rx-gro; do
		! exists "$p" || fail "Путь уже занят: $p"
	done
}

restore_cron() {
	local dir
	dir=$(mktemp -d /tmp/flowseal-cutover-cron.XXXXXX)
	if ! awk '$6!="/root/update-flowseal-lists.sh"' "$cron" > "$dir/current" ||
	   ! cat "$saved/old-cron" >> "$dir/current" || ! crontab "$dir/current"; then
		rm -rf -- "$dir"; return 1
	fi
	rm -rf -- "$dir"
}

rollback() {
	local restore_legacy=false
	if [ ! -f "$saved/clean" ] && [ ! -d "$saved/legacy-retired" ]; then
		[ -f "$saved/old-cron" ] && [ -x "$old" ] || fail 'Для возврата сначала восстановите Zapret1 из резервной копии'
		restore_legacy=true
	fi
	updater_lock 20 || fail 'Общая блокировка занята'
	if [ -x "$next" ] && [ "$(readlink "$next")" = "$root/init.d/openwrt/zapret2" ]; then
		FLOWSEAL_INTERNAL_START=1 "$next" stop || true
		"$next" disable
	fi
	[ -z "$(pidof nfqws2 || true)" ] || fail 'nfqws2 всё ещё активен'
	. "$tool/nft-state.sh"
	table_quiescent zapret2 || fail 'После остановки остались активные правила Zapret2'
	"$tool/cron-sync.sh" remove
	if [ "$restore_legacy" = true ]; then
		restore_cron
		if [ -f "$saved/old-enabled" ]; then "$old" enable; fi
		if [ -f "$saved/old-running" ]; then
			[ -n "$(pidof nfqws || true)" ] || "$old" start
			[ -n "$(pidof nfqws || true)" ] || fail 'Не запустился Zapret1'
		fi
	fi
	rm -f "$root/managed-runtime-enabled" "$saved/pending"
	if [ -x "$gate" ]; then "$gate" disable; fi
	links_remove
	/etc/init.d/rpcd reload || true
	sync
	printf '%s\n' 'Прежнее состояние восстановлено'
}

finalize_migration() {
	local state=$root/managed/state.json active=$root/managed/active binding
	updater_lock 0 || fail 'Общая блокировка занята'
	[ -f "$saved/old-cron" ] && [ ! -f "$saved/clean" ] && [ -f "$root/managed-runtime-enabled" ] &&
		[ ! -e "$saved/pending" ] && [ ! -e "$root/managed/pending" ] && [ ! -e "$root/manager-upgrade" ] ||
		fail 'Требуется подтверждённая миграция без незавершённых транзакций'
	[ -x "$old" ] && ! "$old" enabled && [ -z "$(pidof nfqws || true)" ] || fail 'Zapret1 должен быть установлен и отключён'
	. "$tool/nft-state.sh"
	table_quiescent zapret || fail 'Остались активные правила Zapret1'
	awk '$6=="/root/update-flowseal-lists.sh" {found=1} END{exit found}' "$cron" || fail 'Cron Zapret1 всё ещё активен'
	binding=$(jq -er .binding "$state")
	"$tool/service-driver.sh" verify "$active" 9>&- &&
		[ "$binding" = "$("$tool/service-driver.sh" binding "$active" 9>&-)" ] || fail 'Рабочее состояние ZapretBridge не подтверждено'
	[ -d "$saved/legacy-retired" ] || mkdir -m 700 "$saved/legacy-retired"
	sync
	printf '%s\n' 'MIGRATION_FINALIZED'
}

activate() {
	local scratch commit name orphan
	[ -f "$root/manifest.json" ] && [ -x "$old" ] || fail 'Начальный комплект отсутствует'
	! exists "$saved" && ! exists "$next" && ! exists "$hotplug" &&
		! exists "$gate" && ! exists "$root/config" || fail 'Обнаружено существующее развёртывание'
	check_install_paths
	[ "$(uci -q get zapret.config.FLOWOFFLOAD)" = software ] || fail 'Требуется software flow offloading'
	[ -n "$(pidof nfqws || true)" ] && [ -z "$(pidof nfqws2 || true)" ] || fail 'Неожиданное состояние обработчиков'
	[ -f "$cron" ] || fail 'Отсутствует исходный cron'
	updater_lock 0 || fail 'Updater занят'
	for orphan in "$root/".cutover.??????; do
		exists "$orphan" || continue
		rm -rf -- "$orphan"
	done
	scratch=$(mktemp -d "$root/.cutover.XXXXXX")
	trap 'rm -rf -- "$scratch"' EXIT
	trap 'exit 1' HUP INT TERM
	awk '$6=="/root/update-flowseal-lists.sh"' "$cron" > "$scratch/old-cron"
	[ "$(wc -l < "$scratch/old-cron")" -eq 1 ] || fail 'Ожидается одна запись действующего updater'
	: > "$scratch/old-running"
	if "$old" enabled; then : > "$scratch/old-enabled"; fi
	mkdir -p "$scratch/import"
	for name in zapret-hosts-user.txt zapret-hosts-google.txt zapret-hosts-user-exclude.txt zapret-ip-user-exclude.txt; do
		cp "/opt/zapret/ipset/$name" "$scratch/import/$name"
	done
	commit=$(awk '$1=="commit"{print $2}' /opt/zapret/flowseal-update/manifest)
	printf '%s\n' "$commit" | grep -Eq '^[0-9a-f]{40}$'
	[ "$(jq -er '.flowseal.commit' "$root/seed/catalog.json")" = "$commit" ] ||
		fail 'Сначала согласуйте ревизию действующих списков и начального комплекта'
	[ ! -e /opt/zapret/flowseal-update/pending ] || fail 'У Zapret1 есть незавершённое обновление'
	for name in flowseal-general.txt flowseal-google.txt flowseal-exclude.txt flowseal-ip4.txt flowseal-ip-exclude4.txt; do
		[ "$(awk -v file="$name" '$1==file{print $2}' /opt/zapret/flowseal-update/manifest)" = \
		  "$(sha256sum "$root/seed/ipset/$name" | cut -d' ' -f1)" ] || fail "Изменились списки: $name"
	done
	mv -T "$scratch" "$saved"
	printf '%s %s\n' "$$" "$(birth "$$")" > "$saved/pending"
	sync
	trap 'ret=$?; exec 9>&- 7>&-; if [ "$ret" -ne 0 ]; then "$root/install.sh" rollback || true; fi' EXIT
	ln -s "$tool/cutover-init.sh" "$gate"
	"$gate" enable
	(trap '' HUP; sleep 180; exec "$root/install.sh" expire-timer) \
		</dev/null >/dev/null 2>&1 9>&- 7>&- &
	"$old" stop 9>&-
	"$old" disable
	[ -z "$(pidof nfqws || true)" ] || fail 'Zapret1 не остановился'
	. "$tool/nft-state.sh"
	table_quiescent zapret || fail 'После остановки остались активные правила Zapret1'
	awk '$6!="/root/update-flowseal-lists.sh"' "$cron" > "$saved/cron-candidate"
	crontab "$saved/cron-candidate"
	rm -f "$saved/cron-candidate"
	exec 9>&-
	for name in "$saved/import/"*; do cp "$name" "$root/seed/ipset/"; done
	rm -rf "$saved/import"
	ln -s "$root/init.d/openwrt/zapret2" "$next"
	ln -s "$root/init.d/openwrt/90-zapret2" "$hotplug"
	ln -s "$root/managed/active/config" "$root/config"
	: > "$root/managed-runtime-enabled"
	mkdir -p "$saved/defaults"
	printf '%s\n' '{"update_at":"05:30","schedule_zone":"system"}' > "$saved/defaults/settings.json"
	"$tool/cron-sync.sh" sync "$saved/defaults"
	rm -rf "$saved/defaults"
	FLOWSEAL_INITIAL_PRESET='general (ALT3)' "$tool/manager.sh" bootstrap 7>&-
	"$tool/manager.sh" enable true 7>&-
	install_ui
	"$next" enable
	printf '%s\n' 'Проверьте доступ и выполните confirm в течение 180 секунд. Иначе роутер вернёт Zapret1.'
}

activate_clean() {
	local p seed=$root/seed
	[ -f "$root/manifest.json" ] && [ -x "$seed/nfq2/nfqws2" ] &&
		[ ! -e "$root/managed/state.json" ] || fail 'Начальный комплект отсутствует'
	for p in "$old" "$saved" "$next" "$hotplug" "$gate" "$root/config"; do
		! exists "$p" || fail "Путь уже занят: $p"
	done
	[ -z "$(pidof nfqws || true)" ] && [ -z "$(pidof nfqws2 || true)" ] ||
		fail 'Обнаружен работающий обработчик NFQUEUE'
	[ "$(uci -q get 'firewall.@defaults[0].flow_offloading' || true)" != 1 ] ||
		fail 'В firewall OpenWrt уже включено общее ускорение'
	check_install_paths
	updater_lock 0 || fail 'Updater занят'
	mkdir -p "$saved"
	: > "$saved/clean"
	printf '%s %s\n' "$$" "$(birth "$$")" > "$saved/pending"
	sync
	trap 'ret=$?; exec 9>&- 7>&-; if [ "$ret" -ne 0 ]; then "$root/install.sh" rollback || true; fi' EXIT
	trap 'exit 1' HUP INT TERM
	ln -s "$tool/cutover-init.sh" "$gate"
	"$gate" enable
	(trap '' HUP; sleep 180; exec "$root/install.sh" expire-timer) </dev/null >/dev/null 2>&1 9>&- 7>&- &
	ln -s "$root/init.d/openwrt/zapret2" "$next"
	ln -s "$root/init.d/openwrt/90-zapret2" "$hotplug"
	ln -s "$root/managed/active/config" "$root/config"
	: > "$root/managed-runtime-enabled"
	exec 9>&-
	"$tool/manager.sh" bootstrap 7>&-
	"$tool/manager.sh" enable true 7>&-
	install_ui
	"$next" enable
	printf '%s\n' 'Проверьте доступ и выполните confirm в течение 180 секунд.'
}
confirm() {
	[ -f "$saved/pending" ] || fail 'Переключение не ожидает подтверждения'
	"$tool/manager.sh" recover
	[ -z "$(pidof nfqws || true)" ] && [ -n "$(pidof nfqws2 || true)" ]
	[ "$(jq -er .offload "$root/managed/active/settings.json")" = software ]
	rm -f "$saved/pending"
	sync
	[ ! -x "$gate" ] || "$gate" disable
	rm -rf -- "$root/seed"
	printf '%s\n' 'Переход подтверждён'
}

expire_timer() {
	local pid started
	[ -f "$saved/pending" ] || return 0
	exec 7>>"$root/.cutover-lock"
	if ! flock -n -x 7; then
		if read -r pid started < "$saved/pending"; then
			case "$pid:$started" in *[!0-9:]*|:*|*:) return 1 ;; esac
			if [ "$pid" -gt 1 ] && [ "$(birth "$pid" || true)" = "$started" ]; then
				kill -KILL "$pid" 2>/dev/null || true
			fi
		fi
		wait_lock 7 20 || fail 'Переключение удерживает блокировку'
	fi
	[ ! -f "$saved/pending" ] || rollback
}

[ "$#" -eq 1 ] || fail 'Команды: verify, stage, activate, confirm, finalize-migration, rollback, remove'
case "$1" in
	upgrade) source=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P); exec "$source/flowseal/upgrade.sh" begin "$source" ;;
	confirm-upgrade) exec "$root/flowseal/upgrade.sh" confirm ;;
	rollback-upgrade) exec "$root/manager-upgrade/guard.sh" expire ;;
	verify) verify_bundle "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)" ;;
	stage) stage ;;
	activate) cutover_lock; activate ;;
	activate-clean) cutover_lock; activate_clean ;;
	confirm) cutover_lock; confirm ;;
	finalize-migration) cutover_lock; finalize_migration ;;
	rollback) cutover_lock; rollback ;;
	expire) cutover_lock; [ ! -f "$saved/pending" ] || rollback ;;
	expire-timer) expire_timer ;;
	remove)
		cutover_lock
		[ -f "$root/manifest.json" ] || fail 'Комплект отсутствует'
		if [ -f "$saved/old-cron" ] || [ -f "$saved/clean" ]; then rollback; fi
		! exists "$next" && ! exists "$hotplug" && ! exists "$gate" || fail 'Сначала снимите активную интеграцию'
		[ -z "$(pidof nfqws2 || true)" ] || fail 'nfqws2 ещё работает'
		rm -rf -- "$root"
		;;
	*) fail 'Неизвестная команда' ;;
esac
