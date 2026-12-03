'use strict';
'require baseclass';
'require rpc';
'require ui';
'require mayhem.common as mh';

// text, never markup, from a string child (see mayhem.common)
const E = mh.E;

// Service controls of the dashboard: diagnostics, logs and the backup open in
// dialogs; restart, stop or start, autostart on boot.

const callDiagnose = rpc.declare({ object: 'luci.mayhem', method: 'diagnose', params: [ 'part', 'target' ], expect: { '': {} } });
const callAction = rpc.declare({ object: 'luci.mayhem', method: 'action', params: [ 'name' ], expect: { '': {} } });
const callSysinfo = rpc.declare({ object: 'luci.mayhem', method: 'sysinfo', expect: { '': {} } });
const callLogs = rpc.declare({ object: 'luci.mayhem', method: 'logs', params: [ 'component', 'lines', 'level' ], expect: { '': {} } });
const callExport = rpc.declare({ object: 'luci.mayhem', method: 'backup_export', params: [ 'connections' ], expect: { '': {} } });
const callImport = rpc.declare({ object: 'luci.mayhem', method: 'backup_import', params: [ 'backup' ], expect: { '': {} } });

// [ group, title, request part that fills it ]
const GROUPS = [
	[ 'service', _('Service'), 'local' ],
	[ 'config', _('Configuration'), 'local' ],
	[ 'xray', 'Xray', 'local' ],
	[ 'kernel', _('Nftables and routing'), 'local' ],
	[ 'dns', _('DNS'), 'dns' ],
	[ 'tunnels', _('Tunnels'), 'local' ],
	[ 'exit', _('External address'), 'exit' ],
	[ 'data', _('Geo data, lists and subscriptions'), 'local' ],
	[ 'system', _('System'), 'local' ]
];

const ITEM_ICON = { ok: 'check', warn: 'alert', fail: 'x', info: 'circle-idle' };

// The router says everything in English (rpcd "diagnose", the generator's
// status.json, the downloads, the watchdog); what Mayhem itself says is
// translated here. Names of sections, servers, files and addresses, and what
// other programs said (curl, xray, the provider), stay as they came.

// A section's name as people know it: "pool" is the server list.
function sec(n) {
	return n === 'pool' ? _('Server list') : n;
}

// "1h 2m", "3m 4s", "5s" (rpcd: the time xray runs).
function span(s) {
	let m;

	if ((m = /^(\d+)h (\d+)m$/.exec(s)))
		return _('%d h %d min').format(+m[1], +m[2]);

	if ((m = /^(\d+)m (\d+)s$/.exec(s)))
		return _('%d min %d s').format(+m[1], +m[2]);

	if ((m = /^(\d+)s$/.exec(s)))
		return _('%d s').format(+m[1]);

	return s;
}

// Why xray started again (lib.sh mayhem_xray_started).
function reason(r) {
	const fixed = {
		'manual': _('by hand'),
		'memory': _('memory'),
		'hang': _('it did not answer'),
		'geo': _('geo data'),
		'servers': _('servers'),
		'config': _('configuration')
	};
	let m;

	if (fixed[r])
		return fixed[r];

	if ((m = /^config:(.+)$/.exec(r)))
		return _('configuration: %s').format(m[1]);

	if ((m = /^exit:(.+)$/.exec(r)))
		return _('exited with code %s').format(m[1]);

	return r;
}

function ago(s) {
	return String(s).replace(/(\d+) min ago/, (x, n) => _('%d min ago').format(+n))
		.replace(/(\d+) h ago/, (x, n) => _('%d h ago').format(+n))
		.replace(/(\d+) d ago/, (x, n) => _('%d d ago').format(+n));
}

