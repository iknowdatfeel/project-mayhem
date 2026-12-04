# Mayhem: helpers for the service, the xray wrapper and the CLI.
# shellcheck shell=ash

. "${MAYHEM_LIB_DIR:-/usr/share/mayhem}/const.sh"

mayhem_log() {
	# $1 message, $2 level (info|notice|warn|err)
	logger -t mayhem -p "daemon.${2:-info}" -- "$1"
}

# The run directory: server keys are in its files (xray.json, nodes.json),
# so only root reads it. Everything that creates it goes through here.
mayhem_run_dir() {
	mkdir -p "$MAYHEM_RUN_DIR" || return 1
	chmod 0700 "$MAYHEM_RUN_DIR" 2>/dev/null || true
}

# --- policy routing + nftables -----------------------------------------------

mayhem_net_up() {
	local run="$MAYHEM_RUN_DIR"
	local mark="$MAYHEM_FWMARK/$MAYHEM_FWMARK"

	local v6="${MAYHEM_IPV6:-0}"

	# Applied again on reload while traffic flows: rules that are in place
	# stay, the ruleset is swapped in one nft transaction.
	mayhem_ip_rule_has 4 || ip rule add fwmark "$mark" table "$MAYHEM_RT_TABLE" priority "$MAYHEM_RULE_PRIO" || return 1
	ip route replace local 0.0.0.0/0 dev lo table "$MAYHEM_RT_TABLE" || return 1

	if [ "$v6" = 1 ]; then
		if ! { mayhem_ip_rule_has 6 || ip -6 rule add fwmark "$mark" table "$MAYHEM_RT_TABLE" priority "$MAYHEM_RULE_PRIO"; } ||
		   ! ip -6 route replace local ::/0 dev lo table "$MAYHEM_RT_TABLE"; then
			mayhem_log "IPv6 interception is not available, IPv6 traffic goes direct" warn
			v6=0
		fi
	fi

	# Without IPv6 policy routing the IPv6 TPROXY rule would blackhole traffic
	# (mayhem_nft_apply). The table Mayhem put in (nft.applied) is changed
	# in place: the sets that stay the same are left as they are, with what
	# they hold (mayhem_nft_delta). Without it, or when nft refuses that,
	# the table is made anew, and the addresses dnsmasq put into its sets go
	# into it in the same transaction (mayhem_nft_kept). nft.how: which of
	# the two the last change was.
	local rc=1 tx="$run/nft.apply"

	if mayhem_nft_delta > "$tx"; then
		mayhem_nft_apply "$tx" "$v6" 2>/dev/null
		rc=$?
		[ "$rc" = 0 ] && echo delta > "$run/nft.how"
	fi

	if [ "$rc" != 0 ]; then
		{
			cat "$run/nft.conf"
			mayhem_nft_kept
		} > "$tx"

		mayhem_nft_apply "$tx" "$v6"
		rc=$?
		[ "$rc" = 0 ] && echo full > "$run/nft.how"
	fi

	# the rules and every kept address once more, in RAM
	rm -f "$tx"
	# what the kernel has now (a copy: nft.conf is replaced, never written
	# into, but the kill switch's hold copies over it)
	[ "$rc" = 0 ] && cp "$run/nft.conf" "$run/nft.applied"
	return "$rc"
}

# nft -f FILE; without IPv6 interception ($2 not 1) its IPv6 rules left out.
mayhem_nft_apply() {
	if [ "$2" = 1 ]; then
		nft -f "$1"
	else
		sed '/meta nfproto ipv6/d' "$1" | nft -f -
	fi
}

# The sets dnsmasq fills as it resolves (tun_<section>_d4, px_d6, oth_d4...):
# a new table starts with them empty, and devices that still have the
# addresses (their own DNS cache, a browser's) went the wrong way until they
# asked again - direct instead of through a tunnel. Prints the "add element"
# lines that put back what the running table has, for every such set whose
# domains did not change (the nftset= lines of dnsmasq's file in use and of
# the new one); a set whose domains changed starts empty, or a domain taken
# out of a tunnel would still go into it. The names of the sets that start
# empty go to nft.emptied.
mayhem_nft_kept() {
	local set

	: > "$MAYHEM_RUN_DIR/nft.emptied"
	# -t: without the elements of the sets (a geoip category is thousands)
	nft -t list table inet "$MAYHEM_NFT_TABLE" >/dev/null 2>&1 || return 0
	mayhem_nft_dyn_changed

	while read -r set; do
		if grep -qx -F "$set" "$MAYHEM_RUN_DIR/nft.changed"; then
			echo "$set" >> "$MAYHEM_RUN_DIR/nft.emptied"
			continue
		fi

		mayhem_nft_dump "$set"
	done < "$MAYHEM_RUN_DIR/nft.dynsets"
}

