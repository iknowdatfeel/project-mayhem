// Mayhem: builds the Xray config, the nftables ruleset and the dnsmasq snippet
// from a configuration model. Pure function: no file or system access, so it
// can be tested off-device. See model.uc for how the model is read from UCI.

'use strict';

import { parse_link, outbound_host, outbound_port, outbound_udp, refused_by_xray } from 'mayhem.links';
import { is_true, as_list, entries, norm_domain, norm_ip, is_ip, dns_server, split_list, list_key, domain_ok, names_ok } from 'mayhem.rules';
import { resolve, HEAVY, KERNEL_DOMAINS_MAX } from 'mayhem.geo';
import * as C from 'mayhem.const';

const LOG_LEVELS = [ 'debug', 'info', 'warning', 'error', 'none' ];

const FAMILY = {
	prefer_ipv4: { dns: 'UseIP', freedom: 'UseIPv4v6', sockopt: 'UseIPv4v6' },
	prefer_ipv6: { dns: 'UseIP', freedom: 'UseIPv6v4', sockopt: 'UseIPv6v4' },
	ipv4_only: { dns: 'UseIPv4', freedom: 'ForceIPv4', sockopt: 'UseIPv4' },
	ipv6_only: { dns: 'UseIPv6', freedom: 'ForceIPv6', sockopt: 'UseIPv6' }
};

const SERVICE_PROTOCOLS = [ 'freedom', 'direct', 'blackhole', 'block', 'dns', 'loopback' ];

// How long xray may answer with an expired DNS record while it asks again.
const DNS_STALE = 3600;

// The DNS of the network comes to xray from dnsmasq, each query from a port
// of its own: in xray every query is a session of its own (three goroutines,
// their stacks and a read buffer), which ends after the idle time of its
// level, twice (dns-in, then dns-out). At the default (300 s; the inbound
// drops it after 2-3 minutes) 10 queries a second held 5000 goroutines and
// some 30 MB: xray grew with the network's DNS and stayed there. Their own
// level lets a query go once its answer had the time to come: xray asks the
// servers without domains one after another, DNS_SERVER_TIMEOUT s each
// (its default), a server of a domain alone.
const DNS_LEVEL = 1;
const DNS_SERVER_TIMEOUT = 4;

function dns_idle(servers) {
	const n = length(filter(servers, (s) => type(s) != 'object' || !length(s.domains ?? [])));
	const t = DNS_SERVER_TIMEOUT * (n > 1 ? n : 1) + 2;

	return t < 10 ? 10 : (t > 30 ? 30 : t);
}

// Rules taken from one downloaded or local list (see collect_rules).
const LIST_RULES_MAX = 200000;

function int_opt(v, def, min, max) {
	if (v == null || v == '' || !match(`${v}`, /^-?[0-9]+$/))
		return def;

	const n = int(v);

	return (n < min || n > max) ? def : n;
}

// Rules from geo data and lists come by the tens of thousands, and a POSIX
// regexp (musl) costs ~0.1 ms each on a router: the hot loops look at
// prefixes instead.

// "domain:x" or "full:x" -> x; null for any other rule.
function plain_name(d) {
	if (substr(d, 0, 7) == 'domain:')
		return length(d) > 7 ? substr(d, 7) : null;

	if (substr(d, 0, 5) == 'full:')
		return length(d) > 5 ? substr(d, 5) : null;

	return null;
}

// The address of a single-address set element (a.b.c.d, a.b.c.d/32, x::y/128),
// null for a subnet. Elements come normalized (rules, geoip).
function host_of(e, v6) {
	const slash = index(e, '/');

	if (slash < 0)
		return index(e, '-') < 0 ? e : null;

	return substr(e, slash) == (v6 ? '/128' : '/32') ? substr(e, 0, slash) : null;
}

function uniq_push(arr, v) {
	if (index(arr, v) < 0)
		push(arr, v);
}

// Append-only list without duplicates; lists from geo data and downloaded
// rule lists hold tens of thousands of entries, so lookups go through a map.
function uset() {
	return {
		items: [], seen: {},

		add: function(v) {
			if (!this.seen[v]) {
				this.seen[v] = true;
				push(this.items, v);
			}
		},

		add_all: function(arr) {
			const seen = this.seen, items = this.items;

			for (let v in arr)
				if (!seen[v]) {
					seen[v] = true;
					push(items, v);
				}
		}
	};
}

// User-supplied outbound JSON: a single outbound object, an array of them,
// or a whole client config with "outbounds".
function json_outbound(text) {
	let j;

	try {
		j = json(text);
	}
	catch (e) {
		die('outbound JSON is not valid JSON');
	}

	if (type(j) == 'object' && type(j.outbounds) == 'array')
		j = j.outbounds;

	if (type(j) == 'array')
		j = filter(j, (o) => type(o) == 'object' && index(SERVICE_PROTOCOLS, o.protocol) < 0)[0];

	if (type(j) != 'object' || type(j.protocol) != 'string')
		die('outbound JSON has no "protocol"');

	delete j.tag;

	return j;
}

function apply_sockopt(ob, strategy) {
	if (ob.protocol == 'wireguard')
		return;

	if (ob.streamSettings?.sockopt?.interface && ob.streamSettings.sockopt.domainStrategy == null) {
		ob.streamSettings.sockopt.domainStrategy = strategy;
		return;
	}

	ob.streamSettings ??= {};
	ob.streamSettings.sockopt ??= {};
	ob.streamSettings.sockopt.domainStrategy ??= strategy;
}

// The user of a VLESS outbound: the flat form keeps it in "settings", the
// "vnext" form (JSON subscriptions) in settings.vnext[0].users[0].
function vless_user(ob) {
	const s = ob.settings ?? {};

	return type(s.vnext) == 'array' && length(s.vnext) ? (s.vnext[0]?.users?.[0] ?? {}) : s;
}

function apply_mux(ob, S) {
	if (ob.protocol != 'vless' || ob.mux != null || !is_true(S.mux))
		return;

	// XHTTP multiplexes on its own (xmux): Mux.Cool on top only adds a layer
	// the server did not ask for.
	if (index([ 'xhttp', 'splithttp' ], ob.streamSettings?.network) >= 0)
		return;

	// A Vision server breaks Mux connections that carry TCP, so with Vision
	// only UDP goes through XUDP. The flow may be in either form.
	const vision = match(vless_user(ob).flow ?? ob.settings?.flow ?? '', /^xtls-rprx-vision/);

	ob.mux = {
		enabled: true,
		// Vision cannot carry TCP inside Mux: only UDP goes through XUDP.
		concurrency: vision ? -1 : int_opt(S.mux_concurrency, 8, 1, 1024),
		xudpConcurrency: int_opt(S.mux_xudp_concurrency, 16, 1, 1024),
		xudpProxyUDP443: S.mux_xudp_udp443 ?? 'reject'
	};
}

// --- the server list's choice -------------------------------------------------

// A fallback chain of the server list: its items, in order, are servers
// (by name; "<subscription>\t<name>" for a server of a subscription) or a
// subscription as a whole ("@<subscription>"), which stands for the server
// its rule picks: the fastest of its servers, its own chain, or the one
// chosen by hand. The chain is a list of units, tried in order; a unit of
// several servers is "the fastest of them" (fallback.uc sorts it by the
// observatory's delays). chain: every server in order (health.uc, the
// dashboard); units: only when a unit has more than one server.
function sub_units(sub, rule, sinfo, warn, where) {
	const mine = filter(sinfo.nodes, (n) => n.source == sub);
	const tags = map(mine, (n) => n.tag);
	const find = (v) => filter(mine, (n) => n.name == v || (n.iface != null && n.iface == v) || (n.orig != null && n.orig == v))[0];

	if (!length(mine))
		return [];

	if (rule.select == 'manual') {
		const n = find(rule.selected);

		if (rule.selected && !n)
			warn(`subscription "${sub}": selected server "${rule.selected}" is gone, using its first one${where}`);

		return [ [ (n ?? mine[0]).tag ] ];
	}

	if (rule.select == 'fallback') {
		const out = [];

		for (let v in as_list(rule.chain)) {
			const n = find(v);

			if (n && !length(filter(out, (u) => u[0] == n.tag)))
				push(out, [ n.tag ]);
		}

		return length(out) ? out : map(tags, (t) => [ t ]);
	}

	return [ tags ];
}

function fallback_chain(name, sec, sinfo, byname, warn) {
	const rules = sec.sub_rules ?? {};
	const units = [];
	const items = [];
	const seen = {};

	const add = (u) => {
		u = filter(u, (t) => !seen[t]);

		for (let t in u)
			seen[t] = true;

		if (length(u))
			push(units, u);
	};

	for (let c in as_list(sec.chain)) {
		const sub = match(c, /^@(.+)$/);
		const tab = index(c, '\t');

		if (sub && rules[sub[1]]) {
			const u = sub_units(sub[1], rules[sub[1]], sinfo, warn, ' in the chain');

			if (!length(u))
				warn(`section "${name}": subscription "${sub[1]}" of the fallback chain has no servers`);

			push(items, { sub: sub[1], rule: rules[sub[1]].select });

			for (let x in u)
				add(x);

			continue;
		}

		const n = tab > 0
			? filter(sinfo.nodes, (x) => x.source == substr(c, 0, tab) && (x.name == substr(c, tab + 1) || x.orig == substr(c, tab + 1)))[0]
			: byname(c);

		if (!n) {
			warn(`section "${name}": server "${tab > 0 ? substr(c, tab + 1) : c}" of the fallback chain is gone`);
			continue;
		}

		push(items, { tag: n.tag });
		add([ n.tag ]);
	}

	if (!length(units))
		for (let n in sinfo.nodes)
			add([ n.tag ]);

	const chain = [];

	for (let u in units)
		for (let t in u)
			push(chain, t);

	return {
		chain: chain,
		units: length(filter(units, (u) => length(u) > 1)) ? units : null,
		items: sec.pool ? items : null
	};
}

// The rule of every subscription of the server list, for the dashboard:
// mode, the server chosen by hand, its chain (tags).
function sub_rule_state(sec, sinfo) {
	const out = {};

	for (let sub, rule in sec.sub_rules ?? {}) {
		const u = sub_units(sub, rule, sinfo, () => {}, '');

		out[sub] = { mode: rule.select };

		if (rule.select == 'manual' && length(u))
			out[sub].selected = u[0][0];
		else if (rule.select == 'fallback')
			out[sub].chain = map(u, (x) => x[0]);
	}

	return out;
}

// Sets that keep single addresses apart (name -> true), see nft_set().
let HOSTSETS = {};

// Big texts (nft.conf, dnsmasq.conf) are built from parts joined once: in
// ucode every `s += x` copies the whole string, and with a big geoip or block
// category those files reach megabytes (a reload took half a minute).
function nft_elems(elems) {
	const rows = [];

	// geoip sets have thousands of subnets: a few per line keeps lines short.
	for (let i = 0; i < length(elems); i += 8)
		push(rows, `\t\t\t${join(', ', slice(elems, i, i + 8))}`);

	return length(rows) ? `\t\telements = {\n${join(',\n', rows)}\n\t\t}\n` : '\t\telements = {\n\t\t}\n';
}

// An address set. In an interval set every element is a node of a tree:
// geoip:ru-blocked (75 000 single addresses of 88 000) took 12.5 MB of kernel
// memory. Single addresses, when there are many, go into a hash set of their
// own (<name>_h, 8.7 MB for the same), and every rule that names the set is
// repeated for it (build_nft).
const HOSTSET_MIN = 256;

function nft_set(name, ftype, elems) {
	const v6 = ftype == 'ipv6_addr';
	const hosts = [], seen = {};
	let nets = [];

	for (let e in elems) {
		const h = host_of(e, v6);

		if (h != null) {
			if (!seen[h]) {
				seen[h] = true;
				push(hosts, h);
			}
		}
		else
			push(nets, e);
	}

	let s = '';

	if (length(hosts) >= HOSTSET_MIN) {
		HOSTSETS[name] = true;
		s += `\tset ${name}_h {\n\t\ttype ${ftype}\n${nft_elems(hosts)}\t}\n`;
	}
	else
		nets = elems;

	s += `\tset ${name} {\n\t\ttype ${ftype}\n\t\tflags interval\n\t\tauto-merge\n`;

	if (length(nets))
		s += nft_elems(nets);

	return s + '\t}\n';
}

// Every rule line that names a set with a hash part comes twice: once for
// the subnets, once for the single addresses.
function with_hostsets(text) {
	if (!length(keys(HOSTSETS)))
		return text;

	const out = [];

	for (let line in split(text, '\n')) {
		// most lines are set elements: no "@" in them
		const m = index(line, '@') >= 0 ? match(line, /^\t\t.*[ ]@([A-Za-z0-9_]+)( |$)/) : null;

		if (m && HOSTSETS[m[1]])
			push(out, replace(line, `@${m[1]}`, `@${m[1]}_h`));

		push(out, line);
	}

	return join('\n', out);
}

// Marks for tunnel sections in kernel mode: TUN_MARK | index, matched with
// TUN_MASK, so other users of the mark (fw4, mwan3) keep their bits.
function tun_mark(idx) {
	return sprintf('0x%x', C.TUN_MARK | idx);
}

