'use strict';
'require view';
'require form';
'require rpc';
'require uci';
'require ui';
'require poll';
'require dom';

/*
 * luci-app-nfqws-tuner: keep a list of nfqws strategies, test each one in
 * isolation against YouTube endpoints and apply the one you like.
 * Backend: ubus object "nfqws-tuner" (/usr/share/rpcd/ucode/nfqws-tuner.uc).
 */

var callStatus = rpc.declare({ object: 'nfqws-tuner', method: 'status' });
var callTest = rpc.declare({ object: 'nfqws-tuner', method: 'test', params: [ 'jobs' ] });
var callStop = rpc.declare({ object: 'nfqws-tuner', method: 'stop' });
var callClear = rpc.declare({ object: 'nfqws-tuner', method: 'clear' });
var callApply = rpc.declare({ object: 'nfqws-tuner', method: 'apply', params: [ 'id' ] });

var st = { results: {}, queue: [], running: false, current: null, service: {} };

function setState(s) {
	if (!s) return;
	st = s;
	st.queue = st.queue || [];
	st.results = st.results || {};
}

function fmtSpeed(b) {
	b = +b || 0;
	if (b >= 1048576) return (b / 1048576).toFixed(1) + ' MB/s';
	return (b / 1024).toFixed(0) + ' KB/s';
}

