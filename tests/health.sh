#!/bin/sh
# health.uc with stand-ins for curl, xray and logger: sections go direct when
# none of their servers answers and come back when one does, a fallback chain
# only when all of its servers are down, the remote DNS goes to the provider
# and back, and with the kill switch on nothing goes direct.
#   UCODE=ucode tests/health.sh

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FILES="$ROOT/mayhem/files"
UCODE="${UCODE:-ucode}"
T="$(mktemp -d)"
fail=0

ok() { printf 'ok   %s\n' "$1"; }
bad() {
	printf 'FAIL %s\n' "$1"
	fail=1
	if [ -n "${GITHUB_ACTIONS:-}" ]; then
		printf '::error title=%s::%s\n' "$(basename "$0")" "$1"
	fi
}

mkdir -p "$T/bin" "$T/run" "$T/dnsmasq"
# MAYHEM_CHECK_CURL: the checks go through the stand-in curl below, not
# from health.uc's own sockets (tests/httpcheck.sh); MAYHEM_DNS_EVERY: the
# remote DNS is asked every run, not once a minute.
export MAYHEM_RUN_DIR="$T/run" MAYHEM_LIB_DIR="$FILES/usr/share/mayhem" MAYHEM_XRAY_BIN="$T/bin/xray" \
	MAYHEM_DNS_SERVERS="$T/dnsmasq/mayhem.servers" MAYHEM_RESOLV_AUTO="$T/resolv.conf.auto" STUB="$T" \
	MAYHEM_CHECK_CURL=1 MAYHEM_DNS_EVERY=0

echo 'nameserver 10.9.9.9' > "$T/resolv.conf.auto"

# curl: servers listed in $STUB/dead do not answer, the DoH check fails while
# $STUB/dns_dead exists; the metrics give $STUB/obs.json.
cat > "$T/bin/curl" <<'EOF'
#!/bin/sh
user="" url=""
while [ $# -gt 0 ]; do
	case "$1" in
		-x) user="${2#socks5h://}"; user="${user%%:*}"; shift ;;
		-o|-m|-w|-H) shift ;;
		-*) ;;
		*) url="$1" ;;
	esac
	shift
done
echo "curl $user $url" >> "$STUB/curl.log"
# A section's own path (sec-<section>) answers only while $STUB/sec_ok exists.
case "$user" in
	sec-*) case "$url" in *dns=*) ;; *) if [ -f "$STUB/sec_ok" ]; then printf 204; else printf 000; fi; exit 0 ;; esac ;;
esac
case "$url" in
	*/debug/vars) printf '{"observatory":%s}' "$(cat "$STUB/obs.json" 2>/dev/null || echo '{}')"; exit 0 ;;
	*dns=*) if [ -f "$STUB/dns_dead" ]; then printf 000; else printf 200; fi; exit 0 ;;
esac
if grep -qx "$user" "$STUB/dead" 2>/dev/null; then printf 000; else printf 204; fi
EOF
# shellcheck disable=SC2016
# xray: "api bi" (which server a balancer takes) answers from $STUB/bi, the
# rest is logged.
printf '#!/bin/sh\n[ "$1 $2" = "api bi" ] && { echo "$*" >> "$STUB/bi.log"; cat "$STUB/bi" 2>/dev/null; exit 0; }\necho "$*" >> "$STUB/xray.log"\n' > "$T/bin/xray"
# shellcheck disable=SC2016
printf '#!/bin/sh\nshift 4; echo "$*" >> "$STUB/syslog"\n' > "$T/bin/logger"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/pidof"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"

: > "$T/run/active"
echo 4242 > "$T/run/xray.pid"