// cap: null when every flow of the LAN goes to xray (global mode); otherwise { px4, px6 }: only what the rules send through a
// proxy reaches xray - fake addresses of its domains and the subnets of its
// IP rules - and the rest of the traffic never leaves the kernel.
function build_nft_text(S, v6, sets, tunnels, dns_redirect, fake_pool, kdef, cap, path_generation) {
	const ifaces = map(length(sets.ifaces) ? sets.ifaces : [ 'br-lan' ], (i) => sprintf('%J', i));
	const mark = sprintf('0x%x', C.FWMARK);
	const keep = sprintf('0x%x', 0xffffffff & ~C.TUN_MASK);
	// A changed main path or explicit server choice invalidates old flows.
	const gen = sprintf('0x%x', path_generation << C.CT_GEN_SHIFT);
	const gmask = sprintf('0x%x', C.CT_GEN_MASK);
	const stale = sprintf('0x%x', C.STALE_MARK);
	const tag = `ct mark set ct mark & ${sprintf('0x%x', 0xffffffff & ~C.CT_GEN_MASK)} | ${gen}`;
	// Refused at once in the chain stale (forward): TCP gets a reset, the
	// rest "port unreachable". A device gives up right away instead of
	// waiting for a timeout, and xray never holds a session for it (its
	// blackhole keeps a UDP flow 30-90 s to drain it).
	const refuse = `meta mark set meta mark | ${stale} counter return`;
	const no_quic = is_true(S.block_quic ?? '0');
	const s = [ `table inet ${C.NFT_TABLE}\ndelete table inet ${C.NFT_TABLE}\n\n` ];

	push(s, `table inet ${C.NFT_TABLE} {\n`);
	push(s, `\tset ifaces {\n\t\ttype ifname\n\t\telements = { ${join(', ', ifaces)} }\n\t}\n`);
	// Local addresses stay on the router; without the option only what can
	// never be routed (loopback, link-local, multicast) is left out.
	const local = is_true(S.exclude_local ?? '1');

	push(s, nft_set('local4', 'ipv4_addr', local ? C.LOCAL4 : C.LOCAL4_ALWAYS));
	push(s, nft_set('local6', 'ipv6_addr', local ? C.LOCAL6 : C.LOCAL6_ALWAYS));
	push(s, nft_set('endpoint4', 'ipv4_addr', sets.endpoint4 ?? []));
	push(s, nft_set('endpoint6', 'ipv6_addr', sets.endpoint6 ?? []));
	push(s, '\tset endpoint_d4 {\n\t\ttype ipv4_addr\n\t}\n');
	push(s, '\tset endpoint_d6 {\n\t\ttype ipv6_addr\n\t}\n');
	push(s, nft_set('block4', 'ipv4_addr', sets.block4));
	push(s, nft_set('block6', 'ipv6_addr', sets.block6));
	push(s, nft_set('direct4', 'ipv4_addr', sets.direct4));
	push(s, nft_set('direct6', 'ipv6_addr', sets.direct6));
	push(s, nft_set('bypass4', 'ipv4_addr', sets.bypass4 ?? []));
	push(s, nft_set('bypass6', 'ipv6_addr', sets.bypass6 ?? []));
	push(s, `\tset bypass_mac {\n\t\ttype ether_addr\n${length(sets.bypass_mac ?? []) ? `\t\telements = { ${join(', ', sets.bypass_mac)} }\n` : ''}\t}\n`);

	// Tunnel sections in kernel mode: subnets from the rules, plus addresses
	// that dnsmasq adds while it resolves the section's domains.
	for (let t in tunnels) {
		push(s, nft_set(`tun_${t.name}_4`, 'ipv4_addr', t.ip4));
		push(s, nft_set(`tun_${t.name}_6`, 'ipv6_addr', t.ip6));
		push(s, `\tset tun_${t.name}_d4 {\n\t\ttype ipv4_addr\n\t}\n`);
		push(s, `\tset tun_${t.name}_d6 {\n\t\ttype ipv6_addr\n\t}\n`);

		// The devices of a section limited to some.
		if (t.src) {
			push(s, nft_set(`tun_${t.name}_s4`, 'ipv4_addr', t.src.ip4));
			push(s, nft_set(`tun_${t.name}_s6`, 'ipv6_addr', t.src.ip6));
			push(s, `\tset tun_${t.name}_sm {\n\t\ttype ether_addr\n${length(t.src.mac) ? `\t\telements = { ${join(', ', t.src.mac)} }\n` : ''}\t}\n`);
		}
	}

	// Global mode: addresses of excluded domains and of all the others
	// (dnsmasq fills them; the others expire, there are many).
	if (sets.dir_domains) {
		if (!kdef) {
			push(s, '\tset dir_d4 {\n\t\ttype ipv4_addr\n\t}\n');
			push(s, '\tset dir_d6 {\n\t\ttype ipv6_addr\n\t}\n');
		}
		push(s, `\tset oth_d4 {\n\t\ttype ipv4_addr\n\t\tflags timeout\n\t\ttimeout ${C.OTHER_ADDR_TTL}\n\t}\n`);
		push(s, `\tset oth_d6 {\n\t\ttype ipv6_addr\n\t\tflags timeout\n\t\ttimeout ${C.OTHER_ADDR_TTL}\n\t}\n`);
	}

	if (cap) {
		push(s, nft_set('px4', 'ipv4_addr', cap.px4));
		push(s, nft_set('px6', 'ipv6_addr', cap.px6));
	}

	// The rest of the traffic into a kernel tunnel: what still has to reach
	// xray (proxy sections) or stay out of the tunnel (exclusions, blocking)
	// is told by subnets and by addresses dnsmasq adds for their domains.
	if (kdef) {
		push(s, nft_set('px_4', 'ipv4_addr', kdef.px4));
		push(s, nft_set('px_6', 'ipv6_addr', kdef.px6));

		for (let n in [ 'px_d', 'dir_d', 'blk_d' ]) {
			push(s, `\tset ${n}4 {\n\t\ttype ipv4_addr\n\t}\n`);
			push(s, `\tset ${n}6 {\n\t\ttype ipv6_addr\n\t}\n`);
		}
	}

	push(s, '\n\tchain prerouting {\n');
	push(s, '\t\ttype filter hook prerouting priority mangle; policy accept;\n');

	// The router's own connections (chain output) come back through lo with
	// the mark: those to FakeDNS addresses, and with "router through the
	// proxy" its TCP connections.
	const router = is_true(S.router_traffic ?? '0');

	if (router) {
		push(s, `\t\tiifname "lo" meta mark & ${mark} == ${mark} meta nfproto ipv4 meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:${C.TPROXY_PORT} counter accept\n`);

		if (v6)
			push(s, `\t\tiifname "lo" meta mark & ${mark} == ${mark} meta nfproto ipv6 meta l4proto tcp tproxy ip6 to [::1]:${C.TPROXY_PORT} counter accept\n`);
	}
	else if (fake_pool)
		push(s, `\t\tiifname "lo" meta mark & ${mark} == ${mark} ip daddr ${fake_pool} meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:${C.TPROXY_PORT} counter accept\n`);

	push(s, '\t\tiifname != @ifaces return\n');

	// A connection that took another path before the last change: no rule
	// here may take it, the forward chain resets it.
	push(s, `\t\tct state established,related ct mark & ${gmask} != 0 ct mark & ${gmask} != ${gen} meta mark set meta mark | ${stale} counter return\n`);

	// Devices left alone (settings.bypass): nothing of theirs is touched,
	// only fake addresses still reach xray - the router's DNS gives them out
	// for proxied domains, and they lead nowhere else.
	const fake_only = fake_pool
		? `meta l4proto { tcp, udp } meta mark set meta mark | ${mark} ${tag} tproxy ip to 127.0.0.1:${C.TPROXY_PORT} counter accept`
		: null;

	for (let m in [ 'ether saddr @bypass_mac', 'ip saddr @bypass4', 'ip6 saddr @bypass6' ]) {
		if (fake_only && m != 'ip6 saddr @bypass6')
			push(s, `\t\t${m} ip daddr ${fake_pool} ${fake_only}\n`);

		push(s, `\t\t${m} return\n`);
	}

	push(s, '\t\tfib daddr type { local, broadcast, multicast } return\n');
	push(s, '\t\tip daddr @endpoint4 return\n\t\tip6 daddr @endpoint6 return\n\t\tip daddr @endpoint_d4 return\n\t\tip6 daddr @endpoint_d6 return\n');
	push(s, '\t\tip daddr @local4 return\n');
	push(s, '\t\tip6 daddr @local6 return\n');
	push(s, `\t\tip daddr @block4 ${refuse}\n`);
	push(s, `\t\tip6 daddr @block6 ${refuse}\n`);

	// Ports of direct sections: past everything, tunnels and xray alike.
	if (length(sets.direct_ports ?? []))
		push(s, `\t\tmeta l4proto { tcp, udp } th dport { ${join(', ', sets.direct_ports)} } counter return\n`);

	// DoT (port 853) blocked when DNS is hijacked, so Android Private DNS falls back to port 53.
	if (dns_redirect)
		push(s, `\t\tmeta l4proto { tcp, udp } th dport 853 ${refuse}\n`);

	if (kdef) {
		push(s, `\t\tip daddr @blk_d4 ${refuse}\n`);
		push(s, `\t\tip6 daddr @blk_d6 ${refuse}\n`);
	}

	// Kernel tunnels go before everything else: the mark selects their
	// routing table, and the packet never reaches xray.
	for (let t in tunnels) {
		const m = `meta mark set meta mark & ${keep} | ${tun_mark(t.index)}`;

		// A section limited to some devices: its lines once per way to
		// tell them (MAC, IPv4, IPv6 address); other devices go on.
		const w4 = t.src ? [ `ether saddr @tun_${t.name}_sm `, `ip saddr @tun_${t.name}_s4 ` ] : [ '' ];
		const w6 = t.src ? [ `ether saddr @tun_${t.name}_sm `, `ip6 saddr @tun_${t.name}_s6 ` ] : [ '' ];

		for (let w in w4) {
			push(s, `\t\t${w}ip daddr @tun_${t.name}_4 ${m} counter return\n`);
			push(s, `\t\t${w}ip daddr @tun_${t.name}_d4 ${m} counter return\n`);
		}

		for (let w in w6) {
			push(s, `\t\t${w}ip6 daddr @tun_${t.name}_6 ${m} counter return\n`);
			push(s, `\t\t${w}ip6 daddr @tun_${t.name}_d6 ${m} counter return\n`);
		}
	}

	if (kdef) {
		const m = `meta mark set meta mark & ${keep} | ${kdef.mark} ${tag}`;
		const tp4 = `meta l4proto { tcp, udp } meta mark set meta mark | ${mark} ${tag} tproxy ip to 127.0.0.1:${C.TPROXY_PORT} counter accept`;
		const tp6 = `meta nfproto ipv6 meta l4proto { tcp, udp } meta mark set meta mark | ${mark} ${tag} tproxy ip6 to [::1]:${C.TPROXY_PORT} counter accept`;

		push(s, '\t\tip daddr @direct4 counter return\n');
		push(s, '\t\tip6 daddr @direct6 counter return\n');
		push(s, `\t\tip daddr @dir_d4 ${sets.dir_domains ? 'ip daddr != @oth_d4 ' : ''}counter return\n`);
		push(s, `\t\tip6 daddr @dir_d6 ${sets.dir_domains ? 'ip6 daddr != @oth_d6 ' : ''}counter return\n`);

		if (fake_pool)
			push(s, `\t\tip daddr ${fake_pool} ${tp4}\n`);

		push(s, `\t\tip daddr @px_4 ${tp4}\n`);
		push(s, `\t\tip daddr @px_d4 ${tp4}\n`);

		if (v6) {
			push(s, `\t\tip6 daddr @px_6 ${tp6}\n`);
			push(s, `\t\tip6 daddr @px_d6 ${tp6}\n`);
		}

		// DNS goes to dnsmasq (chain dstnat), which fills the sets.
		if (dns_redirect)
			push(s, '\t\tmeta l4proto { tcp, udp } th dport 53 return\n');

		// QUIC off, as xray does it for the traffic it gets: browsers fall
		// back to TCP. (Reject is not allowed in prerouting.)
		if (kdef.no_quic)
			push(s, `\t\tmeta l4proto udp th dport 443 ${refuse}\n`);

		// Torrents direct: only xray tells BitTorrent apart, so the kernel
		// takes web traffic (TCP 80/443, QUIC) and the rest goes through
		// xray, which sends torrents direct and the others into the tunnel.
		const sel = kdef.torrent
			? [ 'meta l4proto tcp th dport { 80, 443 } ', 'meta l4proto udp th dport 443 ', 'meta l4proto != { tcp, udp } ' ]
			: [ '' ];

		for (let x in sel) {
			push(s, `\t\tmeta nfproto ipv4 ${x}${m} counter return\n`);

			// A tunnel without IPv6: IPv6 goes on through xray as before.
			if (kdef.v6)
				push(s, `\t\tmeta nfproto ipv6 ${x}${m} counter return\n`);
		}
	}

	push(s, '\t\tmeta l4proto != { tcp, udp } return\n');

	// DNS goes to dnsmasq (chain dstnat): its answers carry the fake
	// addresses and fill the tunnel sets.
	if (dns_redirect)
		push(s, '\t\tth dport 53 return\n');

	push(s, '\t\tip daddr @direct4 counter return\n');
	push(s, '\t\tip6 daddr @direct6 counter return\n');

	if (sets.dir_domains && !kdef) {
		push(s, '\t\tip daddr @dir_d4 ip daddr != @oth_d4 counter return\n');
		push(s, '\t\tip6 daddr @dir_d6 ip6 daddr != @oth_d6 counter return\n');
	}

	const tp4 = `meta l4proto { tcp, udp } meta mark set meta mark | ${mark} ${tag} tproxy ip to 127.0.0.1:${C.TPROXY_PORT} counter accept`;
	// "meta nfproto ipv6" marks the lines dropped when IPv6 policy routing
	// cannot be set up (mayhem_net_up).
	const tp6 = `meta nfproto ipv6 meta l4proto { tcp, udp } meta mark set meta mark | ${mark} ${tag} tproxy ip6 to [::1]:${C.TPROXY_PORT} counter accept`;

	// QUIC off: refused here, before xray, for what would reach it (with
	// the rest into a kernel tunnel it was refused above).
	if (no_quic && !kdef) {
		const q = `meta l4proto udp th dport 443 ${refuse}`;

		if (cap) {
			if (fake_pool)
				push(s, `\t\tip daddr ${fake_pool} ${q}\n`);

			push(s, `\t\tip daddr @px4 ${q}\n`);

			if (v6)
				push(s, `\t\tip6 daddr @px6 ${q}\n`);
		}
		else
			push(s, `\t\t${q}\n`);
	}

	if (cap) {
		if (fake_pool)
			push(s, `\t\tip daddr ${fake_pool} ${tp4}\n`);

		push(s, `\t\tip daddr @px4 ${tp4}\n`);

		if (v6)
			push(s, `\t\tip6 daddr @px6 ${tp6}\n`);
	}
	else {
		push(s, `\t\tmeta nfproto ipv4 ${tp4}\n`);

		if (v6)
			push(s, `\t\t${tp6}\n`);
	}

	push(s, '\t}\n');

	// What reaches the router itself. xray's interception port takes only
	// what was intercepted: those packets keep their own destination, not
	// one of the router's. A datagram sent to the port directly would be
	// taken as intercepted and, sent direct, come back to the same port.
	// The local SOCKS/HTTP ports of sections serve the router and the
	// interfaces of Mayhem, not the WAN.
	push(s, '\n\tchain input {\n');
	push(s, '\t\ttype filter hook input priority filter; policy accept;\n');
	push(s, `\t\tmeta l4proto { tcp, udp } th dport ${C.TPROXY_PORT} fib daddr type local counter reject\n`);

	if (length(sets.local_ports ?? []))
		push(s, `\t\tiifname != "lo" iifname != @ifaces meta l4proto { tcp, udp } th dport { ${join(', ', sets.local_ports)} } counter drop\n`);

	push(s, '\t}\n');

	push(s, '\n\tchain stale {\n');
	push(s, '\t\ttype filter hook forward priority filter - 1; policy accept;\n');
	push(s, `\t\tmeta mark & ${stale} == ${stale} meta l4proto tcp counter reject with tcp reset\n`);
	push(s, `\t\tmeta mark & ${stale} == ${stale} meta l4proto udp counter reject with icmpx type port-unreachable\n`);
	push(s, `\t\tmeta mark & ${stale} == ${stale} counter drop\n`);
	push(s, '\t}\n');

	// dnsmasq asks xray for the router's own lookups too, so with FakeDNS the
	// router gets fake addresses as well (curl, package updates): send those
	// connections to xray, which knows the domain behind them.
	// "Router through the proxy" (settings.router_traffic): new TCP
	// connections of the router go to xray as well, by the same rules as the
	// network's (in "lists" mode only what the rules send to a proxy). Only
	// TCP: the router's UDP is its clock (NTP), DNS and the packets of its
	// WireGuard/AmneziaWG tunnels, which must leave as they are. xray's own
	// sockets carry XRAY_OUT_MARK and leave untouched.
	if (fake_pool || router) {
		const xm = sprintf('0x%x', C.XRAY_OUT_MARK);
		const to_x = `meta mark set meta mark | ${mark} counter`;

		push(s, '\n\tchain output {\n');
		push(s, '\t\ttype route hook output priority mangle; policy accept;\n');
		push(s, `\t\tmeta mark & ${xm} == ${xm} return\n`);

		if (fake_pool)
			push(s, `\t\tip daddr ${fake_pool} meta l4proto { tcp, udp } ${to_x} return\n`);

		if (router) {
			push(s, '\t\tmeta l4proto != tcp return\n');
			push(s, '\t\tct direction reply return\n');
			push(s, '\t\tfib daddr type { local, broadcast, multicast } return\n');
			push(s, '\t\tip daddr @endpoint4 return\n\t\tip6 daddr @endpoint6 return\n\t\tip daddr @endpoint_d4 return\n\t\tip6 daddr @endpoint_d6 return\n');
			push(s, '\t\tip daddr @local4 return\n');
			push(s, '\t\tip6 daddr @local6 return\n');
			push(s, '\t\tth dport 53 return\n');
			push(s, '\t\tip daddr @direct4 return\n');
			push(s, '\t\tip6 daddr @direct6 return\n');
			if (sets.dir_domains) {
				push(s, '\t\tip daddr @dir_d4 ip daddr != @oth_d4 return\n');
				push(s, '\t\tip6 daddr @dir_d6 ip6 daddr != @oth_d6 return\n');
			}

			if (length(sets.direct_ports ?? []))
				push(s, `\t\tth dport { ${join(', ', sets.direct_ports)} } return\n`);

			if (cap) {
				push(s, `\t\tip daddr @px4 ${to_x}\n`);

				if (v6)
					push(s, `\t\tip6 daddr @px6 ${to_x}\n`);
			}
			else {
				push(s, `\t\tmeta nfproto ipv4 ${to_x}\n`);

				if (v6)
					push(s, `\t\tmeta nfproto ipv6 ${to_x}\n`);
			}
		}

		push(s, '\t}\n');
	}

	// Devices with a DNS server of their own (8.8.8.8 and the like) ask
	// dnsmasq all the same.
	if (dns_redirect) {
		push(s, '\n\tchain dstnat {\n');
		push(s, '\t\ttype nat hook prerouting priority dstnat; policy accept;\n');
		push(s, '\t\tether saddr @bypass_mac return\n\t\tip saddr @bypass4 return\n\t\tip6 saddr @bypass6 return\n');
		push(s, '\t\tiifname @ifaces meta l4proto { tcp, udp } th dport 53 fib daddr type != local counter redirect to :53\n');
		push(s, '\t}\n');
	}

	return join('', s) + '}\n';
}

