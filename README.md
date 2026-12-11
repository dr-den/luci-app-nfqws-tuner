# luci-app-nfqws-tuner

[English version](README.en.md)

Приложение для LuCI (OpenWrt), чтобы **хранить список стратегий nfqws** ([zapret](https://github.com/bol-van/zapret)), **проверять каждую из них прямо с роутера** на YouTube (сайт, API, превью, реальный видеопоток) и **применять понравившуюся одной кнопкой**.

Зачем: ТСПУ регулярно меняет поведение, и стратегия, которая работала вчера, сегодня может давать «превью грузятся, видео — нет». Вместо ручного перебора параметров через ssh — список в LuCI, кнопка «Тестировать все» и цветная таблица результатов.

## Возможности

- Список стратегий в UCI (`/etc/config/nfqws`): добавить, отредактировать, удалить, перетащить, **импортировать пачкой** (`название|параметры` по строке).
- **Изолированный тест** каждой стратегии: временный nfqws на отдельной очереди обрабатывает только трафик тестового curl — рабочий трафик не затрагивается, тестировать можно в любой момент.
- Проверки:
  | Метка | Что проверяется |
  |---|---|
  | сайт | `https://www.youtube.com/` целиком (~1 МБ) |
  | превью | `i.ytimg.com` (картинка ~100 КБ) |
  | API | `youtubei.googleapis.com` — InnerTube API, через него приложение получает ленту и ссылки на видео |
  | видео-узел | TLS-рукопожатие с узлом `*.googlevideo.com`, назначенным вашему провайдеру |
  | поток | **реальная загрузка 2 МБ видео** с этого узла — ловит DPI, который пропускает соединение, но душит данные после первых ~16 КБ |
- «Тест без обхода» — показывает, что именно блокируется у провайдера.
- «Применить» — стратегия становится рабочей, nfqws перезапускается.
- Статус сервиса: запущен ли nfqws, активная стратегия, командная строка, счётчик пакетов.
- Интерфейс на русском и английском.

## Как это устроено

```mermaid
flowchart LR
    C[Клиент в LAN] --> M[mihomo / OpenClash]
    M -- "VPN-узлы" --> V[VPS]
    M -- "outbound NFQWS<br/>direct, routing-mark 0x4d2" --> N["nft: inet zapret<br/>meta mark 0x4d2 → NFQUEUE 200"]
    N --> Q[nfqws] --> W[WAN]
```

nfqws **не перехватывает весь трафик**. В очередь попадают только пакеты с меткой (по умолчанию `0x4d2` = 1234). Метку ставит тот, кто решает, что пускать в обход, — обычно `direct`-outbound с `routing-mark` в mihomo/OpenClash или sing-box. Так обход — это обычный узел, который можно выбрать в панели и который проверяется health-check’ом, с автоматическим откатом на VPN.

Правила живут в собственной таблице `inet zapret`, поэтому перезапуск OpenClash их не сносит. `queue flags bypass`: если nfqws упал, пакеты идут дальше без обработки, а не теряются.

Тест: временный nfqws на очереди **201**, nft-таблица `inet nfqws_tuner` ловит только пакеты curl с исходных портов **61000–61999** (вне эфемерного диапазона ядра, рабочие соединения туда не попадают). curl запускается от `nobody:nogroup` — OpenClash пропускает gid 65534 мимо себя (так ходит сам mihomo), поэтому тест идёт прямо в WAN, как и узел NFQWS. DNS — напрямую через `77.88.8.8` (fake-ip mihomo не годится).

## Требования

- OpenWrt 23.05+ с LuCI на JS (проверено на **25.12**, x86_64).
- `nfqws` из [zapret](https://github.com/bol-van/zapret/releases) в `/usr/bin/nfqws` (путь меняется опцией `nfqws_bin`).
- Пакеты: `curl`, `jsonfilter`, `nftables`, `kmod-nft-queue`, `rpcd-mod-ucode` (на свежих OpenWrt почти всё уже стоит).
- Что-то, что ставит метку на трафик для обхода (пример для mihomo — ниже).

## Установка

### Вариант 1. Без сборки, из исходников (рекомендуется для начала)

С компьютера:

```sh
scp -r luci-app-nfqws-tuner root@192.168.1.1:/tmp/
ssh root@192.168.1.1 sh /tmp/luci-app-nfqws-tuner/tools/install.sh
```

> На Windows без `scp -r` с Linux-окончаниями строк: клонируйте репозиторий через git (файл `.gitattributes` сохраняет LF), либо используйте WinSCP.

Скрипт:
- делает бэкап `/etc/init.d/nfqws` и `/etc/config/nfqws` в `/root/nfqws-tuner-backup-<дата>/`;
- раскладывает файлы, ставит русский перевод из `dist/`;
- при первой установке создаёт `/etc/config/nfqws` со списком из `root/usr/share/nfqws-tuner/strategies.txt` (существующий конфиг не трогает);
- перезагружает rpcd, включает и перезапускает сервис `nfqws`.

Повторный запуск = обновление. Удаление: `sh tools/uninstall.sh` (`--purge` — удалить и конфиг).

Дальше: **LuCI → Службы → NFQWS** (обновите страницу через Ctrl+F5).

### Вариант 2. Сборка пакета в OpenWrt SDK

```sh
# SDK под вашу версию и архитектуру: https://downloads.openwrt.org/releases/
tar xf openwrt-sdk-*.tar.zst && cd openwrt-sdk-*/
./scripts/feeds update -a && ./scripts/feeds install -a
cp -r /path/to/luci-app-nfqws-tuner package/
make defconfig
make package/luci-app-nfqws-tuner/compile V=s
```

Готовые пакеты появятся в `bin/packages/*/base/`:
- `luci-app-nfqws-tuner-*.apk` (OpenWrt 25.x, apk) или `.ipk` (24.10 и старше, opkg);
- `luci-i18n-nfqws-tuner-ru-*` — русский перевод (собирается из `po/ru/` автоматически).

Пакет не привязан к архитектуре (`LUCI_PKGARCH:=all`), один файл подходит для любого роутера той же ветки OpenWrt.

Установка на роутер:

```sh
# OpenWrt 25.x
apk add --allow-untrusted /tmp/luci-app-nfqws-tuner-*.apk /tmp/luci-i18n-nfqws-tuner-ru-*.apk
# OpenWrt 24.10 и старше
opkg install /tmp/luci-app-nfqws-tuner_*.ipk /tmp/luci-i18n-nfqws-tuner-ru_*.ipk
```

## Интеграция с mihomo / OpenClash (пример)

```yaml
proxies:
  - name: NFQWS
    type: direct
    routing-mark: 1234        # = 0x4d2, совпадает с main.mark

proxy-groups:
  - name: YOUTUBE-PASS
    type: fallback
    proxies: [DIRECT, NFQWS, PROXY]
    # проверяем API, а не главную страницу: главная может открываться,
    # когда видео уже не работает
    url: https://youtubei.googleapis.com/generate_204
    interval: 60
  - name: YOUTUBE
    type: select
    proxies: [YOUTUBE-PASS, DIRECT, NFQWS, PROXY]

rules:
  # видео с кэша Google у провайдера (российские IP) — через NFQWS;
  # собственные узлы Google ТСПУ блокирует по IP (TCP не устанавливается,
  # nfqws не поможет, плеер висит 5–30 с на таймаутах) — их через VPN
  - DOMAIN,redirector.googlevideo.com,YOUTUBE
  - AND,((DOMAIN-SUFFIX,googlevideo.com),(NOT,((GEOIP,RU,no-resolve)))),PROXY
  - GEOSITE,youtube,YOUTUBE
```

Рекомендуется включить в OpenClash «Disable QUIC» (или правило `AND,((NETWORK,UDP),(DST-PORT,443),(GEOSITE,youtube)),REJECT`): тогда клиенты сразу идут по TCP, где работает стратегия.

> **Видео стартует через 5–30 секунд, хотя все проверки 5/5?** Плеер получает основной узел (обычно кэш у провайдера) и запасные (`mn=` в ссылке) — собственные узлы Google (`74.125.x`, `173.194.x`…). Если они заблокированы по IP, пакеты молча теряются, и плеер ждёт таймаут. Правило `AND,((DOMAIN-SUFFIX,googlevideo.com),(NOT,((GEOIP,RU,no-resolve)))),PROXY` выше отправляет такие узлы через VPN, а кэш провайдера оставляет на NFQWS.

## Работа с интерфейсом

1. **Тест без обхода** — убедитесь, что без nfqws всё красное (иначе тестировать нечего).
2. **Тестировать все** — около 15–40 с на стратегию; результаты обновляются на лету. Наведите курсор на метку — увидите HTTP-код, время TLS, скорость, код ошибки curl.
3. Выберите стратегию с **5/5** и хорошей скоростью потока → **Применить**.
4. Проверьте YouTube на реальном устройстве.

Свои стратегии — блок «Импорт списка» (потом «Сохранить и применить») или «Добавить» внизу таблицы. Фейковые ClientHello для `--dpi-desync-fake-tls` / `--dpi-desync-split-seqovl-pattern` лежат в `/usr/share/nfqws-tuner/fake/`.

> «Применить» работает с сохранённым конфигом: если вы правили стратегии, сначала «Сохранить и применить».

## Конфигурация `/etc/config/nfqws`

```
config main 'main'
	option enabled '1'
	option active 'cfg022a78'          # секция стратегии для TCP
	option udp_args '--filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6'
	option mark '0x4d2'                 # fwmark пакетов для nfqws
	option qnum '200'                   # номер NFQUEUE (201 занят тестами)
	option nfqws_bin '/usr/bin/nfqws'   # необязательно

config strategy
	option name 'multisplit seqovl=1, host+1 (default)'
	option args '--filter-tcp=443 --dpi-desync=multisplit --dpi-desync-split-pos=1,host+1,midsld --dpi-desync-split-seqovl=1'
```

Итоговая команда: `nfqws --qnum=<qnum> --uid=0:0 <args активной стратегии> [--new <udp_args>]`.

## Командная строка

```sh
ubus call nfqws-tuner status                       # состояние и результаты
ubus call nfqws-tuner test '{"jobs":[{"id":"x","args":"--filter-tcp=443 --dpi-desync=multisplit --dpi-desync-split-pos=1 --dpi-desync-split-seqovl=1"}]}'
ubus call nfqws-tuner stop
ubus call nfqws-tuner apply '{"id":"cfg022a78"}'

/usr/libexec/nfqws-tuner/test.sh "<параметры nfqws>"   # один тест, JSON в stdout
/usr/libexec/nfqws-tuner/test.sh ""                    # без обхода
/usr/libexec/nfqws-tuner/batch.sh [файл]               # все строки "имя|параметры", JSON Lines
```

## Структура репозитория

```
Makefile                         сборка пакета (luci.mk)
htdocs/luci-static/resources/view/nfqws/main.js   интерфейс LuCI
root/etc/init.d/nfqws            сервис nfqws (procd + nft-таблица inet zapret)
root/etc/uci-defaults/80_luci-nfqws-tuner          первичный конфиг
root/usr/libexec/nfqws-tuner/    test.sh (один тест), runner.sh (очередь), batch.sh (CLI)
root/usr/share/rpcd/ucode/nfqws-tuner.uc           ubus-бэкенд
root/usr/share/rpcd/acl.d/       права доступа LuCI
root/usr/share/luci/menu.d/      пункт меню
root/usr/share/nfqws-tuner/      strategies.txt, fake/*.bin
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

- **Пункта меню нет** — Ctrl+F5; `rm -rf /tmp/luci-*cache*; /etc/init.d/rpcd reload`.
- **nfqws не запущен** — `logread -e nfqws`; проверьте, что бинарник есть и исполняемый.
- **Всё 5/5, а видео на устройстве не идёт** — значит, трафик устройства не попадает на узел NFQWS: проверьте в панели mihomo, через какую цепочку идут соединения `googlevideo.com` этого клиента, и что QUIC отключён.
- **«поток» красный, остальное зелёное** — классический троттлинг видео: ищите стратегию, у которой «поток» зелёный.
- **«поток» пишет `nourl`** — не удалось получить ссылку на видео (API заблокирован этой стратегией или YouTube поменял ответ для iOS-клиента).

## Лицензия

MIT, см. [LICENSE](LICENSE). Файлы `fake/*.bin` — из [bol-van/zapret](https://github.com/bol-van/zapret) (MIT).