# nft.dynsets: the sets of nft.conf that dnsmasq fills; nft.changed: those of
# them whose domains changed (all of them when dnsmasq has no file of Mayhem
# yet).
mayhem_nft_dyn_changed() {
	local new="$MAYHEM_RUN_DIR/dnsmasq.conf" old="" d

	for d in $(mayhem_dnsmasq_dirs); do
		[ -f "$d/$MAYHEM_DNSMASQ_FILE" ] && { old="$d/$MAYHEM_DNSMASQ_FILE"; break; }
	done

	sed -n 's/^\tset \([A-Za-z0-9_]*_d[46]\) {$/\1/p' "$MAYHEM_RUN_DIR/nft.conf" > "$MAYHEM_RUN_DIR/nft.dynsets"
	if [ ! -s "$MAYHEM_RUN_DIR/nft.dynsets" ]; then
		: > "$MAYHEM_RUN_DIR/nft.changed"
		return 0
	fi

	# The sets whose nftset= lines changed between the old and the new file
	# (or all of them without an old one): one pass of awk over each file.
	# Only nftset= lines, and only the sets each one names (after its last
	# "/": "4#inet#TABLE#SET,6#inet#TABLE#SET"); the lines of a set are
	# compared one by one as they come. Gluing them into one string per set
	# copied it again for every line (seconds for a tunnel with a big list
	# in busybox awk), and every line was matched against every set.
	[ -f "$new" ] || new=/dev/null
	awk -v t="$MAYHEM_NFT_TABLE" -v have_old="$([ -n "$old" ] && echo 1)" '
		FILENAME == ARGV[1] { if ($0 != "") { want[$0] = 1; order[++n] = $0 } next }
		substr($0, 1, 7) != "nftset=" { next }
		{
			spec = $0
			sub(/.*\//, "", spec)
			k = split(spec, e, ",")
			for (i = 1; i <= k; i++) {
				if (split(e[i], f, "#") != 4 || f[3] != t || !(f[4] in want))
					continue
				s = f[4]
				if (FILENAME == ARGV[2])
					old[s, ++co[s]] = $0
				else if (old[s, ++cn[s]] != $0)
					diff[s] = 1
			}
		}
		END {
			for (i = 1; i <= n; i++) {
				s = order[i]
				if (have_old != 1 || diff[s] || co[s] + 0 != cn[s] + 0)
					print s
			}
		}' "$MAYHEM_RUN_DIR/nft.dynsets" "${old:-/dev/null}" "$new" > "$MAYHEM_RUN_DIR/nft.changed"
}

# The "add element" lines that put back what the running set $1 holds.
mayhem_nft_dump() {
	# "elements = { a, b expires 5m,\n c }": the addresses, 500 a line.
	nft list set inet "$MAYHEM_NFT_TABLE" "$1" 2>/dev/null | awk -v t="$MAYHEM_NFT_TABLE" -v s="$1" '
		/elements = \{/ { on = 1; sub(/.*elements = \{/, "") }
		on {
			end = sub(/\}.*/, "")
			n = split($0, e, ",")
			for (i = 1; i <= n; i++) {
				m = split(e[i], w, " ")
				if (w[1] != "") {
					ex = ""
					for (j = 2; j < m; j++)
						if (w[j] == "expires" && w[j + 1] != "")
							ex = " expires " w[j + 1]
					a[++k] = w[1] ex
				}
			}
			if (end)
				on = 0
		}
		END {
			for (i = 1; i <= k; i += 500) {
				line = ""
				for (j = i; j <= k && j < i + 500; j++)
					line = line (j > i ? ", " : "") a[j]
				printf "add element inet %s %s { %s }\n", t, s, line
			}
		}'
}

# The new ruleset (nft.conf) as a change of the table Mayhem put in the
# kernel (nft.applied): every chain anew, the sets that differ or are new
# anew, those gone deleted, and the others left as they are - a geoip
# category is not loaded again, and what dnsmasq put into a set stays
# without being read out and put back. A set dnsmasq fills whose domains
# changed is emptied; one made anew gets back what it held when its domains
# did not change (as mayhem_nft_kept). Prints one transaction; 1 when there
# is no such table (then it is made anew).
mayhem_nft_delta() {
	local run="$MAYHEM_RUN_DIR" t="$MAYHEM_NFT_TABLE" plan="$MAYHEM_RUN_DIR/nft.plan" set

	: > "$run/nft.emptied"
	[ -s "$run/nft.applied" ] && [ -s "$run/nft.conf" ] || return 1
	nft -t list table inet "$t" >/dev/null 2>&1 || return 1

	# "chain NAME" for the chains of the old table, "drop SET" for its sets
	# that are gone or differ, "keep SET" or "new SET" for those of the new
	# one. The blocks are compared line by line as they come (a set of a
	# geoip category is thousands of lines).
	awk '
		/^\t(set|chain) [A-Za-z0-9_]+ \{$/ {
			k = $1; nm = $2; cur = k " " nm; inb = 1
			if (FILENAME == ARGV[1]) {
				if (k == "chain")
					chains[++nc] = nm
				else
					olds[nm] = 1
				oc[cur] = 0
			}
			else {
				ncn[cur] = 0
				if (k == "set") {
					news[nm] = 1
					order[++nn] = nm
				}
			}
			next
		}
		!inb { next }
		FILENAME == ARGV[1] { ol[cur, ++oc[cur]] = $0 }
		FILENAME == ARGV[2] && ol[cur, ++ncn[cur]] != $0 { diff[cur] = 1 }
		$0 == "\t}" { inb = 0 }
		END {
			for (i = 1; i <= nc; i++)
				print "chain " chains[i]
			for (s in olds)
				if (!(s in news) || diff["set " s] || oc["set " s] != ncn["set " s])
					print "drop " s
			for (i = 1; i <= nn; i++) {
				s = order[i]
				if ((s in olds) && !diff["set " s] && oc["set " s] == ncn["set " s])
					print "keep " s
				else
					print "new " s
			}
		}' "$run/nft.applied" "$run/nft.conf" > "$plan" || { rm -f "$plan"; return 1; }

	mayhem_nft_dyn_changed

	# The rules go first (nothing then refers to a set), the sets that go
	# next, then the new table: its new sets and every chain.
	awk -v t="$t" '$1 == "chain" { print "flush chain inet " t " " $2 }' "$plan"
	awk -v t="$t" '$1 == "chain" { print "delete chain inet " t " " $2 }' "$plan"
	awk -v t="$t" '$1 == "drop" { print "delete set inet " t " " $2 }' "$plan"
	awk -v t="$t" '
		FILENAME == ARGV[1] { if ($1 == "keep") keep[$2] = 1; next }
		!on { if ($0 == "table inet " t " {") { on = 1; print } next }
		/^\tset [A-Za-z0-9_]+ \{$/ { skip = ($2 in keep) }
		!skip { print }
		skip && $0 == "\t}" { skip = 0 }' "$plan" "$run/nft.conf"

	while read -r set; do
		if grep -qxF "keep $set" "$plan"; then
			grep -qxF "$set" "$run/nft.changed" || continue
			echo "flush set inet $t $set"
			echo "$set" >> "$run/nft.emptied"
		elif grep -qxF "$set" "$run/nft.changed"; then
			echo "$set" >> "$run/nft.emptied"
		else
			mayhem_nft_dump "$set"
		fi
	done < "$run/nft.dynsets"

	rm -f "$plan"
	return 0
}

# Is the fwmark rule of IPv$1 in place?
mayhem_ip_rule_has() {
	ip -"$1" rule show 2>/dev/null | grep -qE "fwmark $MAYHEM_FWMARK(/$MAYHEM_FWMARK)? lookup $MAYHEM_RT_TABLE( |\$)"
}

# Atomically append restart marker to xray.key via a temporary file,
# ensuring running.xray.key is never modified even if created from a shared source.
mayhem_mark_restart() {
	local tmp="$MAYHEM_RUN_DIR/xray.key.tmp.$$"
	{
		cat "$MAYHEM_RUN_DIR/xray.key" 2>/dev/null
		echo "restart $(date +%s)"
	} > "$tmp"
	mv -f "$tmp" "$MAYHEM_RUN_DIR/xray.key"
}

# Will procd restart running xray for this start? Its instance watches
# xray.key and geo.stamp (mayhem_instances): one of them differs from what
# running xray started with (xray-run copies them). live.uc asks the same.
# Without the copies it is not told: then the rules go in as before.
mayhem_xray_restarts() {
	local run="$MAYHEM_RUN_DIR"

	[ -f "$run/active" ] || return 1
	{ [ -f "$run/running.xray.key" ] && ! cmp -s "$run/xray.key" "$run/running.xray.key"; } ||
		{ [ -f "$run/running.geo.stamp" ] && ! cmp -s "$run/geo.stamp" "$run/running.geo.stamp"; }
}

# Reload while xray works: new firewall rules and tunnel routes go in place
# without restarting xray (a new section, a tunnel chosen as the main server).
# dnsmasq is told in mayhem_dns_up (MAYHEM_DNS_FLUSH), which runs next: once
# at most, and not at all when it restarts dnsmasq.
mayhem_net_refresh() {
	[ -f "$MAYHEM_RUN_DIR/active" ] || return 0

	# procd restarts xray right after this start: the new xray-run puts in
	# the whole ruleset and points dnsmasq at xray itself, and the stopped
	# one takes them out (kill switch off). Put in here as well, the ruleset
	# was loaded twice within seconds and dnsmasq told twice more. Only the
	# rules of tunnels that are gone go here: with the kill switch the
	# stopped xray-run leaves them, and the new one only adds.
	if mayhem_xray_restarts; then
		if ! cmp -s "$MAYHEM_RUN_DIR/tunnels" "$MAYHEM_RUN_DIR/running.tunnels"; then
			mayhem_tunnels_sync "$MAYHEM_RUN_DIR/running.tunnels" "$MAYHEM_RUN_DIR/tunnels" nocheck
			cp "$MAYHEM_RUN_DIR/tunnels" "$MAYHEM_RUN_DIR/running.tunnels" 2>/dev/null
		fi
		return 0
	fi

	if ! cmp -s "$MAYHEM_RUN_DIR/nft.conf" "$MAYHEM_RUN_DIR/running.nft.conf"; then
		if mayhem_net_up; then
			cp "$MAYHEM_RUN_DIR/nft.conf" "$MAYHEM_RUN_DIR/running.nft.conf"
			mayhem_log "firewall rules changed without a restart"
			# A set that starts empty (its domains changed) is filled by
			# dnsmasq as it resolves; it does that for upstream answers only,
			# not for what it has cached: its cache must go so the set fills.
			# Its domains changed, so did dnsmasq's file: mayhem_dns_up
			# restarts dnsmasq (no cache after that) and drops the cache
			# only when it does not.
			[ -s "$MAYHEM_RUN_DIR/nft.emptied" ] && grep -q 'nftset=' "$MAYHEM_RUN_DIR/dnsmasq.conf" 2>/dev/null && MAYHEM_DNS_FLUSH=1
		else
			mayhem_log "could not change the firewall rules, restarting xray" warn
			mayhem_mark_restart
			return 1
		fi
	fi

	if ! cmp -s "$MAYHEM_RUN_DIR/tunnels" "$MAYHEM_RUN_DIR/running.tunnels"; then
		mayhem_tunnels_sync "$MAYHEM_RUN_DIR/running.tunnels" "$MAYHEM_RUN_DIR/tunnels"
		cp "$MAYHEM_RUN_DIR/tunnels" "$MAYHEM_RUN_DIR/running.tunnels" 2>/dev/null
	fi

	# New names of the rules (a section, a geo update): dnsmasq sends them to
	# xray from now on - told by mayhem_dns_up, with the cache above.
	MAYHEM_HUP_LATER=1
	mayhem_dns_servers xray
	MAYHEM_HUP_LATER=0

	return 0
}

# The rules of FILE with the path generation GEN (1-3) in its two places:
# the check of the connection's mark and the mark set on it. The same as
# apply_generation() of mayhem.build (tests/run.sh compares them).
mayhem_nft_set_gen() {
	local hex

	hex="$(printf '0x%x' $(($2 << 28)))"
	sed -e "s/ct mark & 0x30000000 != 0x[0-9a-fA-F]*/ct mark \\& 0x30000000 != $hex/g" \
		-e "s/ct mark set ct mark & 0xcfffffff | 0x[0-9a-fA-F]*/ct mark set ct mark \\& 0xcfffffff | $hex/g" "$1"
}

# A server chosen by hand without a restart: the path generation of
# nodes.json goes into the running rules, so connections of the old one are
# reset (chain stale) and devices reconnect through the new server at once.
# Only the chain prerouting carries the generation: it is swapped in one
# transaction, the sets keep what dnsmasq put in them. The files follow only
# once the kernel has it. Run under mayhem_lock start (no reload meanwhile).
mayhem_net_generation() {
	local run="$MAYHEM_RUN_DIR" gen f tx="$MAYHEM_RUN_DIR/nft.gen.$$"

	[ -f "$run/active" ] && [ -f "$run/running.nft.conf" ] || return 1
	gen="$(sed -n 's/.*"generation": *\([1-3]\).*/\1/p' "$run/nodes.json" 2>/dev/null | head -n 1)"
	[ -n "$gen" ] || return 1

	for f in running.nft.conf nft.conf; do
		[ -f "$run/$f" ] || continue
		mayhem_nft_set_gen "$run/$f" "$gen" > "$tx.$f" || { rm -f "$tx".*; return 1; }
	done

	# Nothing to do: the kernel has it already.
	if cmp -s "$tx.running.nft.conf" "$run/running.nft.conf"; then
		rm -f "$tx".*
		return 0
	fi

	{
		echo "flush chain inet $MAYHEM_NFT_TABLE prerouting"
		echo "table inet $MAYHEM_NFT_TABLE {"
		awk '/^\tchain prerouting \{$/ { on = 1 } on { print } on && /^\t\}$/ { exit }' "$tx.running.nft.conf"
		echo "}"
	} > "$tx"

	# IPv6 lines only where IPv6 is intercepted (mayhem_net_up).
	mayhem_ip_rule_has 6 || sed -i '/meta nfproto ipv6/d' "$tx"

	if ! grep -q 'chain prerouting' "$tx" || ! nft -f "$tx" 2>/dev/null; then
		rm -f "$tx" "$tx".*
		return 1
	fi

	for f in running.nft.conf nft.conf; do
		[ -f "$tx.$f" ] && mv -f "$tx.$f" "$run/$f"
	done

	rm -f "$tx"
	return 0
}

mayhem_net_down() {
	local mark="$MAYHEM_FWMARK/$MAYHEM_FWMARK"
	local i

	mayhem_tunnels_down

	nft delete table inet "$MAYHEM_NFT_TABLE" 2>/dev/null
	rm -f "$MAYHEM_RUN_DIR/nft.applied"

	for i in 1 2 3; do
		ip rule del fwmark "$mark" table "$MAYHEM_RT_TABLE" 2>/dev/null || break
	done
	ip route flush table "$MAYHEM_RT_TABLE" 2>/dev/null

	for i in 1 2 3; do
		ip -6 rule del fwmark "$mark" table "$MAYHEM_RT_TABLE" 2>/dev/null || break
	done
	ip -6 route flush table "$MAYHEM_RT_TABLE" 2>/dev/null

	return 0
}

# Kill switch (settings.killswitch): VPN traffic waits when its servers,
# DNS, tunnel or Xray fail. Explicit Direct rules remain bypasses.
mayhem_killswitch() {
	grep -q '^MAYHEM_KILLSWITCH=1$' "$MAYHEM_RUN_DIR/env" 2>/dev/null
}

# --- kill switch while Mayhem does not run ---------------------------------------
# With the kill switch and its option "hold while Mayhem is off" on
# (settings.killswitch_hold), the traffic Mayhem sends through a proxy or a
# tunnel also waits while Mayhem itself is stopped or turned off, and from
# the boot of the router on: Mayhem's rules stay with nothing behind them
# (what would go to xray is refused, a tunnel section's traffic goes
# nowhere, the names xray resolves get no answer), while exclusions and
# blocking work as with Mayhem on. It ends when Mayhem starts again or the
# kill switch is turned off (Settings, the dashboard, `mayhem killswitch
# off`). The rules for a boot are kept on flash (MAYHEM_HOLD_DIR), written
# only when they change.

# Does the kill switch hold the traffic while Mayhem is off? Its own option
# (settings.killswitch_hold), only with the kill switch on - the user's word
# now, not the last generated one.
mayhem_hold_on() {
	[ "${MAYHEM_KS:-$(uci -q get mayhem.settings.killswitch)}" = 1 ] &&
		[ "${MAYHEM_KS_HOLD:-$(uci -q get mayhem.settings.killswitch_hold)}" = 1 ]
}

# Is Mayhem running (procd has its instances, or xray-run is alive)?
mayhem_running() {
	local pid

	pid="$(cat "$MAYHEM_RUN_DIR/xray-run.pid" 2>/dev/null)"
	[ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && return 0
	"${MAYHEM_INIT:-/etc/init.d/mayhem}" running >/dev/null 2>&1
}

# The rules of the last generated configuration to flash, for a hold after a
# boot; with the kill switch off, the copy goes. The path generation of the
# moment does not matter for a hold: kept as generation 1, so a server chosen
# by hand writes nothing.
mayhem_hold_save() {
	local d="$MAYHEM_HOLD_DIR" run="$MAYHEM_RUN_DIR" f src

	[ -n "$d" ] || return 1

	if ! mayhem_hold_on; then
		rm -rf "$d"
		return 0
	fi

	[ -s "$run/nft.conf" ] || return 1
	mkdir -p "$d" && chmod 0700 "$d" || return 1

	mayhem_nft_set_gen "$run/nft.conf" 1 > "$run/hold.nft" || return 1
	grep '^MAYHEM_IPV6=' "$run/env" > "$run/hold.env" 2>/dev/null

	for f in nft dnsmasq.conf dns.xray tunnels env; do
		case "$f" in
			nft) src="$run/hold.nft" ;;
			env) src="$run/hold.env" ;;
			*) src="$run/$f" ;;
		esac

		if [ ! -f "$src" ]; then
			rm -f "$d/$f"
		elif ! cmp -s "$src" "$d/$f"; then
			cp "$src" "$d/$f.tmp" && mv -f "$d/$f.tmp" "$d/$f"
		fi
	done

	rm -f "$run/hold.nft" "$run/hold.env"
	return 0
}

# Tunnel sections in kernel mode while held: their traffic goes nowhere, also
# when the tunnel itself works (it is Mayhem that sends traffic into it).
mayhem_tunnels_hold() {
	local name dev mark table v6 bal

	[ -s "$MAYHEM_RUN_DIR/tunnels" ] || return 0

	while read -r name dev mark table v6 bal; do
		[ "$mark" = - ] && continue
		mayhem_tun_rule_has 4 "$mark" "$table" ||
			ip rule add fwmark "$mark/$MAYHEM_TUN_MASK" table "$table" priority "$MAYHEM_TUN_RULE_PRIO"
		ip route replace blackhole default table "$table" 2>/dev/null

		if [ "$v6" = 1 ]; then
			mayhem_tun_rule_has 6 "$mark" "$table" ||
				ip -6 rule add fwmark "$mark/$MAYHEM_TUN_MASK" table "$table" priority "$MAYHEM_TUN_RULE_PRIO"
			ip -6 route replace blackhole default table "$table" 2>/dev/null
		fi

		echo held > "$MAYHEM_RUN_DIR/tunnel.$name"
	done < "$MAYHEM_RUN_DIR/tunnels"
}

# The hold: with the rules in the kernel (a stop), or from the copy on flash
# (a boot, Mayhem turned off). 1 when there is nothing to hold with: the
# kill switch was turned on, but Mayhem has not run with it yet.
mayhem_hold_up() {
	local run="$MAYHEM_RUN_DIR" d="$MAYHEM_HOLD_DIR" f

	mayhem_run_dir

	if ! nft -t list table inet "$MAYHEM_NFT_TABLE" >/dev/null 2>&1; then
		[ -s "$d/nft" ] || return 1

		cp "$d/nft" "$run/nft.conf" || return 1

		for f in dnsmasq.conf dns.xray tunnels; do
			rm -f "$run/$f"
			[ -f "$d/$f" ] && cp "$d/$f" "$run/$f"
		done

		if ! ( MAYHEM_IPV6=0; [ -f "$d/env" ] && . "$d/env"; mayhem_net_up ); then
			mayhem_log "kill switch: the rules could not be put in place, traffic is not held" err
			return 1
		fi

		cp "$run/nft.conf" "$run/running.nft.conf"
	fi

	mayhem_tunnels_hold

	# dnsmasq: Mayhem's file, and the names xray resolves sent to it (they
	# get no answer); the provider's servers for the rest.
	mayhem_dns_up hold
	mayhem_dns_servers xray

	rm -f "$run/active" "$run/health.json" "$run/dns.degraded"
	: > "$run/held"
	return 0
}

# The end of a hold (the kill switch was turned off while Mayhem is off):
# everything goes back to how it is without Mayhem.
mayhem_hold_release() {
	mayhem_dns_down
	mayhem_net_down
	rm -f "$MAYHEM_RUN_DIR/held"
	[ -n "$MAYHEM_HOLD_DIR" ] && rm -rf "$MAYHEM_HOLD_DIR"
	return 0
}

# What the stop of the service leaves: with the kill switch, a hold; without
# it, everything as it is without Mayhem. A restart without the kill switch
# keeps Mayhem's file in dnsmasq (see stop_service).
mayhem_service_stop() {
	if mayhem_hold_on && mayhem_hold_save && mayhem_hold_up; then
		mayhem_log "stopped; the kill switch holds the traffic of proxies and tunnels until Mayhem starts or the kill switch is turned off"
	elif mayhem_killswitch && { [ "${MAYHEM_RESTART:-0}" = 1 ] || [ "${PKG_UPGRADE:-0}" = 1 ]; }; then
		# A restart, or an update through opkg (its default_prerm stops the
		# service): with the kill switch the interception and dnsmasq stay as
		# they are, the traffic waits for the new xray instead of going
		# direct. "mayhem stop" still removes them.
		mayhem_log "stopped for a restart; the kill switch keeps the traffic waiting for xray"
	else
		if [ "${MAYHEM_RESTART:-0}" = 1 ]; then
			mayhem_dns_servers isp
		else
			mayhem_dns_down
		fi

		mayhem_net_down
		rm -f "$MAYHEM_RUN_DIR/held"
	fi

	# Nothing is redirected to xray from here on, also before xray-run sees it go.
	rm -f "$MAYHEM_RUN_DIR/health.json" "$MAYHEM_RUN_DIR/dns.degraded" "$MAYHEM_RUN_DIR/active"
}

# Mayhem does not run (turned off, stopped, a boot with it off) and the
# configuration changed, or an interface came up: the hold goes up, is
# brought up to date (the provider's DNS servers), or ends. Mayhem that runs
# looks after itself.
mayhem_hold_sync() {
	mayhem_lock start || return 1

	if mayhem_running; then
		:
	elif mayhem_hold_on; then
		mayhem_hold_up ||
			mayhem_log "kill switch: no rules to hold the traffic with yet, Mayhem has not run with the kill switch on" warn
	elif [ -f "$MAYHEM_RUN_DIR/held" ] || [ -d "$MAYHEM_HOLD_DIR" ]; then
		mayhem_hold_release
		mayhem_log "kill switch turned off: traffic goes direct while Mayhem is off"
	fi

	mayhem_unlock start
}

# --- tunnel sections ---------------------------------------------------------
# $MAYHEM_RUN_DIR/tunnels: "section device mark table v6 [bal]" per line. In kernel
# mode, marked packets use the section's routing table, which holds a default
# route into the device only while the tunnel works: otherwise the lookup
# falls through to the main table and the traffic goes direct. The xray path
# of every tunnel section is a balancer that is pointed at "direct" meanwhile.

mayhem_tunnels_up() {
	local name dev mark table v6

	[ -s "$MAYHEM_RUN_DIR/tunnels" ] || return 0

	# A hold of the kill switch may have put the rules in already.
	while read -r name dev mark table v6 bal; do
		[ "$mark" = - ] && continue
		mayhem_tun_rule_has 4 "$mark" "$table" ||
			ip rule add fwmark "$mark/$MAYHEM_TUN_MASK" table "$table" priority "$MAYHEM_TUN_RULE_PRIO"
		[ "$v6" = 1 ] && { mayhem_tun_rule_has 6 "$mark" "$table" ||
			ip -6 rule add fwmark "$mark/$MAYHEM_TUN_MASK" table "$table" priority "$MAYHEM_TUN_RULE_PRIO"; }
	done < "$MAYHEM_RUN_DIR/tunnels"

	rm -f "$MAYHEM_RUN_DIR"/tunnel.*
	mayhem_tunnels_check fresh
	return 0
}

# Is the rule of a tunnel table in place? $1 4|6, $2 mark, $3 table.
mayhem_tun_rule_has() {
	ip -"$1" rule show priority "$MAYHEM_TUN_RULE_PRIO" 2>/dev/null | grep -q "fwmark $2/$MAYHEM_TUN_MASK lookup $3\( \|\$\)"
}

# Reload: from the tunnels of $1 (in use) to those of $2. A tunnel that
# stays keeps its rule, its route and its state: taking all of them down
# and up again sent the traffic of every tunnel direct for as long as the
# checks took (seconds per idle tunnel). Only new tunnels are checked here;
# not at all with $3 "nocheck": xray restarts, and the new xray-run checks
# every tunnel (mayhem_tunnels_up).
mayhem_tunnels_sync() {
	local old="$1" new="$2" check="${3:-check}" name dev mark table v6 bal flushed="" line

	[ -s "$new" ] || { mayhem_tunnels_down; return 0; }

	# New lines: their rules first, then their state.
	while read -r name dev mark table v6 bal; do
		line="$name $dev $mark $table $v6${bal:+ $bal}"
		grep -qxF "$line" "$old" 2>/dev/null && continue
		rm -f "$MAYHEM_RUN_DIR/tunnel.$name" "$MAYHEM_RUN_DIR/tunnel.$name.sel"
		[ "$mark" = - ] && continue
		mayhem_tun_rule_has 4 "$mark" "$table" ||
			ip rule add fwmark "$mark/$MAYHEM_TUN_MASK" table "$table" priority "$MAYHEM_TUN_RULE_PRIO"
		if [ "$v6" = 1 ]; then
			mayhem_tun_rule_has 6 "$mark" "$table" ||
				ip -6 rule add fwmark "$mark/$MAYHEM_TUN_MASK" table "$table" priority "$MAYHEM_TUN_RULE_PRIO"
		fi
	done < "$new"

	# Lines that are gone: their rules, and their tables unless a new line
	# uses the same one.
	[ -s "$old" ] && while read -r name dev mark table v6 bal; do
		line="$name $dev $mark $table $v6${bal:+ $bal}"
		grep -qxF "$line" "$new" && continue
		awk -v n="$name" '$1 == n { f = 1 } END { exit !f }' "$new" || rm -f "$MAYHEM_RUN_DIR/tunnel.$name" "$MAYHEM_RUN_DIR/tunnel.$name.sel"
		[ "$mark" = - ] && continue
		if ! awk -v m="$mark" -v t="$table" '$3 == m && $4 == t { f = 1 } END { exit !f }' "$new"; then
			ip rule del fwmark "$mark/$MAYHEM_TUN_MASK" table "$table" priority "$MAYHEM_TUN_RULE_PRIO" 2>/dev/null
			ip -6 rule del fwmark "$mark/$MAYHEM_TUN_MASK" table "$table" priority "$MAYHEM_TUN_RULE_PRIO" 2>/dev/null
		fi
		case " $flushed " in *" $table "*) continue ;; esac
		if ! awk -v t="$table" '$4 == t { f = 1 } END { exit !f }' "$new"; then
			ip route flush table "$table" 2>/dev/null
			ip -6 route flush table "$table" 2>/dev/null
			flushed="$flushed $table"
		fi
	done < "$old"

	# The state of new tunnels (and routes of the tables they took over).
	[ "$check" = nocheck ] || mayhem_tunnels_check force
	return 0
}

mayhem_tunnels_down() {
	local i=0

	while ip rule del priority "$MAYHEM_TUN_RULE_PRIO" 2>/dev/null && [ "$i" -lt 64 ]; do i=$((i + 1)); done
	i=0
	while ip -6 rule del priority "$MAYHEM_TUN_RULE_PRIO" 2>/dev/null && [ "$i" -lt 64 ]; do i=$((i + 1)); done

	i=1
	while [ "$i" -le 32 ]; do
		ip route flush table $((110 + i)) 2>/dev/null
		ip -6 route flush table $((110 + i)) 2>/dev/null
		i=$((i + 1))
	done

	rm -f "$MAYHEM_RUN_DIR"/tunnel.*
	return 0
}

# Seconds since the newest WireGuard/AmneziaWG handshake of device $1; empty
# for other kinds of devices (they count as working while the link is up).
# "4 ADDR" or "6 ADDR": where to send a packet that wakes tunnel $1. Any
# IPv4 address (0.0.0.0/0): 1.1.1.1; else the first address of its first
# IPv4 subnet; without IPv4, 2606:4700:4700::1111 for ::/0, else the first
# address of its first IPv6 subnet.
mayhem_wake_addr() {
	local out

	out="$(awg show "$1" allowed-ips 2>/dev/null)" || out="$(wg show "$1" allowed-ips 2>/dev/null)" || out=""
	printf '%s\n' "$out" | awk '
		{
			for (i = 2; i <= NF; i++) {
				a = $i
				if (a == "0.0.0.0/0") any4 = 1
				else if (a == "::/0") any6 = 1
				else if (a ~ /^[0-9.]+\/[0-9]+$/) { if (f4 == "") f4 = a }
				else if (a ~ /:/ && a ~ /\//) { if (f6 == "") f6 = a }
			}
		}
		END {
			if (any4) print "4 1.1.1.1"
			else if (f4 != "") { sub(/\/.*/, "", f4); print "4 " f4 }
			else if (any6) print "6 2606:4700:4700::1111"
			else if (f6 != "") { sub(/\/.*/, "", f6); print "6 " f6 }
			else print "4 1.1.1.1"
		}'
}

mayhem_handshake_age() {
	local out now newest

	out="$(awg show "$1" latest-handshakes 2>/dev/null)" || out="$(wg show "$1" latest-handshakes 2>/dev/null)" || return 0
	newest="$(printf '%s\n' "$out" | awk '$2 > m { m = $2 } END { print m + 0 }')"
	now="$(date +%s)"

	if [ "$newest" -gt 0 ]; then
		echo $((now - newest))
	else
		echo 999999
	fi
}

mayhem_tunnel_ok() {
	local dev="$1" age

	[ -d "/sys/class/net/$dev" ] || return 1
	[ "$(cat "/sys/class/net/$dev/operstate" 2>/dev/null)" = down ] && return 1

	age="$(mayhem_handshake_age "$dev")"
	[ -z "$age" ] && return 0
	[ "$age" -le 180 ] && return 0

	# An idle tunnel does not handshake: send something through it and look
	# again. To an address its AllowedIPs take (WireGuard drops the rest).
	set -- $(mayhem_wake_addr "$dev")
	if ping "-$1" -c 1 -W 2 -I "$dev" "$2" >/dev/null 2>&1; then
		return 0
	fi
	sleep 2
	age="$(mayhem_handshake_age "$dev")"
	[ -n "$age" ] && [ "$age" -le 180 ]
}

# Brings each tunnel section's routes and xray balancer in line with the
# state of its tunnel. Runs every minute from the scheduler.
mayhem_tunnels_check() {
	local name dev mark table v6 state was xpid

	[ -s "$MAYHEM_RUN_DIR/tunnels" ] || return 0
	[ -f "$MAYHEM_RUN_DIR/active" ] || [ "$1" = force ] || [ "$1" = fresh ] || [ -f "$MAYHEM_RUN_DIR/xray.pid" ] || return 0

	while read -r name dev mark table v6 bal; do
		was="$(cat "$MAYHEM_RUN_DIR/tunnel.$name" 2>/dev/null)"

		if mayhem_tunnel_ok "$dev"; then
			state=up

			if [ "$table" != - ]; then
				ip route replace default dev "$dev" table "$table" 2>/dev/null
				[ "$v6" = 1 ] && ip -6 route replace default dev "$dev" table "$table" 2>/dev/null
			fi

			# bal 0: a server of a proxy section, chosen by hand; its
			# balancer keeps the choice. $1 "fresh": a new xray (xray-run,
			# mayhem_tunnels_up), whose balancers of tunnel sections hold no
			# choice to take back (the overrides name only those of proxy
			# sections): each call was one more xray process at its start,
			# before dnsmasq is pointed at it.
			if [ "$was" != up ] && [ "${bal:-1}" != 0 ] && [ "$1" != fresh ]; then
				mayhem_select "bal-$name" ""
				[ -n "$was" ] && mayhem_log "tunnel $dev of section $name works again"
			fi
		elif mayhem_killswitch; then
			# The traffic stays with the tunnel and waits for it: its
			# route stays (a blackhole when the device is gone), its
			# balancer keeps the tunnel.
			state=held

			if [ "$table" != - ]; then
				ip route replace default dev "$dev" table "$table" 2>/dev/null ||
					ip route replace blackhole default table "$table" 2>/dev/null
				if [ "$v6" = 1 ]; then
					ip -6 route replace default dev "$dev" table "$table" 2>/dev/null ||
						ip -6 route replace blackhole default table "$table" 2>/dev/null
				fi
			fi

			[ "$was" = down ] && [ "${bal:-1}" != 0 ] && mayhem_select "bal-$name" ""
			[ "$was" != held ] && mayhem_log "tunnel $dev of section $name does not work, its traffic waits for it (kill switch)" warn
		else
			state=down

			if [ "$table" != - ]; then
				ip route flush table "$table" 2>/dev/null
				ip -6 route flush table "$table" 2>/dev/null
			fi

			# Again only when xray is another process now: every call is
			# one more xray (`xray api`, ~30 MB for a moment).
			xpid="$(cat "$MAYHEM_RUN_DIR/xray.pid" 2>/dev/null)"

			if [ "${bal:-1}" = 0 ]; then
				:
			elif [ "$was" != down ] || [ "$(cat "$MAYHEM_RUN_DIR/tunnel.$name.sel" 2>/dev/null)" != "$xpid" ]; then
				mayhem_select "bal-$name" direct && echo "$xpid" > "$MAYHEM_RUN_DIR/tunnel.$name.sel"
			fi

			[ "$was" != down ] && mayhem_log "tunnel $dev of section $name does not work, its traffic goes direct" warn
		fi

		echo "$state" > "$MAYHEM_RUN_DIR/tunnel.$name"
	done < "$MAYHEM_RUN_DIR/tunnels"
}

# --- watchdog ------------------------------------------------------------------
# Runs every minute from the scheduler. xray restarts when its memory stays
# above a share of the RAM for 3 checks in a row; dnsmasq is restarted when
# it is gone, and Mayhem's DNS settings are dropped if it will not start with
# them (the router keeps working DNS either way).

mayhem_watchdog_note() {
	echo "$(date +%s) $1" >> "$MAYHEM_RUN_DIR/watchdog.log"
	tail -n 20 "$MAYHEM_RUN_DIR/watchdog.log" > "$MAYHEM_RUN_DIR/watchdog.log.tmp" &&
		mv "$MAYHEM_RUN_DIR/watchdog.log.tmp" "$MAYHEM_RUN_DIR/watchdog.log"
}

# The helper proxy of the main section when downloads go through Xray (the
# "Download through Xray" switch); empty otherwise. Callers fall back to a
# direct download when it does not work, e.g. while xray is stopped.
mayhem_download_proxy() {
	local sec nodes="$MAYHEM_RUN_DIR/nodes.json" health="$MAYHEM_RUN_DIR/health.json"

	[ "$(uci -q get mayhem.geo.via_xray)" = 0 ] && return 0
	[ -z "$(uci -q get mayhem.geo.via_xray)" ] && [ "$(uci -q get mayhem.geo.update_via)" = direct ] && return 0
	[ -f "$nodes" ] || return 0

	sec="$(grep -o '"default_section": *"[A-Za-z0-9_]*"' "$nodes" 2>/dev/null | head -n 1 | sed 's/.*"\([A-Za-z0-9_]*\)"$/\1/')"
	[ -n "$sec" ] || return 0

	# Check that the section does not use a kernel tunnel and is not down
	if command -v jsonfilter >/dev/null 2>&1; then
		[ "$(jsonfilter -i "$nodes" -e "@.sections['$sec'].type" 2>/dev/null)" = "interface" ] && return 0
		[ -f "$health" ] && [ "$(jsonfilter -i "$health" -e "@.sections['$sec'].down" 2>/dev/null)" = "true" ] && return 0
	else
		grep -q "\"$sec\":[^{]*{[^}]*\"type\": *\"interface\"" "$nodes" 2>/dev/null && return 0
		[ -f "$health" ] && grep -q "\"$sec\":[^{]*{[^}]*\"down\": *true" "$health" 2>/dev/null && return 0
	fi

	echo "socks5h://sec-$sec:mayhem@127.0.0.1:$MAYHEM_HELPER_PORT"
}

# Once a day, half an hour into the nightly update hour: Mayhem's own update
# when it is turned on. It runs apart from the scheduler, in a session of its
# own: the installer stops and starts the service.
mayhem_auto_update() {
	local hour day stamp="$MAYHEM_RUN_DIR/auto-update.day" ipid cli="${MAYHEM_CLI:-/usr/bin/mayhem}"

	[ "$(uci -q get mayhem.settings.auto_update)" = 1 ] || return 0
	hour="$(uci -q get mayhem.geo.update_hour)"
	[ "$(date +%H)" -eq "${hour:-4}" ] 2>/dev/null && [ "$(date +%M)" -ge 30 ] || return 0

	# An install that runs; one whose process is gone (a power cut, a kill)
	# left its pid behind and no longer holds the update off.
	if [ -e "$MAYHEM_RUN_DIR/install.pid" ]; then
		ipid="$(cat "$MAYHEM_RUN_DIR/install.pid" 2>/dev/null)"
		case "$ipid" in ''|*[!0-9]*) ipid="" ;; esac
		[ -n "$ipid" ] && kill -0 "$ipid" 2>/dev/null && return 0
		rm -f "$MAYHEM_RUN_DIR/install.pid"
	fi

	day="$(date +%Y%m%d)"
	[ "$(cat "$stamp" 2>/dev/null)" = "$day" ] && return 0

	# The day is stamped by the update itself, after it asked for the latest
	# release (a slow network): one that still runs is not started again.
	ipid="$(cat "$MAYHEM_RUN_DIR/auto-update.pid" 2>/dev/null)"
	case "$ipid" in
		''|*[!0-9]*) ;;
		*) kill -0 "$ipid" 2>/dev/null && return 0 ;;
	esac

	if command -v setsid >/dev/null 2>&1; then
		setsid "$cli" auto-update >"$MAYHEM_RUN_DIR/auto-update.log" 2>&1 </dev/null &
	else
		( "$cli" auto-update >"$MAYHEM_RUN_DIR/auto-update.log" 2>&1 </dev/null & )
	fi
}