function build_nft(S, v6, sets, tunnels, dns_redirect, fake_pool, kdef, cap, path_generation) {
	HOSTSETS = {};

	return with_hostsets(build_nft_text(S, v6, sets, tunnels, dns_redirect, fake_pool, kdef, cap, path_generation));
}

export function apply_generation(text, gen_num) {
	const gen = sprintf('0x%x', gen_num << C.CT_GEN_SHIFT);
	const gmask = sprintf('0x%x', C.CT_GEN_MASK);
	const cmask = sprintf('0x%x', 0xffffffff & ~C.CT_GEN_MASK);
	let res = replace(text, /ct mark & 0x30000000 != 0x[0-9a-fA-F]+/g, `ct mark & ${gmask} != ${gen}`);
	res = replace(res, /ct mark set ct mark & 0xcfffffff \| 0x[0-9a-fA-F]+/g, `ct mark set ct mark & ${cmask} | ${gen}`);
	return res;
};

// The fixed tail of a regexp rule as a domain: ^r+\d+\.googlevideo\.com$ ->
// googlevideo.com. Only when the tail starts at a label (after an escaped
// dot, or the whole anchored name) and the regexp ends with $; null otherwise.
export function regexp_tail(re) {
	if (substr(re, -1) != '$')
		return null;

	const s = substr(re, 0, length(re) - 1);
	let i = length(s) - 1, out = '';

	while (i >= 0) {
		const c = substr(s, i, 1);

		if (c == '.' && i > 0 && substr(s, i - 1, 1) == '\\') {
			out = '.' + out;
			i -= 2;
		}
		else if (match(c, /^[A-Za-z0-9-]$/)) {
			out = c + out;
			i--;
		}
		else
			break;
	}

	const whole = i == 0 && substr(s, 0, 1) == '^';

	if (substr(out, 0, 1) != '.' && !whole)
		return null;

	out = lc(replace(out, /^\.+/, ''));

	return (index(out, '.') > 0 && match(out, /^[a-z0-9-]+(\.[a-z0-9-]+)+$/)) ? out : null;
};

// Names whose DNS queries dnsmasq sends to xray, as dnsmasq matches them (a
// name and all its subdomains), from the rules of the sections whose traffic
// xray carries. A few more names than the rules take are fine: xray sends
// their traffic direct. Returns { names } or { why } when a rule cannot be
// spelled out so (keyword:, a regexp without a fixed tail, a category that is
// not spelled out on the router).
// Names of geo data go into dnsmasq's files (nftset=, server=, local=) only
// as domain names: one with a line break, "/" or a space would make a
// directive of its own or a file dnsmasq does not load (and then no DNS and
// no DHCP). The bad ones are skipped, one warning per section and category.
let BAD_NAMES_TOLD = {};

function geo_bad(warn, sec, g, n) {
	const k = `${sec}\n${g.text}`;

	if (n > 0 && warn && !BAD_NAMES_TOLD[k]) {
		BAD_NAMES_TOLD[k] = true;
		warn(`section "${sec}": ${n} names of ${g.text} are not valid domain names, skipped`);
	}
}

// --- geo data a reload does not read -----------------------------------------
// What the xray config takes from the geo data is little: whether a geoip
// category has subnets for the kernel, what of a block section dnsmasq
// refuses, the warnings. nft.conf and dnsmasq.conf take the subnets and the
// domains themselves, and a reload often finds them in the net cache: the
// categories (geoip:ru, an ad list: megabytes of JSON) were read and spread
// out for nothing. model.net_cache.memo (gen.uc) keeps the little for the
// rest of the model as it is (net_cache.base: the rules, the geo files, the
// settings), and the geo data is read only when the files are built.

// The geo data in the model, read now if it is lazy.
function geo_full(model) {
	if (model.ensure_geo)
		model.ensure_geo();
}

// run(warn) once for this model: its result, or what light(result) kept of
// it (with the warnings it gave, said again, and the names geo_bad() told).
function geo_memo(model, id, warn, run, light) {
	const M = model.net_cache?.memo;
	const e = M ? M.get(id) : null;

	if (e) {
		for (let k in e.told ?? [])
			BAD_NAMES_TOLD[k] = true;

		for (let w in e.said ?? [])
			warn(w);

		return e.v;
	}

	const told = { ...BAD_NAMES_TOLD };
	const said = [];
	const v = run((m) => {
		push(said, m);
		warn(m);
	});

	if (M)
		M.put(id, { v: light(v), said: said, told: filter(keys(BAD_NAMES_TOLD), (k) => !told[k]) });

	return v;
}

// The subnets of a section's geoip categories that go into the kernel
// (collect_rules: RL.cidr_keys), worked out once when the files are built.
function rl_subnets(model, RL) {
	if (RL.geo4 == null) {
		geo_full(model);

		const v4 = [], v6 = [];

		for (let k in RL.cidr_keys ?? []) {
			const c = model.geo?.cidrs?.[k];

			for (let v in c?.v4 ?? []) push(v4, v);
			for (let v in c?.v6 ?? []) push(v6, v);
		}

		RL.geo4 = v4;
		RL.geo6 = v6;
	}

	return RL;
}

// A name of geo data for dnsmasq: lowercase, or null when it is not a
// domain name.
function geo_name(n) {
	n = lc(n);

	return domain_ok(n) ? n : null;
}

function dns_names(RLs, model, warn) {
	const seen = {};
	const names = [];
	let why = null;

	let bad = 0;

	const take = (rule, where, geo) => {
		const c = index(rule, ':');
		const kind = c > 0 ? substr(rule, 0, c) : null;

		if (kind != 'domain' && kind != 'full' && kind != 'regexp' && kind != 'keyword') {
			why ??= `"${rule}" in ${where}`;
			return;
		}

		const val = substr(rule, c + 1);
		let n = val;

		if (kind == 'keyword')
			n = null;
		else if (kind == 'regexp')
			n = regexp_tail(n);
		else
			n = lc(n);

		if (n == null) {
			why ??= `${kind}:${val} in ${where}`;
			return;
		}

		if (geo && !domain_ok(lc(n))) {
			bad++;
			return;
		}

		if (!seen[n]) {
			seen[n] = true;
			push(names, n);
		}
	};

	// the geo data once, before the loops, when a section has categories
	if (model.ensure_geo && length(filter(RLs, (x) => length(x.RL.sites ?? []))))
		model.ensure_geo();

	for (let x in RLs) {
		for (let d in x.RL.domains)
			if (substr(d, 0, 4) != 'ext:')
				take(d, `section "${x.name}"`);

		for (let g in x.RL.sites) {
			const list = model.geo?.domains?.[g.key];

			if (list == null) {
				why ??= `${g.text} in section "${x.name}" (${g.count ?? '?'} rules, more than dnsmasq takes)`;
				continue;
			}

			// An attribute picks part of the category: all of it goes to xray.
			bad = 0;

			for (let d in list)
				take(d, g.text, true);

			geo_bad(warn, x.name, g, bad);
		}
	}

	if (why)
		return { why: why };

	if (length(names) > C.DNS_SPLIT_MAX)
		return { why: `${length(names)} names, dnsmasq takes at most ${C.DNS_SPLIT_MAX}` };

	// A name under another one in the list adds nothing for dnsmasq.
	const out = [];

	for (let n in names) {
		let p = n, covered = false;

		while ((p = match(p, /^[^.]+\.(.+)$/)?.[1]) != null)
			if (seen[p]) {
				covered = true;
				break;
			}

		if (!covered)
			push(out, n);
	}

	return { names: out };
}

// dnsmasq lines "<head>/name/name/.../<tail>" with up to ~900 bytes of names
// each (dnsmasq matches a name together with its subdomains).
// All names are joined once and the text is cut at the last "/" before 900
// characters: a block list has tens of thousands of names, and an array and
// a join per line took five times as long.
function name_lines(names, head, tail) {
	const all = join('/', names);
	const n = length(all);
	const out = [];
	let i = 0;

	while (i < n) {
		let j = i + 900;

		if (j >= n)
			j = n;
		else {
			while (j > i && substr(all, j, 1) != '/')
				j--;

			// a name longer than a line: it goes whole
			if (j == i) {
				const k = index(substr(all, i), '/');

				j = k < 0 ? n : i + k;
			}
		}

		push(out, `${head}/${substr(all, i, j - i)}/${tail}\n`);
		i = j + 1;
	}

	return join('', out);
}

// dnsmasq server lines that send the queries for the names to one server.
function server_lines(names, server) {
	return name_lines(names, 'server=', server);
}

// dnsmasq lines that put the addresses of the domains into two nftables sets
// (IPv4, IPv6). dnsmasq matches a domain together with its subdomains.
function nftset_lines(domains, set4, set6) {
	return name_lines(domains, 'nftset=', `4#inet#${C.NFT_TABLE}#${set4},6#inet#${C.NFT_TABLE}#${set6}`);
}

// Links are one per line; commas and spaces may appear inside a link.
function link_list(v) {
	const out = [];

	for (let item in type(v) == 'array' ? v : ((v == null || v == '') ? [] : [ v ]))
		for (let l in split(`${item}`, '\n')) {
			l = trim(l);

			if (l != '' && substr(l, 0, 1) != '#')
				push(out, l);
		}

	return out;
}

function name_regexp(src, what, warn) {
	if (src == null || src == '')
		return null;

	try {
		return regexp(src, 'i');
	}
	catch (e) {
		warn(`${what}: invalid regular expression "${src}", ignored`);
		return null;
	}
}

function copy(v) {
	return json(sprintf('%J', v));
}

// Runtime facts about a network interface used by a tunnel section.
function iface_info(model, iface) {
	const r = model.runtime?.ifaces?.[iface];

	return {
		device: r?.device ?? iface,
		up: r ? r.up !== false : true,
		v6: r?.v6 === true,
		proto: r?.proto ?? null
	};
}

// Outbound that sends traffic into a network interface.
function iface_outbound(tag, dev, strategy) {
	return {
		tag: tag,
		protocol: 'freedom',
		settings: {},
		streamSettings: { sockopt: { interface: dev, domainStrategy: strategy } }
	};
}

// All servers of a proxy section: its own links, then nodes of its
// subscriptions that pass the name filters. Returns [{ name, outbound, source }].
function collect_nodes(sec, model, warn) {
	const name = sec['.name'];
	const label = sec.pool ? 'server list' : `section "${name}"`;
	const nodes = [];

	if (sec.proxy_type == 'json') {
		const ob = json_outbound(sec.outbound_json ?? '');
		const why = refused_by_xray(ob);

		if (why)
			warn(`${label}: the JSON outbound is ${why}; skipped`);
		else
			push(nodes, { name: 'JSON', outbound: ob, source: 'json' });

		return nodes;
	}

	let n = 0;

	for (let l in link_list(sec.link)) {
		n++;

		try {
			const r = parse_link(l);

			for (let w in r.warnings)
				warn(`${label}: ${w}`);

			push(nodes, { name: r.name != '' ? r.name : `${name} ${n}`, outbound: r.outbound, source: 'link', link: l, usec: name });
		}
		catch (e) {
			warn(`${label}: link ${n}: ${e.message}; skipped`);
		}
	}

	// Network interfaces (WireGuard, AmneziaWG, OpenVPN...) as servers of the
	// group: xray sends the traffic straight into the interface.
	for (let iface in entries(sec.iface_node)) {
		const inf = iface_info(model, iface);

		push(nodes, {
			name: model.tunnel_labels?.[iface] ?? iface, outbound: iface_outbound(null, inf.device, inf.v6 ? null : 'ForceIPv4'),
			source: 'interface', iface: iface, tproto: inf.proto, device: inf.device
		});
	}

	const inc = name_regexp(sec.filter, `${label} filter`, warn);
	const exc = name_regexp(sec.exclude, `${label} exclude`, warn);

	for (let sub in entries(sec.subscription)) {
		const cache = model.subscriptions?.[sub];

		if (!cache) {
			warn(`${label}: subscription "${sub}" has not been downloaded yet`);
			continue;
		}

		const sx = name_regexp(model.sub_exclude?.[sub], `subscription "${sub}": exclude`, warn);

		for (let node in cache.nodes ?? []) {
			const nn = node.name ?? '';

			if ((inc && !match(nn, inc)) || (exc && match(nn, exc)) || (sx && match(nn, sx)) || model.hidden?.[sub]?.[nn])
				continue;

			try {
				const custom = model.server_overrides?.[sub]?.[nn];
				const ob = custom ? parse_link(custom).outbound : (node.outbound ? copy(node.outbound) : parse_link(node.link).outbound);
				const link = custom ?? node.link ?? sprintf('%J', { ...ob, tag: model.aliases?.[sub]?.[nn] ?? nn });

				// Filters see the provider's name; the user's name is shown.
				push(nodes, { name: model.aliases?.[sub]?.[nn] ?? nn, orig: nn, outbound: ob, source: sub, link: link, usec: name });
			}
			catch (e) {
				warn(`${label}: server "${nn}" from "${sub}": ${e.message}; skipped`);
			}
		}
	}

	// One such server would keep xray from starting with every other one.
	const usable = [];

	for (let nd in nodes) {
		const why = refused_by_xray(nd.outbound);

		if (why)
			warn(`${label}: server "${nd.name}": ${why}; skipped`);
		else
			push(usable, nd);
	}

	// Names identify servers on the dashboard and in saved choices.
	const seen = {};

	for (let nd in usable) {
		const base = nd.name;
		let k = 1;

		while (seen[nd.name])
			nd.name = `${base} (${++k})`;

		seen[nd.name] = true;
	}

	return usable;
}

