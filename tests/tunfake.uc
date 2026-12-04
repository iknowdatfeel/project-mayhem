// By lists with a rule dnsmasq cannot match (keyword:), every query goes to
// xray and the names of proxy sections get fake addresses; xray sends into a
// network tunnel an address, and its own lookups skip FakeDNS. The names that
// may go into a tunnel - a proxy section with a tunnel for a server, a section
// of the server list with one, a tunnel section through xray - have the
// remote DNS right after FakeDNS; a section with proxy servers only does not
// (a matcher of domains costs memory, the proxy server resolves the name).
// Prints one line per failed expectation; no output means all is well.
//   ucode tests/tunfake.uc
'use strict';

import { build } from 'mayhem.build';

const SS = 'ss://2022-blake3-aes-128-gcm:AAECAwQFBgcICQoLDA0ODw%3D%3D@nl.example:8443#NL';

function model(sections) {
	return {
		settings: { mode: 'lists', interface: [ 'br-lan' ], ip_family: 'ipv4_only' },
		dns: { domestic: [ '77.88.8.8' ], remote: [ '1.1.1.1' ], hijack: '1' },
		sections: sections,
		runtime: { now: 1, ifaces: { awg0: { device: 'awg0', up: true, proto: 'amneziawg' } } }
	};
}

let fails = 0;

function fail(what) {
	fails++;
	print(`${what}\n`);
}

// The servers of the names: the index of FakeDNS and of the real one.
function at(res, dom) {
	const s = res.xray.dns.servers;
	let fake = -1, real = -1;

	for (let i = 0; i < length(s); i++) {
		if (index(s[i].domains ?? [], dom) < 0)
			continue;
		if (s[i].address == 'fakedns')
			fake = i;
		else if (real < 0)
			real = i;
	}

	return { fake: fake, real: real, servers: s };
}

const kw = 'keyword:dns-split-test';

let r = build(model([
	{ '.name': 'tun', type: 'proxy', iface_node: [ 'awg0' ], domain: [ 'full:www.cloudflare.com', kw ] },
	{ '.name': 'ss', type: 'proxy', link: [ SS ], domain: [ 'proxied.example' ] },
	{ '.name': 'tunx', type: 'interface', interface: 'awg0', route_mode: 'xray', domain: [ 'viaxray.example' ] }
]));

for (let d in [ 'full:www.cloudflare.com', 'domain:viaxray.example' ]) {
	const x = at(r, d);

	if (x.fake < 0)
		fail(`${d}: no FakeDNS for a name of a rule (${sprintf('%J', x.servers)})`);
	else if (x.real < 0 || x.real < x.fake || x.servers[x.real].address != '1.1.1.1')
		fail(`${d}: bound for a tunnel, no remote DNS after FakeDNS (${sprintf('%J', x.servers)})`);
}

if (at(r, 'domain:proxied.example').real >= 0)
	fail(`a section with proxy servers only has a real DNS for its names: ${sprintf('%J', r.xray.dns.servers)}`);

// A section of the server list, a tunnel among the servers there.
r = build(model([
	{ '.name': 'pool', type: 'proxy', pool: true, select: 'manual', selected: 'awg0', iface_node: [ 'awg0' ] },
	{ '.name': 'frompool', type: 'proxy', use_pool: '1', domain: [ 'listed.example', kw ] }
]));

if (at(r, 'domain:listed.example').real < 0)
	fail(`a section of a server list with a tunnel: no remote DNS for its names: ${sprintf('%J', r.xray.dns.servers)}`);

// Without the keyword rule dnsmasq splits the names: FakeDNS without a list
// of domains, nothing to add.
r = build(model([
	{ '.name': 'tun', type: 'proxy', iface_node: [ 'awg0' ], domain: [ 'full:www.cloudflare.com' ] }
]));

if (length(filter(r.xray.dns.servers, (s) => s.address == '1.1.1.1' && length(s.domains ?? []))))
	fail(`split DNS: a real server with domains where none is needed: ${sprintf('%J', r.xray.dns.servers)}`);

exit(fails ? 1 : 0);
