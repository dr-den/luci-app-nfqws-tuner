#!/usr/bin/env ucode
// rpcd backend for luci-app-nfqws-tuner (ubus object "nfqws-tuner").
'use strict';

import * as fs from 'fs';
import { cursor } from 'uci';

const D = '/tmp/nfqws-tuner';
const LIB = '/usr/libexec/nfqws-tuner';

function sh(cmd) {
	let p = fs.popen(cmd, 'r');
	if (!p) return '';
	let out = p.read('all');
	p.close();
	return out ?? '';
}

function pid_alive(path) {
	let pid = trim(fs.readfile(path) ?? '');
	if (pid && fs.stat(`/proc/${pid}`)) return pid;
	return null;
}

function runner_pid() {
	return pid_alive(`${D}/runner.pid`);
}

function install_pid() {
	return pid_alive(`${D}/install.pid`);
}

function pids(pattern) {
	// pattern must contain a [x] class so pgrep does not match its own shell
	return filter(split(trim(sh(`pgrep -f '${pattern}'`)), '\n'), (p) => length(p));
}

function stop_tests() {
	let pid = runner_pid();
	if (pid) system(['kill', pid]);
	for (let p in pids('nfqws-tuner/[t]est.sh')) system(['kill', p]);
	for (let p in pids('nfqws-tuner/[q]uic_probe.uc')) system(['kill', p]);
	for (let p in pids('[l]ocal-port 61000-61999')) system(['kill', p]);
	for (let p in pids('nfqws --[q]num=201')) system(['kill', p]);
	system('nft delete table inet nfqws_tuner 2>/dev/null');
	for (let f in ['current', 'runner.pid', 'jobs', 'jobs.run'])
		fs.unlink(`${D}/${f}`);
}

function service_info() {
	let c = cursor();
	let qnum = c.get('nfqws', 'main', 'qnum') ?? '200';
	if (!match(qnum, /^[0-9]+$/)) qnum = '200';
	let bin = c.get('nfqws', 'main', 'nfqws_bin') ?? '/usr/bin/nfqws';
	let installed = !!fs.access(bin, 'x');
	let version = null;
	if (installed) {
		let v = trim(sh(`'${replace(bin, /'/g, '')}' --version 2>&1 | head -n 1`));
		if (v) version = v;
	}
	let pid = pids(`nfqws --[q]num=${qnum} `)[0];
	let cmdline = pid ? fs.readfile(`/proc/${pid}/cmdline`) : null;
	let nft_out = sh('nft list table inet zapret 2>/dev/null');
	let tcp_pkts = match(nft_out, /tcp dport 443 [^\n]*counter packets ([0-9]+)/);
	let udp_pkts = match(nft_out, /udp dport 443 [^\n]*counter packets ([0-9]+)/);
	let quic_mode = c.get('nfqws', 'main', 'quic_mode') ?? (c.get('nfqws', 'main', 'udp_args') ? 'bypass' : 'off');
	let oc_quic = c.get('openclash', 'config', 'disable_udp_quic') == '1';
	let be_lib = trim(fs.readfile('/proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal') ?? '');
	return {
		running: !!pid,
		pid: pid ? +pid : null,
		installed: installed,
		bin: bin,
		version: version,
		cmdline: cmdline ? trim(join(' ', split(cmdline, '\0'))) : null,
		tcp_packets: tcp_pkts ? +tcp_pkts[1] : null,
		udp_packets: udp_pkts ? +udp_pkts[1] : null,
		quic_mode: quic_mode,
		openclash_quic_blocked: oc_quic,
		be_liberal: be_lib == '1'
	};
}

function install_info() {
	let running = !!install_pid();
	let log = fs.readfile(`${D}/install.log`);
	if (log) {
		let lines = split(trim(log), '\n');
		if (length(lines) > 20) lines = slice(lines, length(lines) - 20);
		log = join('\n', lines);
	}
	let rc_s = trim(fs.readfile(`${D}/install.rc`) ?? '');
	let rc = length(rc_s) ? +rc_s : null;
	return {
		running: running,
		rc: running ? null : rc,
		log: log ?? ''
	};
}