// The whole texts.
const TEXTS = {
	// diagnose: the service, xray, the kernel, DNS, the system
	'disabled in the settings': _('Disabled in the settings'),
	'traffic is redirected to xray': _('Traffic is redirected to xray'),
	'xray runs, but traffic is not redirected': _('Xray runs, but traffic is not redirected'),
	'xray is not running': _('Xray is not running'),
	'none running': _('None running'),
	'no errors or warnings': _('No errors or warnings'),
	'no generated configuration status': _('No generated configuration status'),
	'installed': _('Installed'),
	'not installed: mayhem xray-install': _('Not installed: mayhem xray-install'),
	'no Mayhem table': _('No Mayhem table'),
	'no rule': _('No rule'),
	'flow offloading is on: connections opened before a server or tunnel change keep their old path until they close':
		_('Flow offloading is on: connections opened before a server or tunnel change keep their old path until they close.'),
	'running': _('Running'),
	'not running': _('Not running'),
	'remote DNS failed; queries may use the provider fallback': _('Remote DNS failed; queries may use the provider fallback'),
	'VPN failed; traffic waits for it': _('VPN failed; traffic waits for it'),
	'VPN failed; traffic goes direct': _('VPN failed; traffic goes direct'),
	'device limit reached': _('Device limit reached'),
	'not downloaded yet': _('Not downloaded yet'),
	'not downloaded: no section uses it yet': _('Not downloaded: no section uses it yet'),
	'set': _('Set'),
	'the clock is wrong: TLS connections will fail': _('The clock is wrong: TLS connections will fail'),
	'no answer': _('No answer'),
	'no active VPN server; the section may be using direct fallback': _('No active VPN server; the section may be using direct fallback'),
	'VPN server did not answer': _('VPN server did not answer'),
	'traffic waits for the VPN': _('Traffic waits for the VPN'),
	'traffic uses direct fallback': _('Traffic uses direct fallback'),
	'unknown section': _('Unknown section'),
	'no device': _('No device'),

	// the watchdog
	'xray restarted: it did not answer': _('xray restarted: it did not answer'),
	'dnsmasq restarted': _('dnsmasq restarted'),
	'dnsmasq does not start with Mayhem\'s settings: they were removed': _('dnsmasq does not start with Mayhem\'s settings: they were removed'),

	// downloads: subscriptions, geo data, lists
	'no URL': _('No URL'),
	'download failed': _('Download failed'),
	'no download route': _('No download route'),
	'the response is not JSON': _('The response is not JSON'),
	'Clash/mihomo YAML is not supported, ask for a plain or Xray JSON subscription': _('Clash/mihomo YAML is not supported, ask for a plain or Xray JSON subscription'),
	'the address returns a web page, not a subscription: use a direct link to the file': _('The address returns a web page, not a subscription: use a direct link to the file'),
	'the response has no server links': _('The response has no server links'),
	'the subscription is empty': _('The subscription is empty'),
	'cannot run curl': _('Cannot run curl'),
	'the file is empty or not a geo file': _('The file is empty or not a geo file'),
	'the address returns a web page, not a list': _('The address returns a web page, not a list'),
	'truncated data': _('Truncated data'),

	// the generator: the whole configuration
	'too many Direct domains for dnsmasq; their DNS needs running Xray': _('Too many Direct domains for dnsmasq; their DNS needs running Xray'),
	'the server list is empty: add a server or a subscription': _('The server list is empty: add a server or a subscription'),
	'the rest of the traffic needs a server: add one or a subscription on the Server list page, or turn "Global mode" off':
		_('The rest of the traffic needs a server: add one or a subscription on the Server list page, or turn "Global mode" off'),
	'kernel mode needs dnsmasq-full (nftset support): domains of tunnel sections go through xray until it is installed':
		_('Kernel mode needs dnsmasq-full (nftset support): domains of tunnel sections go through xray until it is installed'),
	'bypassing VPN server domains in the kernel needs dnsmasq-full (nftset support)': _('Bypassing VPN server domains in the kernel needs dnsmasq-full (nftset support)'),
	'Direct domains need dnsmasq-full to bypass stopped Xray; their DNS still goes direct': _('Direct domains need dnsmasq-full to bypass stopped Xray; their DNS still goes direct'),
	'no DNS servers received from the provider, using the public fallback': _('No DNS servers received from the provider, using the public fallback'),
	'parallel DNS queries: the provider\'s DNS gets the names of proxied sites too (they are asked together); without that leak only when all traffic goes through the proxy without FakeDNS':
		_('Parallel DNS queries: the provider\'s DNS gets the names of proxied sites too (they are asked together); without that leak only when all traffic goes through the proxy without FakeDNS'),

	// ... and a section of it
	'invalid name, skipped': _('invalid name, skipped'),
	'only proxy and tunnel sections can be limited to devices, it applies to the whole network': _('only proxy and tunnel sections can be limited to devices, it applies to the whole network'),
	'blocked names need no DNS server, its own is not used': _('blocked names need no DNS server, its own is not used'),
	'with FakeDNS the proxy server resolves the names, the section\'s own DNS is not used': _('with FakeDNS the proxy server resolves the names, the section\'s own DNS is not used'),
	'the server list has no working servers, section skipped': _('the server list has no working servers, section skipped'),
	'no servers (links or subscription nodes), skipped': _('no servers (links or subscription nodes), skipped'),
	'xray refused every server, skipped': _('xray refused every server, skipped'),
	'no network interface chosen, skipped': _('no network interface chosen, skipped'),
	'none of its devices has an address yet, its rules wait for one': _('none of its devices has an address yet, its rules wait for one'),
	'they work through xray only': _('they work through xray only'),
	'they go direct through xray': _('they go direct through xray'),
	'works through xray only': _('works through xray only'),

	// ... its servers
	'VLESS without TLS, Reality or encryption to a public address, xray refuses to start with it': _('VLESS without TLS, Reality or encryption to a public address, xray refuses to start with it'),
	'Trojan without TLS to a public address, xray refuses to start with it': _('Trojan without TLS to a public address, xray refuses to start with it'),
	'unknown error': _('unknown error'),
	'xhttp "extra" is not valid JSON, ignored': _('xhttp "extra" is not valid JSON, ignored'),
	'insecure TLS is no longer supported by Xray; the certificate will be verified (pin it with "pcs" if needed)': _('insecure TLS is no longer supported by Xray; the certificate will be verified (pin it with "pcs" if needed)'),
	'insecure TLS is no longer supported by Xray; the certificate will be verified (pin it with "pinSHA256" if needed)': _('insecure TLS is no longer supported by Xray; the certificate will be verified (pin it with "pinSHA256" if needed)'),
	'port hopping (mport) is not supported yet, the main port is used': _('port hopping (mport) is not supported yet, the main port is used'),
	'outbound JSON is not valid JSON': _('outbound JSON is not valid JSON'),
	'outbound JSON has no "protocol"': _('outbound JSON has no "protocol"'),
	'not a URL': _('not a URL'),
	'REALITY link has no public key (pbk)': _('REALITY link has no public key (pbk)'),
	'legacy XTLS is not supported by Xray, use xtls-rprx-vision with TLS or REALITY': _('legacy XTLS is not supported by Xray, use xtls-rprx-vision with TLS or REALITY'),
	'server address is missing': _('server address is missing'),
	'server port is missing': _('server port is missing'),
	'VLESS link has no user id': _('VLESS link has no user id'),
	'Trojan link has no password': _('Trojan link has no password'),
	'VMess link is not base64 JSON': _('VMess link is not base64 JSON'),
	'VMess link misses add/port/id': _('VMess link misses add/port/id'),
	'Shadowsocks link is neither SIP002 nor legacy base64': _('Shadowsocks link is neither SIP002 nor legacy base64'),
	'Shadowsocks link has malformed credentials': _('Shadowsocks link has malformed credentials'),
	'Shadowsocks plugins (SIP003) are not supported by Xray': _('Shadowsocks plugins (SIP003) are not supported by Xray'),
	'WireGuard link has no private key': _('WireGuard link has no private key'),
	'WireGuard link has no peer public key': _('WireGuard link has no peer public key'),
	'WireGuard link has no interface address': _('WireGuard link has no interface address'),
	'WireGuard "reserved" must be three numbers 0-255': _('WireGuard "reserved" must be three numbers 0-255'),
	'the server config is not valid JSON': _('the server config is not valid JSON'),
	'the server config has no "protocol"': _('the server config has no "protocol"'),
	'empty link': _('empty link'),
	'link has no scheme': _('link has no scheme'),
	'empty DNS server': _('empty DNS server'),

	// tunnels: the parts of the line
	'unknown': _('unknown'),
	'disabled in the network configuration': _('disabled in the network configuration'),
	'interface is up': _('interface is up'),
	'interface is down': _('interface is down'),
	'interface is not present in netifd': _('interface is not present in netifd'),
	'interface state is unavailable': _('interface state is unavailable'),
	'no handshake recorded': _('no handshake recorded')
};

