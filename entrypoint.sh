#!/bin/sh

# В stderr: функции ниже печатают в stdout сам config.yaml и списки имён, и
# сообщение оттуда ломало конфиг, а контейнер не стартовал.
log() { echo "[$(date +'%H:%M:%S')] $*" >&2; }

sysctl -w net.ipv4.ip_forward=0
sysctl -w net.ipv6.conf.all.disable_ipv6=1
sysctl -w net.ipv6.conf.default.disable_ipv6=1
sysctl -w net.ipv6.conf.all.forwarding=0
sysctl -w net.ipv6.conf.default.forwarding=0
for f in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
  echo 1 > "$f" 2>/dev/null || true
done
sysctl -w net.netfilter.nf_conntrack_tcp_timeout_established=86400
sysctl -w net.netfilter.nf_conntrack_tcp_timeout_syn_sent=5
sysctl -w net.netfilter.nf_conntrack_tcp_timeout_syn_recv=5
sysctl -w net.netfilter.nf_conntrack_tcp_timeout_fin_wait=10
sysctl -w net.netfilter.nf_conntrack_tcp_timeout_close_wait=10
sysctl -w net.netfilter.nf_conntrack_tcp_timeout_last_ack=10
sysctl -w net.netfilter.nf_conntrack_tcp_timeout_time_wait=10
sysctl -w net.netfilter.nf_conntrack_tcp_timeout_close=10
sysctl -w net.netfilter.nf_conntrack_tcp_timeout_unacknowledged=300
sysctl -w net.netfilter.nf_conntrack_udp_timeout_stream=180

# TCP-тюнинг сокетов контейнера, то есть исходящих соединений mihomo:
# лимит неотправленного буфера (у ядра его нет — лишняя память и
# bufferbloat), без сброса окна после простоя для долгих mux/xhttp,
# поиск MTU при потерях за PPPoE и туннелями, быстрее уходят FIN_WAIT2.
# В netns контейнера часть sysctl может быть только для чтения — не критично.
sysctl -w net.ipv4.tcp_notsent_lowat=131072 >/dev/null 2>&1 || true
sysctl -w net.ipv4.tcp_slow_start_after_idle=0 >/dev/null 2>&1 || true
sysctl -w net.ipv4.tcp_mtu_probing=1 >/dev/null 2>&1 || true
sysctl -w net.ipv4.tcp_fin_timeout=30 >/dev/null 2>&1 || true

for iface in $(ip -o link show up | awk -F': ' '/link\/ether/ {gsub(/@.*$/,"",$2); if($2!="lo") print $2}'); do
tc qdisc add dev $iface root fq_codel >/dev/null 2>&1;
ip link set dev $iface multicast off >/dev/null 2>&1;
done

SHUTTING_DOWN=0
graceful_shutdown() {
  trap - TERM INT
  [ "$SHUTTING_DOWN" = 1 ] && exit 0
  SHUTTING_DOWN=1
  log "Stop signal received, exiting..."
  exit 0
}
trap graceful_shutdown TERM INT

sleep 1

# На armv5 (rootfs из Buildroot) apk нет, а iptables уже лежит в образе.
if ! command -v apk >/dev/null 2>&1; then
  :
elif ! lsmod | grep nf_tables >/dev/null 2>&1; then
  if ! apk info -e iptables iptables-legacy >/dev/null 2>&1; then
    echo "Install iptables"
    apk add --no-cache iptables iptables-legacy >/dev/null 2>&1
    rm -f /usr/sbin/iptables /usr/sbin/iptables-save /usr/sbin/iptables-restore
    ln -s /usr/sbin/iptables-legacy /usr/sbin/iptables
    ln -s /usr/sbin/iptables-legacy-save /usr/sbin/iptables-save
    ln -s /usr/sbin/iptables-legacy-restore /usr/sbin/iptables-restore
  fi
else
  if ! apk info -e nftables >/dev/null 2>&1; then
    echo "Install nftables"
    apk add --no-cache nftables >/dev/null 2>&1
  fi
  if apk info -e iptables iptables-legacy >/dev/null 2>&1; then
    echo "Delete iptables"
    apk del iptables iptables-legacy >/dev/null 2>&1
  fi
fi

set -eu

ORIGINAL_ENV_FILE="${ORIGINAL_ENV_FILE:-/dev/shm/mihomo-original-envs}"
mkdir -p "$(dirname "$ORIGINAL_ENV_FILE")" 2>/dev/null || true
printenv | cut -d= -f1 | sort -u > "$ORIGINAL_ENV_FILE" 2>/dev/null || true
export ORIGINAL_ENV_FILE

TPROXY="${TPROXY:-true}"
# Чем перехватывать на деле, решает config_file_mihomo: без модуля nft_tproxy
# остаётся Redirect+TUN, что бы ни стояло в TPROXY. Конфиг и правила nft смотрят
# сюда, иначе трафик уходил в TPROXY, которого никто не слушает.
TPROXY_ON=false
LOG_LEVEL="${LOG_LEVEL:-error}"
EXTERNAL_UI_URL="${EXTERNAL_UI_URL:-https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip}"
UI_SECRET="${UI_SECRET:-}"
# Пусто — ключ не пишется, mihomo берёт свои 15 с.
KEEP_ALIVE_IDLE="${KEEP_ALIVE_IDLE:-}"
KEEP_ALIVE_INTERVAL="${KEEP_ALIVE_INTERVAL:-}"
CONFIG_DIR="/root/.config/mihomo"
AWG_DIR="$CONFIG_DIR/awg"
TRUSTTUNNEL_DIR="$CONFIG_DIR/trusttunnel"
OPENVPN_DIR="$CONFIG_DIR/openvpn"
PROXIES_DIR="$CONFIG_DIR/proxies_mount"
AMNEZIA_PREMIUM_DIR="$CONFIG_DIR/amnezia_premium"
RULE_SET_DIR="$CONFIG_DIR/rule_set_list"
# Runtime artifacts (regenerated on every container start) live in RAM
# to avoid wearing out the underlying flash storage. Mounted user files
# (AWG_DIR, TRUSTTUNNEL_DIR, OPENVPN_DIR, PROXIES_DIR, RULE_SET_DIR) and mihomo's own downloads
# (geosite, geoip, external-ui) stay in CONFIG_DIR on flash.
RUNTIME_DIR="/dev/shm/mihomo"
HS5T_DIR="/dev/shm/hs5t"
CONFIG_YAML="$RUNTIME_DIR/config.yaml"
UI_URL_CHECK="$CONFIG_DIR/.ui_url"
FAKE_IP_RANGE="${FAKE_IP_RANGE:-198.18.0.0/15}"
FAKE_IP_TTL="${FAKE_IP_TTL:-1}"
# --- Списки DNS-серверов ---
# Три env, каждая через запятую. Дефолты повторяют прежний хардкод, а пустое
# значение возвращает их же: секции default-nameserver и nameserver в конфиге
# mihomo обязаны быть заполнены, иначе ядро не стартует.
DNS_DEFAULT_NAMESERVER_FALLBACK="8.8.8.8,9.9.9.9,1.1.1.1"
DNS_NAMESERVER_FALLBACK="https://8.8.8.8/dns-query#disable-qtype-65=true&disable-ipv6=true,https://9.9.9.9/dns-query#disable-qtype-65=true&disable-ipv6=true,https://1.1.1.1/dns-query#disable-qtype-65=true&disable-ipv6=true"
DNS_PROXY_SERVER_NAMESERVER_FALLBACK="https://8.8.8.8/dns-query#disable-qtype-65=true&disable-ipv6=true,https://9.9.9.9/dns-query#disable-qtype-65=true&disable-ipv6=true,https://1.1.1.1/dns-query#disable-qtype-65=true&disable-ipv6=true,https://common.dot.dns.yandex.net/dns-query#disable-qtype-65=true&disable-ipv6=true"
DNS_DEFAULT_NAMESERVER="${DNS_DEFAULT_NAMESERVER:-$DNS_DEFAULT_NAMESERVER_FALLBACK}"
DNS_NAMESERVER="${DNS_NAMESERVER:-$DNS_NAMESERVER_FALLBACK}"
DNS_PROXY_SERVER_NAMESERVER="${DNS_PROXY_SERVER_NAMESERVER:-$DNS_PROXY_SERVER_NAMESERVER_FALLBACK}"
# --- Сниффер ---
# override-destination: ядро подменяет адрес назначения на домен, вынутый из
# рукопожатия, и переподключается уже по нему. Это чинит маршрутизацию по
# доменам для клиентов, которые резолвят мимо нас, но ломает случаи, где SNI
# не совпадает с реальным получателем. Поэтому он включён, а исключения
# задаются тремя списками ниже — через запятую.
#
# skip-src-address / skip-dst-address принимают CIDR, geoip:xx и
# rule-set:<имя> (набор с behavior ipcidr; classical сработает только своими
# ip-правилами, domain — ошибка старта).
# skip-domain принимает домены с шаблонами (+.example.com, *.example.com),
# geosite:xx и rule-set:<имя> (behavior domain или classical).
# Имя rule-set — это имя провайдера из сгенерированного конфига, его видно на
# странице YAML; несуществующее имя не даст ядру стартовать.
SNIFFER_OVERRIDE_DESTINATION="${SNIFFER_OVERRIDE_DESTINATION:-true}"
SNIFFER_SKIP_SRC_ADDRESS="${SNIFFER_SKIP_SRC_ADDRESS:-}"
SNIFFER_SKIP_DST_ADDRESS="${SNIFFER_SKIP_DST_ADDRESS:-}"
SNIFFER_SKIP_DOMAIN="${SNIFFER_SKIP_DOMAIN:-}"
ZAPRET_PACKETS="${ZAPRET_PACKETS:-12}"
ZAPRET2_PACKETS="${ZAPRET2_PACKETS:-12}"
HEALTHCHECK_INTERVAL="${HEALTHCHECK_INTERVAL:-120}"
HEALTHCHECK_URL="${HEALTHCHECK_URL:-https://www.gstatic.com/generate_204}"
HEALTHCHECK_URL_STATUS="${HEALTHCHECK_URL_STATUS:-204}"
HEALTHCHECK_URL_BYEDPI="${HEALTHCHECK_URL_BYEDPI:-https://www.facebook.com}"
HEALTHCHECK_URL_STATUS_BYEDPI="${HEALTHCHECK_URL_STATUS_BYEDPI:-200}"
HEALTHCHECK_URL_ZAPRET="${HEALTHCHECK_URL_ZAPRET:-https://www.facebook.com}"
HEALTHCHECK_URL_STATUS_ZAPRET="${HEALTHCHECK_URL_STATUS_ZAPRET:-200}"
HEALTHCHECK_PROVIDER="${HEALTHCHECK_PROVIDER:-true}"
# Таймаут одного замера (мс): провайдерам и группам. 1500 мало для XHTTP с
# REALITY на медленном канале: узел выпадал, хотя работал.
HEALTHCHECK_TIMEOUT="${HEALTHCHECK_TIMEOUT:-5000}"
case "$HEALTHCHECK_TIMEOUT" in ''|*[!0-9]*|0) HEALTHCHECK_TIMEOUT=5000 ;; esac
SUB_LINK_INTERVAL="${SUB_LINK_INTERVAL:-3600}"
# --- REALITY: X25519MLKEM768 ---
# Раньше это делал патч ядра в Dockerfile-release: тип поля менялся на *bool, а
# отсутствие значения считалось true. Теперь то же самое делается штатным
# механизмом mihomo — override-expr у прокси-провайдера, поэтому форк ядра ради
# одного флага больше не нужен. Применяется к провайдерам, которые могут нести
# REALITY: LINK*, SUB_LINK* и смонтированные YAML.
#   auto  — проставить true только там, где подписка поле не прислала
#           (ровно то, что делал патч ядра)
#   true  — навязать true даже поверх присланного false
#   false — навязать false
#   off   — не трогать вовсе
REALITY_MLKEM="${REALITY_MLKEM:-auto}"
GROUP_TYPE="${GROUP_TYPE:-select}"
GROUP_USE="${GROUP_USE:-}"
GROUP_PROXIES="${GROUP_PROXIES:-}"
GROUP_DEFAULT_SELECTED="${GROUP_DEFAULT_SELECTED:-}"
GROUP_FILTER="${GROUP_FILTER:-}"
GROUP_EXCLUDE="${GROUP_EXCLUDE:-}"
GROUP_EXCLUDE_TYPE="${GROUP_EXCLUDE_TYPE:-}"
GROUP_URL="${GROUP_URL:-https://www.gstatic.com/generate_204}"
GROUP_URL_STATUS="${GROUP_URL_STATUS:-204}"
GROUP_INTERVAL="${GROUP_INTERVAL:-60}"
GROUP_TOLERANCE="${GROUP_TOLERANCE:-20}"
GROUP_STRATEGY="${GROUP_STRATEGY:-consistent-hashing}"

# Web UI basic auth. BASIC_AUTH_HASH — готовый md5-хеш ($1$...), генерится
# на странице «Инструменты». Дефолт соответствует паролю "admin".
BASIC_AUTH_HASH_DEFAULT='$1$mihomors$BipEGg3TOdgaQSFfGtisO1'
BASIC_AUTH_USER="${BASIC_AUTH_USER:-admin}"
BASIC_AUTH_HASH="${BASIC_AUTH_HASH:-$BASIC_AUTH_HASH_DEFAULT}"
HTTPD_CONF="${HTTPD_CONF:-/etc/httpd.conf}"
# Служебный слушатель для machine-to-machine вызовов (xray2mihomo-sub из
# SUB_LINK*): только 127.0.0.1, без авторизации. 0 = выключить.
WEB_API_PORT="${WEB_API_PORT:-81}"
API_ROOT=/dev/shm/webapi
API_HTTPD_CONF=/dev/shm/httpd-api.conf
export WEB_API_PORT

# Amnezia Premium vpn:// support.
# Per-provider country override example: LINK1_AMNEZIA_COUNTRY=nl
AMNEZIA_PREMIUM_GATEWAY="http://gw.amnezia.org:80/"
AMNEZIA_PREMIUM_APP_VERSION="4.8.15.4"
AMNEZIA_PREMIUM_APP_LANGUAGE="ru"
AMNEZIA_PREMIUM_OS_VERSION="linux"
AMNEZIA_PREMIUM_PUBLIC_KEY_FILE="${AMNEZIA_PREMIUM_PUBLIC_KEY_FILE:-/usr/local/bin/awg}"
AMNEZIA_PREMIUM_HTTP_TIMEOUT=8
AMNEZIA_PREMIUM_DNS_TIMEOUT=4
AMNEZIA_PREMIUM_DOH_SERVERS="1.1.1.1|cloudflare-dns.com|/dns-query?name=%s&type=A 1.0.0.1|cloudflare-dns.com|/dns-query?name=%s&type=A 8.8.8.8|dns.google|/resolve?name=%s&type=A 8.8.4.4|dns.google|/resolve?name=%s&type=A"
AMNEZIA_PREMIUM_DNS_SERVERS="9.9.9.9 1.1.1.1 77.88.8.8 8.8.8.8"
AMNEZIA_PREMIUM_PROXY_STORAGE_URLS="https://s3.eu-north-1.amazonaws.com/amnezia/ https://storage.googleapis.com/lambda-list/ https://amnzstrg01.blob.core.windows.net/lambda-list/ https://objectstorage.eu-zurich-1.oraclecloud.com/n/zrhfyaq6qxvh/b/lambda-list/o/ https://51.250.16.178/lambda-list/"

ZAPRET2_WG_CMD="${ZAPRET2_WG_CMD:---blob=quic_vk:@/zapret-fakebin/quic_initial_vk_com.bin --payload wireguard_initiation --lua-desync=fake:blob=quic_vk:repeats=6}"
ZAPRET2_WG_DST="${ZAPRET2_WG_DST:-}"

export TPROXY
export LOG_LEVEL
export EXTERNAL_UI_URL
export UI_SECRET
export KEEP_ALIVE_IDLE
export KEEP_ALIVE_INTERVAL
export FAKE_IP_RANGE
export FAKE_IP_TTL
export DNS_DEFAULT_NAMESERVER
export DNS_NAMESERVER
export DNS_PROXY_SERVER_NAMESERVER
export SNIFFER_OVERRIDE_DESTINATION
export SNIFFER_SKIP_SRC_ADDRESS
export SNIFFER_SKIP_DST_ADDRESS
export SNIFFER_SKIP_DOMAIN
export ZAPRET_PACKETS
export ZAPRET2_PACKETS
export HEALTHCHECK_INTERVAL
export HEALTHCHECK_URL
export HEALTHCHECK_URL_STATUS
export HEALTHCHECK_URL_BYEDPI
export HEALTHCHECK_URL_STATUS_BYEDPI
export HEALTHCHECK_URL_ZAPRET
export HEALTHCHECK_URL_STATUS_ZAPRET
export HEALTHCHECK_PROVIDER
export HEALTHCHECK_TIMEOUT
export SUB_LINK_INTERVAL
export REALITY_MLKEM
export GROUP_TYPE
export GROUP_USE
export GROUP_PROXIES
export GROUP_DEFAULT_SELECTED
export GROUP_FILTER
export GROUP_EXCLUDE
export GROUP_EXCLUDE_TYPE
export GROUP_URL
export GROUP_URL_STATUS
export GROUP_INTERVAL
export GROUP_TOLERANCE
export GROUP_STRATEGY
export AMNEZIA_PREMIUM_PUBLIC_KEY_FILE

collect_cmds() {
  prefix="$1"
  list=""
  for v in $(env | grep -E "^${prefix}_CMD([0-9]+)?=" | cut -d= -f1 | sort -V); do
    val=$(printenv "$v")
    [ -n "$val" ] && list="$list $v"
  done
  echo "$list"
}

# --- Метка имени у стратегии DPI ---
# Значение ZAPRET_CMD*/ZAPRET2_CMD*/BYEDPI_CMD* может оканчиваться на "#ИМЯ".
# Метка уходит в имя прокси внутри провайдера (ZAPRET_1 -> ZAPRET_1_ИМЯ), но
# в командную строку nfqws/byedpi не попадает. Меткой считается только
# последний сегмент после '#', и только если в нём нет пробелов и служебных
# символов — иначе '#' считается частью аргументов, а значение остаётся как есть.
strategy_label() {
  case "$1" in
    *#*) ;;
    *) return 0 ;;
  esac
  _sl_tail="${1##*#}"
  [ -n "$_sl_tail" ] || return 0
  printf '%s' "$_sl_tail" | grep -qE '^[^[:space:]=/\,"#]+$' || return 0
  printf '%s' "$_sl_tail"
}

# Аргументы стратегии без метки имени.
strategy_cmd() {
  if [ -n "$(strategy_label "$1")" ]; then
    printf '%s' "${1%#*}" | sed 's/[[:space:]]*$//'
  else
    printf '%s' "$1"
  fi
}

# Имя прокси для стратегии: $2 или "$2_ИМЯ", если метка задана.
# Имя прокси-провайдера при этом не меняется.
strategy_proxy_name() {
  _sp_label="$(strategy_label "$(printenv "$1" 2>/dev/null || true)")"
  if [ -n "$_sp_label" ]; then
    printf '%s_%s' "$2" "$_sp_label"
  else
    printf '%s' "$2"
  fi
}

ZAPRET_LIST=$(collect_cmds ZAPRET)
ZAPRET2_LIST=$(collect_cmds ZAPRET2)
BYEDPI_LIST=$(collect_cmds BYEDPI)

[ -n "$BYEDPI_LIST" ] && BYEDPI=true || BYEDPI=false

used_dscps=""
dscp_to_group=""
for var in $(env | grep -E '_DSCP=' | cut -d= -f1 | sort); do
  group=${var%_DSCP}
  dscp=$(printenv $var)
  if ! echo "$dscp" | grep -Eq '^[0-9]+$'; then continue; fi
  if echo "$used_dscps" | grep -qw "$dscp"; then
    log "Warning: DSCP $dscp already assigned to another group, skipping $group"
    continue
  fi
  used_dscps="$used_dscps $dscp"
  dscp_to_group="$dscp_to_group $dscp:$group"
done

# health_check_block [URL STATUS]: health-check провайдера. При
# HEALTHCHECK_PROVIDER=true провайдер проверяет узлы сам (URL и STATUS по
# умолчанию — HEALTHCHECK_URL и его статус). При false проверяют группы: их
# url mihomo регистрирует у провайдера, но timeout и lazy берёт у провайдера,
# а не у группы, поэтому они задаются и здесь — иначе были бы 5000 и
# lazy: true по умолчанию mihomo.
health_check_block() {
  if [ "${HEALTHCHECK_PROVIDER}" = "true" ]; then
    cat <<EOF
    health-check:
      enable: true
      url: ${1:-$HEALTHCHECK_URL}
      interval: $HEALTHCHECK_INTERVAL
      timeout: $HEALTHCHECK_TIMEOUT
      lazy: false
      expected-status: $(yaml_env "${2:-$HEALTHCHECK_URL_STATUS}")
EOF
  else
    cat <<EOF
    health-check:
      enable: false
      timeout: $HEALTHCHECK_TIMEOUT
      lazy: false
EOF
  fi
}

first_iface() {
  ip -o link show | awk -F': ' '/link\/ether/ {print $2}' | cut -d'@' -f1 | head -n1
}

# ------------------- BYEDPI -------------------
generate_byedpi_proxies() {
  base_mark=500

  for var in $BYEDPI_LIST; do
    idx=$(get_cmd_index "$var" BYEDPI)
    mark=$((base_mark + idx))
    name=$(get_instance_name "BYEDPI" "$idx")
    proxy_name=$(strategy_proxy_name "$var" "$name")
    yaml="$RUNTIME_DIR/${name}.yaml"

    cat > "$yaml" <<EOF
proxies:
  - name: "$proxy_name"
    type: direct
    udp: true
    ip-version: ipv4
    routing-mark: $mark
EOF

    cat >> "$CONFIG_YAML" <<EOF
  $name:
    type: file
    path: $RUNTIME_DIR/${name}.yaml
EOF

    health_check_block "$HEALTHCHECK_URL_BYEDPI" "$HEALTHCHECK_URL_STATUS_BYEDPI" >> "$CONFIG_YAML"

    providers="$providers $name"
  done
}

apply_byedpi_nft() {
  base_mark=500
  base_port=1500

  nft add table inet byedpi
  nft add chain inet byedpi output '{ type nat hook output priority dstnat; policy accept; }'

  for var in $BYEDPI_LIST; do
    idx=$(get_cmd_index "$var" BYEDPI)
    mark=$((base_mark + idx))
    port=$((base_port + idx))

    nft add rule inet byedpi output meta l4proto tcp mark $mark redirect to $port
  done
}

apply_byedpi_iptables() {
  base_mark=500
  base_port=1500

  for var in $BYEDPI_LIST; do
    idx=$(get_cmd_index "$var" BYEDPI)
    mark=$((base_mark + idx))
    port=$((base_port + idx))

    iptables -t nat -A OUTPUT -p tcp -m mark --mark $mark -j REDIRECT --to-port $port
  done
}

generate_hs5t() {
  idx="$1"
  mark=$((500 + idx))
  port=$((2500 + idx))

  cat > "$HS5T_DIR/hs5t_$idx.yml" <<EOF
misc:
  log-level: 'error'
tunnel:
  name: hs5t_$idx
  mtu: 1500
  ipv4: 100.64.$idx.1
  multi-queue: true
  post-up-script: '$HS5T_DIR/hs5t_$idx.sh'
socks5:
  address: '127.0.0.1'
  port: $port
  udp: 'udp'
EOF

  cat > "$HS5T_DIR/hs5t_$idx.sh" <<EOF
#!/bin/sh
ip rule show | grep -q "fwmark $mark.*ipproto udp" || \
  ip rule add fwmark $mark ipproto udp table $mark pref 150
ip route replace default via 100.64.$idx.1 dev hs5t_$idx table $mark
EOF
  chmod +x "$HS5T_DIR/hs5t_$idx.sh"
}

start_byedpi_processes() {
  base_tcp=1500
  base_udp=2500

  for var in $BYEDPI_LIST; do
    idx=$(get_cmd_index "$var" BYEDPI)
    tcp_port=$((base_tcp + idx))
    udp_port=$((base_udp + idx))
    cmd=$(strategy_cmd "$(printenv "$var")")

    echo "Starting BYEDPI[$idx] tcp:$tcp_port udp:$udp_port"

    byedpi --port $tcp_port --transparent $cmd >/dev/null 2>&1 &
    byedpi --port $udp_port $cmd >/dev/null 2>&1 &
    generate_hs5t "$idx"
    hs5t "$HS5T_DIR/hs5t_$idx.yml" >/dev/null 2>&1 &
  done
}

# ------------------- ZAPRET -------------------
generate_zapret_proxies() {
  base_mark="$1"     # 300 или 400
  prefix="$2"        # ZAPRET / ZAPRET2
  list="$3"

  idx=0
  for var in $list; do
    base="${var%%_CMD*}"      
    idx="${var#${base}_CMD}"   

    if [ -n "$idx" ]; then
      name="${base}_${idx}"
    else
      name="${base}"
    fi
    mark=$((base_mark + idx))
    proxy_name=$(strategy_proxy_name "$var" "$name")
    yaml="$RUNTIME_DIR/${name}.yaml"

    cat > "$yaml" <<EOF
proxies:
  - name: "$proxy_name"
    type: direct
    udp: true
    ip-version: ipv4
    routing-mark: $mark
EOF

    cat >> "$CONFIG_YAML" <<EOF
  $name:
    type: file
    path: $RUNTIME_DIR/${name}.yaml
EOF
    health_check_block "$HEALTHCHECK_URL_ZAPRET" "$HEALTHCHECK_URL_STATUS_ZAPRET" >> "$CONFIG_YAML"
    providers="$providers $name"
    idx=$((idx + 1))
  done
}

get_packets_range() {
  var="$1"        # ZAPRET_CMD1
  base="$2"       # ZAPRET or ZAPRET2
  def="$3"        # дефолт (например 12)

  idx="${var#${base}_CMD}"
  if [ "$idx" = "$var" ] || [ -z "$idx" ]; then
    idx=0
  fi

  packets_var="${base}_PACKETS${idx}"
  packets=$(printenv "$packets_var" 2>/dev/null || true)
  [ -z "$packets" ] && packets="$def"

  if echo "$packets" | grep -Eq '^[0-9]+$' && [ "$packets" -ge 1 ]; then
    echo "1-$packets"
  else
    echo ""
  fi
}

get_cmd_index() {
  var="$1"        # ZAPRET_CMD2
  base="$2"       # ZAPRET / ZAPRET2

  idx="${var#${base}_CMD}"
  [ "$idx" = "$var" ] && idx=""   # защита

  if [ -z "$idx" ]; then
    echo 0
  else
    echo "$idx"
  fi
}

get_instance_name() {
  base="$1"
  idx="$2"

  if [ "$idx" -eq 0 ]; then
    echo "$base"
  else
    echo "${base}_$idx"
  fi
}

apply_zapret_nft() {
  base_mark="$1"
  base_queue="$2"
  list="$3"
  prefix="$4"
  base_env="$5"
  default_packets="$6"

  for var in $list; do
    idx=$(get_cmd_index "$var" "$base_env")

    mark=$((base_mark + idx))
    queue=$((base_queue + idx))
    table="${prefix}_${idx}"

    packets_range=$(get_packets_range "$var" "$base_env" "$default_packets")

    nft add table inet "$table"
    nft add chain inet "$table" pre  "{ type filter hook prerouting priority mangle; }"
    nft add chain inet "$table" post "{ type filter hook postrouting priority mangle; }"

    nft add rule inet "$table" post meta l4proto { tcp, udp } \
      mark $mark ct state new ct mark set $mark

    nft add rule inet "$table" post meta l4proto { tcp, udp } \
      ct mark $mark ${packets_range:+ct original packets $packets_range} \
      queue num $queue

    nft add rule inet "$table" pre meta l4proto { tcp, udp } \
      ct mark $mark ${packets_range:+ct reply packets $packets_range} \
      queue num $queue
  done
}

