// The queries of dnsmasq (dns-in, dns-out) are sessions of their own level:
// one that ends soon after the answer, not after xray's default five minutes
// (each one held three goroutines and a buffer: 10 queries a second kept
// some 30 MB). Long enough for an answer after every server without domains
// was asked in turn, 4 s each. Prints one line per failed expectation; no
// output means all is well.
//   ucode tests/dnslevel.uc
'use strict';

import { build } from 'mayhem.build';

const SS = 'ss://2022-blake3-aes-128-gcm:AAECAwQFBgcICQoLDA0ODw%3D%3D@nl.example:8443#NL';

function model(mode, domestic, remote) {
	return {
		settings: { mode: mode, interface: [ 'br-lan' ] },
		dns: { domestic: domestic, remote: remote },
		sections: [ { '.name': 'main', type: 'proxy', link: [ SS ], domain: [ 'youtube.com' ] } ],
		runtime: { now: 1 }
	};
}

let fails = 0;

function fail(what) {
	fails++;
	print(`${what}\n`);
}

function level(what, m) {
	const x = build(m).xray;
	const din = filter(x.inbounds, (i) => i.tag == 'dns-in')[0];
	const dout = filter(x.outbounds, (o) => o.tag == 'dns-out')[0];
	const lv = din?.settings?.userLevel;

	if (lv == null || lv == 0)
		return fail(`${what}: dns-in has the default level: ${lv}`);
	if (dout?.settings?.userLevel != lv)
		return fail(`${what}: dns-out is not on the level of dns-in: ${dout?.settings?.userLevel} and ${lv}`);

	const p = x.policy?.levels?.[`${lv}`];

	if (!p?.connIdle)
		return fail(`${what}: level ${lv} has no idle time: ${p}`);
	if (p.connIdle < 10 || p.connIdle > 30)
		return fail(`${what}: idle time of the DNS level out of 10-30 s: ${p.connIdle}`);

	// a server of no domain is asked after the one before it gave up (4 s)
	const n = length(filter(x.dns.servers, (s) => type(s) != 'object' || !length(s.domains ?? [])));

	if (p.connIdle < 4 * n + 2 && p.connIdle < 30)
		return fail(`${what}: ${n} servers in turn need ${4 * n + 2} s, the level lets ${p.connIdle} s`);

	// the traffic of the network keeps xray's default level
	for (let i in x.inbounds)
		if (i.tag != 'dns-in' && i.settings?.userLevel)
			fail(`${what}: inbound ${i.tag} is on level ${i.settings.userLevel}`);

	return p.connIdle;
}

const one = level('lists, one domestic server', model('lists', [ '77.88.8.8' ], [ 'https://1.1.1.1/dns-query' ]));
const many = level('lists, five domestic servers', model('lists', [ '77.88.8.8', '77.88.8.1', '1.1.1.1', '8.8.8.8', '9.9.9.9' ], [ 'https://1.1.1.1/dns-query' ]));

level('global', model('global', [ '77.88.8.8' ], [ 'https://1.1.1.1/dns-query', 'https://8.8.8.8/dns-query' ]));

if (one != null && many != null && many <= one)
	fail(`more servers in turn, no more time: ${one} s and ${many} s`);

exit(fails ? 1 : 0);
