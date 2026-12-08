# Локальная библиотека сохраняется независимо от переключения поколений.

library_read() {
	if [ -f "$HOME_DIR/custom.json" ] && [ ! -L "$HOME_DIR/custom.json" ]; then
		cat "$HOME_DIR/custom.json"
	else
		printf '%s\n' '{}'
	fi
}

select_profile() {
	local name=$1 image=$2
	case "$name" in
		user-*) library_read | jq -e --arg key "$name" '.[$key]' > "$image/custom-active.json" ||
			fail 'Выбранная пользовательская стратегия отсутствует.' ;;
		*) rm -f "$image/custom-active.json" ;;
	esac
}

strategy_save() {
	local input id selected
	work_begin
	copy_image
	input=$WORK/strategy-input
	head -c 65537 > "$input"
	[ "$(wc -c < "$input")" -le 65536 ] || fail 'Стратегия слишком велика.'
	jq -e '
		type=="object" and (.name|type)=="string" and (.name|length)>0 and (.name|length)<=80 and
		(all(.name|explode[]; .>=32 and .!=127)) and (any(.name|explode[]; .>32)) and
		(.description|type)=="string" and (.description|length)<=320 and
		(.text|type)=="string" and (.text|utf8bytelength)<=16384 and
		((.id // "")|type)=="string"
	' "$input" >/dev/null || fail 'Проверьте название, описание и аргументы стратегии.'
	library_read > "$WORK/custom"
	id=$(jq -r '.id // ""' "$input")
	[ -z "$id" ] || printf '%s\n' "$id" | grep -Eq '^user-[a-f0-9]{16}$' || fail 'Недопустимый идентификатор стратегии.'
	if [ -z "$id" ]; then
		[ "$(jq length "$WORK/custom")" -lt 12 ] || fail 'Можно хранить до 12 пользовательских стратегий.'
		id=user-$(printf '%s\n' "$WORK:$(date +%s)" | sha256sum | cut -c1-16)
	else
		jq -e --arg id "$id" 'has($id)' "$WORK/custom" >/dev/null ||
			fail 'Стратегия уже удалена. Создайте её заново.'
	fi
	jq -e --arg id "$id" --slurpfile item "$input" \
		'all(to_entries[]; .key==$id or .value.name!=$item[0].name)' "$WORK/custom" >/dev/null ||
		fail 'Стратегия с таким названием уже существует.'
	jq --arg id "$id" '{id:$id,name,description,text}' "$input" > "$WORK/entry"
	cp "$WORK/entry" "$IMAGE/custom-active.json"
	jq --arg id "$id" '.preset=$id|.ws="disabled"|.game="disabled"|.ipset="loaded"' \
		"$IMAGE/settings.json" > "$WORK/settings"
	mv -f "$WORK/settings" "$IMAGE/settings.json"
	validate_runtime "$IMAGE"
	jq --arg id "$id" --slurpfile item "$WORK/entry" '.[$id]=$item[0]' "$WORK/custom" > "$WORK/custom-next"
	atomic_bytes "$HOME_DIR/custom.json" < "$WORK/custom-next"
	flush_store
	printf '%s\n' 'Пользовательская стратегия сохранена.'
}

strategy_delete() {
	local id=$1
	printf '%s\n' "$id" | grep -Eq '^user-[a-f0-9]{16}$' || fail 'Недопустимый идентификатор стратегии.'
	[ "$(setting preset "$HOME_DIR/active")" != "$id" ] || fail 'Сначала примените другую стратегию.'
	work_begin
	library_read | jq -e --arg id "$id" 'select(has($id))|del(.[$id])' > "$WORK/custom-next" ||
		fail 'Пользовательская стратегия отсутствует.'
	atomic_bytes "$HOME_DIR/custom.json" < "$WORK/custom-next"
	flush_store
	printf '%s\n' 'Пользовательская стратегия удалена.'
}

validate_library() {
	local previous=$WORK/old-settings entry id
	cp "$IMAGE/settings.json" "$previous"
	if [ -f "$IMAGE/custom-active.json" ]; then cp "$IMAGE/custom-active.json" "$WORK/old-custom"; fi
	library_read | jq -c '.[]' > "$WORK/library-items"
	while IFS= read -r entry; do
		printf '%s\n' "$entry" > "$IMAGE/custom-active.json"
		id=$(jq -er .id "$IMAGE/custom-active.json")
		jq --arg id "$id" '.preset=$id|.ws="disabled"|.game="disabled"|.ipset="loaded"' \
			"$previous" > "$IMAGE/settings.json"
		render_image "$IMAGE" "$IMAGE"
		validate_args "$IMAGE"
	done < "$WORK/library-items"
	mv -f "$previous" "$IMAGE/settings.json"
	rm -f "$IMAGE/custom-active.json"
	if [ -f "$WORK/old-custom" ]; then mv "$WORK/old-custom" "$IMAGE/custom-active.json"; fi
}

stage_fakes() {
	local image=$1 slot alias default choice
	for slot in discord game; do
		case "$slot" in discord) alias=ACTIVE_DISCORD_UDP.bin ;; game) alias=ACTIVE_GAME_UDP.bin ;; esac
		default="$image/bin/flowseal-original-$alias"
		if [ -f "$default" ]; then mv -f "$default" "$image/bin/$alias"; fi
		choice=$(jq -r --arg slot "$slot" '.fakes[$slot] // "original"' "$image/settings.json")
		[ "$choice" != original ] || continue
		printf '%s\n' "$choice" | grep -Eq '^(quic_initial_[A-Za-z0-9_.-]+|stun2?)\.bin$' ||
			fail 'Выберите совместимый UDP fake из установленного комплекта.'
		[ -f "$image/bin/$choice" ] && [ -f "$image/bin/$alias" ] ||
			fail "В установленном комплекте отсутствует fake $choice."
		mv "$image/bin/$alias" "$default"
		cp "$image/bin/$choice" "$image/bin/$alias"
		chmod 644 "$image/bin/$alias"
	done
}

