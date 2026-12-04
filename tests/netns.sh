#!/bin/sh
# End-to-end test in network namespaces (needs root, iproute2, nftables with
# TPROXY, curl, python3, ucode and xray):
#
#   client (192.168.1.2) --- router: Mayhem + xray --- wan: web, 2 DNS, proxy server
#
#   sudo UCODE=ucode XRAY=/path/to/xray tests/netns.sh
#
# The web server answers with the source address it sees, which tells the path:
#   192.168.1.2  not intercepted (kernel direct)
#   45.0.0.1     xray direct (router WAN address)
#   45.0.0.3     through proxy server A
#   45.0.0.8     through proxy server B

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FILES="$ROOT/mayhem/files"
UCODE="${UCODE:-ucode}"
XRAY="${XRAY:-xray}"
WORK="$(mktemp -d)"
fail=0

export MAYHEM_LIB_DIR="$FILES/usr/share/mayhem"
export MAYHEM_RUN_DIR="$WORK/run"
# A real dnsmasq runs in the router namespace (tunnel sections need its nftset).
export MAYHEM_DNSMASQ_INIT="$WORK/dnsmasq-init"
export MAYHEM_DNSMASQ_DIRS="$WORK/dnsmasq.d"
# dnsmasq's upstream servers: xray-run switches this file between xray and the
# provider's DNS (resolv.conf.auto) and sends dnsmasq a SIGHUP.
export MAYHEM_DNS_SERVERS="$WORK/dns.servers"
export MAYHEM_RESOLV_AUTO="$WORK/resolv.conf.auto"
export MAYHEM_XRAY_BIN="$XRAY"
# Like /etc/mayhem on a fresh router, the parent of these does not exist yet.
export MAYHEM_GEO_DIR="$WORK/etc/geo"
export MAYHEM_LISTS_DIR="$WORK/etc/lists"
export MAYHEM_TMP_DIR="$WORK"
# The rules the kill switch holds the traffic with while Mayhem is off (on
# flash on a router).
export MAYHEM_HOLD_DIR="$WORK/hold"

SS_KEY='AAECAwQFBgcICQoLDA0ODw=='
SS_LINK='ss://2022-blake3-aes-128-gcm:AAECAwQFBgcICQoLDA0ODw%3D%3D@45.0.0.3:8443#srv'
SS_LINK_A='ss://2022-blake3-aes-128-gcm:AAECAwQFBgcICQoLDA0ODw%3D%3D@45.0.0.3:8443#A'
SS_LINK_B='ss://2022-blake3-aes-128-gcm:AAECAwQFBgcICQoLDA0ODw%3D%3D@45.0.0.3:8444#B'
SS_LINK_C='ss://2022-blake3-aes-128-gcm:AAECAwQFBgcICQoLDA0ODw%3D%3D@45.0.0.3:8445#C'

ok() { printf 'ok   %s\n' "$1"; }
bad() {
	printf 'FAIL %s\n' "$1"
	fail=1
	# On GitHub the failure also becomes an annotation of the run.
	if [ -n "${GITHUB_ACTIONS:-}" ]; then
		printf '::error title=%s::%s\n' "$(basename "$0")" "$(printf '%s' "$1" | awk 'BEGIN { ORS = "%0A" } { gsub(/%/, "%25"); print }')"
	fi
}

expect() {
	# $1 description, $2 expected answer, rest: curl arguments
	local what="$1" want="$2" got
	shift 2
	got="$(ip netns exec client curl -s -m 4 "$@" 2>/dev/null)" || got="failed"
	if [ "$got" = "$want" ]; then ok "$what"; else bad "$what: expected $want, got $got"; fi
}

dns() {
	# $1 namespace, $2 server, $3 port, $4 name -> prints the A answer
	ip netns exec "$1" python3 - "$2" "$3" "$4" <<'PY'
import socket, struct, sys
server, port, name = sys.argv[1], int(sys.argv[2]), sys.argv[3]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(5)
q = struct.pack('>HHHHHH', 7, 0x100, 1, 0, 0, 0) + b''.join(bytes([len(p)]) + p.encode() for p in name.split('.')) + b'\x00' + struct.pack('>HH', 1, 1)
s.sendto(q, (server, port))
try:
    d = s.recv(512)
    print(socket.inet_ntoa(d[-4:]) if struct.unpack('>H', d[6:8])[0] else 'none')
except Exception:
    print('timeout')
PY
}

expect_one_of() {
	# $1 description, $2 space-separated allowed answers, rest: curl arguments
	local what="$1" allowed="$2" got
	shift 2
	got="$(ip netns exec client curl -s -m 4 "$@" 2>/dev/null)" || got="failed"
	case " $allowed " in
		*" $got "*) ok "$what ($got)" ;;
		*) bad "$what: expected one of $allowed, got $got" ;;
	esac
}

uc() {
	"$UCODE" -L "$FILES/usr/share/ucode/*.uc" ${UCODE_LIB:+-L "$UCODE_LIB"} "$@"
}

rpc() {
	# $1 method, $2 JSON arguments: calls the LuCI backend inside the router namespace
	ip netns exec router "$UCODE" -L "$FILES/usr/share/ucode/*.uc" ${UCODE_LIB:+-L "$UCODE_LIB"} \
		"$WORK/rpc.uc" "$ROOT/luci-app-mayhem/root/usr/share/rpcd/ucode/luci.mayhem" "$1" "${2:-null}"
}

udp() {
	# $1 number of UDP flows from the client, each from a new port, to the
	# echo server -> prints the first answer
	ip netns exec client python3 - "$1" <<'PY'
import socket, sys
first = None
for i in range(int(sys.argv[1])):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3)
    s.sendto(b'hi', ('45.0.0.2', 9999))
    try:
        d = s.recv(64).decode()
    except Exception:
        d = 'timeout'
    first = first or d
    s.close()
print(first)
PY
}

expect_dns() {
	local got
	got="$(dns "$2" "$3" "$4" "$5")"
	if [ "$got" = "$6" ]; then ok "$1"; else bad "$1: expected $6, got $got"; fi
}

expect_fake() {
	# $1 description, $2 namespace, $3 server, $4 port, $5 name: a fake address
	local got
	got="$(dns "$2" "$3" "$4" "$5")"
	case "$got" in
		198.1[89].*) ok "$1" ;;
		*) bad "$1: expected an address from 198.18.0.0/15, got $got" ;;
	esac
}

site() {
	# $1 domain -> curl arguments: the client resolves it through the router's
	# dnsmasq, as a device does, and connects to the answer
	printf -- '--resolve %s:8080:%s http://%s:8080/' "$1" "$(dns client 192.168.1.1 53 "$1")" "$1"
}

cleanup() {
	local n p
	for n in client router wan tunnel; do
		for p in $(ip netns pids "$n" 2>/dev/null); do kill "$p" 2>/dev/null; done
		ip netns del "$n" 2>/dev/null
	done
	rm -f /tmp/dnsmasq.d/mayhem.conf
	rm -rf "$WORK"
}

trap cleanup EXIT

start_mayhem() {
	# $1 model file, or "uci" to read $MAYHEM_UCI_DIR
	# The run directory as the init script makes it (root's only).
	# shellcheck disable=SC2016 # expanded by the inner shell
	sh -c '. "$MAYHEM_LIB_DIR/lib.sh"; mayhem_run_dir'

	if [ "$1" = uci ]; then
		uc "$FILES/usr/share/mayhem/gen.uc" --out "$MAYHEM_RUN_DIR" 2>/dev/null || { bad "generator"; return 1; }
	else
		uc "$FILES/usr/share/mayhem/gen.uc" --model "$1" --out "$MAYHEM_RUN_DIR" 2>/dev/null || { bad "generator"; return 1; }
	fi
	# Like the init script: dnsmasq gets Mayhem's file (restarted only when it
	# changed), then xray-run switches its servers to xray.
	# shellcheck disable=SC2016 # expanded by the inner shell
	ip netns exec router sh -c '. "$MAYHEM_LIB_DIR/lib.sh"; mayhem_dns_up' >> "$WORK/run.log" 2>&1
	ip netns exec router "$FILES/usr/libexec/mayhem/xray-run" > "$WORK/run.log" 2>&1 &

	local i=0
	# Ready once xray-run has put the interception up (the table alone may
	# be a hold of the kill switch from before).
	while [ "$i" -lt 20 ]; do
		[ -f "$MAYHEM_RUN_DIR/active" ] && ip netns exec router nft list table inet mayhem >/dev/null 2>&1 && return 0
		sleep 1
		i=$((i + 1))
	done

	bad "Mayhem did not start"
	tail -n 20 "$WORK/run.log"
	return 1
}

stop_mayhem() {
	local p
	for p in $(ip netns pids router); do
		[ "$(cat "/proc/$p/comm" 2>/dev/null)" = xray-run ] && kill -TERM "$p"
	done
	sleep 2
}

proc_in() {
	# pid of process named $2 in namespace $1
	local p
	for p in $(ip netns pids "$1"); do
		[ "$(cat "/proc/$p/comm" 2>/dev/null)" = "$2" ] && { echo "$p"; return; }
	done
}

hold() {
	# The kill switch while Mayhem is off. $1: the kill switch (1/0), $2: what
	# to run with lib.sh; procd does not run Mayhem (init-stub).
	# shellcheck disable=SC2016 # expanded by the inner shell
	ip netns exec router env MAYHEM_KS="$1" MAYHEM_KS_HOLD="${HOLD_OPT:-$1}" MAYHEM_INIT="$WORK/init-stub" sh -c '. "$MAYHEM_LIB_DIR/lib.sh"; '"$2"
}

