# allowlist-hotspot

Turns a USB WiFi dongle on your Linux server into a hotspot that only lets the domains through
that you list in a text file. Everything else is blocked.

## Requirements

- Linux with Docker Compose, e.g. Ubuntu 22.04 or newer (amd64 or arm64)
- A WiFi dongle that supports **access point mode** and has a driver in the Linux kernel. Chips that
  usually work well: MediaTek MT7612U (WiFi 5) and MT7921AU (WiFi 6). Many Realtek dongles cause trouble.

To check your dongle, plug it in and look for `* AP` under "Supported interface modes":

```sh
sudo apt install iw
iw list | grep -A 10 "Supported interface modes"
```

In a virtual machine, the dongle has to be passed through to the VM.

## Setup

```sh
mkdir hotspot && cd hotspot
base=https://raw.githubusercontent.com/finn-freitag/allowlist-hotspot/main
curl -fO $base/docker-compose.yml -fO $base/domains.txt -fO $base/hotspot.env
```

1. Set the WiFi name and password in `hotspot.env`.
2. List the allowed domains in `domains.txt`, one per line. Subdomains are included.
3. Start it:

   ```sh
   docker compose up -d
   docker compose logs -f
   ```

After changing one of the files, run `docker compose restart`.
To update the image, run `docker compose pull && docker compose up -d`.

## Finding missing domains

Most websites load content from other domains, which you have to allow as well. YouTube, for example, also
needs `googlevideo.com` and `ytimg.com`. Every blocked domain is logged once:

```sh
docker compose logs | grep blocked
```

## What is blocked

- Domains that are not listed do not resolve, no matter which DNS server a device uses.
- The firewall only forwards traffic to IP addresses that belong to an allowed domain. Using IP addresses
  directly, a VPN or DNS over HTTPS does not get around the filter.
- Devices in the hotspot cannot reach the server itself, your other containers, your LAN or each other.
- IPv6 is turned off in the hotspot.

**Limits:** The filter works with IP addresses. If an allowed website shares its address with others, which is
common with CDNs like Cloudflare, someone who knows how can reach those others, too. Single pages of a website
cannot be allowed or blocked.

## Troubleshooting

| Problem | Solution |
| --- | --- |
| `no WiFi interface found` | Check `iw dev` and `sudo dmesg` on the host. The firmware is in the package `linux-firmware`. |
| `WiFi is blocked` | `sudo rfkill unblock wifi` |
| The WiFi does not come up or keeps disappearing | If NetworkManager runs on the host, tell it to ignore the dongle, see below. |
| The WiFi does not come up on 5 GHz | `sudo apt install wireless-regdb iw && sudo iw reg reload`, check `COUNTRY` and use channel 36, 40, 44 or 48. Not every dongle can open a 5 GHz hotspot. |
| `is already in use, please change GATEWAY` | Choose another network in `hotspot.env`, e.g. `GATEWAY=192.168.77.1`. |
| An Android phone has no internet at all | Turn off "Private DNS" in its network settings. |
| An allowed service in your LAN does not work | Set `ALLOW_PRIVATE_IPS=true`. Services on the server itself stay blocked. |

Making NetworkManager ignore the dongle (replace the interface name):

```sh
printf '[keyfile]\nunmanaged-devices=interface-name:wlx00c0caabcdef\n' | sudo tee /etc/NetworkManager/conf.d/hotspot.conf
sudo systemctl reload NetworkManager
```

## How it works

[`entrypoint.sh`](entrypoint.sh) starts hostapd for the WiFi and dnsmasq for DHCP and DNS. dnsmasq only resolves
allowed domains and adds their addresses to an nftables set, and the firewall forwards only to addresses in that
set. The container uses the host's network, so these rules are created on the host. They are removed when the
container stops.

[`test/e2e.sh`](test/e2e.sh) tests all of this in GitHub Actions with simulated WiFi cards.

## License

[MIT](LICENSE)