function label(url) {
	if (/videoplayback/.test(url)) return _('stream');
	if (/www\.youtube\.com/.test(url)) return _('site');
	if (/ytimg/.test(url)) return _('thumbs');
	if (/youtubei/.test(url)) return _('API');
	if (/googlevideo/.test(url)) return _('video node');
	return url.replace(/^https:\/\//, '').split('/')[0];
}

function badge(ok, text, title) {
	return E('span', {
		title: title || '',
		style: 'display:inline-block;padding:0 .5em;margin:1px 2px 1px 0;border-radius:3px;color:#fff;font-size:90%;background:' +
			(ok ? '#2e9d43' : '#c9302c')
	}, text);
}

function activeDot() {
	return E('span', { title: _('Active strategy'), style: 'color:#2e9d43;font-size:130%' }, '●');
}

function renderResult(sid) {
	if (st.current === sid)
		return E('em', { class: 'spinning' }, _('testing…'));
	if (st.queue.indexOf(sid) >= 0)
		return E('em', {}, _('queued'));
	var r = st.results[sid];
	if (!r) return E('span', { style: 'color:#999' }, '—');
	if (r.error) return E('span', { style: 'color:#c9302c' }, r.error);

	var tests = r.results || [];
	var nodes = [ E('strong', { style: 'margin-right:.5em' }, r.ok + '/' + r.total) ];
	tests.forEach(function(t) {
		nodes.push(badge(t.ok, label(t.url),
			t.url + '\nHTTP ' + t.code + ', TLS ' + (+t.tls).toFixed(2) + ' s, ' +
			t.size + ' B, ' + fmtSpeed(t.speed) + (t.ok ? '' : ', curl exit ' + t.exit)));
	});
	var stream = tests.filter(function(t) { return /videoplayback/.test(t.url); })[0];
	var shown = stream || tests[0];
	if (shown && shown.ok)
		nodes.push(E('span', {
			style: 'margin-left:.5em;color:#666',
			title: stream ? _('video stream download speed (2 MB)') : _('www.youtube.com download speed')
		}, fmtSpeed(shown.speed)));
	if (r.ts)
		nodes.push(E('div', { style: 'color:#999;font-size:85%' }, new Date(r.ts * 1000).toLocaleTimeString()));
	return E('div', {}, nodes);
}

function activeId() {
	return uci.get('nfqws', 'main', 'active');
}

function strategyIds() {
	return uci.sections('nfqws', 'strategy').map(function(s) { return s['.name']; });
}

function startTests(ids) {
	var jobs = ids.map(function(sid) {
		return { id: sid, args: uci.get('nfqws', sid, 'args') || '' };
	});
	return callTest(jobs).then(function(res) {
		if (res && res.error) ui.addNotification(null, E('p', res.error), 'warning');
		return refresh();
	});
}

function refresh() {
	return callStatus().then(function(s) {
		setState(s);
		strategyIds().concat([ '_baseline' ]).forEach(function(sid) {
			var el = document.getElementById('nfqt-res-' + sid);
			if (el) dom.content(el, renderResult(sid));
		});
		var box = document.getElementById('nfqt-status');
		if (box) dom.content(box, renderStatus());
	});
}

function renderStatus() {
	var svc = st.service || {};
	var act = activeId();
	var actName = act ? (uci.get('nfqws', act, 'name') || act) : _('built-in default');
	var gv = null;
	Object.keys(st.results).some(function(k) { gv = st.results[k].gv; return !!gv; });

	var rows = [
		[ _('nfqws service'), svc.running ? badge(true, _('running')) : badge(false, _('not running')) ],
		[ _('Active strategy'), E('strong', {}, actName) ],
		[ _('Command line'), E('code', { style: 'word-break:break-all;font-size:85%' }, svc.cmdline || '—') ],
		[ _('Packets queued (TCP)'), svc.tcp_packets != null ? String(svc.tcp_packets) : '—' ],
		[ _('Video node used by tests'), gv || '—' ],
		[ _('Testing'), st.running
			? E('span', {}, [ E('em', { class: 'spinning' }, _('in progress…')), ' ', _('left: %d').format(st.queue.length) ])
			: _('idle') ]
	];

	return E('table', { class: 'table' }, rows.map(function(r) {
		return E('tr', { class: 'tr' }, [
			E('td', { class: 'td left', style: 'width:25%' }, r[0]),
			E('td', { class: 'td left' }, r[1])
		]);
	}));
}

return view.extend({
	load: function() {
		return Promise.all([ uci.load('nfqws'), callStatus() ]);
	},

	render: function(data) {
		setState(data[1]);

		var m, s, o;
		m = new form.Map('nfqws', _('NFQWS strategy tuner'),
			_('Each strategy is tested in isolation: a temporary nfqws on its own queue (201) handles only the test curl traffic, live traffic is not touched.') + ' ' +
			_('Checks: <b>site</b> (www.youtube.com, ~1 MB), <b>thumbs</b> (i.ytimg.com), <b>API</b> (youtubei.googleapis.com, needed for playback URLs), <b>video node</b> (TLS to the googlevideo.com node assigned to your ISP) and <b>stream</b>, a real 2 MB video download that catches DPI which lets the connection through but throttles the data.') + ' ' +
			_('Press “Apply” to make a strategy live: nfqws restarts with it.'));

		/* ---------- status & bulk actions ---------- */
		s = m.section(form.NamedSection, 'main', 'main', _('Status'));
		s.anonymous = true;

		o = s.option(form.DummyValue, '_status');
		o.renderWidget = function() {
			return E('div', {}, [
				E('div', { id: 'nfqt-status' }, renderStatus()),
				E('div', { style: 'margin-top:.5em' }, [
					E('button', {
						class: 'cbi-button cbi-button-action',
						click: ui.createHandlerFn(this, function() { return startTests(strategyIds()); })
					}, _('Test all')), ' ',
					E('button', {
						class: 'cbi-button cbi-button-reset',
						click: ui.createHandlerFn(this, function() { return callStop().then(refresh); })
					}, _('Stop')), ' ',
					E('button', {
						class: 'cbi-button',
						click: ui.createHandlerFn(this, function() { return callClear().then(refresh); })
					}, _('Clear results')), ' ',
					E('button', {
						class: 'cbi-button',
						title: _('Run the checks without any bypass to see what is blocked'),
						click: ui.createHandlerFn(this, function() {
							return callTest([ { id: '_baseline', args: '' } ]).then(refresh);
						})
					}, _('Test without bypass')),
					E('span', { id: 'nfqt-res-_baseline', style: 'margin-left:1em' }, '')
				])
			]);
		};

		o = s.option(form.Flag, 'enabled', _('Enabled'),
			_('When disabled, nfqws is not started and marked packets pass unmodified.'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'udp_args', _('QUIC (UDP) parameters'),
			_('Appended after <code>--new</code>. Empty: UDP is not handled. Not covered by the tests.'));
		o.placeholder = '--filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6';

		o = s.option(form.Value, 'mark', _('Packet mark'),
			_('Packets with this fwmark are queued to nfqws (e.g. the routing-mark of a mihomo/sing-box outbound).'));
		o.placeholder = '0x4d2';
		o.datatype = 'or(hexstring,uinteger,string)';

		o = s.option(form.Value, 'qnum', _('NFQUEUE number'));
		o.placeholder = '200';
		o.datatype = 'range(0,65535)';

		/* ---------- import ---------- */
		s = m.section(form.NamedSection, 'main', 'main', _('Import list'));
		s.anonymous = true;
		o = s.option(form.DummyValue, '_import');
		o.renderWidget = function() {
			var ta = E('textarea', {
				class: 'cbi-input-textarea', rows: 5, style: 'width:100%;font-family:monospace',
				placeholder: _('One strategy per line: “name|parameters” or just nfqws parameters.') + '\n' +
					'seqovl 681|--filter-tcp=443 --dpi-desync=multisplit --dpi-desync-split-pos=1 --dpi-desync-split-seqovl=681'
			});
			return E('div', {}, [
				ta,
				E('button', {
					class: 'cbi-button cbi-button-add', style: 'margin-top:.3em',
					click: ui.createHandlerFn(this, function() {
						var n = 0;
						ta.value.split(/\n/).forEach(function(line) {
							line = line.trim();
							if (!line || line[0] === '#') return;
							var name, args, i = line.indexOf('|');
							if (i >= 0) { name = line.slice(0, i).trim(); args = line.slice(i + 1).trim(); }
							else { args = line; name = line.replace(/--dpi-desync-/g, '').replace(/--filter-tcp=443\s*/, '').slice(0, 60); }
							if (!args) return;
							var sid = uci.add('nfqws', 'strategy');
							uci.set('nfqws', sid, 'name', name);
							uci.set('nfqws', sid, 'args', args);
							n++;
						});
						ta.value = '';
						ui.addNotification(null, E('p', _('Strategies added: %d. Do not forget “Save & Apply” at the bottom of the page.').format(n)), 'info');
						var old = m.root;
						return m.render().then(function(node) {
							if (old && old.parentNode) old.parentNode.replaceChild(node, old);
							return refresh();
						});
					})
				}, _('Add to list'))
			]);
		};

		/* ---------- strategies ---------- */
		s = m.section(form.GridSection, 'strategy', _('Strategies'));
		s.anonymous = true;
		s.addremove = true;
		s.sortable = true;
		s.nodescriptions = true;
		s.modaltitle = _('Strategy');

		o = s.option(form.DummyValue, '_active', ' ');
		o.width = '2em';
		o.modalonly = false;
		o.textvalue = function(sid) { return sid === activeId() ? activeDot() : ''; };

		o = s.option(form.Value, 'name', _('Name'));
		o.rmempty = false;

		o = s.option(form.TextValue, 'args', _('nfqws parameters'),
			_('Without --qnum and --uid. Fake payloads: /usr/share/nfqws-tuner/fake/'));
		o.rows = 4;
		o.monospace = true;
		o.rmempty = false;
		o.textvalue = function(sid) {
			return E('code', { style: 'font-size:80%;word-break:break-all' }, uci.get('nfqws', sid, 'args') || '');
		};

		o = s.option(form.DummyValue, '_result', _('Result'));
		o.modalonly = false;
		o.textvalue = function(sid) {
			return E('div', { id: 'nfqt-res-' + sid }, renderResult(sid));
		};

		s.renderRowActions = function(sid) {
			var td = form.GridSection.prototype.renderRowActions.call(this, sid, _('Edit'));
			var box = td.lastChild;

			box.insertBefore(E('button', {
				class: 'cbi-button cbi-button-apply',
				title: _('Make this the live strategy and restart nfqws'),
				click: ui.createHandlerFn(this, function() {
					return uci.changes().then(function(ch) {
						if (ch && ch.nfqws && ch.nfqws.length) {
							ui.addNotification(null, E('p', _('There are unsaved changes. Press “Save & Apply” first.')), 'warning');
							return;
						}
						return callApply(sid).then(function(res) {
							if (res && res.error) {
								ui.addNotification(null, E('p', res.error), 'danger');
								return;
							}
							uci.unload('nfqws');
							return uci.load('nfqws').then(function() {
								document.querySelectorAll('[data-name="_active"]').forEach(function(cell) {
									var row = cell.closest('[data-sid]');
									dom.content(cell, (row && row.getAttribute('data-sid') === sid) ? activeDot() : '');
								});
								ui.addNotification(null, E('p', _('Strategy applied, nfqws restarted.')), 'info');
								return refresh();
							});
						});
					});
				})
			}, _('Apply')), box.firstChild);

			box.insertBefore(E('button', {
				class: 'cbi-button cbi-button-action',
				click: ui.createHandlerFn(this, function() { return startTests([ sid ]); })
			}, _('Test')), box.firstChild);

			return td;
		};

		return m.render().then(function(node) {
			poll.add(refresh, 2);
			return node;
		});
	}
});
