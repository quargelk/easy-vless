'use strict';
'require baseclass';
'require form';
'require ui';
'require uci';
'require dom';
'require easy_vless.common as ev';

/*
 * Easy VLESS - the "Automatic server selection" section of Node List: state and
 * buttons, the settings of the four modes (failover_logic.lua), the list of
 * servers of the "Custom selection" source and the event log. Switching on and
 * off and moving targets to Automatic are done by failover.lua (rpcd
 * "failover"); the settings are saved with the page.
 */

const CONFIG = ev.CONFIG;

let state = null;       /* last "failover_status" answer */
let view = null;        /* the page: .map and .reloadNodes() */
let search = '';

const E = ev.E;

function targetName(t) {
	if (t.key == 'default')
		return _('Default');
	if (t.key == 'node')
		return _('Main node');
	return t.name || t.key;
}

/* Save what is in the form, do the action on the router, show the result. */
function run(title, action) {
	return ev.exclusive(title, function() {
		return ev.saveAndCommit(view.map).then(action).then(function(res) {
			if (res && !res.ok)
				ev.notify(errorText(res.error), 'warning');
			return view.reloadNodes();
		}).then(refresh);
	});
}

function errorText(error) {
	if (error == 'not_running')
		return _('Automatic selection is not running: start Easy VLESS and check that something is routed to Automatic.');
	return _('The action failed (%s).').format(error || '?');
}

/* The targets that can be moved to Automatic, with check boxes. A server is
 * checked, a URL Test group is not: it stays unless the user says so. */
function targetList(targets) {
	const boxes = [], rows = [], fixed = [];
	targets.forEach(function(t) {
		if (t.kind != 'server' && t.kind != 'group') {
			if (t.kind == 'direct' || t.kind == 'block' || t.kind == 'default')
				fixed.push('%s → %s'.format(targetName(t), ev.label(t.value)));
			return;
		}
		const box = E('input', { 'type': 'checkbox', 'data-key': t.key });
		box.checked = (t.kind == 'server');
		boxes.push(box);
		rows.push(E('label', { 'class': 'ev-auto-target' }, [ box, E('span', {}, [
			E('strong', {}, targetName(t)), ' → ', ev.label(t.value),
			t.kind == 'group' ? E('em', {}, ' — ' + _('a URL Test group chooses its server itself')) : ''
		]) ]));
	});
	const node = E('div', {}, [
		rows.length ? E('div', {}, rows) : E('p', {}, E('em', {}, _('No rule names a server of its own.'))),
		fixed.length ? E('p', { 'class': 'cbi-value-description' }, _('Not changed: %s.').format(fixed.join('; '))) : ''
	]);
	return {
		node: node,
		count: rows.length,
		keys: function() {
			return boxes.filter(function(b) { return b.checked; }).map(function(b) { return b.getAttribute('data-key'); }).join(',') || 'none';
		}
	};
}

function modalButtons(buttons) {
	return E('div', { 'class': 'right ev-auto-modal-buttons' }, [
		E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Cancel'))
	].concat(buttons.map(function(b) {
		return E('button', { 'class': 'btn cbi-button ' + b[1], 'id': b[2], 'click': function() {
			ui.hideModal();
			return b[3]();
		} }, b[0]);
	})));
}

/* "Enable…" and "Use Automatic for more rules…": what is affected is shown
 * before anything is changed. */
function chooseTargets(action, title, label) {
	return ev.exclusive(title, function() {
		return ev.saveAndCommit(view.map).then(function() {
			return ev.callFailoverStatus();
		}).then(function(res) {
			if (!res.ok) {
				ev.notify(errorText(res.error), 'warning');
				return;
			}
			const list = targetList(L.toArray(res.targets));
			ui.showModal(title, [
				E('p', {}, _('The checked entries will use Automatic: they all use the same server, and change it together. Domains, addresses, protocols and the order of the rules stay as they are; the previous targets are remembered.')),
				list.node,
				res.candidates ? '' : E('div', { 'class': 'alert-message warning' }, E('p', {}, _('There is no server to choose from yet. Mark servers with ♥ or choose another server source.'))),
				modalButtons([ [ label, 'cbi-button-apply', 'ev-auto-confirm', function() {
					return run(title, function() { return ev.callFailover(action, list.keys()); });
				} ] ])
			]);
		});
	});
}

