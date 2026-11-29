// Mayhem: is a server (or a section's path) working right now?
//
// A GET of the check URL through xray's helper proxy, as user <server tag>
// or sec-<section>: the same request xray's own checks and the URL test make.
// Any HTTP answer counts: it came back through the server, and a site that
// refuses VPN addresses (403, 429) or redirects says nothing about the
// server. health.uc and fallback.uc decide with these checks which server
// carries the traffic.

'use strict';

import * as fs from 'fs';
import { HELPER_PORT, HELPER_PASS, RUN_DIR } from 'mayhem.const';
import { q } from 'mayhem.util';

function command(cmd) {
	const p = fs.popen(cmd, 'r');

	if (!p)
		return '';

	const out = p.read('all') ?? '';

	p.close();

	return out;
}

// fallback.uc and health.uc run one after the other every 20 s and both
// check the server a section uses: within one run of the scheduler
// (MAYHEM_TICK) a server that answered is not asked again. Only answers are
// kept: a failure is always checked anew.
const TICK = getenv('MAYHEM_TICK');
const SEEN = `${RUN_DIR}/check.seen`;

// nodes.json parsed once while it stays the same file (inode, time, size):
// cache_key() asks it for every user of a section, twice a works_many().
let nodes_cache = null;

function nodes_state() {
	const st = fs.stat(`${RUN_DIR}/nodes.json`);
	const stamp = st ? `${st.inode}.${st.mtime}.${st.size}` : '';

	if (nodes_cache?.stamp != stamp) {
		let data = null;

		try {
			data = st ? json(fs.readfile(`${RUN_DIR}/nodes.json`) ?? '') : null;
		}
		catch (e) {
			data = null;
		}

		nodes_cache = { stamp: stamp, data: data };
	}

	return nodes_cache.data;
}

function cache_key(u) {
	const m = match(u, /^sec-(.+)$/);
	if (!m)
		return u;

	const st = nodes_state();

	if (!st)
		return u;

	const tag = st.sections?.[m[1]]?.selected ?? st.sections?.[m[1]]?.override ?? '';

	return `${u}#${tag}`;
}

function seen_read(url) {
	if (TICK == null)
		return {};

	try {
		const j = json(fs.readfile(SEEN) ?? '');

		return (j?.tick == TICK && j?.url == url) ? (j.ok ?? {}) : {};
	}
	catch (e) {
		return {};
	}
}

function seen_write(url, ok) {
	if (TICK == null || !length(ok))
		return;

	const all = { ...seen_read(url), ...ok };
	const tmp = `${SEEN}.${split(fs.readfile('/proc/self/stat') ?? '', ' ')[0]}`;

	if (fs.writefile(tmp, sprintf('%J', { tick: TICK, url: url, ok: all })) != null)
		fs.rename(tmp, SEEN);
}

function ms_now() {
	const t = clock(true);

	return t[0] * 1000 + t[1] / 1000000;
}

// A curl each, in parallel: { user: ms } for those that answered.
function curl_many(users, url, timeout) {
	const out = {};
	let cmd = '';

	for (let i, u in users)
		cmd += `( echo "${i} $(curl -s -o /dev/null -m ${timeout} -x ${q(`socks5h://${u}:${HELPER_PASS}@127.0.0.1:${HELPER_PORT}`)} ` +
			`-w '%{http_code} %{time_total}' ${q(url)} 2>/dev/null)" ) & `;

	for (let l in split(command(cmd + 'wait'), '\n')) {
		const m = match(l, /^([0-9]+) ([0-9]+)( ([0-9.]+))?/);

		if (m && int(m[2]) >= 100 && users[int(m[1])] != null)
			out[users[int(m[1])]] = int((m[4] ?? 0) * 1000) || 1;
	}

	return out;
}

