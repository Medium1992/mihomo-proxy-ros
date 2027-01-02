[English](/README.md) | [Русский](/README_RU.md) · [Telegram](https://t.me/+96HVPF3Ww6o3YTNi) · [Code of Conduct](./CODE_OF_CONDUCT.md)

# mihomo-proxy-ros

> Multi-arch Docker container for **MikroTik RouterOS**: [mihomo](https://github.com/metacubex/mihomo) + [byedpi](https://github.com/hufrea/byedpi) + [zapret](https://github.com/bol-van/zapret) + [zapret2](https://github.com/bol-van/zapret2), fully ENV-driven, with a built-in sh-only WebUI that generates ready-to-paste RouterOS commands.

[![GitHub release](https://img.shields.io/github/v/release/Medium1992/mihomo-proxy-ros?label=release)](https://github.com/Medium1992/mihomo-proxy-ros/releases)
[![Docker Pulls](https://img.shields.io/docker/pulls/medium1992/mihomo-proxy-ros?logo=docker&label=docker%20pulls)](https://hub.docker.com/r/medium1992/mihomo-proxy-ros)
[![Docker Image Size](https://img.shields.io/docker/image-size/medium1992/mihomo-proxy-ros/latest?logo=docker&label=image%20size)](https://hub.docker.com/r/medium1992/mihomo-proxy-ros)
[![License](https://img.shields.io/github/license/Medium1992/mihomo-proxy-ros)](./LICENSE)
![Platforms](https://img.shields.io/badge/arch-amd64%20%7C%20arm64%20%7C%20armv7%20%7C%20armv5-blue)
[![Telegram](https://img.shields.io/badge/Telegram-group-blue?logo=telegram)](https://t.me/+96HVPF3Ww6o3YTNi)

## ✨ Features

- 🌍 **Multi-arch**: ARM, ARM64, AMD64v1/v2/v3 (the `latest` tag bundles ARM, ARM64, AMD64v3 — for v1/v2 pull the dedicated tag)
- 🪶 **Image flavours**: the regular one (`latest`, `alpha`, `<version>`) is built without gVisor and is about 9 MiB lighter; the `-gvisor` suffix (`latest-gvisor`, `alpha-gvisor`, `amd64v1-gvisor`, `<version>-gvisor` …) is only needed for the Tailscale outbound
- 📦 **Compressed images** for routers short on storage (hAP ax² and the like): `-upx` and `-upx-gvisor` (`latest-upx`, `alpha-upx`, `<version>-upx`, `latest-upx-gvisor`, `amd64v1-upx` …). The core is packed with UPX and takes about 12 MiB on disk instead of 50 (15–17 on AMD64). In exchange it needs roughly 30 MiB more RAM and starts slower, because it unpacks on every launch. Update these images as a whole: a core update from the panel downloads the regular, uncompressed core without gVisor
- 🖥 **Built-in WebUI** on port `80` — visual ENV editor, YAML validator, AWG/proxy/rule-set file managers, generates MikroTik terminal commands
- 🔐 **DPI bypass** via [ByeDPI](https://github.com/hufrea/byedpi), [Zapret/nfqws](https://github.com/bol-van/zapret), [Zapret2/nfqws2](https://github.com/bol-van/zapret2) (nfqws/nfqws2 — amd64/arm64 only)
- 🧩 **Flexible routing** by domain / IP / GeoSite / GeoIP / ASN, all controlled via ENV
- 🛡 Multiple proxy links and **subscriptions** (including [RemnaWave](https://docs.rw/docs/features/hwid-device-limit) with HWID)
- 🚀 **WireGuard / AmneziaWG, OpenVPN and TrustTunnel** integration through mounted configuration folders
- 📦 Single-step **automated install** via MikroTik terminal snippet
- 🛠 Multiple VETH interfaces appear as outbound proxies → mangle in RouterOS to send traffic where you want

> Tested with **RouterOS 7.20+**. Requires the `container` package and `device-mode container=yes`. The installer ([installer/main.rsc](installer/main.rsc)) picks its parts for the RouterOS version; on 7.24+ it creates the container with `privileged=yes`.

## ⚡ Quickstart

1. **Enable container support** on RouterOS:
   ```
   /system/device-mode/print
   /system/device-mode/update mode=advanced container=yes traffic-gen=yes
   ```
   You have ~5 minutes to confirm via power-cycle or physical button.

2. **Paste the install snippet** into RouterOS terminal — see [§ RouterOS install](#-routeros-install) below.

3. **Open the WebUI**: `http://<container-ip>:80/`
   Configure ENVs visually, click *MikroTik commands* → copy → paste back into RouterOS terminal.

4. **Or use mihomo's panel**: `http://<container-ip>:9090/` (UI from `EXTERNAL_UI_URL`).

## 🖥 WebUI

**`http://<container-ip>:80/`** — local management panel served by busybox httpd from the container itself.

> [!IMPORTANT]
> The panel is protected by HTTP basic auth. **The default is `admin` / `admin` — change it.**
> Go to *Tools → Web UI password*, type a new password and get the md5 hash plus ready-made
> RouterOS commands. The plaintext password is never stored — only the hash goes into
> `BASIC_AUTH_HASH`. Locked out? Remove the `BASIC_AUTH_HASH` env and restart the container
> to fall back to `admin`.

**How the panel is laid out.** The menu follows the order in which the container is set up: where traffic leaves (proxy providers, DPI bypass), what goes where (groups, rules and sites, rule sets), core and port settings, and a final YAML check. The **Overview** shows three steps from an empty container to working routing, plus an "Add a site" card: paste a site, an IP or a subnet, pick a group, a provider or `DIRECT`/`REJECT`, and the panel writes the right variable for you. Every edit is a draft: the number of unsent changes is shown on the **"MikroTik commands"** button, and its screen first lists in plain words what will change on the router (secrets hidden) and only then the terminal commands.

**Files and variables behave differently.** The container reads variables once at start, so every edit in the panel stays a draft until the commands are pasted and the container restarts. Files — rule sets, AWG, proxies_mount, TrustTunnel, OpenVPN, `/zapret-fakebin`, `/zapret-lists` — are written to disk immediately, and the panel shows them as they are on disk. The core, zapret and nfqws still read them only at start, though: a file added, changed or deleted after start is marked "after restart", and the commands screen reminds you a restart is needed even when no variable changed. Name rule sets in Latin characters: the entrypoint keeps only `A–Z a–z 0–9 _ -` in the name and skips a set whose name ends up empty — the panel warns about this before saving.

ENV values are not stored in browser localStorage — draft edits live on the server
(`/dev/shm/mihomo-ui/draft.json`, tmpfs), so a fresh browser with no cache and no cookies opens the
panel in its current state and no secrets are left on disk.

`WEB_MASK_SECRETS=true` additionally hides `LINK*`, `SUB_LINK*`, `SUB_LINK*_HEADERS`, `SOCKS*`,
`MIXED_IN_USER*` and `UI_SECRET` values in the HTML: the field shows a placeholder and the real
value is fetched on demand via a reveal button. Off by default — the panel exists to edit them.

<p align="center">
  <img src="docs/screenshots/webui-1.png" width="800" alt="WebUI — overview">
</p>

<details>
<summary>📸 More screenshots</summary>

<p align="center">
  <img src="docs/screenshots/webui-2.png" width="800" alt="WebUI — proxy providers"><br><br>
  <img src="docs/screenshots/webui-3.png" width="800" alt="WebUI — proxy groups"><br><br>
  <img src="docs/screenshots/webui-4.png" width="800" alt="WebUI — DPI / zapret files"><br><br>
  <img src="docs/screenshots/webui-5.png" width="800" alt="WebUI — YAML / rule-sets">
</p>

</details>


It **does not modify** the running container directly. Instead it:

- shows every ENV that `entrypoint.sh` understands, grouped into logical pages (Core, Providers, DPI, Groups, Rules, Rule-sets, YAML, Tools)
- tracks edits locally in `localStorage` against the original values
- generates the exact `/container/envs/add|set|remove` commands you need to paste into RouterOS terminal, plus the final `/container/stop`+`start` to apply

What's also in there:

- **Proxy YAML editor** with templates for VLESS, VMess, Trojan, Shadowsocks, SSR, Snell, AnyTLS, NaiveProxy, Sudoku, Mieru, WireGuard / AmneziaWG, Hysteria, Hysteria2, TUIC, ShadowQUIC, MASQUE, Tailscale, ZeroTier, EasyTier, TrustTunnel, OpenVPN, GOST Relay, SSH, HTTP and SOCKS5 — *"Load template"* fills the textarea. Tailscale only works in the `-gvisor` image. NaiveProxy and Sudoku v2 need the `alpha` image or a mihomo release newer than v1.19.35
- **Live `mihomo -t` validation** of proxy YAMLs before save, plus uniqueness check of `name:` field across all providers
- **AWG editor** with full `[Interface]/[Peer]/[Mihomo]` template covering every key the parser understands
- **DPI files manager** — upload `.bin` fakes to `/zapret-fakebin/`, edit text lists in `/zapret-lists/`, with filter
- **Rule-set builder** — paste a payload-format list, get a `RULE_SETxx_BASE64` ENV ready

All runtime artifacts (generated config, provider YAMLs, pre-rendered HTML) live in `/dev/shm` — **zero flash wear**.

## 📁 Mount points

| Path in container | Purpose | Format |
|---|---|---|
| `/root/.config/mihomo/awg/` | WireGuard / AmneziaWG configs → become proxy-providers | `*.conf` |
| `/root/.config/mihomo/openvpn/` | OpenVPN configs → become proxy-providers | `*.ovpn` / `*.conf` |
| `/root/.config/mihomo/trusttunnel/` | TrustTunnel configs → become proxy-providers | `*.toml` |
| `/root/.config/mihomo/proxies_mount/` | Custom proxy-providers in mihomo native YAML | `*.yaml` / `*.yml` |
| `/root/.config/mihomo/rule_set_list/` | Custom rule-set lists in [payload](https://wiki.metacubex.one/en/config/rule-providers/#payload) format | `*.txt` (filename = group name) |
| `/zapret-fakebin/` | Binary fake-packets used by `nfqws --dpi-desync-fake-*` | `*.bin` |
| `/zapret-lists/` | Text domain / IP lists for nfqws lua scripts | `*.txt` |

A provider is named after its file. Spaces, commas and quotes in the name become `_`: `NL 1.conf` is `NL_1` in `*_USE`. A name already taken gets a number (`NL_2`); the names the config gives itself are taken too: `LINK*`, `SUB_LINK*`, `SOCKS*`, the DPI ones, the interfaces, `REJECT`, `config`. The container's log tells of the change, and the panel knows the final names. A group from `rule_set_list` is named with Latin letters, digits, `_` and `-`; a file with none of these in its name is skipped.

You can also attach **multiple VETH interfaces** to the container — they show up as direct outbounds in mihomo, route to whichever you want via mangle in RouterOS. Inbound traffic to the container must enter via the **first VETH** only.

## 🧑‍🍳 A few examples

### YouTube via a single VLESS link
```yaml
LINK1: "vless://uuid@server:443?type=tcp&security=reality&pbk=...#myvless"
GROUP: "youtube"
YOUTUBE_USE: "LINK1"
YOUTUBE_GEOSITE: "youtube"
```

### Telegram via AmneziaWG (config dropped into `/root/.config/mihomo/awg/tunnel1.conf`)
```yaml
GROUP: "telegram"
TELEGRAM_USE: "tunnel1"
TELEGRAM_GEOSITE: "telegram"
TELEGRAM_GEOIP: "telegram"
TELEGRAM_AS: "AS62041,AS59930,AS62014,AS211157,AS44907"
```

### Discord + Google via ByeDPI strategy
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

### Route a specific LAN subnet via SOCKS5
```yaml
SOCKS1: "server=192.168.88.10#port=1080#username=user#password=pass"
GROUP: "lan_socks"
LAN_SOCKS_USE: "SOCKS1"
LAN_SOCKS_SRCIPCIDR: "192.168.88.0/24"
```

## ⚙️ Environment variables

### Core

| ENV | Default | Description |
|---|---|---|
| `TPROXY` | `true` | On RoS ≥ 7.21 with `arm64`/`amd64`, the container uses **NFTables**. `true` → TProxy in (TCP+UDP); `false` → Redirect (TCP) + TUN (UDP), and so without the `nft_tproxy` module in the kernel. |
| `DNS_MODE` | `fake-ip` | DNS [enhanced-mode](https://wiki.metacubex.one/en/config/dns/#enhanced-mode). |
| `NAMESERVER_POLICY` | — | Per-domain DNS resolver routing. Format: `domain1#dns1,domain2#dns2`. [Docs](https://wiki.metacubex.one/en/config/dns/#nameserver-policy). |
| `SNIFFER` | `true` | [Domain sniffer](https://wiki.metacubex.one/en/config/sniff) for domain-based rules when not resolved by mihomo. Exclusions live in the [Sniffer](#sniffer) section. |
| `FAKE_IP_RANGE` | `198.18.0.0/15` | [fake-ip pool](https://wiki.metacubex.one/en/config/dns/#fake-ip-range). |
| `FAKE_IP_TTL` | `1` | [fake-ip cache TTL](https://wiki.metacubex.one/en/config/dns/#fake-ip-ttl) (seconds). |
| `FAKE_IP_FILTERxx` | — | Rules list for DNS server in `rule` mode. Besides domain rules it accepts `SRC-IP-CIDR` — see [Real IPs for selected clients](#real-ips-for-selected-clients). |
| `UDP_NAT` | `fullcone` | Ports of direct UDP flows: `fullcone`, `portRestricted` or `auto`, see [Shared ports for direct UDP](#shared-ports-for-direct-udp). |

### Real IPs for selected clients

In `fake-ip` mode the container normally hands every client an address from `FAKE_IP_RANGE`. Sometimes that gets in the way: a device on the LAN needs real IPs, and the usual workaround is a second container running a clean DNS. This build of the core solves it with a single rule — `FAKE_IP_FILTERxx` accepts the `SRC-IP-CIDR` type:

```
FAKE_IP_FILTER1=SRC-IP-CIDR,192.168.88.10/32,real-ip
FAKE_IP_FILTER2=SRC-IP-CIDR,10.10.0.0/16,real-ip
```

Such a client only needs the container's address as its DNS: names are still resolved through mihomo with every `NAMESERVER_POLICY` rule applied, but the answers carry real addresses. Rules are matched top to bottom and the container always appends `MATCH,fake-ip` last, so every other client behaves as before.

What to expect:

- the rule applies only to queries that reach the container's DNS from outside; internal ones (TUN hijack, resolving the proxies' own domains) take the old path and keep fake-ip;
- routing for that client then relies on IP rules, while domain rules still match thanks to the sniffer — it is on by default together with `SNIFFER_OVERRIDE_DESTINATION`;
- this is a patch in our build: upstream [rejected](https://github.com/MetaCubeX/mihomo/pull/2894) the feature, so a config with `SRC-IP-CIDR` in `fake-ip-filter` will not start on official mihomo. The patch lives in [`core_patches/fakeip_src`](core_patches/fakeip_src) and is switched off with the build arg `FAKEIP_SRC_RULES=0`.

### UDP routes

One UDP socket of an application often talks to many addresses: calls, torrents, games, VPNs. Stock mihomo matches the rules for the socket's first packet only and sends every later address the same way. If the first one matched `DIRECT`, the others went directly too and saw your real IP, even where the rules sent them through a proxy; `REJECT` did not work either.

Our build matches the rules for every new address. Addresses the rules send to the same group or proxy share a flow with one external port, so full cone holds among them. The others get a flow of their own, which the panel shows as a separate line.

- Addresses on different sides of a rule see different external IPs and ports. If the STUN server goes through a proxy and the other party matched `DIRECT`, a direct call may fail and fall back to a relay.
- After a change of the rules new addresses go by the new ones, while known addresses stay in their flow until it ends.

The code is in [`core_patches/udp_routes`](core_patches/udp_routes). To build the image without it, pass `UDP_ROUTES=0`.

### Shared ports for direct UDP

By default every direct UDP flow takes a local port of its own, and anyone may answer it (full cone). The `UDP_NAT` variable lets flows share ports the way Linux NAT does: 200 flows to 80 addresses need about fifteen ports instead of 200.

| `UDP_NAT` | Ports | Whom a flow hears |
|---|---|---|
| `fullcone` or unset | one for each flow | anyone |
| `portRestricted` | shared | only those it sent to |
| `auto` | its own if the flow opened with a STUN request (calls, P2P), shared otherwise | as the mode |

- It applies to `DIRECT` and other proxies of type `direct` only. What goes through a proxy, and mihomo's own requests, do not change.
- Flows that start with DNS or NTP (ports 53 and 123) always get a random port of their own: a shared port is predictable, which would make replies easier to forge.
- P2P applications (torrents, calls, some games) work worse with `portRestricted`. With `auto`, only those that do not open with STUN, such as torrents, do.
- When a flow ends, its port stays taken for that address a while longer, so that a late reply does not reach another flow: 30 seconds, or 180 for flows that had replies. The values come from the system's `nf_conntrack_udp_timeout` and `nf_conntrack_udp_timeout_stream`, or from `UDP_NAT_TIMEOUT` and `UDP_NAT_STREAM_TIMEOUT` (in seconds).

The code is in [`core_patches/udp_nat`](core_patches/udp_nat).

### DNS servers

Three server lists inside the `dns` block are configurable, items separated by commas. The defaults reproduce exactly what the container used to hardcode, so an unset — or cleared — variable changes nothing: the container falls back to the built-in list. The rest of the `dns` block stays as it was. The web panel edits the lists under **Core and DNS → DNS**.

| ENV | Default | Description |
|---|---|---|
| `DNS_DEFAULT_NAMESERVER` | `8.8.8.8,9.9.9.9,1.1.1.1` | [default-nameserver](https://wiki.metacubex.one/en/config/dns/#default-nameserver): plain DNS used to resolve the DoH/DoT servers and the proxies themselves. Pure IPs only — mihomo rejects domains here. |
| `DNS_NAMESERVER` | three DoH: Google, Quad9, Cloudflare | [nameserver](https://wiki.metacubex.one/en/config/dns/#nameserver): main servers for queries not matched by `NAMESERVER_POLICY`. |
| `DNS_PROXY_SERVER_NAMESERVER` | the same three DoH + `common.dot.dns.yandex.net` | [proxy-server-nameserver](https://wiki.metacubex.one/en/config/dns/#proxy-server-nameserver): resolves the proxy servers’ own domains. |

`DNS_DEFAULT_NAMESERVER` and `DNS_NAMESERVER` also build `DNS_ruleset` — the rule set that sends traffic aimed at DNS servers into the `DNS` group. Domains land there as `DOMAIN,...`, literal addresses as `IP-CIDR,.../32,no-resolve`; the scheme, port and everything after `#` are stripped, and `system`, `dhcp://` and `rcode://` are skipped. `DNS_PROXY_SERVER_NAMESERVER` is not included: mihomo handles those queries outside the routing rules.

### Sniffer

The sniffer extracts the domain from the TLS/QUIC/HTTP handshake, so domain rules also apply to clients that resolve names outside the container. `SNIFFER_OVERRIDE_DESTINATION` is on by default: the core replaces the destination address with the sniffed domain and reconnects using it. That fixes routing, but breaks cases where the SNI does not match the real destination — put those addresses and domains into the three exclusion lists. Items are comma-separated; an empty variable means "no exclusions". In the web panel this is the **Core & DNS → Sniffer** tab.

| ENV | Default | Description |
|---|---|---|
| `SNIFFER_OVERRIDE_DESTINATION` | `true` | [override-destination](https://wiki.metacubex.one/en/config/sniff/#override-destination): replace the destination with the sniffed domain. One value shared by QUIC, TLS and HTTP. |
| `SNIFFER_SKIP_SRC_ADDRESS` | — | [skip-src-address](https://wiki.metacubex.one/en/config/sniff/#skip-src-address): clients whose traffic is not sniffed. |
| `SNIFFER_SKIP_DST_ADDRESS` | — | [skip-dst-address](https://wiki.metacubex.one/en/config/sniff/#skip-dst-address): destination addresses that are not sniffed. |
| `SNIFFER_SKIP_DOMAIN` | — | [skip-domain](https://wiki.metacubex.one/en/config/sniff/#skip-domain): sniffed domains to ignore. |

What the lists accept:

- address lists (`SNIFFER_SKIP_SRC_ADDRESS`, `SNIFFER_SKIP_DST_ADDRESS`) — CIDR (`192.168.88.10/32`, `10.0.0.0/8`), `geoip:CODE` and `rule-set:NAME`;
- the domain list (`SNIFFER_SKIP_DOMAIN`) — domains with wildcards (`+.example.com`, `*.example.com`), `geosite:NAME` and `rule-set:NAME`.

A rule-set name is a provider name from `rule-providers` of the generated config, visible on the **YAML** page of the web panel. Address lists need a set with behavior `ipcidr` (`domain` fails at startup, `classical` contributes only its ip rules); the domain list needs `domain` or `classical`. An unknown name prevents the core from starting, and `geoip:`/`geosite:` make the container download geo databases — noticeable on the router's 128 MB flash.

Example: `SNIFFER_SKIP_SRC_ADDRESS=192.168.88.10/32,10.10.0.0/16` and `SNIFFER_SKIP_DOMAIN=*.apple.com,+.icloud.com`.

### Logs & UI

| ENV | Default | Description |
|---|---|---|
| `LOG_LEVEL` | `error` | mihomo log level: `silent`/`error`/`warning`/`info`/`debug`. [Docs](https://wiki.metacubex.one/en/config/general/#_5). |
| `EXTERNAL_UI_URL` | [MetaCube zip](https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip) | Source zip for the panel served on `:9090`. [Docs](https://wiki.metacubex.one/en/config/general/#url). |
| `UI_SECRET` | — | Secret for the external controller (port `9090`). Empty = no auth (LAN-only setups). |
| `KEEP_ALIVE_IDLE` | — | mihomo `keep-alive-idle`: seconds a TCP connection idles before the first keep-alive probe. Empty = mihomo's 15 s (Xray uses 45 s). [Docs](https://wiki.metacubex.one/en/config/general/). |
| `KEEP_ALIVE_INTERVAL` | — | mihomo `keep-alive-interval`: seconds between keep-alive probes; the connection is dropped after 9 unanswered. Empty = 15 s (Xray uses 45 s). |

The «Mihomo dashboard» button carries the controller address and the secret in the link itself; MetaCubeXD, Zashboard and Yacd-meta all connect from it. On top of that the container writes the address into MetaCubeXD's `ui/config.js` (`defaultBackendURL: location.origin`) once the core is up, which covers opening `:9090/ui/` directly instead of using the button. The secret cannot travel that way -- only the link carries it.

### Web UI on `:80`

| ENV | Default | Description |
|---|---|---|
| `BASIC_AUTH_USER` | `admin` | Basic auth login for the web UI. Leaving both this and `BASIC_AUTH_HASH` empty disables auth. |
| `BASIC_AUTH_HASH` | hash of `admin` | md5 hash of the password (`$1$salt$hash`). Generate it in *Tools → Web UI password*; the plaintext password is never stored in env. |
| `WEB_MASK_SECRETS` | `false` | Hide `LINK*`/`SUB_LINK*`/`SOCKS*`/`MIXED_IN_USER*`/`UI_SECRET` values in the panel HTML behind a reveal button. Off by default. |
| `WEB_CSRF` | `on` | `Referer` check on state-changing CGI requests. Set to `off` if you call the panel endpoints from your own scripts. |
| `ALLOW_PRIVATE_FETCH` | `false` | Let `http-fetch` / `xray2mihomo-sub` reach loopback and private subnets (e.g. a subscription hosted on your own NAS). |
| `WEB_API_PORT` | `81` | Port of the helper listener bound to `127.0.0.1` that serves `xray2mihomo-sub` — mihomo fetches it from `SUB_LINK*`, so it carries no password. Not reachable from the LAN. `0` disables it. |

#### Subscription converter in `SUB_LINK*`

The link from *Tools → xray2mihomo* can go straight into `SUB_LINK*`:

```
SUB_LINK1=http://127.0.0.1:81/cgi-bin/xray2mihomo-sub?sub=https://provider.example/sub&format=uri
```

**A subscription that "only works in Happ or INCY".** Such providers check that the request comes from their app and compare the whole set of headers — `User-Agent`, `x-hwid`, `x-device-os`, `x-ver-os`, `x-device-model` and others. `User-Agent` alone is not enough: without the full set the mihomo log shows `[Provider] SUB_LINKxx pull error: 422`. To see what your phone sends, open [webhook.site](https://webhook.site/), add the address it gives you to Happ as a subscription, refresh it, and copy the headers from the captured request into the tool's header editor one to one, except transport ones (`Host`, `Connection`, `Accept-Encoding`). Headers are baked into the ready link, so copy the link into `SUB_LINK*` only **after** filling them in. Keep the webhook.site address private — it shows your `x-hwid`.

The converter copies the provider's `subscription-userinfo` header into its own response — the mihomo dashboard shows the traffic counters and the expiry date from it. That is the only header the core reads.

#### Encrypted Happ links in `SUB_LINK*`

`SUB_LINKxx` accepts `happ://crypt…happ://crypt5` directly:

```
SUB_LINK1=happ://crypt5/fzvdpvKZ85Qn2aSN…
SUB_LINK1_HEADERS=x-hwid=ABC-123#user-agent=Happ/3.22.1
```

The container decrypts the link at startup (`www/lib/happ.sh`, openssl), recovers the real
subscription URL and — since Happ serves Xray JSON — routes it through the local converter
(`format=uri`, the shape mihomo parses most reliably). Headers from `SUB_LINKxx_HEADERS` are forwarded upstream by the converter rather
than sent by mihomo, so HWID and user-agent still reach the provider. Use `SUB_LINKxx_CONVERT`
to override the behaviour.

Decryption keys come from `www/assets/happ.js` — the same file the panel uses
(*Tools → Happ crypto*). When Happ ships a new key you will see
`unknown crypt5 marker: …` in the log, which means the `HAPP1..HAPP4` secrets need refreshing.

Port `81` exists only on the container's loopback and is not password-protected — otherwise mihomo,
which refreshes the provider on `interval`, would get a 401 from the panel on `:80`. That webroot
holds a **single** CGI, the converter; nothing that reads or writes files is exposed there.
Configs still pointing at port 80 are rewritten to `:81` automatically at startup (the env value is
left untouched — only the generated `config.yaml` is adjusted).

### Interfaces (VETH)

| ENV | Default | Description |
|---|---|---|
| `<iface>_GATEWAY` | network + 1 | Overrides the interface gateway. The address must belong to the interface subnet — otherwise it is ignored (with a log line) and the derived one is used, so connectivity is never lost. By default it is guessed as "network address + 1" (`192.168.5.0/24` → `192.168.5.1`); if the real gateway differs, that interface does not work as an outbound. |
| `<iface>_GATEWAY1`, `_GATEWAY2`, … | — | `ip#name`. Each one adds a separate outbound to mihomo under that name: its own fwmark, its own routing table (600+), traffic leaves via the given gateway on the same interface. Without `#name` the outbound is called `<iface>_GATEWAYn`. An address outside the interface subnet is rejected. |

The env name matches the interface name; both the exact case and an uppercased form with special characters replaced are accepted — `eth1_GATEWAY` and `ETH1_GATEWAY` both work for `eth1`, `VETH_LAN_GATEWAY` for `veth-lan`.

This is how a neighbouring container becomes an outbound: run it in the same subnet, point a gateway at its address, and a button with your chosen name shows up in mihomo.

```
ETH1_GATEWAY=192.168.5.254
ETH1_GATEWAY1=192.168.5.10#neighbour-vpn
ETH1_GATEWAY2=192.168.5.11#neighbour-tor
```

Special characters in the name (space, comma, colon, quotes, slashes) are replaced with `_` — the name ends up as a YAML key, a filename, and inside comma-separated `GROUP_USE` lists.

### Health-check

| ENV | Default | Description |
|---|---|---|
| `HEALTHCHECK_PROVIDER` | `true` | `true` → providers check their proxies with `HEALTHCHECK_*`, and groups take the results for the URL of their first provider. `false` → checks use `GROUP_URL`/`XXX_URL`/etc. (per-group): mihomo registers a group's URL and interval with its providers but takes the timeout and `lazy` from the provider, so providers get `HEALTHCHECK_TIMEOUT` and `lazy: false` in this mode too. |
| `HEALTHCHECK_TIMEOUT` | `5000` | Timeout of one test (ms), for providers and groups, in both modes. The 1500 used before is too little for XHTTP with REALITY on a slow link. |
| `HEALTHCHECK_URL` | `https://www.gstatic.com/generate_204` | [Default URL](https://wiki.metacubex.one/en/config/proxy-providers/#health-checkurl). |
| `HEALTHCHECK_URL_STATUS` | `204` | [Expected status](https://wiki.metacubex.one/en/config/proxy-groups/#expected-status). |
| `HEALTHCHECK_INTERVAL` | `120` | Interval (seconds). [Docs](https://wiki.metacubex.one/en/config/proxy-providers/#health-checkinterval). |
| `HEALTHCHECK_URL_BYEDPI` | `https://www.facebook.com` | URL for `BYEDPI` provider. |
| `HEALTHCHECK_URL_STATUS_BYEDPI` | `200` | Expected status for `BYEDPI` provider. |
| `HEALTHCHECK_URL_ZAPRET` | `https://www.facebook.com` | URL for all `ZAPRET`/`ZAPRET2` providers. |
| `HEALTHCHECK_URL_STATUS_ZAPRET` | `200` | Expected status for `ZAPRET`/`ZAPRET2` providers. |

### DPI engines

| ENV | Default | Description |
|---|---|---|
| `BYEDPI_CMDxx` | — | [ByeDPI](https://github.com/hufrea/byedpi) strategy. `BYEDPI_CMD` → outbound `BYEDPI`; `BYEDPI_CMD1` → `BYEDPI_1`; etc. Pick strategies with [byedpi-orchestrator](https://hub.docker.com/r/vindibona/byedpi-orchestrator). |
| `ZAPRET_CMDxx` | — | [Zapret/nfqws](https://github.com/bol-van/zapret) strategy. Append `#NAME` at the end of the value to name the proxy in the mihomo dashboard (`ZAPRET_2` becomes `ZAPRET_2_NAME`); the proxy provider keeps its name and the label never reaches the nfqws command line. The same applies to `ZAPRET2_CMDxx` and `BYEDPI_CMDxx`. Bundled fakes in `/zapret-fakebin/` (e.g. `quic_initial_www_google_com.bin`) and lists in `/zapret-lists/` (`ipset-all.txt`, `list-general.txt`, etc.). |
| `ZAPRET2_CMDxx` | — | [Zapret2/nfqws2](https://github.com/bol-van/zapret2) strategy. |
| `ZAPRET2_WG_CMD` | *(default with `quic_initial_vk_com` blob)* | Dedicated nfqws2 strategy for WireGuard handshake routing. |
| `ZAPRET_PACKETSxx` | `12` | Number of first packets routed through the nfqws queue. `xx` overrides per-provider. Non-positive values = unlimited (always queued). |
| `ZAPRET2_PACKETSxx` | `12` | Same for nfqws2. |

### Proxy providers

In the web panel a provider row shows only the link itself: for a subscription the other twelve variables (interval, filters, name prefixes, converter, headers) live under "configure subscription", and the collapsed header says how many of them are set. `LINKxx_AMNEZIA_COUNTRY` appears only for `vpn://` links. The `SOCKS*` tab shows up only when such variables already exist — new SOCKS proxies are written as a `socks5://` link in `LINKxx`.

| ENV | Default | Description |
|---|---|---|
| `LINK0`, `LINK1`, … | — | Single proxy URL: `vless://`, `vmess://`, `ss://`, `trojan://`, `vpn://`. Each creates a [proxy-provider](https://wiki.metacubex.one/en/config/proxy-providers). |
| `SUB_LINK0`, `SUB_LINK1`, … | — | Subscription URL (`http(s)://...`). One [proxy-provider](https://wiki.metacubex.one/en/config/proxy-providers) per sub, supports per-sub HWID via headers. |
| `SUB_LINKxx_PROXY` | `DIRECT` | Which [proxy](https://wiki.metacubex.one/en/config/proxy-providers/#proxy) is used to fetch the subscription. Example: `SUB_LINK1_PROXY=proxies1`. |
| `SUB_LINKxx_HEADERS` | — | Custom [HTTP headers](https://wiki.metacubex.one/en/config/proxy-providers/#header) for the sub request. Format: `key1=val1#key2=val2`. HWID example: `x-hwid=...#x-device-os=...#x-ver-os=...#x-device-model=...#user-agent=...`. |
| `SUB_LINK_INTERVAL` | `3600` | Default [refresh interval](https://wiki.metacubex.one/en/config/proxy-providers/#interval) (s) for all subs. |
| `SUB_LINKxx_INTERVAL` | inherits `SUB_LINK_INTERVAL` | Override interval per sub. |
| `SUB_LINKxx_FILTER` | — | Provider-level [filter](https://wiki.metacubex.one/en/config/proxy-providers/#filter) regex — keep only nodes whose name matches. Multiple patterns separated by `\|`. |
| `SUB_LINKxx_EXCLUDE_FILTER` | — | Provider-level [exclude-filter](https://wiki.metacubex.one/en/config/proxy-providers/#exclude-filter) regex. |
| `SUB_LINKxx_EXCLUDE_TYPE` | — | Provider-level [exclude-type](https://wiki.metacubex.one/en/config/proxy-providers/#exclude-type) — list of node `type` values as written in YAML (`ss`, `vless`, `naive`…, case-insensitive) via `\|`. Example: `vmess\|direct`. |
| `SUB_LINKxx_ADDITIONAL_PREFIX` | — | Goes into `override.`[`additional-prefix`](https://wiki.metacubex.one/en/config/proxy-providers/#overrideadditional-prefix) — fixed prefix for every node name. |
| `SUB_LINKxx_CONVERT` | `auto` | What to do with the subscription body: `auto` — happ links go through the local converter (Happ serves Xray JSON), plain links reach mihomo untouched; `xray2mihomo` — always convert; `none` — never. Requires `WEB_API_PORT` to be enabled. |
| `REALITY_MLKEM` | `auto` | Policy for the [`support-x25519mlkem768`](https://wiki.metacubex.one/en/config/proxies/vless/) flag on REALITY nodes. `auto` sets `true` only where the subscription omitted the field; `true` forces it even over a `false` from the subscription; `false` forces it off; `off` leaves it alone. Applies to `LINK*`, `SUB_LINK*` and mounted YAML. |
| `SUB_LINKxx_MLKEM` | — | The same for a single subscription. Empty falls back to `REALITY_MLKEM`. Works as `LINKxx_MLKEM` too. |
| `SUB_LINKxx_OVERRIDE_EXPR` | — | Extra provider [`override-expr`](https://wiki.metacubex.one/en/config/proxy-providers/#override) statements, several separated by `#`, e.g. `.udp = true # .name \|= upcase`. Works as `LINKxx_OVERRIDE_EXPR` too. |
| `SUB_LINKxx_ADDITIONAL_SUFFIX` | — | Goes into `override.`[`additional-suffix`](https://wiki.metacubex.one/en/config/proxy-providers/#overrideadditional-suffix) — fixed suffix for every node name. |
| `SOCKS0`, `SOCKS1`, … | — | SOCKS5 proxy. Format: `server=ip#port=1080#username=#password=#tls=#fingerprint=#skip-cert-verify=#udp=#ip-version=`. [Docs](https://wiki.metacubex.one/en/config/proxies/socks/). |
| `XXX_DIALER_PROXY` | — | [Override dialer-proxy](https://wiki.metacubex.one/en/config/proxy-providers/#override) — route this provider's connections through another group. Example: `LINK1_DIALER_PROXY=YouTube`. |

The `support-x25519mlkem768` flag used to be forced by a core patch applied at image build time, where a missing field meant `true` in the fork. The provider's own `override-expr` now does the same and the mihomo patch is gone. The rule keys off the presence of a `reality-opts` block, so plain VLESS without REALITY, VMess, Shadowsocks, Hysteria and the rest of a mixed subscription are untouched — and it makes no difference whether the subscription arrives as YAML or as `vless://` links, since the core turns links into the same internal mappings before applying `override`.

#### Core patches

The core is built from MetaCubeX/mihomo with the patches of [`core_patches`](core_patches), a directory each. Their order is in [`apply_all.sh`](core_patches/apply_all.sh), which CI also runs before a build ([`test_all.sh`](core_patches/test_all.sh)):

| Patch | What it does |
|---|---|
| [`updater`](core_patches/updater) | Core updates from the panel come from mihomo-proxy-ros releases |
| [`restart_fd`](core_patches/restart_fd) | A core restart or update from the dashboard no longer leaves the old TUN device occupied: UDP was lost until the container was restarted |
| [`provider_skip`](core_patches/provider_skip) | A broken subscription entry is skipped with a warning instead of failing the whole subscription |
| [`version_banner`](core_patches/version_banner) | The build's name in the version banner |
| [`reality_version`](core_patches/reality_version) | REALITY client version 26.3.27: passes Xray servers with `minClientVer` |
| [`url_test`](core_patches/url_test) | Delay tests: with `unified-delay` a second HEAD that never comes no longer stretches the delay to the timeout, and a manual test in the panel no longer answers Timeout after a test that came through |
| [`fakeip_src`](core_patches/fakeip_src) | `SRC-IP-CIDR` in `dns.fake-ip-filter`, see above. Off with the `FAKEIP_SRC_RULES=0` build argument |
| [`xhttp_dial`](core_patches/xhttp_dial) | Coalesced HTTP/2 dials for XHTTP: without it every session on a cold pool opens its own TCP connection past `max-connections`. Off with `XHTTP_DIAL=0` |
| [`udp_routes`](core_patches/udp_routes) | The rules are matched for every address of a UDP socket, not only the first, see [UDP routes](#udp-routes). Off with the `UDP_ROUTES=0` build argument |
| [`udp_nat`](core_patches/udp_nat) | Direct UDP flows on shared local ports, see [Shared ports for direct UDP](#shared-ports-for-direct-udp). On with the `UDP_NAT` container variable |
| [`utls`](core_patches/utls) | MetaCubeX's uTLS with upstream refraction-networking/utls: Chrome 155, Firefox 156, Edge 157 |
| [`utls_conn`](core_patches/utls_conn) | A connection with a `client-fingerprint` behaves as the browser after the hello too, see [Connections as a browser's](#connections-as-a-browsers). Off with the `UTLS_CONN=0` build argument |
| [`vision_records`](core_patches/vision_records) | Vision switches to direct copy only at the end of a whole inner TLS record. A record that came in two pieces used to go out half inside the outer TLS and half after it, and from outside the stream stopped looking like TLS. Off with the `VISION_RECORDS=0` build argument |
| [`data_races`](core_patches/data_races) | Data races of mihomo itself: the reads and the writes of a Vision connection shared the parsing of the inner TLS with no synchronisation, and so was the reason of a closed AnyTLS stream read |
| [`reality_mlkem`](core_patches/reality_mlkem) | REALITY offers X25519MLKEM768 unless the node says `support-x25519mlkem768: false`. mihomo offers it only on an explicit `true`, and since September 2026 an Xray server refuses a client without it: such a node silently did not work |
| [`vless_ticket`](core_patches/vless_ticket) | A VLESS encryption 0-RTT ticket ages by the wall clock. The monotonic one stands still while the device sleeps, and the client showed a ticket the server had already forgotten. Off with the `VLESS_TICKET=0` build argument |
| [`broken_tunnels`](core_patches/broken_tunnels) | A tunnel outlives a server's refusal, and a lost one ends at once, see [Requests the server refused](#requests-the-server-refused). Off with the `BROKEN_TUNNELS=0` build argument |
| [`h2_lib`](core_patches/h2_lib) | Fixes of the HTTP/2 client: a request reset with PROTOCOL_ERROR does not reach the server a second time; a closed download returns the connection's credit once; a closed connection frees its memory at once, not 45 seconds later; a 32 KiB write buffer instead of 512 per upload stream (XHTTP stream-one/stream-up, gRPC) |

A patch that does not apply to a new release or fails its tests stops the release. An alpha without dial coalescing is built with a warning in the CI run; any other patch breaking stops it.

#### Requests the server refused

The [`core_patches/broken_tunnels`](core_patches/broken_tunnels) patch keeps a tunnel through what a server does in the normal course of things:

- the server closes a connection gracefully (GOAWAY after an idle time or a number of requests) just as a new tunnel starts on it. XHTTP `stream-one`, `stream-up` and gRPC send the start of the upload again over another connection. Up to 128 KiB a tunnel and 4 MiB in all are kept for that, until the answer begins;
- the server refused an upload. The tunnel ends once nothing has come for 5 seconds, where the application used to wait till its own timeout. Only what the server itself says it has not served goes again (REFUSED_STREAM, GOAWAY). After PROTOCOL_ERROR the data may have arrived, so there is no retry;
- the server has given its whole answer while the application is still sending. The answer is read to its end, however long it takes; the tunnel used to be cut together with the tail of the answer. The tunnel ends once the server has been silent for 30 seconds. An application that takes the answer slowly, or is paused, gets all of it. This does not depend on the protocol or the transport, but it cannot help in two cases: the server itself reset the connection with the tail unsent, as happens with WebSocket, and AnyTLS, where mihomo's client cannot tell the end of an answer from a break;
- a VLESS encryption server does not know the 0-RTT ticket, after a restart, say. The request goes again with a full handshake;
- the application has sent everything, closed its side and waits. gRPC, XHTTP `stream-one` and `stream-up` and VLESS encryption now end the upload alone and give the whole answer; the tunnel used to be closed at once, and the answer was lost. XHTTP `packet-up`, WebSocket and Hysteria2 have no way to tell the server that the upload is over, and there nothing changes.

#### Connections as a browser's

`client-fingerprint` makes only the TLS hello a browser's. The [`core_patches/utls_conn`](core_patches/utls_conn) patch carries on after the handshake, over REALITY and ordinary TLS alike, as Xray-core v26.12.22 does:

- TLS records are up to 16 KiB from the first one, without Go's ramp-up from small ones;
- with a Chromium fingerprint (chrome, edge, 360, qq) a connection ends with a FIN alone, no `close_notify`. Firefox sends it, so with it and the other fingerprints nothing changes. Through `dialer-proxy` the end of an upload is still told by `close_notify`;
- the hello of WebSocket and HTTPUpgrade carries no ALPS: Chrome does not offer it where there is no HTTP/2;
- XHTTP with a Firefox fingerprint sends a PING after 58 seconds of silence, as Firefox does. The other fingerprints keep Chrome's 45 seconds. `h-keep-alive-period` wins if it is set.

### Proxy groups

`GROUP` declares the set of named groups. For each group `XXX` (uppercased), prefix-ENV variants below are honored.

> 💡 In addition to user-defined groups, three "system" groups are hardwired in entrypoint: `GROUP_*` (defaults for every group), `GLOBAL_*` (the special GLOBAL group) and `DNS_*` (a dedicated group for DNS resolution). All three accept the same prefix ENVs as the table below.

In the web panel each group is split by meaning instead of one long list of fields: **group members** (providers and other groups are picked from ready-made names, no typing), **how the channel is chosen** (only the fields the core actually reads for the selected `TYPE` are shown), a collapsed **what to route into this group** section — which feeds the `rules` section rather than the group itself — and **extras**. Collapsed sections open by themselves when something inside is set and show how many variables are set. The "add group" button asks for a name and a scenario first.

| ENV | Default | Description |
|---|---|---|
| `GROUP` | — | Comma-separated list of [proxy groups](https://wiki.metacubex.one/en/config/proxy-groups). `telegram,youtube,google,ai,geoblock` → groups `TELEGRAM, YOUTUBE, GOOGLE, AI, GEOBLOCK`. A group is created only if it has at least one resource (`XXX_*`) or `XXX_USE`. |
| `XXX_TYPE` | `select` | [Group type](https://wiki.metacubex.one/en/config/proxy-groups/#type): `select` / `url-test` / `fallback` / `load-balance`. |
| `XXX_USE` | *all providers in order: LINKs, SUB_LINKs, WG/AWG, BYEDPI, DIRECT* | Subset of [providers](https://wiki.metacubex.one/en/config/proxy-providers) to include. Example: `YOUTUBE_USE=BYEDPI,LINK1`. |
| `XXX_PROXIES` | — | Explicit [proxies](https://wiki.metacubex.one/en/config/proxy-groups/#proxies) (specific nodes, not providers), comma-separated. Alternative/addition to `XXX_USE`. |
| `XXX_FILTER` | — | [Provider name filter regex](https://wiki.metacubex.one/en/config/proxy-groups/#filter). Example: `RU\|BYEDPI`. |
| `XXX_EXCLUDE` | — | [Exclude regex](https://wiki.metacubex.one/en/config/proxy-groups/#exclude-filter). |
| `XXX_EXCLUDE_TYPE` | — | [Exclude by type](https://wiki.metacubex.one/en/config/proxy-groups/#exclude-type). Example: `vmess\|direct`. |
| `XXX_DNS` | — | DNS resolver for this group's domain rules. Example: `https://dns.google/dns-query#disable-qtype-65=true&disable-ipv6=true`. |
| `XXX_ICON` | — | URL for the group's [icon](https://wiki.metacubex.one/en/config/proxy-groups/#icon). |
| `XXX_HIDDEN` | `false` | Hide the group from mihomo's WebUI. |
| `GROUP_URL` / `XXX_URL` | `https://www.gstatic.com/generate_204` | Per-group health-check URL when `HEALTHCHECK_PROVIDER=false` and `XXX_TYPE` is `url-test`/`fallback`/`load-balance`. |
| `GROUP_URL_STATUS` / `XXX_URL_STATUS` | `204` | Expected status for the above. |
| `GROUP_INTERVAL` / `XXX_INTERVAL` | `60` | Check interval (seconds). |
| `GROUP_TOLERANCE` / `XXX_TOLERANCE` | `20` | [URL-test tolerance](https://wiki.metacubex.one/en/config/proxy-groups/url-test/#tolerance) in ms. |
| `GROUP_STRATEGY` / `XXX_STRATEGY` | `consistent-hashing` | [Load-balance strategy](https://wiki.metacubex.one/en/config/proxy-groups/load-balance/#strategy). |

### Routing rules (per group)

Each entry creates an automatic [rule](https://wiki.metacubex.one/en/config/rules) targeting the group `XXX`. Named `XXX_GEOSITE/GEOIP/AS` entries are built from the [meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat) repo. A remote `.mrs`, `.yaml`, or `.yml` URL in `XXX_GEOSITE` or `XXX_GEOIP` creates a separate HTTP rule-set.

| ENV | Description |
|---|---|
| `XXX_GEOSITE` | Comma-separated [geosite](https://github.com/MetaCubeX/meta-rules-dat/tree/meta/geo/geosite) names or `http(s)` URLs ending in `.mrs`, `.yaml`, or `.yml`. `.mrs` URLs use `behavior: domain`; YAML URLs use `behavior: classical`. Example: `GEOBLOCK_GEOSITE=intel,https://example.com/domains.mrs`. |
| `XXX_GEOIP` | Comma-separated [geoip](https://github.com/MetaCubeX/meta-rules-dat/tree/meta/geo/geoip) names or `http(s)` URLs ending in `.mrs`, `.yaml`, or `.yml`. `.mrs` URLs use `behavior: ipcidr`; YAML URLs use `behavior: classical`. Example: `GEOBLOCK_GEOIP=netflix,https://example.com/mixed.yaml`. |
| `XXX_AS` | [AS](https://github.com/MetaCubeX/meta-rules-dat/tree/meta/asn) numbers. Example: `TELEGRAM_AS=AS62041,AS59930,AS62014,AS211157,AS44907`. |
| `XXX_DOMAIN` | Exact [DOMAIN](https://wiki.metacubex.one/en/config/rules/#domain) matches. |
| `XXX_SUFFIX` | [DOMAIN-SUFFIX](https://wiki.metacubex.one/en/config/rules/#domain-suffix) matches. |
| `XXX_KEYWORD` | [DOMAIN-KEYWORD](https://wiki.metacubex.one/en/config/rules/#domain-keyword) matches. |
| `XXX_IPCIDR` | [IP-CIDR](https://wiki.metacubex.one/en/config/rules/#ip-cidr-ip-cidr6) ranges. |
| `XXX_SRCIPCIDR` | [SRC-IP-CIDR](https://wiki.metacubex.one/en/config/rules/#src-ip-cidr) — route by source. Example: `SOCKS_SRCIPCIDR=192.168.88.37/32,192.168.88.65/32`. |
| `XXX_DSCP` | Marks this group's traffic with a [DSCP](https://wiki.metacubex.one/en/config/rules/#dscp) value (0–63). Example: `YOUTUBE_DSCP=10`. |
| `XXX_PRIORITY` | Position of this group's rules in the `rules` list. Lower = earlier. Shared priority space with `RULESxx`. Default ≥1000. |

### Custom rule-sets

| ENV | Description |
|---|---|
| `RULE_SETxx_BASE64` | `<base64>#<name>` — `<base64>` is base64-encoded [payload](https://wiki.metacubex.one/en/config/rule-providers/#payload) list. Creates a rule-set + group `<name>` with priority ≥2000. The WebUI's *Rule-sets → New base64* builds these for you. |
| `RULESxx` | Raw [mihomo rule](https://wiki.metacubex.one/en/config/rules/) where `xx` is the priority. Example: `RULES1=AND,((NETWORK,udp),(DST-PORT,443)),REJECT` drops QUIC first. Several rules are written with `;` between them and go in the order they are written. |

## 🛠 RouterOS install

First, enable container support (if not enabled already):

```
/system/device-mode/print
/system/device-mode/update mode=advanced container=yes traffic-gen=yes
```

You have ~5 minutes to confirm via power-cycle or briefly pressing any physical button on the device.

Then paste the snippet below into RouterOS terminal:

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

During execution the script asks for:

- what to do: `1) install`, `2) remove`, `3) quit`
- one proxy URL (`vless://`, `vmess://`, `ss://`, `trojan://`)
- optional subscription URL (`http(s)://...`)
- whether to add the `Apple` group (`yes` / `no`): Apple domains and addresses go through the proxy, both in mihomo (`APPLE_GEOSITE`, `APPLE_GEOIP`) and on the router (DNS FWD and the address list)

…then sets up router config, mangle + routing, container install, and the initial domain pool.

### Uninstall

Run the install snippet above and choose `2) remove`. It asks for confirmation and removes what the installer and its update scripts added: the container, its envs and mounts, the veth, routes and routing table, mangle rules, DNS FWD entries, address lists, scripts and schedulers. It asks separately before deleting the folders with your configs. Router-wide settings (IPv6, DNS and NTP settings, the DoH forwarders) are left as they are.

After install, fine-tune everything either via the **WebUI on `:80`** or via the existing helper repos:

- [DNS_FWD](https://github.com/Medium1992/MikroTik_DNS_FWD) — DNS forwarding management
- [IPList](https://github.com/Medium1992/MikroTik_IPlist) — IP-list helpers

## 🧱 armv5 image

The `amd64`, `arm64` and `arm/v7` images are built on `alpine:latest`. Alpine has no `arm/v5`, so that image uses a `rootfs.tar` built with Buildroot (musl, ARMv5TEJ). It carries the same set Alpine installs: busybox with `httpd` as in busybox-extras (CGI, basic auth, MD5), `jq` with regex support, OpenSSL, CA certificates, tzdata, iproute2 and iptables-legacy. Rebuild it (about half an hour) with:

```sh
docker build -f buildroot/Dockerfile --output type=local,dest=. buildroot
```

## 🐳 Docker Compose

See [`docker-compose.yml`](./docker-compose.yml) for a standalone example.

## 🤝 Contributing

PRs welcome — read the [Code of Conduct](./CODE_OF_CONDUCT.md) and [CONTRIBUTING.md](./CONTRIBUTING.md) first.

## 🔐 Security

Report sensitive issues per [SECURITY.md](./SECURITY.md).

## 💖 Support the project

If this saved you time configuring MikroTik and its scripts:

- **USDT (TRC20):** `TWDDYD1nk5JnG6FxvEu2fyFqMCY9PcdEsJ`
- **USDT (Polygon PoS):** `0xa4f2d9035e8bacf4cdff27904f03ecc5479f7e17`