# A server list with one server, an automatic section of three and a chain.
nodes() {
	cat > "$T/run/nodes.json" <<EOF
{ "generated": 1, "killswitch": $1, "probe_url": "http://www.gstatic.com/generate_204",
  "default_section": "pool",
  "dns_check": { "servers": [ { "address": "https://1.1.1.1/dns-query", "host": "1.1.1.1" } ], "via": "sec-pool" },
  "sections": {
    "pool": { "type": "proxy", "mode": "single", "nodes": [ { "tag": "n-pool-a", "name": "A" } ] },
    "auto": { "type": "proxy", "mode": "auto", "balancer": "bal-auto",
      "nodes": [ { "tag": "n-auto-1", "name": "1" }, { "tag": "n-auto-2", "name": "2" }, { "tag": "n-auto-3", "name": "3" } ] },
    "ch": { "type": "proxy", "mode": "fallback", "balancer": "bal-ch", "selected": "n-ch-1", "chain": [ "n-ch-1", "n-ch-2", "n-ch-3" ],
      "nodes": [ { "tag": "n-ch-1", "name": "c1" }, { "tag": "n-ch-2", "name": "c2" }, { "tag": "n-ch-3", "name": "c3" } ] },
    "tun": { "type": "interface", "balancer": "bal-tun", "nodes": [ { "tag": "i-tun-0", "name": "awg0" } ] }
  } }
EOF
}

printf '@ISP@\nserver=/youtube.com/127.0.0.1#12753\n' > "$T/run/dns.xray"
printf '@ISP@\n' > "$T/run/dns.fallback"

tick() { : > "$T/xray.log"; "$UCODE" -L "$FILES/usr/share/ucode/*.uc" "$FILES/usr/share/mayhem/health.uc" 2>"$T/err" || bad "health.uc: $(cat "$T/err")"; }
bo() { grep -c -- "-b $1 $2" "$T/xray.log"; }
down() { "$UCODE" -e "exit(json(require('fs').readfile('$T/run/health.json')).sections?.['$1']?.down ? 0 : 1)"; }

nodes false
echo '{ "n-auto-2": { "alive": true, "delay": 100 }, "n-ch-2": { "alive": true, "delay": 50 } }' > "$T/obs.json"

# Everything answers: nothing changes.
tick
if [ -s "$T/xray.log" ]; then bad "all answer: xray was told $(cat "$T/xray.log")"; else ok "all servers answer: nothing goes direct"; fi
if "$UCODE" -e "const h = json(require('fs').readfile('$T/run/health.json')); exit(h.sections.pool.ok === true && h.sections.auto.ok === true && h.sections.ch.ok === true ? 0 : 1)"; then
	ok "every section is noted as getting through"
else
	bad "sections noted: $(cat "$T/run/health.json")"
fi

# Every server goes silent; xray still believes in n-auto-2 and n-ch-2.
printf 'n-pool-a\nn-ch-1\nn-ch-2\nn-ch-3\nn-auto-1\nn-auto-2\nn-auto-3\n' > "$T/dead"
tick
if [ -s "$T/xray.log" ]; then bad "one failed check is enough to go direct"; else ok "one failed check: not direct yet"; fi
tick
if [ "$(bo bal-pool direct)" = 1 ] && [ "$(bo bal-ch direct)" = 1 ] && down pool && down ch &&
   "$UCODE" -e "const h = json(require('fs').readfile('$T/run/health.json')); exit(h.sections.pool.ok === false && h.sections.pool.checked > 0 ? 0 : 1)"; then
	ok "server list and fallback chain go direct after two failed checks"
else
	bad "direct after two checks: $(cat "$T/xray.log")"
fi

# automatic choice: n-auto-2, seen alive by xray, is tried as well and fails.
if down auto && [ "$(bo bal-auto direct)" = 1 ]; then ok "automatic section with no working server seen goes direct"; else bad "auto: $(cat "$T/xray.log")"; fi

# The chain: one of its servers answers again -> back to that one (its
# servers are tried at once, in the same run).
printf 'n-pool-a\nn-ch-1\nn-ch-2\nn-auto-1\nn-auto-2\nn-auto-3\n' > "$T/dead"
tick
if [ "$(bo bal-ch n-ch-3)" = 1 ] && ! down ch && grep -q '"ch": *"n-ch-3"' "$T/run/fallback.json"; then
	ok "chain back on its working server"
else
	bad "chain back: $(cat "$T/xray.log") $(cat "$T/run/fallback.json" 2>/dev/null)"
fi