# Once a day at the nightly update hour: the DNS of running xray lacks names
# of servers that came with subscriptions since it started (they are not
# worth a restart in the day, see the restart key in build.uc). Then xray is
# restarted with them, while the network sleeps.
mayhem_dns_catchup() {
	local hour day stamp="$MAYHEM_RUN_DIR/dns-catchup.day"

	[ -f "$MAYHEM_RUN_DIR/active" ] || return 0
	hour="$(uci -q get mayhem.geo.update_hour)"
	[ "$(date +%H)" -eq "${hour:-4}" ] 2>/dev/null || return 0

	day="$(date +%Y%m%d)"
	[ "$(cat "$stamp" 2>/dev/null)" = "$day" ] && return 0
	echo "$day" > "$stamp"

	cmp -s "$MAYHEM_RUN_DIR/xray.key" "$MAYHEM_RUN_DIR/running.xray.key" || return 0
	# shellcheck disable=SC2016 # ucode code, not shell
	ucode -e 'const fs = require("fs"); const d = (f) => sprintf("%J", json(fs.readfile(f) ?? "{}").dns);
		exit(d(ARGV[0]) == d(ARGV[1]) ? 0 : 1);' "$MAYHEM_RUN_DIR/xray.json" "$MAYHEM_RUN_DIR/running.xray.json" 2>/dev/null && return 0

	mayhem_log "the DNS of xray gets the names of new servers: restarting xray at the update hour"
	mayhem_restart_why "config:dns"
	: > "$MAYHEM_RUN_DIR/restart.pending"
	/etc/init.d/mayhem reload
}

