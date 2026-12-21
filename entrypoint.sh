#!/usr/bin/env bash
# WiFi hotspot that only lets clients reach the domains in /config/domains.txt.
#
# hostapd runs the access point. dnsmasq hands out addresses, resolves only allowed
# domains and adds their IPs to an nftables set. The firewall forwards only to IPs in that set.
set -euo pipefail

CONFIG_DIR=/config
RUN_DIR=/run/hotspot
TABLE=allowlist_hotspot
TAG=allowlist-hotspot   # comment on our iptables rules, used to find them again

log() { echo "[hotspot] $*"; }
die() { echo "[hotspot] ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------- configuration

SSID='' PASSWORD='' INTERFACE=auto COUNTRY=DE CHANNEL=6 GATEWAY=192.168.50.1
DNS_SERVERS='1.1.1.1 9.9.9.9' ALLOW_PRIVATE_IPS=false LOG_BLOCKED=true
# Not in hotspot.env: only needed if something else already uses this port.
DNS_PORT=5354

load_config() {
  local file=$CONFIG_DIR/hotspot.env line key value
  [[ -f $file ]] || die "$file is missing (if it is a directory, create the file on the host first)"
  # Parsed, not sourced, so that passwords may contain any character.
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    [[ $line == *=* ]] || die "hotspot.env: cannot read line: ${line%%=*}"
    key=${line%%=*} value=${line#*=}
    case $key in
      SSID | PASSWORD | INTERFACE | COUNTRY | CHANNEL | GATEWAY | DNS_SERVERS | ALLOW_PRIVATE_IPS | LOG_BLOCKED | DNS_PORT)
        printf -v "$key" '%s' "$value" ;;
      *) die "hotspot.env: unknown setting '$key'" ;;
    esac
  done <"$file"

  local bytes
  bytes=$(printf '%s' "$SSID" | wc -c)
  ((bytes >= 1 && bytes <= 32)) || die "SSID must be 1 to 32 bytes long"
  [[ $PASSWORD != change-me ]] || die "please set your own PASSWORD in hotspot.env"
  LC_ALL=C
  [[ $PASSWORD =~ ^[\ -~]{8,63}$ ]] || die "PASSWORD must be 8 to 63 characters without umlauts or other special letters"
  [[ $COUNTRY =~ ^[A-Z]{2}$ ]] || die "COUNTRY must be a two-letter code like DE"
  [[ $CHANNEL =~ ^[1-9][0-9]{0,2}$ ]] || die "CHANNEL must be a number"
  local octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  local ipv4="$octet\.$octet\.$octet\.$octet"
  [[ $GATEWAY =~ ^${ipv4}$ ]] || die "GATEWAY must be an IPv4 address"
  NET=${GATEWAY%.*}
  local host=${GATEWAY##*.}
  ((host >= 1 && host <= 9)) || die "the last part of GATEWAY must be 1 to 9 (clients get .10 to .200)"
  local server
  [[ -n ${DNS_SERVERS// /} ]] || die "DNS_SERVERS is empty"
  for server in $DNS_SERVERS; do
    [[ $server =~ ^${ipv4}(#[0-9]+)?$ ]] || die "DNS_SERVERS: '$server' is not an IPv4 address"
  done
  [[ $DNS_PORT =~ ^[1-9][0-9]{0,4}$ ]] || die "DNS_PORT must be a number"
  [[ $ALLOW_PRIVATE_IPS =~ ^(true|false)$ ]] || die "ALLOW_PRIVATE_IPS must be true or false"
  [[ $LOG_BLOCKED =~ ^(true|false)$ ]] || die "LOG_BLOCKED must be true or false"
}

load_domains() {
  local file=$CONFIG_DIR/domains.txt line domain
  [[ -f $file ]] || die "$file is missing (if it is a directory, create the file on the host first)"
  DOMAINS=()
  while IFS= read -r line || [[ -n $line ]]; do
    domain=${line%%#*}
    domain=${domain//[[:space:]]/}
    [[ -n $domain ]] || continue
    # Accept pasted URLs and wildcards: https://example.com/path, *.example.com
    domain=${domain#*://} domain=${domain%%/*} domain=${domain%%:*}
    domain=${domain#\*} domain=${domain#.} domain=${domain%.}
    domain=${domain,,}
    if [[ $domain =~ ^([a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?\.)+[a-z][a-z0-9-]*[a-z0-9]$ ]]; then
      DOMAINS+=("$domain")
    else
      log "WARNING: ignoring invalid line in domains.txt: $line (umlaut domains need the xn-- form)"
    fi
  done <"$file"
  ((${#DOMAINS[@]} > 0)) || log "WARNING: domains.txt is empty, everything is blocked"
}

# -------------------------------------------------------------------- interface

find_interface() {
  local path found=()
  if [[ $INTERFACE == auto ]]; then
    for path in /sys/class/net/*/phy80211; do
      [[ -e $path ]] && found+=("$(basename "$(dirname "$path")")")
    done
    ((${#found[@]} > 0)) || die "no WiFi interface found. Is the dongle plugged in and its driver loaded on the host?"
    ((${#found[@]} == 1)) || die "several WiFi interfaces found (${found[*]}), please set INTERFACE in hotspot.env"
    INTERFACE=${found[0]}
  fi
  [[ $INTERFACE =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || die "INTERFACE is not a valid name"
  [[ -e /sys/class/net/$INTERFACE ]] || die "interface $INTERFACE not found. Is the dongle plugged in?"
  [[ -e /sys/class/net/$INTERFACE/phy80211 ]] || die "$INTERFACE is not a WiFi interface"

  [[ -z $(ip -4 route show default dev "$INTERFACE") ]] ||
    die "$INTERFACE is this machine's own internet connection, refusing to turn it into a hotspot"
  local phy
  phy=$(basename "$(readlink -f "/sys/class/net/$INTERFACE/phy80211")")
  iw phy "$phy" info | grep -E '^\s+\* AP$' >/dev/null || die "$INTERFACE does not support access point mode"
  if grep -qs 1 "/sys/class/net/$INTERFACE"/phy80211/rfkill*/{soft,hard}; then
    die "WiFi is blocked, run this on the host: sudo rfkill unblock wifi"
  fi
}

check_host() {
  [[ $(cat /proc/sys/net/ipv4/ip_forward) == 1 ]] ||
    die "IP forwarding is off, run this on the host: echo net.ipv4.ip_forward=1 | sudo tee /etc/sysctl.d/99-hotspot.conf && sudo sysctl --system"
  local other
  other=$(ip -4 route show root "$NET.0/24" | grep -v " dev $INTERFACE " || true)
  other+=$(ip -4 route show match "$NET.0/24" | grep -v -e '^default' -e " dev $INTERFACE " || true)
  [[ -z $other ]] || die "$NET.0/24 is already in use, please change GATEWAY in hotspot.env ($other)"
}

# --------------------------------------------------------------------- firewall

remove_firewall() {
  nft delete table inet "$TABLE" 2>/dev/null || true
  local rule args
  { iptables -S INPUT; iptables -S FORWARD; } 2>/dev/null | grep -- "--comment $TAG" | while read -r rule; do
    read -ra args <<<"${rule/#-A/-D}"
    iptables -w "${args[@]}" || true
  done || true
}

setup_firewall() {
  local private=''
  [[ $ALLOW_PRIVATE_IPS == true ]] ||
    private='ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16 } drop'
  nft -f - <<EOF
table inet $TABLE {
  set allowed {
    type ipv4_addr
  }

  chain prerouting {
    # Before Docker's own rules, so that a published port 53 (Pi-hole etc.) does not matter.
    # Catches clients with a hard-coded DNS server, too.
    type nat hook prerouting priority dstnat - 10; policy accept;
    iifname "$INTERFACE" meta nfproto ipv4 meta l4proto { tcp, udp } th dport 53 redirect to :$DNS_PORT
  }

  chain input {
    type filter hook input priority filter; policy accept;
    iifname != "$INTERFACE" accept
    ct state established,related accept
    udp dport { 67, $DNS_PORT } accept
    tcp dport $DNS_PORT accept
    icmp type echo-request accept
    drop
  }

  chain forward {
    type filter hook forward priority filter; policy accept;
    iifname != "$INTERFACE" oifname != "$INTERFACE" accept
    ct state established,related accept
    iifname "$INTERFACE" oifname "$INTERFACE" drop
    $private
    iifname "$INTERFACE" ip daddr @allowed accept
    drop
  }

  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr $NET.0/24 oifname != "$INTERFACE" masquerade
  }
}
EOF
  # Docker and ufw drop hotspot traffic in their own chains. Exempting it there is safe,
  # because a packet also has to pass the table above.
  iptables -w -I INPUT -i "$INTERFACE" -m comment --comment "$TAG" -j ACCEPT
  iptables -w -I FORWARD -i "$INTERFACE" -m comment --comment "$TAG" -j ACCEPT
  iptables -w -I FORWARD -o "$INTERFACE" -m comment --comment "$TAG" -j ACCEPT
}

# --------------------------------------------------------------------- services

write_hostapd_config() {
  cat <<EOF
interface=$INTERFACE
driver=nl80211
ssid=$SSID
utf8_ssid=1
country_code=$COUNTRY
ieee80211d=1
channel=$CHANNEL
ieee80211n=1
wmm_enabled=1
ap_isolate=1
wpa=2
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
wpa_passphrase=$PASSWORD
EOF
  if ((CHANNEL > 14)); then
    echo "hw_mode=a"
    echo "ieee80211ac=1"
  else
    echo "hw_mode=g"
  fi
}

write_dnsmasq_config() {
  cat <<EOF
interface=$INTERFACE
except-interface=lo
bind-interfaces
port=$DNS_PORT
no-resolv
no-hosts
no-poll
filter-AAAA
filter-rr=HTTPS,SVCB
max-ttl=300
dhcp-authoritative
dhcp-range=$NET.10,$NET.200,255.255.255.0,12h
dhcp-option=option:router,$GATEWAY
dhcp-option=option:dns-server,$GATEWAY
local=/#/
EOF
  [[ $ALLOW_PRIVATE_IPS == true ]] || echo "stop-dns-rebind"
  [[ $LOG_BLOCKED == false ]] || echo "log-queries"
  local domain server
  for domain in "${DOMAINS[@]}"; do
    for server in $DNS_SERVERS; do
      echo "server=/$domain/$server"
    done
    echo "nftset=/$domain/4#inet#$TABLE#allowed"
  done
}

# Reduces dnsmasq's query log to one line per blocked domain, everything else passes through.
filter_dns_log() {
  awk '
    / config .* is NXDOMAIN/ {
      for (i = 1; i < NF; i++) if ($i == "config") domain = $(i + 1)
      if (!(domain in seen)) {
        if (++count > 10000) { split("", seen); count = 1 }
        seen[domain] = 1
        print "[hotspot] blocked: " domain; fflush()
      }
      next
    }
    / (query\[[^ ]*|forwarded|reply|cached(-stale)?|config|nftset add) / { next }
    { print; fflush() }'
}

HOSTAPD_PID='' DNSMASQ_PID='' ACTIVE=false

cleanup() {
  trap - EXIT
  trap '' TERM INT
  local pid
  for pid in $HOSTAPD_PID $DNSMASQ_PID; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  if [[ $ACTIVE == true ]]; then
    ip addr del "$GATEWAY/24" dev "$INTERFACE" 2>/dev/null || true
    remove_firewall
    log "stopped, firewall rules removed"
  fi
}

main() {
  load_config
  load_domains
  find_interface
  check_host

  trap cleanup EXIT
  trap 'exit 0' TERM INT
  ACTIVE=true
  remove_firewall   # leftovers of a killed container
  setup_firewall    # before the WiFi is up, so there is never an unfiltered moment
  # Forget open connections, otherwise those to a removed domain would keep working.
  conntrack -D -s "$NET.0/24" >/dev/null 2>&1 || true

  umask 077
  mkdir -p "$RUN_DIR"
  write_hostapd_config >"$RUN_DIR/hostapd.conf"
  write_dnsmasq_config >"$RUN_DIR/dnsmasq.conf"

  hostapd "$RUN_DIR/hostapd.conf" &
  HOSTAPD_PID=$!
  local i
  for ((i = 0; i < 30; i++)); do
    if ! kill -0 "$HOSTAPD_PID" 2>/dev/null; then
      ((CHANNEL <= 14)) ||
        log "5 GHz needs the country rules, run this on the host: sudo apt install wireless-regdb iw && sudo iw reg reload"
      die "hostapd could not start the WiFi, see the messages above"
    fi
    iw dev "$INTERFACE" info 2>/dev/null | grep 'type AP' >/dev/null &&
      [[ $(cat "/sys/class/net/$INTERFACE/operstate") == up ]] && break
    sleep 1
  done
  ((i < 30)) || die "the WiFi did not come up. If NetworkManager runs on the host, it has to ignore $INTERFACE"

  ip addr flush dev "$INTERFACE" scope global
  ip addr add "$GATEWAY/24" broadcast + dev "$INTERFACE"
  dnsmasq --keep-in-foreground --conf-file="$RUN_DIR/dnsmasq.conf" --log-facility=- 2> >(filter_dns_log) &
  DNSMASQ_PID=$!

  log "hotspot '$SSID' is up on $INTERFACE (channel $CHANNEL), ${#DOMAINS[@]} domains allowed"

  # Exit if a service dies or the dongle is unplugged; Docker then restarts the container.
  while sleep 5 & wait $!; do
    kill -0 "$HOSTAPD_PID" 2>/dev/null || die "hostapd stopped"
    kill -0 "$DNSMASQ_PID" 2>/dev/null || die "dnsmasq stopped"
    [[ -e /sys/class/net/$INTERFACE ]] || die "$INTERFACE is gone, was the dongle unplugged?"
  done
}

main "$@"
