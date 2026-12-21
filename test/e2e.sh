#!/usr/bin/env bash
# End-to-end test with two simulated WiFi cards (mac80211_hwsim): one runs the hotspot,
# the other one joins it as a client from its own network namespace.
# Changes the firewall and network of the machine, so only run it on a throwaway one (CI).
#
# CHANNEL selects the WiFi channel (default 6). Needs root, internet access and the image ghcr.io/finn-freitag/allowlist-hotspot:latest.
set -euo pipefail

cd "$(dirname "$0")/.."
WORK=$(mktemp -d)
GATEWAY=192.168.50.1
FAILED=0

client() { ip netns exec client "$@"; }
fetch() { client curl -sS -o /dev/null --connect-timeout 5 --max-time 20 "$@"; }

pass() { echo "ok    $1"; }
fail() { echo "FAIL  $1"; FAILED=1; }
works() { local name=$1; shift; if "$@" >"$WORK/out" 2>&1; then pass "$name"; else fail "$name"; cat "$WORK/out"; fi; }
blocked() { local name=$1; shift; if "$@" >"$WORK/out" 2>&1; then fail "$name should be blocked"; cat "$WORK/out"; else pass "$name is blocked"; fi; }

compose() { docker compose -f "$WORK/docker-compose.yml" "$@"; }

finish() {
  local status=$?
  if ((status != 0 || FAILED != 0)); then
    echo "--- container log"; compose logs --no-color || true
    echo "--- firewall"; nft list table inet allowlist_hotspot || true; iptables -S || true
    echo "--- client"; cat "$WORK/wpa.log" || true; client ip addr || true
  fi
  compose down >/dev/null 2>&1 || true
  pkill -F "$WORK/wpa.pid" 2>/dev/null || true
  docker rm -f e2e-web >/dev/null 2>&1 || true
}
trap finish EXIT

connect() {
  local i
  for ((i = 0; i < 60; i++)); do
    client iw dev "$CLIENT_IF" link | grep 'Connected to' >/dev/null && break
    sleep 1
  done
  client ip addr flush dev "$CLIENT_IF"
  client busybox udhcpc -i "$CLIENT_IF" -s "$WORK/udhcpc.sh" -n -q -t 10
}

# ---- setup
modprobe mac80211_hwsim radios=2
iw reg reload   # the country rules may have been installed after boot, 5 GHz needs them
sleep 2
mapfile -t WIFI < <(for d in /sys/class/net/*/phy80211; do basename "$(dirname "$d")"; done)
AP_IF=${WIFI[0]} CLIENT_IF=${WIFI[1]}
echo "hotspot: $AP_IF, client: $CLIENT_IF"
nmcli device set "$AP_IF" managed no 2>/dev/null || true
rfkill unblock wifi 2>/dev/null || true

mkdir -p /etc/netns/client
echo "nameserver $GATEWAY" >/etc/netns/client/resolv.conf
ip netns add client
iw phy "$(basename "$(readlink -f "/sys/class/net/$CLIENT_IF/phy80211")")" set netns name client
client ip link set lo up
client ip link set "$CLIENT_IF" up

cat >"$WORK/udhcpc.sh" <<'EOF'
#!/bin/sh
[ "$1" = bound ] || exit 0
ip addr add "$ip/$mask" dev "$interface"
ip route replace default via "$router"
echo "lease: ip=$ip router=$router dns=$dns"
EOF
chmod +x "$WORK/udhcpc.sh"

# A service on the host and a published container port: neither may be reachable for clients.
docker run -d --name e2e-web -p 8081:80 busybox:1.37 httpd -f -p 80 >/dev/null
WEB_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' e2e-web)

# ufw is common on Ubuntu servers and drops incoming and forwarded traffic by default.
ufw --force enable >/dev/null

PASSWORD='p4ss "w$rd #1'
cp docker-compose.yml domains.txt "$WORK"
sed -e "s/^PASSWORD=.*/PASSWORD=p4ss \"w\$rd #1/" -e 's/^SSID=.*/SSID=Test Café/' \
  -e "s/^CHANNEL=.*/CHANNEL=${CHANNEL:-6}/" hotspot.env >"$WORK/hotspot.env"

cat >"$WORK/wpa.conf" <<EOF
network={
  ssid=$(printf 'Test Café' | od -An -tx1 | tr -d ' \n')
  psk=$(python3 -c 'import hashlib,sys; print(hashlib.pbkdf2_hmac("sha1", sys.argv[1].encode(), sys.argv[2].encode(), 4096, 32).hex())' "$PASSWORD" 'Test Café')
}
EOF

IPTABLES_BEFORE=$(iptables -S)

# ---- tests
compose up -d --pull never
client wpa_supplicant -B -i "$CLIENT_IF" -c "$WORK/wpa.conf" -P "$WORK/wpa.pid" -f "$WORK/wpa.log"
connect
client iw dev "$CLIENT_IF" link

works   "allowed domain"                          fetch https://wikipedia.org
works   "subdomain of an allowed domain"          fetch https://de.wikipedia.org
works   "Android connectivity check"              fetch http://connectivitycheck.gstatic.com/generate_204
blocked "other domain"                            fetch https://github.com
blocked "other domain, using its IP"              fetch --resolve "github.com:443:$(dig +short github.com A | tail -1)" https://github.com
blocked "direct IP"                               fetch -k https://1.1.1.1
blocked "DNS over HTTPS"                          fetch -k https://8.8.8.8/resolve?name=github.com
blocked "other domain through another DNS server" sh -c 'ip netns exec client dig +short +time=3 +tries=1 @8.8.8.8 github.com | grep .'
works   "allowed domain through another DNS server (redirected)" sh -c 'ip netns exec client dig +short +time=3 +tries=1 @8.8.8.8 wikipedia.org | grep .'
works   "e2e-web is up (seen from the host)"      curl -s -o /dev/null --max-time 5 http://127.0.0.1:8081
blocked "published container port on the host"    fetch "http://$GATEWAY:8081"
blocked "container by its IP"                     fetch "http://$WEB_IP"
blocked "SSH on the host"                         client timeout 5 bash -c "</dev/tcp/$GATEWAY/22"
works   "blocked domain is logged"                sh -c "docker logs allowlist-hotspot 2>&1 | grep 'blocked: github.com'"
works   "host itself is not filtered"             curl -sS -o /dev/null --max-time 20 https://github.com

echo "https://github.com/some/path  # pasted URL" >>"$WORK/domains.txt"
sed -i '/^wikipedia.org/d' "$WORK/domains.txt"
compose restart
connect
works   "added domain after restart"              fetch https://github.com
blocked "removed domain after restart"            fetch https://wikipedia.org

docker kill allowlist-hotspot >/dev/null
docker start allowlist-hotspot >/dev/null
connect
works   "works again after a crash"               fetch https://github.com
works   "no duplicate firewall rules"             test "$(iptables -S | grep -c allowlist-hotspot)" = 3

compose down
works   "nftables table is removed"               sh -c '! nft list table inet allowlist_hotspot'
works   "iptables rules are restored"             test "$(iptables -S)" = "$IPTABLES_BEFORE"

((FAILED == 0)) && echo "all tests passed"
exit "$FAILED"