// The texts with something in them, first match wins: [ pattern, text ].
// tr() goes into the parts that are texts of their own.
const FORMS = [
	// diagnose
	[ /^uptime (.+) \(reason: (.+)\)$/, (m) => _('uptime %s (reason: %s)').format(span(m[1]), reason(m[2])) ],
	[ /^uptime (.+)$/, (m) => _('uptime %s').format(span(m[1])) ],
	[ /^freed (\d+) KiB \((\d+)s ago\)$/, (m) => _('freed %s KiB (%ss ago)').format(m[1], m[2]) ],
	[ /^(\d+) MiB in use, soft limit (\d+) MiB$/, (m) => _('%d MiB in use, soft limit %d MiB').format(+m[1], +m[2]) ],
	[ /^not listening: (.+)$/, (m) => _('Not listening: %s').format(m[1]) ],
	[ /^listening: (.+)$/, (m) => _('Listening: %s').format(m[1]) ],
	[ /^running: (.+)$/, (m) => _('Running: %s').format(m[1]) ],
	[ /^table loaded, (\d+) packets sent to xray$/, (m) => _('Table loaded, packets sent to xray: %d').format(+m[1]) ],
	[ /^rule for table (\d+) is in place$/, (m) => _('The rule for table %d is in place').format(+m[1]) ],
	[ /^only the names of the rules \((\d+)\), the rest goes to the provider directly$/,
		(m) => _('Only the names of the rules (%d), the rest goes to the provider directly').format(+m[1]) ],
	[ /^all of them: dnsmasq cannot match (.+)$/, (m) => _('All of them: dnsmasq cannot match %s').format(tr(m[1])) ],
	[ /^(.+) in section "([^"]+)" \((\d+|\?) rules, more than dnsmasq takes\)$/,
		(m) => _('%s in section "%s" (%s rules, more than dnsmasq takes)').format(m[1], sec(m[2]), m[3]) ],
	[ /^(\d+) names, dnsmasq takes at most (\d+)$/, (m) => _('%d names, dnsmasq takes at most %d').format(+m[1], +m[2]) ],
	[ /^(.+) in section "([^"]+)"$/, (m) => _('%s in section "%s"').format(m[1], sec(m[2])) ],
	[ /^(\d+) (categories|servers)(, updated (.+))?$/, (m) => (m[2] === 'categories' ? _('Categories: %d') : _('%d servers')).format(+m[1]) +
		(m[4] ? ', ' + _('updated %s').format(ago(m[4])) : '') ],
	[ /^updated (.+)$/, (m) => _('Updated %s').format(ago(m[1])) ],
	[ /^last handshake (\d+) s ago$/, (m) => _('last handshake %d s ago').format(+m[1]) ],
	[ /^interface: (.+)$/, (m) => _('interface: %s').format(m[1]) ],
	[ /^device: (.+)$/, (m) => _('device: %s').format(m[1]) ],
	[ /^([^:]+): (up|down|held)$/, (m) => '%s: %s'.format(sec(m[1]), { up: _('works'), down: _('does not work'), held: _('held') }[m[2]]) ],
	[ /^([0-9a-fA-F:.]+), (\d+) ms$/, (m) => _('%s, %d ms').format(m[1], +m[2]) ],
	[ /^no answer from (.+)$/, (m) => _('No answer from %s').format(m[1]) ],
	[ /^VPN server answered, HTTP ([0-9]+)$/, (m) => _('VPN server answered, HTTP %s').format(m[1]) ],
	[ /^(.+) \(FakeDNS is on, a 198\.18\.x\.x address was expected: the device may use another DNS\)$/,
		(m) => _('%s (FakeDNS is on, a 198.18.x.x address was expected: the device may use another DNS)').format(m[1]) ],
	[ /^xray restarted: (\d+) KiB of memory$/, (m) => _('xray restarted: %s KiB of memory').format(m[1]) ],
	// a line of the watchdog: "<time> <what>"
	[ /^(\d{9,}) (.+)$/, (m) => '%s — %s'.format(new Date(+m[1] * 1000).toLocaleString(), tr(m[2])) ],

	// downloads
	[ /^curl exit code (\d+)$/, (m) => _('curl exit code %s').format(m[1]) ],
	[ /^cannot (save|write|read) (.+): (.*)$/, (m) => ({ save: _('Cannot save %s: %s'), write: _('Cannot write %s: %s'), read: _('Cannot read %s: %s') }[m[1]]).format(m[2], m[3]) ],
	[ /^none of (\d+) servers could be read$/, (m) => _('None of %d servers could be read').format(+m[1]) ],

	// the generator: whose it is ...
	[ /^section "([^"]+)": (.+)$/, (m) => (m[1] === 'pool' ? _('Server list: %s').format(tr(m[2])) : _('Section "%s": %s').format(m[1], tr(m[2]))) ],
	[ /^server list: (.+)$/, (m) => _('Server list: %s').format(tr(m[1])) ],
	[ /^subscription "([^"]+)": selected server "([^"]+)" is gone, using its first one( in the chain)?$/,
		(m) => (m[3] ? _('Subscription "%s": selected server "%s" is gone, its first one is used in the chain')
			: _('Subscription "%s": selected server "%s" is gone, its first one is used')).format(m[1], m[2]) ],
	[ /^server "([^"]+)": xray refused it \((.*)\); skipped$/, (m) => _('Server "%s": xray refused it (%s); skipped').format(m[1], tr(m[2])) ],
	[ /^tunnel ([^ :]+) carries the rest of the traffic through xray; with dnsmasq-full it would go in the kernel and xray would need far less memory$/,
		(m) => _('Tunnel %s carries the rest of the traffic through xray; with dnsmasq-full it would go in the kernel and xray would need far less memory').format(m[1]) ],
	[ /^tunnel ([^ :]+): at most (\d+) tunnels can work in kernel mode, it works through xray$/,
		(m) => _('Tunnel %s: at most %d tunnels can work in kernel mode, it works through xray').format(m[1], +m[2]) ],
	[ /^devices without Mayhem: "(.*)" is not an address, subnet or MAC address, skipped$/,
		(m) => _('Devices without Mayhem: "%s" is not an address, subnet or MAC address, skipped').format(m[1]) ],
	[ /^the rest of the traffic goes into "([^"]+)" through xray until dnsmasq-full is installed$/,
		(m) => _('The rest of the traffic goes into "%s" through xray until dnsmasq-full is installed').format(sec(m[1])) ],
	[ /^dnsmasq also asks the DNS servers of its own settings \((.*)\): proxied sites may get their real address from them and go direct; remove them under Network → DHCP and DNS → Forwards$/,
		(m) => _('dnsmasq also asks the DNS servers of its own settings (%s): proxied sites may get their real address from them and go direct; remove them under Network → DHCP and DNS → Forwards').format(m[1]) ],
	[ /^domestic DNS "(.*)" is skipped: only plain UDP servers \(an address\) work as the domestic DNS; DoH, TCP and DoQ are for the remote DNS$/,
		(m) => _('Domestic DNS "%s" is skipped: only plain UDP servers (an address) work as the domestic DNS; DoH, TCP and DoQ are for the remote DNS').format(m[1]) ],
	[ /^domestic DNS: (.+)$/, (m) => _('Domestic DNS: %s').format(tr(m[1])) ],
	[ /^remote DNS: (.+)$/, (m) => _('Remote DNS: %s').format(tr(m[1])) ],
	[ /^the DNS server (.+) is in both the domestic and the remote lists: use different servers$/,
		(m) => _('The DNS server %s is in both the domestic and the remote lists: use different servers').format(m[1]) ],

	// ... and what about it (after "section ...: ", "server list: ")
	[ /^subscription "([^"]+)" of the fallback chain has no servers$/, (m) => _('subscription "%s" of the fallback chain has no servers').format(m[1]) ],
	[ /^server "([^"]+)" of the fallback chain is gone$/, (m) => _('server "%s" of the fallback chain is gone').format(m[1]) ],
	[ /^(\d+) names of (.+) are not valid domain names, skipped$/, (m) => _('%d names of %s are not valid domain names, skipped').format(+m[1], m[2]) ],
	[ /^(.+): invalid regular expression "(.*)", ignored$/, (m) => _('%s: invalid regular expression "%s", ignored').format(m[1], m[2]) ],
	[ /^the JSON outbound is (.+); skipped$/, (m) => _('the JSON outbound is %s; skipped').format(tr(m[1])) ],
	[ /^link (\d+): (.+); skipped$/, (m) => _('link %d: %s; skipped').format(+m[1], tr(m[2])) ],
	[ /^subscription "([^"]+)" has not been downloaded yet$/, (m) => _('subscription "%s" has not been downloaded yet').format(m[1]) ],
	[ /^server "(.*)" from "([^"]+)": (.+); skipped$/, (m) => _('server "%s" from "%s": %s; skipped').format(m[1], m[2], tr(m[3])) ],
	[ /^server "(.*)": (.+); skipped$/, (m) => _('server "%s": %s; skipped').format(m[1], tr(m[2])) ],
	[ /^(.+) is not downloaded yet, it starts working after the next geo update$/, (m) => _('%s is not downloaded yet, it starts working after the next geo update').format(m[1]) ],
	[ /^(.+) has (\d+) rules, xray may need a lot of memory for it$/, (m) => _('%s has %d rules, xray may need a lot of memory for it').format(m[1], +m[2]) ],
	[ /^list (.+) is not downloaded yet$/, (m) => _('list %s is not downloaded yet').format(m[1]) ],
	[ /^cannot read list (.+)$/, (m) => _('cannot read list %s').format(m[1]) ],
	[ /^list (.+) has (\d+) rules, only the first (\d+) are used; a geosite category of the same sites takes far less memory$/,
		(m) => _('list %s has %d rules, only the first %d are used; a geosite category of the same sites takes far less memory').format(m[1], +m[2], +m[3]) ],
	[ /^list (.+): geosite:\/geoip: entries work only in the section's own rules, skipped$/,
		(m) => _('list %s: geosite:/geoip: entries work only in the section\'s own rules, skipped').format(m[1]) ],
	[ /^list (.+): skipped (\d+) lines that are not rules$/, (m) => _('list %s: skipped %d lines that are not rules').format(m[1], +m[2]) ],
	[ /^list (.+) has (\d+) domains, xray may need a lot of memory for it$/, (m) => _('list %s has %d domains, xray may need a lot of memory for it').format(m[1], +m[2]) ],
	[ /^(.+) has (\d+) domains, too many for dnsmasq: (.+)$/, (m) => _('%s has %d domains, too many for dnsmasq: %s').format(m[1], +m[2], tr(m[3])) ],
	[ /^(\d+) keyword\/regexp rules cannot be spelled out for dnsmasq: (.+)$/, (m) => _('%d keyword/regexp rules cannot be spelled out for dnsmasq: %s').format(+m[1], tr(m[2])) ],
	[ /^(\d+) keyword\/regexp rules work through xray only$/, (m) => _('%d keyword/regexp rules work through xray only').format(+m[1]) ],
	[ /^(\d+) domains are too many for dnsmasq \(at most (\d+)\): (.+)$/, (m) => _('%d domains are too many for dnsmasq (at most %d): %s').format(+m[1], +m[2], tr(m[3])) ],
	[ /^(.+) cannot be spelled out for dnsmasq: (.+)$/, (m) => _('%s cannot be spelled out for dnsmasq: %s').format(m[1], tr(m[2])) ],
	[ /^(.+) works through xray only$/, (m) => _('%s works through xray only').format(m[1]) ],
	[ /^(.+) needs running Xray; its Direct DNS cannot bypass it$/, (m) => _('%s needs running Xray; its Direct DNS cannot bypass it').format(m[1]) ],
	[ /^(\d+) keyword\/regexp Direct rules need running Xray$/, (m) => _('%d keyword/regexp Direct rules need running Xray').format(+m[1]) ],
	[ /^they go into "([^"]+)"$/, (m) => _('they go into "%s"').format(sec(m[1])) ],
	[ /^device (.+) has no DHCP lease, only tunnels in kernel mode know it \(fix its address under DHCP and DNS → Static leases\)$/,
		(m) => _('device %s has no DHCP lease, only tunnels in kernel mode know it (fix its address under DHCP and DNS → Static leases)').format(m[1]) ],
	[ /^"(.*)" is not a device \(MAC, address or subnet\), skipped$/, (m) => _('"%s" is not a device (MAC, address or subnet), skipped').format(m[1]) ],
	[ /^(.+) has no subnets the kernel could match, it only works in global mode$/, (m) => _('%s has no subnets the kernel could match, it only works in global mode').format(m[1]) ],
	[ /^local port (.+) cannot be used \(1024-65535, not Mayhem's own ports\)$/, (m) => _('local port %s cannot be used (1024-65535, not Mayhem\'s own ports)').format(m[1]) ],
	[ /^local port (\d+) is already used by section "([^"]+)"$/, (m) => _('local port %d is already used by section "%s"').format(+m[1], sec(m[2])) ],
	[ /^DNS: (.+)$/, (m) => _('DNS: %s').format(tr(m[1])) ],
	[ /^(\d+) servers, only the first (\d+) are used$/, (m) => _('%d servers, only the first %d are used').format(+m[1], +m[2]) ],
	[ /^selected server "(.*)" is gone, using the first one$/, (m) => _('selected server "%s" is gone, using the first one').format(m[1]) ],
	[ /^pinned server "(.*)" is gone, back to automatic choice$/, (m) => _('pinned server "%s" is gone, back to automatic choice').format(m[1]) ],
	[ /^"(.*)" is not a port or a range of ports, skipped$/, (m) => _('"%s" is not a port or a range of ports, skipped').format(m[1]) ],
	[ /^at most (\d+) tunnel sections can work in kernel mode, this one works through Xray$/,
		(m) => _('at most %d tunnel sections can work in kernel mode, this one works through Xray').format(+m[1]) ],
	[ /^interface (.+) is down, its traffic goes direct until it is up$/, (m) => _('interface %s is down, its traffic goes direct until it is up').format(m[1]) ],
	[ /^unknown type "(.*)", skipped$/, (m) => _('unknown type "%s", skipped').format(m[1]) ],
	[ /^(.+); section skipped$/, (m) => _('%s; section skipped').format(tr(m[1])) ],

	// ... a rule of it (rules.uc), a category (geo.uc)
	[ /^invalid category in "(.*)"$/, (m) => _('invalid category in "%s"').format(m[1]) ],
	[ /^invalid attribute in "(.*)"$/, (m) => _('invalid attribute in "%s"').format(m[1]) ],
	[ /^invalid source name in "(.*)"$/, (m) => _('invalid source name in "%s"').format(m[1]) ],
	[ /^empty regexp in "(.*)"$/, (m) => _('empty regexp in "%s"').format(m[1]) ],
	[ /^"(.*)": (a backreference|a possessive quantifier|a lookaround|an unbalanced "\)"|an unclosed "\["|an unclosed "\(") is not supported by Xray$/,
		(m) => _('"%s": %s is not supported by Xray').format(m[1], {
			'a backreference': _('a backreference'), 'a possessive quantifier': _('a possessive quantifier'), 'a lookaround': _('a lookaround'),
			'an unbalanced ")"': _('an unbalanced ")"'), 'an unclosed "["': _('an unclosed "["'), 'an unclosed "("': _('an unclosed "("')
		}[m[2]]) ],
	[ /^empty keyword in "(.*)"$/, (m) => _('empty keyword in "%s"').format(m[1]) ],
	[ /^invalid domain "(.*)"$/, (m) => _('invalid domain "%s"').format(m[1]) ],
	[ /^"(.*)": use geosite:category or geosite:source:category$/, (m) => _('"%s": use geosite:category or geosite:source:category').format(m[1]) ],
	[ /^unknown prefix "(.*):" in "(.*)"$/, (m) => _('unknown prefix "%s:" in "%s"').format(m[1], m[2]) ],
	[ /^"(.*)": use geoip:category or geoip:source:category$/, (m) => _('"%s": use geoip:category or geoip:source:category').format(m[1]) ],
	[ /^invalid address "(.*)"$/, (m) => _('invalid address "%s"').format(m[1]) ],
	[ /^invalid prefix in "(.*)"$/, (m) => _('invalid prefix in "%s"').format(m[1]) ],
	[ /^"(.*)": DNS over TLS is not supported by Xray, use https:\/\/ \(DoH\) or quic:\/\/ \(DoQ\)$/,
		(m) => _('"%s": DNS over TLS is not supported by Xray, use https:// (DoH) or quic:// (DoQ)').format(m[1]) ],
	[ /^invalid port in DNS server "(.*)"$/, (m) => _('invalid port in DNS server "%s"').format(m[1]) ],
	[ /^invalid DNS server "(.*)"$/, (m) => _('invalid DNS server "%s"').format(m[1]) ],
	[ /^category "(.*)" is not in geo source "(.*)"$/, (m) => _('category "%s" is not in geo source "%s"').format(m[1], m[2]) ],
	[ /^geo source "(.*)" does not exist$/, (m) => _('geo source "%s" does not exist').format(m[1]) ],
	[ /^geo source "(.*)" holds (\w+), not (\w+)$/, (m) => _('geo source "%s" holds %s, not %s').format(m[1], m[2], m[3]) ],
	[ /^geo source "(.*)" is disabled$/, (m) => _('geo source "%s" is disabled').format(m[1]) ],
	[ /^there is no (\w+) source$/, (m) => _('there is no %s source').format(m[1]) ],
	[ /^category "(.*)" is not in any (\w+) source$/, (m) => _('category "%s" is not in any %s source').format(m[1], m[2]) ],

	// ... a link of a server (links.uc)
	[ /^invalid port "(.*)"$/, (m) => _('invalid port "%s"').format(m[1]) ],
	[ /^port out of range: (.+)$/, (m) => _('port out of range: %s').format(m[1]) ],
	[ /^invalid host part "(.*)"$/, (m) => _('invalid host part "%s"').format(m[1]) ],
	[ /^transport "(.*)" was removed from Xray, ask the provider for an XHTTP link$/, (m) => _('transport "%s" was removed from Xray, ask the provider for an XHTTP link').format(m[1]) ],
	[ /^unsupported transport "(.*)"$/, (m) => _('unsupported transport "%s"').format(m[1]) ],
	[ /^unsupported security "(.*)"$/, (m) => _('unsupported security "%s"').format(m[1]) ],
	[ /^port ranges are not supported yet: "(.*)"$/, (m) => _('port ranges are not supported yet: "%s"').format(m[1]) ],
	[ /^unsupported Hysteria2 obfuscation "(.*)"$/, (m) => _('unsupported Hysteria2 obfuscation "%s"').format(m[1]) ],
	[ /^"(.*)" is not a proxy server$/, (m) => _('"%s" is not a proxy server').format(m[1]) ],
	[ /^unsupported link type "(.*):\/\/"$/, (m) => _('unsupported link type "%s://"').format(m[1]) ],

	// "...: what": a rule or a file, then what is wrong with it
	[ /^(.+), skipped$/, (m) => _('%s, skipped').format(tr(m[1])) ],
	[ /^(.+?): (.+); skipped$/, (m) => _('%s: %s; skipped').format(m[1], tr(m[2])) ]
];