# --- network ------------------------------------------------------------------

cleanup 2>/dev/null
WORK="$(mktemp -d)"
mkdir -p "$MAYHEM_RUN_DIR"

for n in client router wan tunnel; do
	if ! ip netns add "$n" || ! ip -n "$n" link set lo up; then
		echo "cannot create namespaces"
		exit 1
	fi
done

ip link add c0 netns client type veth peer name br-lan netns router
ip link add wan0 netns router type veth peer name w0 netns wan
ip -n client addr add 192.168.1.2/24 dev c0
ip -n client link set c0 up
ip -n client route add default via 192.168.1.1
ip -n router addr add 192.168.1.1/24 dev br-lan
ip -n router link set br-lan up
ip -n router addr add 45.0.0.1/24 dev wan0
ip -n router link set wan0 up
ip -n router route add default via 45.0.0.2
for a in 2 3 4 6 7 8 9; do ip -n wan addr add "45.0.0.$a/24" dev w0; done
ip -n wan link set w0 up
ip -n wan route add 192.168.1.0/24 via 45.0.0.1
ip netns exec router sysctl -qw net.ipv4.ip_forward=1

# A stand-in for a VPN tunnel: router tun0 <-> tunnel namespace, which
# masquerades to the wan as 45.0.1.1. proxy_arp makes "dev tun0" routes work
# on the veth the way they do on a point-to-point WireGuard device.
ip link add tun0 netns router type veth peer name t0 netns tunnel
ip link add tw0 netns tunnel type veth peer name w1 netns wan
ip -n router addr add 10.99.0.1/24 dev tun0
ip -n router link set tun0 up
ip -n tunnel addr add 10.99.0.2/24 dev t0
ip -n tunnel link set t0 up
ip -n tunnel addr add 45.0.1.1/24 dev tw0
ip -n tunnel link set tw0 up
ip -n wan addr add 45.0.1.2/24 dev w1
ip -n wan link set w1 up
ip -n tunnel route add default via 45.0.1.2
ip -n tunnel route add 192.168.1.0/24 via 10.99.0.1
ip netns exec tunnel sysctl -qw net.ipv4.ip_forward=1
ip netns exec tunnel sysctl -qw net.ipv4.conf.t0.proxy_arp=1
ip netns exec tunnel nft -f - <<'NFT'
table ip nat {
	chain post {
		type nat hook postrouting priority srcnat; policy accept;
		oifname "tw0" masquerade
	}
}
NFT

mkdir -p "$MAYHEM_DNSMASQ_DIRS"
printf '#!/bin/sh\n# Mayhem does not run for procd\nexit 1\n' > "$WORK/init-stub"
chmod +x "$WORK/init-stub"
echo 'nameserver 45.0.0.2' > "$MAYHEM_RESOLV_AUTO"
cat > "$MAYHEM_DNSMASQ_INIT" <<EOF
#!/bin/sh
# runs inside the router namespace, like the real init script would
[ "\$1" = enabled ] && exit 1
[ -f "$WORK/dnsmasq.pid" ] && kill "\$(cat "$WORK/dnsmasq.pid")" 2>/dev/null
sleep 0.3
exec dnsmasq --conf-file=/dev/null --conf-dir="$MAYHEM_DNSMASQ_DIRS" --listen-address=192.168.1.1,127.0.0.1 \
	--bind-interfaces --port=53 --pid-file="$WORK/dnsmasq.pid" --user=root --no-hosts
EOF
chmod +x "$MAYHEM_DNSMASQ_INIT"

cat > "$WORK/web.py" <<'PY'
import http.server, sys, time
WORK = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/204':
            self.send_response(204); self.end_headers(); return
        if self.path == '/slow':
            # 10 KB over 5 seconds: a connection that lasts through a reload
            self.send_response(200); self.send_header('Content-Length', '10240'); self.end_headers()
            for i in range(10):
                self.wfile.write(b'x' * 1024); self.wfile.flush(); time.sleep(0.5)
            return
        if self.path.startswith('/files/'):
            try:
                b = open(WORK + '/files/' + self.path[7:].replace('/', ''), 'rb').read()
            except OSError:
                self.send_response(404); self.end_headers(); return
            with open(WORK + '/files.log', 'a') as f:
                f.write('%s %s\n' % (self.client_address[0], self.path))
            self.send_response(200)
        elif self.path == '/sub':
            with open(WORK + '/sub.log', 'a') as f:
                f.write('source: %s\n' % self.client_address[0])
                for k, v in self.headers.items():
                    f.write('%s: %s\n' % (k.lower(), v))
            b = open(WORK + '/sub.txt', 'rb').read()
            self.send_response(200)
            self.send_header('subscription-userinfo', 'upload=10; download=20; total=1000; expire=1798761600')
            self.send_header('profile-title', 'Test sub')
            self.send_header('profile-update-interval', '6')
        else:
            b = self.client_address[0].encode()
            self.send_response(200)
        self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(('0.0.0.0', 8080), H).serve_forever()
PY

cat > "$WORK/rpc.uc" <<'UC'
const plugin = loadfile(ARGV[0])();
const m = plugin['luci.mayhem'][ARGV[1]];
print(sprintf('%J\n', m.call({ args: json(ARGV[2] ?? 'null') ?? {} })));
UC

cat > "$WORK/dns.py" <<'PY'
import socket, struct, sys
bind_ip, answer = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind((bind_ip, 53))
while True:
    data, addr = s.recvfrom(512)
    qid = struct.unpack('>H', data[:2])[0]
    i = 12
    labels = []
    while data[i]:
        labels.append(data[i+1:i+1+data[i]])
        i += data[i] + 1
    qtype = struct.unpack('>H', data[i+1:i+3])[0]
    reply_ip = '45.0.0.7' if b'.'.join(labels).endswith(b'shared-direct.test') else answer
    ans = b'\xc0\x0c' + struct.pack('>HHIH', 1, 1, 60, 4) + socket.inet_aton(reply_ip) if qtype == 1 else b''
    s.sendto(struct.pack('>HHHHHH', qid, 0x8180, 1, 1 if ans else 0, 0, 0) + data[12:i+5] + ans, addr)
PY

cat > "$WORK/server.json" <<EOF
{ "log": { "loglevel": "warning" },
  "dns": { "hosts": { "youtube.test": "45.0.0.2", "www.youtube.test": "45.0.0.2", "mytube2.example": "45.0.0.2",
    "www.yt.test": "45.0.0.2", "mytubekw.example": "45.0.0.2", "listed.test": "45.0.0.2" } },
  "inbounds": [
    { "tag": "a", "listen": "45.0.0.3", "port": 8443, "protocol": "shadowsocks",
      "settings": { "method": "2022-blake3-aes-128-gcm", "password": "$SS_KEY", "network": "tcp,udp" } },
    { "tag": "b", "listen": "45.0.0.3", "port": 8444, "protocol": "shadowsocks",
      "settings": { "method": "2022-blake3-aes-128-gcm", "password": "$SS_KEY", "network": "tcp,udp" } },
    { "tag": "c", "listen": "45.0.0.3", "port": 8445, "protocol": "shadowsocks",
      "settings": { "method": "2022-blake3-aes-128-gcm", "password": "$SS_KEY", "network": "tcp,udp" } } ],
  "outbounds": [
    { "tag": "out-a", "protocol": "freedom", "sendThrough": "45.0.0.3", "streamSettings": { "sockopt": { "domainStrategy": "UseIP" } } },
    { "tag": "out-b", "protocol": "freedom", "sendThrough": "45.0.0.8", "streamSettings": { "sockopt": { "domainStrategy": "UseIP" } } },
    { "tag": "out-c", "protocol": "freedom", "sendThrough": "45.0.0.9", "streamSettings": { "sockopt": { "domainStrategy": "UseIP" } } } ],
  "routing": { "rules": [ { "inboundTag": [ "b" ], "outboundTag": "out-b" }, { "inboundTag": [ "c" ], "outboundTag": "out-c" } ] } }
EOF

# UDP echo: answers with the source address it sees, like the web server.
cat > "$WORK/echo.py" <<'PY'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(('45.0.0.2', 9999))
while True:
    data, addr = s.recvfrom(512)
    s.sendto(addr[0].encode(), addr)
PY

ip netns exec wan python3 "$WORK/web.py" "$WORK" >/dev/null 2>&1 &
ip netns exec wan python3 "$WORK/echo.py" >/dev/null 2>&1 &
ip netns exec wan python3 "$WORK/dns.py" 45.0.0.2 45.0.0.2 >/dev/null 2>&1 &
ip netns exec wan python3 "$WORK/dns.py" 45.0.0.4 45.0.0.7 >/dev/null 2>&1 &
ip netns exec wan "$XRAY" run -c "$WORK/server.json" > "$WORK/server.log" 2>&1 &
sleep 2

# --- "only matched lists" mode -------------------------------------------------------

cat > "$WORK/lists.json" <<EOF
{
  "settings": { "mode": "lists", "interface": [ "br-lan" ], "ip_family": "ipv4_only", "log_level": "warning" },
  "dns": { "domestic": [ "45.0.0.2" ], "remote": [ "45.0.0.4" ], "via_proxy": "1", "proxy_section": "main", "hijack": "1" },
  "sections": [
    { ".name": "ads", "type": "block", "enabled": "1", "domain": [ "ads.test" ] },
    { ".name": "main", "type": "proxy", "enabled": "1", "link": "$SS_LINK",
      "domain": [ "youtube.test", "keyword:tube2" ], "ip": [ "45.0.0.7" ] },
    { ".name": "ru", "type": "exclusion", "enabled": "1", "ip": [ "45.0.0.6" ] }
  ],
  "runtime": { "wan_dns": [ "45.0.0.2" ], "ipv6": false, "mem_total_kb": 262144 }
}
EOF

