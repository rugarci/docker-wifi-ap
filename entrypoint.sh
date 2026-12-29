#!/bin/sh
set -eu

WLAN_IFACE="${WLAN_IFACE:-wlan0}"
UPLINK_IFACE="${UPLINK_IFACE:-eth0}"
COUNTRY="${COUNTRY:-ES}"
CHANNEL="${CHANNEL:-6}"
AP_ADDRESS="${AP_ADDRESS:-10.42.0.1/24}"
DHCP_RANGE="${DHCP_RANGE:-10.42.0.100,10.42.0.200,12h}"
DNS_SERVERS="${DNS_SERVERS:-192.168.8.128}"
ALLOW_LAN="${ALLOW_LAN:-true}"
API_LISTEN="${API_LISTEN-0.0.0.0:8099}"
START_STATE="${START_STATE:-on}"
NFT_TABLE="${NFT_TABLE:-wifi_ap_$WLAN_IFACE}"
RUN=/run/wifi-ap
# Files shared with api.sh
PROFILES_TSV="$RUN/profiles.tsv"     # name, ssid, security, channel, allow_lan (no passwords)
ACTIVE_FILE="$RUN/active_profile"    # profile being broadcast (or configured, if disabled)
SWITCH_FILE="$RUN/switch_request"    # profile requested by the API, applied by the main loop
OFF_AT_FILE="$RUN/off_at"            # auto-off deadline, epoch seconds
export WLAN_IFACE

log() { echo "wifi-ap: $*"; }
die() { log "ERROR: $*"; exit 1; }

# Value of PROFILE_<name>_<key> (name already validated)
pvar() { eval "printf '%s' \"\${PROFILE_${1}_${2}:-}\""; }

mkdir -p "$RUN"
rm -f "$SWITCH_FILE" "$OFF_AT_FILE"

# Profiles: validate all of them now so a bad one fails at start, not when switching
PROFILES="${PROFILES:-}"
PROFILES="$(echo "$PROFILES" | tr ',' ' ')"
: > "$PROFILES_TSV"
if [ -z "$PROFILES" ]; then
    PROFILES=default
    PROFILE_default_SSID="${SSID:-ASUS_iot}"
    PROFILE_default_SECURITY="${SECURITY:-wpa2}"
    PROFILE_default_PASSPHRASE="${WPA_PASSPHRASE:-}"
fi
for p in $PROFILES; do
    echo "$p" | grep -Eq '^[A-Za-z0-9_]+$' || die "invalid profile name: $p"
    s="$(pvar "$p" SSID)"; sec="$(pvar "$p" SECURITY)"; pass="$(pvar "$p" PASSPHRASE)"
    ch="$(pvar "$p" CHANNEL)"; lan="$(pvar "$p" ALLOW_LAN)"
    [ -n "$s" ] && [ ${#s} -le 32 ] || die "profile $p: SSID required (1-32 characters)"
    case "$s" in *"	"*) die "profile $p: SSID cannot contain tabs" ;; esac
    sec="${sec:-wpa2}"; ch="${ch:-$CHANNEL}"; lan="${lan:-$ALLOW_LAN}"
    case "$sec" in
        wpa2) [ ${#pass} -ge 8 ] && [ ${#pass} -le 63 ] || die "profile $p: PASSPHRASE must have 8-63 characters" ;;
        open) ;;
        *) die "profile $p: SECURITY must be wpa2 or open" ;;
    esac
    echo "$ch" | grep -Eq '^[0-9]+$' || die "profile $p: invalid CHANNEL $ch"
    case "$lan" in true|false) ;; *) die "profile $p: ALLOW_LAN must be true or false" ;; esac
    printf '%s\t%s\t%s\t%s\t%s\n' "$p" "$s" "$sec" "$ch" "$lan" >> "$PROFILES_TSV"