# The connection log of xray (conn.log): every connection xray takes and every
# DNS answer it gives, folded every minute into the names of the active
# connections (conn.names): the domain an address came for and the server a
# connection took, for the connections opened before their window as well.
# Always a file: as a link to /dev/null while nobody looked, the window showed
# addresses and "Xray" for everything opened before it. It costs xray nothing
# measurable (the same memory, ~3% more CPU at 10 connections and answers a
# second), the file ~100 KB a minute at that rate before the fold.
# An older Mayhem left a link to /dev/null: a file again, and xray opens the
# path anew when its logger restarts (no restart of xray).
mayhem_conn_log() {
	local f="$MAYHEM_RUN_DIR/conn.log"

	[ -f "$f" ] && [ ! -L "$f" ] && return 0
	: > "$f.new" && mv -f "$f.new" "$f"

	[ -n "$(cat "$MAYHEM_RUN_DIR/xray.pid" 2>/dev/null)" ] &&
		"$MAYHEM_XRAY_BIN" api restartlogger --server="127.0.0.1:$MAYHEM_API_PORT" >/dev/null 2>&1
	return 0
}

# A busy network fills the log faster: folded before the minute is up (the
# scheduler looks every 20 s).
mayhem_conn_fold_big() {
	local size

	[ -f "$MAYHEM_RUN_DIR/conn.log" ] || return 0
	size="$(wc -c < "$MAYHEM_RUN_DIR/conn.log" 2>/dev/null)"
	[ "${size:-0}" -gt 262144 ] && mayhem_conn_fold
	return 0
}

