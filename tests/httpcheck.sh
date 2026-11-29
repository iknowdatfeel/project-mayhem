#!/bin/sh
# The checks of health.uc (mayhem.check works_many) from its own sockets
# against a fake SOCKS inbound (tests/warm/fake_socks.py on 127.0.0.1:12782):
# every server at once, any HTTP answer counts, one that does not answer or
# is refused is missing, and no curl runs for a plain http:// URL. An
# https:// URL and MAYHEM_CHECK_CURL=1 go through curl.
#   UCODE=ucode tests/httpcheck.sh      (needs ucode's socket module and python3)

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UCODE="${UCODE:-ucode}"
T="$(mktemp -d)"
fail=0
FAKE=""

cleanup() {
	[ -n "$FAKE" ] && kill "$FAKE" 2>/dev/null
	rm -rf "$T"
}
trap cleanup EXIT

ok() { printf 'ok   %s\n' "$1"; }
bad() {
	printf 'FAIL %s\n' "$1"
	fail=1
	if [ -n "${GITHUB_ACTIONS:-}" ]; then
		printf '::error title=%s::%s\n' "$(basename "$0")" "$1"
	fi
}

if ! "$UCODE" -e 'import * as s from "socket";' 2>/dev/null; then
	echo "skip: ucode has no socket module"
	exit 0
fi

mkdir -p "$T/run" "$T/bin"
# curl: only logged (it must not run for http://), answers 204.
cat > "$T/bin/curl" <<'EOF'
#!/bin/sh
echo "curl $*" >> "$STUB/curl.log"
printf '204 0.01'
EOF
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" MAYHEM_RUN_DIR="$T/run" STUB="$T"

python3 "$ROOT/tests/warm/fake_socks.py" "$T/log" &
FAKE=$!
i=0
while ! grep -q listening "$T/log" 2>/dev/null; do
	i=$((i + 1)); [ "$i" -gt 50 ] && { echo "fake SOCKS did not start (port 12782 busy?)"; exit 1; }
	sleep 0.1
done

check() {
	# $1 URL; prints { user: ms } of those that answered
	"$UCODE" -L "$ROOT/mayhem/files/usr/share/ucode/*.uc" -e "
		import * as c from 'mayhem.check';
		print(sprintf('%J', c.works_many([ 'n-fast', 'n-503', 'n-close', 'n-dead', 'n-refused' ], '$1', 2)));
	"
}
has() { printf '%s' "$1" | grep -q "\"$2\": *[0-9]"; }

start="$(date +%s)"
out="$(check http://www.gstatic.com/generate_204)"
took=$(($(date +%s) - start))

if has "$out" n-fast && has "$out" n-503 && has "$out" n-close; then
	ok "servers that answer HTTP (204, 503, with Connection: close) count"
else
	bad "answers: $out"
fi
if ! has "$out" n-dead && ! has "$out" n-refused; then
	ok "a server that does not answer and a refused user are missing"
else
	bad "no answer / refused: $out"
fi
if [ "$took" -le 4 ]; then
	ok "all at once: a dead server costs the timeout once ($took s)"
else
	bad "took $took s for a timeout of 2 s"
fi
if [ ! -s "$T/curl.log" ]; then
	ok "no curl for an http:// URL"
else
	bad "curl ran: $(cat "$T/curl.log")"
fi
if [ "$(grep -c 'request n-fast' "$T/log")" = 1 ]; then
	ok "one request per server"
else
	bad "requests: $(cat "$T/log")"
fi

: > "$T/curl.log"
out="$(check https://www.gstatic.com/generate_204)"
if [ "$(grep -c '^curl ' "$T/curl.log")" = 5 ] && has "$out" n-fast; then
	ok "an https:// URL goes through curl"
else
	bad "https: $(cat "$T/curl.log") / $out"
fi

: > "$T/curl.log"
out="$(export MAYHEM_CHECK_CURL=1; check http://www.gstatic.com/generate_204)"
if [ "$(grep -c '^curl ' "$T/curl.log")" = 5 ]; then
	ok "MAYHEM_CHECK_CURL=1: curl"
else
	bad "MAYHEM_CHECK_CURL: $(cat "$T/curl.log")"
fi

exit "$fail"