echo "== lists mode: only listed traffic reaches xray"
if start_mayhem "$WORK/lists.json"; then
	# Server keys stay root's; dnsmasq's files stay readable for dnsmasq.
	perm="$(stat -c %a "$MAYHEM_RUN_DIR") $(stat -c %a "$MAYHEM_DNSMASQ_DIRS/mayhem.conf") $(stat -c %a "$MAYHEM_DNS_SERVERS")"
	if [ "$perm" = "700 644 644" ]; then
		ok "run directory 700, dnsmasq's files 644"
	else
		bad "permissions (run directory, dnsmasq file, servers file): $perm"
	fi
	expect "no rule -> kernel direct, past xray" 192.168.1.2 http://45.0.0.2:8080/
	expect "domain -> proxy" 45.0.0.3 $(site youtube.test)
	expect "subdomain -> proxy" 45.0.0.3 $(site www.youtube.test)
	expect "keyword -> proxy" 45.0.0.3 $(site mytube2.example)
	expect "block section" failed $(site ads.test)
	expect "other domain -> kernel direct" 192.168.1.2 $(site other.test)
	expect "IP rule -> proxy" 45.0.0.3 http://45.0.0.7:8080/
	expect "exclusion IP -> kernel direct" 192.168.1.2 http://45.0.0.6:8080/
	expect_fake "proxy domain -> fake address from xray" router 127.0.0.1 12753 youtube.test
	expect_dns "other domain -> domestic DNS" router 127.0.0.1 12753 other.test 45.0.0.2
	expect_fake "DNS to 1.2.3.4:53 is intercepted" client 1.2.3.4 53 youtube.test
	expect_dns "DNS to 8.8.8.8:53 is intercepted" client 8.8.8.8 53 vk.test 45.0.0.2

	got="$(udp 1)"
	if [ "$got" = 192.168.1.2 ]; then ok "UDP, no rule -> kernel direct, past xray"; else bad "UDP, no rule -> kernel direct: got $got"; fi

	kill -9 "$(proc_in router xray)" 2>/dev/null
	sleep 2
	if ip netns exec router nft list table inet mayhem >/dev/null 2>&1; then
		bad "rules removed after xray crash"
	else
		ok "rules removed after xray crash"
	fi
	expect "traffic goes direct while xray is down" 192.168.1.2 http://45.0.0.2:8080/
fi
stop_mayhem

# --- "everything through proxy" mode ---------------------------------------------

cat > "$WORK/global.json" <<EOF
{
  "settings": { "mode": "global", "default_section": "main", "interface": [ "br-lan" ], "ip_family": "prefer_ipv4" },
  "dns": { "domestic": [ "45.0.0.2" ], "remote": [ "45.0.0.4" ], "hijack": "1" },
  "sections": [
    { ".name": "main", "type": "proxy", "enabled": "1", "link": "$SS_LINK" },
    { ".name": "ru", "type": "exclusion", "enabled": "1", "domain": [ "gosuslugi.test" ], "ip": [ "45.0.0.6" ] }
  ],
  "runtime": { "wan_dns": [ "45.0.0.2" ], "ipv6": false, "mem_total_kb": 262144 }
}
EOF

echo "== global mode"
if start_mayhem "$WORK/global.json"; then
	expect "no rule -> proxy" 45.0.0.3 http://45.0.0.2:8080/
	expect "exclusion domain -> xray direct" 45.0.0.1 -H 'Host: gosuslugi.test' http://45.0.0.2:8080/
	expect "exclusion IP -> kernel direct" 192.168.1.2 http://45.0.0.6:8080/
	expect_dns "exclusion domain -> domestic DNS" client 1.1.1.1 53 gosuslugi.test 45.0.0.2
	expect_dns "other domain -> remote DNS" client 1.1.1.1 53 anything.test 45.0.0.7
	expect "excluded domain resolved by the router -> kernel direct, past xray" 192.168.1.2 $(site gosuslugi.test)
	expect "address of another site -> proxy" 45.0.0.3 $(site anything.test)

	# Internal DNS now uses Xray's default idle policy. Its sessions must
	# outlive the short 4-second policy that Mayhem used to force.
	dns_sessions() {
		ip netns exec router curl -s '127.0.0.1:12781/debug/pprof/goroutine?debug=1' |
			awk '/^[0-9]+ @/ { n = $1 } /proxy\/dns\.\(\*outboundConn\)\.Read/ { s += n } END { print s + 0 }'
	}
	i=0
	while [ "$i" -lt 40 ]; do dns router 127.0.0.1 12753 "q$i.test" >/dev/null; i=$((i + 1)); done
	open="$(dns_sessions)"
	sleep 10
	left="$(dns_sessions)"
	if [ "$open" -ge 30 ] && [ "$left" -ge 30 ]; then
		ok "DNS sessions keep the core idle policy ($open -> $left after 10 s)"
	else
		bad "DNS sessions do not keep the core idle policy: $open -> $left"
	fi
fi
stop_mayhem

# FakeDNS: the client only ever sees a fake address, yet an exclusion by the
# real IP (remote DNS answers 45.0.0.7 for every name) must still go direct.
cat > "$WORK/fakedns.json" <<EOF
{
  "settings": { "mode": "global", "default_section": "main", "interface": [ "br-lan" ], "ip_family": "ipv4_only" },
  "dns": { "domestic": [ "45.0.0.2" ], "remote": [ "45.0.0.4" ], "hijack": "1", "fakedns": "1" },
  "sections": [
    { ".name": "main", "type": "proxy", "enabled": "1", "link": "$SS_LINK" },
    { ".name": "ru", "type": "exclusion", "enabled": "1", "ip": [ "45.0.0.7" ], "domain": [ "excl.test" ] }
  ],
  "runtime": { "wan_dns": [ "45.0.0.2" ], "ipv6": false, "mem_total_kb": 262144 }
}
EOF

echo "== global mode with FakeDNS"
if start_mayhem "$WORK/fakedns.json"; then
	fake="$(dns client 1.1.1.1 53 site.test)"
	case "$fake" in
		198.1[89].*) ok "domain -> fake address $fake" ;;
		*) bad "domain -> fake address: got $fake" ;;
	esac
	expect "fake address, excluded real IP -> xray direct" 45.0.0.1 --resolve "site.test:8080:$fake" http://site.test:8080/
	expect "real excluded IP -> kernel direct" 192.168.1.2 http://45.0.0.7:8080/
	expect "excluded domain -> kernel direct, past xray" 192.168.1.2 $(site excl.test)

	# dnsmasq asks xray for the router's own lookups too (curl, apk, opkg).
	rfake="$(dns router 127.0.0.1 12753 own.test)"
	got="$(ip netns exec router curl -s -m 4 --resolve "own.test:8080:$rfake" http://own.test:8080/ 2>/dev/null)" || got="failed"
	if [ "$got" = 45.0.0.1 ]; then
		ok "router's own connection to a fake address -> xray"
	else
		bad "router's own connection to fake address $rfake: expected 45.0.0.1, got $got"
	fi
fi
stop_mayhem


# --- subscriptions and server choice ------------------------------------------------

export MAYHEM_UCI_DIR="$WORK/uci"
export MAYHEM_SUBS_DIR="$WORK/subs"
mkdir -p "$MAYHEM_UCI_DIR" "$MAYHEM_SUBS_DIR"
printf '%s\n%s\n' "$SS_LINK_A" "$SS_LINK_B" | base64 | tr -d '\n' > "$WORK/sub.txt"

write_uci() {
	# $1 server choice lines for the section, $2 how to download the subscription
	# Editing rules on a router preserves this private setting. Rebuilding
	# the fixture must not accidentally request another reconnect.
	local epoch
	epoch="$(sed -n '/^[[:space:]]*option reconnect_epoch /p' "$MAYHEM_UCI_DIR/mayhem" 2>/dev/null)"
	{
		printf '%s\n' \
			"config settings 'settings'" \
			"	option enabled '1'" \
			"	option mode 'lists'" \
			"	list interface 'br-lan'" \
			"	option ip_family 'ipv4_only'" \
			"	option probe_url 'http://45.0.0.2:8080/204'" \
			"	option probe_interval '1m'" \
			"	option ip_check_url 'http://45.0.0.2:8080/'" \
			"$epoch" \
			"" \
			"config dns 'dns'" \
			"	list domestic '45.0.0.2'" \
			"	list remote '45.0.0.4'" \
			"" \
			"config device 'device'" \
			"	option hwid 'TESTHWID12345678'" \
			"	option user_agent 'Happ/3.13.0'" \
			"	option model 'Test Router'" \
			"" \
			"config subscription 'mysub'" \
			"	option url 'http://45.0.0.2:8080/sub'" \
			"	option update_via '$2'" \
			"	option update_section 'main'" \
			"" \
			"config section 'main'" \
			"	option type 'proxy'" \
			"	list subscription 'mysub'" \
			"	list domain 'youtube.test'"
		printf '%s\n' "$1"
	} > "$MAYHEM_UCI_DIR/mayhem"
}

sub_update() {
	ip netns exec router "$UCODE" -L "$FILES/usr/share/ucode/*.uc" ${UCODE_LIB:+-L "$UCODE_LIB"} \
		"$FILES/usr/share/mayhem/sub.uc" update --force
}

