'use strict';
'require view';
'require rpc';
'require ui';

const getStatus = rpc.declare({ object: 'flowseal', method: 'status' });
const getJob = rpc.declare({ object: 'flowseal', method: 'job' });
const getList = rpc.declare({ object: 'flowseal', method: 'get_list', params: ['name'] });
const getStrategy = rpc.declare({ object: 'flowseal', method: 'get_strategy', params: ['id'] });
const start = rpc.declare({ object: 'flowseal', method: 'start', params: ['action', 'args', 'contents'] });

const modeNames = {
	ws: { disabled: 'Выключен', 'ws-disorder': 'ws-disorder', 'ws-disorder2': 'ws-disorder2', 'ws-fake': 'ws-fake' },
	game: { disabled: 'Выключен', all: 'TCP и UDP', tcp: 'Только TCP', udp: 'Только UDP' },
	ipset: { loaded: 'По IPSet (loaded)', none: 'Нет адресов (none)', any: 'Все адреса (any)' },
	offload: { software: 'Программное', hardware: 'Аппаратное', none: 'Выключено', donttouch: 'Использовать поведение OpenWrt' }
};
const labels = {
	'zapret-hosts-user.txt': 'Пользовательские домены',
	'zapret-hosts-google.txt': 'Пользовательские домены Google',
	'zapret-hosts-user-exclude.txt': 'Исключения доменов',
	'zapret-ip-user-exclude.txt': 'Исключения IPv4'
};
const stateNames = { running: 'Работает', stopped: 'Остановлена', error: 'Ошибка', ok: 'Готово', review: 'Требуется проверка' };
const reasons = {
	large_record_diff: 'Существенно изменилось число записей',
	large_prefix_change: 'Изменились крупные IPv4-префиксы',
	large_address_coverage_diff: 'Существенно изменился охват IPv4-адресов',
	dependent_include_exclude_changes: 'Одновременно изменились списки включения и исключения'
};

function node(tag, attrs, value) { return E(tag, attrs, value == null ? [] : [String(value)]); }
function button(text, cls, click, disabled) {
	const b = node('button', { type: 'button', class: 'btn cbi-button ' + (cls || '') }, text);
	b.disabled = !!disabled;
	b.addEventListener('click', click);
	return b;
}
function select(options, current, id) {
	const field = E('select', { id, class: 'cbi-input-select' });
	Object.keys(options).forEach(function(key) { field.appendChild(node('option', { value: key }, options[key])); });
	field.value = current;
	return field;
}
function field(name, control, hint) {
	const title = control.id + '-title';
	control.setAttribute('aria-labelledby', title);
	return E('div', { class: 'cbi-value' }, [
		node('label', { class: 'cbi-value-title', id: title }, name),
		E('div', { class: 'cbi-value-field' }, [control, hint ? node('div', { class: 'cbi-value-description' }, hint) : E('span')])
	]);
}
function group(title, contents) {
	return E('section', { class: 'cbi-section' }, [node('h3', {}, title)].concat(contents));
}
function formActions(fields, saveLabel, save, disabled, afterReset) {
	const read = field => field.type === 'checkbox' ? field.checked : field.value;
	const original = fields.map(read);
	const apply = button(saveLabel, 'cbi-button-apply', save);
	const cancel = button('Отменить изменения', '', function() {
		fields.forEach(function(field, i) {
			if (field.type === 'checkbox') field.checked = original[i];
			else field.value = original[i];
		});
		if (afterReset) afterReset();
		update();
	});
	function update() {
		const changed = fields.some((field, i) => read(field) !== original[i]);
		apply.disabled = cancel.disabled = disabled || !changed;
	}
	fields.forEach(field => field.addEventListener('input', update));
	update();
	return [apply, cancel];
}
function confirm(title, text, action) {
	ui.showModal(title, [
		node('p', {}, text),
		E('div', { class: 'right' }, [
			button('Отмена', '', function() { ui.hideModal(); }),
			button('Подтвердить', 'cbi-button-action important', function() { ui.hideModal(); action(); })
		])
	]);
}
function time(value, offset) {
	if (!value) return '—';
	try {
		const parts = (offset || '+0400').match(/^([+-])(\d\d):?(\d\d)$/);
		const shift = parts ? (+parts[2] * 60 + +parts[3]) * (parts[1] === '-' ? -1 : 1) : 0;
		return new Intl.DateTimeFormat('ru-RU', { timeZone: 'UTC', dateStyle: 'short', timeStyle: 'medium' })
			.format(new Date(Date.parse(value) + shift * 60000));
	} catch (e) { return value; }
}
function mib(value) { return value == null ? '—' : (value / 1024).toFixed(1) + ' МиБ'; }
function summary(value) {
	const text = value || '';
	if (text.startsWith('NO_CHANGE')) return 'Изменений нет';
	if (text.startsWith('APPLIED')) return 'Изменения применены';
	if (text.startsWith('NEEDS_REVIEW')) return 'Требуется проверка изменений';
	if (text === 'DISABLED') return 'Автообновление выключено';
	return text;
}