// Any text the router sent: translated when Mayhem said it.
function tr(s) {
	if (s == null || s === '')
		return s;

	s = String(s);

	if (TEXTS[s])
		return TEXTS[s];

	for (const [ re, f ] of FORMS) {
		const m = re.exec(s);

		if (m)
			return f(m);
	}

	// The line of a tunnel: its parts joined with ", ".
	if (s.indexOf(', ') > 0 && /(^|, )(interface|device): /.test(s))
		return s.split(', ').map(tr).join(', ');

	return s;
}

// The names of the checks.
const NAMES = {
	'Routing': _('Routing'),
	'Other proxy clients': _('Other proxy clients'),
	'Error': _('Error'),
	'Warning': _('Warning'),
	'Configuration': _('Configuration'),
	'Version': _('Version'),
	'Last start': _('Last start'),
	'Memory': _('Memory'),
	'Memory trim': _('Memory trim'),
	'Ports': _('Ports'),
	'nftables': 'Nftables',
	'Policy routing': _('Policy routing'),
	'Flow offloading': _('Flow offloading'),
	'dnsmasq': 'Dnsmasq',
	'Queries through xray': _('Queries through xray'),
	'Remote DNS': _('Remote DNS'),
	'Clock': _('Clock'),
	'Watchdog': _('Watchdog'),
	'Direct': _('Direct'),
	'pool': _('Server list'),
	'Domain outside the lists (openwrt.org)': _('Domain outside the lists (openwrt.org)')
};