tag_of() {
	# $1 server name in section main -> its tag
	python3 -c 'import json, sys; s = json.load(open(sys.argv[1]))["sections"]["main"]
print([n["tag"] for n in s["nodes"] if n["name"] == sys.argv[2]][0])' "$MAYHEM_RUN_DIR/nodes.json" "$1" 2>/dev/null
}

# lib.sh runs "ucode" like on the router, where the modules are in place.
# The wrapper is first in PATH, so it calls ucode by its full path.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/ucode" <<EOF
#!/bin/sh
exec "$(command -v "$UCODE")" -L '$FILES/usr/share/ucode/*.uc' ${UCODE_LIB:+-L "$UCODE_LIB"} "\$@"
EOF
chmod +x "$WORK/bin/ucode"

reload_live() {
	# what /etc/init.d/mayhem reload does before procd looks at the files
	uc "$FILES/usr/share/mayhem/gen.uc" --out "$MAYHEM_RUN_DIR" 2>/dev/null &&
		ip netns exec router env PATH="$WORK/bin:$PATH" sh -c ". '$FILES/usr/share/mayhem/lib.sh'; mayhem_live_update; mayhem_net_refresh; mayhem_dns_up"
}

select_node() {
	# The namespace harness has no procd. Run its reload/start lifecycle
	# explicitly when the choice changes xray.key, as procd does on OpenWrt.
	local out
	out="$(rpc select_node "{\"section\":\"$1\",\"tag\":\"$2\"}")"
	case "$out" in *'"ok": true'*) ;; *) printf '%s\n' "$out"; return 1 ;; esac
	reload_live || return 1
	if ! cmp -s "$MAYHEM_RUN_DIR/xray.key" "$MAYHEM_RUN_DIR/running.xray.key"; then
		stop_mayhem
		start_mayhem uci || return 1
	fi
	printf '%s\n' "$out"
}

outbounds() {
	ip netns exec router "$XRAY" api lso --server=127.0.0.1:12780 2>/dev/null
}

echo "== subscriptions and server choice"
write_uci "	option select 'auto'" direct
out="$(sub_update)"
rc=$?
case "$out" in
	*'"ok": true'*'"nodes": 2'*) ok "subscription downloaded, 2 servers" ;;
	*) bad "subscription download: $out" ;;
esac
if [ "$rc" = 3 ]; then ok "first download reports a change"; else bad "first download exit code: $rc"; fi
if grep -q '^x-hwid: TESTHWID12345678$' "$WORK/sub.log" && grep -q '^user-agent: Happ/3.13.0$' "$WORK/sub.log" &&
   grep -q '^x-device-model: Test Router$' "$WORK/sub.log" && grep -q '^x-device-os: Android$' "$WORK/sub.log"; then
	ok "device headers sent"
else
	bad "device headers sent"
fi
before="$(stat -c %y "$MAYHEM_SUBS_DIR/mysub.json")"
sub_update >/dev/null
rc=$?
if [ "$rc" = 0 ]; then ok "unchanged subscription does not ask for a reload"; else bad "unchanged subscription exit code: $rc"; fi
if [ "$(stat -c %y "$MAYHEM_SUBS_DIR/mysub.json")" = "$before" ]; then
	ok "unchanged subscription is not rewritten on flash"
else
	bad "unchanged subscription was rewritten"
fi

if start_mayhem uci; then
	expect_one_of "automatic choice uses a subscription server" "45.0.0.3 45.0.0.8" $(site youtube.test)

	i=0
	while [ "$i" -lt 20 ] && ! rpc dashboard | grep -q '"delay": [0-9]'; do sleep 1; i=$((i + 1)); done
	out="$(rpc dashboard)"
	case "$out" in
		*'"delay": '[0-9]*) ok "dashboard shows URL-test delays" ;;
		*) bad "dashboard delays: $out" ;;
	esac
	case "$out" in
		*'"title": "Test sub"'*'"total": 1000'*) ok "dashboard shows subscription traffic" ;;
		*) bad "dashboard subscription info" ;;
	esac

	if select_node main "$(tag_of B)" | grep -q '"ok": true'; then ok "pin server B"; else bad "pin server B"; fi
	expect "pinned server is used at once" 45.0.0.8 $(site youtube.test)
	case "$(rpc exit_info '{}')" in
		*'"ip": "45.0.0.8"'*) ok "external address follows the pinned server" ;;
		*) bad "external address after pinning B: $(rpc exit_info '{}')" ;;
	esac
	if grep -q "option override 'B'" "$MAYHEM_UCI_DIR/mayhem"; then ok "pinned server saved by name"; else bad "pinned server saved"; fi
	select_node main "$(tag_of A)" >/dev/null
	expect "switch to server A" 45.0.0.3 $(site youtube.test)
	case "$(rpc exit_info '{}')" in
		*'"ip": "45.0.0.3"'*) ok "external address follows the switch" ;;
		*) bad "external address after switching to A: $(rpc exit_info '{}')" ;;
	esac
	if select_node main "" | grep -q '"ok": true' && ! grep -q "option override" "$MAYHEM_UCI_DIR/mayhem"; then
		ok "back to automatic"
	else
		bad "back to automatic"
	fi

	if rpc probe "{\"tag\":\"$(tag_of B)\",\"method\":\"url\"}" | grep -q '"ms": [0-9]'; then ok "URL test through one server"; else bad "URL test"; fi
	# No geo service is reachable here: the address comes from ip_check_url.
	out="$(rpc exit_info '{}')"
	case "$out" in
		*'"section": "main"'*'"ip": "45.0.0.'[38]'"'*) ok "dashboard: external address of the default section" ;;
		*) bad "dashboard external address: $out" ;;
	esac
	if rpc set_ping_method '{"method":"tcp"}' | grep -q '"ok": true' && rpc dashboard | grep -q '"ping_method": "tcp"'; then
		ok "dashboard: ping method is kept"
	else
		bad "dashboard: ping method is not kept"
	fi
	if rpc probe "{\"tag\":\"$(tag_of B)\",\"method\":\"tcp\"}" | grep -q '"ms": [0-9]'; then ok "TCP ping"; else bad "TCP ping"; fi
	out="$(rpc probe "{\"tag\":\"$(tag_of B)\",\"method\":\"icmp\"}")"
	case "$out" in
		*'"ms": '*) ok "ICMP ping" ;;
		*) if command -v ping >/dev/null 2>&1; then bad "ICMP ping: $out"; else ok "ICMP ping skipped (no ping here)"; fi ;;
	esac
fi
stop_mayhem

# --- new servers in running xray ----------------------------------------------------

echo "== new servers without a restart"
write_uci "	option select 'auto'" direct
printf '%s\n%s\n' "$SS_LINK_A" "$SS_LINK_B" | base64 | tr -d '\n' > "$WORK/sub.txt"
sub_update >/dev/null
if start_mayhem uci; then
	b="$(tag_of B)"
	select_node main "$b" >/dev/null
	# the xray that runs from here on (picking B by hand restarted it)
	pid="$(proc_in router xray)"
	expect "pinned to server B" 45.0.0.8 $(site youtube.test)

	# A download through server B goes on while B leaves the subscription
	# and server C comes in.
	ip netns exec client curl -s -m 20 --resolve "youtube.test:8080:$(dns client 192.168.1.1 53 youtube.test)" -o "$WORK/slow.out" http://youtube.test:8080/slow &
	slow=$!
	sleep 1
	printf '%s\n%s\n' "$SS_LINK_C" "$SS_LINK_A" | base64 | tr -d '\n' > "$WORK/sub.txt"
	sub_update >/dev/null
	if [ "$?" = 3 ]; then ok "new server list asks for a reload"; else bad "new server list exit code"; fi
	if reload_live && cmp -s "$MAYHEM_RUN_DIR/xray.key" "$MAYHEM_RUN_DIR/running.xray.key"; then
		ok "new servers need no restart"
	else
		bad "new servers: xray would be restarted"
	fi
	c="$(tag_of C)"

	if [ "$(proc_in router xray)" = "$pid" ]; then ok "xray was not restarted"; else bad "xray was restarted"; fi
	wait "$slow"
	if [ "$(wc -c < "$WORK/slow.out" 2>/dev/null)" = 10240 ]; then
		ok "a download through the removed server finished"
	else
		bad "download through the removed server broke: $(wc -c < "$WORK/slow.out" 2>/dev/null) of 10240 bytes"
	fi
	out="$(outbounds)"
	case "$out" in
		*"$b"*) bad "removed server B is still in xray" ;;
		*"$c"*'f-main'*|*'f-main'*"$c"*) ok "running xray has server C and not B" ;;
		*) bad "running xray outbounds: $out" ;;
	esac
	if cmp -s "$MAYHEM_RUN_DIR/xray.json" "$MAYHEM_RUN_DIR/running.xray.json"; then
		ok "running config is the new one"
	else
		bad "running config was not updated"
	fi
	if rpc probe "{\"tag\":\"$c\",\"method\":\"url\"}" | grep -q '"ms": [0-9]'; then ok "URL test through the new server"; else bad "URL test through the new server"; fi
	select_node main "$c" >/dev/null
	pid="$(proc_in router xray)"
	expect "new server can be pinned" 45.0.0.9 $(site youtube.test)
	expect "no rule -> kernel direct" 192.168.1.2 http://45.0.0.2:8080/

	# Pinned server, its name changes: by name it is gone, so automatic again;
	# the same tag stays.
	printf '%s\n%s\n' "${SS_LINK_C%#C}#C2" "$SS_LINK_A" | base64 | tr -d '\n' > "$WORK/sub.txt"
	sub_update >/dev/null
	reload_live >/dev/null
	if [ "$(tag_of C2)" = "$c" ] && [ "$(proc_in router xray)" = "$pid" ]; then
		ok "renamed server keeps its tag"
	else
		bad "renamed server: tag $(tag_of C2), was $c"
	fi

	# A new domain rule goes into running xray as well: by lists its names
	# get fake addresses from a server without a list of domains, dnsmasq
	# learns them from its own file.
	write_uci "	option select 'auto'
	list domain 'other.test'" direct
	reload_live
	if cmp -s "$MAYHEM_RUN_DIR/xray.key" "$MAYHEM_RUN_DIR/running.xray.key" && [ "$(proc_in router xray)" = "$pid" ]; then
		ok "a new domain rule needs no restart"
	else
		bad "a new domain rule would restart xray"
	fi

	# Other changes (here the domestic DNS) leave xray to procd: only the
	# key tells it here.
	sed -i "s/list domestic '45.0.0.2'/list domestic '45.0.0.6'/" "$MAYHEM_UCI_DIR/mayhem"
	reload_live
	if ! cmp -s "$MAYHEM_RUN_DIR/xray.key" "$MAYHEM_RUN_DIR/running.xray.key" && [ "$(proc_in router xray)" = "$pid" ]; then
		ok "other changes leave xray to procd"
	else
		bad "a DNS change did not change the restart key"
	fi