# Folds conn.log into conn.names and empties it (the scheduler every minute,
# the dashboard when the log grows). conn.names: "d <address> <name>" - which
# name a DNS answer gave the address; "c <tcp|udp> <ip>:<port> <tag>" - which
# outbound xray took for a connection from there. Kept: every entry of a
# connection the kernel still tracks (its source, or its destination for a
# name), however old - a long one (a push channel, a stream) lost its name and
# server once MAYHEM_CONN_NAMES newer ones came - up to four times
# MAYHEM_CONN_NAMES of each kind, and the last MAYHEM_CONN_NAMES of the
# others. dnsmasq's queries to xray and the router's own checks are left out
# (they are not shown, and on a router they are most of the log). Fake
# addresses of FakeDNS say nothing and are left out. A line xray writes
# between the fold and the cut is lost - rarely, and it only costs a name.
mayhem_conn_fold() {
	local f="$MAYHEM_RUN_DIR/conn.log" m="$MAYHEM_RUN_DIR/conn.names" size ct="${MAYHEM_CONNTRACK:-/proc/net/nf_conntrack}"

	# A link to /dev/null of an older Mayhem: a file from now on.
	if [ -L "$f" ]; then
		mayhem_conn_log
		return 0
	fi
	[ -f "$f" ] || return 0
	[ -r "$ct" ] || ct=""

	# The scheduler and the dashboard fold at once: one after the other, each
	# with a file of its own.
	mayhem_lock conn 30 || return 0
	size="$(wc -c < "$f" 2>/dev/null)"
	if [ "${size:-0}" -le 0 ]; then
		mayhem_unlock conn
		return 0
	fi

	{ [ -f "$m" ] && cat "$m"; head -c "$size" "$f"; } | awk -v max="${MAYHEM_CONN_NAMES:-3000}" -v ct="$ct" '
		# An address as the kernel lists it: IPv6 in full ("fd00::1" ->
		# "fd00:0000:...:0001"), IPv4 as it is.
		function pad(x) {
			while (length(x) < 4)
				x = "0" x
			return x
		}
		function full(a,   i, h, t, nh, nt, o, g) {
			if (index(a, ":") == 0)
				return a
			a = tolower(a)
			i = index(a, "::")
			if (i) { h = substr(a, 1, i - 1); t = substr(a, i + 2) } else { h = a; t = "" }
			nh = (h == "") ? 0 : split(h, H, ":")
			nt = (t == "") ? 0 : split(t, T, ":")
			o = ""
			for (g = 1; g <= nh; g++)
				o = o (o == "" ? "" : ":") pad(H[g])
			if (i)
				for (g = 0; g < 8 - nh - nt; g++)
					o = o (o == "" ? "" : ":") "0000"
			for (g = 1; g <= nt; g++)
				o = o (o == "" ? "" : ":") pad(T[g])
			return o
		}
		# Is the entry of a connection the kernel still tracks?
		function alive(kind, key,   w, src, p) {
			split(key, w, " ")
			if (kind == "d")
				return (full(w[2]) in to)
			src = w[3]
			p = src
			sub(/.*:/, "", p)
			sub(/:[0-9]+$/, "", src)
			return ((w[2] " " full(src) " " p) in from)
		}
		BEGIN {
			# What the kernel tracks now: sources (protocol, address,
			# port) and destinations of the first direction.
			if (ct != "")
				while ((getline l < ct) > 0) {
					nf = split(l, F, " ")
					pr = F[3]
					if (pr != "tcp" && pr != "udp")
						continue
					# a TCP connection being closed is not one to keep
					if (pr == "tcp" && F[6] ~ /^(TIME_WAIT|CLOSE|CLOSE_WAIT|LAST_ACK|FIN_WAIT)$/)
						continue
					s = ""; d = ""; sp = ""
					for (j = 4; j <= nf; j++) {
						if (s == "" && F[j] ~ /^src=/) s = substr(F[j], 5)
						else if (d == "" && F[j] ~ /^dst=/) d = substr(F[j], 5)
						else if (sp == "" && F[j] ~ /^sport=/) sp = substr(F[j], 7)
					}
					if (s != "" && sp != "") from[pr " " s " " sp] = 1
					if (d != "") to[d] = 1
				}
		}
		function put(kind, key, line) {
			if (key in seq)
				delete out[seq[key]]
			seq[key] = ++n
			out[n] = line
			kd[n] = kind
			live[n] = alive(kind, key)
		}
		$1 == "d" && NF == 3 { put("d", "d " $2, $0); next }
		$1 == "c" && NF == 4 { put("c", "c " $2 " " $3, $0); next }
		/ (got answer|cache HIT|cache OPTIMISTE): / {
			i = index($0, ": ")
			rest = substr($0, i + 2)
			name = rest
			sub(/ .*/, "", name)
			sub(/\.$/, "", name)
			lb = index(rest, "[")
			rb = index(rest, "]")
			if (name == "" || !lb || rb <= lb)
				next
			k = split(substr(rest, lb + 1, rb - lb - 1), ips, ", ")
			for (j = 1; j <= k; j++)
				if (ips[j] != "" && ips[j] !~ /^198\.1[89]\./)
					put("d", "d " ips[j], "d " ips[j] " " name)
			next
		}
		/ accepted (tcp|udp):.* \[/ {
			for (j = 1; j <= NF; j++)
				if ($j == "from")
					break
			src = $(j + 1)
			net = $(j + 3)
			sub(/^(tcp|udp):/, "", src)
			gsub(/[][]/, "", src)
			sub(/:.*/, "", net)
			det = substr($0, index($0, " accepted ") + 10)
			det = substr(det, index(det, " [") + 2)
			sub(/\].*/, "", det)
			tag = det
			sub(/.* /, "", tag)
			# dnsmasq asking xray (a session for every query) and the
			# checks of the router itself: not in the window, and they pushed the
			# connections of the devices out
			if (det ~ /^(dns-in|helper-in) /)
				next
			if (src != "" && tag != "" && (net == "tcp" || net == "udp"))
				put("c", "c " net " " src, "c " net " " src " " tag)
		}
		END {
			for (i = n; i >= 1; i--) {
				if (!(i in out))
					continue
				if (live[i] ? ++lcnt[kd[i]] > 4 * max : ++cnt[kd[i]] > max)
					delete out[i]
			}
			for (i = 1; i <= n; i++)
				if (i in out)
					print out[i]
		}' > "$m.new.$$" && mv -f "$m.new.$$" "$m"
	rm -f "$m.new.$$"

	# What xray wrote meanwhile stays.
	tail -c +"$((size + 1))" "$f" > "$f.t.$$" 2>/dev/null && cat "$f.t.$$" > "$f"
	rm -f "$f.t.$$"
	mayhem_unlock conn
	return 0
}

# --- why xray restarted ------------------------------------------------------------
# A restart Mayhem causes leaves its reason for the dashboard: xray-run takes it
# when the new xray is up (xray.started). Reasons: config:<parts>, servers,
# geo, memory, hang, manual.
mayhem_restart_why() {
	mayhem_run_dir
	echo "$(date +%s) $1" > "$MAYHEM_RUN_DIR/restart.why"
}

# On reload, before procd compares its files: a running xray that is about to
# be restarted, and why.
mayhem_restart_reason() {
	local pid why

	pid="$(cat "$MAYHEM_RUN_DIR/xray.pid" 2>/dev/null)"
	[ -n "$pid" ] && { [ ! -f "/proc/$pid/cmdline" ] || grep -q -F "xray" "/proc/$pid/cmdline" 2>/dev/null; } && kill -0 "$pid" 2>/dev/null || return 0

	why="$(ucode "$MAYHEM_LIB_DIR/why.uc" 2>/dev/null)"

	if [ -z "$why" ] && [ -f "$MAYHEM_RUN_DIR/running.geo.stamp" ] &&
	   ! cmp -s "$MAYHEM_RUN_DIR/geo.stamp" "$MAYHEM_RUN_DIR/running.geo.stamp"; then
		why=geo
	fi

	[ -n "$why" ] && mayhem_restart_why "$why"

	return 0
}

# xray is up: when it started and why (a reason noted in the last 5 minutes,
# or how the previous xray ended), in xray.started and in the system log: a
# restart cuts every connection, the log says which change caused it.
mayhem_xray_started() {
	local now why t r

	now="$(date +%s)"
	why=""

	# shellcheck disable=SC2046
	set -- $(cat "$MAYHEM_RUN_DIR/restart.why" 2>/dev/null)
	if [ -n "${1:-}" ] && [ $(( now - $1 )) -lt 300 ]; then
		why="${2:-}"
	else
		# shellcheck disable=SC2046
		set -- $(cat "$MAYHEM_RUN_DIR/xray.exit" 2>/dev/null)
		[ -n "${1:-}" ] && [ $(( now - $1 )) -lt 300 ] && why="exit:${2:-?}"
	fi

	rm -f "$MAYHEM_RUN_DIR/restart.why" "$MAYHEM_RUN_DIR/xray.exit" "$MAYHEM_RUN_DIR/xray.error"
	echo "$now $why" > "$MAYHEM_RUN_DIR/xray.started"
	[ -n "$why" ] && mayhem_log "xray started again: $why"
	return 0
}