read_profile_draft() {
	head -c 65537 > "$WORK/preview"
	[ "$(wc -c < "$WORK/preview")" -le 65536 ] || fail 'Набор параметров слишком велик.'
	jq -e 'type=="object" and (.preset|type)=="string" and (.ws|type)=="string" and
		(.game|type)=="string" and (.ipset|type)=="string" and (.offload|type)=="string" and
		(.game_tcp|type)=="string" and (.game_udp|type)=="string" and (.fakes|type)=="object" and
		((has("capture_policy")|not) or (.capture_policy|in({"performance":1,"compatibility":1,"custom":1}))) and
		((has("capture_windows")|not) or (.capture_windows|type)=="object")
	' "$WORK/preview" >/dev/null || fail 'Проверьте параметры стратегии и перехвата.'
}

merge_profile_draft() {
	jq --slurpfile draft "$WORK/preview" '
		.+($draft[0]|with_entries(select(.key|IN("preset","ws","game","ipset","offload","game_tcp","game_udp","fakes","capture_policy","capture_windows"))))' \
		"$IMAGE/settings.json" > "$WORK/settings"
}

preview_profile() {
	local name
	work_begin
	ACTIVE=$(state_active)
	verify_image "$ACTIVE" || fail 'Проверьте целостность активного поколения.'
	IMAGE=$WORK/image
	mkdir -m 755 "$IMAGE"
	cp -R "$HOME_DIR/active/." "$IMAGE/"
	read_profile_draft
	merge_profile_draft
	mv -f "$WORK/settings" "$IMAGE/settings.json"
	name=$(setting preset "$IMAGE")
	select_profile "$name" "$IMAGE"
	stage_fakes "$IMAGE"
	render_image "$IMAGE" "$HOME_DIR/active"
	case "$name" in
		user-*) jq -r .text "$IMAGE/custom-active.json" > "$WORK/editor" ;;
		*) adapt editor "$IMAGE/catalog.json" "$name" > "$WORK/editor" ;;
	esac
	jq -nc --rawfile draft "$WORK/args" --rawfile live "$HOME_DIR/active/active.args" \
		--rawfile config "$WORK/config" --rawfile liveConfig "$HOME_DIR/active/config" --rawfile editor "$WORK/editor" \
		--slurpfile settings "$HOME_DIR/active/settings.json" \
		'{draft:$draft,active:$live,capture:$config,activeCapture:$liveConfig,editor:$editor,activePreset:$settings[0].preset}'
}
