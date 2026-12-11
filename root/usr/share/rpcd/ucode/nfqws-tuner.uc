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

function runner_pid() {
	let pid = trim(fs.readfile(`${D}/runner.pid`) ?? '');
	if (pid && fs.stat(`/proc/${pid}`)) return pid;
	return null;
}

function pids(pattern) {
	// pattern must contain a [x] class so pgrep does not match its own shell
	return filter(split(trim(sh(`pgrep -f '${pattern}'`)), '\n'), (p) => length(p));
}

function stop_tests() {
	let pid = runner_pid();
	if (pid) system(['kill', pid]);
	for (let p in pids('nfqws-tuner/[t]est.sh')) system(['kill', p]);
	for (let p in pids('[l]ocal-port 61000-61999')) system(['kill', p]);
	for (let p in pids('nfqws --[q]num=201')) system(['kill', p]);
	system('nft delete table inet nfqws_tuner 2>/dev/null');
	for (let f in ['current', 'runner.pid', 'jobs', 'jobs.run'])
		fs.unlink(`${D}/${f}`);
}

function service_info() {
	let qnum = cursor().get('nfqws', 'main', 'qnum') ?? '200';
	if (!match(qnum, /^[0-9]+$/)) qnum = '200';
	let pid = pids(`nfqws --[q]num=${qnum} `)[0];
	let cmdline = pid ? fs.readfile(`/proc/${pid}/cmdline`) : null;
	let pkts = match(sh('nft list table inet zapret 2>/dev/null'), /tcp dport 443 .*counter packets ([0-9]+)/);
	return {
		running: !!pid,
		pid: pid ? +pid : null,
		cmdline: cmdline ? trim(join(' ', split(cmdline, '\0'))) : null,
		tcp_packets: pkts ? +pkts[1] : null
	};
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
				service: service_info()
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
	}
};

return { 'nfqws-tuner': methods };
