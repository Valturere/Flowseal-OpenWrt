# Библиотека применителя. Вызывается с общей блокировкой.

hash() { sha256sum "$1" | cut -d' ' -f1; }
hexid() { printf '%s\n' "$1" | grep -Eq '^[a-f0-9]{64}$'; }
flush_store() {
	case "$HOME_DIR" in /tmp/*) return 0 ;; esac
	sync
}
generation() { printf '%s/generations/%s\n' "$HOME_DIR" "$1"; }

valid_files() {
	awk '
		BEGIN {valid=1}
		{
			name=substr($0,67)
			if (length($1)!=64 || $1 !~ /^[0-9a-f]+$/ || substr($0,65,2)!="  " ||
			    name !~ /^\.\/(catalog\.json|settings\.json|core\.json|lists\.json|custom-active\.json|config|active\.args|nfq2\/nfqws2|lua\/[A-Za-z0-9_-]+\.lua|bin\/[A-Za-z0-9_.-]+\.bin|ipset\/[A-Za-z0-9_.-]+\.txt|licenses\/[A-Za-z0-9_.-]+)$/ ||
			    seen[name]++) valid=0
		}
		END {exit !(valid && NR>=5 && NR<=192)}' "$1"
}

verify_image() {
	local id=$1
	hexid "$id" || return 1
	verify_image_tree "$(generation "$id")" "$id"
}
verify_image_tree() {
	local dir=$1 id=$2
	[ -d "$dir" ] && [ ! -L "$dir" ] && [ -f "$dir/manifest" ] &&
		[ ! -L "$dir/manifest" ] && [ "$(wc -c < "$dir/manifest")" -le 32768 ] &&
		[ "$(hash "$dir/manifest")" = "$id" ] && valid_files "$dir/manifest" &&
		(cd "$dir"
		 [ -z "$(find . ! -type d ! -type f -print | head -n 1)" ] &&
		 [ "$(find . -type f ! -path ./manifest | sort)" = "$(cut -c67- manifest)" ] &&
		 sha256sum -c manifest >/dev/null)
}

driver_call() { "$DRIVER" "$@" 9>&-; }

atomic_bytes() {
	local dest=$1 scratch
	scratch=$(mktemp "$HOME_DIR/.write.XXXXXX")
	if ! cat > "$scratch" || ! mv -f "$scratch" "$dest"; then rm -f "$scratch"; return 1; fi
}

atomic_pointer() {
	local id=$1 scratch
	hexid "$id" || return 1
	scratch=$(mktemp -d "$HOME_DIR/.link.XXXXXX")
	if ! ln -s "generations/$id" "$scratch/link" || ! mv -Tf "$scratch/link" "$HOME_DIR/active"; then
		rm -rf "$scratch"; return 1
	fi
	rmdir "$scratch"
}

make_manifest() {
	local root=$1
	(cd "$root"; find . -type f ! -name manifest | LC_ALL=C sort | while IFS= read -r path; do
		sha256sum "$path" || exit 1
	done)
}

publish_image() {
	local image=$1 expr id dest scratch checksum path object mode size
	[ -z "$(find "$image" ! -type d ! -type f -print | head -n 1)" ] || return 1
	size=$(du -sk "$image" | awk 'NR==1 {print $1}')
	[ "$size" -le 6144 ] || { printf '%s\n' 'Комплект превышает лимит 6 МиБ' >&2; return 1; }
	df -k "$HOME_DIR" | awk -v need="$size" 'END {exit !($4>=need+4096)}' ||
		{ printf '%s\n' 'Недостаточно места для двух поколений' >&2; return 1; }
	make_manifest "$image" > "$WORK/image.manifest" || return 1
	valid_files "$WORK/image.manifest" || return 1
	id=$(hash "$WORK/image.manifest")
	dest=$(generation "$id")
	if [ -d "$dest" ]; then verify_image "$id" || return 1; printf '%s\n' "$id"; return 0; fi
	scratch=$(mktemp -d "$HOME_DIR/generations/.build.XXXXXX")
	chmod 755 "$scratch"
	while read -r checksum path; do
		mode=444
		[ "$path" != ./nfq2/nfqws2 ] || mode=555
		object=$HOME_DIR/objects/$checksum.$mode
		if [ ! -f "$object" ]; then
			expr=$(mktemp "$HOME_DIR/objects/.new.XXXXXX")
			if ! cp "$image/$path" "$expr" || [ "$(hash "$expr")" != "$checksum" ] ||
			   ! chmod "$mode" "$expr" || ! mv "$expr" "$object"; then
				rm -f "$expr"; rm -rf "$scratch"; return 1
			fi
		fi
		if [ -L "$object" ] || [ "$(hash "$object")" != "$checksum" ] ||
		   ! mkdir -p "$scratch/$(dirname -- "$path")" || ! ln "$object" "$scratch/$path"; then
			rm -rf "$scratch"; return 1
		fi
	done < "$WORK/image.manifest"
	cp "$WORK/image.manifest" "$scratch/manifest" && chmod 444 "$scratch/manifest" &&
		find "$scratch" -type d -exec chmod 755 {} \; &&
		mv "$scratch" "$dest" && flush_store && verify_image "$id" || return 1
	printf '%s\n' "$id"
}

read_id() {
	local value
	value=$(jq -er --arg key "$1" '.[$key] // "" | strings' "$2") || return 1
	{ [ "$#" -eq 3 ] && [ -z "$value" ]; } || hexid "$value" || return 1
	printf '%s\n' "$value"
}

state_active() { read_id active "$HOME_DIR/state.json"; }
state_previous() { read_id previous "$HOME_DIR/state.json" optional; }

write_state() {
	jq -n --arg active "$1" --arg previous "$2" --arg binding "$3" \
		'{format:1,active:$active,previous:(if $previous=="" then null else $previous end),binding:$binding}' |
		atomic_bytes "$HOME_DIR/state.json"
}

check_state() {
	local id=$1 baseline actual
	verify_image "$id" && [ "$(readlink "$HOME_DIR/active")" = "generations/$id" ] || return 1
	baseline=$(read_id binding "$HOME_DIR/state.json") || return 1
	actual=$("$DRIVER" binding "$HOME_DIR/active") || return 1
	[ "$baseline" = "$actual" ]
}

recover_pending() {
	local mode=$1 old previous baseline candidate installed
	[ -e "$HOME_DIR/pending" ] || return 0
	[ -f "$HOME_DIR/pending" ] && [ ! -L "$HOME_DIR/pending" ] || return 1
	old=$(read_id old "$HOME_DIR/pending") || return 1
	candidate=$(read_id new "$HOME_DIR/pending") || return 1
	previous=$(read_id previous "$HOME_DIR/pending" optional) || return 1
	baseline=$(read_id old_binding "$HOME_DIR/pending") || return 1
	installed=$(state_active) || return 1
	[ "$installed" = "$old" ] || [ "$installed" = "$candidate" ] || return 1
	verify_image "$old" || return 1
	if [ "$mode" = running ]; then driver_call stop "$HOME_DIR/active" || return 1; fi
	atomic_pointer "$old" && flush_store || return 1
	if [ "$mode" = running ]; then
		driver_call activate "$HOME_DIR/active" && driver_call verify "$HOME_DIR/active" &&
			[ "$(driver_call binding "$HOME_DIR/active")" = "$baseline" ] || return 1
	fi
	write_state "$old" "$previous" "$baseline" && flush_store || return 1
	rm -f "$HOME_DIR/pending" && flush_store
}

switch_generation() {
	local new=$1 action=$2 old baseline previous new_binding nonce birth verification=verify
	[ "${3:-}" != release ] || verification=verify-release
	old=$(state_active) && previous=$(state_previous) && verify_image "$new" || return 1
	if [ "$#" -eq 3 ] && [ "$3" = repair ]; then
		verify_image "$old" && [ "$(readlink "$HOME_DIR/active")" = "generations/$old" ] || return 1
	else
		check_state "$old" || return 1
	fi
	[ "$old" != "$new" ] || { printf '%s\n' 'NO_CHANGE'; return 0; }
	baseline=$(jq -er '.binding' "$HOME_DIR/state.json")
	birth=$(awk '{print $22}' "/proc/$$/stat") || return 1
	nonce=$(printf '%s\n' "$old:$new:$$:$birth" | sha256sum | cut -d' ' -f1) || return 1
	jq -n --arg old "$old" --arg new "$new" --arg previous "$previous" --arg binding "$baseline" --arg nonce "$nonce" \
		'{old:$old,new:$new,previous:$previous,old_binding:$binding,nonce:$nonce}' |
		atomic_bytes "$HOME_DIR/pending" && flush_store || return 1
	case "$HOME_DIR:${FLOWSEAL_TEST_WATCHDOG:-on}" in
		/tmp/*:off) ;;
		*) (trap '' HUP; exec sh "$TOOL/watchdog.sh" "$nonce" "$$" "$birth") \
			</dev/null >/dev/null 2>&1 9>&- & ;;
	esac
	if { [ "$action" != restart ] || driver_call stop "$HOME_DIR/active"; } &&
	   atomic_pointer "$new" && flush_store &&
	   driver_call "$action" "$HOME_DIR/active" && driver_call "$verification" "$HOME_DIR/active" &&
	   [ "$(readlink "$HOME_DIR/active")" = "generations/$new" ] && verify_image "$new" &&
	   new_binding=$(driver_call binding "$HOME_DIR/active") && hexid "$new_binding" &&
	   write_state "$new" "$old" "$new_binding" && flush_store; then
		rm -f "$HOME_DIR/pending" && flush_store || return 1
		printf 'APPLIED %s\n' "$new"
	else
		recover_pending running || printf '%s\n' 'NEEDS_REVIEW: требуется восстановление' >&2
		return 1
	fi
}

prune_scratch() {
	local path
	[ ! -e "$HOME_DIR/pending" ] && [ ! -L "$HOME_DIR/pending" ] || return 1
	for path in "$HOME_DIR/".write.?????? "$HOME_DIR/".link.?????? \
		"$HOME_DIR/generations/".build.?????? "$HOME_DIR/objects/".new.??????; do
		[ -e "$path" ] || [ -L "$path" ] || continue
		rm -rf -- "$path" || return 1
	done
}
prune() {
	local active previous runtime= executable pid path id
	prune_scratch || return 1
	active=$(state_active) && previous=$(state_previous) || return 1
	verify_image "$active" || return 1
	[ -z "$previous" ] || verify_image "$previous" || return 1
	# Metadata transactions leave the process on its already-resolved paths.
	for pid in $(pidof nfqws2 2>/dev/null || true); do
		case "$pid" in *[!0-9]*) continue ;; esac
		executable=$(readlink "/proc/$pid/exe" 2>/dev/null) || continue
		case "$executable" in "$HOME_DIR"/generations/*/nfq2/nfqws2)
			path=${executable%/nfq2/nfqws2}
			runtime="$runtime ${path##*/}" ;;
		esac
	done
	for path in "$HOME_DIR/generations/"*; do
		[ ! -d "$path" ] && continue
		id=$(basename -- "$path")
		case " $active $previous $runtime " in
			*" $id "*) ;;
			*) rm -rf -- "$path" || return 1 ;;
		esac
	done
	ucode "$TOOL/flowseal.uc" unused-objects "$HOME_DIR/objects" |
		while IFS= read -r path; do rm -f -- "$HOME_DIR/objects/$path" || exit 1; done
}