function disableDialog() {
	const previous = L.toArray(state && state.previous);
	const restore = previous.map(function(entry) {
		const p = entry.split('=');
		const t = L.toArray(state.targets).filter(function(x) { return x.key == p[0]; })[0];
		return t ? '%s → %s'.format(targetName(t), ev.label(p[1])) : null;
	}).filter(function(x) { return x; });
	const off = function(how) {
		return function() {
			return run(_('Disable', 'automatic selection'), function() { return ev.callFailover('disable', how); });
		};
	};
	const buttons = [ [ _('Keep the current server'), restore.length ? '' : 'cbi-button-apply', 'ev-auto-keep', off('keep') ] ];
	if (restore.length)
		buttons.push([ _('Restore previous targets'), 'cbi-button-apply', 'ev-auto-restore', off('restore') ]);
	ui.showModal(_('Disable automatic selection'), [
		E('p', {}, _('Nothing will point to Automatic afterwards.')),
		restore.length ? E('p', {}, _('Previous targets: %s.').format(restore.join('; '))) : '',
		modalButtons(buttons)
	]);
}

function button(label, cls, id, handler, disabled) {
	return E('button', { 'class': 'btn cbi-button ' + cls, 'id': id, 'disabled': disabled ? '' : null,
		'click': ui.createHandlerFn(this, function() { return handler(); }) }, label);
}

function renderState() {
	const res = state;
	const rows = ev.failoverRows(res);
	const table = E('table', { 'class': 'table ev-kv' }, rows.map(function(r) {
		return E('tr', { 'class': 'tr' }, [ E('td', { 'class': 'td' }, r[0]), E('td', { 'class': 'td' }, r[1]) ]);
	}));
	if (!res || !res.ok)
		return E('div', {}, table);

	const buttons = [], warnings = [];
	const pinned = L.toArray(res.targets).filter(function(t) { return t.kind == 'server'; });
	const busy = !(res.service_running && res.running);
	if (!res.enabled) {
		buttons.push(button(_('Enable automatic selection…'), 'cbi-button-apply', 'ev-auto-enable', function() {
			return chooseTargets('enable', _('Enable automatic selection'), _('Enable'));
		}));
	}
	else {
		buttons.push(button(_('Choose best now'), 'cbi-button-action', 'ev-auto-best', function() {
			return ev.callFailover('best').then(report);
		}, busy || res.paused));
		buttons.push(button(_('Change server now'), 'cbi-button-action', 'ev-auto-next', function() {
			return ev.callFailover('next').then(report);
		}, busy || res.paused));
		if (res.paused || (res.status && res.status.state == 'manual'))
			buttons.push(button(_('Resume'), 'cbi-button-apply', 'ev-auto-resume', function() {
				return ev.callFailover('resume').then(report);
			}));
		else
			buttons.push(button(_('Pause'), '', 'ev-auto-pause', function() {
				return ev.callFailover('pause').then(report);
			}));
		if (pinned.length)
			buttons.push(button(_('Use Automatic for more rules…'), '', 'ev-auto-more', function() {
				return chooseTargets('targets', _('Use Automatic for more rules'), _('Apply'));
			}));
		buttons.push(button(_('Disable…'), 'cbi-button-remove', 'ev-auto-disable', disableDialog));

		if (pinned.length)
			warnings.push(_('These entries have a server of their own and are not switched: %s.').format(pinned.map(function(t) {
				return '%s → %s'.format(targetName(t), ev.label(t.value));
			}).join('; ')));
		if (!res.candidates)
			warnings.push(_('There is no server to choose from. Mark servers with ♥ or choose another server source.'));
	}

	return E('div', {}, [
		table,
		warnings.length ? E('div', { 'class': 'alert-message warning' }, warnings.map(function(w) { return E('p', {}, w); })) : '',
		E('div', { 'class': 'ev-auto-buttons' }, buttons)
	]);
}

