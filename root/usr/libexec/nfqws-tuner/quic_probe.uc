#!/usr/bin/env ucode
// Send a prebuilt RFC 9000 QUIC v1 Initial packet and verify a genuine server
// Initial/Handshake reply whose DCID matches our client SCID (not a fake echo).
// Usage: quic_probe.uc <ip> <port> <sport_base> <binpath> [timeout_ms]
'use strict';

import * as fs from 'fs';
import * as socket from 'socket';

let ip = ARGV[0];
let port = +(ARGV[1] ?? 443);
let sport = +(ARGV[2] ?? 61500);
let binpath = ARGV[3];
let timeout_ms = +(ARGV[4] ?? 1800);

if (!ip || !binpath) {
	printf('{"ok":false,"real":0,"fake_echo":0,"ms":0,"err":"args"}\n');
	exit(1);
}

let payload = fs.readfile(binpath);
if (!payload || length(payload) < 64) {
	printf('{"ok":false,"real":0,"fake_echo":0,"ms":0,"err":"bad_bin"}\n');
	exit(1);
}

let dcid_len = ord(payload, 5);
let scid_len = ord(payload, 6 + dcid_len);
let my_scid = substr(payload, 7 + dcid_len, scid_len);

function now_ms() {
	if (type(clock) == 'function') {
		let c = clock(true);
		if (type(c) == 'array') return c[0] * 1000 + int(c[1] / 1000000);
	}
	return time() * 1000;
}

let s = socket.create(socket.AF_INET, socket.SOCK_DGRAM);
if (!s) {
	printf('{"ok":false,"real":0,"fake_echo":0,"ms":0,"err":"socket"}\n');
	exit(1);
}

let bound = false;
for (let i = 0; i < 40; i++) {
	if (s.bind({ address: '0.0.0.0', port: sport + i })) {
		bound = true;
		break;
	}
}
if (!bound || !s.connect({ address: ip, port: port })) {
	s.close();
	printf('{"ok":false,"real":0,"fake_echo":0,"ms":0,"err":"bind_connect"}\n');
	exit(1);
}

let t0 = now_ms();
let first_real_ms = 0;
let real_ok = 0;
let fake_echo = 0;
let sent_retry = false;

s.send(payload);

let deadline = t0 + timeout_ms;
while (true) {
	let now = now_ms();
	let left = deadline - now;
	if (left <= 0) break;
	// If no reply after 450ms, send one QUIC Initial retransmit (matches real clients)
	if (real_ok == 0 && !sent_retry && (now - t0) >= 450) {
		s.send(payload);
		sent_retry = true;
	}
	let wait_ms = (real_ok > 0 && left > 150) ? 150 : ((!sent_retry && left > 450) ? 450 : left);
	let r = socket.poll(wait_ms, [s, socket.POLLIN]);
	if (!r || !r[0] || !(r[0][1] & socket.POLLIN)) {
		if (real_ok > 0) break;
		if (!sent_retry && (now_ms() - t0) >= 450) {
			s.send(payload);
			sent_retry = true;
			continue;
		}
		if (now_ms() >= deadline) break;
		continue;
	}
	let data = s.recv(4096);
	if (!data || length(data) < 16) continue;
	let b0 = ord(data, 0);
	if ((b0 & 0x80) != 0) {
		let r_dcid_len = ord(data, 5);
		if (6 + r_dcid_len <= length(data)) {
			let r_dcid = substr(data, 6, r_dcid_len);
			if (r_dcid == my_scid) {
				if (real_ok == 0) first_real_ms = now_ms() - t0;
				real_ok++;
			} else {
				fake_echo++;
			}
		}
	}
}

s.close();
printf('{"ok":%s,"real":%d,"fake_echo":%d,"ms":%d}\n',
	real_ok > 0 ? 'true' : 'false', real_ok, fake_echo, first_real_ms);