// The same request as curl's, from this process: SOCKS5 to the helper proxy
// as the user, the GET over it, every user at once on sockets polled
// together. health.uc checks every 20 s, and each curl was a process of its
// own. Only http:// (ucode has no TLS); null when it cannot be done here
// (no socket module: ucode-mod-socket comes with the LuCI app, not with
// Mayhem; MAYHEM_CHECK_CURL=1 for the tests' stand-in curl): curl then.
// { user: ms }: the time until the whole answer came, as curl's time_total;
// any HTTP status counts, also when the body did not come in time.
function http_many(users, url, timeout) {
	if (getenv('MAYHEM_CHECK_CURL') == '1')
		return null;

	const m = match(url, /^http:\/\/([A-Za-z0-9.-]+)(:([0-9]+))?(\/[^#]*)?$/);

	if (!m || length(m[1]) > 255)
		return null;

	let socket;

	try {
		socket = require('socket');
	}
	catch (e) {
		return null;
	}

	const host = m[1], port = m[3] ? int(m[3]) : 80;
	const request = `GET ${m[4] ?? '/'} HTTP/1.1\r\nHost: ${host}${port == 80 ? '' : ':' + port}\r\n` +
		'User-Agent: curl/8\r\nAccept: */*\r\nConnection: close\r\n\r\n';
	const connect = chr(5, 1, 0, 3, length(host)) + host + chr(port >> 8, port & 255);
	const until = ms_now() + timeout * 1000;
	const out = {};
	let open = [];

	const send = (c, data) => c.sock.send(data, socket.MSG_DONTWAIT | socket.MSG_NOSIGNAL) == length(data);

	// The answer is complete: the head, then the body by its length, its
	// chunks, or the end of the connection.
	const complete = (c) => {
		if (c.status == null) {
			const end = index(c.buf, '\r\n\r\n');

			if (end < 0)
				return false;

			const head = substr(c.buf, 0, end);
			const st = match(head, /^HTTP\/1\.[01] ([0-9]{3})/);

			c.status = st ? int(st[1]) : 0;
			c.buf = substr(c.buf, end + 4);

			const cl = match(head, /\r\n[Cc]ontent-[Ll]ength:[ \t]*([0-9]+)/);

			c.chunked = !!match(head, /\r\n[Tt]ransfer-[Ee]ncoding:[ \t]*chunked/);
			c.left = (c.status == 204 || c.status == 304 || c.status < 200) ? 0 : (cl ? int(cl[1]) : null);
		}

		if (c.status < 100)
			return true;

		if (c.chunked)
			return index(c.buf, '0\r\n\r\n') == 0 || index(c.buf, '\r\n0\r\n\r\n') >= 0;

		return c.left != null && length(c.buf) >= c.left;
	};

	const done = (c) => {
		if (c.status >= 100)
			out[c.user] = int(ms_now() - c.start) || 1;

		c.sock.close();
		c.sock = null;
	};

	for (let u in uniq(users)) {
		if (length(u) > 255)
			continue;

		const c = { user: u, start: ms_now(), phase: 'method', buf: '', status: null };

		c.sock = socket.connect('127.0.0.1', HELPER_PORT, { socktype: socket.SOCK_STREAM }, 1000);

		if (!c.sock)
			continue;

		if (send(c, chr(5, 1, 2)))
			push(open, c);
		else
			done(c);
	}

	// The steps of one connection with what came: SOCKS method, user and
	// password, CONNECT, then the HTTP answer.
	const step = (c) => {
		switch (c.phase) {
		case 'method':
			if (length(c.buf) < 2)
				return;

			if (substr(c.buf, 0, 2) != chr(5, 2))
				return done(c);

			c.buf = '';
			c.phase = 'auth';

			return send(c, chr(1, length(c.user)) + c.user + chr(length(HELPER_PASS)) + HELPER_PASS) || done(c);

		case 'auth':
			if (length(c.buf) < 2)
				return;

			if (substr(c.buf, 0, 2) != chr(1, 0))
				return done(c);

			c.buf = '';
			c.phase = 'connect';

			return send(c, connect) || done(c);

		case 'connect': {
			if (length(c.buf) < 5)
				return;

			if (ord(c.buf, 1) != 0)
				return done(c);

			const atyp = ord(c.buf, 3);
			const need = atyp == 1 ? 10 : atyp == 4 ? 22 : 7 + ord(c.buf, 4);

			if (length(c.buf) < need)
				return;

			c.buf = substr(c.buf, need);
			c.phase = 'http';

			return send(c, request) || done(c);
		}

		default:
			if (complete(c))
				done(c);
		}
	};

	while (length(open)) {
		const now = ms_now();

		if (now >= until)
			break;

		const ev = socket.poll(int(until - now) || 1, ...map(open, (c) => [ c.sock, socket.POLLIN | socket.POLLERR | socket.POLLHUP, c ])) ?? [];

		for (let e in ev) {
			const c = e[2];

			if (!e[1] || !c.sock || c.sock !== e[0])
				continue;

			const data = c.sock.recv(16384, socket.MSG_DONTWAIT);

			// Nothing yet; or the connection failed (reset): done with it.
			if (data == null) {
				if (e[1] & (socket.POLLERR | socket.POLLHUP))
					done(c);

				continue;
			}

			// Closed: the end of a body without a length, else nothing.
			if (data == '') {
				if (c.phase == 'http')
					complete(c);

				done(c);
				continue;
			}

			c.buf += data;
			step(c);
		}

		open = filter(open, (c) => c.sock != null);
	}

	// Out of time: a status that came still counts (curl gives its code).
	for (let c in open)
		done(c);

	return out;
}

// Checks all users at once: a dead server costs its timeout once, not once
// per server. Returns { user: ms } for those that answered; the others are
// missing.
export function works_many(users, url, timeout) {
	const res = {}, fresh = {};
	const seen = seen_read(url);
	const ask = [];

	for (let u in users) {
		const k = cache_key(u);

		if (seen[k] != null)
			res[u] = seen[k];
		else
			push(ask, u);
	}

	if (!length(ask))
		return res;

	const got = http_many(ask, url, timeout ?? 6) ?? curl_many(ask, url, timeout ?? 6);

	for (let u, ms in got) {
		res[u] = ms;
		fresh[cache_key(u)] = ms;
	}

	seen_write(url, fresh);

	return res;
};

// One user; a failed check is asked again once at once with a shorter
// timeout: a lost packet should not move the traffic.
export function works(user, url, timeout) {
	return works_many([ user ], url, timeout)[user] != null ||
		works_many([ user ], url, max(3, (timeout ?? 6) - 2))[user] != null;
};

// What the dashboard's URL test (warm.uc) measured through each server in
// the last `fresh` seconds (20), while the dashboard is open: { tag: ms } for
// those that answered, { tag: false } for those that did not; {} otherwise.
// health.uc and mayhem.fallback try first the servers that answered it and
// leave out those that just failed it - each one is still checked before it
// takes over.
export function warm_recent(fresh) {
	const alive = fs.stat(`${RUN_DIR}/warm.alive`);

	if (!alive || time() - alive.mtime > 60)
		return {};

	let j;

	try {
		j = json(fs.readfile(`${RUN_DIR}/warm.json`) ?? '');
	}
	catch (e) {
		return {};
	}

	const out = {}, since = time() - (fresh ?? 20);

	for (let tag, r in j?.results ?? {})
		if (r?.at >= since)
			out[tag] = r.ms != null ? r.ms : false;

	return out;
};

// What `xray api bi` says of a balancer: { override: the server pinned in it
// or null, selects: [ the servers it picks from, in its order ] }. Its text:
//   "  - Selecting Override:" then "    1   <tag>" (blank when none),
//   "  - Selects:" then one "    N   <tag>" a server
// (tests/fixtures/xray-bi*.txt, of the xray Mayhem installs).
export function parse_balancer_info(text) {
	let part = null;
	const res = { override: null, selects: [] };

	for (let l in split(text ?? '', '\n')) {
		const m = match(l, /^[ \t]+[0-9]+[ \t]+([^ \t]+)/);

		if (index(l, 'Override') >= 0)
			part = 'o';
		else if (index(l, 'Selects') >= 0)
			part = 's';
		else if (m && part == 'o')
			res.override ??= m[1];
		else if (m && part == 's')
			push(res.selects, m[1]);
	}

	return res;
};

export function balancer_info(xray, port, bal) {
	return parse_balancer_info(command(`${q(xray)} api bi --server=127.0.0.1:${port} ${q(bal)} 2>/dev/null`));
};