start_zapret_processes() {
  base_queue="$1"
  bin="$2"
  list="$3"
  LUA_INIT_ARGS=""
  if [ "${bin}" = "nfqws2" ]; then
    for f in /lua/*.lua; do
      LUA_INIT_ARGS="$LUA_INIT_ARGS --lua-init=@$f"
    done   
  fi
  for var in $list; do
    idx=$(get_cmd_index "$var" "$(echo "$var" | sed 's/_CMD.*//')")

    queue=$((base_queue + idx))
    cmd=$(strategy_cmd "$(printenv "$var")")

    echo "Starting $var on queue $queue"
    "$bin" --qnum $queue --user=root $LUA_INIT_ARGS $cmd &
  done
}

# ------------------- AWG / WG -------------------
parse_awg_config() {
  local config_file="$1"
  local awg_name="${2:-$(basename "$config_file" .conf)}"

read_cfg() {
  local key="$1"
  grep -iE "^[[:space:]]*${key}[[:space:]]*=[[:space:]]*" "$config_file" 2>/dev/null | \
    tail -n1 | \
    sed -E 's/^[[:space:]]*[^=]*=[[:space:]]*//I' | \
    tr -d '\r\n' | \
    sed -E 's/^[[:space:]]+|[[:space:]]+$//g'
}

  local private_key=$(read_cfg "PrivateKey")
  local address=$(read_cfg "Address")
  local dns=$(read_cfg "DNS")
  local mtu=$(read_cfg "MTU")
  local keepalive=$(read_cfg "PersistentKeepalive")
  # 3.0 разрешает диапазон ("22-30"), но mihomo держит persistent-keepalive
  # в int и на диапазоне не распарсит конфиг вовсе. Берём нижнюю границу:
  # keepalive чаще — лишний трафик, но NAT точно останется живым.
  case "$keepalive" in
    *-*)
      log "AWG $awg_name: PersistentKeepalive range '$keepalive' -> ${keepalive%%-*} (mihomo accepts a single value)" >&2
      keepalive="${keepalive%%-*}"
      ;;
  esac
  local workers=$(read_cfg "Workers")

  local jc=$(read_cfg "Jc");         local jmin=$(read_cfg "Jmin");     local jmax=$(read_cfg "Jmax")
  local s1=$(read_cfg "S1");         local s2=$(read_cfg "S2")
  local s3=$(read_cfg "S3");         local s4=$(read_cfg "S4")
  local h1=$(read_cfg "H1");         local h2=$(read_cfg "H2");         local h3=$(read_cfg "H3");         local h4=$(read_cfg "H4")
  local i1=$(read_cfg "I1");         local i2=$(read_cfg "I2");         local i3=$(read_cfg "I3")
  local i4=$(read_cfg "I4");         local i5=$(read_cfg "I5")          
  local j1=$(read_cfg "J1");         local j2=$(read_cfg "J2");         local j3=$(read_cfg "J3")
  local itime=$(read_cfg "ITime")

  # AmneziaWG 3.0. HeaderProtectionKey и ContentPaddingAddition должны
  # совпадать с сервером, тайминги — чисто клиентские. Все значения, кроме
  # ключа, задаются диапазоном "a-b" либо одним числом.
  local hp_key=$(read_cfg "HeaderProtectionKey")
  local content_padding=$(read_cfg "ContentPaddingAddition")
  local rekey_after=$(read_cfg "RekeyAfterTime")
  local rekey_timeout=$(read_cfg "RekeyTimeout")
  local reject_after=$(read_cfg "RejectAfterTime")
  local keepalive_timeout=$(read_cfg "KeepaliveTimeout")
  local max_handshakes=$(read_cfg "MaxHandshakeAttempts")
  # AmneziaWG 3.1 boolean options.
  local random_trailers=$(read_cfg "RandomTrailers")
  local disable_cookies=$(read_cfg "DisableCookies")
  case "$(printf '%s' "$random_trailers" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on) random_trailers=true ;;
    0|false|no|off) random_trailers=false ;;
    *) random_trailers="" ;;
  esac
  case "$(printf '%s' "$disable_cookies" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on) disable_cookies=true ;;
    0|false|no|off) disable_cookies=false ;;
    *) disable_cookies="" ;;
  esac
  # Ручное переопределение — на случай, когда 3.0 нужна без единого
  # v3-параметра (секция [Mihomo], см. www/templates/awg.conf).
  local awg_version=$(read_cfg "AwgVersion")

  local public_key=$(read_cfg "PublicKey")
  local psk=$(read_cfg "PresharedKey")
  local endpoint=$(read_cfg "Endpoint")

  local ip_v4=""
  local ip_v6=""
  if [ -n "$address" ]; then
    OLDIFS=$IFS
    IFS=','
    for addr in $address; do
      addr=$(echo "$addr" | sed 's/[[:space:]]//g')
      if echo "$addr" | grep -q ':'; then
        [ -n "$ip_v6" ] && ip_v6="$ip_v6,"
        ip_v6="${ip_v6}${addr%%/*}"
      else
        [ -n "$ip_v4" ] && ip_v4="$ip_v4,"
        ip_v4="${ip_v4}${addr%%/*}"
      fi
    done
    IFS=$OLDIFS
  fi

  local server=""
  local port=""
  if [ -n "$endpoint" ]; then
    endpoint=$(echo "$endpoint" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    if echo "$endpoint" | grep -q '\['; then
      server=$(echo "$endpoint" | sed -E 's@^\[([^]]+)\]:(.*)$@\1@')
      port=$(echo "$endpoint" | sed -E 's@^\[([^]]+)\]:(.*)$@\2@')
    else
      server=$(echo "$endpoint" | cut -d':' -f1)
      port=$(echo "$endpoint" | cut -d':' -f2-)
    fi
  fi

  local allowed_ips_raw=$(read_cfg "AllowedIPs")
  if [ -n "$allowed_ips_raw" ]; then
    allowed_ips_yaml=$(echo "$allowed_ips_raw" | tr ',' '\n' | \
      sed -E 's/^[[:space:]]*([0-9a-fA-F\.:\/-]+)[[:space:]]*$/\1/' | \
      grep -v '^$' | grep -E '^[0-9a-fA-F\.:]+/[0-9]+$' | \
      sed 's/.*/"&"/' | paste -sd, -)
    [ -z "$allowed_ips_yaml" ] && allowed_ips_yaml='"0.0.0.0/0", "::/0"'
  else
    allowed_ips_yaml='"0.0.0.0/0", "::/0"'
  fi

  echo "  - name: \"$awg_name\""
  echo "    type: wireguard"
  [ -n "$private_key" ] && echo "    private-key: $private_key"
  [ -n "$server" ] && echo "    server: $server"
  [ -n "$port" ] && echo "    port: $port"
  [ -n "$ip_v4" ] && echo "    ip: $ip_v4"
  [ -n "$ip_v6" ] && echo "    ipv6: $ip_v6"
  [ -n "$public_key" ] && echo "    public-key: $public_key"
  [ -n "$psk" ] && echo "    pre-shared-key: $psk"
  [ -n "$keepalive" ] && echo "    persistent-keepalive: $keepalive"
  [ -n "$mtu" ] && echo "    mtu: $mtu"
  local dialer_proxy_raw=$(read_cfg "DialerProxy")
  if [ -n "$dialer_proxy_raw" ]; then
    local dialer_proxy_clean=$(echo "$dialer_proxy_raw" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s/^["'\'']|["'\'']$//g')
    if [ -n "$dialer_proxy_clean" ]; then
      echo "    dialer-proxy: \"$dialer_proxy_clean\""
    fi
  fi
  [ -n "$workers" ] && echo "    workers: $workers"

  local reserved_raw=$(read_cfg "Reserved")
  if [ -n "$reserved_raw" ]; then
    local reserved_clean=$(echo "$reserved_raw" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s/^["'\'']|["'\'']$//g')
    if [ -n "$reserved_clean" ]; then
      if echo "$reserved_clean" | grep -q ','; then
        echo "    reserved: [$reserved_clean]"
      else
        echo "    reserved: \"$reserved_clean\""
      fi
    fi
  fi

  echo "    allowed-ips: [$allowed_ips_yaml]"
  echo "    udp: true"
  echo "    ip-stack:"
  echo "      mode: mips"
  echo "      congestion-controller: bbr3"
  local dns_raw=$(read_cfg "DNS")
  if [ -n "$dns_raw" ] && ! echo "$dns_raw" | grep -q '\$'; then
    local dns_list=$(echo "$dns_raw" | tr ',' '\n' | \
      sed -E 's/^[[:space:]]+|[[:space:]]+$//g' | \
      grep -v '^$' | sed 's/.*/"&"/' | paste -sd, -)
    echo "    dns: [$dns_list]"
  fi
  local remote_resolve_raw=$(read_cfg "RemoteDnsResolve")
  if [ -n "$remote_resolve_raw" ]; then
    case "$(echo "$remote_resolve_raw" | tr '[:upper:]' '[:lower:]')" in
      1|true|yes|on)
        echo "    remote-dns-resolve: true"
        ;;
      0|false|no|off)
        echo "    remote-dns-resolve: false"
        ;;
    esac
  fi

  # Версия протокола. mihomo поднимает v3-реализацию только при version: 3;
  # при любом другом значении работает legacy — она же обслуживает 1.5 и 2.0.
  local awg3=0
  for v in "$hp_key" "$content_padding" "$rekey_after" "$rekey_timeout" "$reject_after" "$keepalive_timeout" "$max_handshakes" "$random_trailers" "$disable_cookies"; do
    [ -n "$v" ] && awg3=1
  done
  case "$awg_version" in
    3|3.*) awg3=1 ;;
    "") ;;
    *) awg3=0 ;;
  esac

  if [ "$awg3" -eq 1 ]; then
    # J1-J3 и ITime были только в 1.5 и вырезаны из 3.0. UAPI ядра отвергает
    # неизвестный ключ целиком — с ними proxy просто не поднимется.
    if [ -n "$j1$j2$j3$itime" ]; then
      log "AWG $awg_name: dropping v1.5-only J1-J3/ITime, AmneziaWG 3.0 removed them" >&2
      j1=""; j2=""; j3=""; itime=""
    fi
    # Header protection шифрует заголовки, беря S1-S4 как nonce, поэтому
    # ядро требует каждое из них >= 12 (HeaderCipherNonceSize) и иначе падает.
    if [ -n "$hp_key" ]; then
      for v in s1 s2 s3 s4; do
        eval val=\$$v
        case "$val" in
          ''|*[!0-9]*) val=0 ;;
        esac
        if [ "$val" -lt 12 ]; then
          log "AWG $awg_name: WARNING $v=$val, HeaderProtectionKey requires >= 12 — the peer will refuse to start" >&2
        fi
      done
    fi
  fi

  local awg_params="jc jmin jmax s1 s2 s3 s4 h1 h2 h3 h4 i1 i2 i3 i4 i5 j1 j2 j3 itime"
  awg_params="$awg_params hp_key content_padding rekey_after rekey_timeout reject_after keepalive_timeout max_handshakes random_trailers disable_cookies"
  local has_awg_param=0
  for v in i1 i2 i3 i4 i5; do
    eval val=\$$v
    case "$val" in
      \<*\>) ;;
      *) eval "$v=" ;;
    esac
  done
  for v in $awg_params; do
    eval val=\$$v
    [ -n "$val" ] && has_awg_param=1
  done

  if [ "$has_awg_param" -eq 1 ]; then
    echo "    amnezia-wg-option:"
    [ -n "$jc" ]     && echo "      jc: $jc"
    [ -n "$jmin" ]   && echo "      jmin: $jmin"
    [ -n "$jmax" ]   && echo "      jmax: $jmax"
    [ -n "$s1" ]     && echo "      s1: $s1"
    [ -n "$s2" ]     && echo "      s2: $s2"
    [ -n "$s3" ]     && echo "      s3: $s3"
    [ -n "$s4" ]     && echo "      s4: $s4"
    [ -n "$h1" ]     && echo "      h1: $h1"
    [ -n "$h2" ]     && echo "      h2: $h2"
    [ -n "$h3" ]     && echo "      h3: $h3"
    [ -n "$h4" ]     && echo "      h4: $h4"
    [ -n "$i1" ]     && printf '      i1: %s\n' "$(printf '%s' "$i1" | yaml_quote)"
    [ -n "$i2" ]     && printf '      i2: %s\n' "$(printf '%s' "$i2" | yaml_quote)"
    [ -n "$i3" ]     && printf '      i3: %s\n' "$(printf '%s' "$i3" | yaml_quote)"
    [ -n "$i4" ]     && printf '      i4: %s\n' "$(printf '%s' "$i4" | yaml_quote)"
    [ -n "$i5" ]     && printf '      i5: %s\n' "$(printf '%s' "$i5" | yaml_quote)"
    [ -n "$j1" ]     && echo "      j1: $j1"
    [ -n "$j2" ]     && echo "      j2: $j2"
    [ -n "$j3" ]     && echo "      j3: $j3"
    [ -n "$itime" ]  && echo "      itime: $itime"
    if [ "$awg3" -eq 1 ]; then
      echo "      version: 3"
      # v3-поля в mihomo объявлены строками (значением может быть диапазон),
      # поэтому кавычим: иначе YAML отдал бы 22-30 строкой, а 30 — числом.
      [ -n "$hp_key" ]            && printf '      header-protection-key: %s
'    "$(printf '%s' "$hp_key" | yaml_quote)"
      [ -n "$content_padding" ]   && printf '      content-padding-addition: %s
' "$(printf '%s' "$content_padding" | yaml_quote)"
      [ -n "$rekey_after" ]       && printf '      rekey-after-time: %s
'         "$(printf '%s' "$rekey_after" | yaml_quote)"
      [ -n "$rekey_timeout" ]     && printf '      rekey-timeout: %s
'            "$(printf '%s' "$rekey_timeout" | yaml_quote)"
      [ -n "$reject_after" ]      && printf '      reject-after-time: %s
'        "$(printf '%s' "$reject_after" | yaml_quote)"
      [ -n "$keepalive_timeout" ] && printf '      keepalive-timeout: %s
'        "$(printf '%s' "$keepalive_timeout" | yaml_quote)"
      [ -n "$max_handshakes" ]    && printf '      max-handshake-attempts: %s
'   "$(printf '%s' "$max_handshakes" | yaml_quote)"
      [ -n "$random_trailers" ]   && echo "      random-trailers: $random_trailers"
      [ -n "$disable_cookies" ]   && echo "      disable-cookies: $disable_cookies"
    fi
  fi
  echo ""
}

json_strings_by_key() {
  local file="$1"
  local key="$2"

  awk -v key="$key" '
    {
      data = data $0 "\n"
    }
    END {
      needle = "\"" key "\""
      pos = 1
      while (pos <= length(data)) {
        rel = index(substr(data, pos), needle)
        if (rel == 0) {
          break
        }
        i = pos + rel - 1 + length(needle)
        while (i <= length(data) && substr(data, i, 1) ~ /[ \t\r\n]/) i++
        if (substr(data, i, 1) != ":") {
          pos = i + 1
          continue
        }
        i++
        while (i <= length(data) && substr(data, i, 1) ~ /[ \t\r\n]/) i++
        if (substr(data, i, 1) != "\"") {
          pos = i + 1
          continue
        }
        i++
        out = ""
        esc = 0
        for (; i <= length(data); i++) {
          c = substr(data, i, 1)
          if (esc) {
            out = out "\\" c
            esc = 0
            continue
          }
          if (c == "\\") {
            esc = 1
            continue
          }
          if (c == "\"") {
            print out
            pos = i + 1
            break
          }
          out = out c
        }
      }
    }
  ' "$file"
}

json_values_by_key() {
  local file="$1"
  local key="$2"

  awk -v key="$key" '
    {
      data = data $0 "\n"
    }
    END {
      needle = "\"" key "\""
      pos = 1
      while (pos <= length(data)) {
        rel = index(substr(data, pos), needle)
        if (rel == 0) {
          break
        }
        i = pos + rel - 1 + length(needle)
        while (i <= length(data) && substr(data, i, 1) ~ /[ \t\r\n]/) i++
        if (substr(data, i, 1) != ":") {
          pos = i + 1
          continue
        }
        i++
        while (i <= length(data) && substr(data, i, 1) ~ /[ \t\r\n]/) i++

        if (substr(data, i, 1) == "\"") {
          i++
          out = ""
          esc = 0
          for (; i <= length(data); i++) {
            c = substr(data, i, 1)
            if (esc) {
              out = out "\\" c
              esc = 0
              continue
            }
            if (c == "\\") {
              esc = 1
              continue
            }
            if (c == "\"") {
              print out
              pos = i + 1
              break
            }
            out = out c
          }
          continue
        }

        out = ""
        for (; i <= length(data); i++) {
          c = substr(data, i, 1)
          if (c == "," || c == "}" || c == "]" || c ~ /[ \t\r\n]/) {
            break
          }
          out = out c
        }
        if (out != "") {
          print out
        }
        pos = i + 1
      }
    }
  ' "$file"
}

json_unescape() {
  awk '
    {
      data = data $0 "\n"
    }
    END {
      esc = 0
      unicode = 0
      hex = ""
      for (i = 1; i <= length(data); i++) {
        c = substr(data, i, 1)
        if (unicode) {
          hex = hex c
          if (length(hex) == 4) {
            unicode = 0
            hex = ""
          }
          continue
        }
        if (esc) {
          if (c == "n") printf "\n"
          else if (c == "r") printf "\r"
          else if (c == "t") printf "\t"
          else if (c == "b") printf "\b"
          else if (c == "f") printf "\f"
          else if (c == "u") {
            unicode = 1
            hex = ""
          } else {
            printf "%s", c
          }
          esc = 0
          continue
        }
        if (c == "\\") {
          esc = 1
          continue
        }
        printf "%s", c
      }
    }
  '
}

json_get() {
  local file="$1"
  local key="$2"

  json_values_by_key "$file" "$key" | head -n1 | json_unescape | tr -d '\r'
}

json_get_line() {
  local file="$1"
  local key="$2"

  awk -v key="$key" '
    function trim(s) {
      gsub(/^[ \t\r\n]+/, "", s)
      gsub(/[ \t\r\n]+$/, "", s)
      return s
    }
    {
      line = $0
      sub(/\r$/, "", line)
      needle = "\"" key "\""
      p = index(line, needle)
      if (p == 0) {
        next
      }
      rest = substr(line, p + length(needle))
      rest = trim(rest)
      if (substr(rest, 1, 1) != ":") {
        next
      }
      rest = trim(substr(rest, 2))
      sub(/,$/, "", rest)
      rest = trim(rest)
      if (substr(rest, 1, 1) == "\"") {
        rest = substr(rest, 2)
        out = ""
        esc = 0
        for (i = 1; i <= length(rest); i++) {
          c = substr(rest, i, 1)
          if (esc) {
            out = out "\\" c
            esc = 0
            continue
          }
          if (c == "\\") {
            esc = 1
            continue
          }
          if (c == "\"") {
            print out
            exit
          }
          out = out c
        }
      } else {
        print rest
        exit
      }
    }
  ' "$file" | json_unescape | tr -d '\r'
}

json_get_line_after() {
  local file="$1"
  local marker="$2"
  local key="$3"

  awk -v marker="$marker" -v key="$key" '
    function trim(s) {
      gsub(/^[ \t\r\n]+/, "", s)
      gsub(/[ \t\r\n]+$/, "", s)
      return s
    }
    function value_from_line(line, key,    needle,p,rest,out,esc,i,c) {
      needle = "\"" key "\""
      p = index(line, needle)
      if (p == 0) {
        return ""
      }
      rest = substr(line, p + length(needle))
      rest = trim(rest)
      if (substr(rest, 1, 1) != ":") {
        return ""
      }
      rest = trim(substr(rest, 2))
      sub(/,$/, "", rest)
      rest = trim(rest)
      if (substr(rest, 1, 1) == "\"") {
        rest = substr(rest, 2)
        out = ""
        esc = 0
        for (i = 1; i <= length(rest); i++) {
          c = substr(rest, i, 1)
          if (esc) {
            out = out "\\" c
            esc = 0
            continue
          }
          if (c == "\\") {
            esc = 1
            continue
          }
          if (c == "\"") {
            return out
          }
          out = out c
        }
        return out
      }
      return rest
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (!seen && index(line, "\"" marker "\"")) {
        seen = 1
      }
      if (seen) {
        out = value_from_line(line, key)
        if (out != "") {
          print out
          exit
        }
      }
    }
  ' "$file" | json_unescape | tr -d '\r'
}

yaml_quote() {
  sed 's/\\/\\\\/g; s/"/\\"/g; s/.*/"&"/'
}

