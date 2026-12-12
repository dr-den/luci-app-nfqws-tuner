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
 * isolation against YouTube endpoints, auto-deploy nfqws, and auto-failover
 * degraded strategies via a lightweight watchdog with hysteresis.
 * Backend: ubus object "nfqws-tuner" (/usr/share/rpcd/ucode/nfqws-tuner.uc).
 */

var callStatus = rpc.declare({ object: 'nfqws-tuner', method: 'status' });
var callTest = rpc.declare({ object: 'nfqws-tuner', method: 'test', params: [ 'jobs' ] });
var callStop = rpc.declare({ object: 'nfqws-tuner', method: 'stop' });
var callClear = rpc.declare({ object: 'nfqws-tuner', method: 'clear' });
var callApply = rpc.declare({ object: 'nfqws-tuner', method: 'apply', params: [ 'id' ] });
var callInstall = rpc.declare({ object: 'nfqws-tuner', method: 'install_nfqws', params: [ 'force' ] });
var callWatchdogRun = rpc.declare({ object: 'nfqws-tuner', method: 'watchdog_run' });

var st = { results: {}, queue: [], running: false, current: null, service: {}, install: {}, watchdog: {} };

function setState(s) {
	if (!s) return;
	st = s;
	st.queue = st.queue || [];
	st.results = st.results || {};
	st.service = st.service || {};
	st.install = st.install || {};
	st.watchdog = st.watchdog || {};
}

function fmtSpeed(b) {
	b = +b || 0;
	if (b >= 1048576) return (b / 1048576).toFixed(1) + ' MB/s';
	return (b / 1024).toFixed(0) + ' KB/s';
}

function label(url) {
	if (/^quic:\/\//.test(url)) return _('QUIC');
	if (/videoplayback/.test(url)) return _('stream');
	if (/www\.youtube\.com/.test(url)) return _('site');
	if (/ytimg/.test(url)) return _('thumbs');
	if (/ggpht/.test(url)) return _('avatars');
	if (/youtubei/.test(url)) return _('API');
	if (/googlevideo/.test(url)) return _('video node');
	return url.replace(/^https:\/\//, '').split('/')[0];
}

function badgeColor(color, text, title) {
	return E('span', {
		title: title || '',
		style: 'display:inline-block;padding:0 .5em;margin:1px 2px 1px 0;border-radius:3px;color:#fff;font-size:90%;background:' + color
	}, text);
}

function badge(ok, text, title, slow, ipBlocked) {
	var color = ipBlocked ? '#6c5ce7' : (!ok ? '#c9302c' : (slow ? '#d9822b' : '#2e9d43'));
	return badgeColor(color, text, title);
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
		var tip = t.url + '\nIP: ' + (t.ip || '—') + '\nHTTP ' + t.code + ', TLS ' + (+t.tls).toFixed(2) + ' s, ' +
			t.size + ' B, ' + fmtSpeed(t.speed) +
			(t.slow ? ' (' + _('slow') + ')' : '') +
			(t.ip_blocked ? '\n' + _('IP:443 blocked by ISP (TCP SYN timeout) — nfqws cannot bypass, route via proxy') : '') +
			(t.ok ? '' : ', exit ' + t.exit);
		var txt = label(t.url) + (t.ip_blocked ? ' (IP)' : '');
		nodes.push(badge(t.ok, txt, tip, t.slow, t.ip_blocked));
	});
	var stream = tests.filter(function(t) { return /videoplayback/.test(t.url); })[0];
	var shown = stream || tests[0];
	var meta = [];
	if (shown && shown.ok)
		meta.push(fmtSpeed(shown.speed));
	if (r.avg_tls)
		meta.push('TLS ' + r.avg_tls + ' ms');
	if (r.score != null)
		meta.push(_('score') + ' ' + r.score);
	if (meta.length)
		nodes.push(E('span', {
			style: 'margin-left:.5em;color:#666;font-size:90%'
		}, meta.join(' · ')));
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
		// Refresh active dot in case watchdog switched strategy in the background
		var curActive = st.watchdog && st.watchdog.active ? st.watchdog.active : null;
		if (curActive && curActive !== activeId()) {
			uci.unload('nfqws');
			uci.load('nfqws').then(function() {
				var act = activeId();
				document.querySelectorAll('[data-name="_active"]').forEach(function(cell) {
					var row = cell.closest('[data-sid]');
					dom.content(cell, (row && row.getAttribute('data-sid') === act) ? activeDot() : '');
				});
			});
		}
		strategyIds().concat([ '_baseline' ]).forEach(function(sid) {
			var el = document.getElementById('nfqt-res-' + sid);
			if (el) dom.content(el, renderResult(sid));
		});
		var box = document.getElementById('nfqt-status');
		if (box) dom.content(box, renderStatus());
		var ibox = document.getElementById('nfqt-install-log');
		if (ibox) dom.content(ibox, renderInstallLog());
	});
}