# The single server answers again: the balancer is let go.
printf 'n-ch-1\nn-ch-2\nn-auto-1\nn-auto-2\nn-auto-3\n' > "$T/dead"
tick
if grep -q -- '-b bal-pool -r' "$T/xray.log" && ! down pool; then ok "server list back when its server answers"; else bad "pool back: $(cat "$T/xray.log")"; fi

# A choice made meanwhile (reload: new "generated") while still down: direct again.
nodes false
sed -i 's/"generated": 1/"generated": 2/' "$T/run/nodes.json"
printf 'n-auto-1\nn-auto-2\nn-auto-3\n' > "$T/dead"
echo '{}' > "$T/obs.json"
tick
if [ "$(bo bal-auto direct)" = 1 ]; then ok "still down after a reload: direct again"; else bad "re-direct after reload: $(cat "$T/xray.log")"; fi

# An automatic section comes back on a server xray has not seen working:
# that server is pinned until xray's checks see one.
printf 'n-auto-1\nn-auto-2\n' > "$T/dead"
# servers are tried two per run: within two runs
for i in 1 2; do tick; [ "$(bo bal-auto n-auto-3)" = 1 ] && break; done
if [ "$(bo bal-auto n-auto-3)" = 1 ] && ! down auto; then ok "automatic section back, the answering server pinned"; else bad "auto pin: $(cat "$T/xray.log")"; fi
echo '{ "n-auto-3": { "alive": true, "delay": 80 } }' > "$T/obs.json"
tick
if grep -q -- '-b bal-auto -r' "$T/xray.log"; then ok "the pin goes once xray sees a working server"; else bad "auto unpin: $(cat "$T/xray.log")"; fi
printf 'n-auto-1\nn-auto-2\nn-auto-3\n' > "$T/dead"
echo '{}' > "$T/obs.json"
tick; tick

# Remote DNS: two failed checks -> the provider's DNS; back when it answers.
: > "$T/dns_dead"
tick; tick
if [ -f "$T/run/dns.degraded" ] && ! grep -q 12753 "$T/dnsmasq/mayhem.servers" && grep -q 'server=10.9.9.9' "$T/dnsmasq/mayhem.servers"; then
	ok "remote DNS down: dnsmasq asks the provider"
else
	bad "dns down: $(cat "$T/dnsmasq/mayhem.servers" 2>/dev/null)"
fi
rm -f "$T/dns_dead"
tick
if [ ! -f "$T/run/dns.degraded" ] && grep -q 'server=/youtube.com/127.0.0.1#12753' "$T/dnsmasq/mayhem.servers"; then
	ok "remote DNS back: dnsmasq asks xray again"
else
	bad "dns back: $(cat "$T/dnsmasq/mayhem.servers" 2>/dev/null)"
fi

# Once a minute while the remote DNS answers: not asked in the next run;
# one checked a minute ago is, and after a failure it is asked every run.
: > "$T/curl.log"
MAYHEM_DNS_EVERY=60
tick
if grep -q 'dns=' "$T/curl.log"; then
	bad "remote DNS that answers: asked again at once: $(cat "$T/curl.log")"
else
	ok "remote DNS that answers: not asked again within a minute"
fi
"$UCODE" -e "const fs = require('fs'); const h = json(fs.readfile('$T/run/health.json')); h.dns.checked = time() - 61; fs.writefile('$T/run/health.json', sprintf('%J', h));"
: > "$T/dns_dead"
tick; tick
if [ "$(grep -c 'dns=' "$T/curl.log")" = 2 ] && [ -f "$T/run/dns.degraded" ]; then
	ok "remote DNS asked after a minute, and every run after it failed"
else
	bad "dns once a minute: $(grep -c 'dns=' "$T/curl.log") asked, degraded $([ -f "$T/run/dns.degraded" ] && echo yes)"
fi
rm -f "$T/dns_dead"
tick
MAYHEM_DNS_EVERY=0