# xray quit before it listened: its error message (xray run -test, only now).
# xray's own words on a config it does not take, for the dashboard. Once per
# config: while running.xray.json is the same (its checksum next to
# xray.error), the next failed start does not test it again.
mayhem_xray_error() {
	local sum

	sum="$(md5sum "$MAYHEM_RUN_DIR/running.xray.json" 2>/dev/null | cut -d ' ' -f 1)"
	if [ -n "$sum" ] && [ -f "$MAYHEM_RUN_DIR/xray.error" ] &&
	   [ "$(cat "$MAYHEM_RUN_DIR/xray.error.sum" 2>/dev/null)" = "$sum" ]; then
		return 0
	fi

	"$MAYHEM_XRAY_BIN" run -test -c "$MAYHEM_RUN_DIR/running.xray.json" 2>&1 |
		grep -v -e '^Xray ' -e '^A unified platform' -e 'Reading config' -e 'deprecated' | tail -n 3 | cut -c 1-400 > "$MAYHEM_RUN_DIR/xray.error"
	echo "$sum" > "$MAYHEM_RUN_DIR/xray.error.sum"
}

# A server xray refused at start: $1 its tag, $2 xray's words. Into
# refused.json ({ tag: { name, error, at } }, the name from nodes.json);
# 1 when it is there already.
mayhem_refused_add() {
	# shellcheck disable=SC2016 # ucode code, not shell
	ucode -e '
		const fs = require("fs");
		const dir = ARGV[0], tag = ARGV[1], err = ARGV[2];
		const rd = (f) => { try { return json(fs.readfile(`${dir}/${f}`) ?? ""); } catch (e) { return null; } };
		let all = rd("refused.json");
		if (type(all) != "object") all = {};
		if (all[tag]) exit(1);
		let name = tag;
		for (let sn, sec in rd("nodes.json")?.sections ?? {})
			for (let nd in sec?.nodes ?? [])
				if (nd.tag == tag) name = nd.name ?? tag;
		all[tag] = { name: name, error: substr(err, 0, 400), at: time() };
		fs.writefile(`${dir}/refused.json.tmp`, sprintf("%J\n", all));
		fs.rename(`${dir}/refused.json.tmp`, `${dir}/refused.json`);
	' "$MAYHEM_RUN_DIR" "$1" "$2"
}

# Memory xray's heap freed (closed connections, a burst of blocked ones) goes
# back to the system after a garbage collection, which Go starts when the heap
# grows or every two minutes. Once a minute: with more than 8 MiB freed but
# kept (HeapIdle - HeapReleased), a collection is started at once through
# xray's metrics port (pprof's "gc=1"), and Go hands the pages back.
# $1 (from the scheduler): what /debug/vars said, empty when xray did not
# answer; without it asked here.
mayhem_mem_trim() {
	local vars idle rel

	[ -f "$MAYHEM_RUN_DIR/active" ] || return 0

	if [ "$#" -gt 0 ]; then
		vars="$1"
		[ -n "$vars" ] || return 0
	else
		vars="$(curl -s -m 5 "http://127.0.0.1:$MAYHEM_METRICS_PORT/debug/vars" 2>/dev/null)" || return 0
	fi
	idle="$(printf '%s' "$vars" | grep -o '"HeapIdle": *[0-9]*' | head -n 1 | grep -o '[0-9]*$')"
	rel="$(printf '%s' "$vars" | grep -o '"HeapReleased": *[0-9]*' | head -n 1 | grep -o '[0-9]*$')"

	[ -n "$idle" ] && [ -n "$rel" ] || return 0

	if [ $(( idle - rel )) -gt $(( 8 * 1048576 )) ]; then
		curl -s -o /dev/null -m 20 "http://127.0.0.1:$MAYHEM_METRICS_PORT/debug/pprof/heap?gc=1" 2>/dev/null
		echo "$(date +%s) $(( (idle - rel) / 1024 ))" > "$MAYHEM_RUN_DIR/mem.trim"
	fi
}

# A new xray in place of the running one. xray-run starts it again with the
# interception in place: connections wait a moment instead of going direct
# (and past the kill switch). Without xray-run, xray itself is stopped and
# procd starts it again.
mayhem_xray_swap() {
	local runner target="$1"

	runner="$(cat "$MAYHEM_RUN_DIR/xray-run.pid" 2>/dev/null)"

	if [ -n "$runner" ] && { [ ! -f "/proc/$runner/cmdline" ] || grep -q -F "xray-run" "/proc/$runner/cmdline" 2>/dev/null; } && kill -0 "$runner" 2>/dev/null; then
		kill -HUP "$runner"
	elif [ -n "$target" ] && { [ ! -f "/proc/$target/cmdline" ] || grep -q -F "xray" "/proc/$target/cmdline" 2>/dev/null; }; then
		kill -TERM "$target"
	fi
}

# $1 (from the scheduler, which asks /debug/vars once a minute): 1 when xray
# answered on its metrics port, 0 when it did not; without it the watchdog
# asks itself.
mayhem_watchdog() {
	local pid rss total pct limit n gml answered="${1:-}"

	[ "${MAYHEM_WATCHDOG:-$(uci -q get mayhem.settings.watchdog)}" = 0 ] && return 0

	pid="$(cat "$MAYHEM_RUN_DIR/xray.pid" 2>/dev/null)"

	if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
		if [ -f "/proc/$pid/cmdline" ] && ! grep -q -F "xray" "/proc/$pid/cmdline" 2>/dev/null; then
			return 0
		fi
		# RssAnon: the memory xray took. VmRSS also counts ~20 MB of its own
		# code read from flash, which the kernel drops and reads again.
		rss="$(awk '/^RssAnon:/ { print $2 }' "/proc/$pid/status" 2>/dev/null)"
		[ -n "$rss" ] || rss="$(awk '/^VmRSS:/ { print $2 }' "/proc/$pid/status" 2>/dev/null)"
		total="$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)"
		pct="${MAYHEM_WATCHDOG_MEM:-$(uci -q get mayhem.settings.watchdog_mem)}"
		limit=$(( ${total:-0} * ${pct:-40} / 100 ))
		# xray's own limit (GOMEMLIMIT) is where its garbage collector holds
		# it: a lower watchdog limit would restart xray for using what it was
		# allowed to. A quarter above it at least, unless the limit is given
		# explicitly (MAYHEM_WATCHDOG_MEM).
		gml="$(sed -n 's/^GOMEMLIMIT=\([0-9]*\)MiB$/\1/p' "$MAYHEM_RUN_DIR/env" 2>/dev/null)"
		[ -z "${MAYHEM_WATCHDOG_MEM:-}" ] && [ -n "$gml" ] && [ "$limit" -lt $(( gml * 1024 * 5 / 4 )) ] &&
			limit=$(( gml * 1024 * 5 / 4 ))

		if [ "${rss:-0}" -gt "$limit" ]; then
			n=$(( $(cat "$MAYHEM_RUN_DIR/watchdog.mem" 2>/dev/null || echo 0) + 1 ))

			if [ "$n" -ge 3 ]; then
				mayhem_log "xray has used ${rss} KiB for 3 minutes (limit ${limit} KiB), restarting it" warn
				mayhem_watchdog_note "xray restarted: ${rss} KiB of memory"
				mayhem_restart_why memory
				n=0
				mayhem_xray_swap "$pid"
			fi

			echo "$n" > "$MAYHEM_RUN_DIR/watchdog.mem"
		else
			echo 0 > "$MAYHEM_RUN_DIR/watchdog.mem"
		fi

		# A hung xray (alive, but it does not answer): DNS and the listed
		# sites stop while it is there. Three minutes without an answer on
		# its own metrics port, and it is restarted in place.
		if [ -f "$MAYHEM_RUN_DIR/active" ]; then
			# Counted per xray process ("pid count"): a count left from a
			# process that is gone does not carry over.
			if ! kill -0 "$pid" 2>/dev/null; then
				rm -f "$MAYHEM_RUN_DIR/watchdog.hang"
			elif [ "$answered" = 1 ] || { [ -z "$answered" ] &&
			     curl -s -o /dev/null -m 5 "http://127.0.0.1:$MAYHEM_METRICS_PORT/debug/vars" 2>/dev/null; }; then
				rm -f "$MAYHEM_RUN_DIR/watchdog.hang"
			else
				n=1
				# shellcheck disable=SC2046
				set -- $(cat "$MAYHEM_RUN_DIR/watchdog.hang" 2>/dev/null)
				if [ "${1:-}" = "$pid" ]; then
					n=$(( ${2:-0} + 1 ))
				fi
				echo "$pid $n" > "$MAYHEM_RUN_DIR/watchdog.hang"

				if [ "$n" -ge 3 ]; then
					mayhem_log "xray has not answered for 3 minutes, restarting it" warn
					mayhem_watchdog_note "xray restarted: it did not answer"
					mayhem_restart_why hang
					rm -f "$MAYHEM_RUN_DIR/watchdog.hang"
					mayhem_xray_swap "$pid"
					sleep 5
					# A stopped or wedged process may ignore TERM.
					[ -n "$pid" ] && { [ ! -f "/proc/$pid/cmdline" ] || grep -q -F "xray" "/proc/$pid/cmdline" 2>/dev/null; } && kill -0 "$pid" 2>/dev/null && kill -KILL "$pid"
				fi
			fi
		fi
	fi

	# Only when dnsmasq is the router's DNS (not replaced by something else).
	[ -f "$MAYHEM_RUN_DIR/active" ] || return 0
	"$MAYHEM_DNSMASQ_INIT" enabled >/dev/null 2>&1 || return 0
	pidof dnsmasq >/dev/null 2>&1 && { rm -f "$MAYHEM_RUN_DIR/watchdog.dns"; return 0; }

	n=$(( $(cat "$MAYHEM_RUN_DIR/watchdog.dns" 2>/dev/null || echo 0) + 1 ))
	echo "$n" > "$MAYHEM_RUN_DIR/watchdog.dns"

	if [ "$n" -le 2 ]; then
		mayhem_log "dnsmasq is not running, restarting it" warn
		mayhem_watchdog_note "dnsmasq restarted"
		"$MAYHEM_DNSMASQ_INIT" restart >/dev/null 2>&1
	elif [ "$n" = 3 ]; then
		mayhem_log "dnsmasq does not start with Mayhem's DNS settings, removing them until Mayhem restarts" err
		mayhem_watchdog_note "dnsmasq does not start with Mayhem's settings: they were removed"
		mayhem_dns_down
		"$MAYHEM_DNSMASQ_INIT" restart >/dev/null 2>&1
	fi
}

# --- dnsmasq -----------------------------------------------------------------
# dnsmasq gets one file in its conf-dir under /tmp (nothing on flash, a reboot
# always returns plain DNS): no-resolv, the nftset lines of tunnel sections
# and servers-file=$MAYHEM_DNS_SERVERS (inside dnsmasq's jail). The file is put in place when
# the service starts and dnsmasq restarts only when it changed. Which servers
# dnsmasq asks - xray, or the provider's while xray is down - lives in
# that file, which dnsmasq reads again on SIGHUP: switching takes no
# restart, and DNS never stops while xray starts, restarts or crashes.