// Rules of a section from its own entries, geo categories and rule lists.
// G collects what the data updater still has to download.
// Returns { domains, ip4, ip6, geoip (ext: refs for xray), cidr_keys (the
// geoip categories whose subnets go into nftables: rl_subnets() gives them as
// geo4, geo6) }.
function collect_rules(sec, model, warn, G) {
	const name = sec['.name'];
	if (model.ensure_lists && (length(entries(sec.list_url)) || length(entries(sec.list_file))))
		model.ensure_lists();

	const sources = model.geo?.sources ?? [];
	const domains = uset(), ip4 = uset(), ip6 = uset(), geoip = uset();
	const cidr_keys = [], sites = [], geo_nosub = [], geoip_xray = [];

	// Does the category have subnets the kernel can match (not reversed)?
	// From the memo when the geo data is not read (geo_memo).
	const subnets_ok = (key) => geo_memo(model, `cidr:${key}`, warn, () => {
		geo_full(model);

		const c = model.geo?.cidrs?.[key];

		return (c && !c.reverse) ? true : false;
	}, (v) => v);

	const geo = (g, text) => {
		const x = resolve(sources, g);

		if (x.error) {
			warn(`section "${name}": ${text}: ${x.error}; skipped`);
			return;
		}

		if (x.state != 'ready') {
			G.pending[x.source] ??= [];
			uniq_push(G.pending[x.source], x.cat);
			warn(`section "${name}": ${text} is not downloaded yet, it starts working after the next geo update`);
			return;
		}

		// A block section's category goes to dnsmasq, not into xray.
		if (x.count > HEAVY && (sec.type != 'block' || !is_true(model.dns?.hijack ?? '1') || x.count > KERNEL_DOMAINS_MAX))
			warn(`section "${name}": ${text} has ${x.count} rules, xray may need a lot of memory for it`);

		uniq_push(G.files, x.file);

		if (g.kind == 'geosite') {
			domains.add(`ext:${x.file}:${x.cat}${g.attr}`);
			push(sites, { key: `${x.source}:${x.cat}`, attr: g.attr, text: text, count: x.count });
			return;
		}

		geoip.add(`ext:${x.file}:${g.neg ? '!' : ''}${x.cat}`);

		if (!g.neg && subnets_ok(`${x.source}:${x.cat}`))
			push(cidr_keys, `${x.source}:${x.cat}`);
		else {
			push(geo_nosub, text);
			push(geoip_xray, `ext:${x.file}:${g.neg ? '!' : ''}${x.cat}`);
		}
	};

	const add_domain = (d) => {
		const r = norm_domain(d);

		if (r.geo)
			geo(r.geo, d);
		else if (!r.error)
			domains.add(r.value);

		return r.error;
	};

	const add_ip = (i) => {
		const r = norm_ip(i);

		if (r.geo)
			geo(r.geo, i);
		else if (!r.error)
			(r.family == 4 ? ip4 : ip6).add(r.cidr);

		return r.error;
	};

	for (let d in entries(sec.domain)) {
		const e = add_domain(d);

		if (e)
			warn(`section "${name}": ${e}, skipped`);
	}

	for (let i in entries(sec.ip)) {
		const e = add_ip(i);

		if (e)
			warn(`section "${name}": ${e}, skipped`);
	}

	for (let src in [ ...entries(sec.list_url), ...entries(sec.list_file) ]) {
		const text = model.lists?.[src];

		if (text == null) {
			if (match(src, /^https?:\/\//)) {
				uniq_push(G.lists_missing, src);
				warn(`section "${name}": list ${src} is not downloaded yet`);
			}
			else {
				warn(`section "${name}": cannot read list ${src}`);
			}

			continue;
		}

		const L = split_list(text);
		let bad = L.bad;

		// Every rule of a list goes into xray's config as text and into its
		// matchers: a huge list takes hundreds of MB while the config is
		// built and read. Beyond the cap the rest of the list is left out.
		if (length(L.domains) + length(L.ips) > LIST_RULES_MAX) {
			warn(`section "${name}": list ${src} has ${length(L.domains) + length(L.ips)} rules, only the first ${LIST_RULES_MAX} are used; a geosite category of the same sites takes far less memory`);
			L.domains = slice(L.domains, 0, LIST_RULES_MAX);
			L.ips = slice(L.ips, 0, max(0, LIST_RULES_MAX - length(L.domains)));
		}

		// geosite:/geoip: of a list are not looked up (nor waited for): only
		// the section's own rules name categories.
		let geo_lines = 0;

		for (let d in L.domains) {
			// (a list's lines are told apart by their form: geoip:x is one too)
			const r = match(lc(d), /^(geosite|geoip):/) ? { geo: true } : norm_domain(d);

			if (r.geo)
				geo_lines++;
			else if (r.error)
				bad++;
			else
				domains.add(r.value);
		}

		for (let i in L.ips) {
			const r = norm_ip(i);

			if (r.geo)
				geo_lines++;
			else if (r.error)
				bad++;
			else
				(r.family == 4 ? ip4 : ip6).add(r.cidr);
		}

		if (geo_lines)
			warn(`section "${name}": list ${src}: geosite:/geoip: entries work only in the section's own rules, skipped`);

		if (bad)
			warn(`section "${name}": list ${src}: skipped ${bad} lines that are not rules`);

		if (length(L.domains) > HEAVY)
			warn(`section "${name}": list ${src} has ${length(L.domains)} domains, xray may need a lot of memory for it`);
	}

	return {
		domains: domains.items, ip4: ip4.items, ip6: ip6.items,
		geoip: geoip.items, cidr_keys: cidr_keys, geo4: null, geo6: null, sites: sites, geo_nosub: geo_nosub, geoip_xray: geoip_xray
	};
}

// Domains of a kernel-mode tunnel section in the form dnsmasq understands:
// domain: and full: rules and geosite categories (full: matches subdomains as
// well there). keyword: and regexp: only work through xray.
function kernel_domains(name, RL, model, warn, fallback) {
	const out = uset();
	let skipped = 0, bad = 0;

	const take = (d) => {
		const n = plain_name(d);

		if (n != null)
			out.add(n);
		else
			skipped++;
	};

	for (let d in RL.domains)
		if (substr(d, 0, 4) != 'ext:')
			take(d);

	if (model.ensure_geo && length(RL.sites ?? []))
		model.ensure_geo();

	for (let g in RL.sites) {
		const list = model.geo?.domains?.[g.key];

		if ((g.count ?? 0) > KERNEL_DOMAINS_MAX) {
			warn(`section "${name}": ${g.text} has ${g.count} domains, too many for dnsmasq: ${fallback ?? 'they work through xray only'}`);
			continue;
		}

		if (g.attr != '' || list == null) {
			warn(`section "${name}": ${g.text} ${fallback ? `cannot be spelled out for dnsmasq: ${fallback}` : 'works through xray only'}`);
			continue;
		}

		bad = 0;

		for (let d in list) {
			const n = plain_name(d);
			const ok = n != null ? geo_name(n) : null;

			if (n == null)
				skipped++;
			else if (ok != null)
				out.add(ok);
			else
				bad++;
		}

		geo_bad(warn, name, g, bad);
	}

	if (skipped)
		warn(`section "${name}": ${skipped} keyword/regexp rules ${fallback ? `cannot be spelled out for dnsmasq: ${fallback}` : 'work through xray only'}`);

	if (length(out.items) > KERNEL_DOMAINS_MAX) {
		warn(`section "${name}": ${length(out.items)} domains are too many for dnsmasq (at most ${KERNEL_DOMAINS_MAX}): ${fallback ?? 'they work through xray only'}`);
		return [];
	}

	return out.items;
}

function domain_covered(seen, name) {
	for (let p = name; p != null; p = match(p, /^[^.]+\.(.+)$/)?.[1])
		if (seen[p]) return true;
	return false;
}

// Direct DNS must keep working while Xray is down. Keep full: names separate:
// dnsmasq's /name/ also matches subdomains, which need an explicit exception.
function direct_dns_rules(routed, model, warn) {
	const domains = uset(), exact = uset();

	// The geo data is read only now when nothing before needed it (geo_memo).
	if (length(filter(routed, (r) => r.type == 'exclusion' && length(r.RL.sites ?? []))))
		geo_full(model);
	for (let r in routed) {
		if (r.type != 'exclusion') continue;
		let skipped = 0;
		const take = (d) => {
			const n = plain_name(d);
			if (n == null) skipped++;
			else (substr(d, 0, 5) == 'full:' ? exact : domains).add(lc(n));
		};
		for (let d in r.RL.domains)
			if (substr(d, 0, 4) != 'ext:') take(d);
		for (let g in r.RL.sites) {
			const list = model.geo?.domains?.[g.key];
			if (g.attr != '' || list == null || (g.count ?? 0) > KERNEL_DOMAINS_MAX) {
				warn(`section "${r.name}": ${g.text} needs running Xray; its Direct DNS cannot bypass it`);
				continue;
			}
			let bad = 0;
			for (let d in list) {
				const n = plain_name(d);
				if (n == null) skipped++;
				else if (geo_name(n) == null) bad++;
				else take(d);
			}
			geo_bad(warn, r.name, g, bad);
		}
		if (skipped)
			warn(`section "${r.name}": ${skipped} keyword/regexp Direct rules need running Xray`);
	}
	if (length(domains.items) + length(exact.items) > KERNEL_DOMAINS_MAX) {
		warn('too many Direct domains for dnsmasq; their DNS needs running Xray');
		return { domains: [], exact: [] };
	}
	return { domains: domains.items, exact: filter(exact.items, (n) => !domain_covered(domains.seen, n)) };
}


// A block section's domains for dnsmasq: it answers them itself (NXDOMAIN)
// with "local=" lines, so a blocked name fails at once instead of the device
// opening a connection that xray then drops (an ad held a page until the
// device gave up), and xray keeps no matcher of its own for them. dnsmasq
// adds "local=" lines one by one (its "server=" lines are compared with each
// other on load), so even a big ad category loads quickly; ~65 bytes each.
// Returns { names: [ spelled-out domains ], keep: [ domain rules xray still
// needs ], sites: [ categories xray still needs ] }: keyword/regexp rules,
// categories with an attribute or not spelled out, and categories that hold
// such rules besides their domains.
// The names of a geosite category for dnsmasq, all at once: the prefixes go
// with two plain replacements over the whole list and the case with one lc().
// A loop over a list of tens of thousands (ads) took seven times as long on
// the router. null when the list has anything but domain: and full: names.
function plain_names(list) {
	if (!length(list))
		return [];

	const text = replace(replace(`\n${join('\n', list)}`, '\ndomain:', '\n'), '\nfull:', '\n');

	if (index(text, ':') >= 0 || index(text, '\n\n') >= 0 || substr(text, -1) == '\n')
		return null;

	return split(lc(substr(text, 1)), '\n');
}

function block_for_dnsmasq(RL, model, name, warn) {
	const names = uset(), keep = [], sites = [];
	const spelled = {};
	// whole categories, as plain_names() gives them (a name in two of them
	// is in dnsmasq twice: it does not mind)
	const lists = [];

	if (model.ensure_geo && length(RL.sites ?? []))
		model.ensure_geo();

	for (let g in RL.sites) {
		const list = model.geo?.domains?.[g.key];

		if (g.attr != '' || list == null || (g.count ?? 0) > KERNEL_DOMAINS_MAX) {
			push(sites, g);
			continue;
		}

		const fast = plain_names(list);

		// The whole list in one pass; a bad character anywhere: one by one.
		if (fast && names_ok(fast)) {
			push(lists, fast);
			spelled[`ext:${split(g.key, ':')[0]}.dat:${split(g.key, ':')[1]}`] = true;
			continue;
		}

		let all = true, bad = 0;
		const seen = names.seen, items = names.items;

		for (let d in list) {
			let n = plain_name(d);

			if (n == null) {
				all = false;
				continue;
			}

			n = geo_name(n);

			if (n == null) {
				bad++;
				continue;
			}

			if (!seen[n]) {
				seen[n] = true;
				push(items, n);
			}
		}

		geo_bad(warn, name, g, bad);

		if (all)
			spelled[`ext:${split(g.key, ':')[0]}.dat:${split(g.key, ':')[1]}`] = true;
		else
			push(sites, g);
	}

	for (let d in RL.domains) {
		const n = plain_name(d);

		if (n != null)
			names.add(lc(n));
		else if (!spelled[d])
			push(keep, d);
	}

	let total = length(names.items);

	for (let l in lists)
		total += length(l);

	if (total > KERNEL_DOMAINS_MAX)
		return null;

	push(lists, names.items);

	return { lists: lists, count: total, keep: keep, sites: sites };
}

// dnsmasq lines that answer the names with NXDOMAIN (subdomains included).
function local_lines(names) {
	return name_lines(names, 'local=', '');
}

// Tag of a server: section and a hash of its outbound. It stays the same while
// the server does, whatever the order or the names in the subscription, so a
// new server list can be applied to running xray server by server.
function node_tag(section, ob, used) {
	const body = { ...ob };

	delete body.tag;

	const base = `n-${section}-${substr(list_key(sprintf('%J', body)), 0, 8)}`;
	let tag = base, k = 1;

	while (used[tag])
		tag = `${base}-${++k}`;

	used[tag] = true;

	return tag;
}

// Second-level public suffixes under country domains: example.co.uk, site.com.ru.
const SLD = [ 'ac', 'co', 'com', 'edu', 'gov', 'net', 'org', 'or', 'ne', 'go', 'mil', 'nom', 'ltd', 'plc', 'msk', 'spb' ];

// The registered domain of a server host: provider.com for nl1.provider.com.
function base_domain(host) {
	const l = split(host, '.');
	const n = length(l);

	if (n <= 2)
		return host;

	const take = (length(l[n - 1]) == 2 && index(SLD, l[n - 2]) >= 0) ? 3 : 2;

	return join('.', slice(l, n - take));
}

// Devices whose traffic Mayhem leaves alone: IPv4/IPv6 addresses or subnets
// and MAC addresses (settings.bypass).
function bypass_sets(S, warn) {
	const b4 = [], b6 = [], mac = [];

	for (let v in entries(S.bypass)) {
		v = lc(trim(v));

		if (match(v, /^([0-9a-f]{2}[:-]){5}[0-9a-f]{2}$/)) {
			uniq_push(mac, replace(v, /-/g, ':'));
			continue;
		}

		const r = norm_ip(v);

		if (r.error || r.geo)
			warn(`devices without Mayhem: "${v}" is not an address, subnet or MAC address, skipped`);
		else
			uniq_push(r.family == 4 ? b4 : b6, r.cidr);
	}

	return { bypass4: b4, bypass6: b6, bypass_mac: mac };
}

// Devices a section is limited to ("devices": MAC, address or subnet), or
// null for the whole network. xray matches by source address only: a MAC is
// taken as the device's address from the DHCP leases (R.leases); the kernel
// (tunnel sections) matches MACs itself.
function section_devices(sec, R, warn) {
	const list = entries(sec.devices);

	if (!length(list))
		return null;

	const d = { xray: [], mac: [], ip4: [], ip6: [] };

	for (let v in list) {
		v = lc(trim(v));

		if (match(v, /^([0-9a-f]{2}[:-]){5}[0-9a-f]{2}$/)) {
			v = replace(v, /-/g, ':');
			uniq_push(d.mac, v);

			if (R.leases?.[v])
				uniq_push(d.xray, R.leases[v]);
			else
				warn(`section "${sec['.name']}": device ${v} has no DHCP lease, only tunnels in kernel mode know it (fix its address under DHCP and DNS → Static leases)`);

			continue;
		}

		const r = norm_ip(v);

		if (r.error || r.geo)
			warn(`section "${sec['.name']}": "${v}" is not a device (MAC, address or subnet), skipped`);
		else {
			uniq_push(r.family == 4 ? d.ip4 : d.ip6, r.cidr);
			uniq_push(d.xray, r.cidr);
		}
	}

	return d;
}

function memlimit_mib(S, R) {
	const v = int_opt(S.memlimit, 0, 16, 4096);

	if (v)
		return v;

	const total = int_opt(R.mem_total_kb, 262144, 1, 0x7fffffff);

	const auto = int(total / 1024 / 4);

	return auto < 32 ? 32 : auto;
}

// How much garbage xray's heap may hold before it is collected, in percent
// of what is in use (Go's GOGC; its default is 100). Memory of closed
// connections goes back to the system only after a collection, and the heap
// is let grow to (100 + GOGC)% of what is in use: 50 keeps xray closer to what
// it really needs, for a little more CPU. settings.gogc: 10-400.
function gogc(S) {
	return int_opt(S.gogc, 50, 10, 400);
}

export function build(model) {
	const S = model.settings ?? {};
	const D = model.dns ?? {};
	const R = model.runtime ?? {};
	const st = { warnings: [], errors: [], sections: [] };
	const warn = (m) => push(st.warnings, m);

	BAD_NAMES_TOLD = {};
	const fail = (m) => push(st.errors, m);

	const mode = S.mode == 'global' ? 'global' : 'lists';
	const family_key = exists(FAMILY, S.ip_family) ? S.ip_family : 'prefer_ipv4';
	const F = FAMILY[family_key];
	const v6 = R.ipv6 !== false && family_key != 'ipv4_only';
	const fakedns = is_true(D.fakedns);
	// "By lists" sends to xray only what its rules route through a proxy:
	// domains of proxy sections get fake addresses (FakeDNS), which is how
	// the kernel tells their traffic apart, subnets of their rules are
	// matched in the kernel. Everything else stays in the kernel: xray keeps
	// no sessions (and no memory) for it.
	const capture_all = mode == 'global';
	const fake = fakedns || !capture_all;
	const log_level = index(LOG_LEVELS, S.log_level) >= 0 ? S.log_level : 'warning';

	// The first outbound takes traffic that no rule names and traffic routed
	// to a tag that does not exist (a server being replaced): it is dropped,
	// never sent direct by mistake.
	const outbounds = [
		{ tag: 'block', protocol: 'blackhole', settings: {} },
		{ tag: 'direct', protocol: 'freedom', settings: {}, streamSettings: { sockopt: { domainStrategy: F.freedom } } }
	];

	const sets = { block4: uset(), block6: uset(), direct4: uset(), direct6: uset(), direct_ports: uset() };
	const geo_pending = {};
	const geo_files = [];
	const lists_missing = [];

	const proxy_domains = uset();
	// Names whose traffic xray may send into a network tunnel (a proxy
	// section with a tunnel among its servers, a tunnel section through
	// xray): with FakeDNS xray needs a real address for them, see servers.
	const real_domains = uset();
	const block_domains = uset();
	const dns_block = [];			// lists of names dnsmasq refuses itself (block sections)
	const dns_redirect = is_true(D.hijack ?? '1');
	const excl_domains = uset();
	const px4 = uset(), px6 = uset();	// subnets that reach xray when only the lists are captured
	// What only nft.conf and dnsmasq.conf take (the subnets and domains of
	// the geo data among them): done in this order once it is known that
	// they are not in the net cache (geo_memo). Pushed by these helpers, with
	// what they need as arguments (not variables of the loop's body).
	const later = [];
	const subnets_later = (s4, s6, RL, ips4, ips6) => push(later, () => {
		rl_subnets(model, RL);
		s4.add_all(ips4);
		s4.add_all(RL.geo4);
		s6.add_all(ips6);
		s6.add_all(RL.geo6);
	});
	const block_later = (bd, RL, name) => push(later, () =>
		push(dns_block, ...(bd.lists ?? block_for_dnsmasq(RL, model, name, null).lists)));
	const tunnel_later = (t, RL, ips4, ips6, kd) => push(later, () => {
		rl_subnets(model, RL);
		t.ip4 = [ ...ips4, ...RL.geo4 ];
		t.ip6 = t.v6 ? [ ...ips6, ...RL.geo6 ] : [];
		t.domains = kd ?? kernel_domains(t.name, RL, model, () => null);
	});

	// IP rules of a section whose traffic goes through xray.
	const to_xray = (sn, RL) => {
		subnets_later(px4, px6, RL, RL.ip4, RL.ip6);

		if (!capture_all)
			for (let g in RL.geo_nosub)
				warn(`section "${sn}": ${g} has no subnets the kernel could match, it only works in global mode`);
	};
	const tun_domains4 = uset();		// tunnel sections without IPv6: no AAAA answers
	const tun_domains = uset();
	const xray_dns = [];		// { name, RL }: sections whose names dnsmasq sends to xray
	const sec_dns = [];		// sections with DNS servers of their own
	const tunnels = [];			// kernel-mode tunnel sections
	const tun_all = [];			// every tunnel section, for the watchdog
	const tun_rules = [];
	let tun_index = 0;
	const routed = [];			// sections the rest-into-a-kernel-tunnel mode must respect

	// Local SOCKS/HTTP ports that lead into a section.
	const local_inbounds = [];
	const local_rules = [];
	const local_ports = {};
	const RESERVED_PORTS = [ C.TPROXY_PORT, C.DNS_PORT, C.API_PORT, C.METRICS_PORT, C.HELPER_PORT ];

	const add_local = (sec, target) => {
		const sn = sec['.name'];

		if (sec.local_port == null || sec.local_port == '')
			return;

		const port = int_opt(sec.local_port, 0, 1024, 65535);

		if (!port || index(RESERVED_PORTS, port) >= 0) {
			warn(`section "${sn}": local port ${sec.local_port} cannot be used (1024-65535, not Mayhem's own ports)`);
			return;
		}

		if (local_ports[port]) {
			warn(`section "${sn}": local port ${port} is already used by section "${local_ports[port]}"`);
			return;
		}

		local_ports[port] = sn;

		const ib = {
			tag: `local-${sn}`,
			listen: v6 ? '::' : '0.0.0.0',
			port: port,
			protocol: 'mixed',
			settings: { auth: 'noauth', udp: true },
			sniffing: { enabled: true, destOverride: [ 'http', 'tls', 'quic' ], routeOnly: true }
		};

		if (sec.local_user && sec.local_pass) {
			ib.settings.auth = 'password';
			ib.settings.accounts = [ { user: sec.local_user, pass: sec.local_pass } ];
		}

		push(local_inbounds, ib);
		push(local_rules, { inboundTag: [ ib.tag ], ...target });
	};
	const server_hosts = [];		// DoH hosts
	const node_hosts = [];			// server hosts (or their domains)
	const block_rules = [];
	const section_rules = [];
	const proxy_targets = {};
	const iface_targets = {};		// tunnel sections: the rest of the traffic may go there
	const node_tags = [];
	const balancers = [];
	const overrides = [];
	const observe = [];
	let observed = 0;
	const state = { sections: {} };
	// The keys of the servers by tag (nodes.links.json): nodes.json, read
	// every few seconds, holds only has_link.
	const node_links = {};
	let first_proxy = null;

	// --- sections -----------------------------------------------------------

	for (let sec in model.sections ?? []) {
		const name = sec['.name'];
		const info = { name: name, type: sec.type ?? 'proxy', enabled: is_true(sec.enabled ?? '1'), ok: false };

		push(st.sections, info);

		if (!info.enabled)
			continue;

		if (!match(name ?? '', /^[A-Za-z0-9_]+$/)) {
			info.error = 'invalid section name';
			warn(`section "${name}": invalid name, skipped`);
			continue;
		}

		const RL = collect_rules(sec, model, warn, { pending: geo_pending, files: geo_files, lists_missing: lists_missing });
		const domains = RL.domains, ips4 = RL.ip4, ips6 = RL.ip6;
		let rule_domains = domains;
		// What the kernel tunnel for the rest of the traffic must keep out
		// of it (routed).
		let kernel_rl = RL;

		// "Who": the whole network, or some devices (proxy and tunnel
		// sections). scope goes into the section's xray rules; null when
		// none of its devices has an address xray could match.
		let dev = section_devices(sec, R, warn);

		if (dev && info.type != 'proxy' && info.type != 'interface') {
			warn(`section "${name}": only proxy and tunnel sections can be limited to devices, it applies to the whole network`);
			dev = null;
		}

		const scope = !dev ? {} : length(dev.xray) ? { source: dev.xray } : null;

		if (dev)
			info.devices = length(dev.mac) + length(dev.ip4) + length(dev.ip6);

		// DNS servers of the section's own ("dns"); none: the global ones.
		const own_dns = [];

		for (let x in entries(sec.dns)) {
			const r = dns_server(x);

			if (r.error)
				warn(`section "${name}": DNS: ${r.error}`);
			else {
				push(own_dns, r);

				if (!is_ip(r.host))
					uniq_push(server_hosts, `full:${r.host}`);
			}
		}

		// Names of a section with DNS servers of its own are asked there (a
		// direct section's too, so dnsmasq sends them to xray). Not for
		// proxy sections with FakeDNS: the server resolves their names.
		const add_dns = (target) => {
			if (!length(own_dns) || !length(domains))
				return;

			if (info.type == 'block')
				warn(`section "${name}": blocked names need no DNS server, its own is not used`);
			else if (info.type == 'proxy' && fake)
				warn(`section "${name}": with FakeDNS the proxy server resolves the names, the section's own DNS is not used`);
			else {
				push(sec_dns, { name: name, servers: own_dns, domains: domains, target: target, v4: info.type == 'interface' && !state.sections[name]?.v6 });

				if (info.type == 'exclusion')
					push(xray_dns, { name: name, RL: RL, type: info.type });
			}
		};

		let target;

		switch (info.type) {
		case 'proxy':
			// No servers of its own: the active server of the server list.
			if (sec.use_pool) {
				target = proxy_targets.pool;

				if (!target) {
					info.error = 'the server list has no servers';
					warn(`section "${name}": the server list has no working servers, section skipped`);
					continue;
				}

				state.sections[name] = { type: 'proxy', pool: true };
				proxy_targets[name] = target;
				add_local(sec, target);
				proxy_domains.add_all(domains);

				if (length(filter(state.sections.pool?.nodes ?? [], (n) => n.iface != null)))
					real_domains.add_all(domains);
				to_xray(name, RL);
				push(xray_dns, { name: name, RL: RL, type: info.type });
				break;
			}

			let nodes;

			try {
				nodes = collect_nodes(sec, model, warn);
			}
			catch (e) {
				info.error = e.message;
				warn(`section "${name}": ${e.message}; section skipped`);
				continue;
			}

			if (!length(nodes)) {
				info.error = 'no servers';
				warn(sec.pool ? 'the server list is empty: add a server or a subscription'
					: `section "${name}": no servers (links or subscription nodes), skipped`);
				continue;
			}

			if (length(nodes) > C.MAX_NODES) {
				warn(`section "${name}": ${length(nodes)} servers, only the first ${C.MAX_NODES} are used`);
				nodes = slice(nodes, 0, C.MAX_NODES);
			}

			// The tags first: a server running xray refused (refused.json,
			// written by live.uc and xray-run) is left out before the mode of
			// the section is known. The others keep the tags they run with.
			const used = {};
			const refused = model.runtime?.refused ?? {};

			for (let nd in nodes) {
				apply_sockopt(nd.outbound, F.sockopt);
				apply_mux(nd.outbound, S);
				nd.outbound.tag = node_tag(name, nd.outbound, used);
			}

			nodes = filter(nodes, (nd) => {
				const r = refused[nd.outbound.tag];

				if (type(r) != 'object')
					return true;

				warn(`server "${nd.name ?? r.name ?? nd.outbound.tag}": xray refused it (${r.error ?? 'unknown error'}); skipped`);

				return false;
			});

			if (!length(nodes)) {
				info.error = 'no servers';
				warn(`section "${name}": xray refused every server, skipped`);
				continue;
			}

			const smode = index([ 'manual', 'fallback' ], sec.select) >= 0 ? sec.select : 'auto';
			const sinfo = { type: 'proxy', mode: length(nodes) > 1 ? smode : 'single', nodes: [] };

			for (let i = 0; i < length(nodes); i++) {
				const ob = nodes[i].outbound;
				const host = outbound_host(ob);

				push(outbounds, ob);
				push(node_tags, ob.tag);

				// In "everything through proxy" mode a new server of the same
				// provider must resolve the same way without a restart: the
				// whole domain of the provider goes to the domestic DNS.
				if (host && !is_ip(host))
					uniq_push(node_hosts, mode == 'global' ? `domain:${base_domain(host)}` : `full:${host}`);

				push(sinfo.nodes, {
					tag: ob.tag,
					name: nodes[i].name,
					protocol: nodes[i].iface ? 'interface' : ob.protocol,
					address: host,
					port: outbound_port(ob),
					udp: outbound_udp(ob),
					source: nodes[i].source,
					iface: nodes[i].iface,
					tproto: nodes[i].tproto,
					device: nodes[i].device,
					orig: nodes[i].orig,
					// the key itself (nodes.links.json) and its UCI section:
					// LuCI edits it in place
					has_link: nodes[i].link != null,
					usec: nodes[i].usec
				});

				if (nodes[i].link != null)
					node_links[ob.tag] = nodes[i].link;
			}

			// Even one server goes through a balancer: the routing does not
			// name servers, so they can change in running xray.
			if (length(nodes) == 1) {
				push(balancers, { tag: `bal-${name}`, selector: [ `n-${name}-` ], strategy: { type: 'random' } });
				target = { balancerTag: `bal-${name}` };
				info.node = sinfo.nodes[0].name;
			}
			else {
				const bal = `bal-${name}`;
				// A tunnel is also found by its interface: renaming it keeps the choice.
				const byname = (n) => filter(sinfo.nodes, (x) => x.name == n)[0] ??
					filter(sinfo.nodes, (x) => (x.iface != null && x.iface == n) || (x.orig != null && x.orig == n))[0];
				let pick = null;

				if (smode == 'manual') {
					pick = byname(sec.selected);

					if (sec.selected && !pick)
						warn(`section "${name}": selected server "${sec.selected}" is gone, using the first one`);

					pick ??= sinfo.nodes[0];
					sinfo.selected = pick.tag;
				}
				// A fallback chain: server 1, while it works; then server 2...
				// The scheduler (fallback.uc) moves the choice along the
				// chain; here it starts with the server it chose last, if that
				// is still in the chain, or with the first.
				else if (smode == 'fallback') {
					const ch = fallback_chain(name, sec, sinfo, byname, warn);
					const now = R.fallback?.[name];

					pick = filter(sinfo.nodes, (n) => n.tag == (index(ch.chain, now) >= 0 ? now : ch.chain[0]))[0];
					sinfo.chain = ch.chain;

					if (ch.units)
						sinfo.units = ch.units;

					if (ch.items)
						sinfo.items = ch.items;

					sinfo.selected = pick.tag;
				}
				else if (sec.override) {
					pick = byname(sec.override);

					if (pick)
						sinfo.override = pick.tag;
					else
						warn(`section "${name}": pinned server "${sec.override}" is gone, back to automatic choice`);
				}

				// A fallback tag makes xray require the observatory, which only
				// watches automatic sections. A manual section gets its server
				// through the override that is applied before traffic is let in.
				const watched = smode != 'manual';
				const balancer = {
					tag: bal,
					selector: [ `n-${name}-` ],
					strategy: { type: watched ? 'leastPing' : 'random' }
				};

				// The fallback (no server checked yet, or none answers) is a
				// copy of the pinned or first server under a tag of its own:
				// the balancer stays the same when the servers change.
				if (watched) {
					const src = filter(outbounds, (o) => o.tag == (pick ?? sinfo.nodes[0]).tag)[0];

					push(outbounds, { ...copy(src), tag: `f-${name}` });
					balancer.fallbackTag = `f-${name}`;
				}

				push(balancers, balancer);

				if (pick)
					push(overrides, `${bal} ${pick.tag}`);

				if (watched) {
					push(observe, `n-${name}-`);
					observed += length(nodes);
				}

				sinfo.balancer = bal;
				target = { balancerTag: bal };
				info.node = `${length(nodes)} servers`;
			}

			if (sec.pool)
				sinfo.subs = sub_rule_state(sec, sinfo);

			state.sections[name] = sinfo;
			proxy_targets[name] = target;
			first_proxy ??= name;
			add_local(sec, target);

			proxy_domains.add_all(domains);

			if (length(filter(nodes, (n) => n.source == 'interface')))
				real_domains.add_all(domains);
			to_xray(name, RL);
			push(xray_dns, { name: name, RL: RL, type: info.type });
			break;

		case 'exclusion':
			target = { outboundTag: 'direct' };
			state.sections[name] = { type: 'exclusion' };

			excl_domains.add_all(domains);

			subnets_later(sets.direct4, sets.direct6, RL, ips4, ips6);

			// Ports: everything to them goes direct, whatever the address; the
			// domains and addresses of the section go direct on any port.
			const ports = [];

			for (let v in entries(sec.ports)) {
				const m = match(trim(v), /^([0-9]{1,5})(-([0-9]{1,5}))?$/);

				if (!m || int(m[1]) < 1 || int(m[1]) > 65535 || (m[3] != null && (int(m[3]) <= int(m[1]) || int(m[3]) > 65535)))
					warn(`section "${name}": "${v}" is not a port or a range of ports, skipped`);
				else
					uniq_push(ports, m[3] != null ? `${int(m[1])}-${int(m[3])}` : `${int(m[1])}`);
			}

			if (length(ports)) {
				sets.direct_ports.add_all(ports);
				push(section_rules, { port: join(',', ports), outboundTag: 'direct' });
			}
			break;

		case 'block':
			target = { outboundTag: 'block' };
			state.sections[name] = { type: 'block' };

			// Spelled-out domains are refused by dnsmasq (DNS of the network
			// redirected to it); xray keeps only what dnsmasq cannot match.
			// The names themselves only for dnsmasq.conf (geo_memo).
			const bd = dns_redirect ? geo_memo(model, `block:${name}`, warn, (w) => block_for_dnsmasq(RL, model, name, w),
				(r) => r ? { count: r.count, keep: r.keep, sites: r.sites } : null) : null;

			if (bd) {
				block_later(bd, RL, name);
				rule_domains = bd.keep;
				state.sections[name].dnsmasq = bd.count;
				push(xray_dns, { name: name, RL: { ...RL, domains: bd.keep, sites: bd.sites }, type: info.type });
				// dnsmasq answers these names itself and never gets an
				// address for them: in nftset= lines they filled no set, and
				// spelling out an ad category for them took most of a reload.
				kernel_rl = { ...RL, domains: bd.keep, sites: bd.sites };
			}
			else
				push(xray_dns, { name: name, RL: RL, type: info.type });

			block_domains.add_all(rule_domains);

			subnets_later(sets.block4, sets.block6, RL, ips4, ips6);
			break;

		case 'interface':
			const iface = sec.interface;

			if (!match(iface ?? '', /^[A-Za-z0-9_.-]+$/)) {
				info.error = 'no interface';
				warn(`section "${name}": no network interface chosen, skipped`);
				continue;
			}

			const inf = iface_info(model, iface);
			let kernel = (sec.route_mode ?? 'kernel') != 'xray';

			// Past the marks and tables of kernel mode the section works
			// through xray, as a whole: decided before anything of it is
			// added (the DNS, the domains of the tunnels, the outbound), or
			// it was half in kernel mode with no rules.
			if (kernel && tun_index >= C.TUN_MAX) {
				kernel = false;
				warn(`section "${name}": at most ${C.TUN_MAX} tunnel sections can work in kernel mode, this one works through Xray`);
			}

			const tag = `i-${name}-0`;
			const bal = `bal-${name}`;
			const tv6 = v6 && inf.v6;

			// The balancer has one member; the tunnel watchdog points it at
			// "direct" while the tunnel is down.
			push(outbounds, iface_outbound(tag, inf.device, tv6 ? F.sockopt : 'ForceIPv4'));
			push(balancers, { tag: bal, selector: [ `i-${name}-` ], strategy: { type: 'random' } });
			target = { balancerTag: bal };
			iface_targets[name] = target;

			const tinfo = {
				type: 'interface', mode: kernel ? 'kernel' : 'xray', interface: iface, device: inf.device,
				balancer: bal, v6: tv6, nodes: [ { tag: tag, name: iface, protocol: 'interface' } ]
			};

			if (!inf.up)
				warn(`section "${name}": interface ${iface} is down, its traffic goes direct until it is up`);

			const tline = { name: name, device: inf.device, mark: '-', table: '-', v6: tv6 };

			push(tun_all, tline);
			push(xray_dns, { name: name, RL: RL, type: info.type, kernel: kernel });

			if (kernel)
				(tv6 ? tun_domains : tun_domains4).add_all(domains);
			else if (fake) {
				proxy_domains.add_all(domains);
				real_domains.add_all(domains);
				to_xray(name, RL);
			}
			else
				(tv6 ? tun_domains : tun_domains4).add_all(domains);

			if (kernel) {
				tun_index++;

				// Its subnets and domains only for nft.conf and dnsmasq.conf;
				// the warnings of the domains now (geo_memo).
				const kd = geo_memo(model, `kernel:${name}`, warn, (w) => kernel_domains(name, RL, model, w), (r) => null);
				const t = {
					name: name, index: tun_index, device: inf.device, v6: tv6,
					ip4: [], ip6: [], domains: [], src: dev
				};

				tunnel_later(t, RL, ips4, ips6, kd);

				push(tunnels, t);
				tinfo.mark = tline.mark = tun_mark(t.index);
				tinfo.table = tline.table = C.TUN_TABLE + t.index;

				// Kernel sections come first: same order in xray, which
				// catches what the DNS path missed (by SNI).
				if (length(domains) && scope)
					push(tun_rules, { domain: domains, ...scope, ...target });

				const tips = [ ...ips4, ...ips6, ...RL.geoip ];

				if (length(tips) && scope)
					push(tun_rules, { ip: tips, ...scope, ...target });

				state.sections[name] = tinfo;
				info.node = `${iface} (kernel)`;
				add_dns(target);
				info.ok = true;
				add_local(sec, target);
				continue;
			}

			state.sections[name] = tinfo;
			info.node = `${iface} (xray)`;
			add_local(sec, target);
			break;

		default:
			info.error = `unknown type "${info.type}"`;
			warn(`section "${name}": unknown type "${info.type}", skipped`);
			continue;
		}

		add_dns(target);

		const list = info.type == 'block' ? block_rules : section_rules;

		if (scope == null)
			warn(`section "${name}": none of its devices has an address yet, its rules wait for one`);

		if (length(rule_domains) && scope)
			push(list, { domain: rule_domains, ...scope, ...target });

		// Subnets of a direct or block section stay out of xray in the
		// kernel (sets direct4/block4), so tproxy traffic to them never
		// reaches it: a geoip category there would be a matcher in xray's
		// memory for nothing (geoip:ru is 25 thousand subnets). Except in
		// global mode with FakeDNS, where xray resolves a domain to match
		// IP rules (IPOnDemand), and categories the kernel has no subnets of.
		const kernel_ips = (info.type == 'exclusion' || info.type == 'block') && !(fake && mode == 'global');
		const ips = [ ...ips4, ...ips6, ...(kernel_ips ? RL.geoip_xray : RL.geoip) ];

		if (length(ips) && scope)
			push(list, { ip: ips, ...scope, ...target });

		push(routed, { type: info.type, name: name, RL: kernel_rl });
		info.ok = true;
	}

	// --- default route ------------------------------------------------------

	// The default section: the rest of the traffic in "everything through
	// proxy" mode, remote DNS and downloads go through its active server.
	// It is the server list. Only without one (a configuration that never
	// had it) settings.default_section, or the first section that works.
	const first_iface = keys(iface_targets)[0];
	const want = S.default_section;
	const default_name = proxy_targets.pool ? 'pool'
		: (want && (proxy_targets[want] || iface_targets[want])) ? want : (first_proxy ?? first_iface);

	const default_target = default_name ? (proxy_targets[default_name] ?? iface_targets[default_name]) : null;
	let final_target = { outboundTag: 'direct' };

	if (mode == 'global') {
		if (default_target)
			final_target = default_target;
		else
			fail('the rest of the traffic needs a server: add one or a subscription on the Server list page, or turn "Global mode" off');
	}

	// A tunnel chosen by hand among the servers of the main section takes
	// the rest of the traffic in the kernel as well: xray then carries only
	// what the rules send to it, and keeps far less memory. The watchdog
	// sets its route and leaves the balancer (and the choice) alone.
	if (mode == 'global' && default_name && !iface_targets[default_name]) {
		const ds = state.sections[default_name];
		const pick = ds?.selected ?? ds?.override;
		const n = pick ? filter(ds.nodes ?? [], (x) => x.tag == pick)[0] : null;

		if (n?.iface && R.dnsmasq_nftset === false)
			warn(`tunnel ${n.iface} carries the rest of the traffic through xray; with dnsmasq-full it would go in the kernel and xray would need far less memory`);
		else if (n?.iface) {
			const inf = iface_info(model, n.iface);

			if (++tun_index > C.TUN_MAX)
				warn(`tunnel ${n.iface}: at most ${C.TUN_MAX} tunnels can work in kernel mode, it works through xray`);
			else {
				const t = { name: default_name, index: tun_index, device: inf.device, v6: v6 && inf.v6, ip4: [], ip6: [], domains: [] };

				push(tunnels, t);
				push(tun_all, { name: default_name, device: inf.device, mark: tun_mark(t.index), table: C.TUN_TABLE + t.index, v6: t.v6, keep_bal: true });
				ds.kernel = n.iface;
			}
		}
	}

	// Without nftset support in dnsmasq, kernel sections only get the
	// subnets from their rules; domains go through xray.
	const nftset = length(tunnels) && R.dnsmasq_nftset !== false;

	if (length(tunnels) && !nftset)
		warn('kernel mode needs dnsmasq-full (nftset support): domains of tunnel sections go through xray until it is installed');

	// The main section is a tunnel in kernel mode: the rest of the traffic
	// goes into it in the kernel, past xray. Proxy sections still reach xray
	// and exclusions stay out by subnets and by the addresses of their
	// domains (dnsmasq), which is why it needs dnsmasq-full.
	let kdef = null;
	const kdef_tun = mode == 'global' ? filter(tunnels, (t) => t.name == default_name)[0] : null;

	// VPN endpoints bypass the interception together with local networks.
	// Literal addresses work in the kernel immediately; dnsmasq fills the
	// dynamic sets for names, using real DNS answers rather than FakeDNS.
	const endpoint4 = [], endpoint6 = [], endpoint_domains = [];
	const endpoint = (host) => {
		if (!is_true(S.exclude_local ?? '1') || type(host) != 'string' || host == '') return;
		host = replace(replace(host, /^\[/, ''), /\]$/, '');
		if (is_ip(host))
			uniq_push(index(host, ':') >= 0 ? endpoint6 : endpoint4, host);
		else {
			const d = norm_domain(`full:${host}`);
			if (d.value && substr(d.value, 0, 5) == 'full:')
				uniq_push(endpoint_domains, substr(d.value, 5));
		}
	};
	for (let ob in outbounds) {
		endpoint(outbound_host(ob));
		const xh = ob.streamSettings?.xhttpSettings ?? ob.streamSettings?.splithttpSettings;
		endpoint(xh?.extra?.downloadSettings?.address ?? xh?.downloadSettings?.address);
		if (ob.protocol == 'wireguard')
			for (let p in ob.settings?.peers ?? []) {
				const m = match(p.endpoint ?? '', /^(\[[^]]+\]|[^:]+):[0-9]+$/);
				if (m) endpoint(m[1]);
			}
	}
	for (let inf in values(R.ifaces ?? {}))
		for (let host in inf.endpoints ?? []) endpoint(host);
	if (length(endpoint_domains) && R.dnsmasq_nftset === false)
		warn('bypassing VPN server domains in the kernel needs dnsmasq-full (nftset support)');

	// reconnect_epoch: a server chosen by hand (the dashboard), in RAM
	const path_key = sprintf('%J', [ default_name, kdef_tun?.device ?? null, R.reconnect_epoch ?? '0' ]);
	const previous_path = R.flow_path;
	const previous_gen = int_opt(previous_path?.generation, 0, 1, 3);
	const path_generation = previous_gen
		? (previous_path.key == path_key ? previous_gen : previous_gen % 3 + 1)
		: (kdef_tun && nftset ? 2 + (tun_mark(kdef_tun.index) & 1) : 1);
	state.flow_path = { key: path_key, generation: path_generation };

	const NC = model.net_cache;
	const net_slot = kdef_tun && nftset ? `k-${replace(kdef_tun.device ?? kdef_tun.name, /[^A-Za-z0-9_.@-]/g, '_')}` : 'x';
	const net_key = NC ? NC.base + sprintf('%J', {
		tunnels: map(tunnels, (t) => [ t.name, t.index, t.device, t.v6, t.mark ?? null ]),
		kdef: kdef_tun?.name, nftset: nftset ? true : false, default: default_name,
		endpoints: [ endpoint4, endpoint6, endpoint_domains ],
		local_ports: sort(map(keys(local_ports), (p) => int(p)))
	}) : null;
	const net_entry = NC ? NC.get(net_slot) : null;
	const net_hit = net_entry != null && net_entry.key == net_key ? net_entry : null;

	if (!net_hit) {
		if (model.ensure_geo)
			model.ensure_geo();
		if (model.ensure_lists)
			model.ensure_lists();

		for (let f in later)
			f();
	}
	// The warnings of what a hit skips come with the entry.
	const net_warns = [];
	const nwarn = (m) => {
		push(net_warns, m);
		warn(m);
	};

	for (let w in net_hit?.warnings ?? [])
		warn(w);

	if (kdef_tun && !nftset)
		warn(`the rest of the traffic goes into "${default_name}" through xray until dnsmasq-full is installed`);
	else if (kdef_tun) {
		const px4 = uset(), px6 = uset(), pxd = uset(), dird = uset(), blkd = uset();
		const into = `they go into "${default_name}"`;

		for (let r in (net_hit ? [] : routed)) {
			const toxray = r.type == 'proxy' || r.type == 'interface';

			if (toxray) {
				rl_subnets(model, r.RL);
				px4.add_all(r.RL.ip4);
				px4.add_all(r.RL.geo4);
				px6.add_all(r.RL.ip6);
				px6.add_all(r.RL.geo6);
			}

			// FakeDNS answers proxy domains with its own addresses: the
			// pool is sent to xray as a whole.
			if (toxray && fake)
				continue;

			const doms = kernel_domains(r.name, r.RL, model, nwarn,
				r.type == 'block' ? `they are not blocked, ${into}` : into);

			(toxray ? pxd : r.type == 'block' ? blkd : dird).add_all(doms);
		}

		kdef = {
			name: default_name, mark: kdef_tun.mark ?? tun_mark(kdef_tun.index), v6: kdef_tun.v6,
			px4: px4.items, px6: px6.items, pxd: pxd.items, dird: dird.items, blkd: blkd.items,
			torrent: is_true(S.torrent_direct ?? '0'), no_quic: is_true(S.block_quic ?? '0')
		};
	}

	// Global mode with the rest through xray: dnsmasq puts the addresses of
	// excluded domains into one set and those of every other domain into
	// another, and an address only in the first goes direct in the kernel,
	// past xray (UDP included). An address an excluded site shares with
	// another one (a CDN) still goes to xray, which tells them apart by name.
	const direct_dns = is_true(S.killswitch ?? '0') ? direct_dns_rules(routed, model, warn) : { domains: [], exact: [] };
	const direct_names = [ ...direct_dns.domains, ...direct_dns.exact ];
	const direct_suffix = {}, direct_exact = {};
	for (let n in direct_dns.domains) direct_suffix[n] = true;
	for (let n in direct_dns.exact) direct_exact[n] = true;
	const direct_match = (n) => direct_exact[n] || domain_covered(direct_suffix, n);
	let gdir = null;

	if (length(direct_names) && R.dnsmasq_nftset === false)
		warn('Direct domains need dnsmasq-full to bypass stopped Xray; their DNS still goes direct');
	if (length(direct_names) && R.dnsmasq_nftset !== false)
		gdir = direct_names;
	else if (mode == 'global' && !kdef && R.dnsmasq_nftset !== false && !net_hit) {
		const d = uset();

		for (let r in routed)
			if (r.type == 'exclusion')
				d.add_all(kernel_domains(r.name, r.RL, model, nwarn, 'they go direct through xray'));

		if (length(d.items))
			gdir = d.items;
	}

	// --- DNS ----------------------------------------------------------------

	if (length(R.dnsmasq_servers ?? []))
		warn(`dnsmasq also asks the DNS servers of its own settings (${join(', ', R.dnsmasq_servers)}): proxied sites may get their real address from them and go direct; remove them under Network → DHCP and DNS → Forwards`);

	const domestic = [];
	const remote = [];

	// The router's own address would send the queries back to dnsmasq and
	// xray: it stands for the servers the router got from the provider.
	const own = [ '127.0.0.1', '::1', 'localhost', ...(R.router_ips ?? []) ];

	// The domestic DNS is plain UDP, an address: its own name would have to
	// be resolved by itself (xray refuses a DoH server that "tries to resolve
	// itself"), and with DoH or TCP the split below would be off and every
	// query of the network would go through xray. Encrypted DNS is for the
	// remote servers.
	for (let s in entries(D.domestic)) {
		const r = dns_server(s);

		if (r.error)
			warn(`domestic DNS: ${r.error}`);
		else if (!is_ip(r.address))
			warn(`domestic DNS "${s}" is skipped: only plain UDP servers (an address) work as the domestic DNS; DoH, TCP and DoQ are for the remote DNS`);
		else if (index(own, r.host) < 0)
			push(domestic, r);
	}

	// Servers the user gave (what is left of them), not the fallback below.
	const user_domestic = length(domestic);

	if (!length(domestic)) {
		for (let ip in R.wan_dns ?? [])
			if (is_ip(ip) && !match(ip, /^(127\.|::1$)/))
				push(domestic, { address: ip, host: ip });

		if (!length(domestic)) {
			warn('no DNS servers received from the provider, using the public fallback');
			// The scheduler applies the provider's servers when they come.
			st.isp_dns_fallback = true;

			for (let ip in C.FALLBACK_DOMESTIC_DNS)
				push(domestic, { address: ip, host: ip });
		}
	}

	for (let s in length(entries(D.remote)) ? entries(D.remote) : C.DEFAULT_REMOTE_DNS) {
		const r = dns_server(s);

		if (r.error)
			warn(`remote DNS: ${r.error}`);
		else
			push(remote, r);
	}

	if (!length(remote))
		for (let s in C.DEFAULT_REMOTE_DNS)
			push(remote, dns_server(s));

	// The domestic DNS answers for direct traffic, the remote one for what
	// goes through the proxy: one server in both lists blurs that.
	if (user_domestic)
		for (let d in domestic)
			for (let r in remote)
				if (d.host == r.host) {
					warn(`the DNS server ${d.host} is in both the domestic and the remote lists: use different servers`);
					break;
				}

	// DoH hostnames must be resolved without the DoH server itself.
	for (let r in [ ...remote, ...domestic ])
		if (!is_ip(r.host))
			uniq_push(server_hosts, `full:${r.host}`);

	const ns = (srv, extra) => {
		const o = { address: srv.address };

		if (srv.port)
			o.port = srv.port;

		for (let k in extra)
			o[k] = extra[k];

		return o;
	};

	// By lists, dnsmasq asks xray only about the names of the rules and the
	// provider (or the plain domestic servers) about everything else: most
	// queries of the network never reach xray, which kept a session (~30 KB,
	// a few goroutines, 0.6 ms of CPU on x86) for each, and ordinary sites
	// resolve even while xray restarts. Not possible with rules dnsmasq
	// cannot match (keyword:, some regexp:): then every query goes through
	// xray, as in "everything through the proxy".
	let split = null;
	let split_why = null;
	let upstream = null;		// dnsmasq lines for the rest, null = the provider's

	if (mode == 'lists') {
		if (user_domestic) {
			upstream = '';

			for (let d in domestic)
				upstream += `server=${d.address}${d.port ? `#${d.port}` : ''}\n`;
		}

		const r = dns_names(xray_dns, model, warn);

		if (r.why)
			split_why = r.why;
		else
			split = r.names;
	}

	// FakeDNS with a list of domains answers the network; xray's own lookups
	// skip it, and disableFallbackIfMatch keeps them from the other servers:
	// "empty response". A proxy server resolves the name itself, a tunnel
	// does not: xray sends into it an address (freedom), and the names that
	// may go there got "failed to resolve ip" and timed out by name while
	// the address worked. Their real addresses come from the remote DNS,
	// right after FakeDNS: the network still gets fake ones.
	const real_servers = () => length(real_domains.items)
		? map(remote, (r) => ns(r, { domains: real_domains.items, skipFallback: true }))
		: [];

	const servers = [];
	const host_rules = [ ...server_hosts, ...node_hosts, ...map(endpoint_domains, (h) => `full:${h}`) ];

	if (length(host_rules))
		for (let d in domestic)
			push(servers, ns(d, { domains: host_rules, skipFallback: true }));

	// Sections with DNS servers of their own: asked first for the names of the
	// section, through the section itself (the tag routes the queries), with
	// real addresses; no AAAA for a tunnel without IPv6.
	for (let sd in sec_dns)
		for (let r in sd.servers)
			push(servers, ns(r, { domains: sd.domains, skipFallback: true, tag: `dns-sec-${sd.name}`, ...(sd.v4 ? { queryStrategy: 'UseIPv4' } : {}) }));

	if (mode == 'lists') {
		// Fake addresses need no remote server: the proxy resolves the
		// domain on its side. Each DNS server with domains is a matcher of
		// its own in xray's memory, so there are as few as possible.
		// With dnsmasq sending only the names of the rules, every query
		// that reaches xray gets a fake address: no list of domains here.
		// It comes after the servers with domains (tunnels) and before the
		// domestic one, which xray's own lookups use (they skip FakeDNS).
		const fake_all = fake && split != null;

		if (fake && !fake_all) {
			const fdoms = !capture_all ? [ ...proxy_domains.items, ...block_domains.items ] : proxy_domains.items;

			if (length(fdoms))
				push(servers, { address: 'fakedns', domains: fdoms, skipFallback: true });

			push(servers, ...real_servers());
		}
		else if (!fake && length(proxy_domains.items))
			for (let r in remote)
				push(servers, ns(r, { domains: proxy_domains.items, skipFallback: true }));

		// Tunnel sections: real addresses (dnsmasq puts them into the
		// kernel sets), no IPv6 answers when the tunnel has no IPv6.
		if (length(tun_domains4.items))
			for (let r in remote)
				push(servers, ns(r, { domains: tun_domains4.items, skipFallback: true, queryStrategy: 'UseIPv4' }));

		if (length(tun_domains.items))
			for (let r in remote)
				push(servers, ns(r, { domains: tun_domains.items, skipFallback: true }));

		if (fake_all)
			push(servers, { address: 'fakedns' });

		for (let d in domestic)
			push(servers, ns(d));
	}
	else {
		if (length(excl_domains.items))
			for (let d in domestic)
				push(servers, ns(d, { domains: excl_domains.items, skipFallback: true }));

		if (length(tun_domains4.items))
			for (let r in remote)
				push(servers, ns(r, { domains: tun_domains4.items, skipFallback: true, queryStrategy: 'UseIPv4' }));

		// The rest into a kernel tunnel needs real addresses: FakeDNS only
		// for proxy domains, whose fake addresses go to xray.
		if (fake && kdef) {
			if (length(proxy_domains.items))
				push(servers, { address: 'fakedns', domains: proxy_domains.items, skipFallback: true });

			push(servers, ...real_servers());
		}
		else if (fake)
			push(servers, { address: 'fakedns' });

		for (let r in remote)
			push(servers, ns(r));
	}

	// When the remote DNS stops answering and the kill switch is off,
	// dnsmasq sends the names that need it to the provider instead
	// (health.uc, "dns.degraded"): dns_fallback replaces dns_xray then.
	// Names answered with fake addresses need no remote server and stay
	// with xray, so proxied sites keep going through the proxy. null: the
	// remote DNS is not used, or its names cannot be told apart.
	const remote_addrs = map(remote, (r) => r.address);
	const remote_used = length(filter(servers, (x) => index(remote_addrs, x.address) >= 0)) > 0;
	const isp = upstream ?? '@ISP@\n';
	let dns_fallback = null;

	if (remote_used) {
		if (mode == 'lists' && split != null) {
			// Real addresses come from the remote DNS: tunnels in kernel
			// mode, and everything routed through xray without FakeDNS.
			const remote_named = (x) => (x.type == 'interface' && x.kernel) || (!fake && (x.type == 'proxy' || x.type == 'interface'));
			const keep = dns_names(filter(xray_dns, (x) => !remote_named(x)), model, warn);

			dns_fallback = isp + (keep.names ? server_lines(filter(keep.names, (h) => index(endpoint_domains, h) < 0), `127.0.0.1#${C.DNS_PORT}`) : '');
		}
		else if (!fake)
			dns_fallback = isp;
	}

	// All at once: the remote servers race and the first good answer counts.
	// Only safe in "everything through the proxy" without FakeDNS: there the
	// servers without domains are the remote ones alone. Elsewhere xray would
	// also ask the provider's DNS (or FakeDNS) in the same race, and the
	// provider would see the names of proxied sites (the generator warns).
	// Off by default: the servers are asked one after another (fallback).
	const parallel_safe = mode == 'global' && !fake;
	let parallel = false;

	if (is_true(D.parallel ?? '0')) {
		parallel = true;

		if (!parallel_safe)
			warn('parallel DNS queries: the provider\'s DNS gets the names of proxied sites too (they are asked together); without that leak only when all traffic goes through the proxy without FakeDNS');
	}

	// Address for non-A/AAAA queries that the DNS outbound passes through.
	const plain = filter(domestic, (d) => is_ip(d.address))[0] ??
		{ address: C.FALLBACK_DOMESTIC_DNS[0] };

	push(outbounds, {
		tag: 'dns-out',
		protocol: 'dns',
		settings: {
			address: plain.address,
			port: plain.port ?? 53,
			userLevel: DNS_LEVEL,
			rules: [
				{ action: 'hijack', qType: '1,28' },
				{ action: 'return', qType: '65', rCode: 0 },
				{ action: 'direct' }
			]
		}
	});

	// --- routing ------------------------------------------------------------

	// Local SOCKS helper: user "<node tag>" goes through that server, user
	// "sec-<section>" through the section. Used for URL tests and for
	// downloading subscriptions through a section.
	const helper_accounts = [];
	const rules = [];

	for (let sn in [ ...keys(proxy_targets), ...keys(iface_targets) ]) {
		push(helper_accounts, { user: `sec-${sn}`, pass: C.HELPER_PASS });
		push(rules, { inboundTag: [ 'helper-in' ], user: [ `sec-${sn}` ], ...(proxy_targets[sn] ?? iface_targets[sn]) });
	}

	// Users of single servers come last, each rule with a tag: when the servers
	// change, these rules are replaced in running xray.
	const helper_rules = [];

	for (let t in node_tags) {
		push(helper_accounts, { user: t, pass: C.HELPER_PASS });
		push(helper_rules, { ruleTag: `h-${t}`, inboundTag: [ 'helper-in' ], user: [ t ], outboundTag: t });
	}

	for (let sd in sec_dns)
		push(rules, { inboundTag: [ `dns-sec-${sd.name}` ], ...sd.target });

	push(rules, { inboundTag: [ 'dns-in' ], outboundTag: 'dns-out' });

	// Remote DNS goes through the active server of the main section unless
	// turned off; otherwise, or with no working section, it goes direct
	// (encrypted when it is DoH).
	if (default_target && is_true(D.via_proxy ?? '1')) {
		const ips = [], doms = [];

		for (let r in remote)
			if (is_ip(r.host))
				uniq_push(ips, r.host);
			else
				uniq_push(doms, `full:${r.host}`);

		if (length(ips))
			push(rules, { inboundTag: [ 'dns-module' ], ip: ips, ...default_target });

		if (length(doms))
			push(rules, { inboundTag: [ 'dns-module' ], domain: doms, ...default_target });
	}

	push(rules, { inboundTag: [ 'dns-module' ], outboundTag: 'direct' });

	const client_inbounds = [ 'tproxy-in', ...map(local_inbounds, (ib) => ib.tag) ];
	if (length(endpoint4) || length(endpoint6))
		push(rules, { inboundTag: client_inbounds, ip: [ ...endpoint4, ...endpoint6 ], outboundTag: 'direct' });
	if (length(endpoint_domains))
		push(rules, { inboundTag: client_inbounds, domain: map(endpoint_domains, (h) => `full:${h}`), outboundTag: 'direct' });

	for (let r in local_rules)
		push(rules, r);

	// Section rules are for intercepted traffic only, so that helper users
	// reach their own rules at the end.
	const intercepted = (r) => ({ inboundTag: [ 'tproxy-in' ], ...r });

	// A fake address xray does not know (given out before a restart, or
	// pushed out of the pool) leads nowhere: refused at once, so the app asks
	// the DNS again. Only by lists, where IP rules never make xray resolve a
	// domain (IPOnDemand would, for every connection, at this first rule).
	if (fake && mode == 'lists')
		push(rules, intercepted({ ip: [ C.FAKEDNS_POOL ], outboundTag: 'block' }));

	// Without QUIC browsers fall back to TCP, which proxies carry better.
	if (is_true(S.block_quic))
		push(rules, intercepted({ network: 'udp', port: '443', outboundTag: 'block' }));

	for (let r in block_rules)
		push(rules, intercepted(r));

	// BitTorrent is recognized by sniffing its first packets.
	if (is_true(S.torrent_direct))
		push(rules, intercepted({ protocol: [ 'bittorrent' ], outboundTag: 'direct' }));

	for (let r in tun_rules)
		push(rules, intercepted(r));

	for (let r in section_rules)
		push(rules, intercepted(r));

	push(rules, intercepted({ network: 'tcp,udp', ...final_target }));

	for (let r in helper_rules)
		push(rules, r);

	// --- assemble -----------------------------------------------------------

	const sniff = [ 'http', 'tls', 'quic' ];

	if (fake)
		unshift(sniff, 'fakedns');

	// FakeDNS in global mode gives every domain a fake address, so xray only
	// knows the domain and IP rules (geoip:ru in an exclusion, say) never
	// match: let xray resolve the domain when it reaches such a rule. The
	// lookup skips FakeDNS and is cached by xray's DNS. In lists mode only
	// listed domains get fake addresses, and their domain rules match first.
	const ip_strategy = (fake && mode == 'global' && length(filter(rules, (r) => r.ip))) ? 'IPOnDemand' : 'AsIs';

	// The router's traffic through xray, and the router's connections to
	// fake addresses: xray's own sockets get a mark of their own, so the
	// chain output lets them out instead of back to xray. Without it a fake
	// address xray does not know, dialled direct, came back to xray, which
	// dialled it again, without end.
	if (is_true(S.router_traffic ?? '0') || fake)
		for (let ob in outbounds)
			if (ob.protocol != 'blackhole' && ob.protocol != 'loopback') {
				ob.streamSettings ??= {};
				ob.streamSettings.sockopt ??= {};
				ob.streamSettings.sockopt.mark = C.XRAY_OUT_MARK;
			}

	// The queries of dnsmasq (dns-in, dns-out): see DNS_LEVEL.
	const dns_levels = {};

	dns_levels[`${DNS_LEVEL}`] = { connIdle: dns_idle(servers) };

	const xray = {
		// Connections and DNS answers go to CONN_LOG, which the scheduler
		// folds into names for the active connections; debug: stdout.
		log: {
			loglevel: log_level,
			access: log_level == 'debug' ? '' : C.CONN_LOG,
			dnsLog: true
		},
		dns: {
			tag: 'dns-module',
			queryStrategy: F.dns,
			disableFallbackIfMatch: true,
			// A DNS server that fails now and then (a DoH connection cut
			// mid-answer, which xray does not repeat) costs nothing for a
			// name asked before: the expired answer goes out at once and is
			// renewed in the background. Kept an hour past its TTL at most.
			serveStale: true,
			serveExpiredTTL: DNS_STALE,
			// "All at once": every server that may answer is asked together and
			// the first good answer counts; otherwise one after another.
			...(parallel ? { enableParallelQuery: true } : {}),
			servers: servers
		},
		inbounds: [
			{
				tag: 'tproxy-in',
				listen: v6 ? '::' : '0.0.0.0',
				port: C.TPROXY_PORT,
				protocol: 'dokodemo-door',
				settings: { network: 'tcp,udp', followRedirect: true },
				streamSettings: { sockopt: { tproxy: 'tproxy' } },
				sniffing: { enabled: true, destOverride: sniff, routeOnly: true }
			},
			{
				tag: 'dns-in',
				listen: '127.0.0.1',
				port: C.DNS_PORT,
				protocol: 'dokodemo-door',
				settings: { address: plain.address, port: 53, network: 'tcp,udp', userLevel: DNS_LEVEL }
			}
		],
		outbounds: outbounds,
		routing: { domainStrategy: ip_strategy, rules: rules, balancers: balancers },
		api: { tag: 'api', listen: `127.0.0.1:${C.API_PORT}`, services: [ 'RoutingService', 'HandlerService', 'LoggerService' ] },
		metrics: { tag: 'metrics', listen: `127.0.0.1:${C.METRICS_PORT}` },
		stats: {},
		policy: {
			levels: dns_levels,
			system: { statsOutboundUplink: true, statsOutboundDownlink: true }
		}
	};

	if (length(helper_accounts))
		push(xray.inbounds, {
			tag: 'helper-in',
			listen: '127.0.0.1',
			port: C.HELPER_PORT,
			protocol: 'socks',
			settings: { auth: 'password', accounts: helper_accounts, udp: false }
		});

	for (let ib in local_inbounds)
		push(xray.inbounds, ib);

	// Automatic choice: each server is checked once per interval, at a random
	// moment of it. The plain observatory checks all of them at once: with 150
	// servers xray took up to 20 MB more at every interval (37 MB instead of
	// 16). At start every server is checked at once, for a quick choice.
	// The same checks: GET, 5 s timeout. xray keeps the last three: a server
	// counts as working while one of them passed, and leastPing picks the
	// lowest average. With only the last check the choice (and the address
	// sites see) moved at every check between servers of close delays; a
	// server that stops answering is left at once by health.uc anyway, not
	// after xray's checks.
	if (length(observe)) {
		let iv = match(S.probe_interval ?? '', /^[0-9]+[smh]$/) ? S.probe_interval : C.DEFAULT_PROBE_INTERVAL;

		// With many servers the interval grows: on average no more than one
		// check every PROBE_SPACING seconds (150 servers: every 5 minutes),
		// each check being a connection and a handshake through a server.
		const m = match(iv, /^([0-9]+)([smh])$/);
		const secs = int(m[1]) * ({ s: 1, m: 60, h: 3600 })[m[2]];
		const need = observed * C.PROBE_SPACING;

		if (need > secs)
			iv = `${int((need + 59) / 60)}m`;

		state.probe_interval = iv;
		const url = match(S.probe_url ?? '', /^https?:\/\//) ? S.probe_url : C.DEFAULT_PROBE_URL;

		xray.burstObservatory = {
			subjectSelector: observe,
			pingConfig: { destination: url, interval: iv, sampling: 3, timeout: '5s', httpMethod: 'GET' }
		};
	}

	if (fake)
		xray.fakedns = [ { ipPool: C.FAKEDNS_POOL, poolSize: C.FAKEDNS_POOL_SIZE } ];

	// What running xray cannot change: everything but the servers and the
	// routing. procd restarts xray when this changes; otherwise live.uc swaps
	// the servers and the routing in place. The names of the servers are not
	// part of it: a subscription that brings a server on a new domain (some
	// do every hour) restarted xray and cut every connection of the network.
	// Until xray starts again, such a name is resolved like any other (by
	// lists: the domestic DNS anyway; everything through the proxy: the remote
	// DNS through the server in use), and the nightly catch-up
	// (mayhem_dns_catchup) restarts xray with it at the update hour.
	const key = copy(xray);
	// Xray v26.10.31 keeps XHTTP managers in globalDialerMap, keyed by
	// (transport/internet/splithttp is the same in 26.11.9)
	// MemoryStreamConfig pointers. Handler removal does not evict them.
	// A transport change therefore requires a fresh process, not API swaps.
	key.xhttp_transports = sort(filter(xray.outbounds, (ob) =>
		index([ 'xhttp', 'splithttp' ], ob.streamSettings?.network) >= 0), (a, b) => a.tag < b.tag ? -1 : a.tag > b.tag ? 1 : 0);

	key.outbounds = filter(key.outbounds, (o) => !match(o.tag, /^[nf]-/));
	// Rules and balancers are replaced in running xray as a whole (live.uc):
	// the main section, the order of a fallback chain, new rules of a section.
	delete key.routing.rules;
	delete key.routing.balancers;

	for (let ib in key.inbounds)
		if (ib.tag == 'helper-in')
			ib.settings.accounts = filter(ib.settings.accounts, (a) => !match(a.user, /^n-/));

	if (length(host_rules))
		for (let i = 0; i < length(domestic); i++)
			key.dns.servers[i].domains = server_hosts;

	state.default_section = default_name;
	state.kernel_default = kdef ? kdef.name : null;
	state.geo_pending = geo_pending;
	state.lists_missing = lists_missing;
	state.generated = R.now ?? time();
	state.mode = mode;
	state.capture = capture_all ? 'all' : 'lists';
	// Addresses of the FakeDNS pool are xray's own only when it has one.
	state.fakedns = fake;
	state.dns = split != null ? { split: true, names: length(split) } : { split: false, why: split_why };
	state.killswitch = is_true(S.killswitch ?? '0');
	state.dns_check = dns_fallback != null ? {
		servers: map(remote, (r) => ({ address: r.address, host: r.host, port: r.port })),
		// the helper user of the path the remote DNS takes
		via: (default_target && is_true(D.via_proxy ?? '1')) ? `sec-${default_name}` : null
	} : null;
	state.probe_url = xray.burstObservatory?.pingConfig?.destination ?? (match(S.probe_url ?? '', /^https?:\/\//) ? S.probe_url : C.DEFAULT_PROBE_URL);

	const nft = net_hit ? apply_generation(net_hit.nft, path_generation) : build_nft(S, v6, {
		ifaces: entries(S.interface),
		...bypass_sets(S, nwarn),
		endpoint4: endpoint4, endpoint6: endpoint6,
		block4: sets.block4.items, block6: sets.block6.items,
		direct4: sets.direct4.items, direct6: sets.direct6.items, direct_ports: sets.direct_ports.items,
		local_ports: sort(map(keys(local_ports), (p) => int(p))),
		dir_domains: gdir != null
	}, tunnels, dns_redirect, fake ? C.FAKEDNS_POOL : null, kdef,
		capture_all ? null : { px4: px4.items, px6: v6 ? px6.items : [] }, path_generation);
	const dnsmasq = net_hit ? net_hit.dnsmasq : `no-resolv\nservers-file=${C.DNS_SERVERS}\n` +
		server_lines(endpoint_domains, `${plain.address}${plain.port ? `#${plain.port}` : ''}`) +
		join('', map(domestic, (d) => server_lines(direct_names, `${d.address}${d.port ? `#${d.port}` : ''}`))) +
		server_lines(map(direct_dns.exact, (n) => `*.${n}`), `127.0.0.1#${C.DNS_PORT}`) +
		(R.dnsmasq_nftset !== false ? nftset_lines(endpoint_domains, 'endpoint_d4', 'endpoint_d6') : '') +
		(nftset ? join('', map(tunnels, (t) => nftset_lines(t.domains, `tun_${t.name}_d4`, `tun_${t.name}_d6`))) : '') +
		(kdef ? nftset_lines(kdef.blkd, 'blk_d4', 'blk_d6') + nftset_lines(kdef.dird, 'dir_d4', 'dir_d6') +
			nftset_lines(kdef.pxd, 'px_d4', 'px_d6') : '') +
		(gdir ? (kdef ? '' : nftset_lines(gdir, 'dir_d4', 'dir_d6')) +
			nftset_lines(map(direct_dns.exact, (n) => `*.${n}`), 'oth_d4', 'oth_d6') +
			`nftset=/#/4#inet#${C.NFT_TABLE}#oth_d4,6#inet#${C.NFT_TABLE}#oth_d6\n` : '') +
		join('', map(dns_block, local_lines));

	return {
		ok: !length(st.errors),
		mode: mode,
		xray: xray,
		nft: nft,
		// What gen.uc keeps for the next build (null: taken from it).
		net: NC && !net_hit ? { slot: net_slot, key: net_key, nft: nft, dnsmasq: dnsmasq, warnings: net_warns } : null,
		net_cached: net_hit != null,
		// Which servers dnsmasq asks (xray, or the provider's while xray is
		// down) is in servers-file: dnsmasq reads it again on SIGHUP.
		// What dnsmasq asks while xray works: "@ISP@" stands for the
		// provider's servers, which the service puts in when it switches.
		dns_xray: split != null
			? (upstream ?? '@ISP@\n') + server_lines(filter(split, (h) => index(endpoint_domains, h) < 0 && !direct_match(h)), `127.0.0.1#${C.DNS_PORT}`)
			: `server=127.0.0.1#${C.DNS_PORT}\n`,
		dns_fallback: dns_fallback,
		dnsmasq: dnsmasq,
		// "section device mark table v6" per tunnel section; mark and table are
		// "-" in xray mode.
		tunnels: join('', map(tun_all, (t) => `${t.name} ${t.device} ${t.mark} ${t.table} ${t.v6 ? 1 : 0}${t.keep_bal ? ' 0' : ''}\n`)),
		key: key,
		memlimit_mib: memlimit_mib(S, R),
		gogc: gogc(S),
		killswitch: is_true(S.killswitch ?? '0'),
		ipv6: v6,
		state: state,
		links: node_links,
		overrides: overrides,
		geo_files: geo_files,
		status: st
	};
};