# Kill switch on: the section that went direct is put back (not checked in
# that run), nothing goes direct.
: > "$T/dns_dead"
tick; tick
nodes true
: > "$T/curl.log"
tick
if down auto || grep -q direct "$T/xray.log" || [ -f "$T/run/dns.degraded" ]; then
	bad "kill switch: still direct: $(cat "$T/xray.log")"
elif grep -q -- '-b bal-auto -r' "$T/xray.log" && ! grep -q 'n-auto' "$T/curl.log"; then
	ok "kill switch: back from direct, nothing direct"
else
	bad "kill switch: $(cat "$T/xray.log") / $(cat "$T/curl.log")"
fi
tick; tick
if grep -q direct "$T/xray.log" || [ -f "$T/run/dns.degraded" ]; then bad "kill switch: went direct"; else ok "kill switch: dead servers stay as they are"; fi

# Kill switch on: a server that answers still takes over from a dead one.
rm -f "$T/run/health.json"
echo '{ "n-auto-1": { "alive": true, "delay": 50 }, "n-auto-2": { "alive": true, "delay": 100 } }' > "$T/obs.json"
printf 'n-auto-1\nn-auto-3\n' > "$T/dead"
tick
if [ "$(bo bal-auto n-auto-2)" = 1 ] && ! grep -q direct "$T/xray.log" && ! down auto; then
	ok "kill switch: a dead server is left for one that answers"
else
	bad "kill switch failover: $(cat "$T/xray.log")"
fi

# Kill switch on: one failed check of the server in use is not waiting; as
# many in a row as would send the section direct are - the dashboard warns
# then; an answer ends it.
rm -f "$T/run/health.json"
echo 'n-pool-a' > "$T/dead"
waiting() { "$UCODE" -e "exit(json(require('fs').readfile('$T/run/health.json')).sections?.['$1']?.waiting ? 0 : 1)"; }
tick
if waiting pool; then bad "kill switch: one failed check is already waiting"; else ok "kill switch: one failed check is not waiting"; fi
tick
if waiting pool && ! down pool && ! grep -q direct "$T/xray.log"; then
	ok "kill switch: two failed checks in a row, the traffic waits"
else
	bad "kill switch waiting: $(cat "$T/run/health.json")"
fi
: > "$T/dead"
tick
if waiting pool; then bad "kill switch: still waiting after the server answered"; else ok "kill switch: an answer ends the wait"; fi

# Tunnels: with the kill switch the route stays and the balancer keeps the tunnel.
rm -rf "$T/net"; mkdir -p "$T/net"

# A server chosen on the dashboard while the section is direct: the section
# is no longer down, and the check keeps it on the server when it answers.
nodes false
rm -f "$T/run/health.json"
printf 'n-pool-a\n' > "$T/dead"
tick; tick
if down pool; then
	# what select_node does: the choice, the section up, a check at once
	"$UCODE" -e "const fs = require('fs'); const h = json(fs.readfile('$T/run/health.json')); h.sections.pool = { down: false, fails: 0, picked: time() }; fs.writefile('$T/run/health.json', sprintf('%J', h));"
	: > "$T/dead"
	tick
	if ! down pool && [ "$(bo bal-pool direct)" = 0 ]; then
		ok "a server chosen while direct is used at once"
	else
		bad "chosen while direct: $(cat "$T/xray.log")"
	fi
else
	bad "chosen while direct: the section did not go direct first"
fi

# Two checks at once: the second one leaves it to the first.
sleep 30 & live=$!
mkdir -p "$T/run/health.lock" && echo "$live" > "$T/run/health.lock/pid"
printf 'n-pool-a\n' > "$T/dead"
cp "$T/run/health.json" "$T/before.json"
tick; tick
if cmp -s "$T/before.json" "$T/run/health.json" && [ ! -s "$T/xray.log" ]; then
	ok "a check does not run while another one does"
else
	bad "concurrent checks: $(cat "$T/xray.log")"
fi
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
tick
if [ -s "$T/run/health.json" ] && [ ! -d "$T/run/health.lock" ]; then
	ok "a lock left by a process that is gone is taken over"
else
	bad "stale lock: $(ls "$T/run")"
fi
: > "$T/dead"