mayhem_dnsmasq_dirs() {
	local dirs

	if [ -n "$MAYHEM_DNSMASQ_DIRS" ]; then
		echo "$MAYHEM_DNSMASQ_DIRS"
		return
	fi

	dirs="$(sed -n 's/^conf-dir=\([^,]*\).*/\1/p' /var/etc/dnsmasq.conf.* 2>/dev/null | sort -u)"
	[ -n "$dirs" ] || dirs="/tmp/dnsmasq.d"
	echo "$dirs"
}

# The provider's DNS servers as dnsmasq would use them without Mayhem.
mayhem_isp_dns() {
	local f="${MAYHEM_RESOLV_AUTO:-/tmp/resolv.conf.d/resolv.conf.auto}" ip found=""

	found="$(awk '$1 == "nameserver" && $2 !~ /^(127\.|::1$)/ { print "server=" $2 }' "$f" 2>/dev/null)"

	if [ -n "$found" ]; then
		echo "$found"
		return 0
	fi

	for ip in $(uci -q get mayhem.dns.domestic) 77.88.8.8 77.88.8.1; do
		case "$ip" in
			*[!0-9a-fA-F.:]*) continue ;;
		esac
		echo "server=$ip"
	done
}

# The provider's DNS servers as the generator takes them (model.uc wan_dns,
# build.uc): one address a line, none while the WAN has not got them.
mayhem_isp_dns_list() {
	local f files="${MAYHEM_RESOLV_AUTO:-/tmp/resolv.conf.d/resolv.conf.auto /tmp/resolv.conf.auto}" out

	for f in $files; do
		out="$(awk '$1 == "nameserver" { ip = $2; sub(/[#%].*/, "", ip)
			if (ip ~ /^[0-9a-fA-F.:]+$/ && ip ~ /[.:]/ && ip !~ /^(127\.|::1$)/) print ip }' "$f" 2>/dev/null)"
		if [ -n "$out" ]; then
			echo "$out"
			return 0
		fi
	done
}

# At boot the WAN often comes up after Mayhem's turn: a configuration built
# then has the public DNS servers instead of the provider's, and procd takes
# the triggers of the service (the WAN's "up") only once its start is done.
# Wait for the provider's servers only when they are what the start needs:
# Mayhem turned on and no domestic DNS of the user's own.
mayhem_isp_dns_pending() {
	[ "$(uci -q get mayhem.settings.enabled)" = 1 ] || return 1
	[ -z "$(uci -q get mayhem.dns.domestic)" ] || return 1
	[ -z "$(mayhem_isp_dns_list)" ]
}

# $1: at most so many seconds. 0: they are there.
mayhem_isp_dns_wait() {
	local left="${1:-60}"

	while [ "$left" -gt 0 ]; do
		[ -n "$(mayhem_isp_dns_list)" ] && return 0
		sleep 1
		left=$((left - 1))
	done

	[ -n "$(mayhem_isp_dns_list)" ]
}

# The scheduler, every minute: a configuration built while the WAN had no
# DNS servers (a boot that waited in vain, a reload while the internet was
# down) gets the provider's ones when they are there again - even when the
# WAN's "up" was missed. Once for each build of the configuration, at most
# once in 5 minutes: a build that keeps the public servers does not loop.
mayhem_isp_dns_catchup() {
	local st="$MAYHEM_RUN_DIR/status.json" stamp="$MAYHEM_RUN_DIR/isp-dns.retry" gen now last

	[ -f "$MAYHEM_RUN_DIR/active" ] || return 0
	grep -q '"isp_dns_fallback":[[:space:]]*true' "$st" 2>/dev/null || return 0
	[ -n "$(mayhem_isp_dns_list)" ] || return 0

	gen="$(sed -n 's/.*"generated":[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$st" | head -n 1)"
	now="$(date +%s)"
	set -- $(cat "$stamp" 2>/dev/null)
	last="${2:-0}"
	[ "${1:-}" = "$gen" ] && return 0
	[ $((now - last)) -lt 300 ] 2>/dev/null && return 0

	echo "$gen $now" > "$stamp"
	mayhem_log "the provider's DNS servers are there now: applying them instead of the public ones" notice
	"${MAYHEM_INIT:-/etc/init.d/mayhem}" reload
}

# The reload of an interface that came up (iface_reload of the service):
# only when ifacefp.uc finds that it changed what the configuration was
# built from.
mayhem_iface_reload() {
	ucode "$MAYHEM_LIB_DIR/ifacefp.uc" >/dev/null 2>&1 && return 0
	"${MAYHEM_INIT:-/etc/init.d/mayhem}" reload
}

mayhem_dnsmasq_hup() {
	local pids

	pids="$(pidof dnsmasq 2>/dev/null)"
	# shellcheck disable=SC2086
	[ -n "$pids" ] && kill -HUP $pids 2>/dev/null
	return 0
}

# Where dnsmasq sends queries: "xray" or "isp". HUP only when it changes.
# With xray: dns.xray from the generator - either everything to xray, or only
# the names of the rules, with "@ISP@" standing for the provider's servers
# for everything else.
mayhem_dns_servers() {
	local f="$MAYHEM_DNS_SERVERS" new="$MAYHEM_DNS_SERVERS.new"

	mayhem_run_dir
	mkdir -p "$(dirname "$MAYHEM_DNS_SERVERS")"

	local src="$MAYHEM_RUN_DIR/dns.xray"

	# The remote DNS does not answer and the kill switch is off (health.uc):
	# its names go to the provider.
	[ -f "$MAYHEM_RUN_DIR/dns.degraded" ] && [ -s "$MAYHEM_RUN_DIR/dns.fallback" ] && src="$MAYHEM_RUN_DIR/dns.fallback"

	if [ "$1" = xray ] && [ -s "$src" ]; then
		mayhem_isp_dns > "$new.isp"
		sed -e "/^@ISP@\$/{r $new.isp" -e 'd;}' "$src" > "$new"
		rm -f "$new.isp"
	elif [ "$1" = xray ]; then
		echo "server=127.0.0.1#$MAYHEM_DNS_PORT" > "$new"
	else
		mayhem_isp_dns > "$new"
	fi

	# dnsmasq reads it again on SIGHUP as its own user, not root.
	chmod 644 "$new"

	if cmp -s "$new" "$f"; then
		# One written by an older Mayhem may be root's only.
		chmod 644 "$f"
		rm -f "$new"
		return 0
	fi

	mv -f "$new" "$f"

	# A start tells dnsmasq once, in mayhem_dns_up (mayhem_net_refresh).
	if [ "${MAYHEM_HUP_LATER:-0}" = 1 ]; then
		MAYHEM_DNS_FLUSH=1
	else
		mayhem_dnsmasq_hup
	fi
}

# Puts Mayhem's file into dnsmasq's conf-dir; restarts dnsmasq only when the
# file is new or changed (tunnel domains, first start). $1 "hold": for the
# kill switch while Mayhem does not run.
# dnsmasq's own check of Mayhem's new file; its words go to the log and to
# the errors of status.json for the dashboard.
mayhem_dnsmasq_test() {
	local out

	command -v "${MAYHEM_DNSMASQ_BIN:-dnsmasq}" >/dev/null 2>&1 || return 0
	out="$("${MAYHEM_DNSMASQ_BIN:-dnsmasq}" --test --conf-file="$MAYHEM_RUN_DIR/dnsmasq.conf" 2>&1)" && return 0

	out="$(printf '%s' "$out" | tail -n 1 | cut -c 1-300)"
	mayhem_log "dnsmasq does not take Mayhem's new file, the old one stays: $out" err
	# shellcheck disable=SC2016 # ucode code, not shell
	ucode -e '
		const fs = require("fs");
		let st;
		try { st = json(fs.readfile(ARGV[0]) ?? ""); } catch (e) { st = null; }
		if (type(st) != "object") st = {};
		if (type(st.errors) != "array") st.errors = [];
		push(st.errors, `dnsmasq does not take the new file: ${ARGV[1]}`);
		fs.writefile(`${ARGV[0]}.tmp`, sprintf("%.J\n", st));
		fs.rename(`${ARGV[0]}.tmp`, ARGV[0]);
	' "$MAYHEM_RUN_DIR/status.json" "$out" >/dev/null 2>&1
	return 1
}

mayhem_dns_up() {
	# flush: mayhem_net_refresh emptied a set dnsmasq fills, or gave it other
	# servers - a HUP, unless dnsmasq restarts here anyway (a restart reads
	# both again): with an ad list each one goes over tens of thousands of
	# names.
	local d changed=0 flush="${MAYHEM_DNS_FLUSH:-0}"

	MAYHEM_DNS_FLUSH=0

	# xray-run switches dnsmasq to xray once xray listens. Until then the
	# provider's servers; with the kill switch the names xray resolves get
	# no answer instead (from the provider they would go direct).
	mkdir -p "$(dirname "$MAYHEM_DNS_SERVERS")"

	if [ ! -f "$MAYHEM_DNS_SERVERS" ] || [ ! -f "$MAYHEM_RUN_DIR/active" ]; then
		if { [ "${1:-}" = hold ] || mayhem_killswitch; } && [ -s "$MAYHEM_RUN_DIR/dns.xray" ]; then
			mayhem_dns_servers xray
		else
			mayhem_isp_dns > "$MAYHEM_DNS_SERVERS.tmp" && chmod 644 "$MAYHEM_DNS_SERVERS.tmp" &&
				mv -f "$MAYHEM_DNS_SERVERS.tmp" "$MAYHEM_DNS_SERVERS"
		fi
	fi

	# A file dnsmasq would not load (it would not start: no DNS, no DHCP)
	# stays out of its conf-dir; the one there keeps working.
	for d in $(mayhem_dnsmasq_dirs); do
		cmp -s "$MAYHEM_RUN_DIR/dnsmasq.conf" "$d/$MAYHEM_DNSMASQ_FILE" && continue
		mayhem_dnsmasq_test && break
		[ "$flush" = 1 ] && mayhem_dnsmasq_hup
		return 1
	done

	for d in $(mayhem_dnsmasq_dirs); do
		mkdir -p "$d" || continue
		cmp -s "$MAYHEM_RUN_DIR/dnsmasq.conf" "$d/$MAYHEM_DNSMASQ_FILE" && continue

		# A hard link when the conf-dir is on the same tmpfs: with tunnel
		# sections the file holds every domain of their lists.
		rm -f "$d/$MAYHEM_DNSMASQ_FILE"
		ln "$MAYHEM_RUN_DIR/dnsmasq.conf" "$d/$MAYHEM_DNSMASQ_FILE" 2>/dev/null ||
			cp "$MAYHEM_RUN_DIR/dnsmasq.conf" "$d/$MAYHEM_DNSMASQ_FILE"
		changed=1
	done

	if [ "$changed" = 1 ]; then
		"$MAYHEM_DNSMASQ_INIT" restart >/dev/null 2>&1
	elif [ "$flush" = 1 ]; then
		mayhem_dnsmasq_hup
	fi

	return 0
}

