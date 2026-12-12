# luci-app-nfqws-tuner

[English version](README.en.md)

Приложение для LuCI (OpenWrt), которое **само разворачивает `nfqws` ([zapret](https://github.com/bol-van/zapret)) и недостающие пакеты**, **хранит список стратегий**, **проверяет каждую из них прямо с роутера** на YouTube (сайт, превью, аватары, API, реальный видеопоток и QUIC), **применяет лучшую одной кнопкой** и **умеет автоматически переключать стратегию через лёгкий watchdog с гистерезисом**, если текущая деградировала.

## Возможности

- **Самостоятельное развёртывание `nfqws`**: автоопределение архитектуры OpenWrt (`x86_64`, `arm64`, `arm`, `mipsel`, `mips`, `mips64`, `x86`, `ppc`, `lexra`), доустановка недостающих зависимостей (`apk` на OpenWrt 25.x / `opkg` на 24.x и старше), скачивание `zapret-v*-openwrt-embedded.tar.gz` с GitHub Releases, проверка SHA-256 и установка в `/usr/bin/nfqws` — автоматически при установке или по кнопке **«Установить / обновить nfqws»** в LuCI.
- **Список стратегий в UCI** (`/etc/config/nfqws`): добавить, отредактировать, удалить, перетащить, **импортировать пачкой** (`название|параметры` по строке).
- **Изолированный тест каждой стратегии** (очередь **201**, порты **61000–61999**, `nobody:nogroup`): рабочий трафик не затрагивается, входящие `SYN-ACK` тоже передаются в `nfqws` (работает `--dpi-desync-autottl`).
- **Проверки и пороги качества** (зелёный = ОК, оранжевый = прошло, но медленно/троттлинг, фиолетовый `(IP)` = блокировка по IP:443 до TLS — `nfqws` не обойдёт, нужен прокси-фолбэк, красный = сбой DPI):
  | Метка | Что проверяется |
  |---|---|
  | сайт | `https://www.youtube.com/` (~1 МБ) + стабильность на 2-м IP |
  | превью | `i.ytimg.com` (картинка ~100 КБ) |
  | аватары | `yt3.ggpht.com` на 2 разных IP |
  | API | `youtubei.googleapis.com` на 2 разных IP (InnerTube API) |
  | видео-узел | TLS-рукопожатие с назначенным узлом `*.googlevideo.com` |
  | поток | **реальная загрузка 2 МБ видео** (1 МБ в быстром режиме watchdog) с контролем минимальной скорости |
  | QUIC | *(в режиме `quic_mode=bypass`)* реальный RFC 9000 QUIC v1 Initial → Server Initial/Handshake с проверкой `SCID/DCID` |
- **Переключаемый режим QUIC (UDP 443)** под любого провайдера без настроек на клиентах Wi-Fi:
  - `bypass` — обход QUIC через `nfqws` (`--dpi-desync-fake-quic=quic_initial_www_google_com.bin`);
  - `block` — блокировка QUIC на роутере для всех клиентов: `filter-rr=HTTPS` в `dnsmasq` (вырезает DNS-подсказки `alpn=h3`) + `reject` помеченного UDP 443;
  - `off` — чистый TCP, UDP 443 и DNS не трогаются.
- **Автопереключение (Watchdog с гистерезисом)**: отдельный procd-сервис `nfqws-watchdog` периодически проверяет активную стратегию, предварительно убеждаясь, что WAN жив; после серии провалов/троттлинга (`fail_threshold`) сам находит рабочую стратегию (сначала среди ранее лучших по рейтингу `score`), применяет её и ведёт журнал переключений в LuCI.
- **Либеральный режим conntrack TCP (`nf_conntrack_tcp_be_liberal=1`)**: не даёт `fw4` дропать пакеты `badseq`/`seqovl`/`disorder` как `ct state invalid`.
- Интерфейс на русском и английском.

## Как это устроено

```mermaid
flowchart LR
    C[Клиент в LAN] --> M[mihomo / OpenClash]
    M -- "VPN-узлы" --> V[VPS]
    M -- "outbound NFQWS<br/>direct, routing-mark 0x4d2" --> N["nft: inet zapret<br/>meta mark 0x4d2 → NFQUEUE 200<br/>ct reply 1-3 → NFQUEUE 200"]
    N --> Q[nfqws] --> W[WAN]
```

`nfqws` **не перехватывает весь трафик**. В очередь попадают только пакеты с меткой (по умолчанию `0x4d2` = 1234) и первые 1–3 ответных пакета этих же соединений (`ct mark 0x4d2`, чтобы корректно работал `autottl`). Правила живут в собственной таблице `inet zapret`, поэтому перезапуск OpenClash их не сносит. `queue flags bypass`: если `nfqws` остановлен, пакеты идут дальше, а не теряются.

## Требования

- OpenWrt 23.05+ с LuCI на JS (проверено на **25.12**, x86_64).
- Пакеты (`curl`, `jsonfilter`, `nftables`, `kmod-nft-queue`, `rpcd-mod-ucode`, `ucode-mod-socket`) и сам бинарник `/usr/bin/nfqws` — **установятся автоматически** скриптом `tools/install.sh` или кнопкой в LuCI.

## Установка

### Вариант 1. Без сборки, из исходников

С компьютера:

```sh
scp -r luci-app-nfqws-tuner root@192.168.1.1:/tmp/
ssh root@192.168.1.1 sh /tmp/luci-app-nfqws-tuner/tools/install.sh
```

Скрипт:
- делает бэкап `/etc/init.d/nfqws`, `/etc/init.d/nfqws-watchdog` и `/etc/config/nfqws` в `/root/nfqws-tuner-backup-<дата>/`;
- раскладывает файлы, ставит русский перевод из `dist/`;
- создаёт `/etc/config/nfqws` при первой установке или аккуратно добавляет новые опции (`quic_mode`, `be_liberal`, секция `watchdog`) при обновлении;
- если `/usr/bin/nfqws` нет — автоматически доустанавливает пакеты и скачивает подходящий под архитектуру `nfqws` с `bol-van/zapret`;
- перезагружает `rpcd`, включает и запускает `nfqws` и `nfqws-watchdog`.

Повторный запуск = безопасное обновление. Удаление: `sh tools/uninstall.sh` (`--purge` — удалить и конфиг).

Дальше: **LuCI → Службы → NFQWS** (обновите страницу через Ctrl+F5).

### Вариант 2. Сборка пакета в OpenWrt SDK

```sh
tar xf openwrt-sdk-*.tar.zst && cd openwrt-sdk-*/
./scripts/feeds update -a && ./scripts/feeds install -a
cp -r /path/to/luci-app-nfqws-tuner package/
make defconfig
make package/luci-app-nfqws-tuner/compile V=s
```

Установка на роутер (`postinst` сам развернёт `nfqws`, если его нет):

```sh
# OpenWrt 25.x
apk add --allow-untrusted /tmp/luci-app-nfqws-tuner-*.apk /tmp/luci-i18n-nfqws-tuner-ru-*.apk
# OpenWrt 24.10 и старше
opkg install /tmp/luci-app-nfqws-tuner_*.ipk /tmp/luci-i18n-nfqws-tuner-ru_*.ipk
```

## Интеграция с mihomo / OpenClash (пример)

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
    routing-mark: 1234        # = 0x4d2, совпадает с main.mark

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
  # Зарубежные preconnect-узлы *.c.youtube.com ТСПУ блокирует по IP — обрываем сразу (1 мс)
  - AND,((DOMAIN-SUFFIX,c.youtube.com),(NOT,((GEOIP,RU,no-resolve)))),REJECT
  - AND,((DOMAIN-SUFFIX,googlevideo.com),(NOT,((GEOIP,RU,no-resolve)))),PROXY
  # Если группа ADS стоит на DIRECT, эти домены на YouTube виснут 5–10 с на ТСПУ;
  # через YOUTUBE (NFQWS, РФ IP) отвечают за ~250 мс и не включают рекламу
  - DOMAIN,googleads.g.doubleclick.net,YOUTUBE
  - DOMAIN,static.doubleclick.net,YOUTUBE
  - GEOSITE,youtube,YOUTUBE
```

- Если у вашего провайдера QUIC пробивается (`QUIC` в тесте зелёный): выберите в LuCI режим **«Обход через nfqws»** и отключите глобальный `Disable QUIC` в OpenClash.
- Если провайдер душит/режет QUIC: выберите **«Блокировать на роутере (фильтр HTTPS в dnsmasq + reject)»** — все клиенты в Wi-Fi перестанут тратить время на QUIC-таймауты без настроек на самих устройствах.

## Конфигурация `/etc/config/nfqws`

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

## Командная строка

```sh
ubus call nfqws-tuner status
ubus call nfqws-tuner install_nfqws '{"force":true}'
ubus call nfqws-tuner watchdog_run
ubus call nfqws-tuner apply '{"id":"cfg022a78"}'
ubus call nfqws-tuner stop

/usr/libexec/nfqws-tuner/install-nfqws.sh [--force]
/usr/libexec/nfqws-tuner/test.sh "<параметры nfqws>"
NFQT_MODE=fast /usr/libexec/nfqws-tuner/test.sh "<параметры nfqws>"
/usr/libexec/nfqws-tuner/test.sh ""                # без обхода
/usr/libexec/nfqws-tuner/batch.sh [файл]           # все строки "имя|параметры", JSON Lines
logread -e nfqws-watchdog
```

## Структура репозитория

```
Makefile                         сборка пакета (luci.mk + postinst автодеплоя)
htdocs/luci-static/resources/view/nfqws/main.js   интерфейс LuCI
root/etc/init.d/nfqws            сервис nfqws (procd + nft inet zapret + dnsmasq QUIC block)
root/etc/init.d/nfqws-watchdog   сервис автопереключения стратегий (procd)
root/etc/uci-defaults/80_luci-nfqws-tuner          первичный конфиг и миграция опций
root/usr/libexec/nfqws-tuner/    test.sh, runner.sh, batch.sh, watchdog.sh, install-nfqws.sh, quic_probe.uc
root/usr/share/rpcd/ucode/nfqws-tuner.uc           ubus-бэкенд
root/usr/share/rpcd/acl.d/       права доступа LuCI
root/usr/share/luci/menu.d/      пункт меню
root/usr/share/nfqws-tuner/      strategies.txt, fake/*.bin, probes/quic_*.bin
po/                              переводы (templates/*.pot, ru/*.po)
dist/nfqws-tuner.ru.lmo          собранный перевод для установки без SDK
tools/                           install.sh, uninstall.sh, po2lmo.py, i18n-sync.py
```

## Переводы

После правки строк в `main.js`:

```sh
python3 tools/i18n-sync.py ru                                   # обновить .pot и .po
# перевести новые строки в po/ru/nfqws-tuner.po
python3 tools/po2lmo.py po/ru/nfqws-tuner.po dist/nfqws-tuner.ru.lmo
```

`tools/po2lmo.py` — реализация `po2lmo` из LuCI на Python (формат LMO + SuperFastHash), нужна только для установки без SDK; при сборке в SDK `luci.mk` компилирует `po/` сам.

## Решение проблем

- **После обновления виден старый интерфейс / нет пункта меню** — нажмите Ctrl+F5; на роутере выполните `touch /lib/apk/db/installed 2>/dev/null || touch /usr/lib/opkg/status; rm -rf /tmp/luci-*cache*; /etc/init.d/rpcd reload`.
- **nfqws не установлен или не запущен** — нажмите **«Установить / обновить nfqws»** в LuCI или запустите `/usr/libexec/nfqws-tuner/install-nfqws.sh`; проверьте `logread -e nfqws`.
- **Всё 7/7 (или 6/6), а видео на устройстве тормозит** — проверьте в панели mihomo, куда идут соединения `googlevideo.com`, `c.youtube.com` и `doubleclick.net`, а также соответствует ли настройка `Disable QUIC` в OpenClash выбранному режиму QUIC в LuCI.
- **«поток» красный или оранжевый, остальное зелёное** — троттлинг видео: ищите стратегию с зелёным «потоком» или включите watchdog.
- **«поток» пишет `nourl`** — не удалось получить ссылку на видео (API заблокирован этой стратегией или YouTube поменял ответ для iOS-клиента).

## Лицензия

MIT, см. [LICENSE](LICENSE). Файлы `fake/*.bin` — из [bol-van/zapret](https://github.com/bol-van/zapret) (MIT).
