'use strict';
'require view';
'require rpc';
'require ui';

const getStatus = rpc.declare({ object: 'flowseal', method: 'status' });
const getJob = rpc.declare({ object: 'flowseal', method: 'job' });
const getDiagnostics = rpc.declare({ object: 'flowseal', method: 'diagnostics' });
const getCrash = rpc.declare({ object: 'flowseal', method: 'crash' });
const getList = rpc.declare({ object: 'flowseal', method: 'get_list', params: ['name'] });
const getStrategy = rpc.declare({ object: 'flowseal', method: 'get_strategy', params: ['id'] });
const start = rpc.declare({ object: 'flowseal', method: 'start', params: ['action', 'args', 'contents'] });

const modeNames = {
	ws: { disabled: _("Off"), 'ws-disorder': 'ws-disorder', 'ws-disorder2': 'ws-disorder2', 'ws-fake': 'ws-fake' },
	game: { disabled: _("Off"), all: _("TCP and UDP"), tcp: _("TCP only"), udp: _("UDP only") },
	ipset: { loaded: _("Use IPSet (loaded)"), none: _("No addresses (none)"), any: _("All addresses (any)") },
	offload: { software: _("Software (software)"), hardware: _("Hardware (hardware)"), none: _("Disabled (none)"), donttouch: _("As in OpenWrt (donttouch)") },
	capture: {performance:_("Performance"), compatibility:_("Compatibility"), custom:_("Custom")},
	gro: {default:_("System default (Default)"), off:_("Disabled (Disabled)"), on:_("Enabled (Enabled)")}
};
const packetDefaults = {tcp_out:20, tcp_in:10, udp_out:5, udp_in:3};
const errors = {
	RX_GRO_UNAVAILABLE: _("This network interface feature cannot be changed."),
	RX_GRO_APPLY_FAILED: _("The driver did not confirm the rx-gro-list change."),
	CRASH_UNAVAILABLE: _("The saved crash dump is unavailable.")
};
const labels = {
	'zapret-hosts-user.txt': _("User domains"),
	'zapret-hosts-google.txt': _("User Google domains"),
	'zapret-hosts-user-exclude.txt': _("Domain exclusions"),
	'zapret-ip-user-exclude.txt': _("IPv4 exclusions")
};
const stateNames = { running: _("Running"), stopped: _("Stopped"), error: _("Error"), ok: _("Done"), review: _("Review required") };
const reasons = {
	large_record_diff: _("The record count changed substantially"),
	large_prefix_change: _("Large IPv4 prefixes changed"),
	large_address_coverage_diff: _("IPv4 address coverage changed substantially"),
	dependent_include_exclude_changes: _("Inclusion and exclusion lists both changed")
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
		node('label', { class: 'cbi-value-title', id: title, for: control.id }, name),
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
	const cancel = button(_("Discard changes"), '', function() {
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
function confirm(title, text, action, label) {
	ui.showModal(title, [
		node('p', {}, text),
		E('div', { class: 'right' }, [
			button(_("Cancel"), '', function() { ui.hideModal(); }),
			button(label || _("Apply changes"), 'cbi-button-action important', function() { ui.hideModal(); action(); })
		])
	]);
}
function time(value, offset) {
	if (!value) return '—';
	try {
		const parts = (offset || '+0400').match(/^([+-])(\d\d):?(\d\d)$/);
		const shift = parts ? (+parts[2] * 60 + +parts[3]) * (parts[1] === '-' ? -1 : 1) : 0;
		return new Intl.DateTimeFormat(document.documentElement.lang || undefined, { timeZone: 'UTC', dateStyle: 'short', timeStyle: 'medium' })
			.format(new Date(Date.parse(value) + shift * 60000));
	} catch (e) { return value; }
}
function mib(value) { return value == null ? '—' : (value / 1024).toFixed(1) + " " + _("MiB"); }
function summary(value) {
	const text = value || '';
	if (errors[text]) return errors[text];
	if (text.startsWith('NO_CHANGE')) return _("No changes");
	if (text.startsWith('APPLIED')) return _("Changes applied");
	if (text.startsWith('NEEDS_REVIEW')) return _("Review changes");
	if (text === 'DISABLED') return _("Automatic updates are off");
	return text;
}

return view.extend({
	handleSaveApply: null,
	handleSave: null,
	handleReset: null,
	load: function() { return getStatus(); },

	render: function(initial) {
		const page = E('div', { class: 'cbi-map flowseal' });
		const style = E('link', {rel:'stylesheet', href:L.resource('view/flowseal/manager.css')});
		const notice = E('div', { 'aria-live': 'polite' });
		const tabs = E('ul', { class: 'cbi-tabmenu', role: 'tablist' });
		const panel = E('div', { role: 'tabpanel', id: 'flowseal-panel' });
		let data = initial || {}, selected = 0, busy = !!(data.job && data.job.state === 'running'), lastJob = data.job, sequence = 0;
		let listDraft = null, previewActive = false, diagnosis = null, diagnosing = false;
		const tabNames = [_("General"), _("Lists"), _("Updates"), _("Diagnostics")];

		function notify(text, error) {
			notice.replaceChildren(node('p', { class: error ? 'alert-message error' : 'alert-message notice' }, text));
		}
		function savedLists() {
			const s = data.settings || {};
			return { time:s.update_at || '05:30', zone:s.schedule_zone || '+04:00', enabled:!!s.auto_lists,
				release_at:s.release_at || '05:45', auto_releases:s.auto_releases !== false };
		}
		function dirtyLists() {
			const saved = savedLists();
			return listDraft && (Object.keys(listDraft.lists).length ||
				Object.keys(saved).some(key => listDraft[key] !== saved[key]));
		}
		function leave(event) {
			if (page.isConnected && dirtyLists()) { event.preventDefault(); event.returnValue = ''; }
		}
		function refresh() {
			return getStatus().then(function(value) { data = value || {}; diagnosis = null; redraw(); });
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
					notify(_("Connection interrupted. The status check will continue."));
				}
			}
		}
		async function run(action, args, contents) {
			if (busy || previewActive) return;
			busy = true;
			const progress = {
				configure: _("Saving and applying strategy…"),
				schedule: _("Saving automatic update settings…"),
				enable: args && args.value ? _("Starting Zapret2…") : _("Stopping Zapret2…"),
				restart: _("Restarting Zapret2…"),
				revert: _("Restoring previous configuration…"),
				'update-lists': _("Checking and updating official lists…"),
				'check-release': _("Checking Flowseal and Zapret2 versions…"),
				'lists-config': _("Saving lists and update settings…"),
				'strategy-save': _("Checking and saving custom strategy…"),
				'strategy-delete': _("Deleting custom strategy…"),
				autostart: _("Saving startup settings…")
			};
			notify(progress[action] || _("Running operation…"));
			try {
				const result = await start(action, args || {}, contents || '');
				if (result.error) throw new Error(result.error);
				lastJob = result;
				redraw();
				await watch(++sequence);
			} catch (error) {
				busy = false;
					notify(summary(error.message) || _("RPC error"), true);
				redraw();
			}
		}
		function operation(text, action, args, cls) {
			return button(text, cls, function() { run(action, args); }, busy);
		}
		async function preview(args) {
			if (busy || previewActive) throw new Error(_("Wait for the current operation to finish."));
			previewActive = true;
			try {
				const result = await start('preview', {}, JSON.stringify(args));
				if (result.error || !result.id) throw new Error(result.error || _("Preview is unavailable."));
				for (let attempt = 0; attempt < 30; attempt++) {
					await new Promise(resolve => setTimeout(resolve, 350));
					const {job} = await getJob();
					if (!job || job.id !== result.id) throw new Error(_("The operation was replaced. Refresh the preview."));
					if (job.state !== 'running') {
						if (!job.preview) throw new Error(job.summary || _("Check the strategy settings."));
						return job.preview;
					}
				}
				throw new Error(_("The preview is taking longer than expected. Try again."));
			} finally { previewActive = false; }
		}

		function editStrategy(entry) {
			const name = E('input', {id:'flowseal-custom-name', type:'text', maxlength:80, class:'cbi-input-text'});
			const description = E('input', {id:'flowseal-custom-description', type:'text', maxlength:320, class:'cbi-input-text'});
			const args = E('textarea', {rows:16, maxlength:16384, class:'cbi-input-textarea flowseal-editor',
				'aria-label':_("Strategy arguments")});
			name.value = entry.name || ''; description.value = entry.description || ''; args.value = entry.text || '';
			const error = E('p', {'aria-live':'polite'});
			ui.showModal(entry.id ? _("Edit strategy") : _("New strategy"), [
				field(_("Name"), name), field(_("Description"), description),
				node('p', {}, _("Enter one argument per line. Use ipset/name for lists and @lua/name for Lua. Lines starting with # are comments.")),
				args, error,
				E('div', {class:'right'}, [
					button(_("Cancel"), '', () => ui.hideModal()),
					button(_("Save"), 'cbi-button-apply', function() {
						if (!name.value.trim() || !args.value.trim()) { error.textContent = _("Enter a name and strategy arguments."); return; }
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
			preset.append(E('optgroup', {label:_("Official Flowseal presets")}, (data.presets || []).map(name => node('option', {value:name}, name))));
			preset.append(E('optgroup', {label:_("User strategies")}, (data.strategies || []).map(item => node('option', {value:item.id}, item.name))));
			preset.value = s.preset;
			const ws = select(modeNames.ws, s.ws, 'flowseal-ws');
			const capture = select(modeNames.capture, s.capture_policy || 'compatibility', 'flowseal-capture');
			const descriptions = {
				performance:_("Capture only the first packets to reduce CPU usage and let eligible connections enter flow offload."),
				compatibility:_("Keep outgoing capture active and use the original reply settings. Supports YouTube WS. Throughput may be lower."),
				custom:_("Choose the packet count in each direction. Select Compatibility to use YouTube WS.")
			};
			const captureHint = node('p', {class:'cbi-value-description', 'aria-live':'polite'}, '');
			const packetLabels = {tcp_out:_("TCP outbound"), tcp_in:_("TCP inbound"), udp_out:_("UDP outbound"), udp_in:_("UDP inbound")};
			const windows = Object.keys(packetDefaults).map(key => {
				const value = s.capture_windows?.[key] ?? packetDefaults[key];
				const type = select({limited:_("Limited"), off:_("Off"), keepalive:_("Long-running (keepalive)")},
					value === 0 ? 'off' : value === 'keepalive' ? 'keepalive' : 'limited', 'flowseal-type-' + key);
				const count = E('input', {id:'flowseal-count-' + key, type:'number', min:1, max:65535, step:1,
					value:typeof value === 'number' && value > 0 ? value : packetDefaults[key], 'aria-label':packetLabels[key]});
				const row = field(packetLabels[key], type);
				row.querySelector('.cbi-value-field').append(count);
				return {key, type, count, row};
			});
			const resetWindows = button(_("Reset windows to Performance"), '', function() {
				windows.forEach(({key, type, count}) => {
					type.value = 'limited';
					count.value = packetDefaults[key];
					type.dispatchEvent(new Event('input'));
				});
			});
			function captureFields() {
				captureHint.textContent = descriptions[capture.value];
				resetWindows.hidden = capture.value !== 'custom';
				windows.forEach(({type, count, row}) => {
					row.hidden = capture.value !== 'custom';
					count.disabled = row.hidden || type.value !== 'limited';
					count.hidden = count.disabled;
				});
			}
			[capture, ...windows.map(item => item.type)].forEach(control => control.addEventListener('input', captureFields));
			captureFields();
			const game = select(modeNames.game, s.game, 'flowseal-game');
			const ipset = select(modeNames.ipset, s.ipset, 'flowseal-ipset');
			const offload = select(modeNames.offload, s.offload, 'flowseal-offload');
			offload.querySelector('option[value="hardware"]').disabled = !data.hardware;
			const tcp = E('input', { id: 'flowseal-tcp', type: 'text', value: s.game_tcp || '', placeholder: '1024-65535', maxlength: 180 });
			const udp = E('input', { id: 'flowseal-udp', type: 'text', value: s.game_udp || '', placeholder: '1024-65535', maxlength: 180 });
			const tcpRow = field(_("TCP ports"), tcp), udpRow = field(_("UDP ports"), udp);
			const fakeChoices = {original:_("Original file")};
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
			const fields = [preset, ws, game, ipset, offload, tcp, udp, discord, gamefake, capture,
				...windows.flatMap(item => [item.type, item.count])];
			const selection = () => {
				const draft = {base:data.manifest, preset:preset.value, ws:ws.value, game:game.value, ipset:ipset.value,
					offload:offload.value, game_tcp:tcp.value.trim(), game_udp:udp.value.trim(),
					fakes:{discord:discord.value, game:gamefake.value}, capture_policy:capture.value};
				if (capture.value === 'custom') {
					draft.capture_windows = Object.fromEntries(windows.map(({key, type, count}) =>
						[key, type.value === 'limited' ? Number(count.value) : type.value === 'off' ? 0 : 'keepalive']));
				}
				return draft;
			};
			function applyStrategy() {
				if (windows.some(({count}) => !count.disabled && (!count.value || !count.reportValidity()))) return;
				const draft = selection();
				const save = () => run('configure-v2', {}, JSON.stringify(draft));
				const offloadNote = draft.offload !== s.offload ?
					' ' + _("The selected routing offload setting will also be applied.") : '';
				if (draft.capture_policy !== 'compatibility' && draft.ws !== 'disabled') {
					if (draft.capture_policy === 'performance' && (s.capture_policy || 'compatibility') === 'compatibility' &&
					    s.ws !== 'disabled' && ws.value === s.ws) {
						confirm(_("Apply Performance?"), _("Performance capture cannot sustain the TCP window compensation required by YouTube WS. YouTube WS will be turned off.") + offloadNote,
							() => { draft.ws = 'disabled'; save(); }, _("Disable YouTube WS and apply"));
					} else {
						confirm(_("Switch to Compatibility?"), _("YouTube WS requires long-running TCP capture. Compatibility will be applied.") + offloadNote,
							() => { draft.capture_policy = 'compatibility'; save(); }, _("Switch and apply"));
					}
				} else if (offloadNote) {
					confirm(_("Change routing offload?"), modeNames.offload[draft.offload] + '.' + offloadNote, save);
				} else save();
			}
			const actions = formActions(fields, _("Apply changes"), applyStrategy, busy || !data.initialized,
				() => { gameFields(); captureFields(); });
			if ((data.strategies || []).some(item => item.id === s.preset && item.modified))
				actions.push(button(_("Apply the new version of the active strategy"), '', applyStrategy, busy));
			const text = E('textarea', {readonly:'readonly', rows:14, class:'cbi-input-textarea flowseal-editor',
				'aria-label':_("Full nfqws2 configuration")});
			const viewMode = select({draft:_("Preview selected settings"), active:_("Active configuration")},
				'draft', 'flowseal-preview-mode');
			const previewMessage = E('p', {'aria-live':'polite'});
			let prepared, timeout, refreshing = false, requested = false;
			const copy = button(_("Copy configuration"), '', function() {
				text.focus(); text.select();
				if (document.execCommand('copy')) previewMessage.textContent = _("Configuration copied.");
				else previewMessage.textContent = _("Press Ctrl+C to copy the selected text.");
			}, true);
			const details = E('details', {}, [
				node('summary', {}, _("Selected strategy configuration")),
					field(_("Source"), viewMode), previewMessage, E('div', {class:'flowseal-actions'}, [copy]), text,
				E('details', {}, [node('summary', {}, _("OpenWrt capture rules")),
					E('pre', {id:'flowseal-preview-capture', style:'white-space:pre-wrap;overflow-wrap:anywhere'})])
			]);
			function paintPreview() {
				text.value = prepared?.[viewMode.value] || '';
				copy.disabled = !text.value;
				details.querySelector('pre').textContent =
					(viewMode.value === 'active' ? prepared?.activeCapture : prepared?.capture) || '';
			}
			async function updatePreview() {
				if (!details.open || !details.isConnected) return;
				if (refreshing) { requested = true; return; }
				if (busy || previewActive) return;
				refreshing = true;
				previewMessage.textContent = _("Preparing preview…");
				try {
					prepared = await preview(selection());
					previewMessage.textContent = _("The preview includes unsaved settings.");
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
			const clone = button(_("Copy selected strategy"), '', async function() {
				try {
					const entry = preset.value.startsWith('user-') ? await getStrategy(preset.value) :
						{text:(await preview(selection())).editor, name:preset.value};
					if (entry.error) throw new Error(entry.error);
					editStrategy({name:entry.name + " " + _("(copy)"), description:entry.description, text:entry.text});
				} catch (error) { notify(error.message, true); }
			}, busy);
			const edit = button(_("Edit"), '', async function() {
				const entry = await getStrategy(preset.value);
				if (entry.error) notify(entry.error, true); else editStrategy(entry);
			}, busy);
			const remove = button(_("Delete strategy"), 'cbi-button-negative', function() {
				const id = preset.value;
				confirm(_("Delete custom strategy?"), _("The deleted strategy will no longer be available for selection."),
					() => run('strategy-delete', {id}), _("Delete strategy"));
			}, busy);
			function libraryButtons() {
				edit.disabled = busy || !preset.value.startsWith('user-');
				remove.disabled = edit.disabled || preset.value === s.preset;
			}
			preset.addEventListener('input', libraryButtons);
			libraryButtons();
			return [
				group(_("Service"), [
					node('p', {}, (stateNames[data.process && data.process.state] || _("No data")) +
						' · Zapret2 ' + ((data.installed || {}).core || '—') + ' · Flowseal ' + ((data.installed || {}).flowseal || '—')),
					E('div', { class: 'cbi-page-actions' }, [
						operation(s.enabled ? _("Stop") : _("Start"), 'enable', { value: !s.enabled }),
						button(_("Restart"), '', function() { run('restart'); }, busy || !s.enabled),
						button(_("Restore previous configuration"), '', function() {
							confirm(_("Restore previous configuration?"), _("The previous verified generation will be restored."), function() { run('revert'); });
						}, busy || !data.previous),
						operation(data.autostart ? _("Disable autostart") : _("Enable autostart"), 'autostart', {value:!data.autostart})
					])
				]),
				group(_("Strategy"), [
					field(_("Active strategy"), preset),
					field(_("Capture mode"), capture), captureHint,
					...windows.map(item => item.row), resetWindows,
					field('YouTube WS', ws, _("Leave this off if YouTube is routed through Podkop.")),
					field('Game Filter', game),
					tcpRow, udpRow,
					field('IPSet Filter', ipset),
					field(_("Routing offload"), offload,
						_("The OpenWrt mode leaves system offloading unchanged. Hardware mode requires support from the device and interfaces.")),
					E('details', {}, [node('summary', {}, _("Advanced UDP fake settings")),
						field('Discord UDP/Voice', discord), field('Game Filter UDP', gamefake)]),
					details,
					E('div', {class:'cbi-page-actions'}, [
						button(_("New strategy"), '', () => editStrategy({text:'--wf-tcp-out=80,443\n--wf-udp-out=443\n'}), busy),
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
			const releaseCheck = E('input', {id:'flowseal-auto-releases', type:'checkbox'});
			releaseCheck.checked = listDraft.auto_releases;
			releaseCheck.disabled = busy;
			const releaseTime = E('input', {id:'flowseal-release-time', type:'time', value:listDraft.release_at, required:'required'});
			releaseTime.disabled = busy;
			const schedule = E('input', { id: 'flowseal-time', type: 'time', value: listDraft.time });
			schedule.disabled = busy;
			schedule.required = true;
			const systemZone = (data.router_zone || '+0000').replace(/^(...)(..)$/, '$1:$2');
			const localZone = select({system:_("System time zone (UTC") + systemZone + ')', fixed:_("Fixed UTC offset")},
				listDraft.zone === 'system' ? 'system' : 'fixed', 'flowseal-zone');
			const offset = E('input', {id:'flowseal-offset', type:'text', maxlength:6, placeholder:'+04:00',
				pattern:'([+-](0[0-9]|1[0-3]):[0-5][0-9]|[+-]14:00)', class:'cbi-input-text'});
			offset.value = listDraft.zone === 'system' ? '+04:00' : listDraft.zone;
			const offsetRow = field(_("UTC offset"), offset);
			offsetRow.hidden = localZone.value === 'system';
			const note = E('p', {'aria-live':'polite'});
			const apply = button(_("Save settings"), 'cbi-button-apply', function() {
				if (!schedule.reportValidity() || !releaseTime.reportValidity() ||
				    (localZone.value === 'fixed' && !offset.reportValidity())) return;
				run('lists-config', {}, JSON.stringify({base:listDraft.base, enabled:listDraft.enabled,
					time:listDraft.time, zone:listDraft.zone, lists:listDraft.lists,
					release_at:listDraft.release_at, auto_releases:listDraft.auto_releases}));
			});
			const cancel = button(_("Discard changes"), '', function() { listDraft = null; redraw(); });
			function updateDraft() {
				offsetRow.hidden = localZone.value === 'system';
				offsetRow.style.display = offsetRow.hidden ? 'none' : '';
				offset.disabled = busy || offsetRow.hidden;
				offset.required = !offsetRow.hidden;
				listDraft.enabled = check.checked;
				listDraft.time = schedule.value;
				listDraft.auto_releases = releaseCheck.checked;
				listDraft.release_at = releaseTime.value;
				listDraft.zone = offsetRow.hidden ? 'system' : offset.value;
				const dirty = !!dirtyLists();
				apply.disabled = cancel.disabled = busy || !dirty;
				note.textContent = dirty ? _("There are unsaved changes.") : '';
			}
			[check, schedule, releaseCheck, releaseTime, localZone, offset].forEach(field => field.addEventListener('input', updateDraft));
			updateDraft();
			const savedZone = savedLists().zone === 'system' ? systemZone : savedLists().zone;
			const official = group(_("Official lists"), [
				node('p', {}, _("Last result:") + " " + (summary(last.summary) || '—') + ' · ' + time(last.at, savedZone) + ' · UTC' + savedZone),
				node('p', {}, _("Revision:") + " " + (data.lists_commit || '—')),
				E('ul', {}, (data.lists || []).map(function(item) { return node('li', {}, item.name + ' · ' + (item.bytes == null ? '—' : item.bytes + " " + _("bytes"))); })),
				field(_("Automatic daily updates"), check),
				field(_("Update time"), schedule),
				field(_("Automatic release checks"), releaseCheck),
				field(_("Release check time"), releaseTime),
				field(_("Schedule time zone"), localZone),
				offsetRow,
				E('div', { class: 'cbi-page-actions' }, [operation(_("Update now"), 'update-lists')])
			]);
			const output = [official];
			if (review) output.push(group(_("Review changes"), [
				node('p', {}, _("Revision") + " " + review.commit),
				E('ul', {}, (review.changes || []).map(function(row) {
					const diff = row.name ? row.name + ': +' + row.added + ', −' + row.removed + '. ' : '';
					return node('li', {}, diff + (reasons[row.reason] || row.reason || ''));
				})),
				button(_("Apply reviewed changes"), 'cbi-button-apply', function() {
					confirm(_("Apply list changes?"), _("Only the lists from the specified revision will be applied."), function() { run('apply-lists', { sha256: review.ref }); });
				}, busy)
			]));
			output.push(group(_("User lists"), (data.custom || []).map(function(name) {
				return E('div', {class:'cbi-value', style:'display:grid;grid-template-columns:minmax(0,min(48%,19rem)) minmax(0,1fr);align-items:center;gap:.75rem'}, [
					node('div', {}, labels[name] || name),
					E('div', { class: 'cbi-value-field' }, [
						button(_("Edit list"), '', async function() {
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
										button(_("Cancel"), '', function() { ui.hideModal(); }),
										button(_("Save"), 'cbi-button-apply', function() {
											if (edit.value === listDraft.originals[name]) delete listDraft.lists[name];
											else listDraft.lists[name] = edit.value;
											ui.hideModal(); updateDraft();
										})
									])
								]);
							} catch (error) { notify(error.message || _("File unavailable"), true); }
						}, busy)
					])
				]);
			})));
			output.push(note, E('div', {class:'cbi-page-actions'}, [apply, cancel]));
			return output;
		}

		function updatesPanel() {
			const available = data.available || {}, installed = data.installed || {};
			const sources = {flow:'https://github.com/Flowseal/zapret-discord-youtube', core:'https://github.com/bol-van/zapret2'};
			function isNewer(latest, current) {
				const parts = tag => tag.replace(/^v/, '').split('.').map(Number);
				if (!/^v?\d+\.\d+\.\d+$/.test(latest || '') || !/^v?\d+\.\d+\.\d+$/.test(current || '')) return false;
				const from = parts(current), to = parts(latest);
				const difference = to.findIndex((value, i) => value !== from[i]);
				return difference >= 0 && to[difference] > from[difference];
			}
			function release(kind, heading, key) {
				const candidate = (data.prepared || {})[kind] || {};
				const latest = available[key], newer = isNewer(latest, installed[key]);
				const content = [
					node('p', {}, _("Installed:") + " " + (installed[key] || '—') + " " + _("· Available:") + " " + (latest || '—')),
					node('p', {}, _("Last checked:") + " " + time(available.at, data.router_zone))
				];
				if (latest) content.push(node('a', {href:sources[kind] + '/releases/tag/' + encodeURIComponent(latest),
					target:'_blank', rel:'noopener noreferrer'}, _("Release notes")));
				if (candidate.state === 'ok' && candidate.reference) {
					content.push(node('p', {}, _("Static checks passed. Downloaded code has not been run.")));
					if (candidate.comparison) content.push(node('p', {}, _("Added:") + " " + (candidate.comparison.added.join(', ') || '—') +
						" " + _("· Changed:") + " " + (candidate.comparison.changed.join(', ') || '—') +
						" " + _("· Removed:") + " " + (candidate.comparison.removed.join(', ') || '—')));
					content.push(E('div', {class:'cbi-page-actions'}, [
						button(_("Install update"), 'cbi-button-apply', () =>
							confirm(_("Install the prepared release?"), _("The candidate will be checked in procd-ujail before activation. The current generation will be retained for rollback."),
								() => run('apply-' + kind, {sha256:candidate.reference}), _("Install update")), busy),
						operation(_("Cancel update"), 'cancel-' + kind)
					]));
				} else if (newer) {
					content.push(node('p', {}, candidate.state === 'error' ?
						_("Preparation failed.") + " " + summary(candidate.summary) : _("An update is available.")));
					content.push(operation(_("Download and check"), 'prepare-' + kind, {tag:latest}));
				} else {
					content.push(node('p', {}, latest ? _("The installed version is up to date.") : _("Check for available updates.")));
				}
				return group(heading, content);
			}
			return [group(_("Release checks"), [operation(_("Check for updates"), 'check-release')]),
				release('flow', _("Flowseal catalog, Lua and fake files"), 'flowseal'),
				release('core', _("Zapret2 engine"), 'core')];
		}
		function diagnosticsPanel() {
			const p = data.process || {}, r = data.resources || {};
			const project = data.project || {};
			const s = data.settings || {}, mode = s.capture_policy || 'compatibility';
			const limits = mode === 'performance' ? packetDefaults : s.capture_windows;
			const windows = mode === 'compatibility' ? _("Long-running outgoing capture") :
				'TCP ' + limits?.tcp_out + '/' + limits?.tcp_in + ' · UDP ' + limits?.udp_out + '/' + limits?.udp_in;
			const output = [group(_("Status"), [
				node('p', {}, _("Manager") + " " + (project.version || '—') + ' · Zapret2 ' + (data.installed?.core || '—') +
					' · Flowseal ' + (data.installed?.flowseal || '—')),
				node('p', {}, 'nfqws2: ' + (stateNames[p.state] || '—') + ' · PID: ' + (p.pid || '—') + ' · RSS: ' + mib(p.rss)),
				node('p', {}, _("Strategy:") + " " + ((data.strategies || []).find(item => item.id === s.preset)?.name || s.preset || '—')),
				node('p', {}, _("Capture:") + " " + modeNames.capture[mode] + ' · ' + windows),
				node('p', {}, _("Configured flow offload:") + " " + (modeNames.offload[s.offload] || '—')),
				node('p', {}, _("Conntrack entries with OFFLOAD:") + " " + (diagnosis?.offloaded ?? '—')),
				node('p', {}, _("Available RAM:") + " " + mib(r.memory) + " " + _("· Free overlay:") + " " + mib(r.overlay)),
				node('p', {}, _("Installation size:") + " " + mib(diagnosis?.size) + " " + _("· Generations:") + " " + (diagnosis?.generations ?? '—') +
					" " + _("· Temporary directories:") + " " + (diagnosis?.temporary ?? '—')),
				node('p', {}, 'Manifest: ' + (data.manifest || '—') + ' · Pending: ' + (data.pending ? _("present") : _("absent"))),
				operation(_("Check and recover state"), 'recover')
			]), group(_("Last operation"), [
				node('p', {}, lastJob ? ((stateNames[lastJob.state] || lastJob.state) + ' · ' + time(lastJob.at)) : '—'),
				node('pre', {}, lastJob && (lastJob.log || lastJob.summary) || '—')
			]), group(_("About"), [
				node('p', {}, (project.name || 'Flowseal-OpenWrt') + ' ' + (project.version || '—') +
					" " + _("· Independent manager for Zapret2 and Flowseal strategies on OpenWrt.")),
				node('p', {}, 'Zapret2 ' + (data.installed?.core || '—') + ' · Flowseal ' + (data.installed?.flowseal || '—')),
				E('p', {}, [
					node('a', {href:project.repository || 'https://github.com/Valturere/Flowseal-OpenWrt'}, _("Manager repository")),
					' · ', node('a', {href:'https://github.com/bol-van/zapret2'}, 'Zapret2'),
					' · ', node('a', {href:'https://github.com/Flowseal/zapret-discord-youtube'}, 'Flowseal'),
					' · ', node('a', {href:'https://github.com/openwrt/openwrt'}, 'OpenWrt')
				]),
				node('p', {}, _("The installer includes the Zapret2, Flowseal and LuaJIT licenses."))
			])];
			if (diagnosis?.rx_gro?.length) output.splice(1, 0, group(_("Network driver compatibility"), [
				node('p', {}, _("Disabling rx-gro-list may help with certain MediaTek kernel panics. Other causes of instability may persist.")),
				...diagnosis.rx_gro.map(item => {
					const current = select(modeNames.gro, item.mode, 'flowseal-gro-' + item.name);
					const writable = ['on','off'].includes(item.actual);
					const actual = {on:_("Enabled"), off:_("Disabled"), 'on [fixed]':_("Enabled [fixed]"),
						'off [fixed]':_("Disabled [fixed]"), unavailable:_("Unavailable")}[item.actual];
					if (!writable) return node('p', {}, item.name + ' · ' + actual);
					current.disabled = busy;
					const row = field(item.name, current, _("Current state:") + " " + actual);
					const save = button(_("Apply changes"), 'cbi-button-apply', () => {
						const apply = () => run('rx-gro', {name:item.name, mode:current.value});
						if (current.value === 'on' && data.hardware)
							confirm(_("Enable rx-gro-list?"), _("Enabling this feature is associated with kernel panics on some MediaTek devices. Save your work before changing it."), apply, _("Enable"));
						else apply();
					}, true);
					current.addEventListener('input', () => { save.disabled = busy || current.value === item.mode; });
					row.querySelector('.cbi-value-field').append(save);
					return row;
				})
			]));
			const crash = diagnosis?.crash;
			if (diagnosis) output.splice(1, 0, group(_("Kernel crash dump"), crash ? [
				node('p', {}, _("Saved:") + " " + time(crash.at, data.router_zone) + ' · ' + crash.bytes + " " + _("bytes")),
				button(_("View and download"), '', async () => {
					try {
						const response = await getCrash();
						if (response.error) throw new Error(summary(response.error));
						const bytes = Uint8Array.from(atob(response.data.replace(/\s/g, '')), c => c.charCodeAt(0));
						const text = E('textarea', {readonly:'readonly', class:'flowseal-editor', 'aria-label':_("Kernel crash dump")});
						text.value = new TextDecoder().decode(bytes);
						ui.showModal(_("Kernel crash dump"), [text, E('div', {class:'flowseal-actions'}, [
							button(_("Download dump"), 'cbi-button-apply', () => {
								const url = URL.createObjectURL(new Blob([bytes], {type:'application/octet-stream'}));
								E('a', {href:url, download:'flowseal-last-crash.txt'}).click();
								setTimeout(() => URL.revokeObjectURL(url), 1000);
							}),
							button(_("Close"), '', () => ui.hideModal())
						])]);
					} catch (error) { notify(error.message, true); }
				})
			] : [node('p', {}, _("There is no saved crash dump."))]));
			return output;
		}

		function redraw() {
			tabs.replaceChildren();
			tabNames.forEach(function(name, index) {
				const b = node('a', { href: '#flowseal-panel', id:'flowseal-tab-' + index }, name);
				b.addEventListener('click', function(event) { event.preventDefault(); selected = index; redraw(); panel.focus(); });
				b.addEventListener('keydown', function(event) {
					const count = tabNames.length;
					if (event.key === 'ArrowRight') selected = (index + 1) % count;
					else if (event.key === 'ArrowLeft') selected = (index + count - 1) % count;
					else if (event.key === 'Home') selected = 0;
					else if (event.key === 'End') selected = count - 1;
					else return;
					event.preventDefault();
					redraw();
					tabs.querySelector('[aria-selected="true"]').focus();
				});
				b.tabIndex = index === selected ? 0 : -1;
				b.setAttribute('role', 'tab');
				b.setAttribute('aria-selected', String(index === selected));
				b.setAttribute('aria-controls', panel.id);
				tabs.appendChild(E('li', { class: index === selected ? 'cbi-tab' : 'cbi-tab-disabled' }, [b]));
			});
			const views = [settingsPanel, listsPanel, updatesPanel, diagnosticsPanel];
			panel.setAttribute('aria-labelledby', 'flowseal-tab-' + selected);
			panel.replaceChildren.apply(panel, data.initialized ? views[selected]() : [
				node('p', {}, _("The managed Zapret2 installation is not initialized."))
			]);
			if (data.initialized && selected === 3 && !diagnosis && !diagnosing) {
				diagnosing = true;
				getDiagnostics().then(result => { diagnosis = result || {}; })
					.catch(() => { diagnosis = {}; })
					.finally(() => { diagnosing = false; if (selected === 3) redraw(); });
			}
		}
		panel.tabIndex = -1;
		page.append(style, node('h2', {}, 'Zapret2 · Flowseal'), notice, tabs, panel);
		window.addEventListener('beforeunload', leave);
		redraw();
		if (busy) setTimeout(function() { watch(++sequence); }, 0);
		else getJob().then(function(result) { if (result.job) { lastJob = result.job; if (selected === 3) redraw(); } }).catch(function() {});
		return page;
	}
});