fi
stop_mayhem
printf '%s\n%s\n' "$SS_LINK_A" "$SS_LINK_B" | base64 | tr -d '\n' > "$WORK/sub.txt"
sub_update >/dev/null

write_uci "	option select 'manual'
	option selected 'B'
	option local_port '1080'" direct
if start_mayhem uci; then
	expect "manual choice is applied at start" 45.0.0.8 $(site youtube.test)
	expect "local SOCKS port of the section" 45.0.0.8 -x socks5h://192.168.1.1:1080 http://45.0.0.2:8080/
	expect "local HTTP proxy port of the section" 45.0.0.8 -x http://192.168.1.1:1080 http://45.0.0.2:8080/
	# Not from another interface (the WAN), only from Mayhem's network.
	if ip netns exec wan curl -s -m 4 -x socks5h://45.0.0.1:1080 http://45.0.0.2:8080/ >/dev/null 2>&1; then
		bad "local port of the section answers on the WAN"
	else
		ok "local port of the section is closed on the WAN"
	fi

	# xray's interception port is not a port of the router: TCP is refused,
	# a datagram never reaches xray.
	got="$(ip netns exec client python3 - <<'PY'
import socket
s = socket.socket(); s.settimeout(4)
try:
    s.connect(('192.168.1.1', 12701)); print('open')
except ConnectionRefusedError:
    print('refused')
except Exception as e:
    print(type(e).__name__)
PY
)"
	if [ "$got" = refused ]; then ok "interception port refuses TCP to the router"; else bad "TCP to the interception port: $got"; fi
	tp_hits() {
		ip netns exec router nft list chain inet mayhem input 2>/dev/null |
			awk '/th dport 12701/ { for (i = 1; i < NF; i++) if ($i == "packets") print $(i + 1) }'
	}
	logged() { grep -c '192\.168\.1\.1:12701' "$MAYHEM_RUN_DIR/conn.log" 2>/dev/null || true; }
	before="$(tp_hits)" seen="$(logged)"
	ip netns exec client python3 -c "
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
for i in range(3): s.sendto(b'hi', ('192.168.1.1', 12701))
"
	sleep 1
	after="$(tp_hits)"
	if [ -n "$after" ] && [ "${after:-0}" -gt "${before:-0}" ] && [ "$(logged)" = "$seen" ]; then
		ok "interception port drops UDP to the router before xray"
	else
		bad "UDP to the interception port: counter $before -> $after, xray log $seen -> $(logged)"
	fi

	write_uci "	option select 'manual'
	option selected 'B'" section
	: > "$WORK/sub.log"
	out="$(sub_update)"
	case "$out" in
		*'"via": "xray"'*) ok "subscription downloaded through the section" ;;
		*) bad "download through the section: $out" ;;
	esac
	if grep -q '^source: 45.0.0.8$' "$WORK/sub.log"; then
		ok "subscription server saw the proxy address"
	else
		bad "subscription source: $(head -n 1 "$WORK/sub.log")"
	fi
fi
stop_mayhem

echo "== a server xray refuses"
# A JSON subscription of two servers (an automatic choice already: a third
# server changes nothing but the servers); a new server of a protocol xray
# does not know comes in while xray runs. The others keep working, xray is
# not restarted.
sub_json() {
	printf '[{"remarks":"Good","outbounds":[{"protocol":"shadowsocks","settings":{"servers":[{"address":"45.0.0.3","port":8443,"method":"2022-blake3-aes-128-gcm","password":"%s"}]}}]},{"remarks":"Good B","outbounds":[{"protocol":"shadowsocks","settings":{"servers":[{"address":"45.0.0.3","port":8444,"method":"2022-blake3-aes-128-gcm","password":"%s"}]}}]}%s]\n' \
		"$SS_KEY" "$SS_KEY" "$1" > "$WORK/sub.txt"
}
rm -f "$MAYHEM_RUN_DIR/refused.json"
write_uci "	option select 'auto'" direct
sub_json ''
sub_update >/dev/null
if start_mayhem uci; then
	pid="$(proc_in router xray)"
	expect_one_of "JSON subscription: the servers work" "45.0.0.3 45.0.0.8" $(site youtube.test)
	sub_json ',{"remarks":"Weird","outbounds":[{"protocol":"bogus","settings":{}}]}'
	sub_update >/dev/null
	reload_live
	if cmp -s "$MAYHEM_RUN_DIR/xray.key" "$MAYHEM_RUN_DIR/running.xray.key"; then
		ok "a new server of a JSON subscription needs no restart"
	else
		bad "a new server of a JSON subscription changed the restart key"
	fi
	if grep -q '"name": *"Weird"' "$MAYHEM_RUN_DIR/refused.json" 2>/dev/null; then
		ok "the refused server is noted"
	else
		bad "refused server: $(cat "$MAYHEM_RUN_DIR/refused.json" 2>/dev/null)"
	fi
	if grep -q 'server \\"Weird\\": xray refused it' "$MAYHEM_RUN_DIR/status.json" 2>/dev/null; then
		ok "the refused server is a warning on the dashboard"
	else
		bad "no warning: $(cat "$MAYHEM_RUN_DIR/status.json")"
	fi
	sleep 6
	if [ "$(proc_in router xray)" = "$pid" ]; then ok "xray keeps running, not restarted"; else bad "xray was restarted"; fi
	expect_one_of "the other servers still work" "45.0.0.3 45.0.0.8" $(site youtube.test)
fi
stop_mayhem
rm -f "$MAYHEM_RUN_DIR/refused.json"

# --- geo data and rule lists --------------------------------------------------------

echo "== geo data and lists"
mkdir -p "$WORK/files"
python3 "$ROOT/tests/geo/mkdat.py" "$WORK/files"
printf '# test list\nlisted.test\n' > "$WORK/files/my.lst"

cat > "$MAYHEM_UCI_DIR/mayhem" <<EOF
config settings 'settings'
	option enabled '1'
	option mode 'lists'
	list interface 'br-lan'
	option ip_family 'ipv4_only'

config dns 'dns'
	list domestic '45.0.0.2'
	list remote '45.0.0.4'

config geo 'geo'
	option update_via 'direct'

config geo_source 'site'
	option kind 'geosite'
	option url 'http://45.0.0.2:8080/files/geosite.dat'

config geo_source 'ip'
	option kind 'geoip'
	option url 'http://45.0.0.2:8080/files/geoip.dat'

config section 'main'
	option type 'proxy'
	list link '$SS_LINK_A'
	list domain 'geosite:youtube'
	list list_url 'http://45.0.0.2:8080/files/my.lst'

config section 'ru'
	option type 'exclusion'
	list ip 'geoip:ru'
EOF

if start_mayhem uci; then
	expect "category not downloaded yet -> direct" 192.168.1.2 $(site youtube.test)
fi
stop_mayhem