# shellcheck disable=SC2016
printf '#!/bin/sh\necho "ip $*" >> "$STUB/ip.log"\n' > "$T/bin/ip"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/ping"
chmod +x "$T/bin/ip" "$T/bin/ping"
echo 'awg awg9 0x4000001 111 0' > "$T/run/tunnels"
for ks in 0 1; do
	echo "MAYHEM_KILLSWITCH=$ks" > "$T/run/env"
	: > "$T/ip.log"; : > "$T/xray.log"; rm -f "$T/run/tunnel.awg"
	sh -c '. "$MAYHEM_LIB_DIR/lib.sh"; mayhem_tunnels_check' 2>/dev/null
	st="$(cat "$T/run/tunnel.awg" 2>/dev/null)"
	if [ "$ks" = 0 ]; then
		if [ "$st" = down ] && grep -q 'route flush table 111' "$T/ip.log" && grep -q -- '-b bal-awg direct' "$T/xray.log"; then
			ok "tunnel down, no kill switch: its traffic goes direct"
		else
			bad "tunnel down: $st / $(cat "$T/ip.log") / $(cat "$T/xray.log")"
		fi
	elif [ "$st" = held ] && grep -q 'route replace' "$T/ip.log" && ! grep -q 'flush' "$T/ip.log" && ! grep -q direct "$T/xray.log"; then
		ok "tunnel down, kill switch: the route stays, nothing goes direct"
	else
		bad "tunnel held: $st / $(cat "$T/ip.log") / $(cat "$T/xray.log")"
	fi
done

# A server pinned by hand stops answering while another one works: no other
# server takes over (a choice made by hand stays), the section goes direct
# like one whose servers do not answer, and back to the pinned one when it
# answers. A stand-in left by an older Mayhem is dropped.
nodes false
sed -i 's/"mode": "auto", "balancer": "bal-auto",/"mode": "auto", "balancer": "bal-auto", "override": "n-auto-1",/' "$T/run/nodes.json"
echo '{ "pid": "4242", "sections": { "auto": { "down": false, "fails": 0, "stand_in": { "pin": "n-auto-1", "tag": "n-auto-2" } } } }' > "$T/run/health.json"
echo '{ "n-auto-1": { "alive": true, "delay": 50 }, "n-auto-2": { "alive": true, "delay": 100 } }' > "$T/obs.json"
printf 'n-auto-1\n' > "$T/dead"
tick
if [ "$(bo bal-auto n-auto-2)" = 0 ] && [ "$(bo bal-auto n-auto-1)" = 1 ] && ! down auto; then
	ok "a dead pinned server: no other server takes over, an old stand-in goes"
else
	bad "pinned: $(cat "$T/xray.log")"
fi
tick
if [ "$(bo bal-auto n-auto-2)" = 0 ] && [ "$(bo bal-auto direct)" = 1 ] && down auto; then ok "a dead pinned server: the section goes direct, not to another server"; else bad "pinned down: $(cat "$T/xray.log")"; fi
: > "$T/dead"
tick
if [ "$(bo bal-auto n-auto-1)" = 1 ] && [ "$(bo bal-auto n-auto-2)" = 0 ] && ! down auto; then ok "the pinned server is back when it answers"; else bad "pinned back: $(cat "$T/xray.log")"; fi

# Automatic choice: the fastest server stops answering, but xray's own checks
# (minutes apart) still pick it. Another one that answers is pinned at once,
# and let go when xray's checks no longer pick the dead one.
nodes false
rm -f "$T/run/health.json"
echo '{ "n-auto-1": { "alive": true, "delay": 50 }, "n-auto-2": { "alive": true, "delay": 100 }, "n-auto-3": { "alive": true, "delay": 300 } }' > "$T/obs.json"
printf 'n-auto-1\n' > "$T/dead"
tick
if [ "$(bo bal-auto n-auto-2)" = 1 ] && ! down auto; then ok "automatic: a dead fastest server is left at once for the next one"; else bad "auto failover: $(cat "$T/xray.log")"; fi
tick
if [ ! -s "$T/xray.log" ]; then ok "automatic: the pin holds while xray still picks the dead server"; else bad "auto pin held: $(cat "$T/xray.log")"; fi
echo '{ "n-auto-1": { "alive": false, "delay": 0 }, "n-auto-2": { "alive": true, "delay": 100 }, "n-auto-3": { "alive": true, "delay": 300 } }' > "$T/obs.json"
tick
if grep -q -- '-b bal-auto -r' "$T/xray.log"; then ok "automatic: the pin goes once xray sees the server dead"; else bad "auto unpin: $(cat "$T/xray.log")"; fi
: > "$T/dead"

