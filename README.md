# docker-wifi-ap

[![Latest Github release](https://img.shields.io/github/release/rugarci/docker-wifi-ap.svg)](https://github.com/rugarci/docker-wifi-ap/releases/latest)
[![Image size](https://img.shields.io/docker/image-size/rugarci/wifi-ap/latest)](https://hub.docker.com/r/rugarci/wifi-ap)
[![Docker Pulls](https://img.shields.io/docker/pulls/rugarci/wifi-ap.svg)](https://hub.docker.com/r/rugarci/wifi-ap)

Wi-Fi access point (`hostapd`, WPA2-PSK or open) with DHCP (`dnsmasq`) and NAT (`nftables`) to the uplink.

Built on Alpine (`alpine:3.22`).
Runs **rootful** with `network_mode: host` (it configures `wlan0` and the host firewall).
Several containers can run at the same time, one per Wi-Fi interface (each with its own subnet, API port, and `nftables` table).

Tested on Raspberry Pi.

## Profiles

Named SSID/password sets; one is broadcast at a time and the API switches between them.

- `PROFILES` — comma-separated names (`[A-Za-z0-9_]`), e.g. `iot,guests`
- `PROFILE_<name>_SSID` — required
- `PROFILE_<name>_SECURITY` — `wpa2` (default) or `open`
- `PROFILE_<name>_PASSPHRASE` — required with `wpa2`, 8–63 characters
- `PROFILE_<name>_CHANNEL` — default `CHANNEL`
- `PROFILE_<name>_ALLOW_LAN` — default `ALLOW_LAN`
- `START_PROFILE` — default: first of `PROFILES`

Without `PROFILES`, a single `default` profile is built from `SSID`, `SECURITY`, and `WPA_PASSPHRASE`.

## Environment variables

- `SSID` — default `ASUS_iot` (profile `default`)
- `SECURITY` — default `wpa2`; `open` = no password (profile `default`)
- `WPA_PASSPHRASE` — required with `SECURITY=wpa2`, 8–63 characters (profile `default`)
- `WLAN_IFACE` — default `wlan0`
- `UPLINK_IFACE` — default `eth0` (NAT output interface)
- `COUNTRY` — default `ES` (regulatory domain)
- `CHANNEL` — default `6` (2.4 GHz, what most IoT devices support)
- `AP_ADDRESS` — default `10.42.0.1/24` (address of `WLAN_IFACE`, gateway for clients)
- `DHCP_RANGE` — default `10.42.0.100,10.42.0.200,12h`
- `DNS_SERVERS` — default `192.168.8.128` (Pi-hole), comma-separated
- `ALLOW_LAN` — default `true`; `false` = clients reach the internet only, not the uplink's LAN
- `API_LISTEN` — default `0.0.0.0:8099`; HTTP API (`api.sh`). Empty = no API
- `START_STATE` — default `on`; `off` = starts with the AP disabled (enable via API)
- `NFT_TABLE` — default `wifi_ap_<WLAN_IFACE>` (`nftables` table `inet`, created at start, deleted at stop)

## Build & Usage

```bash
docker build -t rugarci/wifi-ap .
```

```bash
docker run -d \
  --name wifi-ap \
  --network host \
  --privileged \
  -e SSID=my_ap \
  -e WPA_PASSPHRASE=changeme123 \
  rugarci/wifi-ap
```

## API

When `API_LISTEN` is set (default `0.0.0.0:8099`), a minimal HTTP API accepts `GET` or `POST` requests:

```bash
# Current status
curl http://<host>:8099/status

# List configured profiles
curl http://<host>:8099/profiles

# Enable the active profile (cancels any pending auto-off)
curl http://<host>:8099/on

# Switch to a specific profile (restarts hostapd)
curl "http://<host>:8099/on?profile=guests"

# Enable a profile and automatically turn it off after X hours (decimals allowed)
curl "http://<host>:8099/on?profile=guests&hours=0.5"

# Disable the access point (cancels any pending auto-off)
curl http://<host>:8099/off
```