function renderInstallLog() {
	var inst = st.install || {};
	if (!inst.running && !inst.log) return '';
	var head = inst.running
		? E('div', { style: 'margin-top:.5em' }, [ E('em', { class: 'spinning' }, _('Installing nfqws…')) ])
		: (inst.rc === 0
			? E('div', { style: 'margin-top:.5em;color:#2e9d43;font-weight:bold' }, _('nfqws installation finished successfully.'))
			: (inst.rc != null
				? E('div', { style: 'margin-top:.5em;color:#c9302c;font-weight:bold' }, _('nfqws installation failed (exit %d).').format(inst.rc))
				: ''));
	return E('div', {}, [
		head,
		inst.log ? E('pre', {
			style: 'margin-top:.3em;padding:.5em;max-height:14em;overflow:auto;background:#1e1e1e;color:#ddd;font-size:80%;border-radius:3px'
		}, inst.log) : ''
	]);
}

function renderWatchdogCell() {
	var wd = st.watchdog || {};
	var parts = [];
	if (!wd.enabled) {
		parts.push(badgeColor('#777', _('disabled')));
	} else if (!wd.running) {
		parts.push(badge(false, _('not running')));
	} else {
		var s = wd.state || 'ok';
		var col = (s === 'ok' || s === 'switched') ? '#2e9d43'
			: (s === 'retrying' || s === 'searching' || s === 'cooldown' || s === 'paused') ? '#d9822b'
			: '#c9302c';
		parts.push(badgeColor(col, s));
	}
	if (wd.message)
		parts.push(' ', E('span', { style: 'font-size:90%' }, wd.message));
	if (wd.last_check)
		parts.push(' ', E('span', { style: 'color:#888;font-size:85%' },
			'(' + new Date(wd.last_check * 1000).toLocaleTimeString() + ')'));
	if (wd.switches > 0)
		parts.push(' ', E('span', { style: 'color:#666;font-size:85%' },
			_('switches: %d').format(wd.switches)));
	if (wd.running) {
		parts.push(' ', E('button', {
			class: 'cbi-button',
			style: 'margin-left:.5em;padding:0 .6em;font-size:85%',
			click: ui.createHandlerFn(null, function() {
				return callWatchdogRun().then(function(res) {
					if (res && res.error) ui.addNotification(null, E('p', res.error), 'warning');
					else ui.addNotification(null, E('p', _('Watchdog check triggered.')), 'info');
					return refresh();
				});
			})
		}, _('Check now')));
	}

	var hist = wd.history || [];
	if (hist.length) {
		var items = hist.slice(0, 5).map(function(h) {
			return E('div', { style: 'font-size:82%;color:#666' },
				new Date(h.ts * 1000).toLocaleString() + ': ' +
				h.from_name + ' → ' + h.to_name + ' (' + h.reason + ')');
		});
		parts.push(E('div', { style: 'margin-top:.3em' }, items));
	}
	return E('div', {}, parts);
}