mayhem_dns_down() {
	local d changed=0

	for d in $(mayhem_dnsmasq_dirs) /tmp/dnsmasq.d /tmp/dnsmasq.*.d; do
		[ -d "$d" ] || continue
		if [ -f "$d/$MAYHEM_DNSMASQ_FILE" ]; then
			rm -f "$d/$MAYHEM_DNSMASQ_FILE"
			changed=1
		fi
	done

	rm -f "$MAYHEM_DNS_SERVERS"
	[ "$changed" = 1 ] && "$MAYHEM_DNSMASQ_INIT" restart >/dev/null 2>&1

	return 0
}

# --- locks and background jobs -------------------------------------------------

# One holder of the lock $1 at a time ($MAYHEM_RUN_DIR/$1.lock with its pid).
# A lock left by a process that is gone is taken over; after $2 seconds (300)
# it is taken anyway.
# The descriptor a lock is held on (flock on RUN_DIR/<name>.lock, like
# procd_lock): one per name, so a process may hold several. The kernel lets
# go of it with the process: a lock is never left behind, nor taken from a
# live owner. Background processes started under a lock close these
# descriptors (6-9) so they do not keep it.
mayhem_lock_fd() {
	case "$1" in
		start) echo 7 ;;
		net_warm) echo 8 ;;
		conn) echo 6 ;;
		*) echo 9 ;;
	esac
}

# $1 name, $2 seconds to wait (300). After that: an error in the log and 1,
# the caller gives up what it was about to do.
mayhem_lock() {
	local fd i=0

	fd="$(mayhem_lock_fd "$1")"
	mayhem_run_dir
	# A lock directory of an older Mayhem (updated without a reboot). With
	# the "/": only a directory goes - once another process has put the lock
	# file in its place, rm leaves that file alone (removing it would let both
	# take a lock, each on a file of its own).
	[ -d "$MAYHEM_RUN_DIR/$1.lock" ] && rm -rf "${MAYHEM_RUN_DIR:?}/$1.lock/" 2>/dev/null
	eval "exec $fd>\"\$MAYHEM_RUN_DIR/\$1.lock\"" || return 1

	while ! flock -n "$fd" 2>/dev/null; do
		if [ "$i" -ge "${2:-300}" ]; then
			eval "exec $fd>&-"
			mayhem_log "lock $1 is still taken after ${2:-300} s, giving up" err
			return 1
		fi

		sleep 1
		i=$((i + 1))
	done

	return 0
}

mayhem_unlock() {
	local fd

	fd="$(mayhem_lock_fd "$1")"
	flock -u "$fd" 2>/dev/null
	eval "exec $fd>&-"
	return 0
}

# Subscriptions not downloaded yet or given a new address (subs.new from the
# generator) are downloaded in the background right after a reload, once
# xray works (the download goes through it), and then the service reloads
# with their servers. Meanwhile the dashboard shows the change on its way
# (applying.sub). A failed address is tried again on the scheduler's terms.
mayhem_subs_new() {
	[ -s "$MAYHEM_RUN_DIR/subs.new" ] || return 0

	(
		local def_sec="" conf_nodes="${MAYHEM_CONF_DIR:-$MAYHEM_RUN_DIR}/nodes.json" i=0 f rc
		if [ -f "$conf_nodes" ]; then
			def_sec="$(jsonfilter -i "$conf_nodes" -e '@.default_section' 2>/dev/null)"
			[ -z "$def_sec" ] && def_sec="$(grep -o '"default_section": *"[A-Za-z0-9_]*"' "$conf_nodes" 2>/dev/null | head -n 1 | sed 's/.*"\([A-Za-z0-9_]*\)"$/\1/')"
		fi
		if [ -n "$def_sec" ] && [ -x "$MAYHEM_XRAY_BIN" ]; then
			while [ ! -f "$MAYHEM_RUN_DIR/active" ] && [ "$i" -lt 15 ]; do
				sleep 1
				i=$((i + 1))
			done
		fi

		f="$MAYHEM_RUN_DIR/applying.sub"
		: > "$f"
		ucode "$MAYHEM_SUB" update --new >/dev/null 2>&1
		rc=$?
		rm -f "$f"
		[ "$rc" = 3 ] && /etc/init.d/mayhem reload
	) >/dev/null 2>&1 </dev/null 6>&- 7>&- 8>&- 9>&- &
}

# --- state -------------------------------------------------------------------

# Is something listening on every TCP port given (any address family)? One
# awk for all of them and both files: xray-run asks five times a second
# while xray starts, when the CPU is busy anyway (an awk per port and file
# made six processes a tick). MAYHEM_PROC_NET: the directory of tcp and
# tcp6 (the tests).
mayhem_ports_listening() {
	local net="${MAYHEM_PROC_NET:-/proc/net}" ports="$*" f

	[ -n "$ports" ] || return 1
	set --

	# tcp6 is missing on kernels without IPv6; awk would fail on it.
	for f in "$net/tcp" "$net/tcp6"; do
		[ -r "$f" ] && set -- "$@" "$f"
	done

	[ $# -gt 0 ] || return 1

	awk -v ports="$ports" '
		BEGIN { n = split(ports, p, " "); for (i = 1; i <= n; i++) { h = sprintf("%04X", p[i]); if (!(h in want)) { want[h] = 1; m++ } } }
		$4 == "0A" { k = toupper($2); sub(/.*:/, "", k); if ((k in want) && !(k in got)) { got[k] = 1; c++ } }
		END { exit !(c == m) }' "$@"
}

# Is something listening on TCP port $1 (any address family)?
mayhem_port_listening() {
	mayhem_ports_listening "$1"
}

# Prints the names of running services that also intercept traffic.
mayhem_conflicts() {
	local s found=""

	for s in $MAYHEM_CONFLICTS; do
		[ -x "/etc/init.d/$s" ] || continue
		/etc/init.d/"$s" running >/dev/null 2>&1 && found="$found $s"
	done

	# Any other TPROXY ruleset (unknown clients) is a conflict as well. -t
	# leaves out the elements of the sets: with a big geoip category the full
	# dump took a second on every reload.
	if nft -t list ruleset 2>/dev/null | awk -v t="$MAYHEM_NFT_TABLE" '
		/^table / { cur = $3 }
		/tproxy/ && cur != t { f = 1 }
		END { exit !f }'; then
		found="$found other-tproxy"
	fi

	echo "${found# }"
}

mayhem_xray_version() {
	[ -x "$MAYHEM_XRAY_BIN" ] || return 1
	"$MAYHEM_XRAY_BIN" version 2>/dev/null | awk 'NR == 1 { print $2 }'
}

# Balancer choices saved by the user: "<balancer> <outbound tag>" per line.
mayhem_apply_overrides() {
	local bal tag

	[ -s "$MAYHEM_RUN_DIR/overrides" ] || return 0

	while read -r bal tag; do
		if [ -z "$bal" ] || [ -z "$tag" ]; then
			continue
		fi

		mayhem_select "$bal" "$tag" ||
			mayhem_log "could not select $tag in $bal" warn
	done < "$MAYHEM_RUN_DIR/overrides"
}

# A reload with new servers and nothing else changed: swap them in running
# xray (live.uc). Connections keep going through the servers they use. When
# that fails, the restart key changes and procd restarts xray.
mayhem_live_update() {
	[ -f "$MAYHEM_RUN_DIR/active" ] || return 0

	# A restart asked for (mayhem_dns_catchup): the new key makes procd do it.
	if [ -f "$MAYHEM_RUN_DIR/restart.pending" ]; then
		rm -f "$MAYHEM_RUN_DIR/restart.pending"
		mayhem_mark_restart
		return 0
	fi

	local rc

	ucode "$MAYHEM_LIB_DIR/live.uc"
	rc=$?
	[ "$rc" = 0 ] && return 0

	# Some new servers refused by xray (refused.json): once more, built
	# without them.
	if [ "$rc" = 2 ] && ucode "$MAYHEM_GEN" && ucode "$MAYHEM_LIB_DIR/live.uc"; then
		return 0
	fi

	mayhem_log "could not change the servers in running xray, restarting it" warn
	mayhem_mark_restart
}

# nft.conf and dnsmasq.conf for the other choices of a server list with
# tunnels (one taking the rest of the traffic in the kernel, or a proxy),
# into the generator's cache once xray works: a switch on the dashboard then
# builds neither (gen.uc --warm).
mayhem_net_warm() {
	grep -q '"iface": "' "$MAYHEM_RUN_DIR/nodes.json" 2>/dev/null || return 0

	(
		mayhem_lock net_warm 60 || exit 0
		i=0
		while [ ! -f "$MAYHEM_RUN_DIR/active" ] && [ "$i" -lt 60 ]; do
			sleep 1
			i=$((i + 1))
		done
		if [ -f "$MAYHEM_RUN_DIR/active" ]; then
			ucode "$MAYHEM_GEN" --warm
		fi
		mayhem_unlock net_warm
	) >/dev/null 2>&1 </dev/null 6>&- 7>&- 8>&- 9>&- &
}

# Pin a balancer to a server; an empty tag returns it to automatic choice.
mayhem_select() {
	if [ -n "$2" ]; then
		"$MAYHEM_XRAY_BIN" api bo --server="127.0.0.1:$MAYHEM_API_PORT" -b "$1" "$2" >/dev/null 2>&1
	else
		"$MAYHEM_XRAY_BIN" api bo --server="127.0.0.1:$MAYHEM_API_PORT" -b "$1" -r >/dev/null 2>&1
	fi
}

mayhem_fw_release() {
	# Sets FW_VERSION, FW_TARGET (target/subtarget) and FW_ARCH (package
	# architecture). `ubus call system board` has no arch at all, so the
	# release file comes first and the package manager fills the gaps.
	local f="${MAYHEM_RELEASE_FILE:-/etc/openwrt_release}" board

	# shellcheck source=/dev/null
	FW_VERSION="$(. "$f" 2>/dev/null; echo "$DISTRIB_RELEASE")"
	# shellcheck source=/dev/null
	FW_TARGET="$(. "$f" 2>/dev/null; echo "$DISTRIB_TARGET")"
	# shellcheck source=/dev/null
	FW_ARCH="$(. "$f" 2>/dev/null; echo "$DISTRIB_ARCH")"

	if [ -z "$FW_VERSION" ] || [ -z "$FW_TARGET" ]; then
		board="$(ubus call system board 2>/dev/null)"
		[ -n "$FW_VERSION" ] || FW_VERSION="$(echo "$board" | jsonfilter -e '@.release.version' 2>/dev/null)"
		[ -n "$FW_TARGET" ] || FW_TARGET="$(echo "$board" | jsonfilter -e '@.release.target' 2>/dev/null)"
	fi

	if [ -z "$FW_ARCH" ]; then
		if command -v apk >/dev/null 2>&1; then
			FW_ARCH="$(apk --print-arch 2>/dev/null)"
		elif command -v opkg >/dev/null 2>&1; then
			# the architecture with the highest priority, not "all" or "noarch"
			FW_ARCH="$(opkg print-architecture 2>/dev/null | awk '$3 > max { max = $3; a = $2 } END { print a }')"
		fi
	fi

	[ -n "$FW_VERSION" ] && [ -n "$FW_TARGET" ] && [ -n "$FW_ARCH" ]
}

mayhem_dnsmasq_nftset() {
	# Whether dnsmasq can fill nftables sets. A build without it lists
	# "no-nftset" among its options: the option must be a whole word.
	dnsmasq --version 2>/dev/null | grep -qE '(^|[[:space:]])nftset([[:space:]]|$)'
}