# xray uses another server than the observatory's fastest (delays close to
# each other): the one xray says it takes is checked, and left when dead.
nodes false
rm -f "$T/run/health.json"
echo '{ "n-auto-1": { "alive": true, "delay": 50 }, "n-auto-2": { "alive": true, "delay": 55 } }' > "$T/obs.json"
printf '  - Selecting Override:\n  - Selects:\n    1   n-auto-2\n    2   n-auto-1\n' > "$T/bi"
printf 'n-auto-2\n' > "$T/dead"
tick
if [ "$(bo bal-auto n-auto-1)" = 1 ] && ! down auto; then ok "the server xray says it uses is the one checked"; else bad "xray's choice: $(cat "$T/xray.log")"; fi
rm -f "$T/bi"
: > "$T/dead"

# A plain automatic section whose own path answers: one check of the path,
# no xray process to learn which server it uses, no check of each server.
nodes false
rm -f "$T/run/health.json" "$T/bi.log"
: > "$T/sec_ok"
: > "$T/curl.log"
tick
if [ ! -s "$T/bi.log" ] && grep -q ' sec-auto ' "$T/curl.log" && ! grep -q ' n-auto-' "$T/curl.log" && ! grep -q 'bal-auto' "$T/xray.log"; then
	ok "automatic: its own path answers, xray is not asked which server it uses"
else
	bad "automatic path: bi $(cat "$T/bi.log" 2>/dev/null) / $(cat "$T/curl.log")"
fi
# Ten runs with nothing changed: xray is asked at most once which server a
# balancer takes (an xray process of its own every time).
i=0
while [ "$i" -lt 10 ]; do
	tick
	i=$((i + 1))
done
n="$(grep -c 'api bi' "$T/bi.log" 2>/dev/null)"
if [ "${n:-0}" -le 1 ]; then ok "ten runs, nothing changed: api bi at most once ($n)"; else bad "ten runs: api bi $n times"; fi
rm -f "$T/sec_ok"

# Sections are checked at once: three silent sections cost one wave of
# checks and one of retries, not one per section.
nodes false
rm -f "$T/run/health.json"
printf 'n-pool-a\nn-ch-1\nn-ch-2\nn-ch-3\nn-auto-1\nn-auto-2\nn-auto-3\n' > "$T/dead"
# curl that takes a second for every check
mv "$T/bin/curl" "$T/bin/curl.real"
# shellcheck disable=SC2016
printf '#!/bin/sh\ncase "$*" in *debug/vars*) exec "$(dirname "$0")/curl.real" "$@" ;; esac\nsleep 1\nexec "$(dirname "$0")/curl.real" "$@"\n' > "$T/bin/curl"
chmod +x "$T/bin/curl"
s0="$(date +%s)"
tick
took=$(( $(date +%s) - s0 ))
mv "$T/bin/curl.real" "$T/bin/curl"
if [ "$took" -le 4 ]; then
	ok "silent sections are checked at once (${took} s for 1 s checks)"
else
	bad "silent sections took ${took} s for 1 s checks"
fi
: > "$T/dead"

