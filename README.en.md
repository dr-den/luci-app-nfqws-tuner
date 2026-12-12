# luci-app-nfqws-tuner

[Русская версия](README.md)

A LuCI (OpenWrt) application that **automatically deploys `nfqws` ([zapret](https://github.com/bol-van/zapret)) and missing runtime packages**, **keeps a list of strategies**, **tests each one in isolation right from the router** against YouTube (site, thumbnails, avatars, API, real video stream, and QUIC), **applies the best one with a single click**, and **automatically switches degraded strategies via a lightweight watchdog with hysteresis**.

## Features

- **Self-deploying `nfqws`**: auto-detects OpenWrt CPU architecture (`x86_64`, `arm64`, `arm`, `mipsel`, `mips`, `mips64`, `x86`, `ppc`, `lexra`), installs missing packages (`apk` on OpenWrt 25.x / `opkg` on 24.x and older), downloads `zapret-v*-openwrt-embedded.tar.gz` from GitHub Releases, verifies SHA-256, and installs `/usr/bin/nfqws` — automatically during setup or via the **Install / Update nfqws** button in LuCI.
- **Strategy list in UCI** (`/etc/config/nfqws`): add, edit, delete, reorder, **bulk import** (`name|parameters` per line).
- **Isolated test** per strategy (queue **201**, source ports **61000–61999**, `nobody:nogroup`): live traffic is never touched; incoming `SYN-ACK` packets are queued too so `--dpi-desync-autottl` works accurately.
- **Quality-aware checks** (green = OK, amber = passed but slow/throttled, purple `(IP)` = IP:443 SYN block before TLS — `nfqws` cannot bypass, use a proxy fallback, red = DPI failure):
  | Label | What is checked |
  |---|---|
  | site | `https://www.youtube.com/` (~1 MB) + 2nd IP stability probe |
  | thumbs | `i.ytimg.com` (image ~100 KB) |
  | avatars | `yt3.ggpht.com` across 2 distinct IPs |
  | API | `youtubei.googleapis.com` across 2 distinct IPs (InnerTube API) |
  | video node | TLS handshake with the ISP-assigned `*.googlevideo.com` node |
  | stream | **real 2 MB video download** (1 MB in fast watchdog mode) with minimum speed check |
  | QUIC | *(when `quic_mode=bypass`)* genuine RFC 9000 QUIC v1 Initial → Server Initial/Handshake probe with `SCID/DCID` verification |
- **Switchable QUIC (UDP 443) mode** per ISP without touching LAN/Wi-Fi clients:
  - `bypass` — QUIC bypass via `nfqws` (`--dpi-desync-fake-quic=quic_initial_www_google_com.bin`);
  - `block` — strips DNS `HTTPS` (`alpn=h3`) records in `dnsmasq` (`filter-rr=HTTPS`) + rejects marked UDP 443;
  - `off` — TCP only, UDP 443 and DNS untouched.
- **Auto-failover Watchdog with hysteresis** (`nfqws-watchdog` procd service): verifies WAN connectivity first, switches strategy only after `fail_threshold` consecutive degraded/failed probes, tries highest-scoring strategies first, respects `cooldown`, and logs switch history in LuCI and `syslog`.
- **Conntrack TCP liberal mode (`nf_conntrack_tcp_be_liberal=1`)**: prevents `fw4` from dropping `badseq`/`seqovl`/`disorder` packets as `ct state invalid`.
- English and Russian UI.

## How it works

```mermaid
flowchart LR
    C[LAN client] --> M[mihomo / OpenClash]
    M -- "VPN nodes" --> V[VPS]
    M -- "outbound NFQWS<br/>direct, routing-mark 0x4d2" --> N["nft: inet zapret<br/>meta mark 0x4d2 → NFQUEUE 200<br/>ct reply 1-3 → NFQUEUE 200"]
    N --> Q[nfqws] --> W[WAN]
```

`nfqws` **does not intercept all traffic**. Only packets carrying a firewall mark (default `0x4d2` = 1234) and the first 1–3 reply packets of those connections (`ct mark 0x4d2`, so `autottl` works) are queued. The rules live in their own table `inet zapret`, so an OpenClash restart cannot remove them. `queue flags bypass` ensures packets pass untouched rather than being dropped if `nfqws` stops.

## Requirements

- OpenWrt 23.05+ with JS-based LuCI (tested on **25.12**, x86_64).
- Packages (`curl`, `jsonfilter`, `nftables`, `kmod-nft-queue`, `rpcd-mod-ucode`, `ucode-mod-socket`) and `/usr/bin/nfqws` — **installed automatically** by `tools/install.sh` or the LuCI install button.

## Installation

### Option 1. No build, straight from the sources

From your computer:

```sh
scp -r luci-app-nfqws-tuner root@192.168.1.1:/tmp/
ssh root@192.168.1.1 sh /tmp/luci-app-nfqws-tuner/tools/install.sh
```

> On Windows, clone with git (`.gitattributes` keeps LF line endings) or use WinSCP; CRLF line endings break shell scripts on OpenWrt.

The script:
- backs up `/etc/init.d/nfqws`, `/etc/init.d/nfqws-watchdog`, and `/etc/config/nfqws` to `/root/nfqws-tuner-backup-<date>/`;
- installs the files plus the prebuilt Russian translation from `dist/`;
- creates `/etc/config/nfqws` on first install or safely adds new options (`quic_mode`, `be_liberal`, `watchdog` section) on upgrade;
- if `/usr/bin/nfqws` is missing, installs dependencies and downloads the matching `nfqws` binary from `bol-van/zapret`;
- refreshes LuCI caches, reloads `rpcd`, enables and starts `nfqws` and `nfqws-watchdog`.

Re-running it upgrades safely. Uninstall: `sh tools/uninstall.sh` (`--purge` also removes the config).

Then open **LuCI → Services → NFQWS** (reload with Ctrl+F5).

### Option 2. Build a package with the OpenWrt SDK

```sh
tar xf openwrt-sdk-*.tar.zst && cd openwrt-sdk-*/
./scripts/feeds update -a && ./scripts/feeds install -a
cp -r /path/to/luci-app-nfqws-tuner package/
make defconfig
make package/luci-app-nfqws-tuner/compile V=s
```

Install on the router (`postinst` deploys `nfqws` automatically if missing):

```sh
# OpenWrt 25.x
apk add --allow-untrusted /tmp/luci-app-nfqws-tuner-*.apk /tmp/luci-i18n-nfqws-tuner-ru-*.apk
# OpenWrt 24.10 and older
opkg install /tmp/luci-app-nfqws-tuner_*.ipk /tmp/luci-i18n-nfqws-tuner-ru_*.ipk
```

## Integration with mihomo / OpenClash (example)

```yaml
dns:
  nameserver-policy:
    "+.youtube.com": [77.88.8.8, 77.88.8.1]
    "+.googlevideo.com": [77.88.8.8, 77.88.8.1]
    "+.ytimg.com": [77.88.8.8, 77.88.8.1]
    "+.ggpht.com": [77.88.8.8, 77.88.8.1]
    "youtubei.googleapis.com": [77.88.8.8, 77.88.8.1]

proxies:
  - name: NFQWS
    type: direct
    routing-mark: 1234        # = 0x4d2, matches main.mark

proxy-groups:
  - name: YOUTUBE-PASS
    type: fallback
    proxies: [DIRECT, NFQWS, PROXY]
    url: https://youtubei.googleapis.com/generate_204
    interval: 60
  - name: YOUTUBE
    type: select
    proxies: [YOUTUBE-PASS, DIRECT, NFQWS, PROXY]

rules:
  - DOMAIN,redirector.googlevideo.com,YOUTUBE
  # Foreign *.c.youtube.com preconnect nodes are IP-blocked by DPI — fail fast (1 ms)
  - AND,((DOMAIN-SUFFIX,c.youtube.com),(NOT,((GEOIP,RU,no-resolve)))),REJECT
  - AND,((DOMAIN-SUFFIX,googlevideo.com),(NOT,((GEOIP,RU,no-resolve)))),PROXY
  # If your ADS group is DIRECT, these YouTube page domains hang 5-10 s on DPI;
  # routing them via YOUTUBE (NFQWS, RU IP) answers in ~250 ms without serving YouTube ads
  - DOMAIN,googleads.g.doubleclick.net,YOUTUBE
  - DOMAIN,static.doubleclick.net,YOUTUBE
  - GEOSITE,youtube,YOUTUBE
```

- If QUIC bypass works on your ISP (`QUIC` badge is green): choose **Bypass via nfqws** in LuCI and disable global `Disable QUIC` in OpenClash.
- If your ISP drops/throttles QUIC: choose **Block on router (dnsmasq HTTPS filter + reject)** — all LAN/Wi-Fi clients skip QUIC timeouts without per-device configuration.

## Configuration `/etc/config/nfqws`

```
config main 'main'
	option enabled '1'
	option active 'cfg022a78'
	option quic_mode 'bypass'
	option udp_args '--filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-fake-quic=/usr/share/nfqws-tuner/fake/quic_initial_www_google_com.bin'
	option be_liberal '1'
	option mark '0x4d2'
	option qnum '200'
	option nfqws_bin '/usr/bin/nfqws'

config watchdog 'watchdog'
	option enabled '1'
	option interval '180'
	option fail_threshold '2'
	option retry_delay '15'
	option min_speed_kbps '1500'
	option max_tls_ms '1200'
	option cooldown '600'
	option check_stream '1'
```

## Command line

```sh
ubus call nfqws-tuner status
ubus call nfqws-tuner install_nfqws '{"force":true}'
ubus call nfqws-tuner watchdog_run
ubus call nfqws-tuner apply '{"id":"cfg022a78"}'
ubus call nfqws-tuner stop

/usr/libexec/nfqws-tuner/install-nfqws.sh [--force]
/usr/libexec/nfqws-tuner/test.sh "<nfqws args>"
NFQT_MODE=fast /usr/libexec/nfqws-tuner/test.sh "<nfqws args>"
/usr/libexec/nfqws-tuner/test.sh ""                # without bypass
/usr/libexec/nfqws-tuner/batch.sh [file]           # every "name|args" line, JSON Lines
logread -e nfqws-watchdog
```

## Repository layout

```
Makefile                         package build (luci.mk + postinst auto-deploy)
htdocs/luci-static/resources/view/nfqws/main.js   LuCI view
root/etc/init.d/nfqws            nfqws service (procd + nft inet zapret + dnsmasq QUIC block)
root/etc/init.d/nfqws-watchdog   auto-failover watchdog service (procd)
root/etc/uci-defaults/80_luci-nfqws-tuner          initial config and option migration
root/usr/libexec/nfqws-tuner/    test.sh, runner.sh, batch.sh, watchdog.sh, install-nfqws.sh, quic_probe.uc
root/usr/share/rpcd/ucode/nfqws-tuner.uc           ubus backend
root/usr/share/rpcd/acl.d/       LuCI ACL
root/usr/share/luci/menu.d/      menu entry
root/usr/share/nfqws-tuner/      strategies.txt, fake/*.bin, probes/quic_*.bin
po/                              translations (templates/*.pot, ru/*.po)
dist/nfqws-tuner.ru.lmo          compiled translation for SDK-less installs
tools/                           install.sh, uninstall.sh, po2lmo.py, i18n-sync.py
```

## Translations

After changing strings in `main.js`:

```sh
python3 tools/i18n-sync.py ru                                   # refresh .pot and .po
# translate the new strings in po/ru/nfqws-tuner.po
python3 tools/po2lmo.py po/ru/nfqws-tuner.po dist/nfqws-tuner.ru.lmo
```

`tools/po2lmo.py` is a Python port of LuCI's `po2lmo` (LMO format + SuperFastHash). It is only needed for SDK-less installs; an SDK build compiles `po/` via `luci.mk`.

## Troubleshooting

- **Old UI shown after upgrade / missing menu entry**: press Ctrl+F5; on the router run `touch /lib/apk/db/installed 2>/dev/null || touch /usr/lib/opkg/status; rm -rf /tmp/luci-*cache*; /etc/init.d/rpcd reload`.
- **nfqws missing or not running**: click **Install / Update nfqws** in LuCI or run `/usr/libexec/nfqws-tuner/install-nfqws.sh`; check `logread -e nfqws`.
- **All checks 7/7 (or 6/6) but video stalls on a device**: check in the mihomo dashboard where `googlevideo.com`, `c.youtube.com`, and `doubleclick.net` connections go, and ensure OpenClash `Disable QUIC` matches the selected QUIC mode in LuCI.
- **"stream" red or amber, the rest green**: video throttling; pick a strategy with a green "stream" or enable the watchdog.
- **"stream" shows `nourl`**: no playback URL could be obtained (the API is blocked under that strategy, or YouTube changed its answer for the iOS client).

## License

MIT, see [LICENSE](LICENSE). `fake/*.bin` payloads are from [bol-van/zapret](https://github.com/bol-van/zapret) (MIT).