function renderStatus() {
	var svc = st.service || {};
	var act = activeId();
	var actName = act ? (uci.get('nfqws', act, 'name') || act) : _('built-in default');
	var gv = null;
	Object.keys(st.results).some(function(k) { gv = st.results[k].gv; return !!gv; });

	var svcCell = [];
	if (!svc.installed) {
		svcCell.push(badge(false, _('nfqws not installed')));
		svcCell.push(' ', E('span', { style: 'color:#c9302c;font-size:90%' },
			_('Press “Install / Update nfqws” below to deploy automatically.')));
	} else {
		svcCell.push(svc.running ? badge(true, _('running')) : badge(false, _('not running')));
		if (svc.version)
			svcCell.push(' ', E('span', { style: 'color:#666;font-size:85%' }, svc.version));
	}

	var pktsText = (svc.tcp_packets != null ? 'TCP: ' + svc.tcp_packets : 'TCP: —');
	if (svc.udp_packets != null)
		pktsText += ' · UDP: ' + svc.udp_packets;

	var rows = [
		[ _('nfqws service'), E('div', {}, svcCell) ],
		[ _('Active strategy'), E('strong', {}, actName) ],
		[ _('Command line'), E('code', { style: 'word-break:break-all;font-size:85%' }, svc.cmdline || '—') ],
		[ _('Packets queued'), pktsText ],
		[ _('Video node used by tests'), gv || '—' ],
		[ _('Watchdog'), renderWatchdogCell() ],
		[ _('Testing'), st.running
			? E('span', {}, [ E('em', { class: 'spinning' }, _('in progress…')), ' ', _('left: %d').format(st.queue.length) ])
			: _('idle') ]
	];

	var nodes = [
		E('table', { class: 'table' }, rows.map(function(r) {
			return E('tr', { class: 'tr' }, [
				E('td', { class: 'td left', style: 'width:25%' }, r[0]),
				E('td', { class: 'td left' }, r[1])
			]);
		}))
	];

	if (svc.quic_mode === 'bypass' && svc.openclash_quic_blocked) {
		nodes.push(E('div', {
			class: 'alert-message warning',
			style: 'margin-top:.5em;padding:.5em .8em'
		}, _('Warning: OpenClash “Disable QUIC” is enabled, so UDP 443 is rejected before reaching nfqws. Either turn off OpenClash Disable QUIC (to use QUIC bypass) or switch QUIC mode below to “Block on router”.')));
	}

	return E('div', {}, nodes);
}