done
START_PROFILE="${START_PROFILE:-$(head -n1 "$PROFILES_TSV" | cut -f1)}"
grep -q "^$START_PROFILE	" "$PROFILES_TSV" || die "START_PROFILE $START_PROFILE is not in PROFILES"
case "$START_STATE" in on|off) ;; *) die "START_STATE must be on or off" ;; esac
echo "$NFT_TABLE" | grep -Eq '^[A-Za-z][A-Za-z0-9_]*$' || die "invalid NFT_TABLE: $NFT_TABLE"
[ -d "/sys/class/net/$WLAN_IFACE" ] || die "interface $WLAN_IFACE not found (network_mode: host?)"
AP_IP="${AP_ADDRESS%/*}"

# Field of a profile from the TSV: pfield NAME COLUMN (2 ssid, 3 security, 4 channel, 5 allow_lan)
pfield() { awk -F '\t' -v n="$1" -v c="$2" '$1 == n { print $c }' "$PROFILES_TSV"; }

cleanup() {
    log "stopping"
    [ -n "${DNSMASQ_PID:-}" ] && kill "$DNSMASQ_PID" 2>/dev/null || true
    [ -n "${HOSTAPD_PID:-}" ] && kill "$HOSTAPD_PID" 2>/dev/null || true
    [ -n "${API_PID:-}" ] && kill "$API_PID" 2>/dev/null || true
    nft delete table inet "$NFT_TABLE" 2>/dev/null || true
    ip addr flush dev "$WLAN_IFACE" 2>/dev/null || true
    ip link set "$WLAN_IFACE" down 2>/dev/null || true
}
trap 'cleanup; exit 0' INT TERM

# Radio and interface
rfkill unblock wlan || log "rfkill unblock failed (continuing)"
iw reg set "$COUNTRY" || true
ip link set "$WLAN_IFACE" down || true
ip addr flush dev "$WLAN_IFACE"
ip addr add "$AP_ADDRESS" dev "$WLAN_IFACE"
# Network of AP_ADDRESS (busybox ipcalc prints NETWORK= and PREFIX=)
eval "$(ipcalc -n -p "$AP_ADDRESS")"
AP_SUBNET="$NETWORK/$PREFIX"
LAN_SUBNET="$(ip -4 route show dev "$UPLINK_IFACE" proto kernel | awk '{print $1}' | head -n1)"

# hostapd.conf for a profile: write_hostapd_conf NAME START_DISABLED(0|1)
write_hostapd_conf() {
    umask 077
    cat > "$RUN/hostapd.conf" <<EOF
interface=$WLAN_IFACE
driver=nl80211
ssid=$(pfield "$1" 2)
country_code=$COUNTRY
ieee80211d=1
hw_mode=g
channel=$(pfield "$1" 4)
ieee80211n=1
wmm_enabled=1
auth_algs=1
ignore_broadcast_ssid=0
ctrl_interface=/run/hostapd
start_disabled=$2
EOF
    if [ "$(pfield "$1" 3)" = wpa2 ]; then
        cat >> "$RUN/hostapd.conf" <<EOF
wpa=2
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
wpa_passphrase=$(pvar "$1" PASSPHRASE)
EOF
    fi
    umask 022
}

# nftables: NAT to the uplink; LAN cannot open connections towards the AP clients.
# apply_firewall ALLOW_LAN(true|false)
apply_firewall() {
    lan_rule=""
    if [ "$1" != "true" ] && [ -n "$LAN_SUBNET" ]; then
        lan_rule="iifname \"$WLAN_IFACE\" ip daddr $LAN_SUBNET drop"
    fi
    nft delete table inet "$NFT_TABLE" 2>/dev/null || true
    nft -f - <<EOF
table inet $NFT_TABLE {
    chain forward {
        type filter hook forward priority filter - 5; policy accept;
        iifname "$UPLINK_IFACE" oifname "$WLAN_IFACE" ct state established,related accept
        iifname "$UPLINK_IFACE" oifname "$WLAN_IFACE" drop
        $lan_rule
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr $AP_SUBNET oifname "$UPLINK_IFACE" masquerade
    }
}
EOF
}