function report(res) {
	if (res && !res.ok)
		ev.notify(errorText(res.error), 'warning');
	return new Promise(function(done) { window.setTimeout(done, 1500); }).then(refresh);
}

function renderLog() {
	const events = L.toArray(state && state.events).slice(-20).reverse();
	if (!events.length)
		return E('em', {}, _('No events since the router started.'));
	const name = function(id, stored) { return id ? (uci.get(CONFIG, id, 'remarks') || stored || id) : (stored || '-'); };
	const titles = [ _('Time'), _('Reason'), _('Result'), _('From', 'previous server'), _('To', 'new server'), _('Latency') ];
	return E('table', { 'class': 'table ev-log' }, [
		E('tr', { 'class': 'tr table-titles' }, titles.map(function(t) { return E('th', { 'class': 'th' }, t); }))
	].concat(events.map(function(e) {
		return E('tr', { 'class': 'tr' }, [
			ev.agoText(e.time), ev.failoverReason(e.reason), ev.failoverResult(e.result) + (e.error ? ': ' + e.error : ''),
			name(e.from, e.from_name), name(e.to, e.to_name), e.delay ? _('%d ms').format(e.delay) : '-'
		].map(function(v, i) { return E('td', { 'class': 'td', 'data-title': titles[i] }, v); }));
	})));
}

/* The check boxes of "Custom selection": stored at once, like ♥. */
function renderCustom() {
	const servers = ev.servers();
	const count = E('span', { 'class': 'ev-auto-count' });
	const showCount = function() {
		dom.content(count, _('%d of %d selected').format(ev.servers().filter(function(s) {
			return uci.get(CONFIG, s['.name'], 'auto_candidate') == '1';
		}).length, servers.length));
	};
	const rows = servers.map(function(s) {
		const sid = s['.name'];
		const box = E('input', { 'type': 'checkbox', 'data-sid': sid });
		box.checked = uci.get(CONFIG, sid, 'auto_candidate') == '1';
		box.addEventListener('change', function() {
			ev.setCandidate(sid, box.checked).then(function(ok) {
				if (!ok)
					box.checked = !box.checked;
				showCount();
			});
		});
		const text = [ ev.label(sid), s.address ? '%s:%s'.format(s.address, s.port) : '', s.group || '' ].filter(function(x) { return x; });
		return E('label', { 'class': 'ev-auto-target', 'data-text': text.join(' ').toLowerCase() }, [ box, E('span', {}, [
			E('strong', {}, text[0]), E('small', {}, ' ' + text.slice(1).join(' · '))
		]) ]);
	});
	const list = E('div', { 'class': 'ev-auto-list' }, rows);
	const filter = function() {
		rows.forEach(function(r) { r.style.display = r.getAttribute('data-text').indexOf(search) >= 0 ? '' : 'none'; });
	};
	const input = E('input', { 'type': 'search', 'class': 'cbi-input-text', 'placeholder': _('Search servers…'), 'value': search,
		'input': function() { search = input.value.trim().toLowerCase(); filter(); } });
	filter();
	showCount();
	return E('div', {}, [ E('div', { 'class': 'ev-auto-tools' }, [ input, count ]),
		servers.length ? list : E('em', {}, _('No servers yet.')) ]);
}

function refresh() {
	return ev.callFailoverStatus().then(function(res) {
		state = res;
		const st = document.getElementById('ev-failover-status');
		if (st)
			dom.content(st, renderState());
		const log = document.getElementById('ev-failover-log');
		if (log)
			dom.content(log, renderLog());
	});
}

const DAYS = function() {
	return [ _('Monday'), _('Tuesday'), _('Wednesday'), _('Thursday'), _('Friday'), _('Saturday'), _('Sunday') ];
};