return view.extend({
	load: function() {
		return Promise.all([ uci.load('nfqws'), callStatus() ]);
	},

	render: function(data) {
		setState(data[1]);
		if (!uci.get('nfqws', 'watchdog')) {
			uci.add('nfqws', 'watchdog', 'watchdog');
		}

		var m, s, o;
		m = new form.Map('nfqws', _('NFQWS strategy tuner'),
			_('Each strategy is tested in isolation: a temporary nfqws on its own queue (201) handles only the test traffic, live traffic is not touched.') + ' ' +
			_('Checks: <b>site</b> (www.youtube.com, 2 IPs), <b>thumbs</b> (i.ytimg.com), <b>avatars</b> (yt3.ggpht.com, 2 IPs), <b>API</b> (youtubei.googleapis.com, 2 IPs), <b>video node</b>, <b>stream</b> (2 MB video) and optional <b>QUIC</b>.') + ' ' +
			_('Amber badges mark probes that passed but exceeded TLS or speed thresholds; purple (IP) badges mean TCP:443 is blocked by IP before TLS (use a proxy fallback).'));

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
					}, _('Test without bypass')), ' ',
					E('button', {
						class: 'cbi-button cbi-button-positive',
						title: _('Download and install or update nfqws binary from bol-van/zapret releases and install missing OpenWrt packages'),
						click: ui.createHandlerFn(this, function() {
							return callInstall(true).then(function(res) {
								if (res && res.error) ui.addNotification(null, E('p', res.error), 'warning');
								else ui.addNotification(null, E('p', _('nfqws installer started…')), 'info');
								return refresh();
							});
						})
					}, _('Install / Update nfqws')),
					E('span', { id: 'nfqt-res-_baseline', style: 'margin-left:1em' }, '')
				]),
				E('div', { id: 'nfqt-install-log' }, renderInstallLog())
			]);
		};

		o = s.option(form.Flag, 'enabled', _('Enabled'),
			_('When disabled, nfqws is not started and marked packets pass unmodified.'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.ListValue, 'quic_mode', _('QUIC (UDP 443) mode'),
			_('Switchable per ISP without touching Wi-Fi clients: “Bypass via nfqws” uses UDP desync; “Block on router” strips DNS HTTPS/h3 records in dnsmasq and rejects marked UDP 443; “Off” leaves UDP untouched.'));
		o.value('bypass', _('Bypass via nfqws'));
		o.value('block', _('Block on router (dnsmasq HTTPS filter + reject)'));
		o.value('off', _('Off (TCP only)'));
		o.default = 'bypass';

		o = s.option(form.Value, 'udp_args', _('QUIC (UDP) parameters'),
			_('Appended after <code>--new</code> when QUIC mode is “Bypass via nfqws”. Covered by the QUIC probe in tests.'));
		o.depends('quic_mode', 'bypass');
		o.placeholder = '--filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-fake-quic=/usr/share/nfqws-tuner/fake/quic_initial_www_google_com.bin';

		o = s.option(form.Flag, 'be_liberal', _('Conntrack TCP liberal mode'),
			_('Sets nf_conntrack_tcp_be_liberal=1 so fw4 does not drop fake/badseq/seqovl packets as invalid.'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'mark', _('Packet mark'),
			_('Packets with this fwmark are queued to nfqws (e.g. the routing-mark of a mihomo/sing-box outbound).'));
		o.placeholder = '0x4d2';
		o.datatype = 'or(hexstring,uinteger,string)';

		o = s.option(form.Value, 'qnum', _('NFQUEUE number'));
		o.placeholder = '200';
		o.datatype = 'range(0,65535)';

		o = s.option(form.Value, 'zapret_url', _('Custom zapret tarball URL'),
			_('Optional mirror URL to zapret-*-openwrt-embedded.tar.gz for the installer. Leave empty for GitHub Releases.'));
		o.placeholder = 'https://github.com/bol-van/zapret/releases/download/v72.13/zapret-v72.13-openwrt-embedded.tar.gz';

		/* ---------- watchdog ---------- */
		s = m.section(form.NamedSection, 'watchdog', 'watchdog', _('Auto-failover (Watchdog)'));
		s.anonymous = true;
		s.addremove = false;

		o = s.option(form.Flag, 'enabled', _('Enable watchdog'),
			_('Periodically checks the active strategy and automatically switches to a working one after consecutive failures (with WAN sanity check).'));
		o.default = '0';
		o.rmempty = false;

		o = s.option(form.Value, 'interval', _('Check interval (s)'));
		o.datatype = 'range(30,86400)';
		o.placeholder = '180';

		o = s.option(form.Value, 'fail_threshold', _('Failures before switch (hysteresis)'),
			_('Number of consecutive failed/slow checks required before switching strategy.'));
		o.datatype = 'range(1,10)';
		o.placeholder = '2';

		o = s.option(form.Value, 'retry_delay', _('Retry delay (s)'),
			_('Short pause before re-checking when the first failure is detected.'));
		o.datatype = 'range(5,300)';
		o.placeholder = '15';

		o = s.option(form.Value, 'min_speed_kbps', _('Minimum stream speed (KB/s)'),
			_('Video streams slower than this threshold are marked slow/degraded.'));
		o.datatype = 'uinteger';
		o.placeholder = '1500';

		o = s.option(form.Value, 'max_tls_ms', _('Maximum TLS handshake (ms)'),
			_('Handshakes slower than this threshold are marked slow/degraded.'));
		o.datatype = 'uinteger';
		o.placeholder = '1200';

		o = s.option(form.Value, 'cooldown', _('Switch cooldown (s)'),
			_('Minimum wait time between automatic strategy switches.'));
		o.datatype = 'uinteger';
		o.placeholder = '600';

		o = s.option(form.Flag, 'check_stream', _('Include 1 MB video stream check'),
			_('Catches DPI that passes TLS but throttles video streams. Disable for ultra-light checks.'));
		o.default = '1';
		o.rmempty = false;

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
