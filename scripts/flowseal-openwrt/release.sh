#!/bin/sh
set -eu
export LC_ALL=C
umask 077

TOOL=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
CONTRACT=$TOOL/contract.json
FLOW=Flowseal/zapret-discord-youtube
CORE=bol-van/zapret2
WORK=

fail() { printf '%s\n' "$*" >&2; exit 1; }
adapt() { local command=$1; shift; ucode "$TOOL/flowseal.uc" "$command" "$CONTRACT" "$@"; }
hash() { sha256sum "$1" | cut -d' ' -f1; }

resources() {
	awk -v reserve="$1" '/^MemAvailable:/ {found=1; ok=$2>=reserve} END {exit !(found&&ok)}' /proc/meminfo ||
		fail 'Недостаточно доступной RAM'
	df -k /tmp | awk -v reserve="$2" 'END {exit !($4>=reserve)}' || fail 'Недостаточно места в /tmp'
}

fetch() {
	local url=$1 file=$2 limit=$3
	printf '%s\n' "$url" | grep -Eq '^https://(api\.github\.com|raw\.githubusercontent\.com|github\.com)/' ||
		fail 'Неофициальный источник'
	curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 8 --max-time 60 --retry 1 \
		--max-filesize "$limit" -o "$file" "$url" || fail "Ошибка запроса: $url"
	[ -s "$file" ] && [ "$(wc -c < "$file")" -le "$limit" ] || fail 'Недопустимый размер ответа'
}

workspace() {
	WORK=$(mktemp -d "${FLOWSEAL_RELEASE_WORKSPACE:-/tmp}/flowseal-release.XXXXXX")
	trap 'rm -rf -- "$WORK"' EXIT
	trap 'exit 1' HUP INT TERM
}

release() {
	local repo=$1 endpoint=$2
	fetch "https://api.github.com/repos/$repo/releases/$endpoint" "$WORK/release.json" 262144
	jq -e '.draft == false and .prerelease == false and (.tag_name|type=="string")' "$WORK/release.json" >/dev/null ||
		fail 'Требуется стабильный релиз'
}

resolve() {
	local repo=$1 tag=$2
	release "$repo" "tags/$tag"
	[ "$(jq -r '.tag_name' "$WORK/release.json")" = "$tag" ] || fail 'GitHub вернул другой тег'
	fetch "https://api.github.com/repos/$repo/commits/$tag" "$WORK/commit.json" 262144
	COMMIT=$(jq -er '.sha | strings' "$WORK/commit.json")
	printf '%s\n' "$COMMIT" | grep -Eq '^[a-f0-9]{40}$' || fail 'Недопустимый commit'
}

