#!/bin/bash
# Runs build/wlanstart.sh in the real image with a fake docker CLI and a fake
# hostapd (test/stubs), using a dummy interface as the wifi card. Checks that
# the hotspot waits for a late card, leaves a card the host uses alone, hands
# the card back on stop, restarts when hostapd dies or the AP stops being
# enabled, waits longer between restarts when it keeps failing, and gives up
# after a few failed tries until a reboot or a restart of the app.
#
# Usage: test/run-tests.sh   (needs Docker; builds the image first)
set -u
cd "$(dirname "$0")/.." || exit 1
IMAGE=wifi-test-image
docker buildx build --platform linux/amd64 --load -q -t "$IMAGE" build >/dev/null || exit 1

STUBS="$(pwd)/test/stubs"
WORK=$(mktemp -d)
PASS=0; FAIL=0
C=wifi-test

ok()   { echo "  ok   $*"; PASS=$((PASS + 1)); }
bad()  { echo "  FAIL $*"; FAIL=$((FAIL + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# start <pre-shell-commands> [extra docker args...]
start() {
  local pre=$1; shift
  docker rm -f $C >/dev/null 2>&1
  rm -rf "$WORK/sim"; mkdir -p "$WORK/sim"
  docker run -d --name $C --privileged --platform linux/amd64 \
    -v "$STUBS:/stubs:ro" -v "$WORK/sim:/tmp/sim" \
    -e PATH=/stubs:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    -e CHECK_INTERVAL=1 -e START_GRACE=3 -e MAX_FAILED_CHECKS=3 \
    "$@" --entrypoint /bin/sh "$IMAGE" -c "$pre; exec /bin/wlanstart.sh" >/dev/null
}
logs() { docker logs $C 2>&1; }
# wait_for <seconds> <condition>
wait_for() {
  local t=0
  while [ $t -lt $(( $1 * 2 )) ]; do eval "$2" && return 0; sleep 0.5; t=$((t + 1)); done
  return 1
}
events() { cat "$WORK/sim/events" 2>/dev/null; }
# log lines from the moment the failure count was reset
after_reset() { logs | sed -n '/earlier failures forgotten/,$p'; }
state() { docker inspect -f '{{.State.Status}} {{.State.ExitCode}} {{.RestartCount}}' $C 2>/dev/null; }

echo "1. card present: starts the AP"
start "touch /tmp/sim/present"
check "hostapd started" "wait_for 10 'logs | grep -q \"Starting hostapd\"'"
check "card claimed and renamed to wlan0" "docker exec $C ip link show wlan0 >/dev/null 2>&1"
check "dnsmasq running" "wait_for 5 'docker exec $C pgrep dnsmasq >/dev/null'"
check "NAT rule (legacy)" "docker exec $C iptables-legacy -t nat -S POSTROUTING | grep -q '172.33.12.0/24.*MASQUERADE'"
check "hostapd.conf has ssid + ctrl_interface" "docker exec $C grep -q '^ssid=AVADO' /etc/hostapd.conf && docker exec $C grep -q '^ctrl_interface=' /etc/hostapd.conf"
check "default password kept" "docker exec $C grep -q '^wpa_passphrase=avado123' /etc/hostapd.conf"
check "no PTK rekey (drivers like iwlwifi cannot rekey safely)" "! docker exec $C grep -q '^wpa_ptk_rekey' /etc/hostapd.conf"
check "WPA2 CCMP kept" "docker exec $C grep -q '^wpa=2' /etc/hostapd.conf && docker exec $C grep -q '^rsn_pairwise=CCMP' /etc/hostapd.conf"
check "ip_forward on" "[ \"\$(docker exec $C cat /proc/sys/net/ipv4/ip_forward)\" = 1 ]"
sleep 6
check "watchdog quiet on a healthy AP" "! logs | grep -q Warning"

echo "1b. host without the old iptables modules: NAT through nftables"
start "touch /tmp/sim/present /tmp/sim/no_legacy"
check "hostapd started" "wait_for 10 'logs | grep -q \"Starting hostapd\"'"
check "NAT rule (nftables)" "docker exec $C iptables -t nat -S POSTROUTING | grep -q '172.33.12.0/24.*MASQUERADE'"
check "log says why" "logs | grep -q 'iptables-legacy does not work on this kernel'"

echo "1c. NAT rule limited to the chosen interfaces (OUTGOINGS), also through nftables"
start "touch /tmp/sim/present /tmp/sim/no_legacy" -e OUTGOINGS=eth0,eth1
wait_for 10 'logs | grep -q "Starting hostapd"'
check "one rule per interface" "[ \"\$(docker exec $C iptables -t nat -S POSTROUTING | grep -Ec '172.33.12.0/24 -o eth[01] -j MASQUERADE')\" = 2 ]"

echo "1d. no working iptables at all: says so"
start "touch /tmp/sim/present /tmp/sim/no_legacy; printf '#!/bin/sh\nexit 4\n' > /usr/local/bin/iptables; chmod +x /usr/local/bin/iptables"
check "logs the error" "wait_for 10 'logs | grep -q \"Error.*WiFi clients cannot reach\"'"

echo "2. docker stop: fast, exit 0, card handed back"
T0=$(date +%s); docker stop -t 60 $C >/dev/null; T1=$(date +%s)
check "stopped in <= 5 s (took $((T1 - T0)) s)" "[ $((T1 - T0)) -le 5 ]"
check "exit code 0" "[ \"\$(state | cut -d' ' -f2)\" = 0 ]"
check "hostapd got TERM" "events | grep -q hostapd-term"
check "card handed back" "events | grep -q handed-back"

echo "3. card missing at start, appears later"
start "true"
check "waits and says so" "wait_for 5 'logs | grep -q \"No wifi interface on the host yet\"'"
sleep 3; touch "$WORK/sim/present"
check "claims it once it shows up" "wait_for 25 'logs | grep -q \"Starting hostapd\"'"
check "still running" "[ \"\$(state | cut -d' ' -f1)\" = running ]"

echo "4. card in use on the host: waits, then claims when free"
start "touch /tmp/sim/present; echo up > /tmp/sim/opstate"
check "does not take it" "wait_for 5 'logs | grep -q \"is in use on the host\"' && ! events | grep -q claimed"
echo down > "$WORK/sim/opstate"
check "claims it when down" "wait_for 25 'logs | grep -q \"Starting hostapd\"'"

echo "4b. card switched on by the host but disconnected (wifi uplink): never taken"
start "touch /tmp/sim/present /tmp/sim/admin_up"
check "says the host uses it" "wait_for 5 'logs | grep -q \"is in use on the host (switched on)\"'"
sleep 12
check "still not taken after the next check" "! events | grep -q claimed && ! logs | grep -q \"Starting hostapd\""
rm -f "$WORK/sim/admin_up"
check "claims it once the host switches it off" "wait_for 25 'logs | grep -q \"Starting hostapd\"'"

echo "4c. card in the host's network settings: not taken"
start "touch /tmp/sim/present /tmp/sim/host_config"
check "says it is in the network settings" "wait_for 5 'logs | grep -q \"is in use on the host (in the network settings)\"' && ! events | grep -q claimed"

echo "5. hostapd dies: restart via restart policy, card claimed again"
start "touch /tmp/sim/present" --restart always
wait_for 10 'logs | grep -q "Starting hostapd"'
touch "$WORK/sim/hostapd_die"
check "logs the exit" "wait_for 15 'logs | grep -q \"hostapd exited (code 3)\"'"
check "card handed back" "wait_for 5 'events | grep -q handed-back'"
check "container restarted" "wait_for 20 '[ \"\$(state | cut -d\" \" -f3)\" -ge 1 ]'"
check "AP up again after restart" "wait_for 20 '[ \$(events | grep -c claimed) -ge 2 ] && [ \$(logs | grep -c \"Starting hostapd\") -ge 2 ]'"

echo "6. AP disabled (driver reset): restart after 3 failed checks"
start "touch /tmp/sim/present"
wait_for 10 'logs | grep -q "Starting hostapd"'
echo DISABLED > "$WORK/sim/apstate"
check "counts failed checks" "wait_for 15 'logs | grep -q \"Check 3/3\"'"
check "exits 1" "wait_for 15 '[ \"\$(state)\" = \"exited 1 0\" ]'"
check "card handed back" "events | grep -q handed-back"

echo "7. hostapd stops answering: restart"
start "touch /tmp/sim/present"
wait_for 10 'logs | grep -q "Starting hostapd"'
sleep 4; touch "$WORK/sim/cli_hang"
check "restarts on no answer" "wait_for 40 'logs | grep -q \"no answer from hostapd.*Restarting\"'"

echo "7b. interface vanishes (driver/firmware reset): restart at once"
start "touch /tmp/sim/present"
wait_for 10 'logs | grep -q "Starting hostapd"'
sleep 4; docker exec $C ip link del wlan0
check "restarts on missing interface" "wait_for 10 'logs | grep -q \"wifi interface is gone.*Restarting\"'"
check "exits 1" "wait_for 15 '[ \"\$(state)\" = \"exited 1 0\" ]'"

echo "7c. interface left AP mode: restart after 3 failed checks"
start "touch /tmp/sim/present"
wait_for 10 'logs | grep -q "Starting hostapd"'
sleep 4; touch "$WORK/sim/not_ap"
check "restarts" "wait_for 20 'logs | grep -q \"not in access point mode. Restarting\"'"

echo "8. password too short: waits, stops fast"
start "touch /tmp/sim/present" -e WPA_PASSPHRASE=short
check "explains the problem" "wait_for 5 'logs | grep -q \"must be 8 to 63 characters\"'"
check "does not claim the card" "! events | grep -q claimed"
T0=$(date +%s); docker stop -t 60 $C >/dev/null; T1=$(date +%s)
check "stops in <= 3 s, exit 0" "[ $((T1 - T0)) -le 3 ] && [ \"\$(state | cut -d' ' -f2)\" = 0 ]"

echo "9. hand-back fails: still stops cleanly"
start "touch /tmp/sim/present; touch /tmp/sim/handback_fails"
wait_for 10 'logs | grep -q "Starting hostapd"'
docker stop -t 60 $C >/dev/null
check "logs the fallback" "logs | grep -q 'kernel returns it'"
check "exit 0" "[ \"\$(state | cut -d' ' -f2)\" = 0 ]"

echo "10. a client gets a DHCP lease (dnsmasq)"
start "touch /tmp/sim/present /tmp/sim/veth"
wait_for 10 'logs | grep -q "Starting hostapd"'
sleep 2
# shellcheck disable=SC2034  # read inside check's eval
LEASE=$(docker exec $C udhcpc -i cli0 -n -q -t 5 -s /bin/true 2>&1)
check "lease in 172.33.12.100-253" "echo \"\$LEASE\" | grep -Eq 'lease of 172\.33\.12\.(1[0-9][0-9]|2[0-4][0-9]|25[0-3]) obtained'"
check "router + DNS offered" "docker exec $C udhcpc -i cli0 -n -q -t 5 -s /stubs/print-lease 2>/dev/null | grep -q 'router=172.33.12.254 dns=172.33.1.2'"
check "lease recorded" "docker exec $C cat /var/lib/misc/dnsmasq.leases | grep -q 172.33.12."

echo "10b. routes to the AVADO that win over a remote access (ZeroTier) route"
# Remote Access gives every joined computer the route 172.33.0.0/22. Both halves
# of it are offered as narrower routes, plus the default route: a client that
# takes these routes ignores the router option (RFC 3442).
# shellcheck disable=SC2034  # read inside check's eval
ROUTES=$(docker exec $C udhcpc -i cli0 -n -q -t 5 -O staticroutes -s /stubs/print-lease 2>/dev/null)
check "both halves of 172.33.0.0/22 + default, all via the hotspot" "echo \"\$ROUTES\" | grep -q 'routes=172.33.0.0/23 172.33.12.254 172.33.2.0/23 172.33.12.254 0.0.0.0/0 172.33.12.254\$'"
check "router still offered for clients without route support" "echo \"\$ROUTES\" | grep -q 'router=172.33.12.254 '"

echo "10c. guest mode: same routes via the guest address"
start "touch /tmp/sim/present /tmp/sim/veth" -e MODE=guest
wait_for 10 'logs | grep -q "Starting hostapd"'
sleep 2
check "routes via 172.33.100.254" "docker exec $C udhcpc -i cli0 -n -q -t 5 -O staticroutes -s /stubs/print-lease 2>/dev/null | grep -q 'routes=172.33.0.0/23 172.33.100.254 172.33.2.0/23 172.33.100.254 0.0.0.0/0 172.33.100.254\$'"

echo "11. keeps failing: waits longer each time, up to the maximum"
start "touch /tmp/sim/present /tmp/sim/hostapd_always_die" --restart always -e BACKOFF_BASE=2 -e BACKOFF_MAX=4
check "4 failures in a row" "wait_for 90 'logs | grep -q \"Failed 4 times in a row\"'"
check "1st restart is immediate" "! logs | grep -q 'Failed 1 times'"
check "2nd waits 2 s" "logs | grep -q 'Failed 2 times in a row: waiting 2 s'"
check "3rd waits 4 s" "logs | grep -q 'Failed 3 times in a row: waiting 4 s'"
check "4th stays at the 4 s maximum" "logs | grep -q 'Failed 4 times in a row: waiting 4 s'"
check "card handed back every time" "[ \$(events | grep -c handed-back) -ge 4 ]"

echo "12. docker stop during the wait: fast, exit 0"
start "touch /tmp/sim/present /tmp/sim/hostapd_always_die" --restart always -e BACKOFF_BASE=120
check "waiting 120 s" "wait_for 40 'logs | grep -q \"waiting 120 s\"'"
T0=$(date +%s); docker stop -t 60 $C >/dev/null; T1=$(date +%s)
check "stopped in <= 5 s (took $((T1 - T0)) s)" "[ $((T1 - T0)) -le 5 ]"
check "exit code 0" "[ \"\$(state | cut -d' ' -f2)\" = 0 ]"

echo "13. works again for a while: count starts over"
# trigger files made on the host side: a file the container created is not
# reliably removable from the host through the bind mount (Docker Desktop)
start "touch /tmp/sim/present" --restart always -e BACKOFF_BASE=2 -e STABLE_AFTER=4
touch "$WORK/sim/hostapd_die" "$WORK/sim/hostapd_always_die"
wait_for 40 'logs | grep -q "Failed 2 times in a row"'
rm -f "$WORK/sim/hostapd_always_die"
check "forgets the failures after a working AP" "wait_for 40 'logs | grep -q \"earlier failures forgotten\"'"
touch "$WORK/sim/hostapd_die"
check "next failure restarts at once" "wait_for 15 'after_reset | grep -q \"hostapd exited\"' && sleep 1 && ! after_reset | grep -q 'in a row'"

echo "14. count from an earlier boot is ignored"
start "touch /tmp/sim/present /tmp/sim/hostapd_die; mkdir -p /var/lib/avado-wifi; echo 'another-boot 6' > /var/lib/avado-wifi/failures"
check "restarts at once" "wait_for 15 'logs | grep -q \"hostapd exited\"' && sleep 1 && ! logs | grep -q 'in a row'"

echo "15. keeps failing: gives up, hands the card back and leaves it alone"
start "touch /tmp/sim/present /tmp/sim/hostapd_always_die" --restart always -e BACKOFF_BASE=1 -e BACKOFF_MAX=2 -e GIVE_UP_AFTER=3
check "gives up after 3 tries" "wait_for 90 'logs | grep -q \"failed 3 times in a row. Giving up until the AVADO restarts\"'"
check "card handed back" "[ \"\$(events | tail -1)\" = handed-back ]"
CLAIMS=$(events | grep -c claimed)
sleep 8
check "no new try afterwards" "[ \$(events | grep -c claimed) -eq $CLAIMS ] && [ \"\$(state | cut -d' ' -f1)\" = running ]"
check "only 2 restarts by Docker" "[ \"\$(state | cut -d' ' -f3)\" = 2 ]"
T0=$(date +%s); docker stop -t 60 $C >/dev/null; T1=$(date +%s)
check "docker stop after giving up: <= 5 s (took $((T1 - T0)) s), exit 0" "[ $((T1 - T0)) -le 5 ] && [ \"\$(state | cut -d' ' -f2)\" = 0 ]"

echo "16. restarting the app after giving up: one more try, then gives up again at once"
docker start $C >/dev/null
check "says it tries once more" "wait_for 10 'logs | grep -q \"Restarted after giving up: trying once more\"'"
check "claims the card again" "wait_for 20 '[ \$(events | grep -c claimed) -gt $CLAIMS ]'"
check "gives up again without waiting" "wait_for 30 '[ \$(logs | grep -c \"Giving up until the AVADO restarts\") -ge 2 ]' && ! logs | sed -n '/trying once more/,\$p' | grep -q 'waiting'"

docker rm -f $C >/dev/null 2>&1
rm -rf "$WORK"
echo
echo "passed $PASS, failed $FAIL"
[ $FAIL -eq 0 ]