function checkName(n) {
	let m;

	if (NAMES[n])
		return NAMES[n];

	if ((m = /^(Geo source|Subscription|List) (.+)$/.exec(n || '')))
		return '%s %s'.format({ 'Geo source': _('Geo source'), 'Subscription': _('Subscription'), 'List': _('List') }[m[1]], m[2]);

	// "<section>: VPN server", "<section>: <server or domain>"
	if ((m = /^([^:]+): VPN server$/.exec(n || '')))
		return '%s: %s'.format(sec(m[1]), _('VPN server'));

	if ((m = /^([^:]+): (.+)$/.exec(n || '')))
		return '%s: %s'.format(sec(m[1]), m[2]);

	return n;
}

function checkDetail(d) {
	return tr(d);
}

const CSS = `
.mh-drow { border-bottom:1px solid var(--background-color-low, lightgray); }
.mh-drow > summary { display:flex; align-items:center; gap:8px; padding:7px 2px; cursor:pointer; list-style:none; }
.mh-drow > summary::-webkit-details-marker { display:none; }
.mh-drow > summary > b { flex:1 1 auto; }
.mh-drow-items { display:grid; grid-row-gap:3px; padding:0 0 8px 28px; }
.mh-item { display:grid; grid-template-columns:16px auto 1fr; grid-column-gap:8px; align-items:start; }
.mh-item > b { overflow-wrap:anywhere; }
.mh-item > div { word-break:break-word; }
/* On a phone the text of a check goes under its name, not in a narrow
   column beside it. */
@media (max-width: 600px) {
.mh-drow-items { padding-left:8px; }
.mh-item { grid-template-columns:16px 1fr; }
.mh-item > div { grid-column:2; }
}
/* The diagnostics, its logs and its report: a window of the size of the
   server list (Add connection), 1100 x 720 at most, its content scrolling
   inside; on a phone LuCI's dialog as it is. */
@media (min-width: 601px) {
#modal_overlay > .modal.mh-diag-modal { width:min(1100px, calc(100% - 32px)); max-width:none; max-height:min(720px, calc(100vh - 48px)); margin:24px auto; overflow:auto; }
}
.mh-log { height:min(60vh, 440px); overflow:auto; white-space:pre-wrap; font-size:12px; }
.mh-log-tools { display:flex; flex-wrap:wrap; gap:8px; align-items:center; margin:8px 0; }
.mh-log-tools select { width:auto; }
.mh-backup { display:grid; grid-row-gap:6px; padding:8px 0 12px; border-bottom:1px solid var(--background-color-low, lightgray); }
.mh-backup:last-of-type { border-bottom:0; }
.mh-backup .btn { justify-self:start; }
`;