out="$(ip netns exec router "$UCODE" -L "$FILES/usr/share/ucode/*.uc" ${UCODE_LIB:+-L "$UCODE_LIB"} \
	"$FILES/usr/share/mayhem/update.uc" due 2>&1)"
rc=$?
case "$rc:$out" in
	3:*'"copied": [ "youtube" ]'*'"copied": [ "ru" ]'*) ok "geo data and the list downloaded" ;;
	*) bad "geo download: exit code $rc: $out" ;;
esac

if [ "$(stat -c %s "$MAYHEM_GEO_DIR/site.dat")" -lt 1000 ]; then
	ok "only the used category is kept"
else
	bad "trimmed geosite file is $(stat -c %s "$MAYHEM_GEO_DIR/site.dat") bytes"
fi

if start_mayhem uci; then
	expect "geosite domain -> proxy" 45.0.0.3 $(site youtube.test)
	expect "geosite full: -> proxy" 45.0.0.3 $(site www.yt.test)
	expect "geosite keyword: -> proxy" 45.0.0.3 $(site mytubekw.example)
	expect "domain from a list URL -> proxy" 45.0.0.3 $(site listed.test)
	expect "other domain -> kernel direct" 192.168.1.2 $(site other.test)
	expect "geoip exclusion -> kernel direct" 192.168.1.2 http://45.0.0.6:8080/
	expect_fake "geosite domain -> fake address" router 127.0.0.1 12753 youtube.test
fi
stop_mayhem

# --- tunnel sections ------------------------------------------------------------------

echo "== tunnel sections"

tunnels_check() {
	ip netns exec router sh -c ". '$FILES/usr/share/mayhem/lib.sh'; mayhem_tunnels_check"
}

cat > "$MAYHEM_UCI_DIR/mayhem" <<EOF
config settings 'settings'
	option enabled '1'
	option mode 'lists'
	list interface 'br-lan'
	option ip_family 'ipv4_only'
	option ip_check_url 'http://45.0.0.2:8080/'

config dns 'dns'
	list domestic '45.0.0.2'
	list remote '45.0.0.4'
	option hijack '1'

config section 'awg'
	option type 'interface'
	option interface 'tun0'
	option route_mode 'kernel'
	list domain 'tunnel.test'
	list domain 'backup.test'
	list ip '45.0.0.6/32'

config section 'vpn'
	option type 'interface'
	option interface 'tun0'
	option route_mode 'xray'
	list domain 'viaxray.test'

config section 'mix'
	option type 'proxy'
	list link '$SS_LINK_A'
	list iface_node 'tun0'
	option select 'manual'
	option selected 'tun0'
	list domain 'mixed.test'
EOF

if start_mayhem uci; then
	if grep -q 'nftset=/tunnel.test/backup.test/' "$MAYHEM_DNSMASQ_DIRS/mayhem.conf"; then
		ok "dnsmasq gets the tunnel domains"
	else
		bad "dnsmasq config: $(cat "$MAYHEM_DNSMASQ_DIRS/mayhem.conf")"
	fi

	expect "subnet of a kernel tunnel section -> tunnel" 45.0.1.1 http://45.0.0.6:8080/
	expect_dns "client DNS goes through dnsmasq" client 192.168.1.1 53 tunnel.test 45.0.0.7
	expect "resolved domain of a kernel tunnel section -> tunnel" 45.0.1.1 http://45.0.0.7:8080/
	expect_dns "port 53 is redirected to dnsmasq" client 8.8.8.8 53 something.test 45.0.0.2
	expect "tunnel section through xray" 45.0.1.1 $(site viaxray.test)
	expect "tunnel as a server of a proxy section" 45.0.1.1 $(site mixed.test)

	out="$(rpc diagnose '{"part":"local"}')"
	case "$out" in
		*'traffic is redirected to xray'*'"name": "Ports", "status": "ok"'*) ok "diagnostics: service checks" ;;
		*) bad "diagnostics local: $out" ;;
	esac
	case "$(rpc diagnose '{"part":"exit","target":"mix"}')" in
		*'"status": "ok", "detail": "45.0.1.1, '*) ok "diagnostics: external address through a section" ;;
		*) bad "diagnostics exit through mix: $(rpc diagnose '{"part":"exit","target":"mix"}')" ;;
	esac
	case "$(rpc diagnose '{"part":"exit","target":"direct"}')" in
		*'"detail": "45.0.0.1, '*) ok "diagnostics: direct external address" ;;
		*) bad "diagnostics direct: $(rpc diagnose '{"part":"exit","target":"direct"}')" ;;
	esac

	tunnels_check
	if [ "$(cat "$MAYHEM_RUN_DIR/tunnel.awg" 2>/dev/null)" = up ]; then ok "watchdog sees the tunnel working"; else bad "tunnel state: $(cat "$MAYHEM_RUN_DIR/tunnel.awg" 2>/dev/null)"; fi

	ip -n router link set tun0 down
	tunnels_check
	if [ "$(cat "$MAYHEM_RUN_DIR/tunnel.awg" 2>/dev/null)" = down ]; then ok "watchdog sees the tunnel down"; else bad "tunnel state after link down"; fi
	expect "tunnel down: kernel section goes direct" 192.168.1.2 http://45.0.0.6:8080/
	expect "tunnel down: xray mode goes direct" 45.0.0.1 $(site viaxray.test)

	ip -n router link set tun0 up
	ip -n router addr add 10.99.0.1/24 dev tun0 2>/dev/null
	sleep 1
	tunnels_check
	expect "tunnel back: kernel section uses it again" 45.0.1.1 http://45.0.0.6:8080/
	expect "tunnel back: xray mode uses it again" 45.0.1.1 $(site viaxray.test)

	# The kill switch while Mayhem is off: the traffic of a kernel tunnel
	# section waits too, although the tunnel works (it is Mayhem that sends
	# traffic into it); with the kill switch off it goes direct.
	echo 'MAYHEM_KILLSWITCH=1' >> "$MAYHEM_RUN_DIR/env"
	hold 1 mayhem_service_stop
	stop_mayhem
	expect "hold: a kernel tunnel section waits, although the tunnel works" failed http://45.0.0.6:8080/
	if ip netns exec router ip route show table 111 | grep -q '^blackhole default'; then
		ok "hold: the tunnel section's table leads nowhere"
	else
		bad "hold: tunnel table: $(ip netns exec router ip route show table 111)"
	fi
	hold 0 mayhem_hold_sync
	expect "hold: kill switch off, the tunnel section goes direct" 192.168.1.2 http://45.0.0.6:8080/
fi
stop_mayhem

if ip netns exec router ip rule | grep -q 'lookup 111'; then
	bad "tunnel rules removed on stop"
else
	ok "tunnel rules removed on stop"
fi

# By lists with a rule dnsmasq cannot match (keyword:): every query goes to
# xray, the names of proxy sections get fake addresses. xray sends into a
# tunnel an address, and its own lookups skip FakeDNS: a name bound for a
# tunnel (a proxy section with a tunnel for a server, from the server list
# too, a tunnel section through xray) timed out by name, "failed to resolve
# ip > empty response", while its address worked.
echo "== tunnels behind fake addresses"

cat > "$MAYHEM_UCI_DIR/mayhem" <<EOF
config settings 'settings'
	option enabled '1'
	option mode 'lists'
	list interface 'br-lan'
	option ip_family 'ipv4_only'

config dns 'dns'
	list domestic '45.0.0.2'
	list remote '45.0.0.4'
	option hijack '1'

config pool 'pool'
	list iface_node 'tun0'
	option select 'manual'
	option selected 'tun0'

config section 'tun'
	option type 'proxy'
	list iface_node 'tun0'
	list domain 'full:www.yt.test'
	list domain 'keyword:dns-split-test'

config section 'frompool'
	option type 'proxy'
	option use_pool '1'
	list domain 'listed.test'

config section 'tunx'
	option type 'interface'
	option interface 'tun0'
	option route_mode 'xray'
	list domain 'viaxray.test'

config section 'ss'
	option type 'proxy'
	list link '$SS_LINK_A'
	list domain 'mytube2.example'
EOF

if start_mayhem uci; then
	expect_fake "every name of a rule gets a fake address" client 192.168.1.1 53 www.yt.test
	expect "proxy section with a tunnel for its server, by name" 45.0.1.1 $(site www.yt.test)
	expect "section of the server list, a tunnel picked there, by name" 45.0.1.1 $(site listed.test)
	expect "tunnel section through xray, by name" 45.0.1.1 $(site viaxray.test)
	expect "proxy section with a proxy server, by name" 45.0.0.3 $(site mytube2.example)
	if grep -q 'empty response' "$WORK/run.log"; then
		bad "xray could not resolve a name for a tunnel: $(grep 'empty response' "$WORK/run.log" | tail -n 1)"
	else
		ok "xray resolves the names it sends into a tunnel"
	fi
fi
stop_mayhem

echo "== the rest of the traffic into a kernel tunnel"

cat > "$MAYHEM_UCI_DIR/mayhem" <<EOF
config settings 'settings'
	option enabled '1'
	option mode 'global'
	option default_section 'awg'
	list interface 'br-lan'
	option ip_family 'ipv4_only'

config dns 'dns'
	list domestic '45.0.0.2'
	list remote '45.0.0.4'
	option hijack '1'

config section 'ru'
	option type 'exclusion'
	list ip '45.0.0.6/32'
	list domain 'excl.test'

config section 'px'
	option type 'proxy'
	list link '$SS_LINK_A'
	list domain 'prox.test'

config section 'awg'
	option type 'interface'
	option interface 'tun0'
	option route_mode 'kernel'
EOF

rest_hits() {
	ip netns exec router nft list chain inet mayhem prerouting 2>/dev/null |
		sed -n 's/.*meta nfproto ipv4 meta mark set .* | 0x0*4000001 .*counter packets \([0-9]*\).*/\1/p'
}

if start_mayhem uci; then
	expect "excluded subnet -> kernel direct" 192.168.1.2 http://45.0.0.6:8080/
	before="$(rest_hits)"
	expect "any other address -> tunnel" 45.0.1.1 http://45.0.0.7:8080/
	if [ "$(rest_hits)" -gt "${before:-0}" ] 2>/dev/null; then
		ok "the rest goes into the tunnel in the kernel, past xray"
	else
		bad "the kernel rule for the rest did not count the packets: $before -> $(rest_hits)"
	fi
	expect_dns "excluded domain -> domestic DNS through dnsmasq" client 192.168.1.1 53 excl.test 45.0.0.2
	expect "address of an excluded domain -> kernel direct" 192.168.1.2 http://45.0.0.2:8080/
	expect_dns "proxy domain -> remote DNS through dnsmasq" client 192.168.1.1 53 prox.test 45.0.0.7
	expect "proxy section still goes through xray" 45.0.0.3 -H 'Host: prox.test' http://45.0.0.7:8080/

	ip -n router link set tun0 down
	tunnels_check
	expect "tunnel down: the rest goes direct" 192.168.1.2 http://45.0.0.8:8080/
	ip -n router link set tun0 up
	ip -n router addr add 10.99.0.1/24 dev tun0 2>/dev/null
	sleep 1
	tunnels_check
	expect "tunnel back: the rest goes into it again" 45.0.1.1 http://45.0.0.8:8080/
