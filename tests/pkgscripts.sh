#!/bin/sh
# The package's prerm, postrm and postinst from mayhem/Makefile with
# stand-ins: an update through opkg (PKG_UPGRADE=1) neither disables the
# service nor removes anything; a removal does both, as before; an install or
# an update installs the pinned xray in the background.
#   tests/pkgscripts.sh

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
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

mkdir -p "$T/bin" "$T/init.d" "$T/sysctl.d"
# shellcheck disable=SC2016 # $1 and $* of the stand-ins
for s in mayhem mayhem-hold; do
	printf '#!/bin/sh\necho "%s $1" >> "%s/calls"\n' "$s" "$T" > "$T/init.d/$s"
done
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "rm $*" >> "%s/calls"\n' "$T" > "$T/bin/rm"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "sysctl $*" >> "%s/calls"\n' "$T" > "$T/bin/sysctl"
chmod +x "$T/init.d/"* "$T/bin/"*

# The script of a define block, as the package gets it ($$ -> $), with the
# stand-ins' paths.
script() {
	sed -n "/^define Package\/mayhem\/$1\$/,/^endef\$/p" "$ROOT/mayhem/Makefile" | sed '1d;$d' |
		sed -e 's/\$\$/$/g' -e "s|/etc/init.d/|$T/init.d/|g" -e "s|/etc/sysctl.d/|$T/sysctl.d/|g" > "$T/$1"
}
script prerm
script postrm

run() {
	# $1 script, $2 PKG_UPGRADE ('' for none), $3 the argument
	: > "$T/calls"
	: > "$T/sysctl.d/12-mayhem-bbr.conf"
	if [ -n "$2" ]; then
		PATH="$T/bin:$PATH" PKG_UPGRADE="$2" sh "$T/$1" "$3" >/dev/null 2>&1
	else
		env -u PKG_UPGRADE PATH="$T/bin:$PATH" sh "$T/$1" "$3" >/dev/null 2>&1
	fi
}

run prerm 1 upgrade
if [ ! -s "$T/calls" ]; then
	ok "prerm on an update: the service is not disabled"
else
	bad "prerm on an update: $(tr '\n' '|' < "$T/calls")"
fi

run postrm 1 upgrade
if [ ! -s "$T/calls" ]; then
	ok "postrm on an update: nothing removed"
else
	bad "postrm on an update: $(tr '\n' '|' < "$T/calls")"
fi

run prerm '' remove
if grep -q '^mayhem disable$' "$T/calls" && grep -q '^mayhem-hold disable$' "$T/calls"; then
	ok "prerm on removal: the service is disabled"
else
	bad "prerm on removal: $(tr '\n' '|' < "$T/calls")"
fi

run postrm '' remove
if grep -q '^rm -f /usr/libexec/mayhem/xray$' "$T/calls" && grep -q '^rm -rf /var/run/mayhem$' "$T/calls" &&
   grep -q "^rm -f $T/sysctl.d/12-mayhem-bbr.conf\$" "$T/calls"; then
	ok "postrm on removal: xray, the run directory and BBR go"
else
	bad "postrm on removal: $(tr '\n' '|' < "$T/calls")"
fi
if grep -q '^sysctl -w net.ipv4.tcp_congestion_control=cubic$' "$T/calls"; then
	ok "postrm on removal: TCP back to cubic without a saved choice"
else
	bad "postrm on removal without a saved choice: $(tr '\n' '|' < "$T/calls")"
fi

# The firmware had another one before mayhem bbr: that one comes back.
: > "$T/calls"
printf '# Mayhem: TCP BBR\n# was: reno\nnet.ipv4.tcp_congestion_control=bbr\n' > "$T/sysctl.d/12-mayhem-bbr.conf"
env -u PKG_UPGRADE PATH="$T/bin:$PATH" sh "$T/postrm" remove >/dev/null 2>&1
if grep -q '^sysctl -w net.ipv4.tcp_congestion_control=reno$' "$T/calls"; then
	ok "postrm on removal: the saved TCP congestion control comes back"
else
	bad "postrm on removal with a saved choice: $(tr '\n' '|' < "$T/calls")"
fi

# postinst (apk and opkg, an install or an update): the pinned xray is
# installed in the background once the package manager is done; not into
# an image being built (IPKG_INSTROOT).
sed -n '/^define Package\/mayhem\/postinst$/,/^endef$/p' "$ROOT/mayhem/Makefile" | sed '1d;$d' |
	sed -e 's/\$\$/$/g' -e "s|/usr/bin/mayhem|$T/bin/mayhem|g" > "$T/postinst"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "mayhem $*" >> "%s/calls"\necho "Installed: Xray 26.11.9"\n' "$T" > "$T/bin/mayhem"
# shellcheck disable=SC2016
printf '#!/bin/sh\ncat >> "%s/log"\n' "$T" > "$T/bin/logger"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/pidof"
chmod +x "$T/bin/mayhem" "$T/bin/logger" "$T/bin/pidof"
: > "$T/calls"
IPKG_INSTROOT="$T/root" PATH="$T/bin:$PATH" sh "$T/postinst" >/dev/null 2>&1
sleep 1
if [ ! -s "$T/calls" ]; then
	ok "postinst into an image: no xray install"
else
	bad "postinst into an image: $(tr '\n' '|' < "$T/calls")"
fi
env -u IPKG_INSTROOT PATH="$T/bin:$PATH" sh "$T/postinst" >/dev/null 2>&1
rc=$?
i=0
while [ ! -s "$T/log" ] && [ "$i" -lt 20 ]; do sleep 0.2; i=$((i + 1)); done
if [ "$rc" = 0 ] && grep -q '^mayhem xray-install$' "$T/calls" && grep -q 'Installed: Xray' "$T/log"; then
	ok "postinst: the pinned xray installed in the background, its words in the log"
else
	bad "postinst: rc $rc, calls $(tr '\n' '|' < "$T/calls"), log $(cat "$T/log" 2>/dev/null)"
fi

/bin/rm -rf "$T"
exit "$fail"