# The dashboard's URL test a moment ago: n-auto-3 answered it, n-auto-2 (the
# observatory's next fastest) did not - n-auto-3 takes over.
nodes false
rm -f "$T/run/health.json"
echo '{ "n-auto-1": { "alive": true, "delay": 50 }, "n-auto-2": { "alive": true, "delay": 100 }, "n-auto-3": { "alive": true, "delay": 300 } }' > "$T/obs.json"
printf 'n-auto-1\n' > "$T/dead"
: > "$T/run/warm.alive"
printf '{ "results": { "n-auto-3": { "ms": 30, "at": %s }, "n-auto-2": { "error": "timeout", "at": %s } } }' "$(date +%s)" "$(date +%s)" > "$T/run/warm.json"
tick
if [ "$(bo bal-auto n-auto-3)" = 1 ]; then ok "the dashboard's URL test picks the server that takes over"; else bad "warm hint: $(cat "$T/xray.log")"; fi
rm -f "$T/run/warm.alive" "$T/run/warm.json"
: > "$T/dead"

# One run of the scheduler (MAYHEM_TICK): a server that answered is not asked
# again; one that failed is; another run asks again.
chk() { MAYHEM_TICK="$1" "$UCODE" -L "$FILES/usr/share/ucode/*.uc" -e "import * as c from 'mayhem.check'; c.works_many([ '$2' ], 'http://x/', 1);"; }
printf 'n-dead\n' > "$T/dead"
: > "$T/curl.log"
chk 7 n-live; chk 7 n-live; chk 7 n-dead; chk 7 n-dead; chk 8 n-live
if [ "$(grep -c ' n-live ' "$T/curl.log")" = 2 ] && [ "$(grep -c ' n-dead ' "$T/curl.log")" = 2 ]; then
	ok "a server that answered is not asked twice in one run, a dead one is"
else
	bad "check cache: $(cat "$T/curl.log")"
fi
: > "$T/dead"

# dnsmasq reads the servers file as its own user: readable by all, even
# with a strict umask and when an older Mayhem wrote it root-only.
(
	umask 077
	sh -c '. "$MAYHEM_LIB_DIR/lib.sh"; mayhem_dns_servers isp' >/dev/null 2>&1
)
chmod 600 "$MAYHEM_DNS_SERVERS" 2>/dev/null
( umask 077; sh -c '. "$MAYHEM_LIB_DIR/lib.sh"; mayhem_dns_servers isp' >/dev/null 2>&1 )
case "$(ls -l "$MAYHEM_DNS_SERVERS" 2>/dev/null)" in
	-rw-r--r--*) ok "the dnsmasq servers file is readable by dnsmasq" ;;
	*) bad "servers file: $(ls -l "$MAYHEM_DNS_SERVERS" 2>&1)" ;;
esac

# No fallback chain and every server answers: xray's /debug/vars is not
# asked, and nodes.json is parsed no more than twice in a run.
cat > "$T/run/nodes.json" <<'EOF'
{ "generated": 9, "killswitch": false, "probe_url": "http://www.gstatic.com/generate_204", "default_section": "pool",
  "sections": {
    "pool": { "type": "proxy", "mode": "single", "nodes": [ { "tag": "n-pool-a", "name": "A" } ] },
    "auto": { "type": "proxy", "mode": "auto", "balancer": "bal-auto", "nodes": [ { "tag": "n-auto-1", "name": "1" }, { "tag": "n-auto-2", "name": "2" } ] }
  } }
EOF
rm -f "$T/run/health.json" "$T/run/check.seen"
: > "$T/sec_ok"
: > "$T/dead"
: > "$T/curl.log"
reads=""
if command -v strace >/dev/null 2>&1 && strace -o /dev/null true 2>/dev/null; then
	strace -f -e trace=open,openat -o "$T/strace.log" "$UCODE" -L "$FILES/usr/share/ucode/*.uc" "$FILES/usr/share/mayhem/health.uc" 2>"$T/err"
	reads="$(grep -c 'nodes.json", O_RDONLY' "$T/strace.log")"
else
	tick
fi
if grep -q '/debug/vars' "$T/curl.log"; then
	bad "no chains: /debug/vars asked: $(cat "$T/curl.log")"
elif [ -n "$reads" ] && [ "$reads" -gt 2 ]; then
	bad "no chains: nodes.json read $reads times"
else
	ok "no chains, all answer: the observatory is not asked${reads:+, nodes.json read $reads times}"
fi

rm -rf "$T"
[ "$fail" = 0 ] && echo "health tests passed"
exit "$fail"