fi
stop_mayhem

echo "== a tunnel picked in the server list"

cat > "$MAYHEM_UCI_DIR/mayhem" <<EOF
config settings 'settings'
	option enabled '1'
	option mode 'global'
	list interface 'br-lan'
	option ip_family 'ipv4_only'

config dns 'dns'
	list domestic '45.0.0.2'
	list remote '45.0.0.4'
	option hijack '1'

config pool 'pool'
	list link '$SS_LINK_A'
	list link '$SS_LINK_B'
	list iface_node 'tun0'
	option select 'auto'
	option override 'tun0'

config section 'ru'
	option type 'exclusion'
	list ip '45.0.0.6/32'
EOF

if start_mayhem uci; then
	before="$(rest_hits)"
	expect "picked tunnel: the rest goes into it" 45.0.1.1 http://45.0.0.7:8080/
	if [ "$(rest_hits)" -gt "${before:-0}" ] 2>/dev/null; then
		ok "picked tunnel: in the kernel, past xray"
	else
		bad "picked tunnel: the kernel rule did not count the packets: $before -> $(rest_hits)"
	fi
	expect "picked tunnel: exclusions stay direct" 192.168.1.2 http://45.0.0.6:8080/

	tunnels_check
	if [ ! -e "$MAYHEM_RUN_DIR/tunnel.pool.sel" ] && grep -q '"override": "n-pool-' "$MAYHEM_RUN_DIR/nodes.json"; then
		ok "picked tunnel: the watchdog keeps the choice"
	else
		bad "picked tunnel: the watchdog changed the choice"
	fi

	# Server A on the dashboard: the choice is saved, and after the reload
	# (procd restarts xray: the kernel rules changed) the rest goes through it.
	tag="$(tr '{' '\n' < "$MAYHEM_RUN_DIR/nodes.json" | sed -n 's/.*"tag": "\(n-pool-[^"]*\)", "name": "A".*/\1/p' | head -n 1)"
	rpc select_node "{\"section\":\"pool\",\"tag\":\"$tag\"}" >/dev/null
	if grep -q "option override 'A'" "$MAYHEM_UCI_DIR/mayhem"; then ok "server A picked on the dashboard is saved"; else bad "server A was not saved: $(grep override "$MAYHEM_UCI_DIR/mayhem")"; fi
	stop_mayhem
	if start_mayhem uci; then
		if ip netns exec router nft list chain inet mayhem prerouting | grep -q '0x0*4000001 counter'; then
			bad "server A picked: the tunnel rules are still there"
		else
			expect "server A picked: the rest goes through it" 45.0.0.3 http://45.0.0.7:8080/

			# Server B by hand: in-flight connection finishes on A, xray stays running, new traffic uses B.
			xpid="$(proc_in router xray)"
			ip netns exec client curl -s -m 20 -o /dev/null -w '%{size_download}' http://45.0.0.7:8080/slow > "$WORK/slow2.out" 2>/dev/null &
			cpid=$!
			sleep 1.5
			tag="$(tr '{' '\n' < "$MAYHEM_RUN_DIR/nodes.json" | sed -n 's/.*"tag": "\(n-pool-[^"]*\)", "name": "B".*/\1/p' | head -n 1)"
			select_node pool "$tag" >/dev/null
			wait "$cpid"; crc=$?
			bytes="$(cat "$WORK/slow2.out" 2>/dev/null)"
			if [ "$crc" = 0 ] && [ "${bytes:-0}" = 10240 ]; then
				ok "server B by hand: in-flight connection finished"
			else
				bad "server B by hand: connection failed ($bytes bytes, curl $crc)"
			fi
			if [ -f "$MAYHEM_RUN_DIR/active" ]; then ok "server B by hand: interception is active again"; else bad "server B by hand: interception is inactive"; fi
			if [ "$(proc_in router xray)" = "$xpid" ]; then ok "server B by hand: xray stayed running (no restart)"; else bad "server B by hand: xray was restarted"; fi
			expect "server B by hand: new connections go through it" 45.0.0.8 http://45.0.0.7:8080/
		fi
	fi
fi
stop_mayhem

# --- servers that stop answering, kill switch ------------------------------------

health() {
	ip netns exec router "$UCODE" -L "$FILES/usr/share/ucode/*.uc" "$FILES/usr/share/mayhem/health.uc"
}

# The proxy server stops answering for the router: a rule in its namespace.
server_down() {
	ip netns exec router nft add table inet mhtest
	ip netns exec router nft add chain inet mhtest out '{ type filter hook output priority 0; }'
	ip netns exec router nft add rule inet mhtest out ip daddr 45.0.0.3 tcp dport 8443 reject with tcp reset
}
server_up() { ip netns exec router nft delete table inet mhtest 2>/dev/null; }

for ks in 0 1; do
	sed -e "s/\"mode\": \"global\",/\"mode\": \"global\", \"killswitch\": \"$ks\", \"probe_url\": \"http:\/\/45.0.0.2:8080\/\",/" \
		"$WORK/global.json" > "$WORK/health.json"

	echo "== servers that do not answer (kill switch $ks)"
	if start_mayhem "$WORK/health.json"; then
		expect "server works: through it" 45.0.0.3 http://45.0.0.2:8080/
		server_down
		health; health

		if [ "$ks" = 0 ]; then
			expect "no server answers: direct, Mayhem still on" 45.0.0.1 http://45.0.0.2:8080/
			server_up
			health
			expect "the server answers again: through it" 45.0.0.3 http://45.0.0.2:8080/
		else
			expect "kill switch: nothing goes direct" failed http://45.0.0.2:8080/
			server_up
			expect "kill switch: back through the server" 45.0.0.3 http://45.0.0.2:8080/

			kill -9 "$(proc_in router xray)" 2>/dev/null
			sleep 2
			if ip netns exec router nft list table inet mayhem >/dev/null 2>&1; then
				ok "kill switch: rules stay after an xray crash"
			else
				bad "kill switch: rules removed after an xray crash"
			fi
			expect "kill switch: nothing goes direct while xray is down" failed http://45.0.0.2:8080/
			# what the init script does on stop
			# shellcheck disable=SC2016 # expanded by the inner shell
			ip netns exec router sh -c '. "$MAYHEM_LIB_DIR/lib.sh"; mayhem_net_down; mayhem_dns_servers isp'
		fi
	fi
	server_up
	stop_mayhem
done

# Direct remains available while KillSwitch protects the other traffic,
# including fresh DNS lookups after the Xray process has exited.
for mode in global lists; do
	cat > "$WORK/directks.json" <<EOF
{
  "settings": { "mode": "$mode", "killswitch": "1", "default_section": "main", "interface": [ "br-lan" ], "ip_family": "ipv4_only" },
  "dns": { "domestic": [ "45.0.0.2" ], "remote": [ "45.0.0.4" ], "hijack": "1" },
  "sections": [
    { ".name": "main", "type": "proxy", "link": "$SS_LINK", "domain": [ "shared-vpn.test", "keyword:proxy" ] },
    { ".name": "direct", "type": "exclusion", "domain": [ "direct.test", "shared-direct.test", "full:exact-direct.test" ], "ip": [ "45.0.0.6" ] }
  ],
  "runtime": { "wan_dns": [ "45.0.0.2" ], "ipv6": false, "dnsmasq_nftset": true }
}
EOF
	echo "== Direct with KillSwitch ($mode)"
	if start_mayhem "$WORK/directks.json"; then
		# Global DNS gives other sites real addresses; remember a known CDN
		# address shared with Direct before Xray goes down.
		if [ "$mode" = global ]; then
			expect_dns "shared VPN address is known" client 192.168.1.1 53 shared-vpn.test 45.0.0.7
			expect_dns "Direct shares the VPN address" client 192.168.1.1 53 shared-direct.test 45.0.0.7
		fi
		server_down
		expect_dns "Direct DNS survives a failed VPN server" client 192.168.1.1 53 before.direct.test 45.0.0.2
		expect "Direct TCP survives a failed VPN server" 192.168.1.2 $(site before.direct.test)
		kill -9 "$(proc_in router xray)" 2>/dev/null
		sleep 2
		expect_dns "fresh Direct DNS survives stopped Xray" client 192.168.1.1 53 after.direct.test 45.0.0.2
		expect_dns "exact Direct DNS survives stopped Xray" client 192.168.1.1 53 exact-direct.test 45.0.0.2
		expect "Direct TCP survives stopped Xray" 192.168.1.2 $(site after.direct.test)
		expect "Direct IP survives stopped Xray" 192.168.1.2 http://45.0.0.6:8080/
		got="$(udp 1)"
		if [ "$got" = 192.168.1.2 ]; then ok "Direct UDP survives stopped Xray"; else bad "Direct UDP with stopped Xray: $got"; fi
		if [ "$mode" = global ]; then
			expect "known shared IP stays blocked with stopped Xray" failed http://45.0.0.7:8080/
		fi
		got="$(dns client 192.168.1.1 53 sub.exact-direct.test)"
		case "$got" in
			none|timeout) ok "full Direct does not include subdomains" ;;
			*) bad "full Direct included a subdomain: $got" ;;
		esac
	fi
	server_up
	stop_mayhem
done

# The kill switch while Mayhem is off: stopped, turned off, after a boot. The
# traffic of the proxy section waits (global mode: everything but the
# exclusions), Direct works; a start of Mayhem ends the hold, and so does the
# kill switch turned off.
for mode in global lists; do
	cat > "$WORK/hold.json" <<EOF
{
  "settings": { "mode": "$mode", "killswitch": "1", "default_section": "main", "interface": [ "br-lan" ], "ip_family": "ipv4_only" },
  "dns": { "domestic": [ "45.0.0.2" ], "remote": [ "45.0.0.4" ], "hijack": "1" },
  "sections": [
    { ".name": "main", "type": "proxy", "link": "$SS_LINK", "domain": [ "shared-vpn.test" ], "ip": [ "45.0.0.9" ] },
    { ".name": "direct", "type": "exclusion", "domain": [ "direct.test" ], "ip": [ "45.0.0.6" ] }
  ],
  "runtime": { "wan_dns": [ "45.0.0.2" ], "ipv6": false, "dnsmasq_nftset": true }
}
EOF
	# An address of the proxy section's rules, and one outside every rule:
	# through the proxy in global mode, direct in lists mode. (45.0.0.2 is
	# the answer of the test DNS to every name: a Direct domain's address.)
	vpn=http://45.0.0.9:8080/ other=http://45.0.0.8:8080/
	if [ "$mode" = global ]; then other_on=45.0.0.3 other_held=failed; else other_on=192.168.1.2 other_held=192.168.1.2; fi

	echo "== kill switch while Mayhem is off ($mode)"
	hold 0 'mayhem_hold_save'
	if start_mayhem "$WORK/hold.json"; then
		expect "hold: Mayhem on, through the server" 45.0.0.3 "$vpn"
		expect "hold: Mayhem on, outside the rules ($mode)" "$other_on" "$other"

		# a stop, as the init script does it
		hold 1 mayhem_service_stop
		stop_mayhem
		expect "hold: stopped, the proxy section's traffic waits" failed "$vpn"
		expect "hold: stopped, outside the rules ($mode)" "$other_held" "$other"
		expect "hold: stopped, Direct goes direct" 192.168.1.2 http://45.0.0.6:8080/
		expect_dns "hold: stopped, Direct names are resolved" client 192.168.1.1 53 stop.direct.test 45.0.0.2
		if [ "$mode" = lists ]; then
			got="$(dns client 192.168.1.1 53 shared-vpn.test)"
			case "$got" in
				45.*) bad "hold: a name of the proxy section was resolved by the provider: $got" ;;
				*) ok "hold: names of the proxy section get no real address ($got)" ;;
			esac
		fi
		if [ -f "$MAYHEM_RUN_DIR/held" ] && [ -s "$MAYHEM_HOLD_DIR/nft" ]; then
			ok "hold: marked as held, the rules kept for a boot"
		else
			bad "hold: no mark or no copy of the rules: $(find "$MAYHEM_RUN_DIR" "$MAYHEM_HOLD_DIR" -maxdepth 1 2>&1 | tr '\n' ' ')"
		fi

		# a boot with Mayhem off: nothing in the kernel, nothing in /var/run
		hold 1 'mayhem_dns_down; mayhem_net_down'
		find "$MAYHEM_RUN_DIR" -mindepth 1 -delete
		expect "hold: before the boot's hold, nothing holds" 192.168.1.2 "$vpn"
		hold 1 mayhem_hold_sync
		expect "hold: after a boot, the proxy section's traffic waits" failed "$vpn"
		expect "hold: after a boot, outside the rules ($mode)" "$other_held" "$other"
		expect "hold: after a boot, Direct goes direct" 192.168.1.2 http://45.0.0.6:8080/
		expect_dns "hold: after a boot, Direct names are resolved" client 192.168.1.1 53 boot.direct.test 45.0.0.2

		# Mayhem starts: the hold ends
		if start_mayhem "$WORK/hold.json"; then
			expect "hold: Mayhem started again, through the server" 45.0.0.3 "$vpn"
			if [ -f "$MAYHEM_RUN_DIR/held" ]; then bad "hold: still marked as held while Mayhem runs"; else ok "hold: no longer held while Mayhem runs"; fi
		fi

		# stopped again, then the kill switch turned off
		hold 1 mayhem_service_stop
		stop_mayhem
		expect "hold: stopped again, waits" failed "$vpn"
		hold 0 mayhem_hold_sync
		expect "hold: kill switch off, the traffic goes direct" 192.168.1.2 "$vpn"

		# The kill switch on, its hold option off: a stop is as before.
		if start_mayhem "$WORK/hold.json"; then
			HOLD_OPT=0 hold 1 mayhem_service_stop
			echo 'MAYHEM_KILLSWITCH=0' >> "$MAYHEM_RUN_DIR/env"
			stop_mayhem
			expect "hold: option off, a stop sends the traffic direct" 192.168.1.2 "$vpn"
		fi
		if ip netns exec router nft list table inet mayhem >/dev/null 2>&1 || [ -d "$MAYHEM_HOLD_DIR" ] || [ -f "$MAYHEM_RUN_DIR/held" ]; then
			bad "hold: kill switch off, but rules, the copy or the mark stayed"
		else
			ok "hold: kill switch off, rules, copy and mark gone"
		fi
	fi
	stop_mayhem
	hold 0 'mayhem_dns_down; mayhem_net_down'