# Start hostapd with a profile: start_profile NAME START_DISABLED(0|1)
start_profile() {
    write_hostapd_conf "$1" "$2"
    apply_firewall "$(pfield "$1" 5)"
    hostapd "$RUN/hostapd.conf" &
    HOSTAPD_PID=$!
    sleep 2
    kill -0 "$HOSTAPD_PID" 2>/dev/null || return 1
    echo "$1" > "$ACTIVE_FILE"
    log "profile $1: SSID=$(pfield "$1" 2) security=$(pfield "$1" 3) channel=$(pfield "$1" 4) allow_lan=$(pfield "$1" 5) enabled=$([ "$2" = 0 ] && echo yes || echo no)"
}

stop_hostapd() {
    kill "$HOSTAPD_PID" 2>/dev/null || true
    wait "$HOSTAPD_PID" 2>/dev/null || true
}

# dnsmasq: DHCP only (port=0), DNS is pihole
cat > "$RUN/dnsmasq.conf" <<EOF
port=0
interface=$WLAN_IFACE
bind-dynamic
except-interface=lo
dhcp-range=$DHCP_RANGE
dhcp-option=option:router,$AP_IP
dhcp-option=option:dns-server,$DNS_SERVERS
dhcp-leasefile=$RUN/dnsmasq.leases
dhcp-authoritative
log-dhcp
EOF

echo 1 > /proc/sys/net/ipv4/ip_forward

log "iface=$WLAN_IFACE country=$COUNTRY ap=$AP_ADDRESS subnet=$AP_SUBNET uplink=$UPLINK_IFACE lan=$LAN_SUBNET dns=$DNS_SERVERS nft_table=$NFT_TABLE profiles=$(cut -f1 "$PROFILES_TSV" | tr '\n' ' ')start_profile=$START_PROFILE start_state=$START_STATE"

start_profile "$START_PROFILE" "$([ "$START_STATE" = on ] && echo 0 || echo 1)" \
    || { cleanup; die "hostapd failed to start"; }

dnsmasq --keep-in-foreground --log-facility=- --conf-file="$RUN/dnsmasq.conf" &
DNSMASQ_PID=$!

API_PID=""
if [ -n "$API_LISTEN" ]; then
    API_ADDR="${API_LISTEN%:*}"
    API_PORT="${API_LISTEN##*:}"
    socat "TCP-LISTEN:$API_PORT,bind=$API_ADDR,reuseaddr,fork" EXEC:/usr/local/bin/api.sh &
    API_PID=$!
    log "API on http://$API_LISTEN (/status, /profiles, /on[?profile=P][&hours=X], /off)"
fi

alive() { [ -z "$1" ] || kill -0 "$1" 2>/dev/null; }

# Main loop (1 s): profile switches requested by the API, auto-off, and exit (so the restart
# policy acts) if a process dies. hostapd keeps running while the AP is disabled through the API.
while alive "$HOSTAPD_PID" && alive "$DNSMASQ_PID" && alive "$API_PID"; do
    if [ -s "$SWITCH_FILE" ]; then
        new="$(cat "$SWITCH_FILE")"
        rm -f "$SWITCH_FILE"
        old="$(cat "$ACTIVE_FILE")"
        log "switching profile $old -> $new"
        stop_hostapd
        if ! start_profile "$new" 0; then
            log "ERROR: hostapd failed with profile $new, back to $old"
            start_profile "$old" 0 || { cleanup; die "hostapd failed to start"; }
        fi
    fi
    if [ -s "$OFF_AT_FILE" ] && [ "$(date +%s)" -ge "$(cat "$OFF_AT_FILE")" ]; then
        rm -f "$OFF_AT_FILE"
        hostapd_cli -p /run/hostapd -i "$WLAN_IFACE" disable >/dev/null 2>&1
        log "auto-off: access point disabled"
    fi
    sleep 1
done
log "hostapd, dnsmasq or the API exited"
cleanup
exit 1
