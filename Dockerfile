FROM docker.io/library/alpine:3.22

RUN apk add --no-cache hostapd dnsmasq nftables iw iproute2 util-linux-misc socat tini

COPY entrypoint.sh api.sh /usr/local/bin/
RUN chmod 755 /usr/local/bin/entrypoint.sh /usr/local/bin/api.sh

ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/entrypoint.sh"]