return view.extend({
	handleSaveApply: null,
	handleSave: null,
	handleReset: null,
	load: function() { return getStatus(); },

	render: function(initial) {
		const page = E('div', { class: 'cbi-map' });
		const notice = E('div', { 'aria-live': 'polite' });
		const tabs = E('ul', { class: 'cbi-tabmenu', role: 'tablist' });
		const panel = E('div', { role: 'tabpanel', id: 'flowseal-panel' });
		let data = initial || {}, selected = 0, busy = !!(data.job && data.job.state === 'running'), lastJob = data.job, sequence = 0;
		let listDraft = null, previewActive = false;
		const tabNames = ['Основные настройки', 'Списки', 'Обновления', 'Диагностика'];

		function notify(text, error) {
			notice.replaceChildren(node('p', { class: error ? 'alert-message error' : 'alert-message notice' }, text));
		}
		function savedLists() {
			const s = data.settings || {};
			return { time:s.update_at || '05:30', zone:s.schedule_zone || '+04:00', enabled:!!s.auto_lists };
		}
		function dirtyLists() {
			const saved = savedLists();
			return listDraft && (Object.keys(listDraft.lists).length ||
				listDraft.time !== saved.time || listDraft.zone !== saved.zone || listDraft.enabled !== saved.enabled);
		}
		function leave(event) {
			if (page.isConnected && dirtyLists()) { event.preventDefault(); event.returnValue = ''; }
		}
		function refresh() {
			return getStatus().then(function(value) { data = value || {}; redraw(); });
		}
		async function watch(token) {
			while (page.isConnected && sequence === token) {
				await new Promise(function(resolve) { setTimeout(resolve, 1500); });
				try {
					const result = await getJob();
					if (!result.job || result.job.state === 'running') continue;
					busy = false; lastJob = result.job;
					if (lastJob.action === 'lists-config' && lastJob.state === 'ok') listDraft = null;
					notify((stateNames[lastJob.state] || lastJob.state) + (lastJob.summary ? ' · ' + summary(lastJob.summary) : ''), lastJob.state === 'error');
					await refresh();
					return;
				} catch (error) {
					notify('Связь прервалась. Проверка состояния продолжится.');
				}
			}
		}
		async function run(action, args, contents) {
			if (busy || previewActive) return;
			busy = true;
			const progress = {
				configure: 'Сохраняем и применяем стратегию…',
				schedule: 'Сохраняем настройки автообновления…',
				enable: args && args.value ? 'Запускаем Zapret2…' : 'Останавливаем Zapret2…',
				restart: 'Перезапускаем Zapret2…',
				revert: 'Возвращаем предыдущую конфигурацию…',
				'update-lists': 'Проверяем и обновляем официальные списки…',
				'check-release': 'Проверяем версии Flowseal и Zapret2…',
				'lists-config': 'Сохраняем списки и настройки обновления…',
				'strategy-save': 'Проверяем и сохраняем пользовательскую стратегию…',
				'strategy-delete': 'Удаляем пользовательскую стратегию…',
				autostart: 'Сохраняем настройку автозапуска…'
			};
			notify(progress[action] || 'Выполняем операцию…');
			try {
				const result = await start(action, args || {}, contents || '');
				if (result.error) throw new Error(result.error);
				lastJob = result;
				redraw();
				await watch(++sequence);
			} catch (error) {
				busy = false;
				notify(error.message || 'Ошибка RPC', true);
				redraw();
			}
		}
		function operation(text, action, args, cls) {
			return button(text, cls, function() { run(action, args); }, busy);
		}
		async function preview(args) {
			if (busy || previewActive) throw new Error('Дождитесь завершения текущей операции.');
			previewActive = true;
			try {
				const result = await start('preview', {}, JSON.stringify(args));
				if (result.error || !result.id) throw new Error(result.error || 'Предпросмотр недоступен.');
				for (let attempt = 0; attempt < 30; attempt++) {
					await new Promise(resolve => setTimeout(resolve, 350));
					const {job} = await getJob();
					if (!job || job.id !== result.id) throw new Error('Операция была заменена. Обновите предпросмотр.');
					if (job.state !== 'running') {
						if (!job.preview) throw new Error(job.summary || 'Проверьте параметры стратегии.');
						return job.preview;
					}
				}
				throw new Error('Подготовка предпросмотра занимает больше времени. Повторите попытку.');
			} finally { previewActive = false; }
		}

		function editStrategy(entry) {
			const name = E('input', {id:'flowseal-custom-name', type:'text', maxlength:80, class:'cbi-input-text'});
			const description = E('input', {id:'flowseal-custom-description', type:'text', maxlength:320, class:'cbi-input-text'});
			const args = E('textarea', {rows:16, maxlength:16384, class:'cbi-input-textarea',
				'aria-label':'Аргументы стратегии', style:'font-family:monospace'});
			name.value = entry.name || ''; description.value = entry.description || ''; args.value = entry.text || '';
			const error = E('p', {'aria-live':'polite'});
			ui.showModal(entry.id ? 'Изменить стратегию' : 'Новая стратегия', [
				field('Название', name), field('Описание', description),
				node('p', {}, 'Один аргумент на строку. Списки указываются как ipset/имя, Lua — как @lua/имя. Строки с # — комментарии.'),
				args, error,
				E('div', {class:'right'}, [
					button('Отмена', '', () => ui.hideModal()),
					button('Сохранить', 'cbi-button-apply', function() {
						if (!name.value.trim() || !args.value.trim()) { error.textContent = 'Укажите название и аргументы стратегии.'; return; }
						ui.hideModal();
						run('strategy-save', {}, JSON.stringify({id:entry.id || '', name:name.value.trim(),
							description:description.value, text:args.value}));
					})
				])
			]);
		}

		function settingsPanel() {
			const s = data.settings || {};
			const preset = E('select', {id:'flowseal-preset', class:'cbi-input-select'});
			preset.append(E('optgroup', {label:'Официальные Flowseal'}, (data.presets || []).map(name => node('option', {value:name}, name))));
			preset.append(E('optgroup', {label:'Пользовательские'}, (data.strategies || []).map(item => node('option', {value:item.id}, item.name))));
			preset.value = s.preset;
			const ws = select(modeNames.ws, s.ws, 'flowseal-ws');
			const game = select(modeNames.game, s.game, 'flowseal-game');
			const ipset = select(modeNames.ipset, s.ipset, 'flowseal-ipset');
			const offload = select(modeNames.offload, s.offload, 'flowseal-offload');
			const tcp = E('input', { id: 'flowseal-tcp', type: 'text', value: s.game_tcp || '', placeholder: '1024-65535', maxlength: 180 });
			const udp = E('input', { id: 'flowseal-udp', type: 'text', value: s.game_udp || '', placeholder: '1024-65535', maxlength: 180 });
			const tcpRow = field('Порты TCP', tcp), udpRow = field('Порты UDP', udp);
			const fakeChoices = {original:'Оригинальный файл'};
			(data.fakes || []).forEach(name => { fakeChoices[name] = name; });
			const discord = select(fakeChoices, s.fakes?.discord || 'original', 'flowseal-discord');
			const gamefake = select(fakeChoices, s.fakes?.game || 'original', 'flowseal-game-fake');
			function gameFields() {
				tcpRow.hidden = tcp.disabled = !['all', 'tcp'].includes(game.value);
				udpRow.hidden = udp.disabled = !['all', 'udp'].includes(game.value);
				tcpRow.style.display = tcpRow.hidden ? 'none' : '';
				udpRow.style.display = udpRow.hidden ? 'none' : '';
			}
			game.addEventListener('change', gameFields);
			gameFields();
			const fields = [preset, ws, game, ipset, offload, tcp, udp, discord, gamefake];
			const selection = () => ({ preset:preset.value, ws:ws.value, game:game.value, ipset:ipset.value,
				offload:offload.value, game_tcp:tcp.value.trim(), game_udp:udp.value.trim(),
				fakes:{discord:discord.value, game:gamefake.value} });
			function applyStrategy() {
				const args = { preset: preset.value, ws: ws.value, game: game.value, ipset: ipset.value,
					offload: offload.value, tcp: tcp.value.trim(), udp: udp.value.trim(), discord:discord.value, game_fake:gamefake.value };
				if (args.offload !== s.offload)
					confirm('Изменить ускорение маршрутизации?', modeNames.offload[args.offload] +
						'. Режим будет применён вместе с выбранной стратегией.', function() { run('configure', args); });
				else run('configure', args);
			}
			const actions = formActions(fields, 'Сохранить и применить', applyStrategy, busy || !data.initialized, gameFields);
			if ((data.strategies || []).some(item => item.id === s.preset && item.modified))
				actions.push(button('Применить новую версию активной стратегии', '', applyStrategy, busy));
			const text = E('textarea', {readonly:'readonly', rows:14, class:'cbi-input-textarea',
				'aria-label':'Полная конфигурация nfqws2', style:'font-family:monospace;white-space:pre;overflow:auto'});
			const viewMode = select({draft:'Предпросмотр выбранных параметров', active:'Действующая конфигурация'},
				'draft', 'flowseal-preview-mode');
			const previewMessage = E('p', {'aria-live':'polite'});
			let prepared, timeout, refreshing = false, requested = false;
			const copy = button('Копировать конфигурацию', '', function() {
				text.focus(); text.select();
				if (document.execCommand('copy')) previewMessage.textContent = 'Конфигурация скопирована.';
				else previewMessage.textContent = 'Нажмите Ctrl+C, чтобы скопировать выделенный текст.';
			}, true);
			const details = E('details', {}, [
				node('summary', {}, 'Конфигурация выбранной стратегии'),
				field('Источник', viewMode), previewMessage, text, copy,
				E('details', {}, [node('summary', {}, 'Правила захвата OpenWrt для предпросмотра'),
					E('pre', {id:'flowseal-preview-capture', style:'white-space:pre-wrap;overflow-wrap:anywhere'})])
			]);
			function paintPreview() {
				text.value = prepared?.[viewMode.value] || '';
				copy.disabled = !text.value;
				details.querySelector('pre').textContent = prepared?.capture || '';
			}
			async function updatePreview() {
				if (!details.open || !details.isConnected) return;
				if (refreshing) { requested = true; return; }
				if (busy || previewActive) return;
				refreshing = true;
				previewMessage.textContent = 'Готовим предварительный просмотр…';
				try {
					prepared = await preview(selection());
					previewMessage.textContent = 'Предпросмотр учитывает выбранные, в том числе несохранённые, параметры.';
				} catch (error) {
					prepared = null; previewMessage.textContent = error.message;
				} finally {
					refreshing = false; paintPreview();
					if (requested) { requested = false; updatePreview(); }
				}
			}
			details.addEventListener('toggle', updatePreview);
			viewMode.addEventListener('change', paintPreview);
			fields.forEach(field => field.addEventListener('input', function() {
				clearTimeout(timeout); timeout = setTimeout(updatePreview, 300);
			}));
			const clone = button('Копировать выбранную', '', async function() {
				try {
					const entry = preset.value.startsWith('user-') ? await getStrategy(preset.value) :
						{text:(await preview(selection())).editor, name:preset.value};
					if (entry.error) throw new Error(entry.error);
					editStrategy({name:entry.name + ' (копия)', description:entry.description, text:entry.text});
				} catch (error) { notify(error.message, true); }
			}, busy);
			const edit = button('Изменить', '', async function() {
				const entry = await getStrategy(preset.value);
				if (entry.error) notify(entry.error, true); else editStrategy(entry);
			}, busy);
			const remove = button('Удалить', 'cbi-button-negative', function() {
				const id = preset.value;
				confirm('Удалить пользовательскую стратегию?', 'Удалённую стратегию нельзя будет выбрать для новых настроек.',
					() => run('strategy-delete', {id}));
			}, busy);
			function libraryButtons() {
				edit.disabled = busy || !preset.value.startsWith('user-');
				remove.disabled = edit.disabled || preset.value === s.preset;
			}
			preset.addEventListener('input', libraryButtons);
			libraryButtons();
			return [
				group('Служба', [
					node('p', {}, (stateNames[data.process && data.process.state] || 'Нет данных') +
						' · Zapret2 ' + ((data.installed || {}).core || '—') + ' · Flowseal ' + ((data.installed || {}).flowseal || '—')),
					E('div', { class: 'cbi-page-actions' }, [
						operation(s.enabled ? 'Остановить' : 'Запустить', 'enable', { value: !s.enabled }),
						button('Перезапустить', '', function() { run('restart'); }, busy || !s.enabled),
						button('Вернуть предыдущую конфигурацию', '', function() {
							confirm('Вернуть предыдущую конфигурацию?', 'Будет восстановлено предыдущее проверенное поколение.', function() { run('revert'); });
						}, busy || !data.previous),
						operation(data.autostart ? 'Выключить автозапуск' : 'Включить автозапуск', 'autostart', {value:!data.autostart})
					])
				]),
				group('Стратегия', [
					field('Активная стратегия', preset),
					field('YouTube WS', ws, 'При маршрутизации YouTube через Podkop оставьте выключенным.'),
					field('Game Filter', game),
					tcpRow, udpRow,
					field('IPSet Filter', ipset),
					field('Ускорение маршрутизации (Flow offloading)', offload,
						'Режим OpenWrt оставляет общее ускорение без изменений. Аппаратный режим требует поддержки устройства и интерфейсов.'),
					E('details', {}, [node('summary', {}, 'Дополнительные настройки UDP fake'),
						field('Discord UDP/Voice', discord), field('Game Filter UDP', gamefake)]),
					details,
					E('div', {class:'cbi-page-actions'}, [
						button('Новая стратегия', '', () => editStrategy({text:'--wf-tcp-out=80,443\n--wf-udp-out=443\n'}), busy),
						clone, edit, remove]),
					E('div', { class: 'cbi-page-actions' }, actions)
				])
			];
		}

		function listsPanel() {
			const last = data.last_lists || {}, review = data.review;
			if (!dirtyLists()) listDraft = Object.assign({base:data.manifest, lists:{}, originals:{}}, savedLists());
			const check = E('input', { id: 'flowseal-auto', type: 'checkbox' });
			check.checked = listDraft.enabled; check.disabled = busy;
			const schedule = E('input', { id: 'flowseal-time', type: 'time', value: listDraft.time });
			schedule.disabled = busy;
			schedule.required = true;
			const systemZone = (data.router_zone || '+0000').replace(/^(...)(..)$/, '$1:$2');
			const localZone = select({system:'Системный часовой пояс (UTC' + systemZone + ')', fixed:'Фиксированное смещение UTC'},
				listDraft.zone === 'system' ? 'system' : 'fixed', 'flowseal-zone');
			const offset = E('input', {id:'flowseal-offset', type:'text', maxlength:6, placeholder:'+04:00',
				pattern:'([+-](0[0-9]|1[0-3]):[0-5][0-9]|[+-]14:00)', class:'cbi-input-text'});
			offset.value = listDraft.zone === 'system' ? '+04:00' : listDraft.zone;
			const offsetRow = field('Смещение от UTC', offset);
			offsetRow.hidden = localZone.value === 'system';
			const note = E('p', {'aria-live':'polite'});
			const apply = button('Сохранить и применить', 'cbi-button-apply', function() {
				if (!schedule.reportValidity() || (localZone.value === 'fixed' && !offset.reportValidity())) return;
				run('lists-config', {}, JSON.stringify({base:listDraft.base, enabled:listDraft.enabled,
					time:listDraft.time, zone:listDraft.zone, lists:listDraft.lists}));
			});
			const cancel = button('Отменить изменения', '', function() { listDraft = null; redraw(); });
			function updateDraft() {
				offsetRow.hidden = localZone.value === 'system';
				offsetRow.style.display = offsetRow.hidden ? 'none' : '';
				offset.disabled = busy || offsetRow.hidden;
				offset.required = !offsetRow.hidden;
				listDraft.enabled = check.checked;
				listDraft.time = schedule.value;
				listDraft.zone = offsetRow.hidden ? 'system' : offset.value;
				const dirty = !!dirtyLists();
				apply.disabled = cancel.disabled = busy || !dirty;
				note.textContent = dirty ? 'Есть несохранённые изменения.' : '';
			}
			[check, schedule, localZone, offset].forEach(field => field.addEventListener('input', updateDraft));
			updateDraft();
			const savedZone = savedLists().zone === 'system' ? systemZone : savedLists().zone;
			const official = group('Официальные списки', [
				node('p', {}, 'Последний результат: ' + (summary(last.summary) || '—') + ' · ' + time(last.at, savedZone) + ' · UTC' + savedZone),
				node('p', {}, 'Ревизия: ' + (data.lists_commit || '—')),
				E('ul', {}, (data.lists || []).map(function(item) { return node('li', {}, item.name + ' · ' + (item.bytes == null ? '—' : item.bytes + ' байт')); })),
				field('Ежедневное автообновление', check),
				field('Время обновления', schedule),
				field('Часовой пояс расписания', localZone),
				offsetRow,
				E('div', { class: 'cbi-page-actions' }, [operation('Обновить сейчас', 'update-lists')])
			]);
			const output = [official];
			if (review) output.push(group('Требуется проверка изменений', [
				node('p', {}, 'Ревизия ' + review.commit),
				E('ul', {}, (review.changes || []).map(function(row) {
					const diff = row.name ? row.name + ': +' + row.added + ', −' + row.removed + '. ' : '';
					return node('li', {}, diff + (reasons[row.reason] || row.reason || ''));
				})),
				button('Применить рассмотренные изменения', 'cbi-button-apply', function() {
					confirm('Применить изменения списков?', 'Будет применён только набор с указанной ревизией.', function() { run('apply-lists', { sha256: review.ref }); });
				}, busy)
			]));
			output.push(group('Пользовательские списки', (data.custom || []).map(function(name) {
				return E('div', {class:'cbi-value', style:'display:grid;grid-template-columns:minmax(0,min(48%,19rem)) minmax(0,1fr);align-items:center;gap:.75rem'}, [
					node('div', {}, labels[name] || name),
					E('div', { class: 'cbi-value-field' }, [
						button('Редактировать', '', async function() {
							try {
								if (!(name in listDraft.originals)) {
									const result = await getList(name);
									if (result.error) throw new Error(result.error);
									listDraft.originals[name] = result.contents || '';
								}
								const edit = E('textarea', { class: 'cbi-input-textarea', rows: 14, maxlength: 262144, 'aria-label': labels[name] });
								edit.value = listDraft.lists[name] ?? listDraft.originals[name];
								ui.showModal(labels[name], [
									edit,
									E('div', { class: 'right' }, [
										button('Отмена', '', function() { ui.hideModal(); }),
										button('Сохранить', 'cbi-button-apply', function() {
											if (edit.value === listDraft.originals[name]) delete listDraft.lists[name];
											else listDraft.lists[name] = edit.value;
											ui.hideModal(); updateDraft();
										})
									])
								]);
							} catch (error) { notify(error.message || 'Файл недоступен', true); }
						}, busy)
					])
				]);
			})));
			output.push(note, E('div', {class:'cbi-page-actions'}, [apply, cancel]));
			return output;
		}

		function updatesPanel() {
			const available = data.available || {}, installed = data.installed || {};
			function release(kind, heading, key) {
				const candidate = (data.prepared || {})[kind] || {};
				return group(heading, [
					node('p', {}, 'Установлено: ' + (installed[key] || '—') + ' · Доступно: ' + (available[key] || '—')),
					node('p', {}, candidate.state === 'ok' ? 'Кандидат проверен: dry-run и загрузка Lua прошли.' :
						(candidate.summary || 'Кандидат ещё не подготовлен.')),
					candidate.comparison ? node('p', {}, 'Добавлены: ' + ((candidate.comparison.added || []).join(', ') || '—') +
						' · Изменены: ' + ((candidate.comparison.changed || []).join(', ') || '—') +
						' · Удалены: ' + ((candidate.comparison.removed || []).join(', ') || '—')) : E('span'),
					E('div', { class: 'cbi-page-actions' }, [
						button('Подготовить', '', function() { run('prepare-' + kind, { tag: available[key] }); }, busy || !available[key]),
						button('Применить выпуск', 'cbi-button-apply', function() {
							confirm('Применить подготовленный выпуск?', 'Текущее поколение сохранится для отката.', function() { run('apply-' + kind, { sha256: candidate.reference }); });
						}, busy || !candidate.reference)
					])
				]);
			}
			return [group('Проверка релизов', [operation('Проверить обновления', 'check-release')]),
				release('flow', 'Каталог Flowseal и файлы Lua/fake', 'flowseal'),
				release('core', 'Ядро Zapret2', 'core')];
		}
		function diagnosticsPanel() {
			const p = data.process || {}, r = data.resources || {};
			const project = data.project || {};
			return [group('Состояние', [
				node('p', {}, 'nfqws2: ' + (stateNames[p.state] || '—') + ' · PID: ' + (p.pid || '—') + ' · RSS: ' + mib(p.rss)),
				node('p', {}, 'Доступная RAM: ' + mib(r.memory) + ' · Свободно в overlay: ' + mib(r.overlay)),
				node('p', {}, 'Manifest: ' + (data.manifest || '—') + ' · Pending: ' + (data.pending ? 'есть' : 'отсутствует')),
				operation('Проверить и восстановить состояние', 'recover')
			]), group('Последняя операция', [
				node('p', {}, lastJob ? ((stateNames[lastJob.state] || lastJob.state) + ' · ' + time(lastJob.at)) : '—'),
				node('pre', {}, lastJob && (lastJob.log || lastJob.summary) || '—')
			]), group('О проекте', [
				node('p', {}, (project.name || 'Flowseal-OpenWrt') + ' ' + (project.version || '—') +
					' · независимый менеджер Zapret2 и стратегий Flowseal для OpenWrt.'),
				node('p', {}, 'Zapret2 ' + (data.installed?.core || '—') + ' · Flowseal ' + (data.installed?.flowseal || '—')),
				E('p', {}, [
					node('a', {href:project.repository || 'https://github.com/Valturere/Flowseal-OpenWrt'}, 'Репозиторий менеджера'),
					' · ', node('a', {href:'https://github.com/bol-van/zapret2'}, 'Zapret2'),
					' · ', node('a', {href:'https://github.com/Flowseal/zapret-discord-youtube'}, 'Flowseal'),
					' · ', node('a', {href:'https://github.com/openwrt/openwrt'}, 'OpenWrt')
				]),
				node('p', {}, 'Лицензии Zapret2, Flowseal и LuaJIT входят в установочный комплект.')
			])];
		}

		function redraw() {
			tabs.replaceChildren();
			tabNames.forEach(function(name, index) {
				const b = node('a', { href: '#flowseal-panel' }, name);
				b.addEventListener('click', function(event) { event.preventDefault(); selected = index; redraw(); panel.focus(); });
				b.setAttribute('role', 'tab');
				b.setAttribute('aria-selected', String(index === selected));
				b.setAttribute('aria-controls', panel.id);
				tabs.appendChild(E('li', { class: index === selected ? 'cbi-tab' : 'cbi-tab-disabled' }, [b]));
			});
			const views = [settingsPanel, listsPanel, updatesPanel, diagnosticsPanel];
			panel.replaceChildren.apply(panel, data.initialized ? views[selected]() : [
				node('p', {}, 'Управляемая установка Zapret2 ещё не инициализирована.')
			]);
		}
		panel.tabIndex = -1;
		page.append(node('h2', {}, 'Zapret2 · Flowseal'), notice, tabs, panel);
		window.addEventListener('beforeunload', leave);
		redraw();
		if (busy) setTimeout(function() { watch(++sequence); }, 0);
		else getJob().then(function(result) { if (result.job) { lastJob = result.job; if (selected === 3) redraw(); } }).catch(function() {});
		return page;
	}
});