return baseclass.extend({
	refresh: refresh,

	styles: [
		'.ev-auto-buttons, .ev-auto-tools, .ev-auto-modal-buttons { display: flex; flex-wrap: wrap; gap: .4em; align-items: center; margin: .4em 0; }',
		'.ev-auto-modal-buttons { justify-content: flex-end; }',
		'.ev-auto-list { max-height: 18em; overflow: auto; border: 1px solid rgba(128,128,128,.35); border-radius: .3em; padding: .3em .6em; }',
		'label.ev-auto-target { display: flex; gap: .5em; align-items: baseline; margin: .2em 0; white-space: normal; }',
		'label.ev-auto-target span { min-width: 0; overflow-wrap: anywhere; }',
		'label.ev-auto-target small { opacity: .7; }'
	],

	/* Add the section to the Node List form. */
	section: function(m, page, status) {
		view = page;
		state = status;
		let o;
		const s = m.section(form.NamedSection, 'failover', 'failover', _('Automatic server selection'),
			_('One server for everything that is routed to “Automatic”, chosen from your list of servers. It is tested with the address of “Server test”. Direct is never used instead of a server. Save or Save & Apply to change the settings.'));
		s.tab('general', _('Selection'));
		s.tab('schedule', _('Schedule'));
		s.tab('advanced', _('Advanced'));
		s.tab('log', _('Event log'));

		const option = function(tab, type, name, title, descr) {
			const n = s.taboption(tab, type, name, title, descr);
			/* a hidden setting keeps its value */
			n.retain = true;
			n.rmempty = false;
			return n;
		};
		const number = function(tab, name, title, descr, min, max, def) {
			const n = option(tab, form.Value, name, title, descr);
			n.datatype = 'and(uinteger,range(%d,%d))'.format(min, max);
			n.default = def;
			n.placeholder = def;
			return n;
		};
		const flag = function(tab, name, title, descr, def) {
			const n = option(tab, form.Flag, name, title, descr);
			n.default = def;
			return n;
		};
		const depends = function(n, list) {
			list.forEach(function(d) { n.depends(d); });
			return n;
		};

		o = s.taboption('general', form.DummyValue, '_status', _('State'));
		o.renderWidget = function() {
			return E('div', { 'id': 'ev-failover-status' }, renderState());
		};

		o = option('general', form.ListValue, 'mode', _('Selection mode'),
			_('Failover: another server only when the current one stops working or gets too slow. Best latency: compare all servers regularly and take the fastest. Scheduled: change at set times. Hybrid: combine them.'));
		o.value('failover', ev.modeName('failover'));
		o.value('latency', ev.modeName('latency'));
		o.value('scheduled', ev.modeName('scheduled'));
		o.value('hybrid', ev.modeName('hybrid'));
		o.default = 'failover';

		o = option('general', form.ListValue, 'source', _('Server source'), _('The servers that may be chosen.'));
		o.value('favorites', _('Favorites only (♥)'));
		o.value('all', _('All servers'));
		o.value('custom', _('Custom selection'));
		o.value('subscription', _('One subscription'));
		o.default = 'favorites';

		o = option('general', form.ListValue, 'subscription', _('Subscription'));
		uci.sections(CONFIG, 'subscribe_list').forEach(function(sub) { o.value(sub['.name'], sub.remark || sub['.name']); });
		o.depends('source', 'subscription');

		o = s.taboption('general', form.DummyValue, '_custom', _('Servers'));
		o.depends('source', 'custom');
		o.renderWidget = function() { return renderCustom(); };

		flag('general', 'hybrid_monitor', _('Watch the connection'), _('Test the current server and replace it when it fails or is too slow.'), '1').depends('mode', 'hybrid');
		flag('general', 'hybrid_optimize', _('Keep the latency low'), _('Compare all servers regularly and take a faster one.'), '0').depends('mode', 'hybrid');
		flag('general', 'schedule_enabled', _('Change on a schedule'), _('Set the times on the Schedule tab.'), '0').depends('mode', 'hybrid');

		const watched = [ { mode: 'failover' }, { mode: 'hybrid', hybrid_monitor: '1' } ];
		depends(number('general', 'threshold', _('Latency threshold (ms)'), _('A server above this latency counts as failed; 100-10000 ms.'), 100, 10000, '800'), watched);
		depends(number('general', 'interval', _('Check interval (seconds)'), _('How often the current server is tested; 15-3600 seconds.'), 15, 3600, '60'),
			watched.concat([ { mode: 'latency' } ]));
		const optimized = [ { mode: 'latency' }, { mode: 'hybrid', hybrid_optimize: '1' } ];
		depends(number('general', 'scan_interval', _('Comparison interval (seconds)'), _('How often all servers are tested; 60-86400 seconds.'), 60, 86400, '300'), optimized);
		depends(number('general', 'tolerance', _('Tolerance (ms)'), _('Switch only to a server that is faster by more than this; 0: any faster server.'), 0, 5000, '50'), optimized);

		const scheduled = [ { mode: 'scheduled' }, { mode: 'hybrid', schedule_enabled: '1' } ];
		const when = function(types) {
			const out = [];
			scheduled.forEach(function(d) {
				types.forEach(function(t) { out.push(Object.assign({ schedule_type: t }, d)); });
			});
			return out;
		};
		o = s.taboption('schedule', form.DummyValue, '_schedule_info', ' ');
		o.depends({ mode: 'failover' });
		o.depends({ mode: 'latency' });
		o.depends({ mode: 'hybrid', schedule_enabled: '0' });
		o.renderWidget = function() {
			return E('em', {}, _('No schedule: choose the Scheduled mode, or Hybrid with “Change on a schedule”.'));
		};

		o = depends(option('schedule', form.ListValue, 'schedule_type', _('Repeat')), scheduled);
		o.value('daily', _('Every day'));
		o.value('weekdays', _('On chosen weekdays'));
		o.value('minutes', _('Every N minutes'));
		o.value('hours', _('Every N hours'));
		o.default = 'daily';

		depends(number('schedule', 'schedule_every', _('N'), _('1-1440.'), 1, 1440, '6'), when([ 'minutes', 'hours' ]));

		o = depends(option('schedule', form.MultiValue, 'schedule_days', _('Weekdays'), _('None chosen: every day.')), when([ 'weekdays' ]));
		DAYS().forEach(function(day, i) { o.value(String(i + 1), day); });
		o.rmempty = true;

		o = depends(option('schedule', form.DynamicList, 'schedule_time', _('Time'), _('Hours and minutes of the router clock, for example 02:00. Several times a day are possible.')),
			when([ 'daily', 'weekdays' ]));
		o.placeholder = '02:00';
		o.default = [ '02:00' ];
		o.validate = function(section_id, value) {
			return (!value || /^([01]?[0-9]|2[0-3]):[0-5][0-9]$/.test(value)) ? true : _('Enter a time as HH:MM.');
		};

		o = depends(option('schedule', form.ListValue, 'schedule_action', _('Action')), scheduled);
		o.value('fastest', _('Fastest available'));
		o.value('random', _('Random other server'));
		o.value('next', _('Next in the list'));
		o.default = 'fastest';

		depends(flag('schedule', 'schedule_force', _('Always change the server'),
			_('The current server is not chosen again when another one is available.'), '0'), scheduled);

		number('advanced', 'failures', _('Failure threshold'), _('Failed checks in a row before the delay starts; after a failed one the next follows in 10 seconds; 1-10.'), 1, 10, '2');
		number('advanced', 'reconnect_delay', _('Reconnect delay (seconds)'), _('Wait and check once more before switching; 0-600 seconds.'), 0, 600, '5');
		number('advanced', 'cooldown', _('Switch cooldown (seconds)'), _('After a switch, a slow server is not replaced again for this time (one that does not answer at all is); 0-3600 seconds.'), 0, 3600, '60');

		o = s.taboption('log', form.DummyValue, '_log', _('Events'));
		o.renderWidget = function() {
			return E('div', { 'id': 'ev-failover-log' }, renderLog());
		};

		return s;
	}
});
