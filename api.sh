#!/bin/sh
# Minimal HTTP API, one request per connection (run by socat, stdin/stdout = the TCP socket).
# GET or POST:
#   /status                  -> {"profile":..,"ssid":..,"security":..,"wifi":"on|off","state":..,"clients":N,"off_at":..,"off_in":..}
#   /profiles                -> [{"name":..,"ssid":..,"security":..,"channel":N,"allow_lan":bool,"active":bool}, ...]
#   /on                      -> enable the active profile, cancels any pending auto-off
#   /on?profile=P            -> broadcast profile P (switching restarts hostapd: clients are disconnected)
#   /on?...&hours=X          -> and switch off automatically after X hours (decimals allowed: 0.5)
#   /off                     -> disable the access point (no beacons), cancels any pending auto-off
# Profile switches are applied by the entrypoint main loop (it owns hostapd); this script requests
# them through $SWITCH_FILE and waits for the result.
WLAN_IFACE="${WLAN_IFACE:-wlan0}"
CLI="hostapd_cli -p /run/hostapd -i $WLAN_IFACE"
RUN=/run/wifi-ap
PROFILES_TSV="$RUN/profiles.tsv"
ACTIVE_FILE="$RUN/active_profile"
SWITCH_FILE="$RUN/switch_request"
OFF_AT_FILE="$RUN/off_at"
CR="$(printf '\r')"

read -r METHOD TARGET _ || exit 0
TARGET="${TARGET%$CR}"
case "$TARGET" in *\?*) QUERY="${TARGET#*\?}" ;; *) QUERY="" ;; esac
TARGET="${TARGET%%\?*}"
# Drain the request headers
while read -r line; do
    line="${line%$CR}"
    [ -z "$line" ] && break
done

reply() {  # status-line body
    printf 'HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' \
        "$1" "${#2}" "$2"
}
error() { reply "$1" "{\"error\":\"$2\"}"; exit 0; }

# Value of a query parameter: param NAME
param() { echo "$QUERY" | tr '&' '\n' | sed -n "s/^$1=//p" | head -n1; }

# JSON string literal (escapes backslash and double quote)
jstr() { printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"; }

# Field of a profile: pfield NAME COLUMN (2 ssid, 3 security, 4 channel, 5 allow_lan)
pfield() { awk -F '\t' -v n="$1" -v c="$2" '$1 == n { print $c }' "$PROFILES_TSV"; }
active() { cat "$ACTIVE_FILE" 2>/dev/null; }
hostapd_state() { $CLI status 2>/dev/null | sed -n 's/^state=//p'; }

status_json() {
    st="$($CLI status 2>/dev/null)"
    state="$(echo "$st" | sed -n 's/^state=//p')"
    clients="$(echo "$st" | sed -n 's/^num_sta\[0\]=//p')"
    [ -n "$state" ] || state=UNKNOWN
    [ -n "$clients" ] || clients=0
    case "$state" in ENABLED) wifi=on ;; *) wifi=off ;; esac
    off_at=null
    off_in=null
    if [ -s "$OFF_AT_FILE" ]; then
        t="$(cat "$OFF_AT_FILE")"
        off_at="\"$(date -d "@$t" '+%Y-%m-%dT%H:%M:%S%z')\""
        off_in=$(( t - $(date +%s) ))
        [ "$off_in" -ge 0 ] || off_in=0
    fi
    p="$(active)"
    printf '{"profile":%s,"ssid":%s,"security":"%s","wifi":"%s","state":"%s","clients":%s,"off_at":%s,"off_in":%s}\n' \
        "$(jstr "$p")" "$(jstr "$(pfield "$p" 2)")" "$(pfield "$p" 3)" "$wifi" "$state" "$clients" "$off_at" "$off_in"
}

profiles_json() {
    a="$(active)"
    sep=""
    printf '['
    while IFS="$(printf '\t')" read -r name ssid sec ch lan; do
        printf '%s{"name":%s,"ssid":%s,"security":"%s","channel":%s,"allow_lan":%s,"active":%s}' \
            "$sep" "$(jstr "$name")" "$(jstr "$ssid")" "$sec" "$ch" "$lan" "$([ "$name" = "$a" ] && echo true || echo false)"
        sep=","
    done < "$PROFILES_TSV"
    printf ']\n'
}

# Auto-off from ?hours= : set_off_at (no hours = cancel)
set_off_at() {
    hours="$(param hours)"
    if [ -z "$hours" ]; then
        rm -f "$OFF_AT_FILE"
        return
    fi
    secs="$(awk -v h="$hours" 'BEGIN { printf "%d", h * 3600 }')"
    echo $(( $(date +%s) + secs )) > "$OFF_AT_FILE"
}

case "$METHOD" in GET|POST) ;; *) error "405 Method Not Allowed" "use GET or POST" ;; esac

case "$TARGET" in
    /status) ;;
    /profiles) reply "200 OK" "$(profiles_json)"; exit 0 ;;
    /on)
        # Validate everything before changing anything
        hours="$(param hours)"
        if [ -n "$hours" ]; then
            echo "$hours" | grep -Eq '^[0-9]+(\.[0-9]+)?$' || error "400 Bad Request" "hours must be a positive number, e.g. 2 or 0.5"
            [ "$(awk -v h="$hours" 'BEGIN { printf "%d", h * 3600 }')" -gt 0 ] || error "400 Bad Request" "hours must be greater than 0"
        fi
        profile="$(param profile)"
        if [ -n "$profile" ]; then
            echo "$profile" | grep -Eq '^[A-Za-z0-9_]+$' && [ -n "$(pfield "$profile" 1)" ] \
                || error "404 Not Found" "unknown profile, see /profiles"
        fi
        if [ -n "$profile" ] && [ "$profile" != "$(active)" ]; then
            # Switch: the main loop restarts hostapd with the new profile (enabled)
            echo "$profile" > "$SWITCH_FILE"
            i=0
            while [ $i -lt 30 ]; do
                sleep 0.5
                i=$((i + 1))
                [ -s "$SWITCH_FILE" ] && continue
                [ "$(active)" = "$profile" ] && [ "$(hostapd_state)" = ENABLED ] && break
            done
            [ "$(active)" = "$profile" ] || error "500 Internal Server Error" "could not switch to profile $profile, see the container log"
            echo "wifi-ap: API on profile=$profile hours=${hours:--}" >&2
        else
            $CLI enable >/dev/null 2>&1
            echo "wifi-ap: API on profile=$(active) hours=${hours:--}" >&2
            sleep 1
        fi
        set_off_at
        ;;
    /off)
        rm -f "$OFF_AT_FILE"
        $CLI disable >/dev/null 2>&1
        echo "wifi-ap: API off" >&2
        ;;
    *) error "404 Not Found" "use /status, /profiles, /on[?profile=P][&hours=X] or /off" ;;
esac
reply "200 OK" "$(status_json)"