temporary_destination() {
	local parent name
	parent=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd -P)
	name=$(basename -- "$1")
	case "$parent/" in /tmp/*) ;; *) fail 'Подготовленные файлы размещаются в /tmp' ;; esac
	printf '%s\n' "$name" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]{0,80}$' || fail 'Недопустимое имя каталога'
	DEST=$parent/$name
	[ ! -e "$DEST" ] && [ ! -L "$DEST" ] || fail 'Каталог назначения уже существует'
}

flow_tree() {
	local full=$1
	fetch "https://api.github.com/repos/$FLOW/git/trees/$COMMIT?recursive=1" "$WORK/tree.json" 524288
	jq -e '.truncated == false and (.tree|type=="array")' "$WORK/tree.json" >/dev/null ||
		fail 'GitHub вернул неполное дерево'
	jq -er --argjson full "$full" --slurpfile c "$CONTRACT" '
		[.tree[] | select(.type=="blob") |
		 select(($full and ((.path | (contains("/")|not) and (ascii_downcase|endswith(".bat"))) or
		        (.path | (startswith("lua/") and endswith(".lua")) or (startswith("bin/") and endswith(".bin")) or .=="LICENSE.txt"))) or
		        ($c[0].official_lists[.path] != null))] as $wanted |
		if ($wanted | length) < 5 or ($wanted | length) > 160 or
		   (($wanted | map(.size) | add) > 3145728) or
		   ($wanted | length) != ($wanted | unique_by(.path) | length) or
		   any($wanted[]; .size < 1 or .size > 2097152)
		then error("Неподдерживаемый состав релиза")
		else $wanted[] | [.sha,.path] | @tsv end' "$WORK/tree.json" > "$WORK/wanted"
}

normalize_lists() {
	local source target mode
	mkdir -p "$WORK/staging/ipset"
	jq -r '.official_lists | to_entries[] | [.key,.value] | @tsv' "$CONTRACT" > "$WORK/lists"
	while IFS="$(printf '\t')" read -r source target; do
		mode=host
		case "$target" in flowseal-ip*) mode=ip4 ;; esac
		awk -v MODE="$mode" -f "$TOOL/flowseal-validate.awk" "$WORK/source/$source" > "$WORK/normalized" ||
			fail "Некорректный список: $target"
		sort -u "$WORK/normalized" > "$WORK/staging/ipset/$target"
		[ -s "$WORK/staging/ipset/$target" ] || fail "Пустой список: $target"
	done < "$WORK/lists"
}

compile_release() {
	local tag=$1 path
	mkdir -p "$WORK/staging/ipset" "$WORK/staging/licenses"
	adapt compile "$WORK/source" "$tag" "$COMMIT" > "$WORK/staging/catalog.json"
	# Только используемые Lua и fake. В каталоге могут повторяться ссылки на них.
	jq -r '[.presets[].dependencies.files[] | select(startswith("lua/") or startswith("bin/"))] | unique[]' \
		"$WORK/staging/catalog.json" > "$WORK/assets"
	while IFS= read -r path; do
		mkdir -p "$WORK/staging/$(dirname -- "$path")"
		mv "$WORK/source/$path" "$WORK/staging/$path"
	done < "$WORK/assets"
	normalize_lists
	jq -r '.settings.ipset_none' "$CONTRACT" > "$WORK/staging/ipset/flowseal-ipset-none.txt"
	: > "$WORK/staging/ipset/flowseal-ipset-any.txt"
	mv "$WORK/source/LICENSE.txt" "$WORK/staging/licenses/Flowseal-LICENSE.txt"
	(cd "$WORK/staging"; find . -type f | LC_ALL=C sort | while IFS= read -r path; do sha256sum "$path"; done) \
		> "$WORK/digests"
	mv "$WORK/digests" "$WORK/staging/SHA256SUMS"
}

download_wanted() {
	local path sha url
	mkdir "$WORK/source"
	while IFS="$(printf '\t')" read -r sha path; do
		printf '%s\n' "$sha" | grep -Eq '^[a-f0-9]{40}$' || fail 'Недопустимый Git blob'
		printf '%s\n' "$path" | grep -Eq '^([A-Za-z0-9][A-Za-z0-9 ()_-]{0,89}\.[Bb][Aa][Tt]|LICENSE\.txt|lua/[A-Za-z0-9_-]+\.lua|bin/[A-Za-z0-9_][A-Za-z0-9_.-]*\.bin|lists/[A-Za-z0-9_-]+\.txt|\.service/ipset-service\.txt)$' ||
			fail 'Недопустимый путь upstream'
		mkdir -p "$WORK/source/$(dirname -- "$path")"
		url=$(jq -nr --arg p "$path" '$p|split("/")|map(@uri)|join("/")')
		fetch "https://raw.githubusercontent.com/$FLOW/$COMMIT/$url" "$WORK/source/$path" 2097152
		[ "$(ucode "$TOOL/flowseal.uc" git-sha "$WORK/source/$path")" = "$sha" ] ||
			fail "Git blob не совпадает: $path"
	done < "$WORK/wanted"
}

prepare_flow() {
	local tag=$1
	printf '%s\n' "$tag" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || fail 'Недопустимый тег Flowseal'
	temporary_destination "$2"
	resources 24576 8192
	workspace
	resolve "$FLOW" "$tag"
	flow_tree true
	download_wanted
	compile_release "$tag"
	mv "$WORK/staging" "$DEST"
	printf '%s %s, %s стратегий\n' "$tag" "$COMMIT" "$(jq '.presets | length' "$DEST/catalog.json")"
}

prepare_lists() {
	temporary_destination "$1"
	resources 20480 8192
	workspace
	fetch "https://api.github.com/repos/$FLOW/commits/main" "$WORK/commit.json" 262144
	COMMIT=$(jq -er '.sha | strings' "$WORK/commit.json")
	printf '%s\n' "$COMMIT" | grep -Eq '^[a-f0-9]{40}$' || fail 'Недопустимый commit'
	flow_tree false
	download_wanted
	normalize_lists
	jq -n --arg commit "$COMMIT" '{commit:$commit}' > "$WORK/staging/lists.json"
	mv "$WORK/staging" "$DEST"
}

prepare_core() {
	local tag=$1 asset digest part binary abi version
	printf '%s\n' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' || fail 'Недопустимый тег Zapret2'
	temporary_destination "$2"
	resources 28672 16384
	workspace
	resolve "$CORE" "$tag"
	asset=zapret2-$tag-openwrt-embedded.tar.gz
	digest=$(jq -er --arg name "$asset" '.assets[] | select(.name==$name) | .digest |
		select(startswith("sha256:")) | ltrimstr("sha256:")' "$WORK/release.json")
	printf '%s\n' "$digest" | grep -Eq '^[a-f0-9]{64}$' || fail 'Нет SHA-256 архива ядра'
	if [ "$tag" = "$(jq -r '.known.core.tag' "$CONTRACT")" ]; then
		[ "$COMMIT" = "$(jq -r '.known.core.commit' "$CONTRACT")" ] &&
			[ "$digest" = "$(jq -r '.known.core.sha256' "$CONTRACT")" ] || fail 'Изменился закреплённый Zapret2'
	fi
	fetch "https://github.com/$CORE/releases/download/$tag/$asset" "$WORK/core.tgz" 12582912
	[ "$(hash "$WORK/core.tgz")" = "$digest" ] || fail 'SHA-256 архива Zapret2 не совпадает'
	part=zapret2-$tag/binaries/linux-arm64/nfqws2
	tar -tzf "$WORK/core.tgz" > "$WORK/members" || fail 'Повреждённый архив Zapret2'
	[ "$(grep -Fxc "$part" "$WORK/members")" -eq 1 ] || fail 'Ожидается один ARM64 бинарник'
	mkdir -p "$WORK/staging/nfq2"
	binary=$WORK/staging/nfq2/nfqws2
	(ulimit -f 2048; tar -xOzf "$WORK/core.tgz" "$part") > "$binary" || fail 'Нельзя извлечь ARM64 бинарник'
	ucode "$TOOL/flowseal.uc" check-elf "$binary"
	if [ "$tag" = "$(jq -r '.known.core.tag' "$CONTRACT")" ]; then
		[ "$(hash "$binary")" = "$(jq -r '.known.core.binary_sha256' "$CONTRACT")" ] || fail 'Неверный ARM64 бинарник'
	fi
	chmod 755 "$binary"
	abi=$(jq -er '.coreabi' "$CONTRACT")
	version=$(ucode "$TOOL/flowseal.uc" run-isolated "$binary" --version)
	[ "$version" = "github version $tag ($COMMIT) lua_compat_ver $abi" ] ||
		fail 'Версия или Lua ABI ядра не поддерживается'
	jq -n --arg tag "$tag" --arg commit "$COMMIT" --arg asset_sha256 "$digest" --arg binary_sha256 "$(hash "$binary")" \
		--argjson abi "$abi" '{tag:$tag,commit:$commit,asset_sha256:$asset_sha256,binary_sha256:$binary_sha256,lua_abi:$abi}' \
		> "$WORK/staging/core.json"
	mv "$WORK/staging" "$DEST"
	printf '%s\n' "$version"
}

[ "$#" -gt 0 ] || fail 'Требуется команда'
case "$1" in
	latest)
		[ "$#" -eq 2 ]
		case "$2" in flowseal) repo=$FLOW ;; core) repo=$CORE ;; *) fail 'Неизвестный источник релиза' ;; esac
		resources 16384 2048; workspace; release "$repo" latest
		tag=$(jq -er '.tag_name | strings' "$WORK/release.json")
		printf '%s\n' "$tag" | grep -Eq '^v?[0-9]+\.[0-9]+\.[0-9]+$' || fail 'Недопустимый тег релиза'
		printf '%s\n' "$tag"
		;;
	prepare-flow) [ "$#" -eq 3 ]; prepare_flow "$2" "$3" ;;
	prepare-core) [ "$#" -eq 3 ]; prepare_core "$2" "$3" ;;
	prepare-lists) [ "$#" -eq 2 ]; prepare_lists "$2" ;;
	compare) [ "$#" -eq 3 ]; adapt compare "$2" "$3" ;;
	*) fail 'Команды релизов: latest, prepare-flow, prepare-core, compare' ;;
esac