function watchdog_info() {
	let wpid = pids('nfqws-tuner/[w]atchdog.sh')[0];
	let st = null;
	let raw = fs.readfile(`${D}/watchdog.json`);
	if (raw) {
		try { st = json(raw); } catch (e) { st = null; }
	}
	st = st || {};
	st.running = !!wpid;
	st.pid = wpid ? +wpid : null;
	st.enabled = cursor().get('nfqws', 'watchdog', 'enabled') == '1';

	let history = [];
	let hraw = fs.readfile(`${D}/watchdog-history.jsonl`);
	if (hraw) {
		for (let line in split(trim(hraw), '\n')) {
			if (!line) continue;
			try { push(history, json(line)); } catch (e) {}
		}
		history = reverse(history);
		if (length(history) > 10) history = slice(history, 0, 10);
	}
	st.history = history;
	return st;
}

const methods = {
	status: {
		call: function() {
			let results = {};
			for (let f in fs.glob(`${D}/res/*.json`)) {
				let id = replace(fs.basename(f), /\.json$/, '');
				let r = null;
				try { r = json(fs.readfile(f)); } catch (e) { r = { error: 'bad result' }; }
				r.ts = +(trim(fs.readfile(`${D}/res/${id}.ts`) ?? '0'));
				results[id] = r;
			}
			let running = !!runner_pid();
			let queue = [];
			if (running)
				for (let l in split(fs.readfile(`${D}/jobs`) ?? '', '\n'))
					if (l) push(queue, split(l, '\t')[0]);
			return {
				running: running,
				current: running ? trim(fs.readfile(`${D}/current`) ?? '') : null,
				queue: queue,
				results: results,
				service: service_info(),
				install: install_info(),
				watchdog: watchdog_info()
			};
		}
	},

	// jobs: [ { id: "cfg..", args: "--filter-tcp=..." }, ... ]
	test: {
		args: { jobs: [] },
		call: function(req) {
			if (runner_pid())
				return { error: 'tests are already running' };
			let jobs = req.args?.jobs;
			if (type(jobs) != 'array' || !length(jobs))
				return { error: 'no jobs' };
			fs.mkdir(D);
			fs.mkdir(`${D}/res`);
			let lines = '';
			for (let j in jobs) {
				let id = '' + (j?.id ?? '');
				if (!match(id, /^[A-Za-z0-9_]+$/)) continue;
				let args = replace('' + (j?.args ?? ''), /[\t\r\n]+/g, ' ');
				lines += `${id}\t${args}\n`;
				fs.unlink(`${D}/res/${id}.json`);
			}
			if (!lines) return { error: 'no valid jobs' };
			fs.writefile(`${D}/jobs`, lines);
			fs.writefile(`${D}/jobs.run`, lines);
			system(['start-stop-daemon', '-S', '-b', '-m', '-p', `${D}/runner.pid`,
				'-x', `${LIB}/runner.sh`]);
			return { ok: true };
		}
	},

	stop: {
		call: function() {
			stop_tests();
			return { ok: true };
		}
	},

	clear: {
		call: function() {
			for (let f in fs.glob(`${D}/res/*`)) fs.unlink(f);
			return { ok: true };
		}
	},

	// Make section <id> the active strategy and restart the live nfqws.
	apply: {
		args: { id: '' },
		call: function(req) {
			let id = '' + (req.args?.id ?? '');
			let c = cursor();
			if (!match(id, /^[A-Za-z0-9_]+$/) || c.get('nfqws', id) != 'strategy')
				return { error: 'no such strategy' };
			c.set('nfqws', 'main', 'active', id);
			c.commit('nfqws');
			system('/etc/init.d/nfqws restart >/dev/null 2>&1');
			return { ok: true, service: service_info() };
		}
	},

	// Download & install/update nfqws binary + missing OpenWrt runtime deps asynchronously.
	install_nfqws: {
		args: { force: false },
		call: function(req) {
			if (install_pid())
				return { error: 'installation is already running' };
			fs.mkdir(D);
			fs.unlink(`${D}/install.rc`);
			fs.writefile(`${D}/install.log`, 'Starting nfqws installer...\n');
			let flag = req.args?.force ? '--force' : '';
			let cmd = `${LIB}/install-nfqws.sh ${flag} > ${D}/install.log 2>&1; echo $? > ${D}/install.rc; rm -f ${D}/install.pid`;
			system(['start-stop-daemon', '-S', '-b', '-m', '-p', `${D}/install.pid`,
				'-x', '/bin/sh', '--', '-c', cmd]);
			return { ok: true };
		}
	},

	// Trigger an immediate watchdog health check.
	watchdog_run: {
		call: function() {
			let wpid = pids('nfqws-tuner/[w]atchdog.sh')[0];
			if (!wpid) return { error: 'watchdog is not running' };
			system(['kill', '-USR1', wpid]);
			return { ok: true };
		}
	}
};

return { 'nfqws-tuner': methods };
