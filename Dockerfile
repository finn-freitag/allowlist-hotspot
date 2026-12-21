FROM alpine:3.23

RUN apk add --no-cache \
    bash \
    conntrack-tools \
    dnsmasq-dnssec-nftset \
    hostapd \
    iproute2 \
    iptables \
    iw \
    nftables

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 755 /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
