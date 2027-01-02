[English](/README.md) | [Русский](/README_RU.md) · [Telegram](https://t.me/+96HVPF3Ww6o3YTNi) · [Кодекс поведения](./CODE_OF_CONDUCT.md)

# mihomo-proxy-ros

> Мультиархитектурный Docker-контейнер для **MikroTik RouterOS**: [mihomo](https://github.com/metacubex/mihomo) + [byedpi](https://github.com/hufrea/byedpi) + [zapret](https://github.com/bol-van/zapret) + [zapret2](https://github.com/bol-van/zapret2). Управление через ENV + встроенная веб-панель на sh, которая собирает готовые команды для терминала RouterOS.

[![GitHub release](https://img.shields.io/github/v/release/Medium1992/mihomo-proxy-ros?label=release)](https://github.com/Medium1992/mihomo-proxy-ros/releases)
[![Docker Pulls](https://img.shields.io/docker/pulls/medium1992/mihomo-proxy-ros?logo=docker&label=docker%20pulls)](https://hub.docker.com/r/medium1992/mihomo-proxy-ros)
[![Docker Image Size](https://img.shields.io/docker/image-size/medium1992/mihomo-proxy-ros/latest?logo=docker&label=image%20size)](https://hub.docker.com/r/medium1992/mihomo-proxy-ros)
[![License](https://img.shields.io/github/license/Medium1992/mihomo-proxy-ros)](./LICENSE)
![Platforms](https://img.shields.io/badge/arch-amd64%20%7C%20arm64%20%7C%20armv7%20%7C%20armv5-blue)
[![Telegram](https://img.shields.io/badge/Telegram-группа-blue?logo=telegram)](https://t.me/+96HVPF3Ww6o3YTNi)

## ✨ Возможности

- 🌍 **Мультиархитектура**: ARM, ARM64, AMD64v1/v2/v3 (тег `latest` собирает ARM, ARM64, AMD64v3 — для v1/v2 запулите отдельный тег)
- 🪶 **Варианты образа**: обычный (`latest`, `alpha`, `<версия>`) собран без gVisor и легче примерно на 9 МиБ; вариант с суффиксом `-gvisor` (`latest-gvisor`, `alpha-gvisor`, `amd64v1-gvisor`, `<версия>-gvisor` …) нужен только для исходящего Tailscale
- 📦 **Сжатые образы** для роутеров, где мало места (hAP ax² и подобные): `-upx` и `-upx-gvisor` (`latest-upx`, `alpha-upx`, `<версия>-upx`, `latest-upx-gvisor`, `amd64v1-upx` …). Ядро сжато UPX и занимает на диске около 12 МиБ вместо 50 (на AMD64 15–17). Взамен нужно примерно на 30 МиБ больше памяти, и старт дольше: ядро распаковывается при каждом запуске. Обновляйте такой образ целиком: обновление ядра из панели скачает обычное, несжатое ядро без gVisor
- 🖥 **Встроенная веб-панель** на порту `80` — визуальный редактор ENV, валидатор YAML, менеджеры файлов AWG/прокси/rule-set, генератор команд для MikroTik
- 🔐 **Обход DPI** через [ByeDPI](https://github.com/hufrea/byedpi), [Zapret/nfqws](https://github.com/bol-van/zapret), [Zapret2/nfqws2](https://github.com/bol-van/zapret2) (nfqws/nfqws2 — только amd64/arm64)
- 🧩 **Гибкая маршрутизация** по доменам, IP, GeoSite, GeoIP, ASN — всё через ENV
- 🛡 Несколько прокси-ссылок и **подписок** (включая [RemnaWave](https://docs.rw/docs/features/hwid-device-limit) с HWID)
- 🚀 Интеграция **WireGuard / AmneziaWG, OpenVPN и TrustTunnel** через монтируемые папки конфигураций
- 📦 **Автоустановка** в один сниппет в терминал MikroTik
- 🛠 Несколько VETH-интерфейсов становятся прокси-выходами → mangle в RouterOS отправит куда нужно

> Тестировалось на **RouterOS 7.20+**. Нужен пакет `container` и `device-mode container=yes`. Раскатка ([installer/main.rsc](installer/main.rsc)) сама подбирает части под версию RouterOS; на 7.24+ создаёт контейнер с `privileged=yes`.

## ⚡ Быстрый старт

1. **Включить поддержку контейнеров** в RouterOS:
   ```
   /system/device-mode/print
   /system/device-mode/update mode=advanced container=yes traffic-gen=yes
   ```
   На подтверждение даётся ~5 минут — выключите/включите питание или нажмите любую физическую кнопку на устройстве.

2. **Вставить установочный сниппет** в терминал RouterOS — см. раздел [§ Установка через RouterOS](#-установка-через-routeros) ниже.

3. **Открыть веб-панель**: `http://<ip-контейнера>:80/`
   Настроить ENV визуально → нажать *Команды MikroTik* → скопировать → вставить в терминал RouterOS.

4. **Или панель mihomo**: `http://<ip-контейнера>:9090/` (UI из `EXTERNAL_UI_URL`).

## 🖥 Веб-панель

**`http://<ip-контейнера>:80/`** — локальная панель управления, которая раздаётся busybox httpd прямо из контейнера.

> [!IMPORTANT]
> Панель закрыта HTTP basic auth. **По умолчанию `admin` / `admin` — смените пароль.**
> *Инструменты → Пароль вебки*: введите новый пароль, получите md5-хеш и готовые команды RouterOS.
> Сам пароль никуда не сохраняется — в env уезжает только хеш (`BASIC_AUTH_HASH`).
> Забыли пароль — удалите env `BASIC_AUTH_HASH` и перезапустите контейнер, вернётся дефолтный `admin`.

**Как устроена панель.** Меню идёт в том порядке, в каком настраивается контейнер: откуда выходить (прокси-провайдеры, обход DPI), куда что направлять (группы, правила и сайты, наборы правил), настройки ядра и портов, проверка итогового YAML. На **Обзоре** — три шага от пустого контейнера до работающей маршрутизации и карточка «Добавить сайт»: вставьте адрес сайта, IP или подсеть, выберите группу, провайдера или `DIRECT`/`REJECT`, и панель сама запишет нужную переменную. Все правки — черновик: число неотправленных изменений видно на кнопке **«Команды MikroTik»**, а её экран сначала показывает по-человечески, что изменится на роутере (секреты скрыты), и только потом — команды для терминала.

**Файлы и переменные живут по-разному.** Переменные контейнер читает один раз при запуске, поэтому всё, что правится в панели, остаётся черновиком до вставки команд и перезапуска. Файлы — наборы правил, AWG, proxies_mount, TrustTunnel, OpenVPN, `/zapret-fakebin`, `/zapret-lists` — сохраняются на диск сразу, и панель показывает их такими, какие они на диске. Но ядро, zapret и nfqws тоже читают их только при запуске: файл, добавленный, изменённый или удалённый после старта, помечен «после перезапуска», а экран команд напоминает, что перезапуск нужен, даже если переменные не менялись. Имена наборов правил пишите латиницей: entrypoint оставляет в имени только `A–Z a–z 0–9 _ -`, а набор, от имени которого ничего не осталось, пропускает — панель предупреждает об этом ещё до сохранения.

Значения ENV не сохраняются в localStorage браузера — черновик правок живёт на сервере
(`/dev/shm/mihomo-ui/draft.json`, tmpfs), поэтому чистый браузер без кеша и кук открывает панель
в актуальном состоянии, а секреты не остаются на диске.

`WEB_MASK_SECRETS=true` дополнительно скрывает значения `LINK*`, `SUB_LINK*`, `SUB_LINK*_HEADERS`,
`SOCKS*`, `MIXED_IN_USER*` и `UI_SECRET` в HTML: вместо значения показывается «•••••••• задано», а
настоящее подгружается по кнопке «Показать». По умолчанию выключено — панель нужна именно для
правки этих значений.

<p align="center">
  <img src="docs/screenshots/webui-1.png" width="800" alt="Веб-панель — обзор">
</p>

<details>
<summary>📸 Ещё скриншоты</summary>

<p align="center">
  <img src="docs/screenshots/webui-2.png" width="800" alt="Веб-панель — прокси-провайдеры"><br><br>
  <img src="docs/screenshots/webui-3.png" width="800" alt="Веб-панель — прокси-группы"><br><br>
  <img src="docs/screenshots/webui-4.png" width="800" alt="Веб-панель — DPI / файлы zapret"><br><br>
  <img src="docs/screenshots/webui-5.png" width="800" alt="Веб-панель — YAML / rule-set">
</p>

</details>


Она **НЕ меняет** работающий контейнер напрямую. Вместо этого:

- показывает все ENV, которые понимает `entrypoint.sh`, по логическим страницам (Обзор, Провайдеры, DPI, Группы, Правила, Rule-set, YAML, Инструменты)
- держит правки локально в `localStorage` относительно исходных значений
- собирает точные команды `/container/envs/add|set|remove` для копипасты в терминал, плюс финальные `/container/stop`+`start` для применения

Что ещё внутри:

- **Редактор proxy YAML** с шаблонами VLESS, VMess, Trojan, Shadowsocks, SSR, Snell, AnyTLS, NaiveProxy, Sudoku, Mieru, WireGuard / AmneziaWG, Hysteria, Hysteria2, TUIC, ShadowQUIC, MASQUE, Tailscale, ZeroTier, EasyTier, TrustTunnel, OpenVPN, GOST Relay, SSH, HTTP и SOCKS5 — кнопка *"Загрузить шаблон"* подставляет содержимое в textarea. Tailscale работает только в образе с суффиксом `-gvisor`. NaiveProxy и Sudoku v2 требуют образ `alpha` или релиз mihomo новее v1.19.35
- **Живая валидация `mihomo -t`** перед сохранением, плюс проверка уникальности `name:` по всем провайдерам
- **Редактор AWG** с полным шаблоном `[Interface]/[Peer]/[Mihomo]` со всеми ключами, которые понимает парсер
- **Менеджер DPI-файлов** — загрузка `.bin` фейков в `/zapret-fakebin/`, редактирование текстовых списков в `/zapret-lists/`, фильтр по имени
- **Конструктор rule-set'ов** — вставляешь список в формате payload, получаешь готовую ENV `RULE_SETxx_BASE64`

Все runtime-артефакты (сгенерированный config, провайдерские YAML, пререндеренный HTML) лежат в `/dev/shm` — **флэш не изнашивается**.

## 📁 Точки монтирования

| Путь в контейнере | Назначение | Формат |
|---|---|---|
| `/root/.config/mihomo/awg/` | Конфиги WireGuard / AmneziaWG → становятся прокси-провайдерами | `*.conf` |
| `/root/.config/mihomo/openvpn/` | Конфиги OpenVPN → становятся прокси-провайдерами | `*.ovpn` / `*.conf` |
| `/root/.config/mihomo/trusttunnel/` | Конфиги TrustTunnel → становятся прокси-провайдерами | `*.toml` |
| `/root/.config/mihomo/proxies_mount/` | Свои прокси-провайдеры в нативном YAML mihomo | `*.yaml` / `*.yml` |
| `/root/.config/mihomo/rule_set_list/` | Свои rule-set-списки в формате [payload](https://wiki.metacubex.one/ru/config/rule-providers/#payload) | `*.txt` (имя файла = имя группы) |
| `/zapret-fakebin/` | Бинарные fake-пакеты для `nfqws --dpi-desync-fake-*` | `*.bin` |
| `/zapret-lists/` | Текстовые списки доменов/IP для lua-скриптов nfqws | `*.txt` |

Имя провайдера — это имя файла. Пробелы, запятые и кавычки в нём заменяются на `_`: `NL 1.conf` в `*_USE` пишется как `NL_1`. Занятое имя получает номер (`NL_2`); заняты и имена, которые даёт сам конфиг: `LINK*`, `SUB_LINK*`, `SOCKS*`, DPI, интерфейсы, `REJECT`, `config`. Замена видна в логе контейнера, итоговые имена знает и панель. Имя группы из `rule_set_list` состоит из латиницы, цифр, `_` и `-`; файл, в имени которого ничего из этого нет, пропускается.

В контейнер можно прикрепить **несколько VETH-интерфейсов** — они появятся как direct-выходы в mihomo, а маршрутизацию между ними делаешь через mangle в RouterOS. Входящий трафик в контейнер должен идти **только через первый VETH**.

## 🧑‍🍳 Несколько примеров

### YouTube через одну VLESS-ссылку
```yaml
LINK1: "vless://uuid@server:443?type=tcp&security=reality&pbk=...#myvless"
GROUP: "youtube"
YOUTUBE_USE: "LINK1"
YOUTUBE_GEOSITE: "youtube"
```

### Telegram через AmneziaWG (`tunnel1.conf` в `/root/.config/mihomo/awg/`)
```yaml
GROUP: "telegram"
TELEGRAM_USE: "tunnel1"
TELEGRAM_GEOSITE: "telegram"
TELEGRAM_GEOIP: "telegram"
TELEGRAM_AS: "AS62041,AS59930,AS62014,AS211157,AS44907"
```

### Discord + Google через стратегию ByeDPI
```yaml
BYEDPI_CMD: "--tlsrec 41+s --udp-fake 1 --oob 1 --auto=torst,redirect,ssl_err --fake -1"
GROUP: "discord,google"
DISCORD_USE: "BYEDPI"
DISCORD_GEOSITE: "discord"
DISCORD_GEOIP: "discord"
GOOGLE_USE: "BYEDPI"
GOOGLE_GEOSITE: "google"
GOOGLE_GEOIP: "google"
```

### Завернуть LAN-подсеть через SOCKS5
```yaml
SOCKS1: "server=192.168.88.10#port=1080#username=user#password=pass"
GROUP: "lan_socks"
LAN_SOCKS_USE: "SOCKS1"
LAN_SOCKS_SRCIPCIDR: "192.168.88.0/24"
```

## ⚙️ Переменные окружения

### Базовое

| ENV | По умолчанию | Описание |
|---|---|---|
| `TPROXY` | `true` | На RoS ≥ 7.21 (`arm64`/`amd64`) контейнер использует **NFTables**. `true` → TProxy inbound (TCP+UDP); `false` → Redirect (TCP) + TUN (UDP), так же и без модуля `nft_tproxy` в ядре. |
| `DNS_MODE` | `fake-ip` | Режим DNS [enhanced-mode](https://wiki.metacubex.one/ru/config/dns/#enhanced-mode). |
| `NAMESERVER_POLICY` | — | Какие домены через какой DNS резолвить. Формат: `domain1#dns1,domain2#dns2`. [Docs](https://wiki.metacubex.one/ru/config/dns/#nameserver-policy). |
| `SNIFFER` | `true` | [Сниффер доменов](https://wiki.metacubex.one/ru/config/sniff) для роутинга по доменам, если домен резолвил не mihomo. Исключения — в разделе [Сниффер](#сниффер). |
| `FAKE_IP_RANGE` | `198.18.0.0/15` | [Диапазон fake-ip пула](https://wiki.metacubex.one/ru/config/dns/#fake-ip-range). |
| `FAKE_IP_TTL` | `1` | [TTL записи fake-ip в DNS-кеше](https://wiki.metacubex.one/ru/config/dns/#fake-ip-ttl) (сек). |
| `FAKE_IP_FILTERxx` | — | Список правил для DNS-сервера в режиме `rule`. Кроме доменных правил принимает `SRC-IP-CIDR` — см. [Настоящие IP отдельным клиентам](#настоящие-ip-отдельным-клиентам). |
| `UDP_NAT` | `fullcone` | Порты прямых UDP-потоков: `fullcone`, `portRestricted` или `auto` — см. [Общие порты для прямого UDP](#общие-порты-для-прямого-udp). |

### Настоящие IP отдельным клиентам

Обычно в режиме `fake-ip` контейнер отдаёт всем клиентам адреса из `FAKE_IP_RANGE`. Иногда это мешает: устройству в локальной сети нужны настоящие IP, и ради этого приходится поднимать рядом отдельный контейнер с чистым DNS. Наша сборка ядра умеет решать это одним правилом — в `FAKE_IP_FILTERxx` разрешён тип `SRC-IP-CIDR`:

```
FAKE_IP_FILTER1=SRC-IP-CIDR,192.168.88.10/32,real-ip
FAKE_IP_FILTER2=SRC-IP-CIDR,10.10.0.0/16,real-ip
```

Такому клиенту достаточно прописать в качестве DNS адрес контейнера: домены он будет резолвить через mihomo со всеми политиками из `NAMESERVER_POLICY`, но получать настоящие адреса. Правила проверяются сверху вниз, последним контейнер всегда дописывает `MATCH,fake-ip`, поэтому все остальные клиенты работают как раньше.

Чего ожидать:

- правило срабатывает только для запросов, пришедших в DNS контейнера снаружи; внутренние (перехват TUN, резолв доменов самих прокси) идут прежним путём и fake-ip не теряют;
- маршрутизация такого клиента идёт по IP-правилам, а домен в правилах появится благодаря снифферу — он включён по умолчанию вместе с `SNIFFER_OVERRIDE_DESTINATION`;
- это патч нашей сборки: апстрим [отклонил](https://github.com/MetaCubeX/mihomo/pull/2894) такую возможность, так что конфиг с `SRC-IP-CIDR` в `fake-ip-filter` не запустится на официальном mihomo. Патч лежит в [`core_patches/fakeip_src`](core_patches/fakeip_src) и гасится сборочным аргументом `FAKEIP_SRC_RULES=0`.

### Маршруты UDP

Один UDP-сокет приложения часто общается со многими адресами: звонки, торренты, игры, VPN. Обычный mihomo проверяет правила только на первом пакете сокета, и все следующие адреса идут туда же. Если первым был адрес с правилом `DIRECT`, остальные тоже шли напрямую и видели ваш настоящий IP, даже когда по правилам должны были идти через прокси; `REJECT` тоже не срабатывал.

В нашей сборке правила проверяются для каждого нового адреса. Адреса, которые правила отправляют в одну группу или один прокси, идут общим потоком с одним внешним портом, поэтому full cone внутри них сохраняется. Для остальных открывается отдельный поток, он же виден отдельной строкой в панели.

- Адреса по разные стороны правила видят разные внешние IP и порты. Если STUN-сервер идёт через прокси, а собеседник попал под `DIRECT`, прямой звонок может не сложиться и пойти через ретранслятор.
- После смены правил новые адреса идут по новым, а уже известные остаются в своём потоке, пока он не закончится.

Код — [`core_patches/udp_routes`](core_patches/udp_routes). Собрать образ без него — аргумент `UDP_ROUTES=0`.

### Общие порты для прямого UDP

По умолчанию каждый прямой UDP-поток занимает свой локальный порт, и ответить на него может кто угодно (full cone). Переменная `UDP_NAT` позволяет потокам делить порты так, как это делает NAT в Linux: на 200 потоков к 80 адресам вместо 200 портов хватает примерно полутора десятков.

| `UDP_NAT` | Порты | Кого слышит поток |
|---|---|---|
| `fullcone` или не задана | свой у каждого потока | всех |
| `portRestricted` | общие | только тех, кому сам писал |
| `auto` | свой, если поток начался с запроса STUN (звонки, P2P), иначе общие | по выбранному режиму |

- Касается только `DIRECT` и других прокси типа `direct`. То, что идёт через прокси, и собственные запросы mihomo не меняются.
- Потоки, которые начались с DNS или NTP (порты 53 и 123), всегда получают свой случайный порт: общий порт предсказуем, и ответ было бы легче подделать.
- С `portRestricted` хуже работают P2P-приложения: торренты, звонки, часть игр. С `auto` — только те, что не начинают с STUN, например торренты.
- После конца потока его пара «порт — адрес» ещё занята, чтобы запоздалый ответ не попал в чужой поток: 30 секунд, для потоков с ответами — 180. Значения берутся из `nf_conntrack_udp_timeout` и `nf_conntrack_udp_timeout_stream` системы или из `UDP_NAT_TIMEOUT` и `UDP_NAT_STREAM_TIMEOUT` (в секундах).

Код — [`core_patches/udp_nat`](core_patches/udp_nat).

### DNS-серверы

Три списка серверов в блоке `dns` задаются переменными: элементы перечисляются через запятую. Значения по умолчанию повторяют то, что контейнер писал в конфиг раньше, поэтому не заданная (как и очищенная) переменная ничего не меняет — контейнер подставит встроенный список. Всё остальное в блоке `dns` остаётся как было. В веб-панели списки правятся на вкладке **Ядро и DNS → DNS**.

| ENV | По умолчанию | Описание |
|---|---|---|
| `DNS_DEFAULT_NAMESERVER` | `8.8.8.8,9.9.9.9,1.1.1.1` | [default-nameserver](https://wiki.metacubex.one/ru/config/dns/#default-nameserver): нешифрованные DNS для резолва адресов самих DoH/DoT-серверов и прокси. Только чистые IP — mihomo не принимает здесь домены. |
| `DNS_NAMESERVER` | три DoH: Google, Quad9, Cloudflare | [nameserver](https://wiki.metacubex.one/ru/config/dns/#nameserver): основные серверы для запросов, не попавших в `NAMESERVER_POLICY`. |
| `DNS_PROXY_SERVER_NAMESERVER` | те же три DoH + `common.dot.dns.yandex.net` | [proxy-server-nameserver](https://wiki.metacubex.one/ru/config/dns/#proxy-server-nameserver): резолв доменов самих прокси-серверов. |

Из `DNS_DEFAULT_NAMESERVER` и `DNS_NAMESERVER` контейнер собирает `DNS_ruleset` — набор правил, по которому трафик к DNS-серверам уходит в группу `DNS`. Домены попадают туда как `DOMAIN,...`, литеральные адреса — как `IP-CIDR,.../32,no-resolve`; схема, порт и параметры после `#` отбрасываются, а `system`, `dhcp://` и `rcode://` пропускаются. `DNS_PROXY_SERVER_NAMESERVER` в набор не входит: mihomo обрабатывает эти запросы в обход правил маршрутизации.

### Сниффер

Сниффер достаёт домен из TLS/QUIC/HTTP-рукопожатия, поэтому правила по доменам работают и для клиентов, которые резолвят мимо контейнера. `SNIFFER_OVERRIDE_DESTINATION` включён по умолчанию: ядро подменяет адрес назначения найденным доменом и переподключается уже по нему. Это чинит маршрутизацию, но ломает случаи, где SNI не совпадает с реальным получателем, — такие адреса и домены выносятся в три списка исключений. Элементы перечисляются через запятую, пустая переменная означает «исключений нет». В веб-панели это вкладка **Ядро и DNS → Сниффер**.

| ENV | По умолчанию | Описание |
|---|---|---|
| `SNIFFER_OVERRIDE_DESTINATION` | `true` | [override-destination](https://wiki.metacubex.one/ru/config/sniff/#override-destination): подменять адрес назначения доменом из рукопожатия. Значение общее для QUIC, TLS и HTTP. |
| `SNIFFER_SKIP_SRC_ADDRESS` | — | [skip-src-address](https://wiki.metacubex.one/ru/config/sniff/#skip-src-address): клиенты, трафик которых не сниффится. |
| `SNIFFER_SKIP_DST_ADDRESS` | — | [skip-dst-address](https://wiki.metacubex.one/ru/config/sniff/#skip-dst-address): адреса назначения, которые не сниффятся. |
| `SNIFFER_SKIP_DOMAIN` | — | [skip-domain](https://wiki.metacubex.one/ru/config/sniff/#skip-domain): домены, найденные в рукопожатии, которые игнорируются. |

Что принимают эти списки:

- адресные (`SNIFFER_SKIP_SRC_ADDRESS`, `SNIFFER_SKIP_DST_ADDRESS`) — CIDR (`192.168.88.10/32`, `10.0.0.0/8`), `geoip:КОД` и `rule-set:ИМЯ`;
- доменный (`SNIFFER_SKIP_DOMAIN`) — домены с шаблонами (`+.example.com`, `*.example.com`), `geosite:ИМЯ` и `rule-set:ИМЯ`.

Имя набора — это имя провайдера из `rule-providers` готового конфига, его видно на странице **YAML** в веб-панели. Для адресных списков набор должен быть с behavior `ipcidr` (`domain` — ошибка старта, у `classical` учтутся только ip-правила), для доменного — `domain` или `classical`. Несуществующее имя не даст ядру стартовать, а `geoip:`/`geosite:` заставят контейнер скачать geo-базы — на 128 МБ флешке роутера это заметно.

Пример: `SNIFFER_SKIP_SRC_ADDRESS=192.168.88.10/32,10.10.0.0/16` и `SNIFFER_SKIP_DOMAIN=*.apple.com,+.icloud.com`.

### Логи и UI

| ENV | По умолчанию | Описание |
|---|---|---|
| `LOG_LEVEL` | `error` | Уровень логов mihomo: `silent`/`error`/`warning`/`info`/`debug`. [Docs](https://wiki.metacubex.one/ru/config/general/#_5). |
| `EXTERNAL_UI_URL` | [ссылка](https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip) | ZIP-источник для панели mihomo на `:9090`. [Docs](https://wiki.metacubex.one/ru/config/general/#url). |
| `UI_SECRET` | — | Секрет для external-controller (порт `9090`). Пусто = без авторизации (только LAN). |
| `KEEP_ALIVE_IDLE` | — | `keep-alive-idle` mihomo: сколько секунд TCP-соединение простаивает до первой keep-alive пробы. Пусто = 15 с mihomo (у Xray 45 с). [Docs](https://wiki.metacubex.one/ru/config/general/). |
| `KEEP_ALIVE_INTERVAL` | — | `keep-alive-interval` mihomo: секунды между пробами; после 9 проб без ответа соединение закрывается. Пусто = 15 с (у Xray 45 с). |

Кнопка «Панель Mihomo» передаёт адрес контроллера и секрет прямо в ссылке — так подключаются и MetaCubeXD, и Zashboard, и Yacd-meta. Дополнительно контейнер после старта ядра прописывает адрес в `ui/config.js` панели MetaCubeXD (`defaultBackendURL: location.origin`): это нужно, если панель открыли прямым заходом на `:9090/ui/`, минуя кнопку. Секрет таким способом не передать — его несёт только ссылка.

### Веб-панель на `:80`

| ENV | По умолчанию | Описание |
|---|---|---|
| `BASIC_AUTH_USER` | `admin` | Логин basic auth веб-панели. Пустое значение вместе с `BASIC_AUTH_HASH` отключает авторизацию. |
| `BASIC_AUTH_HASH` | хеш пароля `admin` | md5-хеш пароля (`$1$соль$хеш`). Генерируется в *Инструменты → Пароль вебки*. Открытый пароль в env не хранится. |
| `WEB_MASK_SECRETS` | `false` | Скрывать значения `LINK*`/`SUB_LINK*`/`SOCKS*`/`MIXED_IN_USER*`/`UI_SECRET` в HTML панели за кнопкой «Показать». По умолчанию выключено. |
| `WEB_CSRF` | `on` | Проверка `Referer` на изменяющих запросах CGI. `off` — если дёргаете эндпоинты панели из своих скриптов. |
| `ALLOW_PRIVATE_FETCH` | `false` | Разрешить `http-fetch` / `xray2mihomo-sub` ходить на loopback и приватные подсети (например, подписка на своём NAS). |
| `WEB_API_PORT` | `81` | Порт служебного слушателя на `127.0.0.1` с конвертером `xray2mihomo-sub` — его качает сам mihomo из `SUB_LINK*`, поэтому он без пароля. Из LAN недоступен. `0` = выключить. |

#### Конвертер подписок в `SUB_LINK*`

Ссылку из *Инструменты → xray2mihomo* можно класть в `SUB_LINK*` как есть:

```
SUB_LINK1=http://127.0.0.1:81/cgi-bin/xray2mihomo-sub?sub=https://provider.example/sub&format=uri
```

**Подписка работает «только в Happ или INCY».** Такие провайдеры проверяют, что запрос пришёл от их приложения, и сверяют весь набор заголовков — `User-Agent`, `x-hwid`, `x-device-os`, `x-ver-os`, `x-device-model` и другие. Одного `User-Agent` мало: без полного набора в логе mihomo будет `[Provider] SUB_LINKxx pull error: 422`. Чтобы узнать, что шлёт ваш телефон, откройте [webhook.site](https://webhook.site/), добавьте выданный им адрес в Happ как подписку, обновите её и перепишите заголовки из пришедшего запроса в редактор заголовков инструмента — 1 в 1, кроме служебных (`Host`, `Connection`, `Accept-Encoding`). Заголовки зашиваются в готовую ссылку, поэтому копировать её в `SUB_LINK*` нужно **после** того, как они заполнены. Адрес webhook.site никому не отдавайте — по нему виден ваш `x-hwid`.

Конвертер переносит в свой ответ заголовок `subscription-userinfo` провайдера — по нему панель mihomo показывает трафик и дату истечения подписки. Это единственный заголовок, который читает ядро.

#### Зашифрованные ссылки Happ в `SUB_LINK*`

`SUB_LINKxx` принимает `happ://crypt…happ://crypt5` напрямую:

```
SUB_LINK1=happ://crypt5/fzvdpvKZ85Qn2aSN…
SUB_LINK1_HEADERS=x-hwid=ABC-123#user-agent=Happ/3.22.1
```

Контейнер расшифровывает ссылку при старте (`www/lib/happ.sh`, openssl), получает настоящий адрес
подписки и, поскольку Happ отдаёт Xray JSON, заворачивает его в локальный конвертер
(`format=uri` — mihomo такие списки читает надёжнее всего).
Заголовки из `SUB_LINKxx_HEADERS` уезжают апстриму через конвертер, а не напрямую из mihomo —
поэтому HWID и user-agent доходят до провайдера как обычно. Поведением управляет `SUB_LINKxx_CONVERT`.

Ключи для расшифровки берутся из `www/assets/happ.js` — того же файла, что использует панель
(*Инструменты → Happ crypto*). Если Happ выпустил новый ключ, в логе будет
`неизвестный маркер crypt5: …` — значит пора обновить секреты `HAPP1..HAPP4`.

Порт `81` живёт только на loopback контейнера и не закрыт паролем — иначе mihomo,
который обновляет провайдер по `interval`, получал бы 401 от панели на `:80`.
В этом вебруте лежит **единственный** CGI — конвертер; ничего читающего или пишущего файлы там нет.
Старые конфиги со ссылкой на порт 80 переписываются на `:81` автоматически при старте
(значение env не меняется, правится только сгенерированный `config.yaml`).

### Интерфейсы (VETH)

| ENV | По умолчанию | Описание |
|---|---|---|
| `<iface>_GATEWAY` | сеть + 1 | Подменяет шлюз интерфейса. Адрес обязан лежать в подсети интерфейса — иначе он игнорируется с записью в лог и берётся вычисленный, чтобы не потерять связность. По умолчанию вычисляется как «адрес сети + 1» (`192.168.5.0/24` → `192.168.5.1`); если реальный шлюз другой, выход через этот интерфейс не работает. |
| `<iface>_GATEWAY1`, `_GATEWAY2`, … | — | `ip#имя`. Каждый добавляет в mihomo отдельный выход с этим именем: своя метка, своя таблица маршрутизации (600+), трафик уходит через указанный шлюз на том же интерфейсе. Без `#имя` выход назовётся `<iface>_GATEWAYn`. Адрес вне подсети интерфейса отбрасывается. |

Имя env совпадает с именем интерфейса; ищется и точный регистр, и верхний со заменой спецсимволов — для `eth1` подойдут `eth1_GATEWAY` и `ETH1_GATEWAY`, для `veth-lan` — `VETH_LAN_GATEWAY`.

Так соседний контейнер становится проксивыходом: поднимаете его в той же подсети, указываете его адрес шлюзом, и в mihomo появляется кнопка с заданным именем.

```
ETH1_GATEWAY=192.168.5.254
ETH1_GATEWAY1=192.168.5.10#сосед-vpn
ETH1_GATEWAY2=192.168.5.11#сосед-tor
```

Спецсимволы в имени (пробел, запятая, двоеточие, кавычки, слэши) заменяются на `_` — имя уходит в YAML-ключ, в имя файла и в списки `GROUP_USE` через запятую.

### Health-check

| ENV | По умолчанию | Описание |
|---|---|---|
| `HEALTHCHECK_PROVIDER` | `true` | `true` → узлы проверяют провайдеры по `HEALTHCHECK_*`, группы берут результат по URL своего первого провайдера. `false` → проверка по `GROUP_URL`/`XXX_URL`/и т.п. (per-group): mihomo регистрирует URL и интервал группы у её провайдеров, а таймаут и `lazy` берёт у провайдера, поэтому провайдеры получают `HEALTHCHECK_TIMEOUT` и `lazy: false` и в этом режиме. |
| `HEALTHCHECK_TIMEOUT` | `5000` | Таймаут одного замера (мс) — провайдерам и группам, в обоих режимах. 1500, как было раньше, мало для XHTTP с REALITY на медленном канале. |
| `HEALTHCHECK_URL` | `https://www.gstatic.com/generate_204` | [Дефолтный URL](https://wiki.metacubex.one/ru/config/proxy-providers/#health-checkurl). |
| `HEALTHCHECK_URL_STATUS` | `204` | [Ожидаемый статус](https://wiki.metacubex.one/ru/config/proxy-groups/#expected-status). |
| `HEALTHCHECK_INTERVAL` | `120` | Интервал (сек). [Docs](https://wiki.metacubex.one/ru/config/proxy-providers/#health-checkinterval). |
| `HEALTHCHECK_URL_BYEDPI` | `https://www.facebook.com` | URL для провайдера `BYEDPI`. |
| `HEALTHCHECK_URL_STATUS_BYEDPI` | `200` | Ожидаемый статус для провайдера `BYEDPI`. |
| `HEALTHCHECK_URL_ZAPRET` | `https://www.facebook.com` | URL для всех провайдеров `ZAPRET`/`ZAPRET2`. |
| `HEALTHCHECK_URL_STATUS_ZAPRET` | `200` | Ожидаемый статус для `ZAPRET`/`ZAPRET2`. |

### DPI-движки

| ENV | По умолчанию | Описание |
|---|---|---|
| `BYEDPI_CMDxx` | — | Стратегия [ByeDPI](https://github.com/hufrea/byedpi). `BYEDPI_CMD` → выход `BYEDPI`; `BYEDPI_CMD1` → `BYEDPI_1` и т.д. Подбор стратегий — [byedpi-orchestrator](https://hub.docker.com/r/vindibona/byedpi-orchestrator). |
| `ZAPRET_CMDxx` | — | Стратегия [Zapret/nfqws](https://github.com/bol-van/zapret). В конце значения можно дописать `#ИМЯ` — это имя получит прокси в панели mihomo (`ZAPRET_2` → `ZAPRET_2_ИМЯ`); имя прокси-провайдера при этом не меняется, а сама метка в командную строку nfqws не попадает. То же работает для `ZAPRET2_CMDxx` и `BYEDPI_CMDxx`. В контейнере есть готовые fake-файлы в `/zapret-fakebin/` (например `quic_initial_www_google_com.bin`) и списки в `/zapret-lists/` (`ipset-all.txt`, `list-general.txt` и т.п.). |
| `ZAPRET2_CMDxx` | — | Стратегия [Zapret2/nfqws2](https://github.com/bol-van/zapret2). |
| `ZAPRET2_WG_CMD` | *(дефолт с blob `quic_initial_vk_com`)* | Отдельная стратегия nfqws2 для заворота WireGuard handshake. |
| `ZAPRET_PACKETSxx` | `12` | Сколько первых пакетов идёт через очередь nfqws. `ZAPRET_PACKETS` — для всех по умолчанию, `ZAPRET_PACKETSxx` — переопределение конкретному провайдеру. Не-натуральное число = неограниченно (всегда в очереди). |
| `ZAPRET2_PACKETSxx` | `12` | То же для nfqws2. |

### Прокси-провайдеры

В веб-панели строка провайдера показывает только саму ссылку: у подписки двенадцать остальных переменных (интервал, фильтры, префиксы имён, конвертер, заголовки) убраны под «Настроить подписку», и в заголовке спойлера видно, сколько из них задано. Поле `LINKxx_AMNEZIA_COUNTRY` появляется только для ссылок `vpn://`. Вкладка `SOCKS*` показывается, лишь когда такие переменные уже есть, — новые SOCKS-прокси задаются ссылкой `socks5://` в `LINKxx`.

| ENV | По умолчанию | Описание |
|---|---|---|
| `LINK0`, `LINK1`, … | — | Одна прокси-ссылка: `vless://`, `vmess://`, `ss://`, `trojan://`, `vpn://`. На каждую — отдельный [proxy-provider](https://wiki.metacubex.one/ru/config/proxy-providers). |
| `SUB_LINK0`, `SUB_LINK1`, … | — | Подписка (`http(s)://...`). На каждую — отдельный [proxy-provider](https://wiki.metacubex.one/ru/config/proxy-providers), с поддержкой HWID через заголовки. |
| `SUB_LINKxx_PROXY` | `DIRECT` | Через какой [proxy](https://wiki.metacubex.one/ru/config/proxy-providers/#proxy) тянуть подписку. Пример: `SUB_LINK1_PROXY=proxies1`. |
| `SUB_LINKxx_HEADERS` | — | Кастомные [HTTP-заголовки](https://wiki.metacubex.one/ru/config/proxy-providers/#header) для запроса подписки. Формат: `key1=val1#key2=val2`. Пример с HWID: `x-hwid=...#x-device-os=...#x-ver-os=...#x-device-model=...#user-agent=...`. |
| `SUB_LINK_INTERVAL` | `3600` | Дефолтный [интервал обновления](https://wiki.metacubex.one/ru/config/proxy-providers/#interval) (сек) для всех подписок. |
| `SUB_LINKxx_INTERVAL` | наследует `SUB_LINK_INTERVAL` | Переопределение per-подписка. |
| `SUB_LINKxx_FILTER` | — | Provider-level [filter](https://wiki.metacubex.one/ru/config/proxy-providers/#filter) — regex по именам узлов внутри подписки. Несколько шаблонов через `\|`. |
| `SUB_LINKxx_EXCLUDE_FILTER` | — | Provider-level [exclude-filter](https://wiki.metacubex.one/ru/config/proxy-providers/#exclude-filter) — regex исключения. |
| `SUB_LINKxx_EXCLUDE_TYPE` | — | Provider-level [exclude-type](https://wiki.metacubex.one/ru/config/proxy-providers/#exclude-type) — список значений `type` узлов, как в YAML (`ss`, `vless`, `naive`…, регистр не важен) через `\|`. Пример: `vmess\|direct`. |
| `SUB_LINKxx_ADDITIONAL_PREFIX` | — | Идёт в `override.`[`additional-prefix`](https://wiki.metacubex.one/ru/config/proxy-providers/#overrideadditional-prefix) — фиксированный префикс к каждому имени узла. |
| `SUB_LINKxx_CONVERT` | `auto` | Что делать с телом подписки: `auto` — happ-ссылки идут через локальный конвертер (Happ отдаёт Xray JSON), обычные попадают в mihomo как есть; `xray2mihomo` — конвертировать всегда; `none` — никогда. Требует включённого `WEB_API_PORT`. |
| `REALITY_MLKEM` | `auto` | Политика флага [`support-x25519mlkem768`](https://wiki.metacubex.one/ru/config/proxies/vless/) для REALITY-узлов. `auto` — проставить `true` только там, где подписка поле не прислала; `true` — навязать даже поверх присланного `false`; `false` — навязать выключение; `off` — не трогать. Применяется к `LINK*`, `SUB_LINK*` и смонтированным YAML. |
| `SUB_LINKxx_MLKEM` | — | То же самое для одной подписки. Пусто — берётся `REALITY_MLKEM`. Работает и как `LINKxx_MLKEM`. |
| `SUB_LINKxx_OVERRIDE_EXPR` | — | Свои выражения [`override-expr`](https://wiki.metacubex.one/ru/config/proxy-providers/#override) провайдера, несколько — через `#`. Например `.udp = true # .name \|= upcase`. Работает и как `LINKxx_OVERRIDE_EXPR`. |
| `SUB_LINKxx_ADDITIONAL_SUFFIX` | — | Идёт в `override.`[`additional-suffix`](https://wiki.metacubex.one/ru/config/proxy-providers/#overrideadditional-suffix) — фиксированный суффикс к каждому имени узла. |
| `SOCKS0`, `SOCKS1`, … | — | SOCKS5 прокси. Формат: `server=ip#port=1080#username=#password=#tls=#fingerprint=#skip-cert-verify=#udp=#ip-version=`. [Docs](https://wiki.metacubex.one/ru/config/proxies/socks/). |
| `XXX_DIALER_PROXY` | — | [Override dialer-proxy](https://wiki.metacubex.one/ru/config/proxy-providers/#override) — пускать соединения этого провайдера через другую группу. Пример: `LINK1_DIALER_PROXY=YouTube`. |

Флаг `support-x25519mlkem768` раньше включал патч ядра при сборке образа: у форка отсутствие поля означало `true`. Теперь то же самое делает штатный `override-expr` прокси-провайдера, и собственная правка mihomo для этого не нужна. Правило проверяет наличие блока `reality-opts`, поэтому обычные VLESS без REALITY, VMess, Shadowsocks, Hysteria и остальные протоколы в смешанной подписке не затрагиваются — и не важно, приходит подписка в YAML или ключами `vless://`: ядро сначала превращает ключи во внутренние структуры и только потом применяет `override`.

#### Патчи ядра

Ядро собирается из MetaCubeX/mihomo с патчами из [`core_patches`](core_patches), по каталогу на патч. Порядок — в [`apply_all.sh`](core_patches/apply_all.sh), его же перед сборкой прогоняет CI ([`test_all.sh`](core_patches/test_all.sh)):

| Патч | Что делает |
|---|---|
| [`updater`](core_patches/updater) | Обновление ядра из панели — с релизов mihomo-proxy-ros |
| [`restart_fd`](core_patches/restart_fd) | Перезапуск и обновление ядра из дашборда не оставляют занятым старое устройство TUN: UDP пропадал до перезапуска контейнера |
| [`provider_skip`](core_patches/provider_skip) | Битая запись подписки пропускается с предупреждением в лог, а не роняет всю подписку |
| [`version_banner`](core_patches/version_banner) | Имя сборки в баннере версии |
| [`reality_version`](core_patches/reality_version) | Версия клиента REALITY 26.3.27: проходит серверы Xray с `minClientVer` |
| [`url_test`](core_patches/url_test) | Замер задержки: с `unified-delay` неответивший второй HEAD не раздувает задержку до таймаута, а ручной замер в панели не отвечает Timeout после удачного замера |
| [`fakeip_src`](core_patches/fakeip_src) | `SRC-IP-CIDR` в `dns.fake-ip-filter`, см. выше. Выключается аргументом `FAKEIP_SRC_RULES=0` |
| [`xhttp_dial`](core_patches/xhttp_dial) | Склейка dial'ов HTTP/2 XHTTP: без неё на холодном пуле каждая сессия открывает своё TCP-соединение мимо `max-connections`. Выключается аргументом `XHTTP_DIAL=0` |
| [`udp_routes`](core_patches/udp_routes) | Правила проверяются для каждого адреса UDP-сокета, а не только для первого, см. [Маршруты UDP](#маршруты-udp). Выключается аргументом `UDP_ROUTES=0` |
| [`udp_nat`](core_patches/udp_nat) | Прямые UDP-потоки на общих локальных портах, см. [Общие порты для прямого UDP](#общие-порты-для-прямого-udp). Включается переменной контейнера `UDP_NAT` |
| [`utls`](core_patches/utls) | uTLS MetaCubeX плюс upstream refraction-networking/utls: Chrome 155, Firefox 156, Edge 157 |
| [`utls_conn`](core_patches/utls_conn) | Соединение с `client-fingerprint` и после hello ведёт себя как браузер, см. [Соединение как у браузера](#соединение-как-у-браузера). Выключается аргументом `UTLS_CONN=0` |
| [`vision_records`](core_patches/vision_records) | Vision переходит на прямую передачу только в конце целой внутренней записи TLS. Раньше запись, пришедшая двумя кусками, уходила половиной внутри внешнего TLS, половиной после него, и поток снаружи переставал быть похож на TLS. Выключается аргументом `VISION_RECORDS=0` |
| [`data_races`](core_patches/data_races) | Гонки данных самого mihomo: чтение и запись соединения Vision делили разбор внутреннего TLS без синхронизации, так же читалась причина закрытия потока AnyTLS |
| [`reality_mlkem`](core_patches/reality_mlkem) | REALITY предлагает X25519MLKEM768, если в узле не указано `support-x25519mlkem768: false`. mihomo предлагает его только при явном `true`, а сервер Xray с сентября 2026 отвергает клиентов без него: такой узел молча не работал |
| [`vless_ticket`](core_patches/vless_ticket) | Билет 0-RTT в VLESS encryption стареет по обычным часам. Монотонные стоят, пока устройство спит, и клиент предъявлял билет, который сервер уже забыл. Выключается аргументом `VLESS_TICKET=0` |
| [`broken_tunnels`](core_patches/broken_tunnels) | Туннель переживает отказ сервера, а потерянный сразу кончается, см. [Запросы, от которых сервер отказался](#запросы-от-которых-сервер-отказался). Выключается аргументом `BROKEN_TUNNELS=0` |
| [`h2_lib`](core_patches/h2_lib) | Правки HTTP/2-клиента: запрос, сброшенный с PROTOCOL_ERROR, не уходит серверу второй раз; закрытая загрузка возвращает кредит соединения один раз; закрытое соединение освобождает память сразу, а не через 45 секунд; буфер записи 32 КиБ вместо 512 на поток выгрузки (XHTTP stream-one/stream-up, gRPC) |

Патч, который не ложится на новый релиз или не проходит тесты, останавливает релиз. Альфа без склейки dial'ов собирается с предупреждением в прогоне CI, поломка остальных её останавливает.

#### Запросы, от которых сервер отказался

Патч [`core_patches/broken_tunnels`](core_patches/broken_tunnels) сохраняет туннель при том, что сервер делает в обычной работе:

- сервер мягко закрывает соединение (GOAWAY после простоя или числа запросов) как раз тогда, когда на нём начинается новый туннель. XHTTP `stream-one`, `stream-up` и gRPC отправляют начало выгрузки снова по другому соединению. Для этого до начала ответа хранится до 128 КиБ на туннель и до 4 МиБ на всё ядро;
- сервер отказал в выгрузке. Туннель кончается, если 5 секунд ничего не приходит, а раньше приложение ждало до своего таймаута. Снова отправляется только то, что сервер сам назвал необслуженным (REFUSED_STREAM, GOAWAY). После PROTOCOL_ERROR данные могли дойти, поэтому повтора нет;
- сервер уже отдал весь ответ, а приложение ещё отправляет. Ответ дочитывается до конца, сколько бы он ни шёл; раньше туннель обрывался вместе с хвостом ответа. Туннель кончается, если сервер молчит 30 секунд. Приложение, которое забирает ответ медленно или стоит на паузе, получит его целиком. От протокола и транспорта это не зависит, но не поможет в двух случаях: сервер сам сбросил соединение, не отправив хвост (так бывает с WebSocket), и AnyTLS, где клиент mihomo не отличает конец ответа от обрыва;
- сервер VLESS encryption не знает билета 0-RTT, например после перезапуска. Запрос уходит ещё раз с полным рукопожатием;
- приложение всё отправило, закрыло свою сторону и ждёт ответа. gRPC, XHTTP `stream-one` и `stream-up` и VLESS encryption теперь завершают только отправку и отдают ответ целиком; раньше туннель сразу закрывался, и ответ терялся. В XHTTP `packet-up`, WebSocket и Hysteria2 сообщить серверу о конце отправки нечем, там всё по-прежнему.

#### Соединение как у браузера

`client-fingerprint` делает браузерным только TLS hello. Патч [`core_patches/utls_conn`](core_patches/utls_conn) продолжает это после рукопожатия, и в REALITY, и в обычном TLS, как Xray-core v26.12.22:

- записи TLS сразу до 16 КиБ, без разгона от маленьких, который есть у Go;
- с отпечатками семейства Chromium (chrome, edge, 360, qq) соединение закрывается одним FIN, без `close_notify`. Firefox его шлёт, поэтому с ним и с остальными отпечатками всё по-прежнему. Внутри `dialer-proxy` конец выгрузки по-прежнему сообщает `close_notify`;
- в hello WebSocket и HTTPUpgrade нет ALPS: Chrome не предлагает его там, где нет HTTP/2;
- XHTTP с отпечатком Firefox шлёт PING через 58 секунд тишины, как сам Firefox. С остальными отпечатками остаются 45 секунд, как у Chrome. Заданный `h-keep-alive-period` важнее.

### Прокси-группы

`GROUP` объявляет набор групп. Для каждой группы `XXX` (в верхнем регистре) работают префиксные ENV ниже.

> 💡 Кроме пользовательских групп есть три «системные», встроенные в entrypoint: `GROUP_*` (дефолтные значения для всех групп), `GLOBAL_*` (специальная группа GLOBAL) и `DNS_*` (служебная группа для DNS-резолвинга). Все три принимают тот же набор префиксных ENV из таблицы ниже.

В веб-панели каждая группа разложена по смыслу, а не одним списком полей: **Состав группы** (провайдеры и другие группы выбираются готовыми именами, без ручного ввода), **Как выбирается канал** (показываются только поля, которые ядро читает при выбранном `TYPE`), свёрнутая секция **Что направлять в эту группу** — из неё собирается секция `rules`, а не настройки самой группы, — и **Дополнительно**. Свёрнутые секции раскрываются сами, если внутри что-то задано, и показывают число заданных переменных. Кнопка «Добавить группу» сначала спрашивает имя и сценарий работы.

| ENV | По умолчанию | Описание |
|---|---|---|
| `GROUP` | — | Список [прокси-групп](https://wiki.metacubex.one/ru/config/proxy-groups) через запятую. `telegram,youtube,google,ai,geoblock` → группы `TELEGRAM, YOUTUBE, GOOGLE, AI, GEOBLOCK`. Группа создаётся только если у неё есть хотя бы один ресурс (`XXX_*`) или `XXX_USE`. |
| `XXX_TYPE` | `select` | [Тип группы](https://wiki.metacubex.one/ru/config/proxy-groups/#type): `select` / `url-test` / `fallback` / `load-balance`. |
| `XXX_USE` | *все провайдеры в порядке: LINKs, SUB_LINKs, WG/AWG, BYEDPI, DIRECT* | Какие [провайдеры](https://wiki.metacubex.one/ru/config/proxy-providers) включить в группу. Пример: `YOUTUBE_USE=BYEDPI,LINK1`. |
| `XXX_PROXIES` | — | Явный список [proxies](https://wiki.metacubex.one/ru/config/proxy-groups/#proxies) (конкретных узлов, не провайдеров) через запятую. Альтернатива/дополнение к `XXX_USE`. |
| `XXX_FILTER` | — | [Regex-фильтр имён](https://wiki.metacubex.one/ru/config/proxy-groups/#filter). Пример: `RU\|BYEDPI`. |
| `XXX_EXCLUDE` | — | [Regex-исключение](https://wiki.metacubex.one/ru/config/proxy-groups/#exclude-filter). |
| `XXX_EXCLUDE_TYPE` | — | [Исключение по типу](https://wiki.metacubex.one/ru/config/proxy-groups/#exclude-type). Пример: `vmess\|direct`. |
| `XXX_DNS` | — | DNS-резолвер для доменных правил этой группы. Пример: `https://dns.google/dns-query#disable-qtype-65=true&disable-ipv6=true`. |
| `XXX_ICON` | — | URL [иконки](https://wiki.metacubex.one/ru/config/proxy-groups/#icon) группы. |
| `XXX_HIDDEN` | `false` | Скрыть группу из веб-панели mihomo. |
| `GROUP_URL` / `XXX_URL` | `https://www.gstatic.com/generate_204` | URL health-check'a при `HEALTHCHECK_PROVIDER=false` и `XXX_TYPE` ∈ `url-test`/`fallback`/`load-balance`. |
| `GROUP_URL_STATUS` / `XXX_URL_STATUS` | `204` | Ожидаемый статус для проверки выше. |
| `GROUP_INTERVAL` / `XXX_INTERVAL` | `60` | Интервал проверки (сек). |
| `GROUP_TOLERANCE` / `XXX_TOLERANCE` | `20` | [Tolerance для url-test](https://wiki.metacubex.one/ru/config/proxy-groups/url-test/#tolerance) в мс. |
| `GROUP_STRATEGY` / `XXX_STRATEGY` | `consistent-hashing` | [Стратегия балансировки](https://wiki.metacubex.one/ru/config/proxy-groups/load-balance/#strategy). |

### Правила маршрутизации (на группу)

Каждая ENV ниже создаёт автоматическое [правило](https://wiki.metacubex.one/ru/config/rules) с таргетом на группу `XXX`. Именованные записи `XXX_GEOSITE/GEOIP/AS` собираются из репозитория [meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat). URL на `.mrs`, `.yaml` или `.yml` в `XXX_GEOSITE` или `XXX_GEOIP` создаёт отдельный HTTP rule-set.

| ENV | Описание |
|---|---|
| `XXX_GEOSITE` | Имена [geosite](https://github.com/MetaCubeX/meta-rules-dat/tree/meta/geo/geosite) или `http(s)` URL на `.mrs`, `.yaml` либо `.yml` через запятую. Для `.mrs` используется `behavior: domain`, для YAML — `behavior: classical`. Пример: `GEOBLOCK_GEOSITE=intel,https://example.com/domains.mrs`. |
| `XXX_GEOIP` | Имена [geoip](https://github.com/MetaCubeX/meta-rules-dat/tree/meta/geo/geoip) или `http(s)` URL на `.mrs`, `.yaml` либо `.yml` через запятую. Для `.mrs` используется `behavior: ipcidr`, для YAML — `behavior: classical`. Пример: `GEOBLOCK_GEOIP=netflix,https://example.com/mixed.yaml`. |
| `XXX_AS` | Номера [AS](https://github.com/MetaCubeX/meta-rules-dat/tree/meta/asn). Пример: `TELEGRAM_AS=AS62041,AS59930,AS62014,AS211157,AS44907`. |
| `XXX_DOMAIN` | Точные [DOMAIN](https://wiki.metacubex.one/ru/config/rules/#domain) совпадения. |
| `XXX_SUFFIX` | [DOMAIN-SUFFIX](https://wiki.metacubex.one/ru/config/rules/#domain-suffix) совпадения. |
| `XXX_KEYWORD` | [DOMAIN-KEYWORD](https://wiki.metacubex.one/ru/config/rules/#domain-keyword) совпадения. |
| `XXX_IPCIDR` | [IP-CIDR](https://wiki.metacubex.one/ru/config/rules/#ip-cidr-ip-cidr6) подсети. |
| `XXX_SRCIPCIDR` | [SRC-IP-CIDR](https://wiki.metacubex.one/ru/config/rules/#src-ip-cidr) — роутинг по источнику. Пример: `SOCKS_SRCIPCIDR=192.168.88.37/32,192.168.88.65/32`. |
| `XXX_DSCP` | Маркировка трафика группы [DSCP-меткой](https://wiki.metacubex.one/ru/config/rules/#dscp). Значение 0–63. Пример: `YOUTUBE_DSCP=10`. |
| `XXX_PRIORITY` | Позиция правил группы в списке `rules`. Меньше = раньше. Приоритеты общие с `RULESxx`. По умолчанию ≥1000. |

### Кастомные rule-set'ы

| ENV | Описание |
|---|---|
| `RULE_SETxx_BASE64` | `<base64>#<name>` — `<base64>` это base64-кодированный список формата [payload](https://wiki.metacubex.one/ru/config/rule-providers/#payload). Создаёт rule-set + группу `<name>` с приоритетом ≥2000. Конструктор в веб-панели *Rule-sets → Новый base64* собирает это за тебя. |
| `RULESxx` | Сырое [правило mihomo](https://wiki.metacubex.one/ru/config/rules/), где `xx` — приоритет. Пример: `RULES1=AND,((NETWORK,udp),(DST-PORT,443)),REJECT` дропает QUIC первым правилом. Несколько правил пишутся через `;` и идут в том порядке, в котором написаны. |

## 🛠 Установка через RouterOS

Сначала включите поддержку контейнеров (если ещё не включена):

```
/system/device-mode/print
/system/device-mode/update mode=advanced container=yes traffic-gen=yes
```

На подтверждение даётся ~5 минут — выключите/включите питание или кратковременно нажмите любую физическую кнопку на устройстве.

Затем вставьте сниппет ниже в терминал RouterOS:

```routeros
:global currentVersion [/system resource get version];
:global currentMinor [:pick $currentVersion ([:find $currentVersion "."] + 1) ([:find $currentVersion "."] + 3)];
:global r
:global statusPackage false
:global statusDeviceMode [/system/device-mode/get container]

:if ([:len [/ip firewall nat find where comment="GitHub_Fastly_fix_dstnat"]] = 0) do={/ip firewall nat add action=netmap chain=dstnat dst-address=185.199.108.0/22 to-addresses=185.199.109.0/24 comment="GitHub_Fastly_fix_dstnat"; :put "Add nat rule GitHub_Fastly_fix_dstnat"}
:if ([:len [/ip firewall nat find where comment="GitHub_Fastly_fix_output"]] = 0) do={/ip firewall nat add action=netmap chain=output dst-address=185.199.108.0/22 to-addresses=185.199.109.0/24 comment="GitHub_Fastly_fix_output"; :put "Add nat rule GitHub_Fastly_fix_output"}
:if ([:len [/ip firewall nat find where comment="GitHub_Fastly_133_to_154_dstnat"]] = 0) do={/ip firewall nat add action=dst-nat chain=dstnat dst-address=185.199.108.133 dst-port=443 protocol=tcp to-addresses=185.199.108.154 comment="GitHub_Fastly_133_to_154_dstnat" place-before=[/ip firewall nat find where comment="GitHub_Fastly_fix_dstnat"]; /ip firewall nat add action=dst-nat chain=dstnat dst-address=185.199.109.133 dst-port=443 protocol=tcp to-addresses=185.199.109.154 comment="GitHub_Fastly_133_to_154_dstnat" place-before=[/ip firewall nat find where comment="GitHub_Fastly_fix_dstnat"]; /ip firewall nat add action=dst-nat chain=dstnat dst-address=185.199.110.133 dst-port=443 protocol=tcp to-addresses=185.199.110.154 comment="GitHub_Fastly_133_to_154_dstnat" place-before=[/ip firewall nat find where comment="GitHub_Fastly_fix_dstnat"]; /ip firewall nat add action=dst-nat chain=dstnat dst-address=185.199.111.133 dst-port=443 protocol=tcp to-addresses=185.199.111.154 comment="GitHub_Fastly_133_to_154_dstnat" place-before=[/ip firewall nat find where comment="GitHub_Fastly_fix_dstnat"]; :put "Add nat rules GitHub_Fastly_133_to_154_dstnat"}
:if ([:len [/ip firewall nat find where comment="GitHub_Fastly_133_to_154_output"]] = 0) do={/ip firewall nat add action=dst-nat chain=output dst-address=185.199.108.133 dst-port=443 protocol=tcp to-addresses=185.199.108.154 comment="GitHub_Fastly_133_to_154_output" place-before=[/ip firewall nat find where comment="GitHub_Fastly_fix_output"]; /ip firewall nat add action=dst-nat chain=output dst-address=185.199.109.133 dst-port=443 protocol=tcp to-addresses=185.199.109.154 comment="GitHub_Fastly_133_to_154_output" place-before=[/ip firewall nat find where comment="GitHub_Fastly_fix_output"]; /ip firewall nat add action=dst-nat chain=output dst-address=185.199.110.133 dst-port=443 protocol=tcp to-addresses=185.199.110.154 comment="GitHub_Fastly_133_to_154_output" place-before=[/ip firewall nat find where comment="GitHub_Fastly_fix_output"]; /ip firewall nat add action=dst-nat chain=output dst-address=185.199.111.133 dst-port=443 protocol=tcp to-addresses=185.199.111.154 comment="GitHub_Fastly_133_to_154_output" place-before=[/ip firewall nat find where comment="GitHub_Fastly_fix_output"]; :put "Add nat rules GitHub_Fastly_133_to_154_output"}

:if ([:len [/system/package/find name=container available=no disabled=no]] >0) do={
:set statusPackage true
} else={
:put "Please check the installation of the container package"
}
:if ($statusDeviceMode=false) do={
:put "Please check /system/device-mode/print container enable"
}
:if ($currentMinor >= 20) do={
:put "Current version RouterOS 7.$currentMinor"
:set r [/tool fetch url=https://raw.githubusercontent.com/Medium1992/mihomo-proxy-ros/refs/heads/main/installer/main.rsc mode=https output=user as-value]
}
:if ($currentMinor < 20) do={
:put "Current version RouterOS $currentVersion"
:put "Update to at least version RouterOS 7.20"
}

:if (($r->"status")="finished" and $statusPackage=true and $statusDeviceMode=true) do={
:global content ($r->"data")
:if ([:len $content] > 0) do={
:global s [:parse $content]
:log warning "script loading completed and started"
:put "script loading completed and started"
$s
/system/script/environment/remove [find where ]
}
}
```

В процессе скрипт спросит:

- что сделать: `1) install`, `2) remove`, `3) quit`
- одну прокси-ссылку (`vless://`, `vmess://`, `ss://`, `trojan://`)
- опционально — ссылку на подписку (`http(s)://...`)
- добавлять ли группу `Apple` (`yes` / `no`): домены и адреса Apple пойдут в прокси и в mihomo (`APPLE_GEOSITE`, `APPLE_GEOIP`), и на роутере (DNS FWD и address-list)

…и сам настроит конфиг роутера, mangle + маршрутизацию, установку контейнера и стартовый пул доменов.

### Удаление

Запустите тот же сниппет установки и выберите `2) remove`. Раскатка спросит подтверждение и уберёт всё, что добавили раскатка и её скрипты обновления: контейнер, его env и маунты, veth, маршруты и таблицу маршрутизации, правила mangle, записи DNS FWD, адрес-листы, скрипты и расписания. Папки с вашими конфигами удалит только после отдельного вопроса. Общие настройки роутера (IPv6, настройки DNS и NTP, DoH-форвардеры) остаются как есть.

После установки тонкая донастройка — либо через **веб-панель на `:80`**, либо через вспомогательные репозитории:

- [DNS_FWD](https://github.com/Medium1992/MikroTik_DNS_FWD) — управление DNS forwarding
- [IPList](https://github.com/Medium1992/MikroTik_IPlist) — IP-листы

## 🧱 Образ для armv5

Образы `amd64`, `arm64` и `arm/v7` собираются на `alpine:latest`. Для `arm/v5` Alpine нет, поэтому там используется `rootfs.tar`, собранный Buildroot (musl, ARMv5TEJ). В нём тот же набор, что ставится в Alpine: busybox с `httpd` как у busybox-extras (CGI, basic auth, MD5), `jq` с регулярками, OpenSSL, сертификаты, tzdata, iproute2, iptables-legacy. Пересборка, около получаса:

```sh
docker build -f buildroot/Dockerfile --output type=local,dest=. buildroot
```

## 🐳 Docker Compose

Готовый пример — в [`docker-compose.yml`](./docker-compose.yml).

## 🤝 Контрибьютинг

PR приветствуются — сначала прочитайте [Кодекс поведения](./CODE_OF_CONDUCT.md) и [CONTRIBUTING.md](./CONTRIBUTING.md).

## 🔐 Безопасность

Сообщайте о чувствительных вопросах по [SECURITY.md](./SECURITY.md).

## 💖 Поддержка проекта

Если проект сэкономил вам время с настройкой микротика и скриптами:

- **USDT (TRC20):** `TWDDYD1nk5JnG6FxvEu2fyFqMCY9PcdEsJ`
- **USDT (Polygon PoS):** `0xa4f2d9035e8bacf4cdff27904f03ecc5479f7e17`