# Значение из env строкой YAML, в одинарных кавычках: в них обратная черта,
# "#", "[", "*", "@" и ": " ничего не значат, поэтому регулярное выражение или
# пароль не ломают весь конфиг. yaml_env — для полей, которые раньше шли в
# конфиг без кавычек: кто поставил их вокруг значения сам, у того всё так и
# остаётся. yaml_env_dq — для полей, которые шли в двойных: удвоенная черта и
# \u, \U, \x по-прежнему разбирает YAML.
yaml_single() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g; s/^[[:space:]]*//; s/[[:space:]]*$//")"
}
yaml_env() {
  case "$1" in
    \"*\"|\'*\') printf '%s' "$1" ;;
    *) yaml_single "$1" ;;
  esac
}
# Значение без пробелов по краям; переводы строк и табуляции внутри — пробелы.
# Не xargs: тот съедает обратные черты и кавычки, а на непарной теряет всё.
trim() {
  printf '%s' "$1" | tr '\r\n\t' '   ' | sed 's/^ *//; s/ *$//'
}
# То же, и без кавычек вокруг всего значения.
unquote() {
  local v
  v=$(trim "$1")
  case "$v" in
    \"*\") v=${v#\"}; v=${v%\"} ;;
    \'*\') v=${v#\'}; v=${v%\'} ;;
  esac
  printf '%s' "$v"
}
# Правила элементами списка YAML с отступом $1. Без -v rules=1 строка stdin —
# само правило. С ним это строка файла с правилами: годится и список,
# скопированный из YAML вместе с "payload:", дефисами и кавычками, если каждое
# правило на своей строке. Строка в двойных кавычках уходит в конфиг как есть,
# поэтому \x2e, \u002e и остальное значит то же, что в YAML; черта, за которой в
# YAML ничего такого нет (\d), удваивается, и об этом пишется в лог.
#
# YAML не терпит управляющих символов и не-UTF-8, одного такого байта хватало,
# чтобы ядро не приняло весь конфиг. Символы записываются кодом, а правило не в
# UTF-8 пропускается.
yaml_rules() {
  local indent="$1"
  shift
  tr -d '\000' | LC_ALL=C awk -v indent="$indent" "$@" '
    BEGIN { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i }
    function warn(text) { printf "%s line %d: %s\n", (from == "" ? "Rules," : from ","), NR, text | "cat >&2" }
    # coded is s with what YAML does not bear as it is by its code, for double
    # quotes; bad is set where s is not UTF-8.
    function coded(s,    i, j, k, n, c, d, cp, out) {
      if (s !~ /[^ -~]/) return s
      n = length(s)
      for (i = 1; i <= n; i += k) {
        c = ord[substr(s, i, 1)]
        k = c < 128 ? 1 : c < 194 ? 0 : c < 224 ? 2 : c < 240 ? 3 : c < 245 ? 4 : 0
        if (!k || i + k - 1 > n) { bad = 1; return "" }
        cp = k == 1 ? c : k == 2 ? c - 192 : k == 3 ? c - 224 : c - 240
        for (j = 1; j < k; j++) {
          d = ord[substr(s, i + j, 1)]
          if (d < 128 || d > 191) { bad = 1; return "" }
          cp = cp * 64 + d - 128
        }
        if (k == 3 && (cp < 2048 || cp >= 55296 && cp < 57344) || k == 4 && (cp < 65536 || cp > 1114111)) { bad = 1; return "" }
        if (cp < 32 || cp > 126 && cp < 160) out = out sprintf("\\x%02x", cp)
        else if (cp == 8232 || cp == 8233 || cp == 65279 || cp == 65534 || cp == 65535) out = out sprintf("\\u%04x", cp)
        else out = out substr(s, i, k)
      }
      return out
    }
    # slashed is s with a backslash before each of its own and each quote. Not by
    # gsub: awks do not agree on what a backslash in the replacement is.
    function slashed(s,    i, out) {
      while (i = match(s, /[\\"]/)) { out = out substr(s, 1, i - 1) "\\" substr(s, i, 1); s = substr(s, i + 1) }
      return out s
    }
    # put prints the rule t.
    function put(t,    q) {
      bad = 0; q = coded(t)
      if (bad) { warn("not UTF-8, the rule is skipped"); return }
      if (q == t && t ~ /^[A-Za-z][A-Za-z0-9-]*,/ && t !~ /: | #|:$| $/) { print indent "- " t; return }
      print indent "- \"" coded(slashed(t)) "\""
    }
    # quoted prints the scalar of s in quotes q, or gives 0 where it is none.
    function quoted(s, q,    i, c, k, h, out, odd) {
      for (i = 2; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == q) {
          if (q == "\047" && substr(s, i + 1, 1) == q) { out = out q; i++; continue }
          if (substr(s, i + 1) !~ /^[ \t]*(#.*)?$/) return 0
          if (odd != "") warn("not a YAML escape, taken as it is:" odd)
          if (q == "\047") { put(out); return 1 }
          bad = 0; out = coded(out)
          if (bad) warn("not UTF-8, the rule is skipped"); else print indent "- \"" out "\""
          return 1
        }
        if (c == "\\" && q == "\"") {
          c = substr(s, i + 1, 1)
          k = c == "x" ? 2 : c == "u" ? 4 : c == "U" ? 8 : 0
          h = tolower(substr(s, i + 2, k))
          if (k && length(h) == k && h !~ /[^0-9a-f]/ && h !~ /^(0000)?d[89a-f]..$/ && (k < 8 || h ~ /^00(0.|10)....$/) \
              || c != "" && index("0abtnvfre \"\\N_LP", c)) out = out "\\" substr(s, i + 1, k + 1)
          else if (c == "/" || c == "\047") out = out c # the core knows no "\/"
          else if (c == "\t") out = out "\\t"
          else { odd = odd " \\" c; out = out "\\\\"; continue }
          i += k + 1
          continue
        }
        out = out c
      }
      return 0
    }
    !rules { put($0); next }
    {
      if (NR == 1) sub(/^\357\273\277/, "")
      sub(/\r$/, ""); sub(/^[ \t]+/, "")
      if ($0 ~ /^payload:[ \t]*(#.*)?$/) next
      if ($0 ~ /^payload:/) { warn("skipped, every rule goes on a line of its own"); next }
      sub(/^-[ \t]+/, "")
      c = substr($0, 1, 1)
      if (c == "#" || (c == "\"" || c == "\047") && quoted($0, c)) next
      sub(/[ \t]#.*$/, ""); sub(/[ \t]+$/, "")
      if ($0 != "") put($0)
    }'
}
rule_file_items() {
  yaml_rules '      ' -v rules=1 -v from="${1##*/}" < "$1"
}
yaml_env_dq() {
  case "$1" in
    *\\\\*|*\\[uUx]*) printf '"%s"' "$(printf '%s' "$1" | sed 's/"/\\"/g')" ;;
    *) printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")" ;;
  esac
}

ruleset_remote_format() {
  local url="$1"
  local path

  case "$url" in
    http://*|https://*) ;;
    *) return 1 ;;
  esac

  path="${url%%\?*}"
  path="${path%%\#*}"
  path=$(printf '%s' "$path" | tr '[:upper:]' '[:lower:]')
  case "$path" in
    *.mrs) echo "mrs" ;;
    *.yaml|*.yml) echo "yaml" ;;
    *) return 1 ;;
  esac
}

qcompress_expected_len() {
  local bin_file="$1"
  local bytes

  bytes=$(od -An -t u1 -N 4 "$bin_file" 2>/dev/null) || return 1
  set -- $bytes
  [ "$#" -eq 4 ] || return 1
  echo $((($1 * 16777216) + ($2 * 65536) + ($3 * 256) + $4))
}

decoded_vpn_json_is_complete() {
  local json_file="$1"
  local expected_len="$2"
  local actual_len

  [ -s "$json_file" ] || return 1
  actual_len=$(wc -c < "$json_file" | tr -d ' ')
  if [ "$actual_len" != "$expected_len" ]; then
    if ! grep -q '"service_type"[[:space:]]*:[[:space:]]*"amnezia-premium"' "$json_file" 2>/dev/null; then
      return 1
    fi
  fi
  awk '
    {
      for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (c !~ /[ \t\r\n]/) {
          last = c
        }
      }
    }
    END {
      exit(last == "}" ? 0 : 1)
    }
  ' "$json_file" || return 1

  if grep -q '"containers"' "$json_file" 2>/dev/null && grep -q '"defaultContainer"' "$json_file" 2>/dev/null; then
    return 0
  fi

  grep -q '"service_type"[[:space:]]*:[[:space:]]*"amnezia-premium"' "$json_file" 2>/dev/null || return 1
  grep -q '"auth_data"' "$json_file" 2>/dev/null || return 1
  grep -q '"api_key"' "$json_file" 2>/dev/null || return 1
}

try_vpn_json_result() {
  local provider_name="$1"
  local method="$2"
  local json_file="$3"
  local expected_len="$4"
  local actual_len=0

  [ -f "$json_file" ] && actual_len=$(wc -c < "$json_file" | tr -d ' ')
  if decoded_vpn_json_is_complete "$json_file" "$expected_len"; then
    log "vpn:// $provider_name decoded by $method: $actual_len/$expected_len bytes"
    return 0
  fi

  log "vpn:// $provider_name $method produced incomplete JSON: $actual_len/$expected_len bytes"
  return 1
}

decode_vpn_url_to_json() {
  local url="$1"
  local out_json="$2"
  local tmp_prefix="$3"
  local provider_name="${4:-vpn}"
  local payload b64 mod
  local bin_file="${tmp_prefix}.bin"
  local zlib_file="${tmp_prefix}.zlib"
  local raw_file="${tmp_prefix}.raw"
  local gzip_file="${tmp_prefix}.gz"
  local bin_size raw_count expected_len

  payload="${url#vpn://}"
  b64=$(printf '%s' "$payload" | tr '_-' '/+')
  mod=$(( ${#b64} % 4 ))
  case "$mod" in
    2) b64="${b64}==" ;;
    3) b64="${b64}=" ;;
    1) return 1 ;;
  esac

  printf '%s' "$b64" | base64 -d > "$bin_file" 2>/dev/null || return 1
  expected_len=$(qcompress_expected_len "$bin_file") || return 1
  bin_size=$(wc -c < "$bin_file" | tr -d ' ')
  log "vpn:// $provider_name base64 ok: raw=$bin_size bytes, expected-json=$expected_len bytes"
  dd if="$bin_file" of="$zlib_file" bs=1 skip=4 >/dev/null 2>&1 || return 1

  gzip -dc "$zlib_file" > "$out_json" 2>/dev/null || true
  if try_vpn_json_result "$provider_name" "gzip-zlib" "$out_json" "$expected_len"; then
    return 0
  fi

  zcat "$zlib_file" > "$out_json" 2>/dev/null || true
  if try_vpn_json_result "$provider_name" "zcat-zlib" "$out_json" "$expected_len"; then
    return 0
  fi

  # qCompress stores a zlib stream after the 4-byte Qt length header.
  # BusyBox gzip/zcat may reject zlib headers, so wrap the raw deflate
  # payload into a tiny gzip stream. The dummy trailer makes gzip return
  # a checksum error after writing output; we accept the result if JSON
  # content was produced.
  raw_count=$((bin_size - 10))
  if [ "$raw_count" -gt 0 ]; then
    dd if="$bin_file" of="$raw_file" bs=1 skip=6 count="$raw_count" >/dev/null 2>&1 || return 1
    {
      printf '\037\213\010\000\000\000\000\000\000\003'
      cat "$raw_file"
      printf '\000\000\000\000\000\000\000\000'
    } > "$gzip_file"
    gzip -dc "$gzip_file" > "$out_json" 2>/dev/null || true
    if try_vpn_json_result "$provider_name" "gzip-raw-deflate" "$out_json" "$expected_len"; then
      return 0
    fi
  fi

  return 1
}

vpn_awg_value() {
  local last_file="$1"
  local json_file="$2"
  local key="$3"
  local value

  value=$(json_get_line "$last_file" "$key")
  [ -n "$value" ] || value=$(json_get "$last_file" "$key")
  [ -n "$value" ] || value=$(json_get "$json_file" "$key")
  printf '%s' "$value"
}

emit_vpn_wireguard_proxy() {
  local last_file="$1"
  local json_file="$2"
  local name="$3"
  local private_key client_ip server port public_key psk keepalive mtu
  local ip_v4="" ip_v6="" addr
  local jc jmin jmax s1 s2 s3 s4 h1 h2 h3 h4 i1 i2 i3 i4 i5 j1 j2 j3 itime
  local hp_key content_padding rekey_after rekey_timeout reject_after keepalive_timeout max_handshakes random_trailers disable_cookies awg3=0
  local has_awg_param=0

  private_key=$(vpn_awg_value "$last_file" "$json_file" "client_priv_key")
  [ -n "$private_key" ] || private_key=$(vpn_awg_value "$last_file" "$json_file" "private_key")
  client_ip=$(vpn_awg_value "$last_file" "$json_file" "client_ip")
  server=$(vpn_awg_value "$last_file" "$json_file" "hostName")
  port=$(vpn_awg_value "$last_file" "$json_file" "port")
  public_key=$(vpn_awg_value "$last_file" "$json_file" "server_pub_key")
  [ -n "$public_key" ] || public_key=$(vpn_awg_value "$last_file" "$json_file" "public_key")
  psk=$(vpn_awg_value "$last_file" "$json_file" "psk_key")
  keepalive=$(vpn_awg_value "$last_file" "$json_file" "persistent_keep_alive")
  mtu=$(vpn_awg_value "$last_file" "$json_file" "mtu")

  [ -n "$private_key" ] || return 1
  [ -n "$client_ip" ] || return 1
  [ -n "$server" ] || return 1
  [ -n "$port" ] || return 1
  [ -n "$public_key" ] || return 1

  OLDIFS=$IFS
  IFS=','
  for addr in $client_ip; do
    addr=$(echo "$addr" | sed 's/[[:space:]]//g')
    addr=${addr%%/*}
    if echo "$addr" | grep -q ':'; then
      [ -n "$ip_v6" ] && ip_v6="$ip_v6,"
      ip_v6="${ip_v6}${addr}"
    else
      [ -n "$ip_v4" ] && ip_v4="$ip_v4,"
      ip_v4="${ip_v4}${addr}"
    fi
  done
  IFS=$OLDIFS

  [ -n "$ip_v4$ip_v6" ] || return 1

  jc=$(vpn_awg_value "$last_file" "$json_file" "Jc")
  jmin=$(vpn_awg_value "$last_file" "$json_file" "Jmin")
  jmax=$(vpn_awg_value "$last_file" "$json_file" "Jmax")
  s1=$(vpn_awg_value "$last_file" "$json_file" "S1")
  s2=$(vpn_awg_value "$last_file" "$json_file" "S2")
  s3=$(vpn_awg_value "$last_file" "$json_file" "S3")
  s4=$(vpn_awg_value "$last_file" "$json_file" "S4")
  h1=$(vpn_awg_value "$last_file" "$json_file" "H1")
  h2=$(vpn_awg_value "$last_file" "$json_file" "H2")
  h3=$(vpn_awg_value "$last_file" "$json_file" "H3")
  h4=$(vpn_awg_value "$last_file" "$json_file" "H4")
  i1=$(vpn_awg_value "$last_file" "$json_file" "I1")
  i2=$(vpn_awg_value "$last_file" "$json_file" "I2")
  i3=$(vpn_awg_value "$last_file" "$json_file" "I3")
  i4=$(vpn_awg_value "$last_file" "$json_file" "I4")
  i5=$(vpn_awg_value "$last_file" "$json_file" "I5")
  j1=$(vpn_awg_value "$last_file" "$json_file" "J1")
  j2=$(vpn_awg_value "$last_file" "$json_file" "J2")
  j3=$(vpn_awg_value "$last_file" "$json_file" "J3")
  itime=$(vpn_awg_value "$last_file" "$json_file" "ITime")

  # AmneziaWG 3.0 — те же поля, что и в .conf, только из JSON конфигурации vpn://
  hp_key=$(vpn_awg_value "$last_file" "$json_file" "HeaderProtectionKey")
  content_padding=$(vpn_awg_value "$last_file" "$json_file" "ContentPaddingAddition")
  rekey_after=$(vpn_awg_value "$last_file" "$json_file" "RekeyAfterTime")
  rekey_timeout=$(vpn_awg_value "$last_file" "$json_file" "RekeyTimeout")
  reject_after=$(vpn_awg_value "$last_file" "$json_file" "RejectAfterTime")
  keepalive_timeout=$(vpn_awg_value "$last_file" "$json_file" "KeepaliveTimeout")
  max_handshakes=$(vpn_awg_value "$last_file" "$json_file" "MaxHandshakeAttempts")
  random_trailers=$(vpn_awg_value "$last_file" "$json_file" "RandomTrailers")
  [ -n "$random_trailers" ] || random_trailers=$(vpn_awg_value "$last_file" "$json_file" "random_trailers")
  [ -n "$random_trailers" ] || random_trailers=$(vpn_awg_value "$last_file" "$json_file" "randomTrailers")
  disable_cookies=$(vpn_awg_value "$last_file" "$json_file" "DisableCookies")
  [ -n "$disable_cookies" ] || disable_cookies=$(vpn_awg_value "$last_file" "$json_file" "disable_cookies")
  [ -n "$disable_cookies" ] || disable_cookies=$(vpn_awg_value "$last_file" "$json_file" "disableCookies")
  case "$(printf '%s' "$random_trailers" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on) random_trailers=true ;;
    0|false|no|off) random_trailers=false ;;
    *) random_trailers="" ;;
  esac
  case "$(printf '%s' "$disable_cookies" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on) disable_cookies=true ;;
    0|false|no|off) disable_cookies=false ;;
    *) disable_cookies="" ;;
  esac

  for v in "$hp_key" "$content_padding" "$rekey_after" "$rekey_timeout" "$reject_after" "$keepalive_timeout" "$max_handshakes" "$random_trailers" "$disable_cookies"; do
    [ -n "$v" ] && awg3=1
  done
  if [ "$awg3" -eq 1 ]; then
    # J1-J3/ITime вырезаны из 3.0, а неизвестный ключ UAPI роняет весь peer.
    j1=""; j2=""; j3=""; itime=""
  fi
  # 3.0 допускает диапазон, mihomo — только одно число.
  case "$keepalive" in
    *-*) keepalive="${keepalive%%-*}" ;;
  esac

  for v in i1 i2 i3 i4 i5; do
    eval val=\$$v
    case "$val" in
      \<*\>) ;;
      *) eval "$v=" ;;
    esac
  done

  for v in jc jmin jmax s1 s2 s3 s4 h1 h2 h3 h4 i1 i2 i3 i4 i5 j1 j2 j3 itime \
           hp_key content_padding rekey_after rekey_timeout reject_after keepalive_timeout max_handshakes random_trailers disable_cookies; do
    eval val=\$$v
    [ -n "$val" ] && has_awg_param=1
  done

  echo "  - name: \"$name\""
  echo "    type: wireguard"
  echo "    private-key: $private_key"
  echo "    server: $server"
  echo "    port: $port"
  [ -n "$ip_v4" ] && echo "    ip: $ip_v4"
  [ -n "$ip_v6" ] && echo "    ipv6: $ip_v6"
  echo "    public-key: $public_key"
  [ -n "$psk" ] && echo "    pre-shared-key: $psk"
  [ -n "$keepalive" ] && echo "    persistent-keepalive: $keepalive"
  [ -n "$mtu" ] && echo "    mtu: $mtu"
  echo "    allowed-ips: [\"0.0.0.0/0\", \"::/0\"]"
  echo "    udp: true"
  echo "    ip-stack:"
  echo "      mode: mips"
  echo "      congestion-controller: bbr3"

  if [ "$has_awg_param" -eq 1 ]; then
    echo "    amnezia-wg-option:"
    [ -n "$jc" ]     && echo "      jc: $jc"
    [ -n "$jmin" ]   && echo "      jmin: $jmin"
    [ -n "$jmax" ]   && echo "      jmax: $jmax"
    [ -n "$s1" ]     && echo "      s1: $s1"
    [ -n "$s2" ]     && echo "      s2: $s2"
    [ -n "$s3" ]     && echo "      s3: $s3"
    [ -n "$s4" ]     && echo "      s4: $s4"
    [ -n "$h1" ]     && echo "      h1: $h1"
    [ -n "$h2" ]     && echo "      h2: $h2"
    [ -n "$h3" ]     && echo "      h3: $h3"
    [ -n "$h4" ]     && echo "      h4: $h4"
    [ -n "$i1" ]     && printf '      i1: %s\n' "$(printf '%s' "$i1" | yaml_quote)"
    [ -n "$i2" ]     && printf '      i2: %s\n' "$(printf '%s' "$i2" | yaml_quote)"
    [ -n "$i3" ]     && printf '      i3: %s\n' "$(printf '%s' "$i3" | yaml_quote)"
    [ -n "$i4" ]     && printf '      i4: %s\n' "$(printf '%s' "$i4" | yaml_quote)"
    [ -n "$i5" ]     && printf '      i5: %s\n' "$(printf '%s' "$i5" | yaml_quote)"
    [ -n "$j1" ]     && echo "      j1: $j1"
    [ -n "$j2" ]     && echo "      j2: $j2"
    [ -n "$j3" ]     && echo "      j3: $j3"
    [ -n "$itime" ]  && echo "      itime: $itime"
    if [ "$awg3" -eq 1 ]; then
      echo "      version: 3"
      [ -n "$hp_key" ]            && printf '      header-protection-key: %s
'    "$(printf '%s' "$hp_key" | yaml_quote)"
      [ -n "$content_padding" ]   && printf '      content-padding-addition: %s
' "$(printf '%s' "$content_padding" | yaml_quote)"
      [ -n "$rekey_after" ]       && printf '      rekey-after-time: %s
'         "$(printf '%s' "$rekey_after" | yaml_quote)"
      [ -n "$rekey_timeout" ]     && printf '      rekey-timeout: %s
'            "$(printf '%s' "$rekey_timeout" | yaml_quote)"
      [ -n "$reject_after" ]      && printf '      reject-after-time: %s
'        "$(printf '%s' "$reject_after" | yaml_quote)"
      [ -n "$keepalive_timeout" ] && printf '      keepalive-timeout: %s
'        "$(printf '%s' "$keepalive_timeout" | yaml_quote)"
      [ -n "$max_handshakes" ]    && printf '      max-handshake-attempts: %s
'   "$(printf '%s' "$max_handshakes" | yaml_quote)"
      [ -n "$random_trailers" ]   && echo "      random-trailers: $random_trailers"
      [ -n "$disable_cookies" ]   && echo "      disable-cookies: $disable_cookies"
    fi
  fi
  echo ""
}

emit_vpn_xray_vless_proxy() {
  local last_file="$1"
  local name="$2"
  local server port uuid flow network security fingerprint servername public_key short_id spider_x

  grep -q '"protocol"[[:space:]]*:[[:space:]]*"vless"' "$last_file" 2>/dev/null || return 1

  server=$(json_get_line "$last_file" "address")
  port=$(json_get_line_after "$last_file" "address" "port")
  uuid=$(json_get_line "$last_file" "id")
  flow=$(json_get_line "$last_file" "flow")
  network=$(json_get_line "$last_file" "network")
  security=$(json_get_line "$last_file" "security")
  fingerprint=$(json_get_line "$last_file" "fingerprint")
  servername=$(json_get_line "$last_file" "serverName")
  public_key=$(json_get_line "$last_file" "publicKey")
  short_id=$(json_get_line "$last_file" "shortId")
  spider_x=$(json_get_line "$last_file" "spiderX")

  [ -n "$server" ] || return 1
  [ -n "$port" ] || return 1
  [ -n "$uuid" ] || return 1

  echo "  - name: \"$name\""
  echo "    type: vless"
  echo "    server: $server"
  echo "    port: $port"
  echo "    uuid: $uuid"
  [ -n "$network" ] && echo "    network: $network"
  [ -n "$flow" ] && echo "    flow: $flow"
  echo "    udp: true"

  case "$security" in
    tls|reality)
      echo "    tls: true"
      ;;
  esac

  [ -n "$servername" ] && echo "    servername: $servername"
  [ -n "$fingerprint" ] && echo "    client-fingerprint: $fingerprint"

  if [ "$security" = "reality" ]; then
    [ -n "$public_key" ] || return 1
    echo "    reality-opts:"
    echo "      public-key: $public_key"
    [ -n "$short_id" ] && echo "      short-id: $short_id"
    [ -n "$spider_x" ] && printf '      spider-x: %s\n' "$(printf '%s' "$spider_x" | yaml_quote)"
  fi
  echo ""
}

ovpn_directive_value() {
  local file="$1"
  local key="$2"
  local field_index="${3:-1}"

  awk -v key="$key" -v field_index="$field_index" '
    function strip_quotes(s) {
      gsub(/^"/, "", s)
      gsub(/"$/, "", s)
      gsub(/^'\''/, "", s)
      gsub(/'\''$/, "", s)
      return s
    }
    /^[[:space:]]*($|#|;)/ { next }
    {
      line = $0
      sub(/\r$/, "", line)
      sub(/^[[:space:]]+/, "", line)
      n = split(line, parts, /[[:space:]]+/)
      if (parts[1] == key && field_index <= n) {
        print strip_quotes(parts[field_index])
        exit
      }
    }
  ' "$file"
}

ovpn_extract_block() {
  local file="$1"
  local tag="$2"
  local out_file="$3"

  awk -v tag="$tag" '
    BEGIN {
      start = "<" tag ">"
      stop = "</" tag ">"
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line == stop) {
        in_block = 0
        exit
      }
      if (in_block) {
        print line
      }
      if (line == start) {
        in_block = 1
      }
    }
  ' "$file" > "$out_file"
  [ -s "$out_file" ]
}

ovpn_extract_pem_block() {
  local file="$1"
  local tag="$2"
  local out_file="$3"
  local raw_file="${out_file}.raw"

  ovpn_extract_block "$file" "$tag" "$raw_file" || return 1
  awk '
    /^-----BEGIN / { in_pem = 1 }
    in_pem { print }
    /^-----END / { exit }
  ' "$raw_file" > "$out_file"
  rm -f "$raw_file"
  [ -s "$out_file" ]
}

emit_yaml_block_file() {
  local key="$1"
  local file="$2"

  [ -s "$file" ] || return 1
  echo "    $key: |"
  sed 's/^/      /' "$file"
}

emit_vpn_openvpn_proxy() {
  local ovpn_file="$1"
  local name="$2"
  local tmp_prefix="$3"
  local server="" port="" proto="" dev="" cipher="" data_ciphers="" data_ciphers_fallback="" auth="" mtu="" username="" password="" comp_lzo="" key_direction="" ping="" ping_restart=""
  local ca_file cert_file key_file tls_auth_file tls_crypt_file tls_crypt_v2_file auth_user_file tls_source="" cipher_item="" data_ciphers_yaml=""

  grep -q '^[[:space:]]*remote[[:space:]]' "$ovpn_file" 2>/dev/null || return 1
  grep -q '^[[:space:]]*<ca>[[:space:]]*$' "$ovpn_file" 2>/dev/null || return 1

  server=$(ovpn_directive_value "$ovpn_file" "remote" 2)
  port=$(ovpn_directive_value "$ovpn_file" "remote" 3)
  proto=$(ovpn_directive_value "$ovpn_file" "proto" 2)
  [ -n "$proto" ] || proto=$(ovpn_directive_value "$ovpn_file" "remote" 4)
  dev=$(ovpn_directive_value "$ovpn_file" "dev" 2)
  cipher=$(ovpn_directive_value "$ovpn_file" "cipher" 2)
  data_ciphers=$(ovpn_directive_value "$ovpn_file" "data-ciphers" 2)
  data_ciphers_fallback=$(ovpn_directive_value "$ovpn_file" "data-ciphers-fallback" 2)
  auth=$(ovpn_directive_value "$ovpn_file" "auth" 2)
  comp_lzo=$(ovpn_directive_value "$ovpn_file" "comp-lzo" 2)
  mtu=$(ovpn_directive_value "$ovpn_file" "tun-mtu" 2)
  [ -n "$mtu" ] || mtu=$(ovpn_directive_value "$ovpn_file" "mtu" 2)
  key_direction=$(ovpn_directive_value "$ovpn_file" "key-direction" 2)
  [ -n "$key_direction" ] || key_direction=$(ovpn_directive_value "$ovpn_file" "tls-auth" 3)
  ping=$(ovpn_directive_value "$ovpn_file" "ping" 2)
  ping_restart=$(ovpn_directive_value "$ovpn_file" "ping-restart" 2)

  [ -n "$server" ] || return 1
  [ -n "$port" ] || port=1194
  case "$proto" in
    tcp-client|tcp-server|tcp4|tcp6) proto="tcp" ;;
    udp4|udp6) proto="udp" ;;
  esac
  case "$proto" in
    tcp|udp) ;;
    *) proto="udp" ;;
  esac
  [ -n "$dev" ] || dev="tun"
  auth=$(printf '%s' "$auth" | tr '[:lower:]' '[:upper:]')
  [ "$auth" = "SHA-1" ] && auth="SHA1"
  [ -n "$auth" ] || auth="SHA256"

  if [ -n "$cipher" ]; then
    for cipher_item in $(printf '%s' "$cipher" | tr ':,' '  '); do
      cipher_item=$(printf '%s' "$cipher_item" | tr '[:lower:]' '[:upper:]')
      [ "$cipher_item" = "AES-CBC" ] && cipher_item="AES-128-CBC"
      case "$cipher_item" in
        AES-128-GCM|AES-192-GCM|AES-256-GCM|AES-128-CBC|AES-192-CBC|AES-256-CBC|CHACHA20-POLY1305)
          cipher="$cipher_item"
          break
          ;;
      esac
    done
  fi
  case "$key_direction" in 0|1) ;; *) key_direction="" ;; esac
  case "$ping" in *[!0-9]*|'') ping="" ;; esac
  case "$ping_restart" in *[!0-9]*|'') ping_restart="" ;; esac

  if [ -n "$data_ciphers" ]; then
    for cipher_item in $(printf '%s' "$data_ciphers" | tr ':,' '  '); do
      cipher_item=$(printf '%s' "$cipher_item" | tr '[:lower:]' '[:upper:]')
      [ "$cipher_item" = "AES-CBC" ] && cipher_item="AES-128-CBC"
      case "$cipher_item" in
        AES-128-GCM|AES-192-GCM|AES-256-GCM|AES-128-CBC|AES-192-CBC|AES-256-CBC|CHACHA20-POLY1305)
          [ -n "$data_ciphers_yaml" ] && data_ciphers_yaml="$data_ciphers_yaml, "
          data_ciphers_yaml="$data_ciphers_yaml\"$cipher_item\""
          ;;
      esac
    done
  fi
  if [ -n "$data_ciphers_fallback" ]; then
    data_ciphers_fallback=$(printf '%s' "$data_ciphers_fallback" | tr '[:lower:]' '[:upper:]')
    [ "$data_ciphers_fallback" = "AES-CBC" ] && data_ciphers_fallback="AES-128-CBC"
    case "$data_ciphers_fallback" in
      AES-128-GCM|AES-192-GCM|AES-256-GCM|AES-128-CBC|AES-192-CBC|AES-256-CBC|CHACHA20-POLY1305) ;;
      *) data_ciphers_fallback="" ;;
    esac
  fi
  comp_lzo=$(printf '%s' "$comp_lzo" | tr '[:upper:]' '[:lower:]')

  ca_file="${tmp_prefix}.ca"
  cert_file="${tmp_prefix}.cert"
  key_file="${tmp_prefix}.key"
  tls_auth_file="${tmp_prefix}.tls-auth"
  tls_crypt_file="${tmp_prefix}.tls-crypt"
  tls_crypt_v2_file="${tmp_prefix}.tls-crypt-v2"
  auth_user_file="${tmp_prefix}.auth_user"

  ovpn_extract_pem_block "$ovpn_file" "ca" "$ca_file" || return 1
  ovpn_extract_pem_block "$ovpn_file" "cert" "$cert_file" || true
  ovpn_extract_pem_block "$ovpn_file" "key" "$key_file" || true
  if ovpn_extract_pem_block "$ovpn_file" "tls-crypt-v2" "$tls_crypt_v2_file"; then
    tls_source="tls-crypt-v2"
  elif ovpn_extract_pem_block "$ovpn_file" "tls-crypt" "$tls_crypt_file"; then
    tls_source="tls-crypt"
  elif ovpn_extract_pem_block "$ovpn_file" "tls-auth" "$tls_auth_file"; then
    tls_source="tls-auth"
  fi

  if ovpn_extract_block "$ovpn_file" "auth-user-pass" "$auth_user_file"; then
    username=$(sed -n '1p' "$auth_user_file")
    password=$(sed -n '2p' "$auth_user_file")
  fi

  if [ ! -s "$cert_file" ] || [ ! -s "$key_file" ]; then
    [ -n "$username" ] || return 1
    [ -n "$password" ] || return 1
  fi

  echo "  - name: \"$name\""
  echo "    type: openvpn"
  echo "    server: $server"
  echo "    port: $port"
  echo "    proto: $proto"
  [ -n "$username" ] && printf '    username: %s\n' "$(printf '%s' "$username" | yaml_quote)"
  [ -n "$password" ] && printf '    password: %s\n' "$(printf '%s' "$password" | yaml_quote)"
  emit_yaml_block_file "ca" "$ca_file"
  [ -s "$cert_file" ] && emit_yaml_block_file "cert" "$cert_file"
  [ -s "$key_file" ] && emit_yaml_block_file "key" "$key_file"
  [ -s "$tls_auth_file" ] && emit_yaml_block_file "tls-auth" "$tls_auth_file"
  [ "$tls_source" = "tls-auth" ] && [ -n "$key_direction" ] && echo "    key-direction: $key_direction"
  [ -s "$tls_crypt_file" ] && emit_yaml_block_file "tls-crypt" "$tls_crypt_file"
  [ -s "$tls_crypt_v2_file" ] && emit_yaml_block_file "tls-crypt-v2" "$tls_crypt_v2_file"
  echo "    dev: $dev"
  case "$cipher" in
    AES-128-GCM|AES-192-GCM|AES-256-GCM|AES-128-CBC|AES-192-CBC|AES-256-CBC|CHACHA20-POLY1305) echo "    cipher: $cipher" ;;
  esac
  [ -n "$data_ciphers_yaml" ] && echo "    data-ciphers: [$data_ciphers_yaml]"
  [ -n "$data_ciphers_fallback" ] && echo "    data-ciphers-fallback: $data_ciphers_fallback"
  case "$auth" in
    MD5|SHA1|SHA256|SHA384|SHA512) echo "    auth: $auth" ;;
  esac
  case "$comp_lzo" in
    yes|no|adaptive) echo "    comp-lzo: \"$comp_lzo\"" ;;
  esac
  [ -n "$mtu" ] && echo "    mtu: $mtu"
  [ "$proto" = "udp" ] && echo "    udp: true"
  [ -n "$ping" ] && echo "    ping: $ping"
  [ -n "$ping_restart" ] && echo "    ping-restart: $ping_restart"
  echo "    ip-stack:"
  echo "      mode: mips"
  echo "      congestion-controller: bbr3"
  echo ""

  return 0
}

toml_string_value() {
  local file="$1"
  local key="$2"

  awk -v key="$key" '
    /^[[:space:]]*($|#)/ { next }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line !~ "^[[:space:]]*" key "[[:space:]]*=") next
      sub(/^[^=]*=[[:space:]]*/, "", line)
      if (line ~ /^"""/) next
      if (line ~ /^"/) {
        sub(/^"/, "", line)
        sub(/"[[:space:]]*(#.*)?$/, "", line)
        print line
        exit
      }
      sub(/[[:space:]]*(#.*)?$/, "", line)
      print line
      exit
    }
  ' "$file"
}

toml_bool_value() {
  local file="$1"
  local key="$2"

  toml_string_value "$file" "$key" | tr '[:upper:]' '[:lower:]'
}

toml_first_array_string() {
  local file="$1"
  local key="$2"

  awk -v key="$key" '
    /^[[:space:]]*($|#)/ { next }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line !~ "^[[:space:]]*" key "[[:space:]]*=") next
      sub(/^[^=]*=[[:space:]]*/, "", line)
      if (match(line, /"[^"]+"/)) {
        out = substr(line, RSTART + 1, RLENGTH - 2)
        print out
        exit
      }
    }
  ' "$file"
}

toml_multiline_string_file() {
  local file="$1"
  local key="$2"
  local out_file="$3"

  awk -v key="$key" '
    /^[[:space:]]*($|#)/ && !in_block { next }
    {
      line = $0
      sub(/\r$/, "", line)
      if (!in_block) {
        if (line !~ "^[[:space:]]*" key "[[:space:]]*=") next
        sub(/^[^=]*=[[:space:]]*/, "", line)
        if (line !~ /^"""/) next
        sub(/^"""/, "", line)
        in_block = 1
        if (line == "") next
      }
      if (in_block) {
        if (line ~ /"""/) {
          sub(/""".*$/, "", line)
          if (line != "") print line
          exit
        }
        print line
      }
    }
  ' "$file" > "$out_file"
  [ -s "$out_file" ]
}

split_host_port() {
  local addr="$1"
  local host_file="$2"
  local port_file="$3"
  local host="" port=""

  case "$addr" in
    \[*\]:*)
      host="${addr%%]:*}"
      host="${host#[}"
      port="${addr##*:}"
      ;;
    *:*)
      host="${addr%:*}"
      port="${addr##*:}"
      ;;
    *)
      host="$addr"
      port=""
      ;;
  esac

  printf '%s' "$host" > "$host_file"
  printf '%s' "$port" > "$port_file"
}

emit_trusttunnel_proxy() {
  local toml_file="$1"
  local name="$2"
  local tmp_prefix="$3"
  local hostname="" address="" server="" port="" username="" password="" skip_verify="" protocol="" custom_sni=""
  local host_file="${tmp_prefix}.host"
  local port_file="${tmp_prefix}.port"

  hostname=$(toml_string_value "$toml_file" "hostname")
  address=$(toml_first_array_string "$toml_file" "addresses")
  username=$(toml_string_value "$toml_file" "username")
  password=$(toml_string_value "$toml_file" "password")
  custom_sni=$(toml_string_value "$toml_file" "custom_sni")
  skip_verify=$(toml_bool_value "$toml_file" "skip_verification")
  protocol=$(toml_string_value "$toml_file" "upstream_protocol" | tr '[:upper:]' '[:lower:]')

  [ -n "$address" ] || address="$hostname:443"
  split_host_port "$address" "$host_file" "$port_file"
  server=$(cat "$host_file" 2>/dev/null)
  port=$(cat "$port_file" 2>/dev/null)
  [ -n "$server" ] || server="$hostname"
  [ -n "$port" ] || port="443"

  [ -n "$server" ] || return 1
  [ -n "$username" ] || return 1
  [ -n "$password" ] || return 1

  echo "  - name: \"$name\""
  echo "    type: trusttunnel"
  echo "    server: $server"
  echo "    port: $port"
  printf '    username: %s\n' "$(printf '%s' "$username" | yaml_quote)"
  printf '    password: %s\n' "$(printf '%s' "$password" | yaml_quote)"
  if [ -n "$custom_sni" ]; then
    printf '    sni: %s\n' "$(printf '%s' "$custom_sni" | yaml_quote)"
  elif [ -n "$hostname" ] && [ "$hostname" != "$server" ]; then
    printf '    sni: %s\n' "$(printf '%s' "$hostname" | yaml_quote)"
  fi
  [ "$skip_verify" = "true" ] && echo "    skip-cert-verify: true"
  if [ "$protocol" = "http3" ]; then
    echo "    quic: true"
    echo "    congestion-controller: bbr"
  fi
  echo "    health-check: true"
  echo "    udp: true"
  echo ""
}

generate_trusttunnel_providers() {
  local tt_providers=""
  if ls "$TRUSTTUNNEL_DIR"/*.toml >/dev/null 2>&1; then
    for conf in "$TRUSTTUNNEL_DIR"/*.toml; do
      [ ! -f "$conf" ] && continue
      local tt_name=$(provider_name trusttunnel "$conf")
      local tt_yaml="${RUNTIME_DIR}/${tt_name}.yaml"

      if {
        echo "proxies:"
        emit_trusttunnel_proxy "$conf" "$tt_name" "${RUNTIME_DIR}/${tt_name}.trusttunnel"
      } > "$tt_yaml"; then

        cat >> "$CONFIG_YAML" <<EOF
  ${tt_name}:
    type: file
    path: $RUNTIME_DIR/${tt_name}.yaml
EOF
emit_provider_override "$tt_name" >> "$CONFIG_YAML"
        health_check_block >> "$CONFIG_YAML"
        tt_providers="${tt_providers} ${tt_name}"
      else
        rm -f "$tt_yaml"
      fi
    done
  fi
  echo "$tt_providers"
}

generate_openvpn_providers() {
  local ovpn_providers=""
  if ls "$OPENVPN_DIR"/*.ovpn >/dev/null 2>&1 || ls "$OPENVPN_DIR"/*.conf >/dev/null 2>&1; then
    for conf in "$OPENVPN_DIR"/*.ovpn "$OPENVPN_DIR"/*.conf; do
      [ ! -f "$conf" ] && continue
      local ovpn_name=$(provider_name openvpn "$conf")
      local ovpn_yaml="${RUNTIME_DIR}/${ovpn_name}.yaml"

      if {
        echo "proxies:"
        emit_vpn_openvpn_proxy "$conf" "$ovpn_name" "${RUNTIME_DIR}/${ovpn_name}.openvpn"
      } > "$ovpn_yaml"; then

        cat >> "$CONFIG_YAML" <<EOF
  ${ovpn_name}:
    type: file
    path: $RUNTIME_DIR/${ovpn_name}.yaml
EOF
emit_provider_override "$ovpn_name" >> "$CONFIG_YAML"
        health_check_block >> "$CONFIG_YAML"
        ovpn_providers="${ovpn_providers} ${ovpn_name}"
      else
        rm -f "$ovpn_yaml"
      fi
    done
  fi
  echo "$ovpn_providers"
}

vpn_json_is_amnezia_premium() {
  local json_file="$1"

  grep -q '"service_type"[[:space:]]*:[[:space:]]*"amnezia-premium"' "$json_file" 2>/dev/null || return 1
  grep -q '"auth_data"' "$json_file" 2>/dev/null || return 1
  grep -q '"api_key"' "$json_file" 2>/dev/null || return 1
}

amnezia_bool_true() {
  case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

amnezia_provider_env() {
  local provider_name="$1"
  local suffix="$2"
  local fallback="${3:-}"
  local value

  value=$(printenv "${provider_name}_${suffix}" 2>/dev/null || true)
  [ -n "$value" ] || value="$fallback"
  printf '%s' "$value"
}

amnezia_uuid_file() {
  local file="$1"

  if [ ! -s "$file" ]; then
    mkdir -p "$(dirname "$file")"
    if [ -r /proc/sys/kernel/random/uuid ]; then
      cat /proc/sys/kernel/random/uuid > "$file"
    else
      od -An -N16 -tx1 /dev/urandom | tr -d ' \n' | \
        sed -E 's/^(.{8})(.{4})(.{4})(.{4})(.{12})$/\1-\2-\3-\4-\5/' > "$file"
    fi
  fi

  cat "$file"
}

amnezia_random_uuid() {
  if [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  else
    od -An -N16 -tx1 /dev/urandom | tr -d ' \n' | \
      sed -E 's/^(.{8})(.{4})(.{4})(.{4})(.{12})$/\1-\2-\3-\4-\5/'
  fi
}

amnezia_premium_gateway_public_key() {
  if [ -n "$AMNEZIA_PREMIUM_PUBLIC_KEY_FILE" ] && [ -s "$AMNEZIA_PREMIUM_PUBLIC_KEY_FILE" ]; then
    cat "$AMNEZIA_PREMIUM_PUBLIC_KEY_FILE"
    return
  fi

  return 1
}

amnezia_base64_file() {
  base64 "$1" | tr -d '\r\n'
}

amnezia_hex_file() {
  od -An -tx1 -v "$1" | tr -d ' \r\n'
}

amnezia_generate_wg_keys() {
  local state_dir="$1"
  local pem_file="$state_dir/x25519.pem"
  local priv_der="$state_dir/private.der"
  local pub_der="$state_dir/public.der"

  if [ -s "$state_dir/privatekey" ] && [ -s "$state_dir/publickey" ]; then
    return 0
  fi

  command -v openssl >/dev/null 2>&1 || return 1
  mkdir -p "$state_dir"
  openssl genpkey -algorithm X25519 -out "$pem_file" >/dev/null 2>&1 || { rm -f "$pem_file" "$priv_der" "$pub_der"; return 1; }
  openssl pkey -in "$pem_file" -outform DER -out "$priv_der" >/dev/null 2>&1 || { rm -f "$pem_file" "$priv_der" "$pub_der"; return 1; }
  openssl pkey -in "$pem_file" -pubout -outform DER -out "$pub_der" >/dev/null 2>&1 || { rm -f "$pem_file" "$priv_der" "$pub_der"; return 1; }
  tail -c 32 "$priv_der" | base64 | tr -d '\r\n' > "$state_dir/privatekey"
  tail -c 32 "$pub_der" | base64 | tr -d '\r\n' > "$state_dir/publickey"
  rm -f "$pem_file" "$priv_der" "$pub_der"
}

amnezia_premium_cleanup_tmp() {
  local state_dir="$1"

  rm -f "$state_dir/.aes.key" "$state_dir/.aes.iv" "$state_dir/.aes.salt" \
    "$state_dir/.payload.json" "$state_dir/.key.json" "$state_dir/.gateway.pem" \
    "$state_dir/.key_payload.bin" "$state_dir/.api_payload.bin" "$state_dir/.request.json" \
    "$state_dir/.response.bin" "$state_dir/.response.json" "$state_dir/.native.conf" \
    "$state_dir/.native.conf.new" "$state_dir/.proxy_endpoints.b64" \
    "$state_dir/.proxy_endpoints.bin" "$state_dir/.proxy_endpoints.json"
}

amnezia_timeout_cmd() {
  local seconds="$1"
  shift

  if command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
  else
    "$@"
  fi
}

amnezia_parse_ipv4() {
  awk '
    {
      line = $0
      gsub(/[^0-9.]/, " ", line)
      n = split(line, parts, /[[:space:]]+/)
      for (i = 1; i <= n; i++) {
        if (parts[i] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print parts[i]
      }
    }
  '
}

amnezia_resolve_doh() {
  local host="$1"
  local spec ip sni path out tmp_path seen=""

  command -v openssl >/dev/null 2>&1 || return 0
  for spec in $AMNEZIA_PREMIUM_DOH_SERVERS; do
    ip="${spec%%|*}"
    spec="${spec#*|}"
    sni="${spec%%|*}"
    path="${spec#*|}"
    tmp_path=$(printf '%s' "$path" | sed "s/%s/$host/g")
    out=$(
      {
        printf 'GET %s HTTP/1.1\r\n' "$tmp_path"
        printf 'Host: %s\r\n' "$sni"
        printf 'Accept: application/dns-json\r\n'
        printf 'Connection: close\r\n'
        printf '\r\n'
      } | amnezia_timeout_cmd "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" \
        openssl s_client -quiet -connect "$ip:443" -servername "$sni" \
          -verify_return_error -verify_hostname "$sni" 2>/dev/null || true
    )
    for resolved in $(printf '%s\n' "$out" | amnezia_parse_ipv4); do
      [ "$resolved" = "$ip" ] && continue
      case " $seen " in *" $resolved "*) continue ;; esac
      seen="$seen $resolved"
      log "Amnezia Premium resolved $host via DoH $sni@$ip: $resolved" >&2
      printf '%s\n' "$resolved"
    done
  done
}

amnezia_resolve_public_dns() {
  local host="$1"
  local dns out ip seen=""

  for ip in $(amnezia_resolve_doh "$host"); do
    case " $seen " in *" $ip "*) continue ;; esac
    seen="$seen $ip"
    printf '%s\n' "$ip"
  done

  command -v nslookup >/dev/null 2>&1 || return 0
  for dns in $AMNEZIA_PREMIUM_DNS_SERVERS; do
    out=$(amnezia_timeout_cmd "$AMNEZIA_PREMIUM_DNS_TIMEOUT" nslookup "$host" "$dns" 2>/dev/null || true)
    for ip in $(printf '%s\n' "$out" | awk '
      {
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $i
        }
      }
    '); do
      [ "$ip" = "$dns" ] && continue
      case " $seen " in *" $ip "*) continue ;; esac
      seen="$seen $ip"
      log "Amnezia Premium resolved $host via DNS $dns: $ip" >&2
      printf '%s\n' "$ip"
    done
  done
}

amnezia_base64url_text() {
  printf '%s' "$1" | base64 | tr -d '=\r\n' | tr '+/' '-_'
}

amnezia_gateway_public_key_text() {
  amnezia_premium_gateway_public_key | sed 's/\r$//' | awk '{ if (NR > 1) printf "\n"; printf "%s", $0 }'
}

amnezia_proxy_storage_paths() {
  local service_type="$1"
  local user_country_code="$2"
  local storage_name

  if [ -n "$service_type" ] && [ -n "$user_country_code" ]; then
    storage_name="endpoints-$service_type-$user_country_code"
    printf '%s.json\n' "$(amnezia_base64url_text "$storage_name")"
  fi
  printf '%s\n' "endpoints.json"
}

amnezia_proxy_urls() {
  local state_dir="$1"
  local service_type="$2"
  local user_country_code="$3"
  local base_url path url enc_file bin_file json_file key_hash key_hex iv_hex endpoint seen=""

  enc_file="$state_dir/.proxy_endpoints.b64"
  bin_file="$state_dir/.proxy_endpoints.bin"
  json_file="$state_dir/.proxy_endpoints.json"
  key_hash=$(amnezia_gateway_public_key_text | openssl dgst -sha512 -hex 2>/dev/null | awk '{print $NF}')
  [ -n "$key_hash" ] || return 0
  key_hex=$(printf '%s' "$key_hash" | cut -c1-64)
  iv_hex=$(printf '%s' "$key_hash" | cut -c65-96)

  for path in $(amnezia_proxy_storage_paths "$service_type" "$user_country_code"); do
    for base_url in $AMNEZIA_PREMIUM_PROXY_STORAGE_URLS; do
      url="${base_url%/}/$path"
      rm -f "$enc_file" "$bin_file" "$json_file"
      amnezia_timeout_cmd "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" wget -q -T "$AMNEZIA_PREMIUM_DNS_TIMEOUT" -O "$enc_file" "$url" 2>/dev/null || true
      [ -s "$enc_file" ] || continue
      base64 -d "$enc_file" > "$bin_file" 2>/dev/null || continue
      openssl enc -d -aes-256-cbc -K "$key_hex" -iv "$iv_hex" \
        -in "$bin_file" -out "$json_file" >/dev/null 2>&1 || continue
      [ -s "$json_file" ] || continue
      log "Amnezia Premium loaded proxy endpoints from $url" >&2
      for endpoint in $(tr '",' '\012' < "$json_file" | grep -E '^https?://' 2>/dev/null); do
        case " $seen " in *" $endpoint "*) continue ;; esac
        seen="$seen $endpoint"
        printf '%s\n' "$endpoint"
      done
      [ -n "$seen" ] && return 0
    done
  done
}

amnezia_http_post() {
  local url="$1"
  local body_file="$2"
  local out_file="$3"
  local request_id="$4"
  local state_dir="${5:-}"
  local service_type="${6:-}"
  local user_country_code="${7:-}"
  local tmp_http="${out_file}.http"
  local proto rest host port path body_len status ip resolved_url resolved_any proxy_url proxy_endpoint
  local active_proxy_file active_proxy_url

  rm -f "$out_file" "$tmp_http"
  case "$url" in
    http://*) proto="http"; rest="${url#http://}" ;;
    https://*) proto="https"; rest="${url#https://}" ;;
    *) return 1 ;;
  esac
  host="${rest%%/*}"
  path="/${rest#*/}"
  [ "$path" = "/$rest" ] && path="/"
  case "$host" in
    *:*) port="${host##*:}"; host="${host%%:*}" ;;
    *) [ "$proto" = "https" ] && port=443 || port=80 ;;
  esac

  status=1
  active_proxy_file="$state_dir/active_proxy_endpoint"
  if [ -n "$state_dir" ] && [ -s "$active_proxy_file" ]; then
    active_proxy_url=$(head -n 1 "$active_proxy_file" | tr -d '\r\n')
    if [ -n "$active_proxy_url" ]; then
      rm -f "$out_file"
      proxy_endpoint="${active_proxy_url%/}$path"
      log "Amnezia Premium trying cached gateway proxy $active_proxy_url"
      amnezia_timeout_cmd "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" wget -q -T "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" -O "$out_file" \
        --header="Content-Type: application/json" \
        --header="X-Client-Request-ID: $request_id" \
        --post-data="$(cat "$body_file")" "$proxy_endpoint" 2>/dev/null
      status=$?
      if [ "$status" -eq 0 ] || [ -s "$out_file" ]; then
        return "$status"
      fi
      rm -f "$active_proxy_file"
      log "Warning: Amnezia Premium cached gateway proxy failed, probing gateway paths"
    fi
  fi

  if [ "$proto" = "http" ]; then
    resolved_any=0
    for ip in $(amnezia_resolve_public_dns "$host"); do
      resolved_any=1
      rm -f "$out_file"
      resolved_url="$proto://$ip:$port$path"
      log "Amnezia Premium trying gateway $host via $ip"
      amnezia_timeout_cmd "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" wget -q -T "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" -O "$out_file" \
        --header="Host: $host" \
        --header="Content-Type: application/json" \
        --header="X-Client-Request-ID: $request_id" \
        --post-data="$(cat "$body_file")" "$resolved_url" 2>/dev/null
      status=$?
      if [ "$status" -eq 0 ] || [ -s "$out_file" ]; then
        [ -n "$state_dir" ] && rm -f "$active_proxy_file"
        return "$status"
      fi
    done
    [ "$resolved_any" -eq 0 ] && log "Warning: Amnezia Premium could not resolve $host via DoH/public DNS fallback"
  fi

  if [ -n "$state_dir" ]; then
    for proxy_url in $(amnezia_proxy_urls "$state_dir" "$service_type" "$user_country_code"); do
      rm -f "$out_file"
      proxy_endpoint="${proxy_url%/}$path"
      log "Amnezia Premium trying gateway proxy $proxy_url"
      amnezia_timeout_cmd "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" wget -q -T "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" -O "$out_file" \
        --header="Content-Type: application/json" \
        --header="X-Client-Request-ID: $request_id" \
        --post-data="$(cat "$body_file")" "$proxy_endpoint" 2>/dev/null
      status=$?
      if [ "$status" -eq 0 ] || [ -s "$out_file" ]; then
        printf '%s\n' "$proxy_url" > "$active_proxy_file"
        return "$status"
      fi
    done
  fi

  rm -f "$out_file"
  log "Amnezia Premium trying gateway $host via system DNS"
  amnezia_timeout_cmd "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" wget -q -T "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" -O "$out_file" \
    --header="Content-Type: application/json" \
    --header="X-Client-Request-ID: $request_id" \
    --post-data="$(cat "$body_file")" "$url" 2>/dev/null
  status=$?
  if [ "$status" -eq 0 ] || [ -s "$out_file" ]; then
    [ -n "$state_dir" ] && rm -f "$active_proxy_file"
    return "$status"
  fi

  body_len=$(wc -c < "$body_file" | tr -d ' ')

  if [ "$proto" = "https" ]; then
    {
      printf 'POST %s HTTP/1.1\r\n' "$path"
      printf 'Host: %s\r\n' "$host"
      printf 'Content-Type: application/json\r\n'
      printf 'X-Client-Request-ID: %s\r\n' "$request_id"
      printf 'Content-Length: %s\r\n' "$body_len"
      printf 'Connection: close\r\n'
      printf '\r\n'
      cat "$body_file"
    } |
    amnezia_timeout_cmd "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" openssl s_client -quiet -connect "$host:$port" -servername "$host" 2>/dev/null
  fi > "$tmp_http" 2>/dev/null || true

  if [ ! -s "$tmp_http" ] && [ "$proto" = "http" ]; then
    # BusyBox nc is not guaranteed, but use it if present because openssl
    # cannot speak plain HTTP without a TLS peer.
    if command -v nc >/dev/null 2>&1; then
      {
        printf 'POST %s HTTP/1.1\r\n' "$path"
        printf 'Host: %s\r\n' "$host"
        printf 'Content-Type: application/json\r\n'
        printf 'X-Client-Request-ID: %s\r\n' "$request_id"
        printf 'Content-Length: %s\r\n' "$body_len"
        printf 'Connection: close\r\n'
        printf '\r\n'
        cat "$body_file"
      } | amnezia_timeout_cmd "$AMNEZIA_PREMIUM_HTTP_TIMEOUT" nc "$host" "$port" > "$tmp_http" 2>/dev/null || true
    fi
  fi

  if [ -s "$tmp_http" ]; then
    awk '{ line=$0; sub(/\r$/, "", line); if (body) print $0; if (line == "") body=1 }' "$tmp_http" > "$out_file"
  fi
  return "$status"
}

amnezia_premium_revoke_native_config() {
  local provider_name="$1"
  local state_dir="$2"
  local api_key="$3"
  local service_protocol="$4"
  local user_country_code="$5"
  local server_country_code="$6"
  local uuid key_bin iv_bin salt_bin key_hex iv_hex key_b64 iv_b64 salt_b64
  local payload_json key_json pub_pem key_payload_bin api_payload_bin
  local key_payload api_payload req_json response_bin response_json gateway endpoint
  local request_id http_status response_size

  [ -n "$server_country_code" ] || return 0
  command -v openssl >/dev/null 2>&1 || return 1
  command -v wget >/dev/null 2>&1 || return 1

  uuid=$(amnezia_uuid_file "$state_dir/installation_uuid")
  key_bin="$state_dir/.aes.key"
  iv_bin="$state_dir/.aes.iv"
  salt_bin="$state_dir/.aes.salt"
  payload_json="$state_dir/.payload.json"
  key_json="$state_dir/.key.json"
  pub_pem="$state_dir/.gateway.pem"
  key_payload_bin="$state_dir/.key_payload.bin"
  api_payload_bin="$state_dir/.api_payload.bin"
  req_json="$state_dir/.request.json"
  response_bin="$state_dir/.response.bin"
  response_json="$state_dir/.response.json"
  amnezia_premium_cleanup_tmp "$state_dir"

  openssl rand 32 > "$key_bin" || { amnezia_premium_cleanup_tmp "$state_dir"; return 1; }
  openssl rand 32 > "$iv_bin" || { amnezia_premium_cleanup_tmp "$state_dir"; return 1; }
  openssl rand 8 > "$salt_bin" || { amnezia_premium_cleanup_tmp "$state_dir"; return 1; }
  key_hex=$(amnezia_hex_file "$key_bin")
  iv_hex=$(od -An -tx1 -N 16 -v "$iv_bin" | tr -d ' \r\n')
  key_b64=$(amnezia_base64_file "$key_bin")
  iv_b64=$(amnezia_base64_file "$iv_bin")
  salt_b64=$(amnezia_base64_file "$salt_bin")

  cat > "$payload_json" <<EOF
{"os_version":"$AMNEZIA_PREMIUM_OS_VERSION","app_version":"$AMNEZIA_PREMIUM_APP_VERSION","app_language":"$AMNEZIA_PREMIUM_APP_LANGUAGE","installation_uuid":"$uuid","user_country_code":"$user_country_code","server_country_code":"$server_country_code","service_type":"amnezia-premium","service_protocol":"$service_protocol","auth_data":{"api_key":"$api_key"}}
EOF
  cat > "$key_json" <<EOF
{"aes_key":"$key_b64","aes_iv":"$iv_b64","aes_salt":"$salt_b64"}
EOF
  amnezia_premium_gateway_public_key > "$pub_pem" || {
    log "ERROR: $provider_name Amnezia Premium gateway public key is missing: $AMNEZIA_PREMIUM_PUBLIC_KEY_FILE"
    amnezia_premium_cleanup_tmp "$state_dir"
    return 1
  }

  openssl pkeyutl -encrypt -pubin -inkey "$pub_pem" -pkeyopt rsa_padding_mode:pkcs1 \
    -in "$key_json" -out "$key_payload_bin" >/dev/null 2>&1 || { amnezia_premium_cleanup_tmp "$state_dir"; return 1; }
  openssl enc -aes-256-cbc -K "$key_hex" -iv "$iv_hex" -nosalt \
    -in "$payload_json" -out "$api_payload_bin" >/dev/null 2>&1 || { amnezia_premium_cleanup_tmp "$state_dir"; return 1; }

  key_payload=$(amnezia_base64_file "$key_payload_bin")
  api_payload=$(amnezia_base64_file "$api_payload_bin")
  printf '{"key_payload":"%s","api_payload":"%s"}' "$key_payload" "$api_payload" > "$req_json"

  gateway="${AMNEZIA_PREMIUM_GATEWAY%/}"
  endpoint="$gateway/v1/revoke_native_config"
  log "Revoking old Amnezia Premium native config for $provider_name: country=$server_country_code"
  request_id="$uuid"
  amnezia_http_post "$endpoint" "$req_json" "$response_bin" "$request_id" "$state_dir" "amnezia-premium" "$user_country_code"
  http_status=$?
  response_size=0
  [ -e "$response_bin" ] && response_size=$(wc -c < "$response_bin" 2>/dev/null | tr -d ' ')
  if [ "$http_status" -ne 0 ]; then
    log "Warning: $provider_name Amnezia Premium revoke request failed: wget_status=$http_status response_bytes=${response_size:-0}"
    if [ ! -s "$response_bin" ]; then
      amnezia_premium_cleanup_tmp "$state_dir"
      return 1
    fi
  fi

  openssl enc -d -aes-256-cbc -K "$key_hex" -iv "$iv_hex" -nosalt \
    -in "$response_bin" -out "$response_json" >/dev/null 2>&1 || true
  if [ -s "$response_json" ] && grep -q '"http_status"' "$response_json" 2>/dev/null; then
    if grep -q '"http_status"[[:space:]]*:[[:space:]]*200' "$response_json" 2>/dev/null; then
      log "Revoked old Amnezia Premium native config for $provider_name: country=$server_country_code"
    fi
    if ! grep -q '"http_status"[[:space:]]*:[[:space:]]*\(200\|404\)' "$response_json" 2>/dev/null; then
      log "Warning: $provider_name Amnezia Premium revoke returned: $(tr -d '\r\n' < "$response_json" | cut -c1-220)"
    fi
  fi

  amnezia_premium_cleanup_tmp "$state_dir"
}

amnezia_premium_post_native_config() {
  local provider_name="$1"
  local state_dir="$2"
  local api_key="$3"
  local service_protocol="$4"
  local user_country_code="$5"
  local server_country_code="$6"
  local out_conf="$7"
  local endpoint gateway uuid private_key public_key key_hash key_hash_file old_country old_key_hash key_work_dir
  local cache_valid refresh_existing
  local key_bin iv_bin salt_bin key_hex iv_hex key_b64 iv_b64 salt_b64
  local payload_json key_json pub_pem key_payload_bin api_payload_bin
  local key_payload api_payload req_json response_bin response_json config_tmp out_tmp
  local request_id http_status response_size

  command -v openssl >/dev/null 2>&1 || { log "ERROR: $provider_name Amnezia Premium requires openssl"; return 1; }
  command -v wget >/dev/null 2>&1 || { log "ERROR: $provider_name Amnezia Premium requires wget"; return 1; }

  mkdir -p "$state_dir"
  amnezia_premium_cleanup_tmp "$state_dir"
  rm -rf "$state_dir/.next_keys"
  key_work_dir=""
  uuid=$(amnezia_uuid_file "$state_dir/installation_uuid")
  amnezia_generate_wg_keys "$state_dir" || { log "ERROR: $provider_name failed to generate X25519 keys"; return 1; }
  private_key=$(cat "$state_dir/privatekey")
  public_key=$(cat "$state_dir/publickey")

  key_hash=$(printf '%s|%s|%s|%s|%s|%s|rotating-key-v1' "$api_key" "$service_protocol" "$user_country_code" "$server_country_code" "$uuid" "$public_key" | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')
  key_hash_file="$state_dir/api_key.sha256"
  old_key_hash=$(cat "$key_hash_file" 2>/dev/null || true)
  cache_valid=false
  if [ -s "$out_conf" ] && [ -n "$old_key_hash" ] && [ "$old_key_hash" = "$key_hash" ]; then
    cache_valid=true
  fi
  if amnezia_bool_true "$cache_valid"; then
    log "Using cached Amnezia Premium native config for $provider_name"
    return 0
  fi

  old_country=$(cat "$state_dir/server_country_code" 2>/dev/null || true)
  refresh_existing=false
  if [ -s "$out_conf" ]; then
    if [ "$old_country" != "$server_country_code" ] || [ "$old_key_hash" != "$key_hash" ]; then
      refresh_existing=true
    fi
  fi

  if amnezia_bool_true "$refresh_existing"; then
    key_work_dir="$state_dir/.next_keys"
    rm -rf "$key_work_dir"
    mkdir -p "$key_work_dir"
    amnezia_generate_wg_keys "$key_work_dir" || { rm -rf "$key_work_dir"; log "ERROR: $provider_name failed to rotate X25519 keys"; return 1; }
    private_key=$(cat "$key_work_dir/privatekey")
    public_key=$(cat "$key_work_dir/publickey")
    key_hash=$(printf '%s|%s|%s|%s|%s|%s|rotating-key-v1' "$api_key" "$service_protocol" "$user_country_code" "$server_country_code" "$uuid" "$public_key" | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')
    log "Prepared new Amnezia Premium keypair for $provider_name"
  fi

  key_bin="$state_dir/.aes.key"
  iv_bin="$state_dir/.aes.iv"
  salt_bin="$state_dir/.aes.salt"
  payload_json="$state_dir/.payload.json"
  key_json="$state_dir/.key.json"
  pub_pem="$state_dir/.gateway.pem"
  key_payload_bin="$state_dir/.key_payload.bin"
  api_payload_bin="$state_dir/.api_payload.bin"
  req_json="$state_dir/.request.json"
  response_bin="$state_dir/.response.bin"
  response_json="$state_dir/.response.json"
  config_tmp="$state_dir/.native.conf"
  out_tmp="$state_dir/.native.conf.new"
  amnezia_premium_cleanup_tmp "$state_dir"
  rm -f "$out_tmp"

  openssl rand 32 > "$key_bin" || { [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"; amnezia_premium_cleanup_tmp "$state_dir"; return 1; }
  openssl rand 32 > "$iv_bin" || { [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"; amnezia_premium_cleanup_tmp "$state_dir"; return 1; }
  openssl rand 8 > "$salt_bin" || { [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"; amnezia_premium_cleanup_tmp "$state_dir"; return 1; }
  key_hex=$(amnezia_hex_file "$key_bin")
  iv_hex=$(od -An -tx1 -N 16 -v "$iv_bin" | tr -d ' \r\n')
  key_b64=$(amnezia_base64_file "$key_bin")
  iv_b64=$(amnezia_base64_file "$iv_bin")
  salt_b64=$(amnezia_base64_file "$salt_bin")

  cat > "$payload_json" <<EOF
{"os_version":"$AMNEZIA_PREMIUM_OS_VERSION","app_version":"$AMNEZIA_PREMIUM_APP_VERSION","app_language":"$AMNEZIA_PREMIUM_APP_LANGUAGE","installation_uuid":"$uuid","user_country_code":"$user_country_code","server_country_code":"$server_country_code","service_type":"amnezia-premium","service_protocol":"$service_protocol","auth_data":{"api_key":"$api_key"},"public_key":"$public_key"}
EOF
  cat > "$key_json" <<EOF
{"aes_key":"$key_b64","aes_iv":"$iv_b64","aes_salt":"$salt_b64"}
EOF
  amnezia_premium_gateway_public_key > "$pub_pem" || {
    log "ERROR: $provider_name Amnezia Premium gateway public key is missing: $AMNEZIA_PREMIUM_PUBLIC_KEY_FILE"
    [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
    amnezia_premium_cleanup_tmp "$state_dir"
    return 1
  }

  openssl pkeyutl -encrypt -pubin -inkey "$pub_pem" -pkeyopt rsa_padding_mode:pkcs1 \
    -in "$key_json" -out "$key_payload_bin" >/dev/null 2>&1 || { [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"; amnezia_premium_cleanup_tmp "$state_dir"; return 1; }
  openssl enc -aes-256-cbc -K "$key_hex" -iv "$iv_hex" -nosalt \
    -in "$payload_json" -out "$api_payload_bin" >/dev/null 2>&1 || { [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"; amnezia_premium_cleanup_tmp "$state_dir"; return 1; }

  key_payload=$(amnezia_base64_file "$key_payload_bin")
  api_payload=$(amnezia_base64_file "$api_payload_bin")
  printf '{"key_payload":"%s","api_payload":"%s"}' "$key_payload" "$api_payload" > "$req_json"

  gateway="${AMNEZIA_PREMIUM_GATEWAY%/}"
  endpoint="$gateway/v1/native_config"
  log "Requesting Amnezia Premium native config for $provider_name: country=${server_country_code:-auto}"
  request_id="$uuid"
  amnezia_http_post "$endpoint" "$req_json" "$response_bin" "$request_id" "$state_dir" "amnezia-premium" "$user_country_code"
  http_status=$?
  response_size=0
  [ -e "$response_bin" ] && response_size=$(wc -c < "$response_bin" 2>/dev/null | tr -d ' ')
  if [ "$http_status" -ne 0 ]; then
    log "ERROR: $provider_name Amnezia Premium gateway request failed: wget_status=$http_status response_bytes=${response_size:-0}"
    if [ ! -s "$response_bin" ]; then
      if [ -s "$out_conf" ]; then
        log "Warning: $provider_name keeping cached Amnezia Premium native config after gateway request failure"
        rm -f "$out_tmp"
        [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
        amnezia_premium_cleanup_tmp "$state_dir"
        return 0
      fi
      [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
      amnezia_premium_cleanup_tmp "$state_dir"
      return 1
    fi
  fi

  openssl enc -d -aes-256-cbc -K "$key_hex" -iv "$iv_hex" -nosalt \
    -in "$response_bin" -out "$response_json" >/dev/null 2>&1 || {
    log "ERROR: $provider_name Amnezia Premium response decrypt failed: response_bytes=${response_size:-0} preview=$(tr -cd '[:print:]\r\n\t' < "$response_bin" | tr -d '\r\n' | cut -c1-220)"
    if [ -s "$out_conf" ]; then
      log "Warning: $provider_name keeping cached Amnezia Premium native config after decrypt failure"
      rm -f "$out_tmp"
      [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
      amnezia_premium_cleanup_tmp "$state_dir"
      return 0
    fi
    [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
    amnezia_premium_cleanup_tmp "$state_dir"
    return 1
  }

  if grep -q '"http_status"' "$response_json" 2>/dev/null && \
    ! grep -q '"http_status"[[:space:]]*:[[:space:]]*\(200\|201\)' "$response_json" 2>/dev/null; then
    log "ERROR: $provider_name Amnezia Premium gateway error: $(tr -d '\r\n' < "$response_json" | cut -c1-220)"
    if [ -s "$out_conf" ]; then
      log "Warning: $provider_name keeping cached Amnezia Premium native config after gateway error"
      rm -f "$out_tmp"
      [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
      amnezia_premium_cleanup_tmp "$state_dir"
      return 0
    fi
    [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
    amnezia_premium_cleanup_tmp "$state_dir"
    return 1
  fi

  json_get "$response_json" "config" > "$config_tmp"
  if [ ! -s "$config_tmp" ]; then
    log "ERROR: $provider_name Amnezia Premium response has no native config"
    if [ -s "$out_conf" ]; then
      log "Warning: $provider_name keeping cached Amnezia Premium native config after empty response"
      rm -f "$out_tmp"
      [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
      amnezia_premium_cleanup_tmp "$state_dir"
      return 0
    fi
    rm -f "$out_tmp"
    [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
    amnezia_premium_cleanup_tmp "$state_dir"
    return 1
  fi

  sed "s|\$WIREGUARD_CLIENT_PRIVATE_KEY|$private_key|g" "$config_tmp" > "$out_tmp"
  if [ ! -s "$out_tmp" ]; then
    log "ERROR: $provider_name Amnezia Premium rendered native config is empty"
    if [ -s "$out_conf" ]; then
      log "Warning: $provider_name keeping cached Amnezia Premium native config after render failure"
      rm -f "$out_tmp"
      [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
      amnezia_premium_cleanup_tmp "$state_dir"
      return 0
    fi
    rm -f "$out_tmp"
    [ -n "$key_work_dir" ] && rm -rf "$key_work_dir"
    amnezia_premium_cleanup_tmp "$state_dir"
    return 1
  fi
  mv "$out_tmp" "$out_conf"
  if amnezia_bool_true "$refresh_existing" && [ -n "$key_work_dir" ] && [ -s "$key_work_dir/privatekey" ] && [ -s "$key_work_dir/publickey" ]; then
    mv "$key_work_dir/privatekey" "$state_dir/privatekey"
    mv "$key_work_dir/publickey" "$state_dir/publickey"
    rm -rf "$key_work_dir"
    log "Rotated Amnezia Premium keypair for $provider_name"
  fi
  printf '%s' "$key_hash" > "$key_hash_file"
  printf '%s' "$server_country_code" > "$state_dir/server_country_code"

  if amnezia_bool_true "$refresh_existing"; then
    if [ -n "$old_country" ] && [ "$old_country" != "$server_country_code" ]; then
      amnezia_premium_revoke_native_config "$provider_name" "$state_dir" "$api_key" "$service_protocol" "$user_country_code" "$old_country" || true
    fi
  fi

  amnezia_premium_cleanup_tmp "$state_dir"
  log "Saved Amnezia Premium native config for $provider_name"
}

generate_amnezia_premium_provider() {
  local json_file="$1"
  local provider_name="$2"
  local yaml_file="$3"
  local api_key service_protocol user_country_code server_country_code state_dir conf_file

  vpn_json_is_amnezia_premium "$json_file" || return 1

  api_key=$(json_get "$json_file" "api_key")
  service_protocol=$(json_get "$json_file" "service_protocol")
  user_country_code=$(json_get "$json_file" "user_country_code")
  [ -n "$service_protocol" ] || service_protocol="awg"
  [ -n "$user_country_code" ] || user_country_code="ru"
  server_country_code=$(amnezia_provider_env "$provider_name" "AMNEZIA_COUNTRY" "")

  [ -n "$api_key" ] || return 1
  [ "$service_protocol" = "awg" ] || {
    log "ERROR: $provider_name Amnezia Premium protocol '$service_protocol' is not supported yet"
    return 1
  }

  state_dir="$AMNEZIA_PREMIUM_DIR/$provider_name"
  conf_file="$state_dir/native.conf"
  amnezia_premium_post_native_config "$provider_name" "$state_dir" "$api_key" "$service_protocol" \
    "$user_country_code" "$server_country_code" "$conf_file" || return 1

  {
    echo "proxies:"
    parse_awg_config "$conf_file" "$provider_name"
  } > "$yaml_file"
  log "Converted $provider_name Amnezia Premium native config"
}

generate_vpn_provider() {
  local url="$1"
  local provider_name="$2"
  local yaml_file="$3"
  local tmp_prefix="$CONFIG_DIR/.${provider_name}_vpn"
  local json_file="${tmp_prefix}.json"
  local last_file="${tmp_prefix}.last.json"
  local conf_file="${tmp_prefix}.conf"
  local count=0

  rm -f "${tmp_prefix}."*

  if ! decode_vpn_url_to_json "$url" "$json_file" "$tmp_prefix" "$provider_name"; then
    log "ERROR: $provider_name vpn:// decode failed"
    return 1
  fi

  if vpn_json_is_amnezia_premium "$json_file"; then
    if generate_amnezia_premium_provider "$json_file" "$provider_name" "$yaml_file"; then
      rm -f "${tmp_prefix}."*
      return 0
    fi
    rm -f "${tmp_prefix}."*
    return 1
  fi

  echo "proxies:" > "$yaml_file"
  echo "0" > "${tmp_prefix}.count"

  json_strings_by_key "$json_file" "last_config" | while IFS= read -r last_raw; do
    [ -z "$last_raw" ] && continue

    printf '%s' "$last_raw" | json_unescape > "$last_file"

    count_file="${tmp_prefix}.count"
    count=$(cat "$count_file" 2>/dev/null || echo 0)
    count=$((count + 1))
    if [ "$count" -eq 1 ]; then
      proxy_name="$provider_name"
    else
      proxy_name="${provider_name}_${count}"
    fi

    if emit_vpn_wireguard_proxy "$last_file" "$json_file" "$proxy_name" >> "$yaml_file"; then
      echo "$count" > "$count_file"
      continue
    fi

    if emit_vpn_xray_vless_proxy "$last_file" "$proxy_name" >> "$yaml_file"; then
      echo "$count" > "$count_file"
      continue
    fi

    json_strings_by_key "$last_file" "config" | while IFS= read -r cfg_raw; do
      [ -z "$cfg_raw" ] && continue

      printf '%s' "$cfg_raw" | json_unescape > "$conf_file"

      if grep -q '^\[Interface\]' "$conf_file" && grep -q '^\[Peer\]' "$conf_file"; then
        count=$(cat "$count_file" 2>/dev/null || echo 0)
        count=$((count + 1))
        if [ "$count" -eq 1 ]; then
          parse_awg_config "$conf_file" "$provider_name" >> "$yaml_file"
        else
          parse_awg_config "$conf_file" "${provider_name}_${count}" >> "$yaml_file"
        fi
        echo "$count" > "$count_file"
        continue
      fi

      if grep -q '^[[:space:]]*remote[[:space:]]' "$conf_file" && grep -q '^[[:space:]]*<ca>[[:space:]]*$' "$conf_file"; then
        count=$(cat "$count_file" 2>/dev/null || echo 0)
        count=$((count + 1))
        if [ "$count" -eq 1 ]; then
          proxy_name="$provider_name"
        else
          proxy_name="${provider_name}_${count}"
        fi
        if emit_vpn_openvpn_proxy "$conf_file" "$proxy_name" "${tmp_prefix}.openvpn" >> "$yaml_file"; then
          echo "$count" > "$count_file"
          continue
        fi
      fi
    done
  done

  count=$(cat "${tmp_prefix}.count" 2>/dev/null || echo 0)
  rm -f "${tmp_prefix}."*

  if [ "$count" -eq 0 ]; then
    log "ERROR: $provider_name vpn:// has no supported WireGuard/AmneziaWG/VLESS/OpenVPN config"
    return 1
  fi

  log "Converted $provider_name vpn:// configs: $count"
  return 0
}

generate_awg_providers() {
  local awg_providers=""
  if ls "$AWG_DIR"/*.conf >/dev/null 2>&1; then
    for conf in "$AWG_DIR"/*.conf; do
      [ ! -f "$conf" ] && continue
      local awg_name=$(provider_name awg "$conf")
      local awg_yaml="${RUNTIME_DIR}/${awg_name}.yaml"

      {
        echo "proxies:"
        parse_awg_config "$conf" "$awg_name"
      } > "$awg_yaml"

      cat >> "$CONFIG_YAML" <<EOF
  ${awg_name}:
    type: file
    path: $RUNTIME_DIR/${awg_name}.yaml
EOF
emit_provider_override "$awg_name" >> "$CONFIG_YAML"
    health_check_block >> "$CONFIG_YAML"
      awg_providers="${awg_providers} ${awg_name}"
    done
  fi
  echo "$awg_providers"
}

# Имя провайдера для файла, из таблицы www/lib/provider_names.sh.
provider_name() {
  local name
  name=$(provider_name_in "$PROVIDER_NAMES" "$1" "$(basename "$2")")
  case "$(basename "$2")" in
    "$name".*) ;;
    *) log "The provider of $2 is named '$name'" ;;
  esac
  printf '%s' "$name"
}

# ------------------- MOUNTED PROXIES -------------------
generate_mounted_providers() {
  local mounted_providers=""
  if ls "$PROXIES_DIR"/*.yaml >/dev/null 2>&1 || ls "$PROXIES_DIR"/*.yml >/dev/null 2>&1; then
    for yaml_file in "$PROXIES_DIR"/*.yaml "$PROXIES_DIR"/*.yml; do
      [ ! -f "$yaml_file" ] && continue
      local provider_name=$(provider_name proxy "$yaml_file")
      # Reference the mounted file directly — no copy to flash needed.
      cat >> "$CONFIG_YAML" <<EOF
  ${provider_name}:
    type: file
    path: $(yaml_single "$yaml_file")
EOF
emit_provider_override "$provider_name" reality >> "$CONFIG_YAML"
      health_check_block >> "$CONFIG_YAML"
      mounted_providers="${mounted_providers} ${provider_name}"
    done
  fi
  echo "$mounted_providers"
}

# --- Списки DNS-серверов из env ---
# Список приходит одной env через запятую. Пустая env (или список из одних
# разделителей) откатывается на $2 — встроенный список контейнера.
dns_list_lines() {
  _dll_val="$1"
  [ -n "$(printf '%s' "$_dll_val" | tr -d ' ,')" ] || _dll_val="$2"
  printf '%s' "$_dll_val" | tr ',' '\n' | \
    sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' | sed 's/^/    - /'
}

# --- Списки исключений сниффера ---
# В отличие от DNS-серверов эти значения приходится закавычивать: домен вида
# *.example.com начинается с '*', а это в YAML признак алиаса, и без кавычек
# ядро на такой строке падает. Одинарная кавычка внутри удваивается.
sniffer_skip_section() {
  [ -n "$(printf '%s' "$2" | tr -d ' ,')" ] || return 0
  echo "  $1:"
  printf '%s\n' "$2" | tr ',' '\n' \
    | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' \
    | while IFS= read -r _sss_item; do
        printf "    - '%s'\n" "$(printf '%s' "$_sss_item" | sed "s/'/''/g")"
      done
}

generate_sniffer_skips() {
  sniffer_skip_section "skip-src-address" "$SNIFFER_SKIP_SRC_ADDRESS"
  sniffer_skip_section "skip-dst-address" "$SNIFFER_SKIP_DST_ADDRESS"
  sniffer_skip_section "skip-domain" "$SNIFFER_SKIP_DOMAIN"
}

# Хост DNS-сервера из строки любого поддерживаемого вида: 1.1.1.1,
# tls://1.1.1.1:853, https://dns.google/dns-query#params, [2606:4700::1111]:853.
# Псевдо-серверы (system, dhcp://, rcode://) адреса не имеют и пропускаются.
dns_server_host() {
  _dsh="${1%%#*}"
  case "$_dsh" in
    system|system://*|dhcp://*|rcode://*) return 0 ;;
  esac
  case "$_dsh" in
    *://*) _dsh="${_dsh#*://}" ;;
  esac
  _dsh="${_dsh%%/*}"
  _dsh="${_dsh%%\?*}"
  case "$_dsh" in
    \[*\]*)
      _dsh="${_dsh#\[}"
      _dsh="${_dsh%%\]*}"
      ;;
    *:*:*) ;;
    *:*) _dsh="${_dsh%:*}" ;;
  esac
  [ -n "$_dsh" ] || return 0
  printf '%s' "$_dsh"
}

# Одно правило DNS_ruleset для одного сервера. Для literal-адресов нужен
# no-resolve, иначе mihomo пойдёт резолвить их же через этот DNS.
dns_server_rule() {
  _dsr="$(dns_server_host "$1")"
  [ -n "$_dsr" ] || return 0
  case "$_dsr" in
    *:*)        printf 'IP-CIDR,%s/128,no-resolve\n' "$_dsr" ;;
    *[!0-9.]*)  printf 'DOMAIN,%s\n' "$_dsr" ;;
    *)          printf 'IP-CIDR,%s/32,no-resolve\n' "$_dsr" ;;
  esac
}

# Payload DNS_ruleset целиком выводится из default-nameserver и nameserver:
# весь DNS-трафик к этим адресам должен уходить в группу DNS. Значения по
# умолчанию тех же env дают прежний набор серверов. proxy-server-nameserver
# сюда не входит: parseNameServer вызывается для него с respectRules=false,
# то есть эти запросы правила маршрутизации не проходят в принципе.
# Дубликаты убираются с сохранением порядка.
dns_ruleset_payload() {
  {
    for _drp in "$DNS_DEFAULT_NAMESERVER" "$DNS_NAMESERVER"; do
      printf '%s\n' "$_drp" | tr ',' '\n' | \
        sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' | while IFS= read -r _dri; do
          dns_server_rule "$_dri"
        done
    done
  } | awk '!seen[$0]++'
}

#   NAMESERVER_POLICY="domain1#dns1,domain2#dns2"
generate_nameserver_policy() {
  has_output=false

  if [ -n "${NAMESERVER_POLICY:-}" ]; then
    has_output=true
  fi

  if [ -n "$DNS_POLICY" ]; then
    has_output=true
  fi

  [ "$has_output" = false ] && return

  echo "  nameserver-policy:"

  if [ -n "${NAMESERVER_POLICY:-}" ]; then
    OLDIFS=$IFS
    IFS=','
    for raw in $NAMESERVER_POLICY; do
      item=$(printf '%s' "$raw" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
      [ -z "$item" ] && continue
      case "$item" in
        *#*) ;;
        *) log "Skipping invalid NAMESERVER_POLICY item: $item"; continue ;;
      esac
      domain=${item%%#*}
      dns=${item#*#}
      [ -z "$domain" ] || [ -z "$dns" ] && continue
      printf "    '%s': '%s'\n" "$domain" "$dns"
    done
    IFS=$OLDIFS
  fi

  if [ -n "$DNS_POLICY" ]; then
    printf '%s\n' "$DNS_POLICY"
  fi
}

# env по имени интерфейса: eth1_GATEWAY или ETH1_GATEWAY, veth-lan -> VETH_LAN_
iface_env_name() {
  printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9_]/_/g'
}

iface_env() {
  _ie_val=$(printenv "$1$2" 2>/dev/null || true)
  [ -n "$_ie_val" ] || _ie_val=$(printenv "$(iface_env_name "$1")$2" 2>/dev/null || true)
  [ -n "$_ie_val" ] || return 1
  printf '%s' "$_ie_val"
}

# $1 = ip, $2 = сеть/префикс. По октетам: сдвиг на 24 переполнит long на armv5.
ip_in_net() {
  _n_len="${2#*/}"
  case "$_n_len" in ''|*[!0-9]*) return 1 ;; esac
  [ "$_n_len" -le 32 ] || return 1
  IFS=. read -r _a1 _a2 _a3 _a4 <<EOF
$1
EOF
  IFS=. read -r _b1 _b2 _b3 _b4 <<EOF
${2%%/*}
EOF
  for _o in 1 2 3 4; do
    eval "_x=\$_a$_o; _y=\$_b$_o"
    case "$_x" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_x" -le 255 ] || return 1
    _bits=$(( _n_len - (_o - 1) * 8 ))
    if [ "$_bits" -ge 8 ]; then
      [ "$_x" = "$_y" ] || return 1
    elif [ "$_bits" -le 0 ]; then
      break
    else
      _m=$(( 255 << (8 - _bits) & 255 ))
      [ $(( _x & _m )) -eq $(( _y & _m )) ] || return 1
    fi
  done
  return 0
}

# GATEWAY1, GATEWAY2, ... (GATEWAY без номера — подмена шлюза, не выход)
iface_gateway_suffixes() {
  printenv | cut -d= -f1 | awk -v a="$1" -v b="$(iface_env_name "$1")" '
    $0 ~ "^(" a "|" b ")_GATEWAY[0-9]+$" { sub(/^.*_GATEWAY/, "GATEWAY"); print }
  ' | sort -u -V
}

prepare_interface_routes() {
  local i=200
  local iface route_line network mask net_addr gw

  for iface in $(ip -o link show up | awk -F': ' '/link\/ether/ {gsub(/@.*$/,"",$2); if($2!="lo" && $2!~/^hs5t/ && $2!="Meta") print $2}'); do
    route_line=$(ip route list dev "$iface" proto kernel scope link | head -n1)
    [ -z "$route_line" ] && { i=$((i+1)); continue; }
    network=$(echo "$route_line" | awk '{print $1}')
    mask=$(echo "$network" | cut -d/ -f2)
    net_addr=$(echo "$network" | cut -d/ -f1)
    if [ "$mask" -eq 31 ] || [ "$mask" -eq 32 ]; then
      gw_auto="$net_addr"
    else
      gw_auto=$(echo "$net_addr" | awk -F. '{printf "%d.%d.%d.%d", $1, $2, $3, $4+1}')
    fi
    gw=$(iface_env "$iface" "_GATEWAY") || true
    if [ -n "$gw" ] && ! ip_in_net "$gw" "$network"; then
      log "$iface: gateway $gw is outside $network, using derived $gw_auto" >&2
      gw=""
    fi
    [ -n "$gw" ] || gw="$gw_auto"

    if [ "$i" -eq 200 ]; then
      ip route del default 2>/dev/null || true
      ip route replace default via "$gw" dev "$iface"
    else
      ip route replace default via "$gw" dev "$iface" table $i
      ip rule del table $i 2>/dev/null || true
      ip rule add fwmark $i table $i pref 150
    fi
    i=$((i+1))
  done
}

# ===== Registries =====

DEFINED_GROUPS=""
DEFINED_RULESETS=""
DEFINED_RULES=""
DNS_POLICY=""

add_dns_policy() {
  local rule="$1"
  local dns="$2"
  if [ -z "$DNS_POLICY" ]; then
    DNS_POLICY="    '$rule': '$dns'"
  else
    DNS_POLICY="$DNS_POLICY
    '$rule': '$dns'"
  fi
}


group_defined() {
  case " $DEFINED_GROUPS " in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}

register_group() {
  DEFINED_GROUPS="$DEFINED_GROUPS $1"
}

ruleset_defined() {
  case " $DEFINED_RULESETS " in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}

register_ruleset() {
  DEFINED_RULESETS="$DEFINED_RULESETS $1"
}

rule_defined() {
  case "$DEFINED_RULES" in
    *"|$1|"*) return 0 ;;
    *) return 1 ;;
  esac
}

add_rule() {
  local rule="$1"
  local prio="$2"
  if ! rule_defined "$rule"; then
    DEFINED_RULES="${DEFINED_RULES}|$rule|"
    all_rules="$all_rules
$prio|$rule"
  fi
}

# Выражение override-expr под выбранный режим MLKEM. Условие смотрит на
# reality-opts, а не на тип прокси: этот блок есть у vless, vmess и trojan,
# у остальных его нет, и select их просто пропустит.
mlkem_expr() {
  case "$1" in
    auto)
      printf '%s' '(select(.["reality-opts"] != null and .["reality-opts"]["support-x25519mlkem768"] == null) | .["reality-opts"]["support-x25519mlkem768"]) = true'
      ;;
    true)
      printf '%s' '(select(.["reality-opts"] != null) | .["reality-opts"]["support-x25519mlkem768"]) = true'
      ;;
    false)
      printf '%s' '(select(.["reality-opts"] != null) | .["reality-opts"]["support-x25519mlkem768"]) = false'
      ;;
  esac
}

# $2 = reality, если провайдер может нести REALITY-узлы: только тогда к нему
# применяется политика MLKEM. У локальных провайдеров (awg, openvpn, socks,
# zapret, byedpi) REALITY быть не может, и засорять их конфиг незачем.
emit_provider_override() {
  local name="$1"
  local reality="${2:-}"
  local dialer add_prefix add_suffix user_exprs expr_list mlkem mlkem_line

  dialer=$(printenv "${name}_DIALER_PROXY" 2>/dev/null || true)
  add_prefix=$(printenv "${name}_ADDITIONAL_PREFIX" 2>/dev/null || true)
  add_suffix=$(printenv "${name}_ADDITIONAL_SUFFIX" 2>/dev/null || true)

  # Свои выражения идут первыми, MLKEM дописывается последним: каждое
  # следующее выражение видит результат предыдущих.
  expr_list=""
  user_exprs=$(printenv "${name}_OVERRIDE_EXPR" 2>/dev/null || true)
  if [ -n "$user_exprs" ]; then
    expr_list=$(printf '%s\n' "$user_exprs" | tr '#' '\n' \
      | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' || true)
  fi

  if [ -n "$reality" ]; then
    mlkem=$(printenv "${name}_MLKEM" 2>/dev/null || true)
    [ -n "$mlkem" ] || mlkem="${REALITY_MLKEM:-auto}"
    mlkem_line=$(mlkem_expr "$(printf '%s' "$mlkem" | tr '[:upper:]' '[:lower:]')")
    if [ -n "$mlkem_line" ]; then
      expr_list="${expr_list:+$expr_list
}$mlkem_line"
    fi
  fi

  if [ -n "$dialer" ] || [ -n "$add_prefix" ] || [ -n "$add_suffix" ] || [ -n "$expr_list" ]; then
    echo "    override:"
    [ -n "$dialer" ]     && echo "      dialer-proxy: $dialer"
    [ -n "$add_prefix" ] && echo "      additional-prefix: $(yaml_env_dq "$add_prefix")"
    [ -n "$add_suffix" ] && echo "      additional-suffix: $(yaml_env_dq "$add_suffix")"
    if [ -n "$expr_list" ]; then
      echo "      override-expr:"
      # В выражениях есть двойные кавычки, поэтому в YAML они идут в одинарных,
      # а одинарная кавычка внутри удваивается.
      printf '%s\n' "$expr_list" | while IFS= read -r _ove; do
        [ -n "$_ove" ] || continue
        printf "        - '%s'\n" "$(printf '%s' "$_ove" | sed "s/'/''/g")"
      done
    fi
  fi
}

parse_wg_dst() {
  echo "$ZAPRET2_WG_DST" | tr ',' '\n' | sed '/^$/d'
}

setup_forward_nft() {
  [ -z "$ZAPRET2_WG_DST" ] && [ "$TPROXY_ON" = "true" ] && return 0

  echo "Applying forward firewall..."

  nft add table inet forward 2>/dev/null || true
  nft add chain inet forward forward '{
    type filter hook forward priority filter;
    policy drop;
  }' 2>/dev/null || true
  nft add rule inet forward forward \
    ct state { established, related, untracked } \
    accept
  nft add rule inet forward forward \
    ct state invalid \
    drop

  if [ "$TPROXY_ON" != "true" ]; then
    nft add rule inet forward forward \
      iifname "$iface" oifname "Meta" meta l4proto udp \
      accept
  fi

  sysctl -w net.ipv4.ip_forward=1
}

apply_zapret2_wg_nft() {

  [ -z "$ZAPRET2_WG_DST" ] && return 0

  echo "Applying ZAPRET2 WG rules..."

  local table="zapret2_wg"
  local mark="0x25"
  local queue="250"

  nft add table inet $table 2>/dev/null || true

  nft add chain inet $table pre '{
    type filter hook prerouting priority mangle;
    policy accept;
  }' 2>/dev/null || true


  echo "$ZAPRET2_WG_DST" | tr ',' '\n' | while read -r ep; do

    [ -z "$ep" ] && continue

    ip="${ep%%:*}"
    port="${ep##*:}"

    echo "WG endpoint: $ip:$port"

    nft add rule inet forward forward \
      iifname "$iface" ip daddr $ip udp dport $port \
      accept

    nft add rule inet $table pre \
      ip daddr $ip udp dport $port \
      meta mark set $mark \
      queue num $queue

  done

  ip rule show | grep -q "fwmark $mark lookup main" || \
    ip rule add fwmark $mark table main pref 40

  # === Exclude WG from mihomo tproxy ===
  if [ "$TPROXY_ON" = "true" ]; then

    echo "Adding mihomo tproxy exclusions for WG..."

    local mtable="mihomo"
    local mchain="pre"

    # Убедимся что таблица есть
    nft list table inet $mtable >/dev/null 2>&1 || return 0

    echo "$ZAPRET2_WG_DST" | tr ',' '\n' | while read -r ep; do

      [ -z "$ep" ] && continue

      ip="${ep%%:*}"
      port="${ep##*:}"

      # Проверим, нет ли уже правила
      nft list chain inet $mtable $mchain | \
        grep -q "ip daddr $ip udp dport $port return" && continue

      echo "Exclude from mihomo: $ip:$port"

      # Добавляем В НАЧАЛО цепочки
      nft insert rule inet $mtable $mchain position 0 \
        ip daddr $ip udp dport $port return

    done
  fi


}

start_zapret2_wg() {

  [ -z "$ZAPRET2_WG_DST" ] && return 0

  local queue="250"

  echo "Starting ZAPRET2 for WireGuard on queue $queue"

  LUA_INIT_ARGS=""
  for f in /lua/*.lua; do
    LUA_INIT_ARGS="$LUA_INIT_ARGS --lua-init=@$f"
  done

  nfqws2 \
    --qnum $queue \
    --user=root \
    $LUA_INIT_ARGS \
    $ZAPRET2_WG_CMD &

}

# --- Адрес бэкенда для готовой панели ---
# Запасной путь на случай, когда панель открыли не кнопкой, а прямым
# заходом на /ui/. Кнопка передаёт адрес и секрет во фрагменте ссылки, и
# Nuxt-сборка metacubexd их принимает — проверено на её текущей сборке.
# Но при прямом заходе параметров нет, и в форме остаётся её собственный
# http://127.0.0.1:9090. Её index.html подключает config.js с ключом
# defaultBackendURL, чем мы и пользуемся: панель отдаёт сам контроллер,
# поэтому location.origin в браузере всегда указывает ровно на тот адрес и
# порт, по которым человек её открыл, каким бы из адресов контейнера он ни
# пользовался. Секрет так передать нельзя — его несёт только ссылка.
# Файл распаковывает сама mihomo по external-ui-url, поэтому пишем после
# старта ядра и только когда панель этого семейства и адрес ещё не наш.
write_external_ui_config() {
  _uic_index="$CONFIG_DIR/ui/index.html"
  _uic_file="$CONFIG_DIR/ui/config.js"
  [ -f "$_uic_index" ] || return 1
  grep -q '__METACUBEXD_CONFIG__' "$_uic_index" 2>/dev/null || return 0
  grep -q 'location.origin' "$_uic_file" 2>/dev/null && return 0
  cat > "$_uic_file" <<'EOF'
window.__METACUBEXD_CONFIG__ = { defaultBackendURL: location.origin }
EOF
  log "external-ui: defaultBackendURL points at the controller itself"
  return 0
}

# Ядро скачивает и распаковывает панель в фоне, так что ждём появления
# index.html, но недолго: без панели контейнер работает как обычно.
watch_external_ui_config() {
  (
    _uic_try=0
    while [ "$_uic_try" -lt 60 ]; do
      if write_external_ui_config; then
        break
      fi
      _uic_try=$((_uic_try + 1))
      sleep 2
    done
  ) &
}

# Знает ли ядро такой стек TUN. mihomo -t только разбирает конфиг: устройство
# не создаётся (NewTun лишь собирает объект листенера), а неизвестный stack
# отбивается ещё при декодировании опций — "invalid tun stack". Конфиг
# передаём строкой, чтобы ничего не писать на диск.
tun_stack_supported() {
  _tss_cfg=$(printf 'listeners:\n  - name: probe\n    type: tun\n    stack: %s\n' "$1" | base64 | tr -d '\n')
  mihomo -t -d "$RUNTIME_DIR" -config "$_tss_cfg" >/dev/null 2>&1
}

# ------------------- CONFIG -------------------
# keep-alive-idle / keep-alive-interval из KEEP_ALIVE_IDLE / KEEP_ALIVE_INTERVAL,
# в секундах. Вывод идёт в конфиг, поэтому предупреждения — в stderr.
keep_alive_config() {
  for _ka in "KEEP_ALIVE_IDLE keep-alive-idle" "KEEP_ALIVE_INTERVAL keep-alive-interval"; do
    set -- $_ka
    eval "_ka_val=\${$1}"
    [ -n "$_ka_val" ] || continue
    case "$_ka_val" in
      0*|*[!0-9]*) log "WARNING: $1=$_ka_val is not a positive number of seconds, ignored" >&2; continue ;;
    esac
    echo "$2: $_ka_val"
  done
}

config_file_mihomo() {
  echo "Generating $CONFIG_YAML"
  mkdir -p "$CONFIG_DIR"

  LAST_UI_URL=$(cat "$UI_URL_CHECK" 2>/dev/null || true)
  if [ "$EXTERNAL_UI_URL" != "$LAST_UI_URL" ]; then
    log "UI URL changed → removing ui"
    rm -rf "$CONFIG_DIR/ui"
    echo "$EXTERNAL_UI_URL" > "$UI_URL_CHECK"
  fi

  if [ "$TPROXY" = "true" ]; then
    if lsmod | grep -q '^nft_tproxy'; then
      TPROXY_ON=true
    else
      log "TPROXY: the kernel has no nft_tproxy, intercepting with Redirect+TUN"
    fi
  fi

  cat > "$CONFIG_YAML" <<EOF
log-level: $LOG_LEVEL
external-controller: 0.0.0.0:9090
secret: $(yaml_env "$UI_SECRET")
external-ui: ui
external-ui-url: "$EXTERNAL_UI_URL"
unified-delay: true
ipv6: false
geodata-mode: true
find-process-mode: off
$(keep_alive_config)
profile:
  store-selected: true
listeners:
  - name: redir-in
    type: redir
    port: 12345
    listen: 0.0.0.0
EOF
for entry in $dscp_to_group; do
    dscp=${entry%%:*}
    group=${entry#*:}
    port=$((7000 + dscp))
    name="redir-in-dscp-${dscp}"
    cat >> "$CONFIG_YAML" <<EOF
  - name: $name
    type: redir
    port: $port
    listen: 0.0.0.0
EOF
  done
  if [ "$TPROXY_ON" = "true" ]; then
    cat >> "$CONFIG_YAML" <<EOF
  - name: tproxy-in
    type: tproxy
    port: 12346
    listen: 0.0.0.0
    udp: true
EOF
  else
    # mipstack — userspace-стек MetaCubeX на чистом Go (mihomo >= 1.19.31). В TUN
    # у нас приходит только UDP, TCP забирает redir-in, так что и system-стек
    # этот UDP разбирал в userspace — выигрыша ядра тут не было, а mipstack
    # сейчас активно оптимизируют по памяти, и от gVisor он не зависит.
    # udp-timeout нужен только system-стеку: mipstack отдаёт каждый пакет
    # обработчику, и сессии живут по NAT-таймауту туннеля mihomo (60 с).
    #
    # Образ и ядро собираются вместе, но старое ядро на "mips" отвечает
    # фатальным "invalid tun stack" — а это отказ старта у всех без TPROXY.
    # Поэтому спрашиваем само ядро и при необходимости откатываемся на system.
    tun_stack=mips
    if ! tun_stack_supported mips; then
      log "TUN: this mihomo does not know stack: mips, falling back to system"
      tun_stack=system
    fi
    {
      echo "  - name: tun-in"
      echo "    type: tun"
      echo "    stack: $tun_stack"
      echo "    inet4-address:"
      echo "      - 100.64.0.1/30"
      if [ "$tun_stack" = "system" ]; then
        echo "    udp-timeout: 30"
      fi
      echo "    mtu: 1500"
    } >> "$CONFIG_YAML"
  fi

  cat >> "$CONFIG_YAML" <<EOF
  - name: mixed-in
    type: mixed
    port: 1080
    listen: 0.0.0.0
    udp: true
EOF
  mixed_users_emitted=false
  for varname in $(env | grep -E '^MIXED_IN_USER[0-9]*=' | cut -d= -f1 | sort -V); do
    mixed_user="$(printenv "$varname")"
    case "$mixed_user" in
      *"#"*) ;;
      *) continue ;;
    esac
    mixed_username="${mixed_user%%#*}"
    mixed_password="${mixed_user#*#}"
    [ -n "$mixed_username" ] && [ -n "$mixed_password" ] || continue
    if [ "$mixed_users_emitted" = false ]; then
      printf '    users:\n' >> "$CONFIG_YAML"
      mixed_users_emitted=true
    fi
    printf '      - username: %s\n' "$(printf '%s' "$mixed_username" | yaml_quote)" >> "$CONFIG_YAML"
    printf '        password: %s\n' "$(printf '%s' "$mixed_password" | yaml_quote)" >> "$CONFIG_YAML"
  done
  cat >> "$CONFIG_YAML" <<EOF
proxy-providers:
EOF

  PROVIDER_NAMES="$RUNTIME_DIR/.provider_names"
  provider_names > "$PROVIDER_NAMES"

  providers=""
  dns_providers=""
  dns_ifaces=""
  dns_zapret=""
  dns_other=""

  # LINK
  if env | grep -qE '^LINK[0-9]*='; then
    for varname in $(env | grep -E '^LINK[0-9]*=' | cut -d'=' -f1 | sort -V); do
      url=$(printenv "$varname")
      provider_name="$varname"
      yaml_file="$RUNTIME_DIR/${provider_name}.yaml"
      case "$url" in
        vpn://*)
          if ! generate_vpn_provider "$url" "$provider_name" "$yaml_file"; then
            echo "proxies: []" > "$yaml_file"
          fi
          ;;
        *)
          printf '%s\n' "$url" > "$yaml_file"
          ;;
      esac
      cat >> "$CONFIG_YAML" <<EOF
  $provider_name:
    type: file
    path: $RUNTIME_DIR/${provider_name}.yaml
EOF
emit_provider_override "$provider_name" reality >> "$CONFIG_YAML"
    health_check_block >> "$CONFIG_YAML"
      providers="$providers $provider_name"
      dns_other="$dns_other $provider_name"
    done
  fi
  
  # MOUNTED PROXIES from $PROXIES_DIR
  mounted_provs=$(generate_mounted_providers)
  providers="${providers}${mounted_provs}"
  dns_other="${dns_other}${mounted_provs}"

  # SUB_LINK
  sub_link_envs="$RUNTIME_DIR/.sub_link_envs"
  env | grep -E '^SUB_LINK[0-9]+=' | sort -V > "$sub_link_envs" || true
  while IFS= read -r var; do
    name=$(echo "$var" | cut -d '=' -f1)
    url=$(echo "$var" | cut -d '=' -f2- | tr -d '\r')
    url=$(normalize_local_sub_url "$url" "$name")
    interval=$(printenv "${name}_INTERVAL" || echo "$SUB_LINK_INTERVAL")
    proxy="DIRECT"
    eval "proxy=\"\${${name}_PROXY:-DIRECT}\"" 2>/dev/null
    headers_env_name="${name}_HEADERS"
    headers_raw=$(eval "echo \"\${$headers_env_name+x}\"" 2>/dev/null)
    if [ -n "$headers_raw" ]; then
      headers_raw=$(eval "echo \"\${$headers_env_name}\"" | tr -d '\r')
    else
      headers_raw=""
    fi

    sub_is_happ=0
    case "$url" in
      ssconf://*)
        # Динамический ключ Outline («Дядя Ваня» и похожие): по ссылке
        # приложение каждый раз заново берёт конфиг, а сервис меняет в нём
        # сервер и ключи. Конфиг скачивает и превращает в ссылки vanya-sub,
        # mihomo обновляет его по interval, как подписку.
        if [ "${WEB_API_PORT:-81}" = "0" ]; then
          log "$name: ssconf:// needs the loopback converter, but WEB_API_PORT=0; provider skipped"
          continue
        fi
        url="http://127.0.0.1:${WEB_API_PORT:-81}/cgi-bin/vanya-sub?ssconf=$(printf '%s' "$url" | url_encode)"
        log "$name: ssconf key routed through vanya-sub on 127.0.0.1:${WEB_API_PORT:-81}"
        # Конфиг качает конвертер: заголовки и proxy mihomo к нему не относятся.
        headers_raw=""
        if [ "$proxy" != "DIRECT" ]; then
          log "$name: ${name}_PROXY='$proxy' does not apply to ssconf keys, forcing DIRECT"
        fi
        proxy="DIRECT"
        ;;
      happ://*)
        if ! command -v happ_decrypt >/dev/null 2>&1; then
          log "$name: /www/lib/happ.sh is missing, provider skipped"
          continue
        fi
        happ_plain=$(happ_decrypt "$url") || happ_plain=""
        case "$happ_plain" in
          http://*|https://*)
            url="$happ_plain"
            sub_is_happ=1
            log "$name: happ link decrypted"
            ;;
          "")
            log "$name: happ link could not be decrypted, provider skipped"
            continue
            ;;
          *)
            log "$name: happ link did not decrypt to an http(s) URL, provider skipped"
            continue
            ;;
        esac
        ;;
    esac

    # auto: happ отдаёт Xray JSON -> через конвертер, обычная ссылка -> как есть
    sub_convert_requested=$(printenv "${name}_CONVERT" 2>/dev/null || echo "")
    sub_convert="$sub_convert_requested"
    [ -z "$sub_convert" ] && sub_convert=auto
    case "$sub_convert" in
      auto) [ "$sub_is_happ" = 1 ] && sub_convert=xray2mihomo || sub_convert=none ;;
      xray2mihomo|none) ;;
      *) log "$name: unknown ${name}_CONVERT='$sub_convert', treating as none"; sub_convert=none ;;
    esac
    if [ "$sub_convert" = "xray2mihomo" ]; then
      if [ "${WEB_API_PORT:-81}" = "0" ]; then
        log "$name: WEB_API_PORT=0, converter unavailable, using the link as is"
      else
        url=$(build_converter_url "$url" "$headers_raw")
        log "$name: routed through xray2mihomo on 127.0.0.1:${WEB_API_PORT:-81} (${name}_CONVERT=${sub_convert_requested:-auto})"
        # заголовки уехали в query конвертера, иначе mihomo слал бы их на localhost
        headers_raw=""
        # proxy применяется к загрузке провайдера, а это теперь localhost;
        # апстрим качает конвертер и о прокси mihomo не знает
        if [ "$proxy" != "DIRECT" ]; then
          log "$name: ${name}_PROXY='$proxy' does not apply to converted subscriptions, forcing DIRECT"
        fi
        proxy="DIRECT"
      fi
    fi

    cat >> "$CONFIG_YAML" <<EOF
  $name:
    type: http
    url: "$url"
    interval: $interval
    proxy: $proxy
EOF
emit_provider_override "$name" reality >> "$CONFIG_YAML"
    if [ -n "$headers_raw" ]; then
      cat >> "$CONFIG_YAML" <<EOF
    header:
EOF
      OLDIFS=$IFS
      IFS='#'
      for pair in $headers_raw; do
        [ -z "$pair" ] && continue
        pair=$(echo "$pair" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        key=$(echo "$pair" | cut -d'=' -f1)
        val=$(echo "$pair" | cut -d'=' -f2-)
        [ -z "$key" ] || [ -z "$val" ] && continue
        echo "      $key:" >> "$CONFIG_YAML"
        echo "      - $(yaml_env_dq "$val")" >> "$CONFIG_YAML"
      done
      IFS=$OLDIFS
    fi
    cat >> "$CONFIG_YAML" <<EOF
EOF
    # Provider-level filter/exclude (mihomo proxy-providers): применяются к
    # узлам внутри подписки. exclude-type — список типов через `|`.
    sub_filter=$(printenv "${name}_FILTER" 2>/dev/null || true)
    sub_excl=$(printenv "${name}_EXCLUDE_FILTER" 2>/dev/null || true)
    sub_excl_type=$(printenv "${name}_EXCLUDE_TYPE" 2>/dev/null || true)
    [ -n "$sub_filter" ]    && echo "    filter: $(yaml_env_dq "$sub_filter")" >> "$CONFIG_YAML"
    [ -n "$sub_excl" ]      && echo "    exclude-filter: $(yaml_env_dq "$sub_excl")" >> "$CONFIG_YAML"
    [ -n "$sub_excl_type" ] && echo "    exclude-type: $(yaml_env_dq "$sub_excl_type")" >> "$CONFIG_YAML"
    health_check_block >> "$CONFIG_YAML"
    providers="$providers $name"
    dns_other="$dns_other $name"
  done < "$sub_link_envs"
  rm -f "$sub_link_envs"

  # AWG
  awg_provs=$(generate_awg_providers)
  providers="${providers}${awg_provs}"
  dns_other="${dns_other}${awg_provs}"

  # TrustTunnel / OpenVPN mounted configs
  tt_provs=$(generate_trusttunnel_providers)
  providers="${providers}${tt_provs}"
  ovpn_provs=$(generate_openvpn_providers)
  providers="${providers}${ovpn_provs}"

# SOCKS5
  socks_envs="$CONFIG_DIR/.socks_envs"
  env | grep -E '^SOCKS[0-9]+=' | sort -V > "$socks_envs" || true
  while IFS= read -r var; do
    name=$(echo "$var" | cut -d '=' -f1)
    value=$(echo "$var" | cut -d '=' -f2-)
    server=""
    port=""
    username=""
    password=""
    tls=""
    fingerprint=""
    skip_cert_verify=""
    udp="true"
    ip_version="ipv4"
    OLDIFS=$IFS
    IFS='#'
    for pair in $value; do
      [ -z "$pair" ] && continue
      key=$(trim "${pair%%=*}")
      val=$(unquote "${pair#*=}")
      case "$key" in
        server)           server="$val" ;;
        port)             port="$val" ;;
        username)         username="$val" ;;
        password)         password="$val" ;;
        tls)              tls="$val" ;;
        fingerprint)      fingerprint="$val" ;;
        skip-cert-verify) skip_cert_verify="$val" ;;
        udp)              udp="$val" ;;
        ip-version)       ip_version="$val" ;;
      esac
    done
    IFS=$OLDIFS
    yaml_file="$RUNTIME_DIR/${name}.yaml"
    {
      echo "proxies:"
      echo "  - name: \"$name\""
      echo "    type: socks5"
      echo "    server: $server"
      echo "    port: $port"
      echo "    udp: $udp"
      echo "    ip-version: $ip_version"
      [ -n "$username" ] && echo "    username: $(yaml_single "$username")"
      [ -n "$password" ] && echo "    password: $(yaml_single "$password")"
      [ -n "$tls" ] && echo "    tls: $tls"
      [ -n "$fingerprint" ] && echo "    fingerprint: $(yaml_single "$fingerprint")"
      [ -n "$skip_cert_verify" ] && echo "    skip-cert-verify: $skip_cert_verify"
    } > "$yaml_file"
    cat >> "$CONFIG_YAML" <<EOF
  $name:
    type: file
    path: $RUNTIME_DIR/${name}.yaml
EOF
emit_provider_override "$name" >> "$CONFIG_YAML"
    health_check_block >> "$CONFIG_YAML"
    providers="$providers $name"
    dns_other="$dns_other $name"
  done < "$socks_envs"
  rm -f "$socks_envs"

  # ZAPRET
  if lsmod | grep nf_tables >/dev/null 2>&1; then
    generate_zapret_proxies 300 ZAPRET "$ZAPRET_LIST"
    generate_zapret_proxies 400 ZAPRET2 "$ZAPRET2_LIST"
  fi

  # BYEDPI
  if [ "${BYEDPI}" = "true" ]; then
    generate_byedpi_proxies
  fi
  
  # all interfaces
reverse_providers=""
gw_names=""
gw_mark=600   # 200+ интерфейсы, 300/400 zapret, 500 byedpi
i=200
for iface in $(ip -o link show up | awk -F': ' '/link\/ether/ {gsub(/@.*$/,"",$2); if($2!="lo") print $2}'); do
    route_line=$(ip route list dev "$iface" proto kernel scope link | head -n1)
    [ -z "$route_line" ] && { echo "[$i] $iface → no route, skip"; i=$((i+1)); continue; }
    network=$(echo "$route_line" | awk '{print $1}')
    mask=$(echo "$network" | cut -d/ -f2)
    net_addr=$(echo "$network" | cut -d/ -f1)
    if [ "$i" -eq 200 ]; then
      dns_ifaces="$iface $dns_ifaces"
    else
      dns_ifaces="$dns_ifaces $iface"
    fi
    if [ "$mask" -eq 31 ] || [ "$mask" -eq 32 ]; then
        gw_auto="$net_addr"
    else
        gw_auto=$(echo "$net_addr" | awk -F. '{printf "%d.%d.%d.%d", $1, $2, $3, $4+1}')
    fi
    gw=$(iface_env "$iface" "_GATEWAY") || true
    if [ -n "$gw" ] && ! ip_in_net "$gw" "$network"; then
      log "$iface: gateway $gw is outside $network, using derived $gw_auto" >&2
      gw=""
    fi
    [ -n "$gw" ] || gw="$gw_auto"
  if [ $i = 200 ]; then
    ip route del default 2>/dev/null || true
    ip route replace default via "$gw" dev "$iface"
  else
    ip route replace default via "$gw" dev "$iface" table $i
    ip rule del table $i 2>/dev/null
    ip rule add fwmark $i table $i pref 150
  fi

  echo "Generating $RUNTIME_DIR/$iface.yaml with interface: $iface"

  cat > "$RUNTIME_DIR/$iface.yaml" <<EOF
proxies:
  - name: "$iface"
    type: direct
    udp: true
    ip-version: ipv4
    interface-name: "$iface"
EOF
  if [ $i -gt 200 ]; then
  cat >> "$RUNTIME_DIR/$iface.yaml" <<EOF
    routing-mark: $i
EOF
  fi

  cat >> "$CONFIG_YAML" <<EOF
  $iface:
    type: file
    path: $RUNTIME_DIR/$iface.yaml
EOF
    health_check_block >> "$CONFIG_YAML"
 

  # <iface>_GATEWAY<N>=ip#имя -> отдельный выход, своя метка и таблица
  for gw_suffix in $(iface_gateway_suffixes "$iface"); do
    gw_raw=$(iface_env "$iface" "_$gw_suffix") || continue
    gw_ip="${gw_raw%%#*}"
    gw_name="${gw_raw#*#}"
    [ "$gw_name" = "$gw_raw" ] && gw_name="${iface}_${gw_suffix}"
    gw_name=$(printf '%s' "$gw_name" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    # имя идёт в YAML-ключ, имя файла и GROUP_USE через запятую
    gw_clean=$(printf '%s' "$gw_name" | tr ' 	,:#"'"'"'/\\' '_______')
    if [ "$gw_clean" != "$gw_name" ]; then
      log "$iface $gw_suffix: name '$gw_name' -> '$gw_clean' (special characters replaced)" >&2
      gw_name="$gw_clean"
    fi
    case "$gw_ip" in
      ''|*[!0-9.]*) log "$iface $gw_suffix: '$gw_ip' is not an IPv4 address, skipping" >&2; continue ;;
    esac
    if ! ip_in_net "$gw_ip" "$network"; then
      log "$iface $gw_suffix: $gw_ip is outside $network, skipping" >&2
      continue
    fi
    if [ -z "$gw_name" ]; then
      log "$iface $gw_suffix: empty outbound name, skipping" >&2
      continue
    fi
    case " $providers $reverse_providers $gw_names " in
      *" $gw_name "*) log "$iface $gw_suffix: name '$gw_name' is already taken, skipping" >&2; continue ;;
    esac

    ip route replace default via "$gw_ip" dev "$iface" table $gw_mark
    ip rule del table $gw_mark 2>/dev/null || true
    ip rule add fwmark $gw_mark table $gw_mark pref 150

    cat > "$RUNTIME_DIR/${gw_name}.yaml" <<EOF
proxies:
  - name: "$gw_name"
    type: direct
    udp: true
    ip-version: ipv4
    interface-name: "$iface"
    routing-mark: $gw_mark
EOF
    cat >> "$CONFIG_YAML" <<EOF
  $gw_name:
    type: file
    path: $RUNTIME_DIR/${gw_name}.yaml
EOF
    health_check_block >> "$CONFIG_YAML"
    log "$iface $gw_suffix: outbound '$gw_name' via $gw_ip (table $gw_mark)"
    gw_names="$gw_names $gw_name"
    gw_mark=$((gw_mark + 1))
  done

  reverse_providers="$iface $reverse_providers"
  i=$((i+1))
done
  providers="$providers $reverse_providers $gw_names"

for var in $ZAPRET_LIST; do
  base="${var%%_CMD*}"
  idx="${var#${base}_CMD}"
  if [ -n "$idx" ]; then
    name="${base}_${idx}"
  else
    name="${base}"
  fi
  dns_zapret="$dns_zapret $name"
done
for var in $ZAPRET2_LIST; do
  base="${var%%_CMD*}"
  idx="${var#${base}_CMD}"
  if [ -n "$idx" ]; then
    name="${base}_${idx}"
  else
    name="${base}"
  fi
  dns_zapret="$dns_zapret $name"
done
for var in $BYEDPI_LIST; do
  idx=$(get_cmd_index "$var" BYEDPI)
  name=$(get_instance_name "BYEDPI" "$idx")
  dns_zapret="$dns_zapret $name"
done
dns_providers="$(echo "$dns_ifaces $dns_zapret $dns_other" | xargs)"

# REJECT,REJECT-DROP
  cat >> "$CONFIG_YAML" <<EOF
  REJECT:
    type: inline
    payload:
      - name: "REJECT"
        type: reject
  REJECT-DROP:
    type: inline
    payload:
      - name: "REJECT-DROP"
        type: reject
        drop: true
EOF
  providers="$providers REJECT"
  providers="$providers REJECT-DROP"

# === ГРУППЫ + ПРАВИЛА ===
  {

custom_rules_payloads=""
    custom_rules_idx=0

    for var in $(env | grep -E '^RULE_SET[0-9]+_BASE64=' | sort -V | cut -d= -f1); do

      value=$(printenv "$var" || true)

      case "$value" in
        *"#"*)
          base64_part="${value%%#*}"
          raw_name="${value#*#}"
          ;;
        *)
          echo "ERROR: $var has invalid format. Expected BASE64#name" >&2
          continue
          ;;
      esac

      name=$(printf '%s' "$raw_name" | sed 's/[^a-zA-Z0-9_-]//g')

      if [ -z "$name" ]; then
        echo "ERROR: $var has empty or invalid name after '#'" >&2
        continue
      fi

      if [ -z "$base64_part" ]; then
        echo "ERROR: $var has empty BASE64 payload" >&2
        continue
      fi

      ruleset_file="$RUNTIME_DIR/${name}_ruleset_payload.txt"
      payload=$(printf '%s' "$base64_part" | tr -d '\r\n ' | base64 -d 2>/dev/null || true)

      if [ -z "$payload" ]; then
        log "Skipping $var — BASE64 decode failed"
        continue
      fi
      printf '%s\n' "$payload" > "$ruleset_file"

      custom_rules_payloads="$custom_rules_payloads
      ${custom_rules_idx}|${name}|${ruleset_file}"
      custom_rules_idx=$((custom_rules_idx + 1))
    done

    # ------------------- RULE_SET files (non-base64) -------------------
    if [ -d "$RULE_SET_DIR" ]; then
      for f in "$RULE_SET_DIR"/*; do
        [ -f "$f" ] || continue

        raw_name=$(basename "$f")
        name="${raw_name%.*}"

        name=$(printf '%s' "$name" | sed 's/[^a-zA-Z0-9_-]//g')

        [ -z "$name" ] && {
          log "Skipping rule-set file $f — invalid name"
          continue
        }

        if [ ! -s "$f" ]; then
          log "Skipping rule-set file $f — empty file"
          continue
        fi

        # Reference the mounted file directly — no copy needed.
        ruleset_file="$f"

        custom_rules_payloads="$custom_rules_payloads
    ${custom_rules_idx}|${name}|${ruleset_file}"

        custom_rules_idx=$((custom_rules_idx + 1))
      done
    fi

    # GLOBAL

    type="${GLOBAL_TYPE:-$GROUP_TYPE}"
    filter="${GLOBAL_FILTER:-$GROUP_FILTER}"
    exclude="${GLOBAL_EXCLUDE:-$GROUP_EXCLUDE}"
    exclude_type="${GLOBAL_EXCLUDE_TYPE:-$GROUP_EXCLUDE_TYPE}"
    use="${GLOBAL_USE:-$GROUP_USE}"
    proxies_val="${GLOBAL_PROXIES:-$GROUP_PROXIES}"
    default_selected="${GLOBAL_DEFAULT_SELECTED:-$GROUP_DEFAULT_SELECTED}"
    g_tol="${GLOBAL_TOLERANCE:-$GROUP_TOLERANCE}"
    g_url="${GLOBAL_URL:-$GROUP_URL}"
    g_status="${GLOBAL_URL_STATUS:-$GROUP_URL_STATUS}"
    g_interval="${GLOBAL_INTERVAL:-$GROUP_INTERVAL}"
    g_strategy="${GLOBAL_STRATEGY:-$GROUP_STRATEGY}"
    g_icon="${GLOBAL_ICON:-}"
    hidden="${GLOBAL_HIDDEN:-false}"
    echo
    echo "proxy-groups:"
    echo "  - name: GLOBAL"
    echo "    type: $type"
    [ "$type" = "select" ] && [ -n "$default_selected" ] && echo "    default-selected: $(yaml_env "$default_selected")"
    if [ "${HEALTHCHECK_PROVIDER}" = "false" ]; then
      echo "    url: \"$g_url\""
      echo "    expected-status: $(yaml_env "$g_status")"
      echo "    interval: $g_interval"
    fi
    echo "    timeout: $HEALTHCHECK_TIMEOUT"
    case "$type" in
      url-test)
        [ -n "$g_tol" ] && echo "    tolerance: $g_tol"
        ;;
      load-balance)
        [ -n "$g_strategy" ] && echo "    strategy: $g_strategy"
        ;;
    esac
      echo "    lazy: false"
      [ -n "$g_icon" ] && echo "    icon: $(yaml_env "$g_icon")"
      [ -n "$filter" ] && echo "    filter: $(yaml_env "$filter")"
      [ -n "$exclude" ] && echo "    exclude-filter: $(yaml_env "$exclude")"
      [ -n "$exclude_type" ] && echo "    exclude-type: $(yaml_env "$exclude_type")"
      echo "    hidden: $hidden"
      if [ -n "$proxies_val" ]; then
        echo "    proxies:"
        echo "$proxies_val" | tr ',' '\n' | sed 's/^/      - /'
      fi
      if [ "$use" != "none" ]; then
        echo "    use:"
        if [ -n "$use" ]; then
          echo "$use" | tr ',' '\n' | sed 's/^/      - /'
        else
          for p in $providers; do echo "      - $p"; done
        fi
      fi

    # DNS

    type="${DNS_TYPE:-select}"
    filter="${DNS_FILTER:-}"
    exclude="${DNS_EXCLUDE:-}"
    exclude_type="${DNS_EXCLUDE_TYPE:-}"
    use="${DNS_USE:-}"
    proxies_val="${DNS_PROXIES:-}"
    default_selected="${DNS_DEFAULT_SELECTED:-}"
    g_tol="${DNS_TOLERANCE:-$GROUP_TOLERANCE}"
    g_url="${DNS_URL:-$GROUP_URL}"
    g_status="${DNS_URL_STATUS:-$GROUP_URL_STATUS}"
    g_interval="${DNS_INTERVAL:-$GROUP_INTERVAL}"
    g_strategy="${DNS_STRATEGY:-$GROUP_STRATEGY}"
    g_icon="${DNS_ICON:-}"
    hidden="${DNS_HIDDEN:-false}"
    echo
    echo "  - name: DNS"
    echo "    type: $type"
    [ "$type" = "select" ] && [ -n "$default_selected" ] && echo "    default-selected: $(yaml_env "$default_selected")"
    if [ "${HEALTHCHECK_PROVIDER}" = "false" ]; then
      echo "    url: \"$g_url\""
      echo "    expected-status: $(yaml_env "$g_status")"
      echo "    interval: $g_interval"
    fi
    echo "    timeout: $HEALTHCHECK_TIMEOUT"
    case "$type" in
      url-test)
        [ -n "$g_tol" ] && echo "    tolerance: $g_tol"
        ;;
      load-balance)
        [ -n "$g_strategy" ] && echo "    strategy: $g_strategy"
        ;;
    esac
      echo "    lazy: false"
      [ -n "$g_icon" ] && echo "    icon: $(yaml_env "$g_icon")"
      [ -n "$filter" ] && echo "    filter: $(yaml_env "$filter")"
      [ -n "$exclude" ] && echo "    exclude-filter: $(yaml_env "$exclude")"
      [ -n "$exclude_type" ] && echo "    exclude-type: $(yaml_env "$exclude_type")"
      echo "    hidden: $hidden"
      if [ -n "$proxies_val" ]; then
        echo "    proxies:"
        echo "$proxies_val" | tr ',' '\n' | sed 's/^/      - /'
      fi
      if [ "$use" != "none" ]; then
        echo "    use:"
        if [ -n "$use" ]; then
          echo "$use" | tr ',' '\n' | sed 's/^/      - /'
        else
          for p in $dns_providers; do echo "      - $p"; done
        fi
      fi

    # === Сбор групп с приоритетами ===
    group_prio_list=""
    idx=0
    if [ -n "${GROUP:-}" ]; then
      for g in $(echo "$GROUP" | tr ',' ' '); do
        g=$(echo "$g" | xargs)
        [ -z "$g" ] && continue

        env_name=$(echo "$g" | tr '-' '_' | tr '[:lower:]' '[:upper:]')
        has_resource=false
        has_use=false

        # Проверка rule-ресурсов
        for suffix in GEOSITE GEOIP AS DOMAIN SUFFIX IPCIDR KEYWORD SRCIPCIDR DSCP; do
          if [ -n "$(printenv "${env_name}_${suffix}" 2>/dev/null || echo "")" ]; then
            has_resource=true
            break
          fi
        done

        # Проверка USE
        use_val=$(printenv "${env_name}_USE" 2>/dev/null || echo "")
        [ -n "$use_val" ] && has_use=true

        # Если нет ни ресурсов, ни USE — пропускаем
        if ! $has_resource && ! $has_use; then
          continue
        fi

        prio=$(printenv "${env_name}_PRIORITY" 2>/dev/null || echo "")
        [ -z "$prio" ] && prio=$((1000 + idx))
        group_prio_list="$group_prio_list $g|$prio"
        idx=$((idx + 1))
      done
    fi

    # === Сортировка групп по приоритету ===
    sorted_groups=""
    if [ -n "$group_prio_list" ]; then
      sorted_groups=$(echo "$group_prio_list" | tr ' ' '\n' | sort -s -t'|' -k2 -n | cut -d'|' -f1)
    fi

    # === Добавляем RULE_SET*_BASE64 группы как обычные группы ===
    if [ -n "$custom_rules_payloads" ]; then
      for name in $(echo "$custom_rules_payloads" | cut -d'|' -f2 | sort -u); do
        case " $sorted_groups " in
          *" $name "*) ;;
          *) sorted_groups="$sorted_groups $name" ;;
        esac
      done
    fi

    # === proxy-groups ===
    for g in $sorted_groups; do
      env_name=$(echo "$g" | tr '-' '_' | tr '[:lower:]' '[:upper:]')
      type=$(printenv "${env_name}_TYPE" || echo "$GROUP_TYPE")
      filter=$(printenv "${env_name}_FILTER" || echo "$GROUP_FILTER")
      exclude=$(printenv "${env_name}_EXCLUDE" || echo "$GROUP_EXCLUDE")
      exclude_type=$(printenv "${env_name}_EXCLUDE_TYPE" || echo "$GROUP_EXCLUDE_TYPE")
      use=$(printenv "${env_name}_USE" || echo "$GROUP_USE")
      proxies_val=$(printenv "${env_name}_PROXIES" 2>/dev/null || echo "$GROUP_PROXIES")
      default_selected=$(printenv "${env_name}_DEFAULT_SELECTED" 2>/dev/null || echo "$GROUP_DEFAULT_SELECTED")
      g_tol=$(printenv "${env_name}_TOLERANCE" || echo "$GROUP_TOLERANCE")
      g_url=$(printenv "${env_name}_URL" || echo "$GROUP_URL")
      g_status=$(printenv "${env_name}_URL_STATUS" || echo "$GROUP_URL_STATUS")
      g_interval=$(printenv "${env_name}_INTERVAL" || echo "$GROUP_INTERVAL")
      g_strategy=$(printenv "${env_name}_STRATEGY" || echo "$GROUP_STRATEGY")
      g_icon=$(printenv "${env_name}_ICON" || echo "")
      hidden=$(printenv "${env_name}_HIDDEN" || echo "false")
      if ! group_defined "$g"; then
        echo
        echo "  - name: $g"
        echo "    type: $type"
        [ "$type" = "select" ] && [ -n "$default_selected" ] && echo "    default-selected: $(yaml_env "$default_selected")"
        if [ "${HEALTHCHECK_PROVIDER}" = "false" ]; then
          echo "    url: \"$g_url\""
          echo "    expected-status: $(yaml_env "$g_status")"
          echo "    interval: $g_interval"
        fi
        echo "    timeout: $HEALTHCHECK_TIMEOUT"
        case "$type" in
          url-test)
            [ -n "$g_tol" ] && echo "    tolerance: $g_tol"
            ;;
          load-balance)
            [ -n "$g_strategy" ] && echo "    strategy: $g_strategy"
            ;;
        esac
        echo "    lazy: false"
        [ -n "$g_icon" ] && echo "    icon: $(yaml_env "$g_icon")"
        [ -n "$filter" ] && echo "    filter: $(yaml_env "$filter")"
        [ -n "$exclude" ] && echo "    exclude-filter: $(yaml_env "$exclude")"
        [ -n "$exclude_type" ] && echo "    exclude-type: $(yaml_env "$exclude_type")"
        echo "    hidden: $hidden"
        if [ -n "$proxies_val" ]; then
          echo "    proxies:"
          echo "$proxies_val" | tr ',' '\n' | sed 's/^/      - /'
        fi
        if [ "$use" != "none" ]; then
          echo "    use:"
          if [ -n "$use" ]; then
            echo "$use" | tr ',' '\n' | sed 's/^/      - /'
          else
            for p in $providers; do echo "      - $p"; done
          fi
        fi
        register_group "$g"
      fi
    done

# Сбор приоритетов для custom rule-set групп (по аналогии с GROUP)
    custom_group_prio_list=""
    custom_idx=0

    # Проходим по уже собранным custom name
    if [ -n "$custom_rules_payloads" ]; then
      custom_rules_sorted="$CONFIG_DIR/.custom_rules_sorted"
      echo "$custom_rules_payloads" | grep -v '^$' | sort -s -t'|' -k1 -n > "$custom_rules_sorted" || true
      while IFS='|' read -r idx name payload_file; do
        [ -z "$name" ] && continue
        env_name=$(echo "$name" | tr '-' '_' | tr '[:lower:]' '[:upper:]')
        prio=$(printenv "${env_name}_PRIORITY" 2>/dev/null || echo "")
        [ -z "$prio" ] && prio=$((2000 + custom_idx))   # дефолт, если нет ENV
        custom_group_prio_list="$custom_group_prio_list $name|$prio"
        custom_idx=$((custom_idx + 1))
      done < "$custom_rules_sorted"
      rm -f "$custom_rules_sorted"
    fi

    # Сортировка custom групп по приоритету
    sorted_custom_groups=""
    if [ -n "$custom_group_prio_list" ]; then
      sorted_custom_groups=$(echo "$custom_group_prio_list" | tr ' ' '\n' | sort -s -t'|' -k2 -n | cut -d'|' -f1)
    fi

    # Добавляем группы для custom rule-set'ов (сортировка по приоритету)
    if [ -n "$sorted_custom_groups" ]; then
      for name in $sorted_custom_groups; do
        env_name=$(echo "$name" | tr '-' '_' | tr '[:lower:]' '[:upper:]')
        type=$(printenv "${env_name}_TYPE" || echo "${GROUP_TYPE:-select}")
        filter=$(printenv "${env_name}_FILTER" || echo "$GROUP_FILTER")
        exclude=$(printenv "${env_name}_EXCLUDE" || echo "$GROUP_EXCLUDE")
        exclude_type=$(printenv "${env_name}_EXCLUDE_TYPE" || echo "$GROUP_EXCLUDE_TYPE")
        use=$(printenv "${env_name}_USE" || echo "$GROUP_USE")
        proxies_val=$(printenv "${env_name}_PROXIES" 2>/dev/null || echo "$GROUP_PROXIES")
        default_selected=$(printenv "${env_name}_DEFAULT_SELECTED" 2>/dev/null || echo "$GROUP_DEFAULT_SELECTED")
        g_tol=$(printenv "${env_name}_TOLERANCE" || echo "$GROUP_TOLERANCE")
        g_url=$(printenv "${env_name}_URL" || echo "$GROUP_URL")
        g_status=$(printenv "${env_name}_URL_STATUS" || echo "$GROUP_URL_STATUS")
        g_interval=$(printenv "${env_name}_INTERVAL" || echo "$GROUP_INTERVAL")
        g_strategy=$(printenv "${env_name}_STRATEGY" || echo "$GROUP_STRATEGY")
        g_icon=$(printenv "${env_name}_ICON" || echo "")
        hidden=$(printenv "${env_name}_HIDDEN" || echo "false")
        if ! group_defined "$name"; then
          echo
          echo "  - name: $name"
          echo "    type: $type"
          [ "$type" = "select" ] && [ -n "$default_selected" ] && echo "    default-selected: $(yaml_env "$default_selected")"
          if [ "${HEALTHCHECK_PROVIDER}" = "false" ]; then
            echo "    url: \"$g_url\""
            echo "    expected-status: $(yaml_env "$g_status")"
            echo "    interval: $g_interval"
          fi
          echo "    timeout: $HEALTHCHECK_TIMEOUT"
          case "$type" in
            url-test)
              [ -n "$g_tol" ] && echo "    tolerance: $g_tol"
              ;;
            load-balance)
              [ -n "$g_strategy" ] && echo "    strategy: $g_strategy"
              ;;
          esac
          echo "    lazy: false"
          [ -n "$g_icon" ] && echo "    icon: $(yaml_env "$g_icon")"
          [ -n "$filter" ] && echo "    filter: $(yaml_env "$filter")"
          [ -n "$exclude" ] && echo "    exclude-filter: $(yaml_env "$exclude")"
          [ -n "$exclude_type" ] && echo "    exclude-type: $(yaml_env "$exclude_type")"
          echo "    hidden: $hidden"
          if [ -n "$proxies_val" ]; then
            echo "    proxies:"
            echo "$proxies_val" | tr ',' '\n' | sed 's/^/      - /'
          fi
          if [ "$use" != "none" ]; then
            echo "    use:"
            if [ -n "$use" ]; then
              echo "$use" | tr ',' '\n' | sed 's/^/      - /'
            else
              for p in $providers; do echo "      - $p"; done
            fi
          fi
                register_group "$name"
        fi
      done
    fi
    
    #ENV RULES*

    all_rules=""

    for var in $(env | grep -E '^RULES[0-9]+=' | sort -V | cut -d= -f1); do
      prio=${var#RULES}
      content=$(printenv "$var")

      OLDIFS=$IFS
      IFS=';'
      set -f # "*" в правиле — не имена файлов
      for line in $content; do
        line=$(unquote "$line")
        [ -z "$line" ] && continue
        all_rules="$all_rules
    $prio|$line"
      done
      set +f
      IFS=$OLDIFS
    done

    # === rule-providers ===
    echo
    echo "rule-providers:"

    idx=0

    for g in $sorted_groups; do
      env_name=$(echo "$g" | tr '-' '_' | tr '[:lower:]' '[:upper:]')

      group_prio=$(printenv "${env_name}_PRIORITY" 2>/dev/null)
      [ -z "$group_prio" ] && group_prio=$((1000 + idx))

# GEOSITE
geosite_list=$(printenv "${env_name}_GEOSITE" || echo "")
geosite_remote_idx=0
for gs in $(echo "$geosite_list" | tr ',' ' ' | xargs -n1); do
  [ -z "$gs" ] && continue

  geosite_format=""
  geosite_behavior="domain"
  case "$gs" in
    http://*|https://*)
      geosite_format=$(ruleset_remote_format "$gs" || true)
      if [ -z "$geosite_format" ]; then
        log "Skipping ${env_name}_GEOSITE URL $gs - expected .mrs, .yaml, or .yml"
        continue
      fi
      geosite_remote_idx=$((geosite_remote_idx + 1))
      rs_name="${g}_geosite_url_${geosite_remote_idx}"
      [ "$geosite_format" = "yaml" ] && geosite_behavior="classical"
      ;;
    *) rs_name="${g}_geosite_$gs" ;;
  esac

  if ! ruleset_defined "$rs_name"; then
    case "$geosite_format" in
      mrs|yaml)
        cat <<EOF
  $rs_name:
    type: http
    behavior: $geosite_behavior
    format: $geosite_format
    url: $(printf '%s' "$gs" | yaml_quote)
    interval: 86400
EOF
        ;;
      *) case "$gs" in
        anime|art|casino|education|games|messengers|music|news|porn|socials|tools|torrent|video)
          cat <<EOF
  $rs_name:
    type: http
    behavior: domain
    format: text
    url: "https://iplist.opencck.org/?format=text&data=domains&group=$gs"
    interval: 86400
EOF
          ;;
        *) cat <<EOF
  $rs_name:
    type: http
    behavior: domain
    format: mrs
    url: "https://github.com/MetaCubeX/meta-rules-dat/raw/refs/heads/meta/geo/geosite/$gs.mrs"
    interval: 86400
EOF
        ;;
      esac ;;
    esac
    register_ruleset "$rs_name"
    
    dns=$(printenv "${env_name}_DNS" 2>/dev/null || true)
    [ -n "$dns" ] && add_dns_policy "rule-set:${rs_name}" "$dns"
  fi

  add_rule "RULE-SET,$rs_name,$g" "$group_prio"
done

# GEOIP
geoip_list=$(printenv "${env_name}_GEOIP" || echo "")
geoip_remote_idx=0
for gi in $(echo "$geoip_list" | tr ',' ' ' | xargs -n1); do
  [ -z "$gi" ] && continue

  geoip_format=""
  geoip_behavior="ipcidr"
  case "$gi" in
    http://*|https://*)
      geoip_format=$(ruleset_remote_format "$gi" || true)
      if [ -z "$geoip_format" ]; then
        log "Skipping ${env_name}_GEOIP URL $gi - expected .mrs, .yaml, or .yml"
        continue
      fi
      geoip_remote_idx=$((geoip_remote_idx + 1))
      rs_name="${g}_geoip_url_${geoip_remote_idx}"
      [ "$geoip_format" = "yaml" ] && geoip_behavior="classical"
      ;;
    *) rs_name="${g}_geoip_$gi" ;;
  esac

  if ! ruleset_defined "$rs_name"; then
    if [ -n "$geoip_format" ]; then
      cat <<EOF
  $rs_name:
    type: http
    behavior: $geoip_behavior
    format: $geoip_format
    url: $(printf '%s' "$gi" | yaml_quote)
    interval: 86400
EOF
    elif [ "$gi" = "discord" ]; then
      cat <<EOF
  $rs_name:
    type: http
    behavior: ipcidr
    format: text
    url: "https://raw.githubusercontent.com/Medium1992/mihomo-proxy-ros/refs/heads/main/custom_list/discord.list"
    interval: 86400
EOF
    else
      cat <<EOF
  $rs_name:
    type: http
    behavior: ipcidr
    format: mrs
    url: "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/refs/heads/meta/geo/geoip/$gi.mrs"
    interval: 86400
EOF
    fi
    register_ruleset "$rs_name"
  fi

  if [ -z "$geoip_format" ] && [ "$gi" = "discord" ]; then
    add_rule "AND,((RULE-SET,$rs_name),(NETWORK,UDP),(DST-PORT,19294-19344/50000-50100)),$g" "$group_prio"
  else
    add_rule "RULE-SET,$rs_name,$g" "$group_prio"
  fi
done

# AS
as_list=$(printenv "${env_name}_AS" || echo "")
for asn in $(echo "$as_list" | tr ',' ' ' | xargs -n1); do
  [ -z "$asn" ] && continue
  as_num="${asn#AS}"
  [ "$as_num" = "$asn" ] && continue

  rs_name="${g}_as_$asn"

  if ! ruleset_defined "$rs_name"; then
    cat <<EOF
  $rs_name:
    type: http
    behavior: ipcidr
    format: mrs
    url: "https://github.com/MetaCubeX/meta-rules-dat/raw/refs/heads/meta/asn/AS$as_num.mrs"
    interval: 86400
EOF
    register_ruleset "$rs_name"
  fi

  add_rule "RULE-SET,$rs_name,$g" "$group_prio"
done

      # Custom правила
      custom_payload=""
      domain_list=$(printenv "${env_name}_DOMAIN" || echo "")
      for dm in $(echo "$domain_list" | tr ',' ' ' | xargs -n1); do
        [ -z "$dm" ] && continue
        custom_payload="$custom_payload
      - DOMAIN,$dm"
      done

      suffix_list=$(printenv "${env_name}_SUFFIX" || echo "")
      for sf in $(echo "$suffix_list" | tr ',' ' ' | xargs -n1); do
        [ -z "$sf" ] && continue
        custom_payload="$custom_payload
      - DOMAIN-SUFFIX,$sf"
      done

      keyword_list=$(printenv "${env_name}_KEYWORD" || echo "")
      for kw in $(echo "$keyword_list" | tr ',' ' ' | xargs -n1); do
        [ -z "$kw" ] && continue
        custom_payload="$custom_payload
      - DOMAIN-KEYWORD,$kw"
      done

      ipcidr_list=$(printenv "${env_name}_IPCIDR" || echo "")
      for ipcidr in $(echo "$ipcidr_list" | tr ',' ' ' | xargs -n1); do
        [ -z "$ipcidr" ] && continue
        custom_payload="$custom_payload
      - IP-CIDR,$ipcidr"
      done

      srcipcidr_list=$(printenv "${env_name}_SRCIPCIDR" || echo "")
      for srcipcidr in $(echo "$srcipcidr_list" | tr ',' ' ' | xargs -n1); do
        [ -z "$srcipcidr" ] && continue
        custom_payload="$custom_payload
      - SRC-IP-CIDR,$srcipcidr"
      done

      if [ -n "$custom_payload" ]; then
rs_name="${g}_custom_rules"

if ! ruleset_defined "$rs_name"; then
  cat <<EOF
  $rs_name:
    type: inline
    behavior: classical
    format: text
    payload:$custom_payload
EOF
  register_ruleset "$rs_name"
  dns=$(printenv "${env_name}_DNS" 2>/dev/null || true)
  [ -n "$dns" ] && add_dns_policy "rule-set:${rs_name}" "$dns"
fi

add_rule "RULE-SET,$rs_name,$g" "$group_prio"
      fi
dscp=$(printenv "${env_name}_DSCP" || true)
      if [ -n "$dscp" ]; then
        add_rule "DSCP,$dscp,$g" "$group_prio"
        add_rule "IN-NAME,redir-in-dscp-${dscp},$g" "$group_prio"
      fi
      idx=$((idx + 1))
    done

# Добавляем inline rule-providers для custom
if [ -n "$custom_rules_payloads" ]; then
  custom_rules_sorted="$CONFIG_DIR/.custom_rules_sorted"
  echo "$custom_rules_payloads" | grep -v '^$' | sort -s -t'|' -k1 -n > "$custom_rules_sorted" || true
  while IFS='|' read -r idx name payload_file; do
    # Защита от пустого имени
    [ -z "$name" ] && continue

rs_name="${name}_ruleset"

if ! ruleset_defined "$rs_name"; then
  cat <<EOF
  $rs_name:
    type: inline
    behavior: classical
    format: text
    payload:
$(rule_file_items "$payload_file")
EOF
  register_ruleset "$rs_name"
fi

env_name=$(echo "$name" | tr '-' '_' | tr '[:lower:]' '[:upper:]')
dns=$(printenv "${env_name}_DNS" 2>/dev/null || true)
[ -n "$dns" ] && add_dns_policy "rule-set:${rs_name}" "$dns"
prio=$(printenv "${env_name}_PRIORITY" 2>/dev/null || echo $((2000 + idx)))

add_rule "RULE-SET,$rs_name,$name" "$prio"
  done < "$custom_rules_sorted"
  rm -f "$custom_rules_sorted"
fi

    cat <<EOF
  DNS_ruleset:
    type: inline
    behavior: classical
    format: text
    payload:
$(dns_ruleset_payload | sed 's/^/      - /')
EOF

# Добавляем RULE-SET в all_rules (с приоритетом группы)
if [ -n "$custom_rules_payloads" ]; then
while IFS='|' read -r idx name payload; do
  [ -z "$name" ] && continue
  env_name=$(echo "$name" | tr '-' '_' | tr '[:lower:]' '[:upper:]')
  prio=$(printenv "${env_name}_PRIORITY" 2>/dev/null || echo $((2000 + idx)))

  add_rule "RULE-SET,${name}_ruleset,${name}" "$prio"
done <<EOF
$(echo "$custom_rules_payloads" | grep -v '^$' | sort -s -t'|' -k1 -n)
EOF
fi

    # Сортируем все правила по приоритету. -s: с равным — в том порядке, в котором
    # они написаны, а не по алфавиту.
    sorted_all_rules=$(printf '%s\n' "$all_rules" | grep -v '^$' | sort -s -t'|' -k1 -n | cut -d'|' -f2- | yaml_rules '  ')

    # === rules ===
    echo
    echo "rules:"
    echo "  - RULE-SET,DNS_ruleset,DNS"
    printf '%s\n' "$sorted_all_rules"
    echo "  - IN-NAME,redir-in,GLOBAL"
    if [ "$TPROXY_ON" = "true" ]; then
      echo "  - IN-NAME,tproxy-in,GLOBAL"
    else
      echo "  - IN-NAME,tun-in,GLOBAL"
    fi
    echo "  - IN-NAME,mixed-in,GLOBAL"
    echo "  - MATCH,DIRECT"
  } >> "$CONFIG_YAML"
cat >> "$CONFIG_YAML" <<EOF

dns:
  enable: true
  cache-algorithm: arc
  prefer-h3: false
  use-system-hosts: false
  respect-rules: true
  listen: 0.0.0.0:53
  ipv6: false
  default-nameserver:
$(dns_list_lines "$DNS_DEFAULT_NAMESERVER" "$DNS_DEFAULT_NAMESERVER_FALLBACK")
  enhanced-mode: ${DNS_MODE:-fake-ip}
  fake-ip-filter-mode: rule
  fake-ip-range: ${FAKE_IP_RANGE}
  fake-ip-ttl: ${FAKE_IP_TTL}
  fake-ip-filter:
EOF
for var in $(env | grep -E '^FAKE_IP_FILTER[0-9]+=' | sort -V | cut -d= -f1); do
  rule=$(unquote "$(printenv "$var")")
  [ -z "$rule" ] && continue
  printf '%s\n' "$rule" | yaml_rules '    ' >> "$CONFIG_YAML"
done
    cat >> "$CONFIG_YAML" <<EOF
    - MATCH,fake-ip    
EOF
generate_nameserver_policy >>  $CONFIG_YAML
{
  echo "  nameserver:"
  dns_list_lines "$DNS_NAMESERVER" "$DNS_NAMESERVER_FALLBACK"
  echo "  proxy-server-nameserver:"
  dns_list_lines "$DNS_PROXY_SERVER_NAMESERVER" "$DNS_PROXY_SERVER_NAMESERVER_FALLBACK"
} >> "$CONFIG_YAML"
    cat >> "$CONFIG_YAML" <<EOF
hosts:
  common.dot.dns.yandex.net: [77.88.8.8]

sniffer:
  enable: ${SNIFFER:-true}
  override-destination: ${SNIFFER_OVERRIDE_DESTINATION}
  sniff:
    QUIC:
      ports: [443, 8443]
    TLS:
      ports: [443, 8443]
    HTTP:
      ports: [80, 8080-8880]
EOF
  # HTTP больше не выключает override-destination отдельно: теперь все три
  # сниффера следуют общему значению из env.
  generate_sniffer_skips >> "$CONFIG_YAML"
}

# ------------------- NFT -------------------
nft_rules() {
  echo "Applying nftables..."

  nft flush ruleset || true

  nft add table inet filter
  nft add chain inet filter input '{ type filter hook input priority filter; policy accept; }'
  nft add rule inet filter input ct state { established, related, untracked } accept
  nft add rule inet filter input ct state invalid drop

  iface=$(first_iface)
  iface_cidr=$(ip -4 -o addr show dev "$iface" scope global | awk '{print $4}')
  iface_ip=$(ip -4 addr show "$iface" | grep inet | awk '{ print $2 }' | cut -d/ -f1)
  setup_forward_nft

if [ "$TPROXY_ON" = "true" ]; then
  nft create table inet mihomo
  nft add chain inet mihomo pre "{type filter hook prerouting priority filter; policy accept;}"
  nft add rule inet mihomo pre meta iifname != "$iface" return 
  nft add rule inet mihomo pre tcp option mptcp exists drop
  nft add rule inet mihomo pre ip daddr { $iface_cidr, 127.0.0.0/8, 224.0.0.0/4, 255.255.255.255 } return
  nft add rule inet mihomo pre meta l4proto { tcp, udp } meta mark set 0x00000001 tproxy ip to 127.0.0.1:12346 accept
  nft add chain inet mihomo divert "{type filter hook prerouting priority mangle -1; policy accept;}"
  nft add rule inet mihomo divert meta l4proto { tcp, udp } socket transparent 1 meta mark set 0x00000001 accept
  ip rule show | grep -q 'fwmark 0x00000001 lookup 100' || ip rule add fwmark 1 table 100
  ip route replace local 0.0.0.0/0 dev lo table 100
  echo "Mode inbound TProxy(tcp,udp) interface $iface"
else
  nft create table inet mihomo
  nft add chain inet mihomo nat "{type nat hook prerouting priority dstnat + 1; policy accept;}"
  nft add rule inet mihomo nat meta iifname != "$iface" return
  nft add rule inet mihomo nat tcp option mptcp exists drop
  nft add rule inet mihomo nat ip daddr { $iface_cidr, 127.0.0.0/8, 198.19.0.0/30, 224.0.0.0/4, 255.255.255.255 } return
  nft add rule inet mihomo nat meta l4proto tcp redirect to 12345
  ip rule show | grep -q 'iif $iface ipproto tcp lookup main' || ip rule add iif $iface ipproto tcp lookup main priority 10000
  ip rule show | grep -q 'to $iface_cidr lookup main' || ip rule add to $iface_cidr lookup main priority 10001
  ip rule show | grep -q 'to 127.0.0.0/8 lookup main' || ip rule add to 127.0.0.0/8 lookup main priority 10002
  ip rule show | grep -q 'to 224.0.0.0/4 lookup main' || ip rule add to 224.0.0.0/4 lookup main priority 10003
  ip rule show | grep -q 'to 255.255.255.255 lookup main' || ip rule add to 255.255.255.255 lookup main priority 10004
  ip rule show | grep -q 'iif $iface ipproto udp lookup 110' || ip rule add iif $iface ipproto udp lookup 110 priority 10005
  ip route replace default via 100.64.0.1 dev Meta table 110
  echo "Mode inbound Redirect(tcp)+TUN(udp) interface $iface"
fi
[ -n "$ZAPRET_LIST" ] && apply_zapret_nft 300 300 "$ZAPRET_LIST"  zapret  ZAPRET  "$ZAPRET_PACKETS"
[ -n "$ZAPRET2_LIST" ] && apply_zapret_nft 400 400 "$ZAPRET2_LIST" zapret2 ZAPRET2 "$ZAPRET2_PACKETS"
[ -n "$ZAPRET2_WG_DST" ] && apply_zapret2_wg_nft
[ -n "$BYEDPI_LIST" ] && apply_byedpi_nft
for entry in $dscp_to_group; do
  dscp=${entry%%:*}
  table="dscp_${dscp}"
  chain="pre"
  port=$((7000 + dscp))
  nft create table inet $table
  nft add chain inet $table $chain "{type nat hook prerouting priority dstnat; policy accept;}"
  nft add rule inet $table $chain ip dscp != $dscp return
  nft add rule inet $table $chain meta iifname != "$iface" return
  nft add rule inet $table $chain tcp option mptcp exists drop
if [ "$TPROXY_ON" = "true" ]; then
  nft add rule inet $table $chain ip daddr { $iface_cidr, 127.0.0.0/8, 224.0.0.0/4, 255.255.255.255 } return
else
  nft add rule inet $table $chain ip daddr { $iface_cidr, 127.0.0.0/8, 198.19.0.0/30, 224.0.0.0/4, 255.255.255.255 } return
fi
  nft add rule inet $table $chain meta l4proto tcp redirect to $port
done
}

iptables_rules() {
  echo "Applying iptables..."

  iptables -F
  iptables -X
  iptables -t nat -F
  iptables -t nat -X
  iptables -t mangle -F
  iptables -t mangle -X
  iptables -t raw -F
  iptables -t raw -X
  iptables -t filter -F
  iptables -t filter -X
  iptables -P FORWARD DROP
  iptables -t filter -A INPUT   -m conntrack --ctstate ESTABLISHED,RELATED,UNTRACKED -j ACCEPT
  iptables -t filter -A INPUT -m conntrack --ctstate INVALID -j DROP
  iptables -t filter -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED,UNTRACKED -j ACCEPT
  iptables -t filter -A FORWARD -m conntrack --ctstate INVALID -j DROP
  [ -n "$BYEDPI_LIST" ] && apply_byedpi_iptables
  iptables -t nat -A PREROUTING -m addrtype --dst-type LOCAL -j RETURN
  iptables -t nat -A PREROUTING -m addrtype ! --dst-type UNICAST -j RETURN
  iface=$(first_iface)
  iface_cidr=$(ip -4 -o addr show dev "$iface" scope global | awk '{print $4}')
  iface_ip=$(ip -4 addr show "$iface" | grep inet | awk '{ print $2 }' | cut -d/ -f1)
  iptables -t filter -A FORWARD -i "$iface" -o Meta -p udp -j ACCEPT
  sysctl -w net.ipv4.ip_forward=1
  for entry in $dscp_to_group; do
    dscp=${entry%%:*}
    port=$((7000 + dscp))
    iptables -t nat -A PREROUTING -i $iface -p tcp -m dscp --dscp $dscp -j REDIRECT --to-ports $port
  done
  iptables -t nat -A PREROUTING -i $iface -p tcp -j REDIRECT --to-ports 12345
  ip rule show | grep -q 'iif $iface ipproto tcp lookup main' || ip rule add iif $iface ipproto tcp lookup main priority 10000
  ip rule show | grep -q 'to $iface_cidr lookup main' || ip rule add to $iface_cidr lookup main priority 10001
  ip rule show | grep -q 'to 127.0.0.0/8 lookup main' || ip rule add to 127.0.0.0/8 lookup main priority 10002
  ip rule show | grep -q 'to 224.0.0.0/4 lookup main' || ip rule add to 224.0.0.0/4 lookup main priority 10003
  ip rule show | grep -q 'to 255.255.255.255 lookup main' || ip rule add to 255.255.255.255 lookup main priority 10004
  ip rule show | grep -q 'iif $iface ipproto udp lookup 110' || ip rule add iif $iface ipproto udp lookup 110 priority 10005
  ip route replace default via 100.64.0.1 dev Meta table 110
  if iptables -V >/dev/null 2>&1; then
    echo "Mode inbound Redirect(tcp)+TUN(udp) interface $iface"
  else
    log "ERROR: iptables is not installed, TCP is not intercepted. It is downloaded at the first start: give the container internet and DNS, then restart it"
  fi
}

# ------------------- RUN -------------------
# Пять секунд отсчитываются с момента, когда ядро подняло API (порт 9090, 2382 в
# hex): в образах -upx оно сначала распаковывается, и на слабом роутере одно
# это занимает дольше. Без TUN правила не получат маршрута для UDP.
wait_for_meta() {
  _wfm_left=50
  _wfm_max=600
  while [ "$_wfm_left" -gt 0 ] && [ "$_wfm_max" -gt 0 ] && kill -0 "$MIHOMO_PID" 2>/dev/null; do
    if ip link show Meta >/dev/null 2>&1; then
      return 0
    fi
    if grep -q ':2382 [0-9A-F]*:0000 0A' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
      _wfm_left=$((_wfm_left - 1))
    fi
    _wfm_max=$((_wfm_max - 1))
    sleep 0.1
  done
  return 1
}

# Маршрут в TUN пропадает вместе с устройством, а оно создаётся заново при
# перезапуске ядра из дашборда: процесс при этом тот же, и контейнер живёт дальше.
watch_tun_route() {
  (
    while sleep 3 && kill -0 "$MIHOMO_PID" 2>/dev/null; do
      [ -z "$(ip route show table 110 2>/dev/null)" ] || continue
      ip route replace default via 100.64.0.1 dev Meta table 110 2>/dev/null &&
        log "TUN Meta was created anew, the UDP route is restored"
    done
  ) &
}

# ------------------- WEB UI BASIC AUTH -------------------
# busybox httpd читает авторизацию из httpd.conf: строка "/:user:pass"
# закрывает весь сайт целиком, включая /cgi-bin и статику. Файл лежит ВНЕ
# вебрута, иначе httpd отдал бы его как обычный файл.
# BASIC_AUTH_HASH — ГОТОВЫЙ md5-хеш ($1$...); генерится на странице
# «Инструменты». Плейн-пароль тоже работает (busybox сравнит как есть),
# но хранить его в env не стоит. Дефолт: admin / admin.
setup_basic_auth() {
  : > "$HTTPD_CONF" 2>/dev/null || { log "Cannot write $HTTPD_CONF — web UI starts WITHOUT auth"; return 0; }
  chmod 600 "$HTTPD_CONF" 2>/dev/null || true
  if [ -n "$BASIC_AUTH_USER" ] && [ -n "$BASIC_AUTH_HASH" ]; then
    printf '/:%s:%s\n' "$BASIC_AUTH_USER" "$BASIC_AUTH_HASH" >> "$HTTPD_CONF"
    log "Web UI basic auth enabled for user '$BASIC_AUTH_USER'"
    case "$BASIC_AUTH_HASH" in
      "$BASIC_AUTH_HASH_DEFAULT")
        log "WARNING: default web UI password is in use, set BASIC_AUTH_HASH (panel: Tools -> web UI password)"
        ;;
    esac
  else
    log "WARNING: web UI basic auth DISABLED (set BASIC_AUTH_USER / BASIC_AUTH_HASH)"
  fi
}

# happ://crypt* в SUB_LINK*; ключи в /www/assets/happ.js
. /www/lib/provider_names.sh
if [ -r /www/lib/happ.sh ]; then
  . /www/lib/happ.sh
fi

url_encode() {
  awk '
    BEGIN { for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i }
    {
      out = ""
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (c ~ /[A-Za-z0-9._~-]/) out = out c
        else out = out sprintf("%%%02X", ord[c])
      }
      printf "%s", out
    }
  '
}

# $1 = URL подписки, $2 = заголовки k=v#k=v.
# Префикс h. снимает конвертер; он же защищает от столкновения с sub/format.
build_converter_url() {
  _cu="http://127.0.0.1:${WEB_API_PORT:-81}/cgi-bin/xray2mihomo-sub?sub=$(printf '%s' "$1" | url_encode)&format=uri"
  if [ -n "${2:-}" ]; then
    _cu_ifs=$IFS
    IFS='#'
    for _cu_pair in $2; do
      [ -z "$_cu_pair" ] && continue
      case "$_cu_pair" in *=*) ;; *) continue ;; esac
      _cu_k=$(printf '%s' "${_cu_pair%%=*}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
      [ -z "$_cu_k" ] && continue
      _cu_cu="$_cu&h.$(printf '%s' "$_cu_k" | url_encode)=$(printf '%s' "${_cu_pair#*=}" | url_encode)"
      _cu="$_cu_cu"
    done
    IFS=$_cu_ifs
  fi
  printf '%s' "$_cu"
}

# Старые конфиги ссылались на конвертер подписок через порт 80
# (http://127.0.0.1/cgi-bin/xray2mihomo-sub?...). Теперь там basic auth и
# mihomo получил бы 401, поэтому молча переводим такие URL на служебный
# loopback-порт. Значение env при этом не меняется — правится только то,
# что уходит в config.yaml.
normalize_local_sub_url() {
  _u="$1"
  _provider="${2:-SUB_LINK}"
  [ "${WEB_API_PORT:-81}" = "0" ] && { printf '%s' "$_u"; return 0; }
  case "$_u" in
    http://127.0.0.1/cgi-bin/xray2mihomo-sub*|http://localhost/cgi-bin/xray2mihomo-sub*)
      _tail="${_u#*/cgi-bin/xray2mihomo-sub}"
      # log пишет в stdout, а stdout этой функции — сам URL: только в stderr.
      log "$_provider: rewrote local xray2mihomo URL to 127.0.0.1:${WEB_API_PORT} (port 80 is behind basic auth)" >&2
      printf 'http://127.0.0.1:%s/cgi-bin/xray2mihomo-sub%s' "${WEB_API_PORT:-81}" "$_tail"
      ;;
    *) printf '%s' "$_u" ;;
  esac
}

# ------------------- LOOPBACK API LISTENER -------------------
# xray2mihomo-sub дёргает не человек, а сам mihomo: ссылку на него кладут в
# SUB_LINK*, и провайдер обновляется по interval. Через порт 80 это больше не
# работает — там basic auth, а у mihomo нет пароля (в env лежит только хеш).
# Поэтому поднимаем второй httpd, который:
#   * слушает ТОЛЬКО 127.0.0.1 → из LAN недоступен;
#   * раздаёт вебрут с единственным CGI — конвертером подписок.
# Ничего читающего/пишущего файлы (read-file, save-file, draft) тут нет.
# Отключить: WEB_API_PORT=0
setup_api_listener() {
  [ "${WEB_API_PORT:-81}" = "0" ] && { log "Loopback API listener disabled (WEB_API_PORT=0)"; return 0; }
  rm -rf "$API_ROOT"
  mkdir -p "$API_ROOT/cgi-bin"
  : > "$API_HTTPD_CONF" 2>/dev/null || { log "Cannot write $API_HTTPD_CONF, loopback API listener disabled"; return 0; }
  chmod 600 "$API_HTTPD_CONF" 2>/dev/null || true
  cp /www/cgi-bin/xray2mihomo-sub "$API_ROOT/cgi-bin/xray2mihomo-sub" 2>/dev/null || return 0
  chmod +x "$API_ROOT/cgi-bin/xray2mihomo-sub" 2>/dev/null || true
  # vanya-sub — ключи ssconf:// в SUB_LINK*.
  cp /www/cgi-bin/vanya-sub "$API_ROOT/cgi-bin/vanya-sub" 2>/dev/null \
    && chmod +x "$API_ROOT/cgi-bin/vanya-sub" 2>/dev/null || true
  httpd -f -p "127.0.0.1:${WEB_API_PORT:-81}" -h "$API_ROOT" -c "$API_HTTPD_CONF" >/dev/null 2>&1 &
  log "Loopback API listener on 127.0.0.1:${WEB_API_PORT:-81} (xray2mihomo-sub and vanya-sub for SUB_LINK*)"
}

run() {
  mkdir -p "$CONFIG_DIR" "$AWG_DIR" "$TRUSTTUNNEL_DIR" "$OPENVPN_DIR" "$PROXIES_DIR" "$RULE_SET_DIR"
  rm -rf "$RUNTIME_DIR" "$HS5T_DIR"
  mkdir -p "$RUNTIME_DIR" "$HS5T_DIR"
  rm -f /hs5t_*.yml /hs5t_*.sh

  UNSPEC_PREF=$(ip rule show | awk '/lookup unspec/ {print $1}' | tr -d :)
  MASQUERADE_PREF=$(ip rule show | awk '/lookup masquerade/ {print $1}' | tr -d :)
  LOCAL_PREF=$(ip rule show | awk '/lookup local/ {print $1}' | tr -d :)
  MAIN_PREF=$(ip rule show | awk '/lookup main/ {print $1}' | tr -d :)
  DEFAULT_PREF=$(ip rule show | awk '/lookup default/ {print $1}' | tr -d :)

  [ -n "$UNSPEC_PREF" ] && ip rule del pref $UNSPEC_PREF
  [ -n "$MASQUERADE_PREF" ] && ip rule del pref $MASQUERADE_PREF
  ip rule del pref $LOCAL_PREF 2>/dev/null || true
  ip rule del pref $MAIN_PREF 2>/dev/null || true
  ip rule del pref $DEFAULT_PREF 2>/dev/null || true

  ip rule add pref 0 lookup local
  ip rule add pref 32766 lookup main
  ip rule add pref 32767 lookup default

  prepare_interface_routes

  config_file_mihomo
  [ -n "$UI_SECRET" ] || log "WARNING: UI_SECRET is empty: anyone on the network, and any site opened from it, can control mihomo on port 9090"

  # до старта mihomo: иначе первая загрузка конвертированного провайдера
  # упрётся в connection refused и повторится только через interval
  setup_api_listener

  echo "Starting Mihomo $(mihomo -v)"

  SAFE_PATHS="$RUNTIME_DIR" mihomo -d "$CONFIG_DIR" -f "$CONFIG_YAML" &
  MIHOMO_PID=$!

  # TUN есть, только если перехват идёт через него: с tproxy ждать нечего, а
  # ожидание задерживало правила перехвата на пять секунд.
  tun_mode=0
  if grep -q '^  - name: tun-in$' "$CONFIG_YAML"; then tun_mode=1; wait_for_meta; fi

  watch_external_ui_config

  if lsmod | grep nf_tables >/dev/null 2>&1; then
    nft_rules
  else
    iptables_rules
  fi
  [ "$tun_mode" = 0 ] || watch_tun_route

  if lsmod | grep nf_tables >/dev/null 2>&1; then
    start_zapret_processes 300 nfqws  "$ZAPRET_LIST"
    start_zapret_processes 400 nfqws2 "$ZAPRET2_LIST"
    start_zapret2_wg
  fi

  if [ "${BYEDPI}" = "true" ]; then
    start_byedpi_processes
  fi

  WEBROOT=/dev/shm/web
  mkdir -p "$WEBROOT"
  rm -rf "$WEBROOT/cgi-bin"
  cp -r /www/cgi-bin "$WEBROOT/cgi-bin"
  chmod +x "$WEBROOT/cgi-bin/"* 2>/dev/null || true
  for item in assets templates favicon.png style.css ui.js; do
    [ -e "/www/$item" ] && ln -sfn "/www/$item" "$WEBROOT/$item"
  done
  WWW_DIR="$WEBROOT" /bin/sh /www/render_static.sh >/dev/null 2>&1 &
  RENDER_PID=$!
  wait "$RENDER_PID" 2>/dev/null || true
  setup_basic_auth
  httpd -f -p 80 -h "$WEBROOT" -c "$HTTPD_CONF" >/dev/null 2>&1 &

  wait $MIHOMO_PID
}

run || exit 1
