# luci-app-nfqws-tuner

[Русская версия](README.md)

A LuCI (OpenWrt) application to **keep a list of nfqws strategies** ([zapret](https://github.com/bol-van/zapret)), **test each of them right from the router** against YouTube (site, API, thumbnails, a real video stream) and **apply the one you like with a single click**.

Why: DPI boxes change behaviour all the time, and a strategy that worked yesterday may today end in "thumbnails load, videos don't". Instead of trying parameters by hand over ssh you get a list in LuCI, a "Test all" button and a colour-coded result table.

## Features

- Strategy list in UCI (`/etc/config/nfqws`): add, edit, delete, reorder, **bulk import** (`name|parameters` per line).
- **Isolated test** per strategy: a temporary nfqws on its own queue handles only the test curl's traffic. Live traffic is never touched, so you can test at any time.
- Checks:
  | Label | What is checked |
  |---|---|
  | site | the whole `https://www.youtube.com/` page (~1 MB) |
  | thumbs | `i.ytimg.com` (an image, ~100 KB) |
  | API | `youtubei.googleapis.com`, the InnerTube API the apps use for the feed and playback URLs |
  | video node | TLS handshake with the `*.googlevideo.com` node assigned to your ISP |
  | stream | **a real 2 MB video download** from that node; catches DPI that lets the connection through but stalls the data after the first ~16 KB |
- "Test without bypass" shows what exactly your ISP blocks.
- "Apply" makes a strategy live and restarts nfqws.
- Service status: nfqws running, active strategy, command line, packet counter.
- English and Russian UI.

## How it works

```mermaid
flowchart LR
    C[LAN client] --> M[mihomo / OpenClash]
    M -- "VPN nodes" --> V[VPS]
    M -- "outbound NFQWS<br/>direct, routing-mark 0x4d2" --> N["nft: inet zapret<br/>meta mark 0x4d2 → NFQUEUE 200"]
    N --> Q[nfqws] --> W[WAN]
```

nfqws **does not intercept all traffic**. Only packets carrying a firewall mark (default `0x4d2` = 1234) are queued. Whatever decides what to bypass sets that mark, typically a `direct` outbound with `routing-mark` in mihomo/OpenClash or sing-box. The bypass is then just another node: selectable in the dashboard, health-checked, with automatic fallback to the VPN.

The rules live in their own table `inet zapret`, so an OpenClash restart cannot remove them. `queue flags bypass` means packets pass untouched, rather than being dropped, if nfqws dies.

Tests: a temporary nfqws on queue **201**; an nft table `inet nfqws_tuner` matches only curl packets from source ports **61000–61999**, outside the kernel ephemeral range, so live connections never land there. curl runs as `nobody:nogroup`; OpenClash lets gid 65534 bypass it (that is how mihomo's own traffic leaves), so the test goes straight to WAN exactly like the NFQWS node. DNS goes directly to `77.88.8.8`, because mihomo's fake-ip answers are useless outside mihomo.

## Requirements

- OpenWrt 23.05+ with the JS-based LuCI (tested on **25.12**, x86_64).
- `nfqws` from [zapret](https://github.com/bol-van/zapret/releases) at `/usr/bin/nfqws` (change with the `nfqws_bin` option).
- Packages: `curl`, `jsonfilter`, `nftables`, `kmod-nft-queue`, `rpcd-mod-ucode` (most are present on recent OpenWrt).
- Something that marks the traffic to be bypassed (mihomo example below).

## Installation

### Option 1. No build, straight from the sources (good for a start)

From your computer:

```sh
scp -r luci-app-nfqws-tuner root@192.168.1.1:/tmp/
ssh root@192.168.1.1 sh /tmp/luci-app-nfqws-tuner/tools/install.sh
```

> On Windows, clone with git (`.gitattributes` keeps LF line endings) or use WinSCP; CRLF line endings break the shell scripts.

The script:
- backs up `/etc/init.d/nfqws` and `/etc/config/nfqws` to `/root/nfqws-tuner-backup-<date>/`;
- installs the files plus the prebuilt Russian translation from `dist/`;
- on first install creates `/etc/config/nfqws` from `root/usr/share/nfqws-tuner/strategies.txt` and leaves an existing config alone;
- reloads rpcd, enables and restarts the `nfqws` service.

Re-running it upgrades. Uninstall: `sh tools/uninstall.sh` (`--purge` also removes the config).

Then open **LuCI → Services → NFQWS** (reload with Ctrl+F5).

### Option 2. Build a package with the OpenWrt SDK

```sh
# SDK for your release and target: https://downloads.openwrt.org/releases/
tar xf openwrt-sdk-*.tar.zst && cd openwrt-sdk-*/
./scripts/feeds update -a && ./scripts/feeds install -a
cp -r /path/to/luci-app-nfqws-tuner package/
make defconfig
make package/luci-app-nfqws-tuner/compile V=s
```

The packages end up in `bin/packages/*/base/`:
- `luci-app-nfqws-tuner-*.apk` (OpenWrt 25.x, apk) or `.ipk` (24.10 and older, opkg);
- `luci-i18n-nfqws-tuner-ru-*`: the Russian translation, built from `po/ru/` automatically.

The package is architecture-independent (`LUCI_PKGARCH:=all`): one file fits every router on the same OpenWrt branch.

Install on the router:

```sh
# OpenWrt 25.x
apk add --allow-untrusted /tmp/luci-app-nfqws-tuner-*.apk /tmp/luci-i18n-nfqws-tuner-ru-*.apk
# OpenWrt 24.10 and older
opkg install /tmp/luci-app-nfqws-tuner_*.ipk /tmp/luci-i18n-nfqws-tuner-ru_*.ipk
```

## mihomo / OpenClash integration (example)

```yaml
proxies:
  - name: NFQWS
    type: direct
    routing-mark: 1234        # = 0x4d2, must match main.mark

proxy-groups:
  - name: YOUTUBE-PASS
    type: fallback
    proxies: [DIRECT, NFQWS, PROXY]
    # check the API, not the home page: the home page may still open
    # when video is already broken
    url: https://youtubei.googleapis.com/generate_204
    interval: 60
  - name: YOUTUBE
    type: select
    proxies: [YOUTUBE-PASS, DIRECT, NFQWS, PROXY]

rules:
  # video from the ISP's Google cache (Russian IPs) goes through NFQWS;
  # Google-owned nodes are IP-blocked by the DPI (no TCP handshake at all,
  # nfqws cannot help, the player hangs 5-30 s on timeouts), send them via VPN
  - DOMAIN,redirector.googlevideo.com,YOUTUBE
  - AND,((DOMAIN-SUFFIX,googlevideo.com),(NOT,((GEOIP,RU,no-resolve)))),PROXY
  - GEOSITE,youtube,YOUTUBE
```

Enabling "Disable QUIC" in OpenClash (or a rule `AND,((NETWORK,UDP),(DST-PORT,443),(GEOSITE,youtube)),REJECT`) is recommended: clients then go straight to TCP, where the strategy works.

> **Video starts after 5–30 s although all checks are 5/5?** The player gets a primary node (usually the ISP cache) plus fallbacks (`mn=` in the URL): Google-owned nodes (`74.125.x`, `173.194.x`…). If those are IP-blocked, packets are silently dropped and the player waits for timeouts. The `AND,((DOMAIN-SUFFIX,googlevideo.com),(NOT,((GEOIP,RU,no-resolve)))),PROXY` rule above sends such nodes via the VPN and keeps the ISP cache on NFQWS. Replace `RU` with your country.

## Using the UI

1. **Test without bypass**: make sure everything is red without nfqws, otherwise there is nothing to tune.
2. **Test all**: about 15–40 s per strategy; results update live. Hover a label for HTTP code, TLS time, speed and curl exit code.
3. Pick a strategy with **5/5** and a good stream speed, then press **Apply**.
4. Check YouTube on a real device.

Add your own strategies with "Import list" (then "Save & Apply") or "Add" below the table. Fake ClientHello payloads for `--dpi-desync-fake-tls` / `--dpi-desync-split-seqovl-pattern` are in `/usr/share/nfqws-tuner/fake/`.

> "Apply" uses the saved config. If you edited strategies, press "Save & Apply" first.

## Configuration `/etc/config/nfqws`

```
config main 'main'
	option enabled '1'
	option active 'cfg022a78'          # strategy section used for TCP
	option udp_args '--filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6'
	option mark '0x4d2'                 # fwmark of packets sent to nfqws
	option qnum '200'                   # NFQUEUE number (201 is used by tests)
	option nfqws_bin '/usr/bin/nfqws'   # optional

config strategy
	option name 'multisplit seqovl=1, host+1 (default)'
	option args '--filter-tcp=443 --dpi-desync=multisplit --dpi-desync-split-pos=1,host+1,midsld --dpi-desync-split-seqovl=1'
```

Resulting command: `nfqws --qnum=<qnum> --uid=0:0 <active strategy args> [--new <udp_args>]`.

## Command line

```sh
ubus call nfqws-tuner status                       # state and results
ubus call nfqws-tuner test '{"jobs":[{"id":"x","args":"--filter-tcp=443 --dpi-desync=multisplit --dpi-desync-split-pos=1 --dpi-desync-split-seqovl=1"}]}'
ubus call nfqws-tuner stop
ubus call nfqws-tuner apply '{"id":"cfg022a78"}'

/usr/libexec/nfqws-tuner/test.sh "<nfqws args>"    # single test, JSON on stdout
/usr/libexec/nfqws-tuner/test.sh ""                # no bypass
/usr/libexec/nfqws-tuner/batch.sh [file]           # every "name|args" line, JSON Lines
```

## Repository layout

```
Makefile                         package build (luci.mk)
htdocs/luci-static/resources/view/nfqws/main.js   LuCI view
root/etc/init.d/nfqws            nfqws service (procd + nft table inet zapret)
root/etc/uci-defaults/80_luci-nfqws-tuner          initial config
root/usr/libexec/nfqws-tuner/    test.sh (one test), runner.sh (queue), batch.sh (CLI)
root/usr/share/rpcd/ucode/nfqws-tuner.uc           ubus backend
root/usr/share/rpcd/acl.d/       LuCI ACL
root/usr/share/luci/menu.d/      menu entry
root/usr/share/nfqws-tuner/      strategies.txt, fake/*.bin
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

- **No menu entry**: Ctrl+F5; `rm -rf /tmp/luci-*cache*; /etc/init.d/rpcd reload`.
- **nfqws not running**: `logread -e nfqws`; check that the binary exists and is executable.
- **Everything 5/5 but video does not play on a device**: that device's traffic does not reach the NFQWS node. Check in the mihomo dashboard which chain its `googlevideo.com` connections take, and that QUIC is disabled.
- **"stream" red, the rest green**: classic video throttling; look for a strategy with a green "stream".
- **"stream" shows `nourl`**: no playback URL could be obtained (the API is blocked under that strategy, or YouTube changed its answer for the iOS client).

## License

MIT, see [LICENSE](LICENSE). `fake/*.bin` come from [bol-van/zapret](https://github.com/bol-van/zapret) (MIT).