return baseclass.extend({
	// a text of the router in the words of the page (the dashboard's errors)
	translate: tr,

	checks: [],
	done: {},
	running: false,
	acting: null,
	sys: {},
	node: null,
	list: null,

	// opts.state(): the dashboard data; opts.refresh(): reload it;
	// opts.redraw(): draw it again. Returns the styles for the dialogs.
	render(opts) {
		this.opts = opts;

		L.resolveDefault(callSysinfo(), {}).then((s) => { this.sys = s; });

		return E('style', CSS);
	},

	add(r) {
		if (r && r.checks)
			this.checks = this.checks.concat(r.checks);
		else if (r && r.error)
			this.checks.push({ group: 'system', name: 'Error', status: 'fail', detail: r.error });

		this.drawList();
	},

	run() {
		if (this.running)
			return Promise.resolve();

		this.running = true;
		this.checks = [];
		this.done = {};
		this.drawList();

		const request = (part, target) => callDiagnose(part, target).then((r) => {
			if (!r || r.error || !Array.isArray(r.checks) || !r.checks.length)
				throw new Error((r && r.error) || _('No diagnostic result'));
			this.add(r);
			return r;
		}).catch((e) => {
			this.add({ checks: [ { group: part === 'local' ? 'service' : part,
				name: target || _('Diagnostics'), status: 'fail', detail: e.message } ] });
			return {};
		});

		return request('local', '').then((r) => {
			this.done.local = true;
			let p = request('dns', '').then(() => { this.done.dns = true; this.drawList(); });
			for (const t of (r.targets || []))
				p = p.then(() => request('exit', t.id));
			return p;
		}).finally(() => {
			this.running = false;
			this.done = { local: true, dns: true, exit: true };
			this.drawList();
		});
	},

	act(name) {
		this.acting = name;
		this.opts.redraw();

		return callAction(name).finally(() => {
			this.acting = null;
			return this.opts.refresh();
		});
	},

	report() {
		const s = this.sys;
		const lines = [
			_('Mayhem diagnostics, %s').format(new Date().toLocaleString()),
			'Mayhem %s, xray %s, %s, %s'.format(s.mayhem || '?', s.xray || '?', s.openwrt || '?', s.model || '?')
		];

		for (const [ g, title ] of GROUPS) {
			const items = this.checks.filter((c) => c.group === g);

			if (!items.length)
				continue;

			lines.push('', '[' + title + ']');
			items.forEach((c) => lines.push('%s %s: %s'.format({ ok: '✔', warn: '!', fail: '✖' }[c.status] || '·', checkName(c.name), mh.ipText(checkDetail(c.detail)))));
		}

		return lines.join('\n');
	},

	copy() {
		const area = E('textarea', { 'style': 'width:100%;height:20em;font-family:monospace', 'readonly': '' }, this.report());

		ui.showModal(_('Diagnostics report'), [
			E('p', _('Copy the report and attach it to a question or a bug report. It holds no keys or passwords, but it does show your external addresses.')),
			area,
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': () => this.diagnostics(false) }, _('Back'))
			])
		], 'mh-diag-modal');

		area.select();
	},

	// --- diagnostics dialog ---------------------------------------------------------

	// The window of the dashboard's button "Diagnostics".
	diagnosticContent() {
		const s = this.sys;
		const versions = [ 'Mayhem ' + (s.mayhem || '?'), 'xray ' + (s.xray || '?'), s.openwrt, s.model ].filter(Boolean);
		this.list = E('div');
		return E('div', [
			E('div', { 'class': 'mh-small mh-muted mh-note' }, [
				E('span', _('Checks every part of the traffic path. External addresses are requested through each section, so you can see where the traffic really leaves.')),
				mh.ipEye()
			]),
			this.list,
			E('div', { 'class': 'mh-small mh-muted', 'style': 'margin-top:8px' }, versions.join(' · ')),
			E('div', { 'class': 'right', 'style': 'margin-top:8px' }, [
				E('button', { 'class': 'btn', 'click': ui.createHandlerFn(this, 'logs') }, _('Logs')), ' ',
				E('button', { 'class': 'btn cbi-button-action', 'click': ui.createHandlerFn(this, 'run') }, _('Run again')), ' ',
				E('button', { 'class': 'btn', 'click': ui.createHandlerFn(this, 'copy') }, _('Copy report'))
			])
		]);
	},

	diagnostics(fresh) {
		ui.showModal(_('Diagnostics'), [ this.diagnosticContent(),
			E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Back')))
		], 'mh-diag-modal');
		if (fresh !== false || !this.checks.length)
			return this.run();
		this.drawList();
	},

	// One line per part of the traffic path; the ones with problems are open.
	group(group, title, part) {
		const items = this.checks.filter((c) => c.group === group);
		const count = (st) => items.filter((c) => c.status === st).length;
		let state, desc;

		if (!this.done[part]) {
			state = 'busy';
			desc = _('Checking…');
		}
		else if (!items.length) {
			state = 'idle';
			desc = _('Nothing to check');
		}
		else if (count('fail')) {
			state = 'fail';
			desc = _('Problems found');
		}
		else if (count('warn')) {
			state = 'warn';
			desc = _('Works, with warnings');
		}
		else if (count('info')) {
			state = 'idle';
			desc = _('Some checks could not be confirmed');
		}
		else {
			state = 'ok';
			desc = _('All checks passed');
		}

		const icon = { idle: 'circle-idle', busy: 'loader', fail: 'circle-x', warn: 'circle-alert', ok: 'circle-check' }[state];
		const color = { idle: 'mh-muted', busy: 'mh-busy', fail: 'mh-fail', warn: 'mh-warn', ok: 'mh-ok' }[state];

		return E('details', { 'class': 'mh-drow', 'data-state': state, 'open': (state === 'fail' || state === 'warn') ? '' : null }, [
			E('summary', [
				E('span', { 'class': color }, mh.icon(icon)),
				E('b', title),
				E('span', { 'class': 'mh-small ' + color }, desc)
			]),
			E('div', { 'class': 'mh-drow-items mh-small' }, items.map((c) => E('div', {
				'class': 'mh-item ' + ({ ok: 'mh-ok', warn: 'mh-warn', fail: 'mh-fail' }[c.status] || 'mh-muted')
			}, [ mh.icon(ITEM_ICON[c.status] || 'circle-idle', true), E('b', checkName(c.name)), E('div', [ mh.ipSpan(checkDetail(c.detail), false) ]) ])))
		]);
	},

	drawList() {
		if (!this.list || !document.contains(this.list))
			return;

		// A line the user opened or closed by hand stays so while its result
		// is the same.
		const before = {};

		this.list.querySelectorAll('details').forEach((d) => { before[d.dataset.group] = [ d.dataset.state, d.open ]; });

		this.list.replaceChildren(...GROUPS.filter((g) => g[0] !== 'tunnels' || this.checks.some((c) => c.group === 'tunnels')).map((g) => {
			const el = this.group(g[0], g[1], g[2]);

			el.dataset.group = g[0];
			if (before[g[0]] && before[g[0]][0] === el.dataset.state)
				el.open = before[g[0]][1];

			return el;
		}));
	},

	// --- logs (from the diagnostics) -------------------------------------------------

	logs() {
		ui.showModal(_('Logs'), [
			this.logContent(),
			E('div', { 'class': 'right' },
				E('button', {
					'class': 'btn',
					'click': () => {
						this.stopLogs();
						this.diagnostics(false);
					}
				}, _('Back')))
		], 'mh-diag-modal');
		this.startLogs();
	},

	stopLogs() {
		if (this.logView) this.logView.stop();
	},

	startLogs() {
		if (this.logView) this.logView.start();
	},

	logContent() {
		this.stopLogs();
		let component = 'all', level = 'all', lines = 300, follow = true, timer = null, raw = '';
		try {
			const saved = window.localStorage.getItem('mayhem.log.filter.level');
			if ([ 'all', 'debug', 'info', 'warning', 'error' ].indexOf(saved) >= 0) level = saved;
		}
		catch (e) {}
		let active = false, busy = false, revision = 0, pending = false, first = true;
		const pre = E('pre', { 'class': 'mh-log' }, _('Loading…'));
		const error = E('div', { 'class': 'mh-fail', 'role': 'status' });
		const onIp = () => {
			const atEnd = pre.scrollTop + pre.clientHeight >= pre.scrollHeight - 20;
			const scroll = pre.scrollTop;
			pre.textContent = mh.ipText(raw || _('No messages yet.'));
			pre.scrollTop = atEnd ? pre.scrollHeight : scroll;
		};
		const schedule = () => {
			window.clearTimeout(timer);
			if (active && follow) timer = window.setTimeout(show, 5000);
		};
		const show = () => {
			window.clearTimeout(timer);
			if (!active) return Promise.resolve();
			if (busy) { pending = true; return Promise.resolve(); }
			if (document.hidden) { schedule(); return Promise.resolve(); }
			busy = true;
			pending = false;
			const mine = revision;
			return callLogs(component, lines, level).then((r) => {
				if (!active || mine !== revision) return;
				if (r.error || !Array.isArray(r.lines)) throw new Error(r.error || _('No log result'));
				const atEnd = first || pre.scrollTop + pre.clientHeight >= pre.scrollHeight - 20;
				const scroll = pre.scrollTop;
				raw = r.lines.join('\n');
				onIp();
				error.textContent = '';
				pre.scrollTop = atEnd ? pre.scrollHeight : scroll;
				first = false;
			}).catch((e) => {
				if (!active || mine !== revision) return;
				error.textContent = e.message || String(e);
				if (first) pre.textContent = '';
			}).finally(() => {
				busy = false;
				if (active && pending) show();
				else schedule();
			});
		};
		const change = () => { revision++; first = true; pre.textContent = _('Loading…'); raw = ''; show(); };
		const select = (opts, value, change) => E('select', { 'class': 'cbi-input-select', 'change': change },
			opts.map((o) => E('option', { 'value': o[0], 'selected': o[0] === value ? '' : null }, o[1])));
		this.logView = {
			start: () => {
				if (active) return;
				active = true;
				if (!first) onIp();
				document.addEventListener('mh-ip-change', onIp);
				show();
			},
			stop: () => {
				active = false;
				revision++;
				pending = false;
				window.clearTimeout(timer);
				document.removeEventListener('mh-ip-change', onIp);
			}
		};
		return E('div', [
			E('div', { 'class': 'mh-small mh-muted' }, _('Messages of Mayhem, xray and dnsmasq from the system log. At the debug level xray logs every connection and DNS query: turn it back down when you are done.')),
			E('div', { 'class': 'mh-log-tools' }, [
				select([ [ 'all', _('Everything') ], [ 'mayhem', 'Mayhem' ], [ 'xray', 'Xray' ], [ 'dnsmasq', 'Dnsmasq' ] ], component,
					(ev) => { component = ev.target.value; change(); }),
				E('label', [ _('Minimum displayed level') + ': ',
					select([ [ 'all', _('All levels') ], [ 'debug', 'debug' ], [ 'info', 'info' ], [ 'warning', 'warning' ], [ 'error', 'error' ] ], level,
						(ev) => {
							level = ev.target.value;
							try { window.localStorage.setItem('mayhem.log.filter.level', level); }
							catch (e) {}
							change();
						}) ]),
				select([ [ '100', _('100 lines') ], [ '300', _('300 lines') ], [ '1000', _('1000 lines') ] ], String(lines),
					(ev) => { lines = +ev.target.value; change(); }),
				E('label', [ E('input', { 'type': 'checkbox', 'checked': '', 'change': (ev) => {
					follow = ev.target.checked;
					window.clearTimeout(timer);
					if (follow) show();
				} }), ' ', _('Refresh every 5 seconds') ]),
				E('span', { 'class': 'mh-ip' }, [ E('span', { 'class': 'mh-small mh-muted' }, _('IP addresses')), mh.ipEye() ])
			]),
			error, pre
		]);
	},

	// --- backup ----------------------------------------------------------------------
	// All settings in one JSON file; subscriptions and server keys only when
	// asked for. Restoring a file without them keeps the router's own.

	backup() {
		const links = E('input', { 'type': 'checkbox', 'checked': '' });
		const file = E('input', { 'type': 'file', 'accept': '.json,application/json', 'style': 'display:none' });
		const found = E('div');

		const download = () => callExport(links.checked).then((b) => {
			if (!b || b.mayhem_backup !== 1) {
				ui.addNotification(null, E('p', _('The router did not return a backup.')), 'error');
				return;
			}

			const day = new Date().toISOString().slice(0, 10);
			const a = E('a', {
				'href': URL.createObjectURL(new Blob([ JSON.stringify(b, null, '\t') ], { 'type': 'application/json' })),
				'download': 'mayhem-%s%s.json'.format(day, b.connections ? '' : '-no-keys')
			});

			document.body.appendChild(a);
			a.click();
			window.setTimeout(() => { URL.revokeObjectURL(a.href); a.remove(); }, 1000);
		});

		const restore = (b) => callImport(b).then((r) => {
			if (r.error) {
				ui.addNotification(null, E('p', r.error), 'error');
				return;
			}

			ui.hideModal();
			ui.addNotification(null, E('p', r.kept_connections
				? _('Settings restored; the subscriptions and server keys of this router are kept. Mayhem applies them now.')
				: _('Settings restored. Mayhem applies them now.')), 'info');
			window.setTimeout(() => this.opts.refresh(), 3000);
		});

		file.addEventListener('change', () => {
			const f = file.files[0];

			if (!f)
				return;

			f.text().then((t) => {
				let b;

				try {
					b = JSON.parse(t);
				}
				catch (e) {
					b = null;
				}

				if (!b || b.mayhem_backup !== 1 || !Array.isArray(b.sections)) {
					found.replaceChildren(E('p', { 'class': 'mh-fail' }, _('This file is not a Mayhem backup.')));
					return;
				}

				found.replaceChildren(
					E('p', [
						E('b', f.name), E('br'),
						_('Made %s, Mayhem %s.').format(b.created ? new Date(b.created * 1000).toLocaleString() : '?', b.version || '?'), ' ',
						b.connections ? _('With subscriptions and server keys.') : _('Without subscriptions and server keys: the ones of this router stay.')
					]),
					E('p', { 'class': 'mh-warn' }, _('All current settings of Mayhem are replaced.')),
					E('button', { 'class': 'btn cbi-button-negative', 'click': ui.createHandlerFn(this, restore, b) }, _('Restore'))
				);
			});
		});

		ui.showModal(_('Backup'), [
			E('div', { 'class': 'mh-backup' }, [
				E('b', _('Export')),
				E('div', { 'class': 'mh-small' }, _('One file with every setting of Mayhem: sections and their rules, DNS, geo sources, settings and rule list files. Downloaded data is fetched again after a restore.')),
				E('label', [ links, ' ', _('With connections: subscriptions, server keys and HWID') ]),
				mh.button({ icon: 'download', cls: 'cbi-button-action', text: _('Download the backup'), click: ui.createHandlerFn(this, download) })
			]),
			E('div', { 'class': 'mh-backup' }, [
				E('b', _('Import')),
				E('div', { 'class': 'mh-small' }, _('Restores a backup file. A backup without connections keeps the subscriptions and server keys this router has.')),
				file,
				mh.button({ icon: 'upload', text: _('Choose a file…'), click: () => file.click() }),
				found
			]),
			E('div', { 'class': 'right' }, E('button', { 'class': 'btn', 'click': ui.hideModal }, _('Back')))
		]);
	},

	// --- buttons ---------------------------------------------------------------------

	controls() {
		const d = this.opts.state() || {};
		const any = this.acting != null;
		const btn = (name, icon, cls, text) => mh.button({
			icon: icon, cls: cls, text: text, busy: this.acting === name, disabled: any,
			click: ui.createHandlerFn(this, 'act', name)
		});

		return [
			btn('restart', 'restart', 'cbi-button-apply', _('Restart Mayhem')),
			d.running ? btn('stop', 'stop', 'cbi-button-remove', _('Stop Mayhem'))
				: btn('start', 'play', 'cbi-button-save', _('Start Mayhem')),
			d.autostart ? btn('autostart_off', 'pause', 'cbi-button-remove', _('Turn autostart off'))
				: btn('autostart_on', 'play', 'cbi-button-save', _('Turn autostart on'))
		];
	}
});