done

# The fastest server stops answering (its packets are dropped, nothing is
# refused) while xray's own checks, minutes apart, still pick it: the next
# check moves the traffic to the other server at once.
echo "== the fastest server stops answering"
write_uci "	option select 'auto'" direct
printf '%s\n%s\n' "$SS_LINK_A" "$SS_LINK_B" | base64 | tr -d '\n' > "$WORK/sub.txt"
sub_update >/dev/null
if start_mayhem uci; then
	# xray's own checks have measured both servers, as on a router that has
	# run a while: before that health.uc cannot tell which one xray uses.
	i=0
	while [ "$i" -lt 60 ]; do
		[ "$(ip netns exec router curl -s -m 2 "http://127.0.0.1:$(sed -n 's/^MAYHEM_METRICS_PORT=//p' "$FILES/usr/share/mayhem/const.sh")/debug/vars" 2>/dev/null |
			grep -o '"alive": *true' | wc -l)" -ge 2 ] && break
		sleep 0.5
		i=$((i + 1))
	done
	first="$(ip netns exec client curl -s -m 4 $(site youtube.test) 2>/dev/null)"
	case "$first" in
		45.0.0.3) port=8443 other=45.0.0.8 ;;
		45.0.0.8) port=8444 other=45.0.0.3 ;;
		*) port="" ;;
	esac

	if [ -n "$port" ]; then
		ip netns exec router nft add table inet mhtest
		ip netns exec router nft add chain inet mhtest out '{ type filter hook output priority 0; }'
		ip netns exec router nft add rule inet mhtest out ip daddr 45.0.0.3 tcp dport "$port" drop
		health
		sleep 1
		i=0
		while [ "$i" -lt 5 ]; do
			got="$(ip netns exec client curl -s -m 4 $(site youtube.test) 2>/dev/null)" || got="failed"
			[ "$got" = "$other" ] && break
			sleep 1
			i=$((i + 1))
		done
		if [ "$got" = "$other" ]; then
			ok "a dead fastest server is left in one check, before xray's own checks notice"
		else
			bad "a dead fastest server is left in one check, before xray's own checks notice: expected $other, got $got"
		fi
		server_up
	else
		bad "the fastest server stops answering: no server at first ($first)"
	fi
fi
stop_mayhem

echo "== watchdog"
if start_mayhem uci; then
	for i in 1 2; do
		ip netns exec router sh -c ". '$FILES/usr/share/mayhem/lib.sh'; MAYHEM_WATCHDOG=1 MAYHEM_WATCHDOG_MEM=0 mayhem_watchdog"
	done

	if [ -n "$(proc_in router xray)" ]; then ok "two checks over the memory limit are tolerated"; else bad "xray restarted too early"; fi

	old="$(proc_in router xray)"
	ip netns exec router sh -c ". '$FILES/usr/share/mayhem/lib.sh'; MAYHEM_WATCHDOG=1 MAYHEM_WATCHDOG_MEM=0 mayhem_watchdog"

	# xray-run starts a new xray in place: the interception stays.
	i=0 new=""
	while [ "$i" -lt 40 ]; do
		new="$(proc_in router xray)"
		[ -n "$new" ] && [ "$new" != "$old" ] && break
		sleep 0.5
		i=$((i + 1))
	done

	if [ -n "$new" ] && [ "$new" != "$old" ] && ip netns exec router nft list table inet mayhem >/dev/null 2>&1; then
		ok "third check restarts xray in place, the interception stays"
	else
		bad "watchdog did not restart xray in place (old $old, new $new)"
	fi

	if grep -q 'xray restarted' "$MAYHEM_RUN_DIR/watchdog.log"; then ok "watchdog notes the restart"; else bad "no watchdog note"; fi
fi
stop_mayhem

if ip netns exec router nft list table inet mayhem >/dev/null 2>&1; then
	bad "rules removed on stop"
else
	ok "rules removed on stop"
fi

if ip netns exec router ip rule | grep -q 'lookup 109'; then
	bad "policy rule removed on stop"
else
	ok "policy rule removed on stop"
fi

[ "$fail" = 0 ] && echo "netns: all tests passed" || echo "netns: some tests failed"
exit "$fail"
