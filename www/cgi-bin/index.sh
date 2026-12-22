#!/bin/sh

CONFIG_DIR="${CONFIG_DIR:-/root/.config/mihomo}"
RUNTIME_DIR="${RUNTIME_DIR:-/dev/shm/mihomo}"
AWG_DIR="$CONFIG_DIR/awg"
TRUSTTUNNEL_DIR="$CONFIG_DIR/trusttunnel"
OPENVPN_DIR="$CONFIG_DIR/openvpn"
PROXIES_DIR="$CONFIG_DIR/proxies_mount"
RULE_SET_DIR="$CONFIG_DIR/rule_set_list"
CONTAINER_NAME="${CONTAINER_NAME:-mihomo-proxy-ros}"

qs_get() {
  key="$1"
  printf '%s' "${QUERY_STRING:-}" | tr '&' '\n' | awk -F= -v k="$key" '$1==k {print $2; exit}'
}

page="$(qs_get page)"
# Значение уходит в атрибут <body data-page="...">, поэтому только [a-z0-9-].
# Раньше сюда попадала сырая строка из QUERY_STRING.
case "$page" in
  ''|*[!a-z0-9-]*) page="overview" ;;
esac
STATIC_MODE="${STATIC_MODE:-false}"

page_url() {
  id="$1"
  if [ "$STATIC_MODE" = "true" ]; then
    [ "$id" = "overview" ] && printf 'index.html' || printf '%s.html' "$id"
  else
    printf '/cgi-bin/index.sh?page=%s' "$id"
  fi
}

asset_url() {
  path="$1"
  if [ "$STATIC_MODE" = "true" ]; then
    printf '%s' "${path#/}"
  else
    printf '/%s' "${path#/}"
  fi
}

h() {
  sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g'
}

env_raw() {
  printenv "$1" 2>/dev/null || true
}

ORIGINAL_ENV_FILE="${ORIGINAL_ENV_FILE:-/dev/shm/mihomo-original-envs}"

env_exists() {
  name="$1"
  if [ -f "$ORIGINAL_ENV_FILE" ]; then
    grep -qx "$name" "$ORIGINAL_ENV_FILE" 2>/dev/null
  else
    [ -n "$(env_raw "$name")" ]
  fi
}

env_default() {
  val="$(env_raw "$1")"
  [ -n "$val" ] && printf '%s' "$val" || printf '%s' "$2"
}

env_attr() {
  env_default "$1" "$2" | h
}

# busybox httpd отдаёт CGI урезанный PATH, а iproute2 лежит в /sbin или /usr/bin
ip_bin() {
  for _c in ip /sbin/ip /usr/sbin/ip /bin/ip /usr/bin/ip; do
    command -v "$_c" >/dev/null 2>&1 && { printf '%s' "$_c"; return 0; }
  done
  return 1
}

# --- Маскировка секретов ---
# Значения этих env — UUID прокси, пароли подписок, токены в headers, secret
# external-controller. В HTML они не печатаются: страницы пре-рендерятся в
# статические *.html и оседают в дисковом кэше браузера. Вместо значения идёт
# метка «задано» + кнопка «Показать», которая тянет значение через env-state.
is_secret_env() {
  _n="$1"
  case "$_n" in
    UI_SECRET|*_HEADERS) return 0 ;;
  esac
  for _p in SUB_LINK MIXED_IN_USER SOCKS LINK; do
    case "$_n" in
      "$_p") return 0 ;;
      "$_p"*)
        # секретна только сама ссылка (LINK1), но не её под-ключи
        # (LINK1_DIALER_PROXY) — значит после префикса должны быть цифры.
        _s="${_n#$_p}"
        case "$_s" in
          ''|*[!0-9]*) ;;
          *) return 0 ;;
        esac
        ;;
    esac
  done
  return 1
}

# Маскировка выключена по умолчанию: панель нужна для правки этих значений,
# а прятать их за кнопку «Показать» мешает работе. WEB_MASK_SECRETS=true включает.
env_masked() {
  [ "${WEB_MASK_SECRETS:-false}" = "true" ] || return 1
  is_secret_env "$1" && env_exists "$1"
}

# value="..." для инпута с учётом маскировки
env_attr_masked() {
  env_masked "$1" && return 0
  env_attr "$1" "${2:-}"
}

# data-атрибуты и placeholder для скрытого поля
secret_attrs() {
  env_masked "$1" && printf ' data-secret="1" data-secret-hidden="1" placeholder="•••••••• задано"'
}

# кнопка раскрытия; $2 — необязательный CSS-класс
secret_btn() {
  env_masked "$1" && printf '<button type="button" class="secret-reveal %s" data-secret-for="%s" onclick="revealSecret(this)" title="Показать сохранённое значение">Показать</button>' "${2:-}" "$1"
}

yaml_link_name() {
  base="$(basename "$1")"
  case "$base" in
    *.conf|*.ovpn|*.toml) printf '%s.yaml' "${base%.*}" ;;
    *) printf '%s' "$base" ;;
  esac
}

mounted_file_links() {
  dir="$1"
  ls "$dir" 2>/dev/null | while IFS= read -r file; do
    [ -n "$file" ] || continue
    yaml="$(yaml_link_name "$file")"
    printf '<a class="mount-link" href="%s#%s"><span>%s</span><small>%s</small></a>\n' "$(page_url yaml)" "$(printf '%s' "$yaml" | h)" "$(printf '%s' "$file" | h)" "$(printf '%s' "$yaml" | h)"
  done
}

is_set() {
  env_exists "$1" && printf 'set' || printf 'default'
}

checked() {
  val="$(env_default "$1" "$2")"
  [ "$val" = "true" ] && printf ' checked'
}

selected() {
  [ "$(env_default "$1" "$3")" = "$2" ] && printf ' selected'
}

count_env() {
  printenv | grep -E "$1" | wc -l | tr -d ' '
}

env_names() {
  pattern="$1"
  if [ -f "$ORIGINAL_ENV_FILE" ]; then
    sed 's/$/=/' "$ORIGINAL_ENV_FILE" | grep -E "$pattern" | sed 's/=$//' | sort -V
  else
    printenv | grep -E "$pattern" | cut -d= -f1 | sort -V
  fi
}

sanitize_rule_group_name() {
  printf '%s' "$1" | xargs | sed 's/[^a-zA-Z0-9_-]//g'
}

group_env_prefix() {
  printf '%s' "$1" | tr '-' '_' | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9_]/_/g'
}

custom_rule_group_names() {
  {
    for var in $(env_names '^RULE_SET[0-9]+_BASE64='); do
      value="$(env_raw "$var")"
      case "$value" in
        *"#"*) sanitize_rule_group_name "${value#*#}" ;;
      esac
    done
    if [ -d "$RULE_SET_DIR" ]; then
      for f in "$RULE_SET_DIR"/*; do
        [ -f "$f" ] || continue
        raw="$(basename "$f")"
        sanitize_rule_group_name "${raw%.*}"
      done
    fi
  } | sed '/^$/d' | sort -u
}

custom_rule_group_records() {
  {
    for var in $(env_names '^RULE_SET[0-9]+_BASE64='); do
      value="$(env_raw "$var")"
      case "$value" in
        *"#"*)
          name="$(sanitize_rule_group_name "${value#*#}")"
          [ -n "$name" ] && printf '%s|base64|%s\n' "$name" "$var"
          ;;
      esac
    done
    if [ -d "$RULE_SET_DIR" ]; then
      for f in "$RULE_SET_DIR"/*; do
        [ -f "$f" ] || continue
        raw="$(basename "$f")"
        name="$(sanitize_rule_group_name "${raw%.*}")"
        [ -n "$name" ] && printf '%s|mount|%s\n' "$name" "$raw"
      done
    fi
  } | awk -F'|' '!seen[$1]++'
}

config_rule_lines() {
  config="$CONFIG_DIR/config.yaml"
  [ -f "$config" ] || return 0
  awk '
    $0 == "rules:" {inside=1; next}
    inside && /^[^[:space:]]/ {inside=0}
    inside && /^[[:space:]]*-[[:space:]]*/ {
      sub(/^[[:space:]]*-[[:space:]]*/, "")
      print
    }
  ' "$config"
}

active_yaml_files() {
  config="$RUNTIME_DIR/config.yaml"
  [ -f "$config" ] && printf '%s\n' "$config"

  if [ -f "$config" ]; then
    awk '
      /^[[:space:]]*path:[[:space:]]*/ {
        sub(/^[[:space:]]*path:[[:space:]]*/, "", $0)
        gsub(/^["'\'']|["'\'']$/, "", $0)
        print
      }
    ' "$config" | while IFS= read -r path; do
      [ -n "$path" ] || continue
      case "$path" in
        /*) file="$path" ;;
        *) file="$RUNTIME_DIR/$path" ;;
      esac
      [ -f "$file" ] && printf '%s\n' "$file"
    done

    for payload in "$RUNTIME_DIR"/*_ruleset_payload.txt; do
      [ -f "$payload" ] || continue
      base="$(basename "$payload" _ruleset_payload.txt)"
      if grep -q "${base}_ruleset" "$config" 2>/dev/null; then
        printf '%s\n' "$payload"
      fi
    done
  fi

  for name in $(env_names '^BYEDPI_CMD[0-9]*='); do
    idx="${name#BYEDPI_CMD}"
    [ "$idx" = "$name" ] && idx=0
    [ -f "/hs5t_${idx}.yml" ] && printf '%s\n' "/hs5t_${idx}.yml"
  done
}

field() {
  name="$1"; label="$2"; hint="$3"; placeholder="$4"; type="${5:-text}"; default="${6:-}"
  value="$(env_attr_masked "$name" "$default")"
  state="$(is_set "$name")"
  if env_masked "$name"; then
    ph_attr="$(secret_attrs "$name")"
  else
    ph_attr=" placeholder=\"$(printf '%s' "$placeholder" | h)\""
  fi
  cat <<EOF
<label class="field" data-env="$name">
  <span><b>$label</b><em>$name</em></span>
  <input type="$type" name="$name" value="$value"$ph_attr data-default="$(printf '%s' "$default" | h)">$(secret_btn "$name")
  <small>$hint</small>
  <i>$state</i>
</label>
EOF
}

textarea_field() {
  name="$1"; label="$2"; hint="$3"; placeholder="$4"; default="${5:-}"
  value="$(env_default "$name" "$default" | h)"
  state="$(is_set "$name")"
  cat <<EOF
<label class="field field-wide" data-env="$name">
  <span><b>$label</b><em>$name</em></span>
  <textarea name="$name" placeholder="$(printf '%s' "$placeholder" | h)" data-default="$(printf '%s' "$default" | h)">$value</textarea>
  <small>$hint</small>
  <i>$state</i>
</label>
EOF
}

select_field() {
  name="$1"; label="$2"; hint="$3"; default="$4"; options="$5"
  state="$(is_set "$name")"
  cat <<EOF
<label class="field" data-env="$name">
  <span><b>$label</b><em>$name</em></span>
  <select name="$name" data-default="$default">
EOF
  for opt in $options; do
    printf '<option value="%s"%s>%s</option>\n' "$opt" "$(selected "$name" "$opt" "$default")" "$opt"
  done
  cat <<EOF
  </select>
  <small>$hint</small>
  <i>$state</i>
</label>
EOF
}

toggle_field() {
  name="$1"; label="$2"; hint="$3"; default="$4"
  state="$(is_set "$name")"
  cat <<EOF
<label class="toggle" data-env="$name">
  <input type="checkbox" name="$name" value="true" data-default="$default"$(checked "$name" "$default")>
  <span></span>
  <b>$label</b>
  <small>$hint</small>
  <i>$name · $state</i>
</label>
EOF
}

# --- Стратегии DPI: метка имени в конце значения ---
# "<аргументы> #ИМЯ" — метка уходит в имя прокси (ZAPRET_1_ИМЯ), в командную
# строку nfqws/byedpi не попадает. Разбор здесь повторяет strategy_label из
# entrypoint.sh: метка — только последний сегмент после '#' без пробелов и
# служебных символов.
strategy_label_of() {
  case "$1" in *#*) ;; *) return 0 ;; esac
  _sl_tail="${1##*#}"
  [ -n "$_sl_tail" ] || return 0
  printf '%s' "$_sl_tail" | grep -qE '^[^[:space:]=/\,"#]+$' || return 0
  printf '%s' "$_sl_tail"
}

strategy_cmd_of() {
  if [ -n "$(strategy_label_of "$1")" ]; then
    printf '%s' "${1%#*}" | sed 's/[[:space:]]*$//'
  else
    printf '%s' "$1"
  fi
}

# Поле аргументов строки DPI. Настоящая env лежит в скрытом input внутри той
# же <label>: applyIndexedBatch переименовывает input[name] и обновляет
# подпись через closest("label"), поэтому скрытое поле обязано быть внутри.
dpi_cmd_field() {
  _dcf_name="$1"; _dcf_ph="$2"
  _dcf_val="$(env_raw "$_dcf_name")"
  printf '<label><span>%s</span>' "$_dcf_name"
  printf '<input type="hidden" name="%s" value="%s" data-dpi-value data-default="">' \
    "$_dcf_name" "$(printf '%s' "$_dcf_val" | h)"
  printf '<input class="dpi-cmd" value="%s" placeholder="%s"></label>' \
    "$(strategy_cmd_of "$_dcf_val" | h)" "$(printf '%s' "$_dcf_ph" | h)"
}

# Поле имени стратегии. Значение не отдельная env: syncStrategyRow склеивает
# его с аргументами обратно в "<аргументы> #ИМЯ".
dpi_label_field() {
  _dlf_val="$(env_raw "$1")"
  printf '<label class="dpi-name"><span>Имя прокси</span>'
  printf '<input class="dpi-label" value="%s" placeholder="без имени"></label>' \
    "$(strategy_label_of "$_dlf_val" | h)"
}

# --- Списочные env секции dns ---
# Одна env на секцию, элементы через запятую. Значение живёт в скрытом input,
# видимые строки собираются обратно в него из JS (syncDnsListEditor).
# Аргументы: $1 env, $2 заголовок, $3 ключ mihomo, $4 placeholder, $5 подсказка, $6 default
dns_list_editor() {
  dle_env="$1"; dle_title="$2"; dle_key="$3"; dle_ph="$4"; dle_hint="$5"; dle_default="${6:-}"
  dle_val="$(env_default "$dle_env" "$dle_default")"
  dle_ph_h="$(printf '%s' "$dle_ph" | h)"
  cat <<EOF
  <div class="dns-list-editor" data-env="$dle_env" data-placeholder="$dle_ph_h">
    <div class="dns-list-head">
      <b>$dle_title</b>
      <span>$dle_env · $dle_key</span>
      <button type="button" onclick="addDnsListRow(this)">Добавить</button>
    </div>
    <input type="hidden" name="$dle_env" value="$(printf '%s' "$dle_val" | h)" data-default="$(printf '%s' "$dle_default" | h)" data-dns-list-value>
    <div class="dns-list-rows">
EOF
  OLDIFS=$IFS
  IFS=','
  for raw in $dle_val; do
    item="$(printf '%s' "$raw" | xargs)"
    [ -z "$item" ] && continue
    printf '      <div class="dns-list-row"><input class="dns-list-item" value="%s" placeholder="%s"><button type="button" onclick="removeDnsListRow(this)">Удалить</button></div>\n' \
      "$(printf '%s' "$item" | h)" "$dle_ph_h"
  done
  IFS=$OLDIFS
  cat <<EOF
    </div>
    <small>$dle_hint</small>
    <i>$(is_set "$dle_env")</i>
  </div>
EOF
}

# Пресеты готовых панелей. Отдельной env у выбора нет: select только
# подставляет ссылку в EXTERNAL_UI_URL, а текущий пресет определяется по
# самой ссылке. Список совпадает с mihomo-remnasub-ros.
external_ui_preset_field() {
  _eup_url="$(env_default EXTERNAL_UI_URL "https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip")"
  case "$_eup_url" in
    *dist-cdn-fonts.zip) _eup_cur=zashboard-cdn ;;
    *zashboard*)         _eup_cur=zashboard ;;
    *metacubexd*)        _eup_cur=metacubexd ;;
    *Yacd-meta*|*yacd*)  _eup_cur=yacd-meta ;;
    *)                   _eup_cur=custom ;;
  esac
  cat <<'EOF'
<label class="field">
  <span><b>Готовая панель</b><em>подставляет EXTERNAL_UI_URL</em></span>
  <select id="externalUiPreset" onchange="applyExternalUiPreset(this)">
EOF
  for _eup_opt in "zashboard-cdn|Zashboard, компактная" "zashboard|Zashboard, полная" \
                  "metacubexd|MetaCubeXD" "yacd-meta|Yacd-meta" "custom|Свой URL"; do
    _eup_val="${_eup_opt%%|*}"
    _eup_sel=""
    [ "$_eup_val" = "$_eup_cur" ] && _eup_sel=" selected"
    printf '    <option value="%s"%s>%s</option>\n' "$_eup_val" "$_eup_sel" "${_eup_opt#*|}"
  done
  cat <<'EOF'
  </select>
  <small>Кнопка <b>Панель Mihomo</b> в шапке открывает контроллер на порту <code>9090</code>. Zashboard и Yacd-meta принимают адрес и пароль прямо в ссылке и подключаются сами. Свежие сборки MetaCubeXD параметры из ссылки игнорируют, поэтому контейнер прописывает адрес контроллера в её <code>config.js</code>: форма подключения открывается уже заполненной, пароль из <code>UI_SECRET</code> вводится один раз и запоминается панелью.</small>
  <i>preset</i>
</label>
EOF
}

dns_policy_editor() {
  current="$(env_default NAMESERVER_POLICY "")"
  cat <<EOF
  <input type="hidden" name="NAMESERVER_POLICY" id="nameserverPolicyValue" value="$(printf '%s' "$current" | h)">
  <div class="dns-policy-editor">
    <div class="dns-policy-head">
      <b>Nameserver policy</b>
      <span>NAMESERVER_POLICY</span>
      <button type="button" onclick="addDnsPolicyRow('', '', '')">Добавить policy</button>
    </div>
    <div class="dns-policy-grid dns-policy-labels">
      <span><a href="https://wiki.metacubex.one/ru/config/dns/#nameserver-policy" target="_blank" rel="noopener">Ресурс *</a></span>
      <span><a href="https://wiki.metacubex.one/ru/config/dns/#nameserver-policy" target="_blank" rel="noopener">DNS сервер *</a></span>
      <span><a href="https://wiki.metacubex.one/ru/config/dns/#_2" target="_blank" rel="noopener">Параметры DNS</a></span>
      <span></span>
    </div>
    <div id="dnsPolicyRows" class="dns-policy-rows">
EOF
  if [ -n "$current" ]; then
    OLDIFS=$IFS
    IFS=','
    for raw in $current; do
      item="$(printf '%s' "$raw" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      [ -z "$item" ] && continue
      case "$item" in *#*) ;; *) continue ;; esac
      matcher="${item%%#*}"
      rest="${item#*#}"
      dns="${rest%%#*}"
      params=""
      [ "$dns" != "$rest" ] && params="${rest#*#}"
      cat <<EOF
      <div class="dns-policy-grid dns-policy-row">
        <input class="dns-policy-match" value="$(printf '%s' "$matcher" | h)" placeholder="+.example.com или rule-set:name">
        <input class="dns-policy-server" value="$(printf '%s' "$dns" | h)" placeholder="https://dns.quad9.net/dns-query">
        <input class="dns-policy-params" value="$(printf '%s' "$params" | h)" placeholder="disable-ipv6=true&disable-qtype-65=true">
        <button type="button" onclick="removeDnsPolicyRow(this)">Удалить</button>
      </div>
EOF
    done
    IFS=$OLDIFS
  fi
  cat <<'EOF'
    </div>
    <small>Для каждой строки обязательно заполнить ресурс и DNS сервер. Третью колонку, параметры DNS, можно оставлять пустой. На выходе собирается NAMESERVER_POLICY в формате matcher#dns#params, строки разделяются запятыми.</small>
  </div>
EOF
}

section_start() {
  title="$1"; text="$2"
  cat <<EOF
<section class="panel">
  <div class="section-head">
    <div>
      <h2>$title</h2>
      <p>$text</p>
    </div>
  </div>
EOF
}

# Begin a section that is also a tab panel.
# Args: $1=tab-id (matches data-tab in the page-tabs nav), $2=title, $3=description.
section_start_tab() {
  tab_id="$1"; title="$2"; text="$3"
  cat <<EOF
<section class="panel tab-panel" data-tab="$tab_id" hidden>
  <div class="section-head">
    <div>
      <h2>$title</h2>
      <p>$text</p>
    </div>
  </div>
EOF
}

# Render the sticky tab navigation at the top of a tabbed page.
# Args: pairs of "tab-id" "Label", repeated. Example:
#   page_tabs_nav health "Health-check" link "LINK" sub-link "SUB_LINK"
page_tabs_nav() {
  printf '<nav class="page-tabs" role="tablist" aria-label="Разделы страницы">'
  while [ "$#" -ge 2 ]; do
    tid="$1"; tlabel="$2"; shift 2
    printf '<button type="button" class="page-tab" data-tab="%s" role="tab" aria-selected="false">'\
'<span class="page-tab-label">%s</span>'\
'<span class="badge badge-changed" data-kind="changed" hidden></span>'\
'<span class="badge badge-error"   data-kind="error"   hidden></span>'\
'</button>' \
      "$(printf '%s' "$tid" | h)" "$(printf '%s' "$tlabel" | h)"
  done
  printf '</nav>\n'
}

section_end() {
  printf '</section>\n'
}

# --- Слепок файлов на момент рендера ---
# Страницы панели рендерятся один раз, при старте контейнера (render_static.sh),
# а файлы на диске меняются в любой момент. Слепок фиксирует, какие файлы видел
# контейнер при запуске, — с ним JS сравнивает живой список из list-files и
# помечает, что добавлено, изменено или удалено уже после старта и вступит в
# силу только после перезапуска. Для env то же самое делает сравнение черновика
# с отрендеренными значениями.
json_str() {
  # JSON-строка без кавычек по краям; «<» экранируется, чтобы имя файла не
  # могло закрыть <script> раньше времени.
  printf '%s' "$1" | awk '
    BEGIN { for (i = 1; i < 32; i++) ctrl[sprintf("%c", i)] = sprintf("\\u%04x", i) }
    {
      gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/</, "\\u003c")
      for (c in ctrl) gsub(c, ctrl[c])
      if (NR > 1) printf "\\n"
      printf "%s", $0
    }'
}

startup_files_json() {
  printf '{'
  _sf_first_type=1
  for _sf_pair in "ruleset:$RULE_SET_DIR" "awg:$AWG_DIR" "proxy:$PROXIES_DIR" \
                  "trusttunnel:$TRUSTTUNNEL_DIR" "openvpn:$OPENVPN_DIR" \
                  "fakebin:/zapret-fakebin" "zlist:/zapret-lists"; do
    _sf_type="${_sf_pair%%:*}"
    _sf_dir="${_sf_pair#*:}"
    [ "$_sf_first_type" -eq 1 ] || printf ','
    _sf_first_type=0
    printf '"%s":' "$_sf_type"
    if [ ! -d "$_sf_dir" ]; then
      # каталог не смонтирован — это не «пусто», а «нечего сравнивать»
      printf 'null'
      continue
    fi
    printf '{'
    _sf_first=1
    for _sf_f in "$_sf_dir"/*; do
      [ -f "$_sf_f" ] || continue
      _sf_sum="$(cksum < "$_sf_f" 2>/dev/null | awk '{print $1}')"
      [ "$_sf_first" -eq 1 ] || printf ','
      _sf_first=0
      printf '"%s":"%s"' "$(json_str "$(basename "$_sf_f")")" "${_sf_sum:-0}"
    done
    printf '}'
  done
  printf '}'
}

startup_files_script() {
  printf '<script id="startup-files" type="application/json">'
  startup_files_json
  printf '</script>\n'
}

nav_group() {
  printf '<div class="nav-group">%s</div>\n' "$1"
}

nav_item() {
  id="$1"; title="$2"; icon="$3"
  class=""
  [ "$page" = "$id" ] && class="active"
  printf '<a class="%s" href="%s"><span>%s</span>%s</a>\n' "$class" "$(page_url "$id")" "$icon" "$title"
}

header() {
  echo "Content-Type: text/html; charset=utf-8"
  # Страница содержит значения env — в кэш её класть нельзя.
  # 'unsafe-inline' обязателен: инлайн-бутстрап темы в <head> и onclick-хендлеры.
  # connect-src 'self' — даже при XSS утечь наружу нечему: все fetch локальные.
  echo "Cache-Control: no-store"
  # same-origin, а не no-referrer: Referer — единственный сигнал происхождения,
  # который busybox httpd пробрасывает в CGI, на нём построен csrf-guard.
  echo "Referrer-Policy: same-origin"
  echo "X-Content-Type-Options: nosniff"
  echo "X-Frame-Options: DENY"
  echo "Content-Security-Policy: default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
  echo
  cat <<EOF
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <!-- Дублируем политику в meta: пре-рендеренные *.html отдаёт busybox httpd,
       а он не умеет добавлять заголовки. frame-ancestors в meta игнорируется,
       поэтому от кликджекинга статику прикрывает только basic auth. -->
  <meta http-equiv="Content-Security-Policy" content="default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; form-action 'self'; base-uri 'none'">
  <meta name="referrer" content="same-origin">
  <script>(function(){try{var t=localStorage.getItem("mihomo-theme")||"dark";document.documentElement.setAttribute("data-theme",t);}catch(e){document.documentElement.setAttribute("data-theme","dark");}})();</script>
  <link rel="icon" href="$(asset_url favicon.png)">
  <link rel="stylesheet" href="$(asset_url style.css)">
  <script src="$(asset_url ui.js)" defer></script>
  <script src="$(asset_url assets/happ.js)" defer></script>
  <title>Mihomo Proxy ROS</title>
</head>
<body data-page="$page">
EOF
  startup_files_script
  cat <<EOF
<div class="app">
  <aside class="side">
    <a class="brand" href="$(page_url overview)">
      <img src="$(asset_url favicon.png)" alt="">
      <strong>MihomoProxyRoS</strong>
      <small>ENV control panel</small>
    </a>
    <button class="nav-toggle" type="button" aria-expanded="false" aria-controls="sideNav" onclick="toggleSideNav(this)"><span class="nav-toggle-current"></span><b aria-hidden="true">☰</b></button>
    <nav id="sideNav">
EOF
  # Порядок — это путь настройки: откуда брать прокси, как их собрать в
  # группы и что куда направить; ядро и порты трогают реже, проверка — в конце.
  # Идентификаторы страниц прежние: на них завязан статический рендер.
  nav_item overview "Обзор" "⌁"
  nav_group "Откуда выходить"
  nav_item providers "Прокси-провайдеры" "+"
  nav_item dpi "Обход DPI" "◇"
  nav_group "Куда что направлять"
  nav_item groups "Прокси-группы" "☷"
  nav_item rules "Правила и сайты" "≡"
  nav_item rulesets "Наборы правил" "▣"
  nav_group "Настройки"
  nav_item core "Ядро и DNS" "⚙"
  nav_item listeners "Входящие подключения" "⇥"
  nav_group "Проверка"
  nav_item yaml "Итоговый YAML" "{}"
  nav_item tools "Инструменты" "↯"
  cat <<EOF
    </nav>
    <details class="side-note">
      <summary>Как это работает</summary>
      <span>Правки в панели — черновик. Кнопка «Команды MikroTik» превращает его в команды RouterOS: их вставляют в терминал роутера, и контейнер перезапускается с новыми настройками.</span>
    </details>
  </aside>
  <main class="main">
    <header class="top">
      <div>
        <p class="eyebrow">контейнер · $CONTAINER_NAME</p>
        <h1>MihomoProxyRoS</h1>
      </div>
      <div class="top-actions">
        <button class="theme-btn" type="button" onclick="toggleTheme()" aria-label="Toggle theme">
          <span class="theme-dot"></span>
          <b id="themeLabel">Темная</b>
        </button>
        <button class="panel-open" type="button" onclick="openMihomoPanel(this)" data-ui-url="$(env_attr EXTERNAL_UI_URL "https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip")" title="Открыть панель mihomo: адрес контейнера, порт 9090, secret подставляется автоматически"><span aria-hidden="true">◫</span>Панель Mihomo</button>
        <button class="primary command-trigger" type="button" onclick="generateCommands()">Команды MikroTik</button>
        <details class="more-menu">
          <summary title="Сбросить черновик" aria-label="Ещё">⋯</summary>
          <div class="more-menu-list">
            <button class="ghost reset-btn" type="button" onclick="resetCurrentPageDraft()" title="Вернуть поля этой страницы к значениям с роутера">Сбросить страницу</button>
            <button class="ghost reset-btn" type="button" onclick="resetUiDraft()" title="Стереть все несохранённые правки на всех страницах">Сбросить всё</button>
          </div>
        </details>
      </div>
    </header>
    <form id="envForm">
EOF
}

footer() {
  # Снимок env групп и правил нужен командам DNS на любой странице: домен
  # убирается с роутера, только если его нет больше ни в одной группе.
  [ -n "${RULES_ENV_SNAPSHOT_DONE:-}" ] || rules_env_snapshot
  cat <<'EOF'
    <div class="bottom-submit">
      <span class="bottom-submit-label"></span>
      <button class="primary command-trigger" type="button" onclick="generateCommands()">Команды MikroTik</button>
    </div>
    </form>
    <section id="commands" class="command-panel" hidden>
      <button type="button" class="command-close" onclick="hideCommands()" title="Закрыть">&#10005;</button>
      <div>
        <h2>Что изменится на роутере</h2>
        <p>Ниже — всё, чем черновик отличается от того, что сейчас стоит в контейнере. Проверьте список, затем скопируйте команды и вставьте их в терминал роутера (Winbox → New Terminal или SSH): контейнер остановится, получит новые переменные и запустится снова.</p>
      </div>
      <div id="commandsChanges" class="changes-box"></div>
      <div class="command-main">
        <div class="command-main-head">
          <b>Команды для терминала</b>
          <button class="primary" type="button" onclick="copyCommands()">Скопировать команды</button>
        </div>
        <textarea id="commandsAllText" readonly spellcheck="false" aria-label="Команды RouterOS по всем изменениям"></textarea>
      </div>
      <details class="command-more">
        <summary>Дополнительно</summary>
        <label class="command-list-field">
          <span>Имя env list на роутере</span>
          <input id="commandEnvList" value="MihomoProxyRoS" spellcheck="false">
          <small>Список переменных, к которому подключён контейнер. Меняйте, только если при установке задавали своё имя.</small>
        </label>
        <label>
          <span>Только изменения этой страницы</span>
          <textarea id="commandsText" readonly spellcheck="false"></textarea>
        </label>
      </details>
    </section>
  </main>
</div>
<div class="modal" id="ruleSetModal" hidden>
  <div class="modal-backdrop" onclick="closeRuleSetModal()"></div>
  <div class="modal-content">
    <header><b>&#1056;&#1077;&#1076;&#1072;&#1082;&#1090;&#1086;&#1088; rule-set</b><button type="button" onclick="closeRuleSetModal()">&#10005;</button></header>
    <div class="modal-body">
      <label><span>&#1048;&#1084;&#1103; rule-set</span><input id="ruleSetModalName" placeholder="custom" autocomplete="off"><small class="name-hint" id="ruleSetModalNameHint" aria-live="polite"></small></label>
      <label><span>&#1055;&#1088;&#1072;&#1074;&#1080;&#1083;&#1072; (plain-text)</span><textarea id="ruleSetModalPlain" rows="10" placeholder="DOMAIN,example.com&#10;DOMAIN-SUFFIX,example.org"></textarea></label>
      <div class="rule-set-preview"><b>Preview base64</b><code id="ruleSetModalPreview"></code></div>
    </div>
    <footer class="modal-footer">
      <button type="button" class="primary" onclick="saveRuleSetModal()">&#1055;&#1088;&#1080;&#1084;&#1077;&#1085;&#1080;&#1090;&#1100;</button>
      <button type="button" class="ghost" onclick="closeRuleSetModal()">&#1054;&#1090;&#1084;&#1077;&#1085;&#1072;</button>
    </footer>
  </div>
</div>
</body>
</html>
EOF
}

overview_page() {
  link_count="$(count_env '^LINK[0-9]*=')"
  sub_count="$(count_env '^SUB_LINK[0-9]+=')"
  socks_count="$(count_env '^SOCKS[0-9]+=')"
  group_count="$(env_default GROUP '' | tr ',' '\n' | sed '/^[[:space:]]*$/d' | wc -l | tr -d ' ')"
  dpi_count="$(printenv | grep -E '^(BYEDPI_CMD|ZAPRET_CMD|ZAPRET2_CMD)' | wc -l | tr -d ' ')"
  yaml_count="$(active_yaml_files | sort -u | wc -l | tr -d ' ')"
  awg_count=0
  if [ -d "$AWG_DIR" ]; then
    for f in "$AWG_DIR"/*.conf; do [ -f "$f" ] && awg_count=$((awg_count + 1)); done
  fi
  mount_count=0
  if [ -d "$PROXIES_DIR" ]; then
    for f in "$PROXIES_DIR"/*.yaml "$PROXIES_DIR"/*.yml; do [ -f "$f" ] && mount_count=$((mount_count + 1)); done
  fi
  source_count=$((link_count + sub_count + socks_count + dpi_count + awg_count + mount_count))
  route_count="$(count_env '^([A-Z0-9_]+_(GEOSITE|GEOIP|AS|DOMAIN|SUFFIX|KEYWORD|IPCIDR|SRCIPCIDR|DSCP)|RULES[0-9]+|RULE_SET[0-9]+_BASE64)=')"

  # Шаг выполнен — галочка; нет — подсказка, что сделать и где.
  step() {
    _done="$1"; _title="$2"; _text="$3"; _href="$4"; _action="$5"
    if [ "$_done" = "1" ]; then _cls="step done"; _mark="✓"; else _cls="step"; _mark="○"; fi
    printf '<li class="%s"><span class="step-mark">%s</span><div><b>%s</b><span>%s</span></div>' "$_cls" "$_mark" "$_title" "$_text"
    [ -n "$_href" ] && printf '<a class="step-action" href="%s">%s</a>' "$_href" "$_action"
    printf '</li>\n'
  }

  cat <<EOF
<section class="overview-head">
  <div>
    <p class="eyebrow">состояние контейнера</p>
    <h2>Обзор</h2>
    <p>Панель собирает переменные окружения контейнера. Путь настройки простой: добавить прокси, решить, какой трафик через что пускать, и отправить изменения на роутер.</p>
  </div>
  <div class="config-card">
    <span>итоговый конфиг</span>
    <b>config.yaml</b>
    <code>$CONFIG_DIR/config.yaml</code>
    <a href="$(page_url yaml)">Открыть YAML</a>
  </div>
</section>
EOF
  section_start "С чего начать" "Три шага от пустого контейнера до работающей маршрутизации."
  echo '<ol class="steps">'
  if [ "$source_count" -gt 0 ]; then
    step 1 "Прокси добавлены" "Источников: $source_count. Ссылки, подписки, SOCKS, DPI-обходы и смонтированные конфиги." "$(page_url providers)" "Открыть"
  else
    step 0 "Добавьте прокси" "Пока контейнеру некуда отправлять трафик. Вставьте ссылку vless:// или адрес подписки." "$(page_url providers)" "Добавить"
  fi
  if [ "$route_count" -gt 0 ]; then
    step 1 "Маршрутизация настроена" "Правил и списков сайтов: $route_count. Остальной трафик идёт через группу GLOBAL." "$(page_url rules)" "Правила"
  else
    step 0 "Решите, что пускать через прокси" "Сейчас весь трафик идёт через GLOBAL. Чтобы через прокси шли только нужные сайты, добавьте их ниже или на странице групп." "$(page_url groups)" "Группы"
  fi
  cat <<'EOF'
<li class="step" data-pending-step>
  <span class="step-mark">○</span>
  <div><b>Отправьте изменения на роутер</b><span data-pending-text>Черновик пуст — на роутере то же, что в панели.</span></div>
  <button class="step-action primary" type="button" onclick="generateCommands()" data-pending-button hidden>Команды MikroTik</button>
</li>
</ol>
EOF
  section_end

  known_providers_seed
  section_start "Добавить сайт" "Вставьте адрес и выберите, через что его пускать: панель сама решит, в какую переменную это записать. Подробнее и имена на роутере — на странице «Правила и сайты»."
  rules_env_snapshot
  quick_site_card nohead
  section_end

  cat <<EOF
<section class="stats">
  <a href="$(page_url providers)"><b>$link_count</b><span>ссылок</span></a>
  <a href="$(page_url providers)"><b>$sub_count</b><span>подписок</span></a>
  <a href="$(page_url dpi)"><b>$dpi_count</b><span>DPI-обходов</span></a>
  <a href="$(page_url groups)"><b>$group_count</b><span>своих групп</span></a>
  <a href="$(page_url rules)"><b>$route_count</b><span>правил</span></a>
  <a href="$(page_url yaml)"><b>$yaml_count</b><span>YAML-файлов</span></a>
</section>
<details class="overview-map">
  <summary>Как переменные превращаются в конфиг</summary>
  <div class="map">
    <article><b>Ядро</b><span>LOG_LEVEL, UI_SECRET, KEEP_ALIVE_*, TPROXY, SNIFFER*, DNS_MODE, FAKE_IP_*</span></article>
    <article><b>Прокси-провайдеры</b><span>LINK*, SUB_LINK*, SOCKS*, mounted AWG и proxies_mount</span></article>
    <article><b>DPI</b><span>BYEDPI_CMD*, ZAPRET_CMD*, ZAPRET2_CMD*, packets и WireGuard dst</span></article>
    <article><b>Прокси-группы</b><span>GLOBAL_*, DNS_*, GROUP и переменные вида NAME_GEOSITE/USE/TYPE</span></article>
    <article><b>Правила</b><span>RULES*, RULE_SET*_BASE64 и файлы rule_set_list</span></article>
    <article><b>YAML</b><span>config.yaml плюс все file providers и payload-файлы в CONFIG_DIR</span></article>
  </div>
</details>
EOF
}

# Вкладка «Сниффер»: общий выключатель, override-destination и три списка
# исключений. Списки рисуются тем же редактором, что и DNS-серверы.
sniffer_tab() {
  section_start_tab sniffer "Сниффер" "Определение домена по рукопожатию и исключения из него."
  echo '<div class="grid">'
  toggle_field SNIFFER "Sniffer" "Включает <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/sniff/\" target=\"_blank\" rel=\"noopener\">sniffer</a>: ядро достаёт домен из TLS/QUIC/HTTP-рукопожатия, чтобы правила по доменам работали даже для клиентов, которые резолвят мимо контейнера." true
  toggle_field SNIFFER_OVERRIDE_DESTINATION "override-destination" "Подменять адрес назначения найденным доменом и переподключаться уже по нему. Нужно, когда клиент пришёл с чужим IP, но ломает случаи, где SNI не совпадает с реальным получателем — такие адреса вынесите в списки ниже." true
  echo '</div>'
  cat <<'EOF'
<details class="notice notice-fold">
  <summary><b>Что можно писать в списках</b></summary>
  <span>Значения через запятую. Адресные списки принимают CIDR (<code>192.168.88.0/24</code>), <code>geoip:private</code> и <code>rule-set:ИМЯ</code> — набор должен быть с behavior <code>ipcidr</code>. Список доменов принимает шаблоны (<code>+.example.com</code>, <code>*.example.com</code>), <code>geosite:ИМЯ</code> и <code>rule-set:ИМЯ</code> с behavior <code>domain</code> или <code>classical</code>. Имя набора берётся из <code>rule-providers</code> готового конфига — его видно на странице YAML; с несуществующим именем ядро не стартует, а <code>geoip:</code> и <code>geosite:</code> заставят контейнер скачать geo-базы.</span>
  <a class="doc-link" href="https://wiki.metacubex.one/ru/config/sniff/" target="_blank" rel="noopener">Документация sniffer</a>
</details>
EOF
  echo '<div class="dns-list-grid">'
  dns_list_editor SNIFFER_SKIP_SRC_ADDRESS "skip-src-address" "skip-src-address" "192.168.88.10/32" \
    "Клиенты, трафик которых не сниффится: для них адрес назначения остаётся тем, что они запросили."
  dns_list_editor SNIFFER_SKIP_DST_ADDRESS "skip-dst-address" "skip-dst-address" "203.0.113.0/24" \
    "Адреса назначения, которые не сниффятся. Сюда попадают сервисы, где SNI не совпадает с реальным получателем."
  dns_list_editor SNIFFER_SKIP_DOMAIN "skip-domain" "skip-domain" "*.apple.com" \
    "Домены, найденные в рукопожатии, которые нужно игнорировать: соединение уйдёт по исходному адресу."
  echo '</div>'
  section_end
}

core_page() {
  page_tabs_nav \
    core    "Ядро" \
    sniffer "Сниффер" \
    dns     "DNS"
  section_start_tab core "Ядро mihomo" "Как контейнер перехватывает трафик, панель mihomo и логи."
  cat <<'EOF'
  <section class="group-sec">
    <div class="group-sec-head"><b>Перехват трафика</b></div>
    <p class="group-sec-note">Как трафик локальной сети попадает в mihomo. Менять стоит, только если роутер не поддерживает режим по умолчанию.</p>
    <div class="grid">
EOF
  toggle_field TPROXY "TPROXY" "Включено — TProxy для TCP и UDP (RouterOS 7.21+ на arm64/amd64, через NFTables). Выключено — redirect для TCP и TUN для UDP: для более старых RouterOS и armv7." true
  cat <<'EOF'
    </div>
  </section>
  <section class="group-sec">
    <div class="group-sec-head"><b>Панель mihomo</b></div>
    <p class="group-sec-note">Веб-панель самого ядра на порту 9090: в ней видно соединения и переключаются группы. Открывается кнопкой «Панель Mihomo» вверху.</p>
    <div class="grid">
EOF
  external_ui_preset_field
  field EXTERNAL_UI_URL "External UI" "Zip-архив панели для <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/general/#external-ui-url\" target=\"_blank\" rel=\"noopener\">external-ui-url</a>." "https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip" text "https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip"
  field UI_SECRET "UI secret" "Пароль <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/general/#secret\" target=\"_blank\" rel=\"noopener\">secret</a> к панели и API на порту 9090. Оставьте пустым только в закрытой сети." "" password ""
  cat <<'EOF'
    </div>
  </section>
  <section class="group-sec">
    <div class="group-sec-head"><b>Логи</b></div>
    <div class="grid">
EOF
  select_field LOG_LEVEL "Уровень логов" "Уровень <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/general/#log-level\" target=\"_blank\" rel=\"noopener\">log-level</a> mihomo. <code>debug</code> пишет много — включайте только на время разбора проблемы." error "silent error warning info debug"
  cat <<'EOF'
    </div>
  </section>
  <section class="group-sec">
    <div class="group-sec-head"><b>TCP keep-alive</b></div>
    <div class="grid">
EOF
  field KEEP_ALIVE_IDLE "Keep-alive idle" "Секунды простоя до первой пробы, <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/general/\" target=\"_blank\" rel=\"noopener\">keep-alive-idle</a>. Пусто — 15 с по умолчанию mihomo; у Xray по умолчанию 45." "15" number ""
  field KEEP_ALIVE_INTERVAL "Keep-alive interval" "Секунды между пробами, <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/general/\" target=\"_blank\" rel=\"noopener\">keep-alive-interval</a>. После 9 проб без ответа соединение закрывается. Пусто — 15 с; у Xray 45." "15" number ""
  cat <<'EOF'
    </div>
  </section>
EOF
  section_end

  sniffer_tab

  section_start_tab dns "DNS и fake-ip" "Параметры, которые попадают в блок dns и fake-ip-filter."
  echo '<div class="grid">'
  select_field DNS_MODE "DNS mode" "mihomo <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/dns/#enhanced-mode\" target=\"_blank\" rel=\"noopener\">enhanced-mode</a>: fake-ip, redir-host или normal." fake-ip "fake-ip redir-host normal"
  field FAKE_IP_RANGE "Fake-IP range" "Диапазон <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/dns/#fake-ip-range\" target=\"_blank\" rel=\"noopener\">fake-ip-range</a>." "198.18.0.0/15" text "198.18.0.0/15"
  field FAKE_IP_TTL "Fake-IP TTL" "TTL записей <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/dns/#fake-ip-ttl\" target=\"_blank\" rel=\"noopener\">fake-ip</a>." "1" number "1"
  dns_policy_editor
  cat <<'EOF'
</div>
<div class="subhead"><b>FAKE_IP_FILTER*</b><button type="button" onclick="addFakeIpFilterRow()">Добавить</button></div>
<div id="fakeFilters" class="rows">
EOF
  for name in $(env_names '^FAKE_IP_FILTER[0-9]+='); do
    val="$(env_attr "$name" "")"
    idx="$(printf '%s' "$name" | sed 's/FAKE_IP_FILTER//')"
    cat <<EOF
<div class="env-row env-row-stack fake-filter-row" data-index="$idx">
  <label class="env-index"><span>#</span><input type="number" min="1" step="1" value="$idx" aria-label="FAKE_IP_FILTER number"></label>
  <label><span>$name</span><input name="$name" value="$val" placeholder="DOMAIN,www.youtube.com,real-ip или SRC-IP-CIDR,192.168.88.10/32,real-ip"></label>
  <button type="button" onclick="removeEnvRow(this)">Удалить</button>
</div>
EOF
  done
  cat <<'EOF'
</div>
<details class="notice notice-fold">
  <summary><b>fake-ip-filter-mode: rule</b></summary>
  <span>В контейнере этот режим сейчас задан хардкодом, а последним правилом entrypoint всегда добавляет <code>MATCH,fake-ip</code>. Строки выше идут по номеру env: <code>FAKE_IP_FILTER1</code>, <code>FAKE_IP_FILTER2</code> и так далее.</span>
  <a class="doc-link" href="https://wiki.metacubex.one/ru/config/dns/#fake-ip-filter-mode" target="_blank" rel="noopener">Документация fake-ip-filter-mode</a>
  <a class="doc-link" href="https://wiki.metacubex.one/ru/config/rules/" target="_blank" rel="noopener">Документация rules</a>
</details>
<details class="notice notice-fold">
  <summary><b>Настоящие IP отдельным клиентам</b></summary>
  <span>Правило <code>SRC-IP-CIDR,192.168.88.10/32,real-ip</code> отдаёт указанному клиенту локальной сети обычные адреса вместо fake-ip: ему достаточно прописать DNS контейнера, отдельный чистый DNS не нужен. Это возможность нашей сборки ядра — апстрим её не принял, — поэтому на официальном mihomo такой конфиг не запустится. Правило действует только на запросы, пришедшие в DNS контейнера извне; внутренние (перехват TUN, резолв самих прокси) идут как раньше.</span>
</details>
<details class="notice notice-fold">
  <summary><b>DNS-серверы</b></summary>
  <span>Три списка ниже задаются переменными через запятую. Значения по умолчанию совпадают с тем, что контейнер писал в конфиг раньше, а пустой список возвращает их же: без <code>default-nameserver</code> и <code>nameserver</code> mihomo не стартует.</span>
</details>
EOF
  echo '<div class="dns-list-grid">'
  dns_list_editor DNS_DEFAULT_NAMESERVER "default-nameserver" "default-nameserver" "8.8.8.8" \
    "Обычные DNS без шифрования: ими резолвятся адреса самих DoH/DoT-серверов и прокси. Только IP, без доменов и без схемы." \
    "8.8.8.8,9.9.9.9,1.1.1.1"
  dns_list_editor DNS_NAMESERVER "nameserver" "nameserver" "https://1.1.1.1/dns-query#disable-ipv6=true" \
    "Основные серверы для всех запросов, которые не попали в nameserver-policy." \
    "https://8.8.8.8/dns-query#disable-qtype-65=true&disable-ipv6=true,https://9.9.9.9/dns-query#disable-qtype-65=true&disable-ipv6=true,https://1.1.1.1/dns-query#disable-qtype-65=true&disable-ipv6=true"
  dns_list_editor DNS_PROXY_SERVER_NAMESERVER "proxy-server-nameserver" "proxy-server-nameserver" "https://1.1.1.1/dns-query#disable-ipv6=true" \
    "Серверы для резолва доменов самих прокси-серверов." \
    "https://8.8.8.8/dns-query#disable-qtype-65=true&disable-ipv6=true,https://9.9.9.9/dns-query#disable-qtype-65=true&disable-ipv6=true,https://1.1.1.1/dns-query#disable-qtype-65=true&disable-ipv6=true,https://common.dot.dns.yandex.net/dns-query#disable-qtype-65=true&disable-ipv6=true"
  echo '</div>'
  section_end
}

# --- Строки провайдеров ---
# Содержимое строки без обёртки <div class="env-row">: сервер оборачивает её
# сам, а JS кладёт то же самое в innerHTML новой строки. Одна разметка на оба
# пути — как у панелей прокси-групп.
#
# На виду остаётся только ссылка: у подписки было 13 полей в строке, хотя
# почти всем нужен один URL. Остальное уезжает под «Настроить подписку», и
# заголовок показывает, сколько переменных там реально задано.

link_row_inner() {
  _n="$1"; _d="${2:-$1}"
  if env_masked "$_n"; then _lp="$(secret_attrs "$_n")"; else _lp=' placeholder="vless:// vmess:// ss:// trojan:// socks5:// vpn://"'; fi
  cat <<EOF
  <div class="row-main">
    <label class="row-url"><span>$_d</span><input name="$_n" value="$(env_attr_masked "$_n" "")"$_lp data-link-url>$(secret_btn "$_n" "inline")</label>
    <button type="button" class="row-remove" onclick="removeEnvRow(this)">Удалить</button>
  </div>
  <details class="row-extras"$(group_sec_open "${_n}_DIALER_PROXY" "${_n}_AMNEZIA_COUNTRY")>
    <summary>Дополнительно$(group_sec_count "${_n}_DIALER_PROXY" "${_n}_AMNEZIA_COUNTRY")</summary>
    <div class="row-extras-grid">
      <label class="field-validated" data-validate="proxy_name"><span>${_d}_DIALER_PROXY</span><input name="${_n}_DIALER_PROXY" value="$(env_attr "${_n}_DIALER_PROXY" "")" placeholder="GLOBAL"><small>Через какой прокси выходит этот узел.</small></label>
      <label data-when-link="vpn"><span>${_d}_AMNEZIA_COUNTRY</span><input name="${_n}_AMNEZIA_COUNTRY" value="$(env_attr "${_n}_AMNEZIA_COUNTRY" "")" placeholder="nl"><small>Только для ссылок <code>vpn://</code> Amnezia Premium.</small></label>
    </div>
  </details>
EOF
}

sub_link_row_inner() {
  _n="$1"; _d="${2:-$1}"
  if env_masked "$_n"; then _sp="$(secret_attrs "$_n")"; else _sp=' placeholder="https://subscription, happ://crypt5/... или ssconf://..."'; fi
  _extras="${_n}_INTERVAL ${_n}_PROXY ${_n}_DIALER_PROXY ${_n}_FILTER ${_n}_EXCLUDE_FILTER ${_n}_EXCLUDE_TYPE ${_n}_ADDITIONAL_PREFIX ${_n}_ADDITIONAL_SUFFIX ${_n}_CONVERT ${_n}_MLKEM ${_n}_OVERRIDE_EXPR ${_n}_HEADERS"
  cat <<EOF
  <div class="row-main">
    <label class="row-url"><span>$_d</span><input name="$_n" value="$(env_attr_masked "$_n" "")"$_sp>$(secret_btn "$_n" "inline")</label>
    <button type="button" class="row-remove" onclick="removeEnvRow(this)">Удалить</button>
  </div>
  <details class="row-extras"$(group_sec_open $_extras)>
    <summary>Настроить подписку$(group_sec_count $_extras)</summary>
    <div class="row-extras-grid">
      <label><span>${_d}_INTERVAL</span><input type="number" name="${_n}_INTERVAL" value="$(env_attr "${_n}_INTERVAL" "")" placeholder="3600"><small>Как часто обновлять. Пусто → общий <code>SUB_LINK_INTERVAL</code>.</small></label>
      <label><span>${_d}_PROXY</span><input name="${_n}_PROXY" value="$(env_attr "${_n}_PROXY" "")" placeholder="DIRECT"><small>Через что скачивать саму подписку.</small></label>
      <label class="field-validated" data-validate="proxy_name"><span>${_d}_DIALER_PROXY</span><input name="${_n}_DIALER_PROXY" value="$(env_attr "${_n}_DIALER_PROXY" "")" placeholder="GLOBAL"><small>Через что ходят узлы из этой подписки.</small></label>
      <label><span>${_d}_FILTER</span><input name="${_n}_FILTER" value="$(env_attr "${_n}_FILTER" "")" placeholder="(?i)hk|hongkong"><small>Оставить только узлы, чьи имена подходят.</small></label>
      <label><span>${_d}_EXCLUDE_FILTER</span><input name="${_n}_EXCLUDE_FILTER" value="$(env_attr "${_n}_EXCLUDE_FILTER" "")" placeholder="(?i)test"><small>Выкинуть узлы по имени.</small></label>
      <label class="field-validated" data-validate="exclude_type"><span>${_d}_EXCLUDE_TYPE</span><input name="${_n}_EXCLUDE_TYPE" value="$(env_attr "${_n}_EXCLUDE_TYPE" "")" placeholder="vmess|direct"><small>Выкинуть узлы по протоколу, разделитель <code>|</code>.</small></label>
      <label><span>${_d}_ADDITIONAL_PREFIX</span><input name="${_n}_ADDITIONAL_PREFIX" value="$(env_attr "${_n}_ADDITIONAL_PREFIX" "")" placeholder="${_d} | "><small>Приписка перед именем каждого узла.</small></label>
      <label><span>${_d}_ADDITIONAL_SUFFIX</span><input name="${_n}_ADDITIONAL_SUFFIX" value="$(env_attr "${_n}_ADDITIONAL_SUFFIX" "")" placeholder=" | ${_d}"><small>Приписка после имени каждого узла.</small></label>
      <label><span>${_d}_CONVERT</span><select name="${_n}_CONVERT"><option value=""$(selected "${_n}_CONVERT" "" "")>auto</option><option value="xray2mihomo"$(selected "${_n}_CONVERT" "xray2mihomo" "")>xray2mihomo</option><option value="none"$(selected "${_n}_CONVERT" "none" "")>none</option></select><small><code>auto</code>: happ-ссылки идут через конвертер, обычные напрямую.</small></label>
      <label><span>${_d}_MLKEM</span><select name="${_n}_MLKEM"><option value=""$(selected "${_n}_MLKEM" "" "")>как REALITY_MLKEM</option><option value="auto"$(selected "${_n}_MLKEM" "auto" "")>auto</option><option value="true"$(selected "${_n}_MLKEM" "true" "")>true</option><option value="false"$(selected "${_n}_MLKEM" "false" "")>false</option><option value="off"$(selected "${_n}_MLKEM" "off" "")>off</option></select><small>Post-quantum REALITY для узлов этой подписки.</small></label>
      <label class="row-extras-wide"><span>${_d}_OVERRIDE_EXPR</span><input name="${_n}_OVERRIDE_EXPR" value="$(env_attr "${_n}_OVERRIDE_EXPR" "")" placeholder=".udp = true # .name |= upcase"><small>Выражения override для каждого узла, несколько через <code>#</code>.</small></label>
    </div>
    <div class="headers-editor">
      <span>${_d}_HEADERS $(secret_btn "${_n}_HEADERS" "inline")</span>
      <input type="hidden" class="sub-link-headers-value" name="${_n}_HEADERS" value="$(env_attr_masked "${_n}_HEADERS" "")"$(secret_attrs "${_n}_HEADERS")>
      <div class="headers-rows"></div>
      <button type="button" class="headers-add">Добавить header</button>
    </div>
  </details>
EOF
}

# Шаблоны для строк, которые создаёт JS: та же разметка, что у серверных.
provider_row_templates() {
  printf '<template id="linkRowTemplate">'
  link_row_inner "__NAME__" "__DISPLAY__"
  printf '</template>'
  printf '<template id="subLinkRowTemplate">'
  sub_link_row_inner "__NAME__" "__DISPLAY__"
  printf '</template>\n'
}

providers_page() {
  # Вкладка SOCKS* — наследие: те же прокси задаются ссылкой socks5:// в LINK*.
  # Пока ни одной такой env нет, она только занимает место в навигации.
  socks_tab_count="$(count_env '^SOCKS[0-9]+=')"
  # Первой — вкладка, ради которой сюда приходят: ссылки. Health-check трогают
  # редко, ему место в конце.
  if [ "$socks_tab_count" -gt 0 ]; then
    page_tabs_nav \
      link      "LINK*" \
      sub-link  "SUB_LINK*" \
      mounted   "Mounted" \
      veth      "Интерфейсы" \
      socks     "SOCKS* (устар.)" \
      health    "Общие"
  else
    page_tabs_nav \
      link      "LINK*" \
      sub-link  "SUB_LINK*" \
      mounted   "Mounted" \
      veth      "Интерфейсы" \
      health    "Общие"
  fi
  provider_row_templates
  section_start_tab health "Общие настройки провайдеров" "Проверка доступности узлов и REALITY-параметры, общие для всех провайдеров."
  # Раньше здесь шли две сетки подряд без отступа, и карточка REALITY
  # «прилипала» к переключателю health-check, оставляя пустую колонку.
  # Это два разных вопроса — у каждого свой раздел.
  cat <<'EOF'
<section class="group-sec">
  <div class="group-sec-head"><b>Проверка доступности</b></div>
  <p class="group-sec-note">Как часто и по какому адресу проверять, что узел живой. Для DPI-обходов адрес свой: через byedpi и zapret проверка идёт на сайт, который без обхода не открывается.</p>
EOF
  echo '<div class="grid">'
  toggle_field HEALTHCHECK_PROVIDER "Проверка в провайдерах" "Включено — узлы проверяет каждый провайдер по настройкам ниже. Выключено — проверку ведут прокси-группы, и адрес с интервалом задаются у групп." true
  field HEALTHCHECK_INTERVAL "Интервал" "Секунды между проверками, параметр <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-providers/#interval\" target=\"_blank\" rel=\"noopener\">interval</a>." "120" number "120"
  field HEALTHCHECK_URL "URL" "URL проверки, параметр <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-providers/#health-checkurl\" target=\"_blank\" rel=\"noopener\">url</a>." "https://www.gstatic.com/generate_204" text "https://www.gstatic.com/generate_204"
  field HEALTHCHECK_URL_STATUS "Status" "Ожидаемый HTTP-код ответа, параметр <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-providers/#health-checkexpected-status\" target=\"_blank\" rel=\"noopener\">expected-status</a>." "204" number "204"
  field HEALTHCHECK_URL_BYEDPI "BYEDPI URL" "URL проверки через BYEDPI, параметр <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-providers/#health-checkurl\" target=\"_blank\" rel=\"noopener\">url</a>." "https://www.facebook.com" text "https://www.facebook.com"
  field HEALTHCHECK_URL_STATUS_BYEDPI "BYEDPI status" "Ожидаемый HTTP-код ответа health-check через BYEDPI, параметр <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-providers/#health-checkexpected-status\" target=\"_blank\" rel=\"noopener\">expected-status</a>." "200" number "200"
  field HEALTHCHECK_URL_ZAPRET "ZAPRET URL" "URL проверки через ZAPRET, параметр <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-providers/#health-checkurl\" target=\"_blank\" rel=\"noopener\">url</a>." "https://www.facebook.com" text "https://www.facebook.com"
  field HEALTHCHECK_URL_STATUS_ZAPRET "ZAPRET status" "Ожидаемый HTTP-код ответа health-check через ZAPRET, параметр <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-providers/#health-checkexpected-status\" target=\"_blank\" rel=\"noopener\">expected-status</a>." "200" number "200"
  echo '</div>'
  cat <<'EOF'
</section>
<section class="group-sec">
  <div class="group-sec-head"><b>REALITY и X25519MLKEM768</b></div>
EOF
  cat <<'EOF'
<details class="notice notice-fold">
  <summary><b>Почему контейнер дописывает этот флаг</b></summary>
  <span>Подписки почти никогда не присылают <code>support-x25519mlkem768</code>, а серверам он бывает нужен. Контейнер дописывает флаг через <code>override-expr</code> провайдера, и правило смотрит на наличие <code>reality-opts</code> — обычные VLESS без REALITY, VMess, SS, Hysteria и прочие не задеваются. Действует на <code>LINK*</code>, <code>SUB_LINK*</code> и смонтированные YAML; у каждой подписки значение можно переопределить своим полем.</span>
  <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-providers/#override" target="_blank" rel="noopener">Документация override</a>
</details>
EOF
  echo '<div class="grid">'
  select_field REALITY_MLKEM "REALITY MLKEM" "<code>auto</code> — проставить <code>true</code> только там, где подписка поле не прислала. <code>true</code> — навязать даже поверх присланного <code>false</code>. <code>false</code> — навязать выключение. <code>off</code> — не трогать." auto "auto true false off"
  echo '</div>'
  echo '</section>'
  section_end

  section_start_tab link "LINK*" "Одиночные ссылки: vless, vmess, ss, trojan, socks5, base64 и vpn:// Amnezia Premium."
  echo '<div class="subhead"><b>LINK</b><button type="button" onclick="addRow('\''links'\'', '\''LINK'\'', false)">Добавить LINK</button></div><div id="links" class="rows">'
  for name in $(env_names '^LINK[0-9]*='); do
    idx="$(printf '%s' "$name" | sed 's/LINK//')"; [ -z "$idx" ] && idx=0
    printf '<div class="env-row env-row-stack link-row" data-index="%s">\n' "$idx"
    link_row_inner "$name" "LINK$idx"
    printf '</div>\n'
  done
  cat <<'EOF'
</div>
<div class="note-list">
  <div><b>SOCKS-прокси</b><span>Задаются ссылкой вида <code>socks5://user:pass@host:port</code> прямо в <code>LINKxx</code> — формат универсальнее. Отдельные <code>SOCKSxx</code> оставлены для совместимости: вкладка с ними появляется сама, если хотя бы одна такая переменная задана. <button type="button" class="link-button" onclick="revealSocksTab()">Показать вкладку SOCKS*</button></span></div>
  <div><b>LINKxx_DIALER_PROXY</b><span>Задает <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxies/#dialer-proxy" target="_blank" rel="noopener">dialer-proxy</a> для конкретного proxy.</span></div>
  <div><b>LINKxx_AMNEZIA_COUNTRY</b><span>Используется для ссылок <code>vpn://</code> Amnezia Premium: укажите страну, например <code>nl</code>.</span></div>
</div>
EOF
  # Общий для всех vpn://-ссылок параметр: раньше жил на странице ядра, хотя
  # к ядру отношения не имеет.
  cat <<'EOF'
<details class="row-extras">
  <summary>Amnezia Premium: ключ gateway</summary>
  <div class="grid">
EOF
  field AMNEZIA_PREMIUM_PUBLIC_KEY_FILE "Amnezia public key file" "Файл публичного ключа gateway, общий для всех ссылок <code>vpn://</code>. Менять нужно, только если ключ смонтирован в другое место." "/awg" text "/awg"
  echo '  </div>'
  echo '</details>'

  section_end

  section_start_tab sub-link "SUB_LINK*" "HTTP subscriptions: URL, interval, proxy, headers и dialer-proxy."
  field SUB_LINK_INTERVAL "Default interval" "Дефолт для SUB_LINK*_INTERVAL." "3600" number "3600"
  echo '<div class="subhead"><b>SUB_LINK</b><button type="button" onclick="addRow('\''subs'\'', '\''SUB_LINK'\'', false)">Добавить SUB_LINK</button></div><div id="subs" class="rows">'
  for name in $(env_names '^SUB_LINK[0-9]+='); do
    idx="$(printf '%s' "$name" | sed 's/SUB_LINK//')"
    printf '<div class="env-row env-row-stack sub-link-row" data-index="%s">\n' "$idx"
    sub_link_row_inner "$name" "$name"
    printf '</div>\n'
  done
  cat <<'EOF'
</div>
<div class="note-list">
  <div><b>SUB_LINKxx_PROXY</b><span>Используется как <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-providers/#proxy" target="_blank" rel="noopener">proxy</a> для загрузки подписки.</span></div>
  <div><b>SUB_LINKxx_DIALER_PROXY</b><span>Прокидывается в <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxies/#dialer-proxy" target="_blank" rel="noopener">dialer-proxy</a> созданных proxy.</span></div>
  <div><b>SUB_LINKxx_INTERVAL</b><span>Интервал обновления подписки, соответствует provider <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-providers/#interval" target="_blank" rel="noopener">interval</a>.</span></div>
  <div><b>SUB_LINKxx_HEADERS</b><span>HTTP <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-providers/#header" target="_blank" rel="noopener">headers</a>. Редактор собирает env в формат <code>key=value#key2=value2</code>. Для happ-ссылок и режима <code>xray2mihomo</code> заголовки уезжают апстриму через конвертер, а не напрямую из mihomo. Подписка открывается «только в Happ или INCY», а mihomo пишет <code>pull error: 422</code>? Нужны все заголовки телефона 1 в 1, включая <code>x-hwid</code> — как их подсмотреть, написано в «Инструменты → xray2mihomo».</span></div>
  <div><b>happ://crypt*</b><span>В <code>SUB_LINKxx</code> можно положить зашифрованную ссылку Happ (<code>crypt</code>…<code>crypt5</code>, обе раскладки). Контейнер расшифрует её при старте и подставит настоящий адрес подписки. Ключи берутся из <code>assets/happ.js</code>; если появился новый — панель напишет «неизвестный маркер», и надо обновить секреты <code>HAPP1..HAPP4</code>.</span></div>
  <div><b>ssconf://</b><span>Динамический ключ Outline («Дядя Ваня» и похожие сервисы) тоже кладётся в <code>SUB_LINKxx</code>. Это не узел, а адрес, по которому приложение каждый раз заново получает конфиг: сервис меняет в нём сервер и ключи. Контейнер отдаёт ключ локальному конвертеру <code>vanya-sub</code> на <code>WEB_API_PORT</code>, тот скачивает конфиг и превращает узлы в ссылки (основной первым), а mihomo обновляет их по интервалу, как подписку. <code>SUB_LINKxx_PROXY</code> и заголовки к таким ключам не применяются. Посмотреть, что внутри ключа, можно в «Инструменты → Дядя Ваня ВПН».</span></div>
  <div><b>SUB_LINKxx_CONVERT</b><span><code>auto</code> (по умолчанию): happ-ссылки идут через локальный конвертер <code>xray2mihomo</code>, обычные — напрямую. <code>xray2mihomo</code> — принудительно, если обычная подписка тоже отдаёт Xray JSON. <code>none</code> — отдать mihomo как есть. Конвертер живёт на loopback-порту <code>WEB_API_PORT</code>; при <code>WEB_API_PORT=0</code> конвертация недоступна.</span></div>
  <div><b>SUB_LINKxx_PROXY и конвертер</b><span>Не совмещаются: <code>proxy</code> управляет тем, как mihomo тянет сам провайдер, а после конвертации это localhost. Подписку с апстрима качает уже конвертер, и о прокси mihomo он не знает — для таких строк принудительно ставится <code>DIRECT</code>.</span></div>
  <div><b>SUB_LINKxx_FILTER</b><span>Provider-level <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-providers/#filter" target="_blank" rel="noopener">filter</a> — regex по именам узлов внутри подписки, несколько через <code>|</code>.</span></div>
  <div><b>SUB_LINKxx_EXCLUDE_FILTER</b><span>Provider-level <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-providers/#exclude-filter" target="_blank" rel="noopener">exclude-filter</a> — regex исключения.</span></div>
  <div><b>SUB_LINKxx_EXCLUDE_TYPE</b><span>Provider-level <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-providers/#exclude-type" target="_blank" rel="noopener">exclude-type</a> — значения <code>type</code> узлов, как в YAML (<code>ss</code>, <code>vless</code>, <code>naive</code>…), через <code>|</code>, регистр не важен.</span></div>
  <div><b>SUB_LINKxx_ADDITIONAL_PREFIX</b><span>Идёт в <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-providers/#overrideadditional-prefix" target="_blank" rel="noopener">override.additional-prefix</a> — фиксированный префикс к имени каждого узла.</span></div>
  <div><b>SUB_LINKxx_ADDITIONAL_SUFFIX</b><span>Идёт в <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-providers/#overrideadditional-suffix" target="_blank" rel="noopener">override.additional-suffix</a> — фиксированный суффикс к имени каждого узла.</span></div>
</div>
EOF
  section_end

  section_start_tab socks "SOCKS*" "SOCKS5-провайдеры. Для каждого SOCKS&lt;N&gt; собирается отдельный proxy-provider. Удобнее использовать <code>LINK*</code> с URL вида <code>socks5://user:pass@host:port</code> — формат универсальнее. Этот блок оставлен для совместимости и тонкой настройки полей."
  echo '<div class="subhead"><b>SOCKS*</b><button type="button" onclick="addSocksRow()">Добавить SOCKS</button></div>'
  echo '<div id="socksRows" class="rows">'
  env | grep -E '^SOCKS[0-9]+=' | sort -V | while IFS='=' read -r sname svalue; do
    [ -z "$sname" ] && continue
    idx=$(printf '%s' "$sname" | sed 's/^SOCKS//')
    s_server=""; s_port=""; s_user=""; s_pass=""; s_tls=""; s_fp=""; s_skip=""; s_udp=""; s_ipv=""
    OLDIFS=$IFS
    IFS='#'
    for pair in $svalue; do
      [ -z "$pair" ] && continue
      key="${pair%%=*}"
      val="${pair#*=}"
      case "$key" in
        server)           s_server="$val" ;;
        port)             s_port="$val" ;;
        username)         s_user="$val" ;;
        password)         s_pass="$val" ;;
        tls)              s_tls="$val" ;;
        fingerprint)      s_fp="$val" ;;
        skip-cert-verify) s_skip="$val" ;;
        udp)              s_udp="$val" ;;
        ip-version)       s_ipv="$val" ;;
      esac
    done
    IFS=$OLDIFS
    cat <<EOF
<div class="env-row socks-row" data-index="$idx" data-max-index="99">
  <input type="hidden" name="$sname" value="$(env_attr_masked "$sname" "")" data-default="" data-base="SOCKS"$(secret_attrs "$sname")>
  <div class="socks-content">
    <b class="socks-title">$sname $(secret_btn "$sname" "inline")</b>
    <div class="socks-grid">
      <label><span>server *</span><input class="socks-server" value="$(env_masked "$sname" || printf '%s' "$s_server" | h)" placeholder="1.2.3.4 / host"></label>
      <label><span>port *</span><input class="socks-port" type="number" value="$(env_masked "$sname" || printf '%s' "$s_port" | h)" placeholder="1080"></label>
      <label><span>username</span><input class="socks-username" value="$(env_masked "$sname" || printf '%s' "$s_user" | h)"></label>
      <label><span>password</span><input class="socks-password" type="password" value="$(env_masked "$sname" || printf '%s' "$s_pass" | h)"></label>
      <label><span>fingerprint</span><input class="socks-fingerprint" value="$(printf '%s' "$s_fp" | h)" placeholder="chrome / firefox / …"></label>
      <label><span>ip-version</span>
        <select class="socks-ip-version">
          <option value="" $([ -z "$s_ipv" ] && echo selected)>— (default ipv4) —</option>
          <option value="ipv4" $([ "$s_ipv" = "ipv4" ] && echo selected)>ipv4</option>
          <option value="ipv6" $([ "$s_ipv" = "ipv6" ] && echo selected)>ipv6</option>
          <option value="dual" $([ "$s_ipv" = "dual" ] && echo selected)>dual</option>
          <option value="ipv4-prefer" $([ "$s_ipv" = "ipv4-prefer" ] && echo selected)>ipv4-prefer</option>
          <option value="ipv6-prefer" $([ "$s_ipv" = "ipv6-prefer" ] && echo selected)>ipv6-prefer</option>
        </select>
      </label>
    </div>
    <div class="socks-toggles">
      <label class="socks-toggle"><input type="checkbox" class="socks-tls" $([ "$s_tls" = "true" ] && echo checked)><span>tls</span></label>
      <label class="socks-toggle"><input type="checkbox" class="socks-skip-cert-verify" $([ "$s_skip" = "true" ] && echo checked)><span>skip-cert-verify</span></label>
      <label class="socks-toggle"><input type="checkbox" class="socks-udp" $([ "$s_udp" != "false" ] && echo checked)><span>udp</span></label>
    </div>
  </div>
  <button type="button" onclick="removeSocksRow(this)">Удалить</button>
</div>
EOF
  done
  echo '</div>'
  section_end

  section_start_tab veth "Интерфейсы" "VETH-интерфейсы контейнера. Первый — маршрут по умолчанию, остальные становятся прокси-выходами. Имя env совпадает с именем интерфейса."
  cat <<'EOF'
<div class="note-list">
  <div><b>&lt;iface&gt;_GATEWAY</b><span>Подменяет шлюз интерфейса. По умолчанию он вычисляется как «адрес сети + 1» (для <code>192.168.5.0/24</code> это <code>192.168.5.1</code>); если реальный шлюз другой, выход через интерфейс не заработает. Адрес обязан лежать в подсети интерфейса: иначе он игнорируется, и берётся вычисленный — связность контейнера не теряется.</span></div>
  <div><b>&lt;iface&gt;_GATEWAY1, _GATEWAY2, …</b><span>Доп. выход через тот же интерфейс: своя метка, своя таблица маршрутизации (600+), трафик уходит через указанный шлюз — так соседний контейнер становится проксивыходом. В env пишется как <code>ip#имя</code>, ниже это два поля. Без имени выход назовётся <code>&lt;iface&gt;_GATEWAYn</code>. Адрес вне подсети интерфейса отбрасывается.</span></div>
  <div><b>Регистр имени</b><span>Ищется и точное имя интерфейса, и версия в верхнем регистре со заменой спецсимволов: для <code>eth1</code> подойдут <code>eth1_GATEWAY</code> и <code>ETH1_GATEWAY</code>, для <code>veth-lan</code> — <code>VETH_LAN_GATEWAY</code>.</span></div>
</div>
EOF
  veth_ip=$(ip_bin) || veth_ip=""
  veth_i=0
  for veth_if in $([ -n "$veth_ip" ] && "$veth_ip" -o link show up 2>/dev/null | awk -F': ' '/link\/ether/ {gsub(/@.*$/,"",$2); if($2!="lo" && $2!~/^hs5t/ && $2!="Meta") print $2}'); do
    veth_net="$("$veth_ip" route list dev "$veth_if" proto kernel scope link 2>/dev/null | awk '{print $1; exit}')"
    veth_auto=""
    if [ -n "$veth_net" ]; then
      veth_mask="${veth_net#*/}"
      veth_addr="${veth_net%%/*}"
      if [ "$veth_mask" = "31" ] || [ "$veth_mask" = "32" ]; then
        veth_auto="$veth_addr"
      else
        veth_auto="$(printf '%s' "$veth_addr" | awk -F. '{printf "%d.%d.%d.%d", $1, $2, $3, $4+1}')"
      fi
    fi
    veth_env="$(printf '%s' "$veth_if" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9_]/_/g')"
    if [ "$veth_i" -eq 0 ]; then
      veth_role="маршрут по умолчанию"
    else
      veth_role="прокси-выход"
    fi
    printf '<div class="gw-block"><div class="gw-head"><b>%s</b><span>%s, вычисленный шлюз <code>%s</code> · %s</span></div>'       "$(printf '%s' "$veth_if" | h)" "${veth_net:-сеть неизвестна}" "${veth_auto:-нет}" "$veth_role"
    echo '<div class="grid">'
    field "${veth_env}_GATEWAY" "Шлюз по умолчанию" "Подменяет вычисленный шлюз. Адрес обязан лежать в подсети интерфейса." "$veth_auto" text ""
    echo '</div>'
    printf '<div class="gw-rows" data-iface="%s" data-iface-env="%s" data-gw-placeholder="%s" data-max-index="99">' "$(printf '%s' "$veth_if" | h)" "$veth_env" "$(printf '%s' "${veth_auto:-10.0.0.5}" | h)"
    for veth_gw in $(printenv | cut -d= -f1 | grep -E "^${veth_env}_GATEWAY[0-9]+$" | sort -V); do
      veth_val="$(env_raw "$veth_gw")"
      veth_gw_ip="${veth_val%%#*}"
      veth_gw_nm=""
      case "$veth_val" in *#*) veth_gw_nm="${veth_val#*#}" ;; esac
      printf '<div class="env-row gw-row" data-index="%s"><input type="hidden" name="%s" value="%s" data-gw-value><div class="gw-fields"><label><span>IP шлюза</span><input class="gw-ip" value="%s" placeholder="%s"></label><label><span>Имя выхода в mihomo</span><input class="gw-name" value="%s" placeholder="сосед-vpn"></label></div><button type="button" onclick="removeGatewayRow(this)">Удалить</button></div>'         "$(printf '%s' "$veth_gw" | sed "s/^${veth_env}_GATEWAY//")"         "$veth_gw" "$(printf '%s' "$veth_val" | h)"         "$(printf '%s' "$veth_gw_ip" | h)" "${veth_auto:-10.0.0.5}"         "$(printf '%s' "$veth_gw_nm" | h)"
    done
    printf '</div><div class="gw-actions"><button type="button" onclick="addGatewayRow(this)">Добавить шлюз</button></div></div>'
    veth_i=$((veth_i + 1))
  done
  if [ "$veth_i" -eq 0 ]; then
    if [ -z "$veth_ip" ]; then
      echo '<div class="empty">Утилита <code>ip</code> недоступна из CGI — список интерфейсов не построить. Значения env ниже всё равно применяются.</div>'
    else
      echo '<div class="empty">Интерфейсы с MAC-адресом не найдены.</div>'
    fi
  fi
  section_end

  section_start_tab mounted "Mounted providers" "Файлы, которые entrypoint читает из каталогов: AWG configs, TrustTunnel configs, OpenVPN configs, proxies_mount."
  yaml_url="$(page_url yaml)"
  echo '<div class="mounts">'
  printf '<article><b>AWG configs</b><div class="mount-links" id="awg-mount-links">'
  if [ -d "$AWG_DIR" ]; then
    for f in "$AWG_DIR"/*; do
      [ -f "$f" ] || continue
      base="$(basename "$f")"
      size="$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
      display="${base%.conf}"
      anchor="$(yaml_link_name "$base")"
      printf '<div class="mount-link awg-file" data-file="%s" data-anchor="%s"><a class="mount-link-title" href="%s#%s"><span>%s</span><small>%s bytes</small></a><div class="file-actions"><button type="button" onclick="editAwgFile(this)" title="Редактировать">&#9998;</button><button type="button" onclick="deleteAwgFile(this)" title="Удалить">&#10005;</button></div></div>\n' "$(printf '%s' "$base" | h)" "$(printf '%s' "$anchor" | h)" "$yaml_url" "$(printf '%s' "$anchor" | h)" "$(printf '%s' "$display" | h)" "$size"
    done
  else
    echo '<div class="empty">Каталог AWG не смонтирован.</div>'
  fi
  printf '</div>'
  if [ -d "$AWG_DIR" ]; then
    cat <<'EOF'
<div class="mount-actions">
  <button type="button" class="ghost" onclick="createAwgFile()">Новый файл</button>
  <label class="ghost upload-label" tabindex="0">
    <input type="file" id="awgUpload" accept=".conf" hidden onchange="uploadAwgConf()">
    <span>Загрузить .conf</span>
  </label>
</div>
EOF
  fi
  printf '</article><article><b>TrustTunnel configs</b><div class="mount-links" id="trusttunnel-mount-links">'
  if [ -d "$TRUSTTUNNEL_DIR" ]; then
    for f in "$TRUSTTUNNEL_DIR"/*; do
      [ -f "$f" ] || continue
      base="$(basename "$f")"
      size="$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
      display="${base%.toml}"
      anchor="$(yaml_link_name "$base")"
      printf '<div class="mount-link trusttunnel-file" data-file="%s" data-anchor="%s"><a class="mount-link-title" href="%s#%s"><span>%s</span><small>%s bytes</small></a><div class="file-actions"><button type="button" onclick="editTrustTunnelFile(this)" title="Редактировать">&#9998;</button><button type="button" onclick="deleteTrustTunnelFile(this)" title="Удалить">&#10005;</button></div></div>\n' "$(printf '%s' "$base" | h)" "$(printf '%s' "$anchor" | h)" "$yaml_url" "$(printf '%s' "$anchor" | h)" "$(printf '%s' "$display" | h)" "$size"
    done
  else
    echo '<div class="empty">Каталог TrustTunnel не смонтирован.</div>'
  fi
  printf '</div>'
  if [ -d "$TRUSTTUNNEL_DIR" ]; then
    cat <<'EOF'
<div class="mount-actions">
  <button type="button" class="ghost" onclick="createTrustTunnelFile()">Новый файл</button>
  <label class="ghost upload-label" tabindex="0">
    <input type="file" id="trustTunnelUpload" accept=".toml" hidden onchange="uploadTrustTunnelToml()">
    <span>Загрузить .toml</span>
  </label>
</div>
EOF
  fi
  printf '</article><article><b>OpenVPN configs</b><div class="mount-links" id="openvpn-mount-links">'
  if [ -d "$OPENVPN_DIR" ]; then
    for f in "$OPENVPN_DIR"/*; do
      [ -f "$f" ] || continue
      base="$(basename "$f")"
      size="$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
      display="${base%.ovpn}"
      display="${display%.conf}"
      anchor="$(yaml_link_name "$base")"
      printf '<div class="mount-link openvpn-file" data-file="%s" data-anchor="%s"><a class="mount-link-title" href="%s#%s"><span>%s</span><small>%s bytes</small></a><div class="file-actions"><button type="button" onclick="editOpenVpnFile(this)" title="Редактировать">&#9998;</button><button type="button" onclick="deleteOpenVpnFile(this)" title="Удалить">&#10005;</button></div></div>\n' "$(printf '%s' "$base" | h)" "$(printf '%s' "$anchor" | h)" "$yaml_url" "$(printf '%s' "$anchor" | h)" "$(printf '%s' "$display" | h)" "$size"
    done
  else
    echo '<div class="empty">Каталог OpenVPN не смонтирован.</div>'
  fi
  printf '</div>'
  if [ -d "$OPENVPN_DIR" ]; then
    cat <<'EOF'
<div class="mount-actions">
  <button type="button" class="ghost" onclick="createOpenVpnFile()">Новый файл</button>
  <label class="ghost upload-label" tabindex="0">
    <input type="file" id="openVpnUpload" accept=".ovpn,.conf" hidden onchange="uploadOpenVpnConfig()">
    <span>Загрузить .ovpn/.conf</span>
  </label>
</div>
EOF
  fi
  printf '</article><article><b>proxies_mount</b><div class="mount-links" id="proxy-mount-links">'
  if [ -d "$PROXIES_DIR" ]; then
    for f in "$PROXIES_DIR"/*; do
      [ -f "$f" ] || continue
      base="$(basename "$f")"
      size="$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
      display="${base%.yaml}"
      display="${display%.yml}"
      display="${display%.conf}"
      anchor="$(yaml_link_name "$base")"
      printf '<div class="mount-link proxy-file" data-file="%s" data-anchor="%s"><a class="mount-link-title" href="%s#%s"><span>%s</span><small>%s bytes</small></a><div class="file-actions"><button type="button" onclick="editProxyFile(this)" title="Редактировать">&#9998;</button><button type="button" onclick="deleteProxyFile(this)" title="Удалить">&#10005;</button></div></div>\n' "$(printf '%s' "$base" | h)" "$(printf '%s' "$anchor" | h)" "$yaml_url" "$(printf '%s' "$anchor" | h)" "$(printf '%s' "$display" | h)" "$size"
    done
  else
    echo '<div class="empty">Каталог proxies_mount не смонтирован.</div>'
  fi
  printf '</div>'
  if [ -d "$PROXIES_DIR" ]; then
    cat <<'EOF'
<div class="mount-actions">
  <button type="button" class="ghost" onclick="createProxyFile()">Новый файл</button>
  <label class="ghost upload-label" tabindex="0">
    <input type="file" id="proxyUpload" accept=".yaml,.yml" hidden onchange="uploadProxyYaml()">
    <span>Загрузить .yaml</span>
  </label>
</div>
EOF
  fi
  printf '</article></div>'
  section_end
  cat <<'EOF'
<div class="modal" id="proxyEditModal" hidden>
  <div class="modal-backdrop" onclick="closeProxyFileModal()"></div>
  <div class="modal-content">
    <header><b id="proxyEditTitle">Файл</b><button type="button" onclick="closeProxyFileModal()">&#10005;</button></header>
    <div class="modal-body">
      <label><span>Имя файла</span><input id="proxyEditName" placeholder="new-proxy"></label>
      <div class="template-row" id="proxyTemplateRow">
        <label><span>Шаблон протокола</span>
          <select id="proxyTemplateSelect">
            <option value="">— выберите шаблон —</option>
            <option value="vless-tcp">VLESS + TCP (Reality / Vision)</option>
            <option value="vless-xhttp">VLESS + XHTTP</option>
            <option value="vless-ws">VLESS + WebSocket</option>
            <option value="vmess">VMess + WebSocket</option>
            <option value="trojan">Trojan</option>
            <option value="shadowsocks">Shadowsocks</option>
            <option value="ssr">ShadowsocksR</option>
            <option value="snell">Snell</option>
            <option value="mieru">Mieru</option>
            <option value="anytls">AnyTLS</option>
            <option value="naive">NaiveProxy — alpha или ядро новее v1.19.35</option>
            <option value="sudoku">Sudoku v1</option>
            <option value="sudoku-v2">Sudoku v2 — alpha или ядро новее v1.19.35</option>
            <option value="wireguard">WireGuard</option>
            <option value="amneziawg">AmneziaWG</option>
            <option value="hysteria">Hysteria v1</option>
            <option value="hysteria2">Hysteria2</option>
            <option value="tuic">TUIC</option>
            <option value="shadowquic">ShadowQUIC</option>
            <option value="masque">MASQUE</option>
            <option value="tailscale">Tailscale — только образ -gvisor</option>
            <option value="zerotier">ZeroTier</option>
            <option value="easytier">EasyTier</option>
            <option value="trusttunnel">TrustTunnel</option>
            <option value="openvpn">OpenVPN</option>
            <option value="gost-relay">GOST Relay</option>
            <option value="ssh">SSH</option>
            <option value="http">HTTP / HTTPS</option>
            <option value="socks5">SOCKS5</option>
          </select>
        </label>
        <button type="button" class="ghost" onclick="loadProxyTemplate()">Загрузить шаблон</button>
      </div>
      <label><span>Содержимое (YAML)</span><textarea id="proxyEditPlain" rows="14" placeholder="proxies:"></textarea></label>
      <div id="proxyValidateResult" class="validate-result" hidden></div>
    </div>
    <footer class="modal-footer">
      <button type="button" class="ghost" onclick="closeProxyFileModal()">Отмена</button>
      <button type="button" class="ghost" onclick="validateProxyYaml()">Проверить mihomo&nbsp;-t</button>
      <button type="button" class="primary" onclick="saveProxyFileModal()">Сохранить</button>
    </footer>
  </div>
</div>
<div class="modal" id="awgEditModal" hidden>
  <div class="modal-backdrop" onclick="closeAwgFileModal()"></div>
  <div class="modal-content">
    <header><b id="awgEditTitle">AWG config</b><button type="button" onclick="closeAwgFileModal()">&#10005;</button></header>
    <div class="modal-body">
      <label><span>Имя файла (.conf будет добавлено)</span><input id="awgEditName" placeholder="my-awg"></label>
      <div class="template-row" id="awgTemplateRow">
        <button type="button" class="ghost" onclick="loadAwgTemplate()">Загрузить шаблон [Interface]/[Peer]</button>
      </div>
      <label><span>Содержимое (.conf)</span><textarea id="awgEditPlain" rows="18" placeholder="[Interface]"></textarea></label>
    </div>
    <footer class="modal-footer">
      <button type="button" class="ghost" onclick="closeAwgFileModal()">Отмена</button>
      <button type="button" class="primary" onclick="saveAwgFileModal()">Сохранить</button>
    </footer>
  </div>
</div>
<div class="modal" id="trusttunnelEditModal" hidden>
  <div class="modal-backdrop" onclick="closeTrustTunnelFileModal()"></div>
  <div class="modal-content">
    <header><b id="trusttunnelEditTitle">TrustTunnel config</b><button type="button" onclick="closeTrustTunnelFileModal()">&#10005;</button></header>
    <div class="modal-body">
      <label><span>Имя файла (.toml будет добавлено)</span><input id="trusttunnelEditName" placeholder="my-trusttunnel"></label>
      <div class="template-row" id="trusttunnelTemplateRow">
        <button type="button" class="ghost" onclick="loadTrustTunnelTemplate()">Загрузить шаблон TOML</button>
      </div>
      <label><span>Содержимое (.toml)</span><textarea id="trusttunnelEditPlain" rows="18" placeholder='hostname = "example.com"'></textarea></label>
    </div>
    <footer class="modal-footer">
      <button type="button" class="ghost" onclick="closeTrustTunnelFileModal()">Отмена</button>
      <button type="button" class="primary" onclick="saveTrustTunnelFileModal()">Сохранить</button>
    </footer>
  </div>
</div>
<div class="modal" id="openvpnEditModal" hidden>
  <div class="modal-backdrop" onclick="closeOpenVpnFileModal()"></div>
  <div class="modal-content">
    <header><b id="openvpnEditTitle">OpenVPN config</b><button type="button" onclick="closeOpenVpnFileModal()">&#10005;</button></header>
    <div class="modal-body">
      <label><span>Имя файла (.ovpn будет добавлено)</span><input id="openvpnEditName" placeholder="my-openvpn"></label>
      <div class="template-row" id="openvpnTemplateRow">
        <button type="button" class="ghost" onclick="loadOpenVpnTemplate()">Загрузить шаблон .ovpn</button>
      </div>
      <label><span>Содержимое (.ovpn/.conf)</span><textarea id="openvpnEditPlain" rows="18" placeholder="client"></textarea></label>
    </div>
    <footer class="modal-footer">
      <button type="button" class="ghost" onclick="closeOpenVpnFileModal()">Отмена</button>
      <button type="button" class="primary" onclick="saveOpenVpnFileModal()">Сохранить</button>
    </footer>
  </div>
</div>
EOF
}

dpi_page() {
  page_tabs_nav \
    byedpi      "BYEDPI" \
    byedpicheck "ByeDPI Check" \
    zapret      "ZAPRET" \
    blockcheck  "BlockCheck" \
    zapret2     "ZAPRET2" \
    blockcheck2 "BlockCheck2" \
    zapret-wg   "ZAPRET2 WG" \
    fakebin     "fakebin" \
    lists       "lists"
  section_start_tab byedpi "BYEDPI" "Команды BYEDPI_CMD* создают file provider и отдельные маршруты."
  echo '<div class="subhead"><b>BYEDPI_CMD*</b><button type="button" onclick="addRow('\''byedpi'\'', '\''BYEDPI_CMD'\'', false)">Добавить</button></div><div id="byedpi" class="rows">'
  for name in $(env_names '^BYEDPI_CMD[0-9]*='); do
    idx="$(printf '%s' "$name" | sed 's/BYEDPI_CMD//')"; [ -z "$idx" ] && idx=0
    cat <<EOF
<div class="env-row dpi-single-row" data-index="$idx" data-max-index="99">$(dpi_cmd_field "$name" "--transparent ...")$(dpi_label_field "$name")<button type="button" onclick="removeEnvRow(this)">Удалить</button></div>
EOF
  done
  echo '</div>'
  section_end

  section_start_tab byedpicheck "Подбор стратегий ByeDPI Check — для byedpi" "Параллельный перебор стратегий byedpi против заданных доменов. Использует DoH (через openssl) для резолва, изолированные nft/iptables-правила и пул воркеров. TCP проверяется через временный byedpi transparent, UDP/QUIC — через byedpi SOCKS + hs5t; у каждого воркера свой src-порт / mark / route table. Может работать рядом с основными BYEDPI_CMD*, потому что использует отдельные тестовые порты и таблицы."
  cat <<'EOF'
<div class="notice notice-warn"><b>Результаты в RAM</b><span>Логи и отчёты хранятся в <code>/dev/shm/mihomo-byedpi-check/</code> и пропадают после перезагрузки контейнера. Скачайте отчёт или примените стратегию в <code>BYEDPI_CMD</code> envs в MikroTik, чтобы не потерять результаты. При повторном запуске подбора стратегий уже полученные результаты будут потеряны.</span></div>
<div class="blockcheck-controls">
  <label class="field" title="Форматы строк:&#10; • host                              — handshake-only тест (быстро)&#10; • host/path                          — handshake + скачивание body, должно прийти ≥ N КБ&#10; • @full https://host/path?query     — throughput-тест: тянем 256 КБ за ≤5 с (≈410 kbps min). Для googlevideo /videoplayback URL такой режим включается автоматически."><span><b>Домены</b><em>по одному в строке. <code>host</code> = handshake-only, <code>host/path</code> = + скачать body ≥ N КБ, <code>@full https://...</code> = throughput-тест 256 КБ за ≤5 с; <code># комментарий</code> в конце строки игнорируется.</em></span>
    <textarea id="bdcDomains" rows="4" placeholder="rutracker.org # проверка доступности
https://rutracker.org/forum/index.php # проверка 16-20 КБ
@full https://...googlevideo.com/videoplayback?... # YouTube/googlevideo throughput"></textarea>
  </label>
  <details class="bc-tier-info">
    <summary>YouTube / googlevideo</summary>
    <div class="bc-tier-info-body">
      <p>Контейнер не извлекает <code>youtube.com/watch</code> в прямые потоки. Можно попробовать получить прямую ссылку на видеопоток внешним инструментом <a class="doc-link" href="https://github.com/yt-dlp/yt-dlp" target="_blank" rel="noopener">yt-dlp/yt-dlp</a>.</p>
      <p>Пример строки для поля <b>Домены</b>: <code>@full https://...googlevideo.com/videoplayback?...</code></p>
      <p><code>@full</code> для <code>googlevideo.com/videoplayback</code> включает YouTube-комплект: <code>www.youtube.com</code>, <code>redirector.googlevideo.com</code>, <code>i.ytimg.com</code> и сам видеопоток. Порог потока выбирается ниже; 480p по умолчанию — 2 МБ за 5 секунд. Это ориентир скорости, а не определение фактического формата видео. Та же googlevideo-ссылка без <code>@full</code> проверяет только видеопоток.</p>
      <p>⚠ <b>Ссылка живёт ~6 часов.</b> <code>videoplayback</code>-URL подписан параметром <code>expire</code>; протухшая ссылка отдаёт <b>HTTP 403</b>. Проверка это ловит: перед прогоном бьёт по ссылке напрямую, а по завершении — предупреждает, если все видео-пробы вернули 403. Увидели такое — возьмите свежую ссылку и запустите заново.</p>
    </div>
  </details>
  <div class="grid bc-grid">
    <label class="field"><span><b>Воркеров</b><em>1-16, параллелизм. Каждый воркер поднимает временные byedpi и hs5t</em></span>
      <input id="bdcWorkers" type="number" min="1" max="16" value="4">
    </label>
    <label class="field"><span><b>Уровень</b><em>сколько стратегий перебрать</em></span>
      <select id="bdcLevel">
        <option value="quick">quick (~18)</option>
        <option value="basic" selected>basic (~237, рекомендуется)</option>
        <option value="medium">medium (~270)</option>
        <option value="extended">extended (~296)</option>
        <option value="full">full (~302)</option>
      </select>
    </label>
  </div>
  <details class="bc-tier-info">
    <summary>Что добавляется в каждом уровне</summary>
    <div class="bc-tier-info-body">
      <p><b>quick</b> — sanity-check инфраструктуры. Базовые <code>fake</code>, <code>split</code>, <code>disorder</code>, <code>tlsrec</code>, UDP fake, короткие ladder-варианты и несколько лёгких цепочек из Android TV набора.</p>
      <p><b>basic</b> (+к quick) — стартовый рабочий набор. TTL/def-ttl, SNI fake, <code>fake-tls-mod</code>, HTTP mod, fakebin, чистые HTTP/TLS/QUIC семейства, <code>fake-offset</code>, <code>round</code>, <code>tlsminor</code>, <code>oob-data</code>, <code>auto-mode</code>, <code>drop-sack</code> и смещения <code>+sm/+se/+hm</code>.</p>
      <p><b>medium</b> (+к basic) — расширение для типичных кейсов. <code>auto=torst,redirect,ssl_err</code>, <code>oob</code>/<code>disoob</code>, смешанные TCP/UDP цепочки, альтернативные ladder-комбинации и Android TV inspired цепочки без прямого копирования всего списка.</p>
      <p><b>extended</b> (+к medium) — глубокий поиск. Больше SNI, dual-ladder варианты, offset-ladder, fake-data по TLS/HTTP категориям.</p>
      <p><b>full</b> (+к extended) — последний километр. QUIC fake-data из fakebin, дополнительные UDP fake counts и самые тяжёлые варианты. Одинаковые <code>proto+args</code> отбрасываются генератором.</p>
    </div>
  </details>
  <div class="socks-toggles bc-tests" aria-label="Типы тестов">
    <label class="socks-toggle" title="GET / по TCP/80 (handshake = есть HTTP-ответ; hard-body режим — что в теле есть HTTP/ и размер ≥ N КБ)"><input type="checkbox" id="bdcTestHttp" checked><span>HTTP/80</span></label>
    <label class="socks-toggle" title="TLS 1.2 handshake к TCP/443"><input type="checkbox" id="bdcTestTls12" checked><span>TLS 1.2</span></label>
    <label class="socks-toggle" title="TLS 1.3 handshake к TCP/443"><input type="checkbox" id="bdcTestTls13" checked><span>TLS 1.3</span></label>
    <label class="socks-toggle" title="QUIC v1 handshake к UDP/443 через byedpi SOCKS + hs5t"><input type="checkbox" id="bdcTestQuic" checked><span>QUIC/443</span></label>
    <label class="socks-toggle" title="Дополнительно перебрать .bin-файлы из /zapret-fakebin как payload для byedpi --fake-data FILE. Увеличивает количество стратегий."><input type="checkbox" id="bdcUseFakebin"><span>×fakebin</span></label>
  </div>
  <div class="grid bc-grid bc-grid-three">
    <label class="field"><span><b>Мин. размер ответа, КБ</b><em>Для теста 16–20 КБ: применяется к доменам с путём.</em></span>
      <input id="bdcHardMinKb" type="number" min="4" max="256" value="16">
    </label>
    <label class="field" title="Стратегии с fake-sni/fake-tls-mod rand могут вести себя нестабильно — probe засчитывается «ok» только если все N попыток прошли подряд. 2 — рекомендовано."><span><b>Повторов на rnd-стратегию</b><em>Probe считается «ok» только если все N попыток подряд прошли. Применяется к <code>rnd</code>-стратегиям. 2 — рекомендовано.</em></span>
      <input id="bdcRndRepeats" type="number" min="1" max="5" value="2">
    </label>
    <label class="field" title="Только для @full googlevideo/videoplayback. Это порог скорости для видеопотока, а не определение качества ссылки."><span><b>Качество YouTube</b><em>Поток за 5 с. Ориентир минимальной скорости; 480p — рекомендовано.</em></span>
      <select id="bdcYoutubeQuality">
        <option value="240p">240p — 512 КБ</option>
        <option value="360p">360p — 1 МБ</option>
        <option value="480p" selected>480p — 2 МБ</option>
        <option value="720p">720p — 4 МБ</option>
        <option value="1080p">1080p — 8 МБ</option>
      </select>
    </label>
  </div>
  <div class="bc-actions">
    <button type="button" class="primary" onclick="byedpiCheckStart()" id="bdcStartBtn">Запустить</button>
    <button type="button" onclick="byedpiCheckCancel()" id="bdcCancelBtn" disabled>Остановить</button>
    <button type="button" onclick="byedpiCheckDownload()" id="bdcDownloadBtn" disabled>Скачать отчёт</button>
    <span class="bc-status" id="bdcStatus">готов</span>
  </div>
  <details class="bc-custom" id="bdcCustomBox">
    <summary>Тест произвольной стратегии</summary>
    <div class="bc-custom-body">
      <label class="field"><span><b>Аргументы byedpi</b><em>полная строка с флагами byedpi: <code>--fake</code>, <code>--split</code>, <code>--disorder</code>, <code>--tlsrec</code>, <code>--auto=…</code>, <code>--fake-data=…</code>. Без <code>--port</code>, <code>--transparent</code>, <code>--daemon</code> — порты и режимы задаёт runner.</em></span>
        <textarea id="bdcCustomArgs" rows="3" spellcheck="false" placeholder="--timeout 5 --auto=ssl_err --fake -1 --md5sig --fake-sni yandex.ru"></textarea>
      </label>
      <div class="bc-custom-row">
        <div class="socks-toggles" aria-label="Протоколы для custom-теста">
          <label class="socks-toggle"><input type="checkbox" id="bdcCustomHttp" checked><span>HTTP</span></label>
          <label class="socks-toggle"><input type="checkbox" id="bdcCustomTls12" checked><span>TLS 1.2</span></label>
          <label class="socks-toggle"><input type="checkbox" id="bdcCustomTls13" checked><span>TLS 1.3</span></label>
          <label class="socks-toggle"><input type="checkbox" id="bdcCustomQuic" checked><span>QUIC</span></label>
        </div>
        <button type="button" onclick="byedpiCheckCustom()" id="bdcCustomBtn">Запустить только эту</button>
        <span id="bdcCustomResult" class="bc-custom-result" aria-live="polite"></span>
      </div>
    </div>
  </details>
</div>
<div class="bc-results">
  <div class="bc-progress" id="bdcProgress" hidden>
    <progress id="bdcProgressBar" value="0" max="100"></progress>
    <span id="bdcProgressText">0 / 0</span>
    <span class="bc-current" id="bdcCurrent"></span>
  </div>
  <div class="bc-counts" id="bdcCounts" hidden>
    <span class="bc-count-ok" id="bdcCountOk">0 рабочих</span>
    <span class="bc-count-fail" id="bdcCountFail">0 не сработали</span>
    <span class="bc-count-skip" id="bdcCountSkip">0 пропущено</span>
    <label class="socks-toggle bc-filter-toggle"><input type="checkbox" id="bdcFilterOk" checked><span>только рабочие</span></label>
  </div>
  <details class="bc-combined" id="bdcCombinedBox" hidden>
    <summary><b>Рабочие стратегии BYEDPI</b> <span id="bdcCombinedSummary"></span><button type="button" class="bc-copy-all" title="Скопировать все рабочие стратегии" onclick="event.preventDefault(); event.stopPropagation(); bdcCopyAllCombined(event)">⧉</button></summary>
    <div class="bc-combined-body">
      <p class="bc-combined-hint">Все стратегии, у которых есть хотя бы один успешный probe. Каждый вариант можно скопировать или применить в <code>BYEDPI_CMD</code>.</p>
      <div id="bdcCombinedList" class="bc-combined-list"></div>
    </div>
  </details>
  <details class="bc-table-box" id="bdcTableBox" hidden>
    <summary>Подробная таблица найденных стратегий <span id="bdcTableSummary"></span><button type="button" class="bc-copy-all" title="Скопировать таблицу" onclick="event.preventDefault(); event.stopPropagation(); bdcCopyAllTable(event)">⧉</button></summary>
    <div class="bc-table-scroll">
      <table class="bc-table" id="bdcTable">
        <thead><tr><th>Стратегия</th><th>Proto</th><th>Pass</th><th>Fail</th><th>Skip</th><th>Детали</th><th></th></tr></thead>
        <tbody></tbody>
      </table>
    </div>
  </details>
  <details class="bc-log" id="bdcLogBox"><summary>Лог событий runner'a<button type="button" class="bc-copy-all" title="Скопировать лог" onclick="event.preventDefault(); event.stopPropagation(); bdcCopyAllLog(event)">⧉</button></summary>
    <pre id="bdcLog">(пусто — лог появится после запуска)</pre>
  </details>
</div>
EOF
  section_end

  section_start_tab zapret "ZAPRET (nfqws)" "Стратегии nfqws и packet-window для обычного DPI обхода."
  echo '<div class="grid">'
  field ZAPRET_PACKETS "ZAPRET packets" "Глобальная переменная: сколько первых пакетов соединения будут проходить очередь ZAPRET. <code>0</code> — все пакеты всегда идут через ZAPRET." "12" number "12"
  echo '</div>'
  echo '<div class="notice"><b>Packets per strategy</b><span>У каждой стратегии можно отдельно изменить это окно через <code>ZAPRET_PACKETSn</code>. Если поле пустое — используется глобальное значение выше.</span></div>'
  echo '<div class="subhead"><b>ZAPRET_CMD*</b><button type="button" onclick="addRow('\''zapret'\'', '\''ZAPRET_CMD'\'', false)">Добавить</button></div><div id="zapret" class="rows">'
  for name in $(env_names '^ZAPRET_CMD[0-9]*='); do
    idx="$(printf '%s' "$name" | sed 's/ZAPRET_CMD//')"; [ -z "$idx" ] && idx=0
    cat <<EOF
<div class="env-row dpi-packet-row" data-index="$idx" data-max-index="99">$(dpi_cmd_field "$name" "--dpi-desync=...")<label><span>ZAPRET_PACKETS$idx</span><input name="ZAPRET_PACKETS$idx" value="$(env_attr "ZAPRET_PACKETS$idx" "")" placeholder="12"></label>$(dpi_label_field "$name")<button type="button" onclick="removeEnvRow(this)">Удалить</button></div>
EOF
  done
  echo '</div>'
  section_end

  section_start_tab blockcheck "Подбор стратегий BlockCheck — для zapret" "Параллельный перебор стратегий nfqws v1 (отдельные --dpi-desync-* флаги) против заданных доменов. Использует DoH (через openssl) для резолва, изолированную nft-таблицу и пул воркеров. Может работать параллельно с BlockCheck2 — у каждого свой пул src-портов / queue / mark. Требует nft-поддержки ядра — на RouterOS это arm64/amd64 версии 7.21 и выше."
  cat <<'EOF'
<div class="notice notice-warn"><b>Результаты в RAM</b><span>Логи и отчёты хранятся в <code>/dev/shm/mihomo-blockcheck1/</code> и пропадают после перезагрузки контейнера. Скачайте отчёт или примените стратегию в <code>ZAPRET_CMD</code> envs в MikroTik, чтобы не потерять результаты. При повторном запуске подбора стратегий уже полученные результаты будут потеряны.</span></div>
<div class="blockcheck-controls">
  <label class="field" title="Форматы строк:&#10; • host                              — handshake-only тест (быстро)&#10; • host/path                          — handshake + скачивание body, должно прийти ≥ N КБ&#10; • @full https://host/path?query     — throughput-тест: тянем 256 КБ за ≤5 с (≈410 kbps min). Для googlevideo /videoplayback URL такой режим включается автоматически."><span><b>Домены</b><em>по одному в строке. <code>host</code> = handshake-only, <code>host/path</code> = + скачать body ≥ N КБ, <code>@full https://...</code> = throughput-тест 256 КБ за ≤5 с; <code># комментарий</code> в конце строки игнорируется.</em></span>
    <textarea id="bc1Domains" rows="4" placeholder="rutracker.org # проверка доступности
https://rutracker.org/forum/index.php # проверка 16-20 КБ
@full https://...googlevideo.com/videoplayback?... # YouTube/googlevideo throughput"></textarea>
  </label>
  <details class="bc-tier-info">
    <summary>YouTube / googlevideo</summary>
    <div class="bc-tier-info-body">
      <p>Контейнер не извлекает <code>youtube.com/watch</code> в прямые потоки. Можно попробовать получить прямую ссылку на видеопоток внешним инструментом <a class="doc-link" href="https://github.com/yt-dlp/yt-dlp" target="_blank" rel="noopener">yt-dlp/yt-dlp</a>.</p>
      <p>Пример строки для поля <b>Домены</b>: <code>@full https://...googlevideo.com/videoplayback?...</code></p>
      <p><code>@full</code> для <code>googlevideo.com/videoplayback</code> включает YouTube-комплект: <code>www.youtube.com</code>, <code>redirector.googlevideo.com</code>, <code>i.ytimg.com</code> и сам видеопоток. Порог потока выбирается ниже; 480p по умолчанию — 2 МБ за 5 секунд. Это ориентир скорости, а не определение фактического формата видео. Та же googlevideo-ссылка без <code>@full</code> проверяет только видеопоток.</p>
      <p>⚠ <b>Ссылка живёт ~6 часов.</b> <code>videoplayback</code>-URL подписан параметром <code>expire</code>; протухшая ссылка отдаёт <b>HTTP 403</b>. Проверка это ловит: перед прогоном бьёт по ссылке напрямую, а по завершении — предупреждает, если все видео-пробы вернули 403. Увидели такое — возьмите свежую ссылку и запустите заново.</p>
    </div>
  </details>
  <div class="grid bc-grid">
    <label class="field"><span><b>Воркеров</b><em>1-32, параллелизм. Каждый воркер ≈ 5 МБ RAM</em></span>
      <input id="bc1Workers" type="number" min="1" max="32" value="4">
    </label>
    <label class="field"><span><b>Уровень</b><em>сколько стратегий перебрать</em></span>
      <select id="bc1Level">
        <option value="quick">quick (~13)</option>
        <option value="basic" selected>basic (~350, рекомендуется)</option>
        <option value="medium">medium (~980)</option>
        <option value="extended">extended (~1600)</option>
        <option value="full">full (~1800)</option>
      </select>
    </label>
  </div>
  <details class="bc-tier-info">
    <summary>Что добавляется в каждом уровне</summary>
    <div class="bc-tier-info-body">
      <p><b>Во всех уровнях сначала идут seed-цепочки</b> — короткий набор практических TLS/QUIC вариантов из реальных конфигураций. Затем запускается обычная матрица выбранного уровня; профили с чужими hostlist и игровыми портами сюда не переносятся.</p>
      <p><b>quick</b> — sanity-check инфраструктуры. 1 splitter (<code>multisplit</code>), 2 fooling (<code>badsum</code>, <code>md5sig</code>), базовые позиции <code>1</code> / <code>host+1</code>. Без композитных модов, seqovl, cutoff.</p>
      <p><b>basic</b> (+к quick) — стартовый рабочий набор. Сплиттеры <code>multidisorder</code>, <code>fakedsplit</code>; <b>композитные modes</b> (<code>fake,multisplit</code>, <code>fake,multidisorder</code>); <b>цепочки</b> <code>dup → multisplit</code> с <code>md5sig/badsum/badseq</code>; QUIC <code>ipfrag2</code> и <code>fake,ipfrag2</code>; seqovl <code>1, 681</code>; <code>fake-tls-mod=rnd,dupsid</code>; ещё позиции TLS.</p>
      <p><b>medium</b> (+к basic) — расширение для типичных кейсов. Сплиттеры <code>fakeddisorder</code>, <code>hostfakesplit</code>; композит <code>fake,fakedsplit</code>; <b>TTL/autottl fake-цепочки</b>; <b>cutoff</b> <code>n3/n4</code>; <b>badseq-increment</b> <code>0/2</code>; seqovl <code>652, 726</code>; составной fooling <code>badsum,badseq</code>; длинные позиции (<code>sld+1</code>, <code>1,sld+1,endsld-2</code>).</p>
      <p><b>extended</b> (+к medium) — глубокий поиск. Сплиттер <code>ipfrag2</code>; композит <code>syndata,multisplit</code>; fooling <code>hopbyhop</code>; seqovl <code>654, 1200</code>; супер-цепочка позиций TLS; HTTP позиция <code>endhost-1</code>; больше составных split/fake вариантов.</p>
      <p><b>full</b> (+к extended) — последний километр. seqovl <code>1500</code>; cutoff <code>n5</code>; badseq-inc <code>1000</code>; HTTP позиции <code>endhost-1/+1</code>; максимум цепочек без ухода в заведомо мусорные флаги.</p>
    </div>
  </details>
  <div class="socks-toggles bc-tests" aria-label="Типы тестов">
    <label class="socks-toggle" title="GET / по TCP/80 (handshake = есть HTTP-ответ; hard-body режим — что в теле есть HTTP/ и размер ≥ N КБ)"><input type="checkbox" id="bc1TestHttp"  checked><span>HTTP/80</span></label>
    <label class="socks-toggle" title="TLS 1.2 handshake к TCP/443"><input type="checkbox" id="bc1TestTls12" checked><span>TLS 1.2</span></label>
    <label class="socks-toggle" title="TLS 1.3 handshake к TCP/443"><input type="checkbox" id="bc1TestTls13" checked><span>TLS 1.3</span></label>
    <label class="socks-toggle" title="QUIC v1 handshake к UDP/443"><input type="checkbox" id="bc1TestQuic" checked><span>QUIC/443</span></label>
    <label class="socks-toggle" title="Дополнительно перебрать каждый .bin-файл из /zapret-fakebin как payload для --dpi-desync-fake-tls=$FILE / --dpi-desync-fake-http=$FILE / --dpi-desync-fake-quic=$FILE. Сильно увеличивает количество стратегий."><input type="checkbox" id="bc1UseFakebin"><span>×fakebin</span></label>
  </div>
  <div class="grid bc-grid bc-grid-three">
    <label class="field"><span><b>Мин. размер ответа, КБ</b><em>Для теста 16–20 КБ: применяется к доменам с путём.</em></span>
      <input id="bc1HardMinKb" type="number" min="4" max="256" value="16">
    </label>
    <label class="field" title="Стратегии с tls_mod=rnd рандомят ClientHello — probe засчитывается «ok» только если все N попыток прошли подряд. 2 — рекомендовано."><span><b>Повторов на rnd-стратегию</b><em>Probe считается «ok» только если все N попыток подряд прошли. Применяется к <code>rnd</code>-стратегиям. 2 — рекомендовано.</em></span>
      <input id="bc1RndRepeats" type="number" min="1" max="5" value="2">
    </label>
    <label class="field" title="Только для @full googlevideo/videoplayback. Это порог скорости для видеопотока, а не определение качества ссылки."><span><b>Качество YouTube</b><em>Поток за 5 с. Ориентир минимальной скорости; 480p — рекомендовано.</em></span>
      <select id="bc1YoutubeQuality">
        <option value="240p">240p — 512 КБ</option>
        <option value="360p">360p — 1 МБ</option>
        <option value="480p" selected>480p — 2 МБ</option>
        <option value="720p">720p — 4 МБ</option>
        <option value="1080p">1080p — 8 МБ</option>
      </select>
    </label>
  </div>
  <div class="bc-actions">
    <button type="button" class="primary" onclick="blockcheck1Start()" id="bc1StartBtn">Запустить</button>
    <button type="button" onclick="blockcheck1Cancel()" id="bc1CancelBtn" disabled>Остановить</button>
    <button type="button" onclick="blockcheck1Download()" id="bc1DownloadBtn" disabled>Скачать отчёт</button>
    <span class="bc-status" id="bc1Status">готов</span>
  </div>
  <details class="bc-custom" id="bc1CustomBox">
    <summary>Тест произвольной стратегии</summary>
    <div class="bc-custom-body">
      <label class="field"><span><b>Аргументы nfqws (v1)</b><em>полная строка с флагами nfqws: <code>--filter-tcp=…</code> + <code>--dpi-desync=…</code> + <code>--dpi-desync-split-pos=…</code> и т.д. Несколько профилей через <code>--new</code>.</em></span>
        <textarea id="bc1CustomArgs" rows="3" spellcheck="false" placeholder="--filter-tcp=443 --dpi-desync=multisplit --dpi-desync-split-pos=1 --dpi-desync-fooling=badsum"></textarea>
      </label>
      <div class="bc-custom-row">
        <div class="socks-toggles" aria-label="Протоколы для custom-теста">
          <label class="socks-toggle"><input type="checkbox" id="bc1CustomHttp"  checked><span>HTTP</span></label>
          <label class="socks-toggle"><input type="checkbox" id="bc1CustomTls12" checked><span>TLS 1.2</span></label>
          <label class="socks-toggle"><input type="checkbox" id="bc1CustomTls13" checked><span>TLS 1.3</span></label>
          <label class="socks-toggle"><input type="checkbox" id="bc1CustomQuic"  checked><span>QUIC</span></label>
        </div>
        <button type="button" onclick="blockcheck1Custom()" id="bc1CustomBtn">Запустить только эту</button>
        <span id="bc1CustomResult" class="bc-custom-result" aria-live="polite"></span>
      </div>
    </div>
  </details>
</div>
<div class="bc-results">
  <div class="bc-progress" id="bc1Progress" hidden>
    <progress id="bc1ProgressBar" value="0" max="100"></progress>
    <span id="bc1ProgressText">0 / 0</span>
    <span class="bc-current" id="bc1Current"></span>
  </div>
  <div class="bc-counts" id="bc1Counts" hidden>
    <span class="bc-count-ok"   id="bc1CountOk">0 рабочих</span>
    <span class="bc-count-fail" id="bc1CountFail">0 не сработали</span>
    <span class="bc-count-skip" id="bc1CountSkip">0 пропущено</span>
    <label class="socks-toggle bc-filter-toggle"><input type="checkbox" id="bc1FilterOk" checked><span>только рабочие</span></label>
  </div>
  <details class="bc-combined" id="bc1CombinedBox" hidden>
    <summary><b>Сборные стратегии из рабочих</b> <span id="bc1CombinedSummary"></span><button type="button" class="bc-copy-all" title="Скопировать все сборные стратегии (по одной на строку)" onclick="event.preventDefault(); event.stopPropagation(); bc1CopyAllCombined(event)">⧉</button></summary>
    <div class="bc-combined-body">
      <p class="bc-combined-hint">Кросс-произведение всех рабочих <code>http</code> × <code>tls</code> × <code>quic</code> стратегий, склеенных через <code>--new</code>. Каждый вариант можно скопировать или применить в <code>ZAPRET_CMD</code>.</p>
      <div id="bc1CombinedList" class="bc-combined-list"></div>
    </div>
  </details>
  <details class="bc-table-box" id="bc1TableBox" hidden>
    <summary>Подробная таблица найденных стратегий <span id="bc1TableSummary"></span><button type="button" class="bc-copy-all" title="Скопировать всю таблицу: name, proto, pass/fail/skip, args для каждой строки" onclick="event.preventDefault(); event.stopPropagation(); bc1CopyAllTable(event)">⧉</button></summary>
    <div class="bc-table-scroll">
      <table class="bc-table" id="bc1Table">
        <thead><tr>
          <th>Стратегия</th>
          <th>Proto</th>
          <th>Pass</th>
          <th>Fail</th>
          <th>Skip</th>
          <th>Детали</th>
          <th></th>
        </tr></thead>
        <tbody></tbody>
      </table>
    </div>
  </details>
  <details class="bc-log" id="bc1LogBox"><summary>Лог событий runner'a<button type="button" class="bc-copy-all" title="Скопировать весь лог в буфер обмена" onclick="event.preventDefault(); event.stopPropagation(); bc1CopyAllLog(event)">⧉</button></summary>
    <pre id="bc1Log">(пусто — лог появится после запуска)</pre>
  </details>
</div>

EOF
  section_end

  section_start_tab zapret2 "ZAPRET2 (nfqws2)" "Стратегии nfqws2 (lua-движок) и packet-window."
  echo '<div class="grid">'
  field ZAPRET2_PACKETS "ZAPRET2 packets" "Глобальная переменная: сколько первых пакетов соединения будут проходить очередь ZAPRET2. <code>0</code> — все пакеты всегда идут через ZAPRET2." "12" number "12"
  echo '</div>'
  echo '<div class="notice"><b>Packets per strategy</b><span>У каждой стратегии можно отдельно изменить это окно через <code>ZAPRET2_PACKETSn</code>. Если поле пустое — используется глобальное значение выше.</span></div>'
  echo '<div class="subhead"><b>ZAPRET2_CMD*</b><button type="button" onclick="addRow('\''zapret2'\'', '\''ZAPRET2_CMD'\'', false)">Добавить</button></div><div id="zapret2" class="rows">'
  for name in $(env_names '^ZAPRET2_CMD[0-9]*='); do
    idx="$(printf '%s' "$name" | sed 's/ZAPRET2_CMD//')"; [ -z "$idx" ] && idx=0
    cat <<EOF
<div class="env-row dpi-packet-row" data-index="$idx" data-max-index="99">$(dpi_cmd_field "$name" "--dpi-desync=...")<label><span>ZAPRET2_PACKETS$idx</span><input name="ZAPRET2_PACKETS$idx" value="$(env_attr "ZAPRET2_PACKETS$idx" "")" placeholder="12"></label>$(dpi_label_field "$name")<button type="button" onclick="removeEnvRow(this)">Удалить</button></div>
EOF
  done
  echo '</div>'
  section_end

  section_start_tab blockcheck2 "Подбор стратегий BlockCheck2 — для zapret2" "Параллельный перебор стратегий nfqws2 (lua-движок) против заданных доменов. Использует DoH (через openssl) для резолва, изолированную nft-таблицу и пул воркеров. Может работать параллельно с BlockCheck — у каждого свой пул src-портов / queue / mark. Требует nft-поддержки ядра — на RouterOS это arm64/amd64 версии 7.21 и выше."
  cat <<'EOF'
<div class="notice notice-warn"><b>Результаты в RAM</b><span>Логи и отчёты хранятся в <code>/dev/shm/mihomo-blockcheck2/</code> и пропадают после перезагрузки контейнера. Скачайте отчёт или примените стратегию в <code>ZAPRET2_CMD</code> envs в MikroTik, чтобы не потерять результаты. При повторном запуске подбора стратегий уже полученные результаты будут потеряны.</span></div>
<div class="blockcheck-controls">
  <label class="field" title="Форматы строк:&#10; • host                              — handshake-only тест (быстро)&#10; • host/path                          — handshake + скачивание body, должно прийти ≥ N КБ&#10; • @full https://host/path?query     — throughput-тест: тянем 256 КБ за ≤5 с (≈410 kbps min). Для googlevideo /videoplayback URL такой режим включается автоматически."><span><b>Домены</b><em>по одному в строке. <code>host</code> = handshake-only, <code>host/path</code> = + скачать body ≥ N КБ, <code>@full https://...</code> = throughput-тест 256 КБ за ≤5 с; <code># комментарий</code> в конце строки игнорируется.</em></span>
    <textarea id="bcDomains" rows="4" placeholder="rutracker.org # проверка доступности
https://rutracker.org/forum/index.php # проверка 16-20 КБ
@full https://...googlevideo.com/videoplayback?... # YouTube/googlevideo throughput"></textarea>
  </label>
  <details class="bc-tier-info">
    <summary>YouTube / googlevideo</summary>
    <div class="bc-tier-info-body">
      <p>Контейнер не извлекает <code>youtube.com/watch</code> в прямые потоки. Можно попробовать получить прямую ссылку на видеопоток внешним инструментом <a class="doc-link" href="https://github.com/yt-dlp/yt-dlp" target="_blank" rel="noopener">yt-dlp/yt-dlp</a>.</p>
      <p>Пример строки для поля <b>Домены</b>: <code>@full https://...googlevideo.com/videoplayback?...</code></p>
      <p><code>@full</code> для <code>googlevideo.com/videoplayback</code> включает YouTube-комплект: <code>www.youtube.com</code>, <code>redirector.googlevideo.com</code>, <code>i.ytimg.com</code> и сам видеопоток. Порог потока выбирается ниже; 480p по умолчанию — 2 МБ за 5 секунд. Это ориентир скорости, а не определение фактического формата видео. Та же googlevideo-ссылка без <code>@full</code> проверяет только видеопоток.</p>
      <p>⚠ <b>Ссылка живёт ~6 часов.</b> <code>videoplayback</code>-URL подписан параметром <code>expire</code>; протухшая ссылка отдаёт <b>HTTP 403</b>. Проверка это ловит: перед прогоном бьёт по ссылке напрямую, а по завершении — предупреждает, если все видео-пробы вернули 403. Увидели такое — возьмите свежую ссылку и запустите заново.</p>
    </div>
  </details>
  <div class="grid bc-grid">
    <label class="field"><span><b>Воркеров</b><em>1-32, параллелизм. Каждый воркер ≈ 5 МБ RAM</em></span>
      <input id="bcWorkers" type="number" min="1" max="32" value="4">
    </label>
    <label class="field"><span><b>Уровень</b><em>сколько стратегий перебрать</em></span>
      <select id="bcLevel">
        <option value="quick">quick (~60)</option>
        <option value="basic" selected>basic (~470, рекомендуется)</option>
        <option value="medium">medium (~1670)</option>
        <option value="extended">extended (~3660)</option>
        <option value="full">full (~7640)</option>
      </select>
    </label>
    <label class="field" title="Каждая проба повторяется N раз. Прошли все — ok; первая не прошла — fail (без повторов, время на провальные не растёт); прошли не все — «нестаб.»: такая стратегия не считается рабочей. 2 — рекомендовано, 3 — для капризного DPI."><span><b>Попыток на пробу</b><em>1-5. Рабочая — только если прошли все N; иначе «нестаб.»</em></span>
      <input id="bcAttempts" type="number" min="1" max="5" value="2">
    </label>
  </div>
  <details class="bc-tier-info">
    <summary>Что добавляется в каждом уровне</summary>
    <div class="bc-tier-info-body">
      <p><b>Во всех уровнях первым идёт диагностический корпус</b> <code>cls01…cls34</code> (из <a class="doc-link" href="https://github.com/saitkul/tspu-class-test" target="_blank" rel="noopener">tspu-class-test</a>): каждая строка проверяет одну механику — нарезку без фейков, голый фейк, фейк с нарезкой, двухпакетный hello, разрезы по всем границам SNI, badsum-шум внутри нарезки, <code>payload=all</code>, клон-фейк, эхо. По тому, какие прошли, итог показывает <b>класс DPI</b> и минимальную рабочую строку.</p>
      <p><b>Затем seed-цепочки</b> — короткие Lua-сценарии по логике штатного BlockCheck2: соблюдается порядок <code>wssize → syndata</code> и <code>send → drop</code>. Затем запускается обычная матрица выбранного уровня.</p>
      <p><b>quick</b> — sanity-check инфраструктуры. 2 сплиттера (<code>multidisorder</code>, <code>multisplit</code>), 2 fooling (<code>badsum</code>, <code>tcp_ts=-1000</code>), <code>tls_mod=rnd,dupsid</code>, без pre-fake.</p>
      <p><b>basic</b> (+к quick) — типичный рабочий набор. Сплиттеры <code>fakedsplit</code>, <code>fakeddisorder</code>; <b>pre-fake on</b> (fake-цепочка перед split); <b>lua-цепочки</b> <code>syndata/oob → multisplit/multidisorder</code>; foolings <code>tcp_ack=-66000:tcp_ts_up</code>, <code>tcp_md5</code>; tls_mod <code>rnd</code>; seqovl <code>1, -1, 681</code>; позиции <code>1,midsld,1220</code>, <code>host+1</code>, <code>sld+1</code>.</p>
      <p><b>medium</b> (+к basic) — расширение. Сплиттер <code>hostfakesplit</code>; <b>TLS цепочки</b> <code>tcpseg → drop</code> и <code>fake → syndata → multisplit</code>; QUIC <code>send:ipfrag → drop</code> и <code>fake → ipfrag → drop</code>; foolings <code>tcp_seq=-3000</code>, <code>tcp_nop_del</code>; tls_mod <code>dupsid</code>; seqovl <code>652, 726</code>; позиции <code>1,sniext+1</code>, <code>sniext+1,midsld</code>, <code>1,sld+1,endsld-2</code>.</p>
      <p><b>extended</b> (+к medium) — глубокий поиск. Сплиттер <code>tcpseg</code>; foolings <code>ip_id=rnd</code>, <code>ip_id=zero</code>, композит <code>badsum:tcp_md5</code>; tls_mod <code>rndsni</code>; seqovl <code>-2, 1200</code>; супер-цепочка позиций TLS; HTTP <code>endhost-1</code>; больше длинных lua-комбинаций.</p>
      <p><b>full</b> (+к extended) — всё, включая редкие. Сплиттер <code>multidisorder_legacy</code>; foolings <code>tcp_seq=-1000</code>, <code>ip_id=seq</code>, композит <code>tcp_ts=-1000:badsum</code>; seqovl <code>1500</code>; ещё позиции TLS/HTTP; <b>специальные lua-функции</b>: <code>synhide</code> (скрытие SYN), <code>wsize</code>/<code>wssize</code> (window-манипуляция), клон-фейк без SNI или с чужим именем, <code>synack_split</code>, QUIC <code>udplen</code>.</p>
      <p><b>Клон-фейк и эхо</b> (с basic): фейк — копия настоящего ClientHello соединения (<code>tls_client_hello_clone</code>), по содержимому его не отличить; эхо — неизменённые копии hello перед нарезкой. С medium к обманкам добавлен <code>ip_autottl</code>.</p>
    </div>
  </details>
  <div class="socks-toggles bc-tests" aria-label="Типы тестов">
    <label class="socks-toggle" title="GET / по TCP/80 (handshake = есть HTTP-ответ; hard-body режим — что в теле есть HTTP/ и размер ≥ N КБ)"><input type="checkbox" id="bcTestHttp"  checked><span>HTTP/80</span></label>
    <label class="socks-toggle" title="TLS 1.2 handshake к TCP/443 через openssl s_client -tls1_2 -bind … -servername host (handshake = есть Cipher/Verify)"><input type="checkbox" id="bcTestTls12" checked><span>TLS 1.2</span></label>
    <label class="socks-toggle" title="TLS 1.3 handshake к TCP/443 через openssl s_client -tls1_3 -bind … -servername host"><input type="checkbox" id="bcTestTls13" checked><span>TLS 1.3</span></label>
    <label class="socks-toggle" title="QUIC v1 handshake к UDP/443 через openssl s_client -quic -alpn h3 -servername host (handshake = пришёл Server certificate). Нужен OpenSSL ≥3.5 в контейнере."><input type="checkbox" id="bcTestQuic" checked><span>QUIC/443</span></label>
    <label class="socks-toggle" title="Дополнительно перебрать каждый .bin-файл из /zapret-fakebin в качестве fake-payload (заменяет fake_default_tls на --blob=fb:@…). Заметно увеличивает число стратегий (×N_blobs), но именно среди них чаще всего и находятся рабочие комбинации."><input type="checkbox" id="bcUseFakebin"><span>×fakebin</span></label>
  </div>
  <div class="grid bc-grid bc-grid-three">
    <label class="field"><span><b>Мин. размер ответа, КБ</b><em>Для теста 16–20 КБ: применяется к доменам с путём.</em></span>
      <input id="bcHardMinKb" type="number" min="4" max="256" value="16">
    </label>
    <label class="field" title="Стратегии с tls_mod=rnd рандомят ClientHello — probe засчитывается «ok» только если все N попыток прошли подряд. 2 — рекомендовано."><span><b>Повторов на rnd-стратегию</b><em>Probe считается «ok» только если все N попыток подряд прошли. Применяется к <code>rnd</code>-стратегиям. 2 — рекомендовано.</em></span>
      <input id="bcRndRepeats" type="number" min="1" max="5" value="2">
    </label>
    <label class="field" title="Только для @full googlevideo/videoplayback. Это порог скорости для видеопотока, а не определение качества ссылки."><span><b>Качество YouTube</b><em>Поток за 5 с. Ориентир минимальной скорости; 480p — рекомендовано.</em></span>
      <select id="bcYoutubeQuality">
        <option value="240p">240p — 512 КБ</option>
        <option value="360p">360p — 1 МБ</option>
        <option value="480p" selected>480p — 2 МБ</option>
        <option value="720p">720p — 4 МБ</option>
        <option value="1080p">1080p — 8 МБ</option>
      </select>
    </label>
  </div>
  <div class="bc-actions">
    <button type="button" class="primary" onclick="blockcheck2Start()" id="bcStartBtn">Запустить</button>
    <button type="button" onclick="blockcheck2Cancel()" id="bcCancelBtn" disabled>Остановить</button>
    <button type="button" onclick="blockcheck2Download()" id="bcDownloadBtn" disabled>Скачать отчёт</button>
    <span class="bc-status" id="bcStatus">готов</span>
  </div>
  <details class="bc-custom" id="bcCustomBox">
    <summary>Тест произвольной стратегии</summary>
    <div class="bc-custom-body">
      <label class="field"><span><b>Аргументы nfqws2</b><em>полная строка (включая <code>--filter-tcp=…</code> и <code>--payload=…</code>). Можно несколько профилей через <code>--new</code> — будут тестироваться все выбранные ниже типы.</em></span>
        <textarea id="bcCustomArgs" rows="3" spellcheck="false" placeholder="--filter-tcp=80 --payload=http_req --lua-desync=multidisorder:pos=host+1:badsum --new --filter-tcp=443 --payload=tls_client_hello --lua-desync=multidisorder:pos=1:badsum --new --filter-udp=0-65535 --payload=quic_initial --lua-desync=fake:blob=fake_default_quic:repeats=20"></textarea>
      </label>
      <div class="bc-custom-row">
        <div class="socks-toggles" aria-label="Протоколы для custom-теста" title="По каким протоколам гонять стратегию">
          <label class="socks-toggle" title="GET / по TCP/80"><input type="checkbox" id="bcCustomHttp"  checked><span>HTTP</span></label>
          <label class="socks-toggle" title="TLS 1.2 handshake к TCP/443"><input type="checkbox" id="bcCustomTls12" checked><span>TLS 1.2</span></label>
          <label class="socks-toggle" title="TLS 1.3 handshake к TCP/443"><input type="checkbox" id="bcCustomTls13" checked><span>TLS 1.3</span></label>
          <label class="socks-toggle" title="QUIC v1 handshake к UDP/443 (openssl s_client -quic -alpn h3)"><input type="checkbox" id="bcCustomQuic"  checked><span>QUIC</span></label>
        </div>
        <button type="button" onclick="blockcheck2Custom()" id="bcCustomBtn">Запустить только эту</button>
        <span id="bcCustomResult" class="bc-custom-result" aria-live="polite"></span>
      </div>
    </div>
  </details>
</div>
<div class="bc-results">
  <div class="bc-progress" id="bcProgress" hidden>
    <progress id="bcProgressBar" value="0" max="100"></progress>
    <span id="bcProgressText">0 / 0</span>
    <span class="bc-current" id="bcCurrent"></span>
  </div>
  <div class="bc-counts" id="bcCounts" hidden>
    <span class="bc-count-ok"   id="bcCountOk">0 рабочих</span>
    <span class="bc-count-fail" id="bcCountFail">0 не сработали</span>
    <span class="bc-count-skip" id="bcCountSkip">0 пропущено</span>
    <label class="socks-toggle bc-filter-toggle" title="Скрыть строки которые не пробили DPI"><input type="checkbox" id="bcFilterOk" checked><span>только рабочие</span></label>
  </div>
  <details class="bc-combined bc-summary" id="bcSummaryBox" open hidden>
    <summary><b>Итог подбора</b> <span id="bcSummaryHead"></span></summary>
    <div class="bc-combined-body" id="bcSummaryBody"></div>
  </details>
  <details class="bc-combined" id="bcCombinedBox" hidden>
    <summary><b>Сборные стратегии из рабочих</b> <span id="bcCombinedSummary"></span><button type="button" class="bc-copy-all" title="Скопировать все сборные стратегии (по одной на строку)" onclick="event.preventDefault(); event.stopPropagation(); bcCopyAllCombined(event)">⧉</button></summary>
    <div class="bc-combined-body">
      <p class="bc-combined-hint">По одной строке на каждую рабочую TLS-стратегию, лучшие сверху (сначала без единой неудачной или нестабильной пробы, затем больше прошедших, затем проще); к ней — HTTP и QUIC, склеенные через <code>--new</code>. Каждый вариант можно скопировать или применить в <code>ZAPRET2_CMD</code>.</p>
      <div id="bcCombinedList" class="bc-combined-list"></div>
    </div>
  </details>
  <details class="bc-table-box" id="bcTableBox" hidden>
    <summary>Подробная таблица найденных стратегий <span id="bcTableSummary"></span><button type="button" class="bc-copy-all" title="Скопировать всю таблицу: name, proto, pass/fail/skip, args для каждой строки" onclick="event.preventDefault(); event.stopPropagation(); bcCopyAllTable(event)">⧉</button></summary>
    <div class="bc-table-scroll">
      <table class="bc-table" id="bcTable">
        <thead><tr>
          <th title="Имя стратегии. Наведи курсор на код — увидишь полные аргументы nfqws2">Стратегия</th>
          <th title="Тип теста: http (порт 80), tls12 / tls13 (TLS 1.2 / 1.3)">Proto</th>
          <th title="Сколько комбинаций (домен × тип) пробились наружу">Pass</th>
          <th title="Сколько не пробились (timeout, RST, или сервер просто ничего не вернул)">Fail</th>
          <th title="Сколько проб прошли не во всех попытках (поле «Попыток на пробу»). Нестабильная проба не засчитывается в Pass">Нестаб.</th>
          <th title="Сколько пар не тестировались, потому что proto стратегии не совпадает с типом теста">Skip ⓘ</th>
          <th>Детали</th>
          <th></th>
        </tr></thead>
        <tbody></tbody>
      </table>
    </div>
  </details>
  <details class="bc-log" id="bcLogBox"><summary>Лог событий runner'a<button type="button" class="bc-copy-all" title="Скопировать весь лог в буфер обмена" onclick="event.preventDefault(); event.stopPropagation(); bcCopyAllLog(event)">⧉</button></summary>
    <pre id="bcLog">(пусто — лог появится после запуска)</pre>
  </details>
</div>

EOF
  section_end

  section_start_tab zapret-wg "ZAPRET2 WG" "Отдельная стратегия для пробития WireGuard handshake через nfqws2."
  cat <<EOF
<div class="wg-editor">
  <label class="field field-wide" data-env="ZAPRET2_WG_CMD">
    <span><b>ZAPRET2 WG cmd</b><em>ZAPRET2_WG_CMD</em></span>
    <textarea name="ZAPRET2_WG_CMD" placeholder="--blob=..." data-default="--blob=quic_vk:@/zapret-fakebin/quic_initial_vk_com.bin --payload wireguard_initiation --lua-desync=fake:blob=quic_vk:repeats=6">$(env_default ZAPRET2_WG_CMD "--blob=quic_vk:@/zapret-fakebin/quic_initial_vk_com.bin --payload wireguard_initiation --lua-desync=fake:blob=quic_vk:repeats=6" | h)</textarea>
    <small>Команда nfqws2 для WireGuard handshake.</small>
    <i>$(is_set ZAPRET2_WG_CMD)</i>
  </label>
  <div class="field field-wide wg-endpoint-editor" data-env="ZAPRET2_WG_DST">
    <span><b>ZAPRET2 WG dst</b><em>ZAPRET2_WG_DST</em></span>
    <input type="hidden" name="ZAPRET2_WG_DST" value="$(env_attr ZAPRET2_WG_DST "")" data-default="">
    <div class="wg-endpoint-rows"></div>
    <button type="button" class="wg-endpoint-add">Добавить endpoint</button>
    <small>Endpoint-ы WireGuard собираются в env через запятую: <code>host:port,host2:port2</code>.</small>
    <i>$(is_set ZAPRET2_WG_DST)</i>
  </div>
  <div class="notice">
    <b>Заворот только WireGuard handshake в контейнер (MikroTik)</b>
    <span>Чтобы через ZAPRET2 шёл только handshake, а основной WG-трафик — напрямую, в RouterOS на mangle помечаем только пакеты-handshake (фиксированный размер 176 байт для AmneziaWG/WireGuard) и заворачиваем их в роутинг-метку контейнера. Замените <code>162.159.192.1:2408</code> на endpoint вашего сервера, <code>MihomoProxyRoS</code> — на routing-mark, ведущую в контейнер.</span>
    <pre><code>/ip firewall mangle
add action=mark-routing chain=output dst-address=162.159.192.1 dst-port=2408 new-routing-mark=MihomoProxyRoS packet-size=176 passthrough=no protocol=udp</code></pre>
  </div>
</div>
EOF
  section_end

  section_start_tab fakebin "Файлы /zapret-fakebin" "Бинарные fake-пакеты для nfqws (--dpi-desync-fake-*). Изменения вступят в силу после перезагрузки контейнера."
  cat <<'EOF'
<div class="dpi-toolbar">
  <input type="search" class="dpi-filter" data-list="fakebin-list" placeholder="Фильтр по имени…" oninput="filterDpiList(this)">
  <label class="ghost upload-label" tabindex="0"><input type="file" id="fakebinUpload" hidden onchange="uploadFakebin()"><span>Загрузить файл</span></label>
</div>
EOF
  echo '<div class="mount-links dpi-grid" id="fakebin-list">'
  if [ -d /zapret-fakebin ]; then
    for f in /zapret-fakebin/*; do
      [ -f "$f" ] || continue
      base="$(basename "$f")"
      size="$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
      printf '<div class="mount-link mount-link-compact fakebin-file" data-file="%s" data-name="%s"><div class="mount-link-title"><span>%s</span><small>%s bytes</small></div><div class="file-actions"><a href="/cgi-bin/read-file?type=fakebin&amp;file=%s" download="%s" title="Скачать">&#8681;</a><button type="button" onclick="deleteFakebin(this)" title="Удалить">&#10005;</button></div></div>\n' "$(printf '%s' "$base" | h)" "$(printf '%s' "$base" | h | tr 'A-Z' 'a-z')" "$(printf '%s' "$base" | h)" "$size" "$(printf '%s' "$base" | h)" "$(printf '%s' "$base" | h)"
    done
  else
    echo '<div class="empty">Каталог /zapret-fakebin не смонтирован.</div>'
  fi
  echo '</div>'
  section_end

  section_start_tab lists "Файлы /zapret-lists" "Текстовые списки доменов/IP для nfqws и lua-скриптов. Редактируются прямо в браузере."
  echo '<div class="dpi-toolbar">'
  echo '  <input type="search" class="dpi-filter" data-list="zlist-list" placeholder="Фильтр по имени…" oninput="filterDpiList(this)">'
  if [ -d /zapret-lists ]; then
    echo '  <button type="button" class="ghost" onclick="createZlistFile()">Новый список</button>'
  fi
  echo '</div>'
  echo '<div class="mount-links dpi-grid" id="zlist-list">'
  if [ -d /zapret-lists ]; then
    for f in /zapret-lists/*; do
      [ -f "$f" ] || continue
      base="$(basename "$f")"
      size="$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
      printf '<div class="mount-link mount-link-compact zlist-file" data-file="%s" data-name="%s"><div class="mount-link-title"><span>%s</span><small>%s bytes</small></div><div class="file-actions"><button type="button" onclick="editZlistFile(this)" title="Редактировать">&#9998;</button><button type="button" onclick="deleteZlistFile(this)" title="Удалить">&#10005;</button></div></div>\n' "$(printf '%s' "$base" | h)" "$(printf '%s' "$base" | h | tr 'A-Z' 'a-z')" "$(printf '%s' "$base" | h)" "$size"
    done
  else
    echo '<div class="empty">Каталог /zapret-lists не смонтирован.</div>'
  fi
  echo '</div>'
  section_end

  cat <<'EOF'
<div class="modal" id="zlistEditModal" hidden>
  <div class="modal-backdrop" onclick="closeZlistFileModal()"></div>
  <div class="modal-content">
    <header><b id="zlistEditTitle">Список</b><button type="button" onclick="closeZlistFileModal()">&#10005;</button></header>
    <div class="modal-body">
      <label><span>Имя файла</span><input id="zlistEditName" placeholder="my-list.txt"></label>
      <label><span>Содержимое (по строке на запись)</span><textarea id="zlistEditPlain" rows="18" placeholder="example.com&#10;example.org"></textarea></label>
    </div>
    <footer class="modal-footer">
      <button type="button" class="ghost" onclick="closeZlistFileModal()">Отмена</button>
      <button type="button" class="primary" onclick="saveZlistFileModal()">Сохранить</button>
    </footer>
  </div>
</div>
EOF
}

default_group_block() {
  cat <<'EOF'
<article class="group-pane" data-group="DEFAULT" data-prefix="GROUP" hidden>
  <div class="group-pane-head">
    <div class="notice">
      <b>DEFAULT</b>
      <span>Эти значения подставляются в GLOBAL и пользовательские группы, у которых нет собственного env. ENV <code>GROUP</code> скрыт и собирается автоматически из списка групп слева, кроме DEFAULT, GLOBAL и DNS.</span>
    </div>
  </div>
EOF
  printf '<input type="hidden" name="GROUP" value="%s" data-default="">\n' "$(env_attr GROUP "")"
  cat <<EOF
  <section class="group-sec" data-sec="members">
    <div class="group-sec-head"><b>Состав группы по умолчанию</b>$(group_sec_count GROUP_PROXIES GROUP_USE GROUP_FILTER GROUP_EXCLUDE)</div>
    <p class="group-sec-note">Что попадает в группу, если у неё не задан свой состав. Пустой <code>Use</code> означает «все провайдеры контейнера».</p>
    <div class="grid">
EOF
  printf '<label class="field field-validated" data-env="GROUP_PROXIES" data-validate="proxies"><span><b>Proxies</b><em>GROUP_PROXIES</em></span><input type="text" name="GROUP_PROXIES" value="%s" placeholder="DIRECT,REJECT" data-default=""><small>Явные <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-groups/#proxies" target="_blank" rel="noopener">proxies</a> по умолчанию: имена прокси-групп (регистрозависимо) либо служебные <code>DIRECT</code>, <code>REJECT</code>, <code>REJECT-DROP</code>, <code>PASS</code>.</small><i>%s</i></label>\n' "$(env_attr GROUP_PROXIES "")" "$(is_set GROUP_PROXIES)"
  printf '<label class="field field-validated" data-env="GROUP_USE" data-validate="use"><span><b>Use</b><em>GROUP_USE</em></span><input type="text" name="GROUP_USE" value="%s" placeholder="LINK1,SUB_LINK1,BYEDPI" data-default=""><small>Providers по умолчанию (регистрозависимо), параметр <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-groups/#use" target="_blank" rel="noopener">use</a>, или <code>none</code>.</small><i>%s</i></label>\n' "$(env_attr GROUP_USE "")" "$(is_set GROUP_USE)"
  field GROUP_FILTER "Filter" "Regex <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#filter\" target=\"_blank\" rel=\"noopener\">filter</a> по умолчанию." "" text ""
  field GROUP_EXCLUDE "Exclude" "Regex <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#exclude-filter\" target=\"_blank\" rel=\"noopener\">exclude-filter</a> по умолчанию." "" text ""
  echo '    </div>'
  echo '  </section>'
  cat <<EOF
  <section class="group-sec" data-sec="pick">
    <div class="group-sec-head"><b>Как выбирается канал по умолчанию</b></div>
    <p class="group-sec-note">Здесь показаны все параметры сразу: значения достаются тем группам, которые их не переопределили, а какие из них сработают — зависит от типа каждой группы.</p>
    <div class="grid">
EOF
  select_field GROUP_TYPE "Type" "Тип <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#type\" target=\"_blank\" rel=\"noopener\">proxy-groups type</a> по умолчанию." select "select url-test load-balance fallback"
  field GROUP_DEFAULT_SELECTED "Default selected" "<a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#default-selected\" target=\"_blank\" rel=\"noopener\">default-selected</a> по умолчанию для type select: имя прокси или группы, которую выбрать при первом старте." "" text ""
  field GROUP_TOLERANCE "Tolerance" "<a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#tolerance\" target=\"_blank\" rel=\"noopener\">Tolerance</a> для url-test." "20" number "20"
  select_field GROUP_STRATEGY "Strategy" "Стратегия <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#strategy\" target=\"_blank\" rel=\"noopener\">load-balance</a>: round-robin, consistent-hashing или sticky-sessions." "consistent-hashing" "round-robin consistent-hashing sticky-sessions"
  echo '    </div>'
  hc_provider="$(env_default HEALTHCHECK_PROVIDER true)"
  hc_open=""
  [ "$hc_provider" = "false" ] && hc_open=" open"
  cat <<EOF
    <details class="group-sub"$hc_open>
      <summary>Проверка доступности$(group_sec_count GROUP_URL GROUP_URL_STATUS GROUP_INTERVAL)</summary>
      <p class="group-sec-note">Сейчас <code>HEALTHCHECK_PROVIDER=$(printf '%s' "$hc_provider" | h)</code>. $( [ "$hc_provider" = "false" ] && printf 'Значения ниже попадают в конфиг групп.' || printf 'Проверка настраивается в прокси-провайдерах, и эти три поля в конфиг групп не пишутся.' )</p>
      <div class="grid">
EOF
  field GROUP_URL "URL" "URL <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#url\" target=\"_blank\" rel=\"noopener\">health-check</a>, если HEALTHCHECK_PROVIDER=false." "https://www.gstatic.com/generate_204" text "https://www.gstatic.com/generate_204"
  field GROUP_URL_STATUS "URL status" "Ожидаемый <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#expected-status\" target=\"_blank\" rel=\"noopener\">expected-status</a>." "204" number "204"
  field GROUP_INTERVAL "Interval" "Интервал <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#interval\" target=\"_blank\" rel=\"noopener\">health-check</a>." "60" number "60"
  echo '      </div>'
  echo '    </details>'
  echo '  </section>'
  cat <<EOF
  <details class="group-sec" data-sec="extra"$(group_sec_open GROUP_EXCLUDE_TYPE)>
    <summary><b>Дополнительно</b>$(group_sec_count GROUP_EXCLUDE_TYPE)</summary>
    <div class="grid">
EOF
  printf '<label class="field field-validated" data-env="GROUP_EXCLUDE_TYPE" data-validate="exclude_type"><span><b>Exclude type</b><em>GROUP_EXCLUDE_TYPE</em></span><input type="text" name="GROUP_EXCLUDE_TYPE" value="%s" placeholder="vmess|direct" data-default=""><small><a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-groups/#exclude-type" target="_blank" rel="noopener">exclude-type</a> по умолчанию через <code>|</code>. <a class="doc-link" href="https://github.com/MetaCubeX/mihomo/blob/Alpha/constant/adapters.go" target="_blank" rel="noopener">Adapter Type</a>, регистр не важен. Пример: <code>vmess|direct</code>.</small><i>%s</i></label>\n' "$(env_attr GROUP_EXCLUDE_TYPE "")" "$(is_set GROUP_EXCLUDE_TYPE)"
  echo '    </div>'
  echo '  </details>'
  echo '</article>'
}

# Сколько env секции реально заданы — число едет в заголовок, чтобы свёрнутая
# секция не прятала настройки молча.
group_sec_count() {
  _gsc=0
  for _n in "$@"; do env_exists "$_n" && _gsc=$((_gsc + 1)); done
  [ "$_gsc" -gt 0 ] && printf '<span class="sec-count">%s</span>' "$_gsc"
  return 0
}

# Секция раскрывается сама, если внутри что-то задано: иначе пользователь
# рискует не найти собственные настройки.
group_sec_open() {
  for _n in "$@"; do env_exists "$_n" && { printf ' open'; return 0; }; done
  return 0
}

# Поля, которые ядро читает только при определённом type (см. entrypoint.sh,
# блок proxy-groups): default-selected — только select, tolerance — url-test,
# strategy — load-balance. Остальное прячем, чтобы не спрашивать зря.
group_type_field() {
  printf '<div class="type-dep" data-when-type="%s">' "$1"
  shift
  "$@"
  printf '</div>'
}

group_block() {
  prefix="$1"; title="$2"; source="${3:-group}"; source_kind="${4:-}"; source_ref="${5:-}"
  readonly=""
  delete_button='<button class="group-delete" type="button" onclick="removeGroupPane(this.closest(&quot;.group-pane&quot;).dataset.group)">Удалить группу</button>'
  source_note="Имя группы и prefix env. GLOBAL и DNS фиксированы entrypoint."
  source_attrs='data-source="group"'
  case "$title" in GLOBAL|DNS) readonly=" readonly"; delete_button="" ;; esac
  if [ "$source" = "ruleset" ]; then
    readonly=" readonly"
    delete_button=""
    source_note="Группа создана из RULE_SET*_BASE64 или файла rule_set_list. Переименование и удаление связаны с исходным rule-set."
    source_attrs="data-source=\"ruleset\" data-source-kind=\"$(printf '%s' "$source_kind" | h)\" data-source-ref=\"$(printf '%s' "$source_ref" | h)\""
    [ "$source_kind" = "base64" ] && source_attrs="$source_attrs data-source-env=\"$(printf '%s' "$source_ref" | h)\""
  fi
  cat <<EOF
<article class="group-pane" data-group="$(printf '%s' "$title" | h)" data-prefix="$prefix" $source_attrs hidden>
  <div class="group-pane-head">
    $delete_button
    <label class="field">
      <span><b>Group name</b><em>GROUP</em></span>
      <input class="group-name-input" value="$(printf '%s' "$title" | h)" data-original="$(printf '%s' "$title" | h)"$readonly>
      <small>$source_note</small>
      <i>$prefix</i>
    </label>
  </div>
EOF

  # --- 1. Состав группы ---
  cat <<EOF
  <section class="group-sec" data-sec="members">
    <div class="group-sec-head"><b>Состав группы</b>$(group_sec_count "${prefix}_PROXIES" "${prefix}_USE" "${prefix}_FILTER" "${prefix}_EXCLUDE")</div>
    <p class="group-sec-note">Что оказывается внутри группы. Нажмите на имя, чтобы добавить или убрать его; панель сама разложит выбранное по <code>proxies</code> и <code>use</code>.</p>
    <div class="chip-picker" data-picker="members" data-proxies="${prefix}_PROXIES" data-use="${prefix}_USE"></div>
    <div class="grid">
EOF
  printf '<label class="field field-validated" data-env="%s_PROXIES" data-validate="proxies"><span><b>Proxies</b><em>%s_PROXIES</em></span><input type="text" name="%s_PROXIES" value="%s" placeholder="DIRECT,REJECT,YOUTUBE" data-default=""><small>Явные <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-groups/#proxies" target="_blank" rel="noopener">proxies</a> через запятую: имена других прокси-групп (регистрозависимо) либо служебные <code>DIRECT</code>, <code>REJECT</code>, <code>REJECT-DROP</code>, <code>PASS</code>.</small><i>%s</i></label>\n' "$prefix" "$prefix" "$prefix" "$(env_attr "${prefix}_PROXIES" "")" "$(is_set "${prefix}_PROXIES")"
  printf '<label class="field field-validated" data-env="%s_USE" data-validate="use"><span><b>Use</b><em>%s_USE</em></span><input type="text" name="%s_USE" value="%s" placeholder="LINK1,SUB_LINK1,BYEDPI" data-default=""><small>Список <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-groups/#use" target="_blank" rel="noopener">providers</a> через запятую или <code>none</code>. Регистрозависимо. Имена берутся из LINK*/SUB_LINK*/SOCKS*/BYEDPI*/ZAPRET*/AWG-конфигов/proxies_mount.</small><i>%s</i></label>\n' "$prefix" "$prefix" "$prefix" "$(env_attr "${prefix}_USE" "")" "$(is_set "${prefix}_USE")"
  field "${prefix}_FILTER" "Filter" "Regex <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#filter\" target=\"_blank\" rel=\"noopener\">filter</a> по именам прокси: оставить в группе только подходящие." "" text ""
  field "${prefix}_EXCLUDE" "Exclude" "Regex <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#exclude-filter\" target=\"_blank\" rel=\"noopener\">exclude-filter</a>: выкинуть подходящие по имени." "" text ""
  echo '    </div>'
  echo '  </section>'

  # --- 2. Как выбирается канал ---
  group_type_default="$( [ "$prefix" = DNS ] && echo select || env_default GROUP_TYPE select )"
  group_type_now="$(env_default "${prefix}_TYPE" "$group_type_default")"
  cat <<EOF
  <section class="group-sec" data-sec="pick" data-type="$(printf '%s' "$group_type_now" | h)">
    <div class="group-sec-head"><b>Как выбирается канал</b></div>
    <div class="grid">
EOF
  printf '<label class="field group-type-field" data-env="%s_TYPE"><span><b>Type</b><em>%s_TYPE</em></span><select name="%s_TYPE" data-default="%s" data-group-type><option value="select" %s>select — выбирать вручную</option><option value="url-test" %s>url-test — самый быстрый автоматически</option><option value="fallback" %s>fallback — резерв, пока первый жив</option><option value="load-balance" %s>load-balance — распределять нагрузку</option></select><small>Тип <a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-groups/#type" target="_blank" rel="noopener">proxy-groups type</a>. Поля ниже зависят от него.</small><i>%s</i></label>\n' \
    "$prefix" "$prefix" "$prefix" "$(printf '%s' "$group_type_default" | h)" \
    "$( [ "$group_type_now" = "select" ] && echo selected )" \
    "$( [ "$group_type_now" = "url-test" ] && echo selected )" \
    "$( [ "$group_type_now" = "fallback" ] && echo selected )" \
    "$( [ "$group_type_now" = "load-balance" ] && echo selected )" \
    "$(is_set "${prefix}_TYPE")"
  group_type_field select field "${prefix}_DEFAULT_SELECTED" "Default selected" "<a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#default-selected\" target=\"_blank\" rel=\"noopener\">default-selected</a>: что выбрано при первом старте. Пусто → наследует <code>GROUP_DEFAULT_SELECTED</code>." "" text ""
  group_type_field url-test field "${prefix}_TOLERANCE" "Tolerance" "<a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/url-test/#tolerance\" target=\"_blank\" rel=\"noopener\">Tolerance</a> в мс: насколько новый канал должен быть быстрее, чтобы группа переключилась. Пусто → наследует <code>GROUP_TOLERANCE</code>." "" number ""
  printf '<div class="type-dep" data-when-type="load-balance">'
  printf '<label class="field" data-env="%s_STRATEGY"><span><b>Strategy</b><em>%s_STRATEGY</em></span><select name="%s_STRATEGY" data-default=""><option value="" %s>— inherit GROUP_STRATEGY —</option><option value="round-robin" %s>round-robin</option><option value="consistent-hashing" %s>consistent-hashing</option><option value="sticky-sessions" %s>sticky-sessions</option></select><small><a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-groups/load-balance/#strategy" target="_blank" rel="noopener">Стратегия</a> распределения. Пусто → наследует <code>GROUP_STRATEGY</code>.</small><i>%s</i></label>' "$prefix" "$prefix" "$prefix" \
    "$( [ -z "$(env_default "${prefix}_STRATEGY" "")" ] && echo selected )" \
    "$( [ "$(env_default "${prefix}_STRATEGY" "")" = "round-robin" ] && echo selected )" \
    "$( [ "$(env_default "${prefix}_STRATEGY" "")" = "consistent-hashing" ] && echo selected )" \
    "$( [ "$(env_default "${prefix}_STRATEGY" "")" = "sticky-sessions" ] && echo selected )" \
    "$(is_set "${prefix}_STRATEGY")"
  printf '</div>\n'
  echo '    </div>'
  # Проверка доступности живёт в провайдерах, пока HEALTHCHECK_PROVIDER=true —
  # тогда url/expected-status/interval группы в конфиг не попадают вообще.
  hc_provider="$(env_default HEALTHCHECK_PROVIDER true)"
  hc_open="$(group_sec_open "${prefix}_URL" "${prefix}_URL_STATUS" "${prefix}_INTERVAL")"
  [ "$hc_provider" = "false" ] && hc_open=" open"
  cat <<EOF
    <details class="group-sub"$hc_open>
      <summary>Своя проверка доступности$(group_sec_count "${prefix}_URL" "${prefix}_URL_STATUS" "${prefix}_INTERVAL")</summary>
      <p class="group-sec-note">Сейчас <code>HEALTHCHECK_PROVIDER=$(printf '%s' "$hc_provider" | h)</code>. $( [ "$hc_provider" = "false" ] && printf 'Значения ниже попадают в конфиг группы.' || printf 'Проверка настраивается в прокси-провайдерах, и эти три поля в конфиг не пишутся — заполняйте их, только если переключите HEALTHCHECK_PROVIDER в false.' )</p>
      <div class="grid">
EOF
  field "${prefix}_URL" "URL" "URL <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#url\" target=\"_blank\" rel=\"noopener\">health-check</a> для этой группы. Пусто → наследует <code>GROUP_URL</code>." "" text ""
  field "${prefix}_URL_STATUS" "URL status" "Ожидаемый <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#expected-status\" target=\"_blank\" rel=\"noopener\">expected-status</a>. Пусто → наследует <code>GROUP_URL_STATUS</code>." "" number ""
  field "${prefix}_INTERVAL" "Interval" "<a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#interval\" target=\"_blank\" rel=\"noopener\">Интервал</a> проверки в секундах. Пусто → наследует <code>GROUP_INTERVAL</code>." "" number ""
  echo '      </div>'
  echo '    </details>'
  echo '  </section>'

  # --- 3. Маршрутизация (это секция rules, а не proxy-groups) ---
  rules_envs="${prefix}_GEOSITE ${prefix}_GEOIP ${prefix}_AS ${prefix}_DOMAIN ${prefix}_SUFFIX ${prefix}_KEYWORD ${prefix}_IPCIDR ${prefix}_SRCIPCIDR ${prefix}_DSCP ${prefix}_PRIORITY ${prefix}_DNS"
  cat <<EOF
  <details class="group-sec" data-sec="rules"$(group_sec_open $rules_envs)>
    <summary><b>Что направлять в эту группу</b>$(group_sec_count $rules_envs)</summary>
    <p class="group-sec-note">Это не настройки самой группы: из полей ниже контейнер собирает правила в секции <code>rules</code> и наборы <code>rule-providers</code>. Пусто — группа существует, но трафик в неё попадает только по правилам с других страниц.</p>
    <div class="grid">
EOF
  field "${prefix}_GEOSITE" "Geosite" "Имена GEOSITE через запятую. URL <code>.mrs</code> создаёт domain rule-set; <code>.yaml</code>/<code>.yml</code> — classical rule-set." "youtube,category-ru,https://example.com/domains.mrs" text ""
  field "${prefix}_GEOIP" "Geoip" "Имена GEOIP через запятую. URL <code>.mrs</code> создаёт ipcidr rule-set; <code>.yaml</code>/<code>.yml</code> — classical rule-set." "telegram,discord,https://example.com/ips.mrs" text ""
  field "${prefix}_AS" "ASN" "Правила <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/rules/\" target=\"_blank\" rel=\"noopener\">IP-ASN</a>: AS123,AS456." "AS15169" text ""
  field "${prefix}_DOMAIN" "Domain" "Правила <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/rules/\" target=\"_blank\" rel=\"noopener\">DOMAIN</a> через запятую." "example.com" text ""
  field "${prefix}_SUFFIX" "Suffix" "Правила <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/rules/\" target=\"_blank\" rel=\"noopener\">DOMAIN-SUFFIX</a> через запятую." "example.com" text ""
  field "${prefix}_KEYWORD" "Keyword" "Правила <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/rules/\" target=\"_blank\" rel=\"noopener\">DOMAIN-KEYWORD</a> через запятую." "google" text ""
  field "${prefix}_IPCIDR" "IP CIDR" "Правила <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/rules/\" target=\"_blank\" rel=\"noopener\">IP-CIDR</a> через запятую." "1.1.1.0/24" text ""
  field "${prefix}_SRCIPCIDR" "Source CIDR" "Правила <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/rules/\" target=\"_blank\" rel=\"noopener\">SRC-IP-CIDR</a> через запятую: направлять в группу по адресу клиента. В «Командах MikroTik» эти адреса уйдут в address-list <code>MihomoProxyRoS_src</code> (имя списка роутера + <code>_src</code>), и mangle отправит в контейнер весь их TCP и UDP, кроме локальных подсетей, мультикаста и broadcast: их выше отдельными правилами принимает accept." "192.168.88.0/24" text ""
  field "${prefix}_DSCP" "DSCP" "Правило <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/rules/\" target=\"_blank\" rel=\"noopener\">DSCP</a> для отдельного входа." "" number ""
  field "${prefix}_PRIORITY" "Priority" "Порядок в секции rules: чем меньше число, тем выше правила этой группы." "" number ""
  field "${prefix}_DNS" "DNS policy" "DNS resolver для rule-set этой группы." "https://dns.google/dns-query" text ""
  echo '    </div>'
  echo '  </details>'

  # --- 4. Дополнительно ---
  extra_envs="${prefix}_EXCLUDE_TYPE ${prefix}_ICON ${prefix}_HIDDEN"
  cat <<EOF
  <details class="group-sec" data-sec="extra"$(group_sec_open $extra_envs)>
    <summary><b>Дополнительно</b>$(group_sec_count $extra_envs)</summary>
    <div class="grid">
EOF
  printf '<label class="field field-validated" data-env="%s_EXCLUDE_TYPE" data-validate="exclude_type"><span><b>Exclude type</b><em>%s_EXCLUDE_TYPE</em></span><input type="text" name="%s_EXCLUDE_TYPE" value="%s" placeholder="vmess|direct" data-default=""><small><a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-groups/#exclude-type" target="_blank" rel="noopener">exclude-type</a> — исключить прокси указанных типов, разделитель <code>|</code>. <a class="doc-link" href="https://github.com/MetaCubeX/mihomo/blob/Alpha/constant/adapters.go" target="_blank" rel="noopener">Adapter Type</a>, регистр не важен. Пример: <code>vmess|direct</code>.</small><i>%s</i></label>\n' "$prefix" "$prefix" "$prefix" "$(env_attr "${prefix}_EXCLUDE_TYPE" "")" "$(is_set "${prefix}_EXCLUDE_TYPE")"
  field "${prefix}_ICON" "Icon" "URL <a class=\"doc-link\" href=\"https://wiki.metacubex.one/ru/config/proxy-groups/#icon\" target=\"_blank\" rel=\"noopener\">иконки</a> группы." "" text ""
  printf '<label class="field" data-env="%s_HIDDEN"><span><b>Hidden</b><em>%s_HIDDEN</em></span><select name="%s_HIDDEN" data-default=""><option value="" %s>— показать (default) —</option><option value="true" %s>true (скрыть из веб-панели)</option><option value="false" %s>false (показать)</option></select><small><a class="doc-link" href="https://wiki.metacubex.one/ru/config/proxy-groups/#hidden" target="_blank" rel="noopener">hidden</a> — скрыть или показать группу в веб-панели mihomo.</small><i>%s</i></label>\n' "$prefix" "$prefix" "$prefix" \
    "$( [ -z "$(env_default "${prefix}_HIDDEN" "")" ] && echo selected )" \
    "$( [ "$(env_default "${prefix}_HIDDEN" "")" = "true" ] && echo selected )" \
    "$( [ "$(env_default "${prefix}_HIDDEN" "")" = "false" ] && echo selected )" \
    "$(is_set "${prefix}_HIDDEN")"
  echo '    </div>'
  echo '  </details>'
  echo '</article>'
}

known_providers_seed() {
  # Seed для JS-валидатора _USE / _PROXIES. Раньше сюда попадали только
  # серверные имена (AWG / proxies_mount), а LINK*/SUB_LINK*/SOCKS*/DPI имена
  # JS пытался достать из localStorage — но черновики этих ENV появляются
  # там только после первого визита пользователя на соответствующую страницу.
  # До этого валидатор ругался на «несуществующие» прокси. Теперь сервер
  # отдаёт полный список сразу.
  seed_awg=""
  if [ -d "$AWG_DIR" ]; then
    for f in "$AWG_DIR"/*.conf; do
      [ -f "$f" ] || continue
      name="$(basename "$f" .conf)"
      seed_awg="$seed_awg \"$(printf '%s' "$name" | h)\","
    done
  fi
  seed_mounted=""
  if [ -d "$PROXIES_DIR" ]; then
    for f in "$PROXIES_DIR"/*.yaml "$PROXIES_DIR"/*.yml; do
      [ -f "$f" ] || continue
      name="$(basename "$f")"
      name="${name%.yaml}"; name="${name%.yml}"
      seed_mounted="$seed_mounted \"$(printf '%s' "$name" | h)\","
    done
  fi
  # Interface DIRECT-providers: entrypoint enumerates up'ed ethernet ifaces
  # (см. entrypoint.sh "all interfaces") и пишет $RUNTIME_DIR/$iface.yaml с
  # `type: direct, interface-name: $iface`. Имя провайдера = имя интерфейса.
  # Без этого блока валидатор _USE ругался на ether-провайдеры как на
  # несуществующие.
  for iface in $(ip -o link show up 2>/dev/null | awk -F': ' '/link\/ether/ {gsub(/@.*$/,"",$2); if($2!="lo") print $2}'); do
    [ -n "$iface" ] || continue
    # entrypoint скипает интерфейс без kernel-route — yaml-провайдер не создаётся.
    route_line="$(ip route list dev "$iface" proto kernel scope link 2>/dev/null | head -n1)"
    [ -z "$route_line" ] && continue
    seed_mounted="$seed_mounted \"$(printf '%s' "$iface" | h)\","
  done
  seed_envs=""
  for prov in $(env | grep -E '^(LINK[0-9]*|SUB_LINK[0-9]+|SOCKS[0-9]+)=' | cut -d= -f1 | sort -V); do
    seed_envs="$seed_envs \"$(printf '%s' "$prov" | h)\","
  done
  # DPI имена: BYEDPI[N], ZAPRET[N], ZAPRET2[N] — без _CMD/_PACKETS.
  for dpi_var in $(env | grep -E '^(BYEDPI|ZAPRET|ZAPRET2)_CMD[0-9]*=' | cut -d= -f1 | sort -V); do
    base="$(printf '%s' "$dpi_var" | sed 's/_CMD//')"
    seed_envs="$seed_envs \"$(printf '%s' "$base" | h)\","
  done
  printf '<script id="known-providers-seed" type="application/json">{"awg":[%s],"mounted":[%s],"envs":[%s]}</script>\n' \
    "${seed_awg%,}" "${seed_mounted%,}" "${seed_envs%,}"
}

groups_page() {
  section_start "Прокси-группы" "Группа слева, её настройки справа: состав, способ выбора канала и отдельно — что в неё направлять."
  known_providers_seed
  echo '<div class="groups-browser"><aside id="groupList" class="group-list">'
  echo '<button type="button" data-group="DEFAULT" onclick="switchGroupPane(this.dataset.group)"><b>DEFAULT</b><small>GROUP_*</small></button>'
  echo '<button type="button" data-group="GLOBAL" onclick="switchGroupPane(this.dataset.group)"><b>GLOBAL</b><small>GLOBAL_*</small></button>'
  echo '<button type="button" data-group="DNS" onclick="switchGroupPane(this.dataset.group)"><b>DNS</b><small>DNS_*</small></button>'
  group_seen=" DEFAULT GLOBAL DNS "
  for g in $(env_default GROUP "" | tr ',' ' '); do
    clean="$(printf '%s' "$g" | xargs)"
    [ -z "$clean" ] && continue
    case " $group_seen " in *" $clean "*) continue ;; esac
    group_seen="$group_seen $clean "
    envp="$(group_env_prefix "$clean")"
    printf '<button type="button" data-group="%s" onclick="switchGroupPane(this.dataset.group)"><b>%s</b><small>%s_*</small></button>\n' "$(printf '%s' "$clean" | h)" "$(printf '%s' "$clean" | h)" "$envp"
  done
  custom_rule_group_records | while IFS='|' read -r clean kind ref; do
    [ -z "$clean" ] && continue
    case " $group_seen " in *" $clean "*) continue ;; esac
    group_seen="$group_seen $clean "
    envp="$(group_env_prefix "$clean")"
    printf '<button type="button" data-group="%s" data-source="ruleset" onclick="switchGroupPane(this.dataset.group)"><b>%s</b><small>rule-set · %s_*</small></button>\n' "$(printf '%s' "$clean" | h)" "$(printf '%s' "$clean" | h)" "$envp"
  done
  echo '<button class="add-group-btn" type="button" onclick="openNewGroupModal()">Добавить группу</button>'
  echo '</aside><div id="groupPanes" class="group-panes">'
  default_group_block
  group_block GLOBAL "GLOBAL"
  group_block DNS "DNS"
  group_seen=" DEFAULT GLOBAL DNS "
  for g in $(env_default GROUP "" | tr ',' ' '); do
    clean="$(printf '%s' "$g" | xargs)"
    [ -z "$clean" ] && continue
    case " $group_seen " in *" $clean "*) continue ;; esac
    group_seen="$group_seen $clean "
    envp="$(group_env_prefix "$clean")"
    group_block "$envp" "$clean"
  done
  custom_rule_group_records | while IFS='|' read -r clean kind ref; do
    [ -z "$clean" ] && continue
    case " $group_seen " in *" $clean "*) continue ;; esac
    group_seen="$group_seen $clean "
    envp="$(group_env_prefix "$clean")"
    group_block "$envp" "$clean" ruleset "$kind" "$ref"
  done
  echo '</div></div>'
  # Единственный источник разметки панели группы: JS создаёт новые группы,
  # клонируя этот шаблон, поэтому созданная на лету панель не может разойтись
  # с той, что отрисовал сервер. Раньше та же разметка лежала второй копией в
  # ui.js и расходилась при каждой правке.
  printf '<template id="groupPaneTemplate">'
  group_block "__PREFIX__" "__NAME__"
  printf '</template>\n'
  # Мастер: пустая панель на два десятка полей ничего не подсказывает, поэтому
  # у новой группы сначала спрашиваем имя и сценарий. Ни один элемент внутри не
  # имеет name — иначе он уехал бы в сохраняемые env наравне с полями формы.
  cat <<'EOF'
<div class="modal" id="newGroupModal" hidden>
  <div class="modal-backdrop" onclick="closeNewGroupModal()"></div>
  <div class="modal-content">
    <header><b>Новая прокси-группа</b><button type="button" onclick="closeNewGroupModal()">Закрыть</button></header>
    <div class="modal-body">
      <label><span>Имя группы</span><input id="newGroupName" placeholder="YOUTUBE" autocomplete="off"></label>
      <p class="group-sec-note">Имя становится префиксом переменных: группа <code>YOUTUBE</code> настраивается через <code>YOUTUBE_USE</code>, <code>YOUTUBE_TYPE</code> и так далее.</p>
      <div class="group-kind-cards">
        <button type="button" class="group-kind-card on" data-type="select" aria-pressed="true" onclick="selectNewGroupKind(this)">
          <b>Выбирать вручную</b><span>Канал переключает человек в панели mihomo. Обычный выбор для основной группы.</span><em>select</em>
        </button>
        <button type="button" class="group-kind-card" data-type="url-test" aria-pressed="false" onclick="selectNewGroupKind(this)">
          <b>Самый быстрый</b><span>Группа сама проверяет каналы и берёт самый быстрый.</span><em>url-test</em>
        </button>
        <button type="button" class="group-kind-card" data-type="fallback" aria-pressed="false" onclick="selectNewGroupKind(this)">
          <b>Резерв при отказе</b><span>Работает первый живой канал по порядку списка.</span><em>fallback</em>
        </button>
        <button type="button" class="group-kind-card" data-type="load-balance" aria-pressed="false" onclick="selectNewGroupKind(this)">
          <b>Распределять нагрузку</b><span>Соединения раскидываются по каналам группы.</span><em>load-balance</em>
        </button>
      </div>
      <p class="modal-error" id="newGroupError"></p>
    </div>
    <footer class="modal-footer">
      <button type="button" onclick="closeNewGroupModal()">Отмена</button>
      <button type="button" class="primary" onclick="confirmNewGroup()">Создать группу</button>
    </footer>
  </div>
</div>
EOF
  section_end
}

# Карточка «Добавить сайт»: адрес, куда его пустить, кнопка. Стоит и на
# обзоре, и на странице правил. Ни одно поле карточки не имеет name —
# значения уезжают в env через черновик, а не через форму.
# Значения env, из которых собираются правила и группы, — на момент старта.
# Нужны везде, где стоит карточка «Добавить сайт»: без них на главной она не
# знала текущих GROUP и *_SUFFIX и собирала GROUP только из новой группы —
# командой envs/add поверх уже существующей переменной.
rules_env_snapshot() {
  RULES_ENV_SNAPSHOT_DONE=1
  echo '<textarea id="rulesPreviewEnv" hidden>'
  for name in $(env_names '^(GROUP|RULES[0-9]+|RULE_SET[0-9]+_BASE64|[A-Z0-9_]+_(PRIORITY|GEOSITE|GEOIP|AS|DOMAIN|SUFFIX|IPCIDR|KEYWORD|SRCIPCIDR|DSCP|USE))='); do
    printf '%s=%s\n' "$name" "$(env_raw "$name" | h)"
  done
  echo '</textarea>'
}

quick_site_card() {
  # $1=nohead — карточка стоит внутри секции со своим заголовком (обзор).
  if [ "${1:-}" = "nohead" ]; then
    printf '<div class="quick-site quick-site-nohead">\n'
  else
    printf '<div class="quick-site">\n'
  fi
  cat <<'EOF'
  <div class="quick-site-head">
    <b>Добавить сайт</b>
    <span>Вставьте адрес, выберите, через что его пускать, и нажмите «Добавить». Панель сама решит, в какую переменную это записать, и покажет решение заранее.</span>
  </div>
  <label class="quick-site-url"><span>Сайт или IP</span><input id="quickSiteUrl" placeholder="https://youtube.com, сайт.рф или 1.2.3.4" autocomplete="off" spellcheck="false"></label>
  <div class="chip-picker" id="quickSiteTargets"></div>
  <p class="quick-site-preview" id="quickSitePreview"></p>
  <div class="quick-site-actions">
    <button type="button" class="primary" id="quickSiteAdd" disabled>Добавить</button>
    <span class="quick-site-hint">Это черновик, как и любые правки в панели: на роутер он попадёт командами из «Команды MikroTik».</span>
  </div>
  <div class="quick-site-done" id="quickSiteDone"></div>
  <div class="quick-site-recent" id="quickSiteRecent" hidden></div>
  <details class="quick-site-ros">
    <summary>Имена на роутере для команд DNS: <span id="quickSiteRosSummary">MihomoProxyRoS</span></summary>
    <p class="quick-site-hint">Вместе с env панель генерирует <code>/ip dns static</code> (FWD) для доменов и <code>/ip firewall address-list</code> для IP групп. По умолчанию имена как в раскатке; если у вас свои — укажите их, они запомнятся.</p>
    <div class="quick-site-ros-fields">
      <label><span>forward-to (FWD)</span><input id="quickSiteFwd" placeholder="MihomoProxyRoS" autocomplete="off" spellcheck="false"></label>
      <label><span>address-list</span><input id="quickSiteAddrList" placeholder="MihomoProxyRoS" autocomplete="off" spellcheck="false"></label>
    </div>
  </details>
</div>
EOF
}

rules_page() {
  known_providers_seed
  section_start "Правила и сайты" "Сверху — быстрое добавление сайта или IP. Ниже итоговый порядок правил: собранные из групп только показываются, свои строки RULESxx правятся прямо в списке."
  # Частый сценарий «пустить один сайт через такой-то прокси» раньше требовал
  # знать, в какую env писать и каким типом правила. Ни одно поле карточки не
  # имеет name: значения уезжают в env через черновики, а не через форму.
  quick_site_card
  rules_env_snapshot
  echo '<textarea id="rulesPreviewMounts" hidden>'
  if [ -d "$RULE_SET_DIR" ]; then
    for f in "$RULE_SET_DIR"/*; do
      [ -f "$f" ] || continue
      raw="$(basename "$f")"
      sanitize_rule_group_name "${raw%.*}" | h
      printf '\n'
    done
  fi
  echo '</textarea>'
  echo '<div class="subhead"><div><b>Свои правила RULESxx</b><small>Правила из групп, наборов и маунтов показаны в итоговом списке ниже и правятся там, откуда пришли.</small></div><button type="button" onclick="addPreviewRule()">Добавить RULES</button></div><div id="rules" class="rows" data-empty="Своих правил нет. Сайт или IP проще добавить карточкой выше, строку RULES — кнопкой «Добавить RULES».">'
  for name in $(env_names '^RULES[0-9]+='); do
    idx="$(printf '%s' "$name" | sed 's/RULES//')"
    val="$(env_attr "$name" "")"
    cat <<EOF
<div class="env-row rule-row" data-index="$idx"><label><span>$name</span><input name="$name" value="$val" placeholder="DOMAIN,example.com,GLOBAL"></label><button type="button" onclick="removeEnvRow(this)">Удалить</button></div>
EOF
  done
  echo '</div>'
  echo '<div class="subhead"><b>Итоговый rules из YAML</b></div>'
  echo '<div id="finalRulesPreview" class="final-rules"><div class="empty">Предпросмотр собирается в браузере из env и черновика.</div></div>'
  section_end
}

# Строка набора правил: на виду имя набора и кнопка «Изменить», а base64 —
# под спойлером. Раньше основным полем была сама base64-строка, которую руками
# всё равно никто не пишет.
rule_set_row_inner() {
  _rn="$1"
  _rv="$(env_raw "$_rn")"
  case "$_rv" in
    *"#"*) _rt="${_rv##*#}" ;;
    *) _rt="" ;;
  esac
  # В конфиг уходит имя, очищенное так же, как в entrypoint.
  _rt_eff="$(sanitize_rule_group_name "$_rt")"
  _rt_note=""
  if [ -n "$_rt" ] && [ "$_rt_eff" != "$_rt" ]; then
    _rt_note=" · в env: «$(printf '%s' "$_rt" | h)»"
    [ -n "$_rt_eff" ] || _rt_note="$_rt_note — будет пропущен"
  fi
  _rt="$_rt_eff"
  [ -n "$_rt" ] || _rt="без имени"
  _rs="$(printf '%s' "${_rv%%#*}" | wc -c | tr -d ' ')"
  cat <<EOF
  <div class="row-main">
    <div class="row-title">
      <b data-ruleset-title>$(printf '%s' "$_rt" | h)</b><small>$_rn · $_rs символов base64$_rt_note</small>
      <details class="row-extras row-extras-inline">
        <summary>base64</summary>
        <label><input name="$_rn" value="$(env_attr "$_rn" "")" placeholder="BASE64#name" aria-label="$_rn"><small>Содержимое набора в base64 и имя после <code>#</code>. Обычно не нужно: «Изменить» открывает правила текстом.</small></label>
      </details>
    </div>
    <div class="row-buttons">
      <button type="button" onclick="openRuleSetModal(this)">Изменить</button>
      <button type="button" class="row-remove" onclick="removeEnvRow(this)">Удалить</button>
    </div>
  </div>
EOF
}

rulesets_page() {
  printf '<template id="ruleSetRowTemplate">'
  rule_set_row_inner "__NAME__"
  printf '</template>\n'
  section_start "Наборы правил" "RULE_SET*: глобальные rule-set env и файлы из каталога rule_set_list."
  echo '<div class="subhead"><b>RULE_SET*_BASE64</b><button type="button" onclick="addRow('\''rulesets'\'', '\''RULE_SET'\'', true)">Добавить RULE_SET</button></div><div id="rulesets" class="rows">'
  for name in $(env_names '^RULE_SET[0-9]+_BASE64='); do
    idx="$(printf '%s' "$name" | sed 's/RULE_SET//; s/_BASE64//')"
    printf '<div class="env-row rule-row ruleset-row" data-index="%s">\n' "$idx"
    rule_set_row_inner "$name"
    printf '</div>\n'
  done
  echo '</div><div class="note-list"><div><b>RULE_SETxx_BASE64</b><span>Base64 rule-provider: значение декодируется entrypoint в rule-set файл. Используется вместе с <a class="doc-link" href="https://wiki.metacubex.one/ru/config/rule-providers/" target="_blank" rel="noopener">rule-providers</a> и <a class="doc-link" href="https://wiki.metacubex.one/ru/config/rules/" target="_blank" rel="noopener">RULE-SET</a> правилами.</span></div></div><div class="mounts" style="margin-top:24px; grid-template-columns:1fr"><article><b>RULE-SET Mounts</b><div class="mount-links rule-set-grid">'
  if [ -d "$RULE_SET_DIR" ]; then
    for f in "$RULE_SET_DIR"/*; do
      [ -f "$f" ] || continue
      base="$(basename "$f")"
      size="$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
      display="${base%.txt}"
      printf '<div class="mount-link rule-set-file" data-file="%s"><span>%s</span><small>%s bytes</small><div class="file-actions"><button type="button" onclick="editRuleSetFile(this)" title="Редактировать">&#9998;</button><button type="button" onclick="deleteRuleSetFile(this)" title="Удалить">&#10005;</button></div></div>\n' "$(printf '%s' "$base" | h)" "$(printf '%s' "$display" | h)" "$size"
    done
  else
    echo '<div class="empty">Каталог rule_set_list не смонтирован.</div>'
  fi
  echo '</div>'
  if [ -d "$RULE_SET_DIR" ]; then
    echo '<button type="button" class="ghost" style="margin-top:8px; width:100%" onclick="createRuleSetFile()">Новый файл</button>'
  fi
  echo '</article></div>'
  cat <<'EOF'
<div class="modal" id="fileEditModal" hidden>
  <div class="modal-backdrop" onclick="closeFileEditModal()"></div>
  <div class="modal-content">
    <header><b id="fileEditTitle">Файл</b><button type="button" onclick="closeFileEditModal()">&#10005;</button></header>
    <div class="modal-body">
      <label><span>Имя файла</span><input id="fileEditName" placeholder="new-rules" autocomplete="off"><small class="name-hint" id="fileEditNameHint" aria-live="polite"></small></label>
      <label><span>Содержимое</span><textarea id="fileEditPlain" rows="12" placeholder="DOMAIN,example.com&#10;DOMAIN-SUFFIX,example.org"></textarea></label>
    </div>
    <footer class="modal-footer">
      <button type="button" class="ghost" onclick="closeFileEditModal()">Отмена</button>
      <button type="button" class="primary" onclick="saveFileEditModal()">Сохранить</button>
    </footer>
  </div>
</div>
EOF
  section_end
}

yaml_page() {
  section_start "Просмотр YAML и подключенных файлов" "Показывает основной config.yaml и только файлы, которые участвуют в текущей сборке."
  echo '<div class="yaml-browser"><div class="file-list">'
  yaml_list="/tmp/mihomo-yaml-files.$$"
  active_yaml_files | awk '!seen[$0]++' > "$yaml_list"
  seen_files=""
  if [ ! -s "$yaml_list" ]; then
    echo '<div class="empty">Файлы еще не созданы. После старта entrypoint они появятся в /root/.config/mihomo.</div>'
  fi
  while IFS= read -r file; do
    [ -f "$file" ] || continue
    base="$(basename "$file")"
    case "$base" in *.txt) continue ;; esac
    case " $seen_files " in *" $base "*) continue ;; esac
    seen_files="$seen_files $base"
    size="$(wc -c < "$file" 2>/dev/null | tr -d ' ')"
    printf '<button type="button" data-name="%s" onclick="switchYaml(this.dataset.name)"><b>%s</b><small>%s bytes</small></button>\n' "$(printf '%s' "$base" | h)" "$(printf '%s' "$base" | h)" "$size"
  done < "$yaml_list"
  echo '</div><div class="yaml-view">'
  seen_files=""
  while IFS= read -r file; do
    [ -f "$file" ] || continue
    base="$(basename "$file")"
    case "$base" in *.txt) continue ;; esac
    case " $seen_files " in *" $base "*) continue ;; esac
    seen_files="$seen_files $base"
    cat <<EOF
<article class="yaml-file" data-name="$(printf '%s' "$base" | h)" hidden>
  <header><b>$(printf '%s' "$base" | h)</b><span>$(printf '%s' "$file" | h)</span><button class="copy-yaml" type="button" onclick="copyActiveYaml(this)">Скопировать</button></header>
  <pre tabindex="0" onclick="activeYamlPre=this; this.focus()">$(sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' "$file" 2>/dev/null)</pre>
</article>
EOF
  done < "$yaml_list"
  rm -f "$yaml_list"
  echo '</div></div>'
  section_end
}

listeners_page() {
  section_start "Входящие подключения" "Через какие порты контейнер принимает трафик и кто может пользоваться прокси по логину."
  cat <<'EOF'
<div class="note-list">
  <div><b>1080 · mixed</b><span>Обычный прокси для приложений: HTTP и SOCKS5 на одном порту. Именно к нему относятся логины ниже.</span></div>
  <div><b>12345 · redirect</b><span>Прозрачный перехват TCP. Сюда правила роутера заворачивают трафик локальной сети.</span></div>
  <div><b>12346 · tproxy</b><span>Прозрачный перехват TCP и UDP, используется при <code>TPROXY=true</code>.</span></div>
  <div><b>tun</b><span>Поднимается, когда <code>TPROXY=false</code>: UDP уходит через TUN-интерфейс.</span></div>
</div>
<div class="notice"><b>Порты фиксированы</b><span>Их задаёт entrypoint, переменных для них нет — менять нужно правила на самом роутере. На этой странице настраивается только доступ по логину к порту 1080.</span></div>
<div class="subhead"><b>Логины для порта 1080</b><button type="button" onclick="addRow('mixedUsers', 'MIXED_IN_USER', false)">Добавить пользователя</button></div>
EOF
  mixed_found=0
  echo '<div id="mixedUsers" class="rows mixed-users">'
  for name in $(env_names '^MIXED_IN_USER[0-9]*='); do
    value="$(env_raw "$name")"
    username=""
    password=""
    case "$value" in
      *"#"*)
        username="${value%%#*}"
        password="${value#*#}"
        ;;
    esac
    idx="$(printf '%s' "$name" | sed 's/MIXED_IN_USER//')"; [ -z "$idx" ] && idx=0
    cat <<EOF
<div class="env-row env-row-stack mixed-user-row" data-index="$idx" data-prefix="MIXED_IN_USER" data-max-index="99"><div class="mixed-user-fields"><label><span>Логин $(secret_btn "$name" "inline")</span><input class="mixed-user-name" value="$(env_masked "$name" || printf '%s' "$username" | h)" placeholder="username"></label><label><span>Пароль</span><input class="mixed-user-pass" type="password" value="$(env_masked "$name" || printf '%s' "$password" | h)" placeholder="password"></label></div><input type="hidden" name="$name" value="$(env_attr_masked "$name" "")" data-mixed-user-value$(secret_attrs "$name")><button type="button" onclick="removeEnvRow(this)">Удалить</button></div>
EOF
    mixed_found=1
  done
  echo '</div>'
  # Раньше здесь всегда рисовалась пустая пара логин/пароль, и выглядело это
  # так, будто её обязательно надо заполнить. Теперь пустое состояние честно
  # говорит, что происходит без пользователей.
  if [ "$mixed_found" -eq 0 ]; then
    cat <<'EOF'
<div class="empty-state">
  <b>Логинов нет — вход свободный</b>
  <span>Любой в локальной сети может пользоваться портом 1080 без пароля. Это нормально для домашней сети за роутером; добавьте пользователя, если порт доступен кому-то ещё.</span>
</div>
EOF
  fi
  cat <<'EOF'
<div class="note-list">
  <div><b>MIXED_IN_USERxx</b><span>Каждый пользователь хранится одной переменной в виде <code>логин#пароль</code>; здесь она разложена на два поля. Как только задан хотя бы один, entrypoint добавляет в listener <code>mixed-in</code> секцию <code>users</code>, и вход без пароля перестаёт работать.</span></div>
</div>
EOF
  section_end
}

tools_page() {
  section_start "Инструменты" "Конверторы и быстрые проверки для конфигов, подписок и строк прокси."
  cat <<'EOF'
<div class="tools-browser">
  <aside class="group-list tools-list" aria-label="Инструменты">
    <button type="button" class="active" data-tool-tab="authhash"><b>Пароль вебки</b><small>пароль → md5-хеш</small></button>
    <button type="button" data-tool-tab="b64enc"><b>Base64 encode</b><small>текст → base64</small></button>
    <button type="button" data-tool-tab="b64dec"><b>Base64 decode</b><small>base64 → текст</small></button>
    <button type="button" data-tool-tab="mrs"><b>MRS → текст</b><small>скачать и декомпилировать</small></button>
    <button type="button" data-tool-tab="regex"><b>Regex test</b><small>проверка строк</small></button>
    <button type="button" data-tool-tab="xray"><b>Xray outbounds</b><small>JSON → proxy URI</small></button>
    <button type="button" data-tool-tab="happ"><b>Happ crypto</b><small>crypt/crypt5 inspect</small></button>
    <button type="button" data-tool-tab="vanya"><b>Дядя Ваня ВПН</b><small>ssconf → config</small></button>
    <button type="button" data-tool-tab="http"><b>HTTP запрос</b><small>url + headers → ответ</small></button>
    <button type="button" data-tool-tab="x2m"><b>xray2mihomo</b><small>Xray sub → mihomo</small></button>
  </aside>
  <div class="tool-panes">
    <article class="tool-pane active" data-tool-pane="authhash">
      <div class="notice"><b>Пароль на веб-панель</b><span>Панель закрыта HTTP basic auth. Логин задаётся в <code>BASIC_AUTH_USER</code> (по умолчанию <code>admin</code>), пароль — <b>только хешем</b> в <code>BASIC_AUTH_HASH</code>. По умолчанию пароль <code>admin</code> — смените его.</span></div>
      <div class="tool-compact-grid cols2">
        <label class="field"><span><b>Логин</b><em>BASIC_AUTH_USER</em></span><input id="toolAuthUser" spellcheck="false" autocomplete="off" value="admin" placeholder="admin"></label>
        <label class="field"><span><b>Новый пароль</b><em>в env не попадёт, только хеш</em></span><input id="toolAuthPass" type="password" spellcheck="false" autocomplete="new-password" placeholder="придумайте пароль"></label>
      </div>
      <div class="bc-actions">
        <button type="button" class="primary" onclick="toolAuthHash()">Сгенерировать хеш</button>
        <button type="button" onclick="toolCopy('toolAuthHashOut', this)">Скопировать хеш</button>
        <button type="button" onclick="toolCopy('toolAuthCommands', this)">Скопировать команды</button>
        <span class="tool-status" id="toolAuthStatus"></span>
      </div>
      <label class="field field-wide"><span><b>Хеш</b><em>значение для BASIC_AUTH_HASH</em></span><textarea id="toolAuthHashOut" rows="2" readonly spellcheck="false" placeholder="$1$..."></textarea></label>
      <label class="field field-wide"><span><b>Команды RouterOS</b><em>добавить/обновить env и перезапустить контейнер</em></span><textarea id="toolAuthCommands" rows="8" readonly spellcheck="false"></textarea></label>
      <details class="bc-tier-info">
        <summary>Как это работает</summary>
        <div class="bc-tier-info-body">
          <p>Пароль уходит на <code>/cgi-bin/gen-hash</code> внутри контейнера, там <code>openssl passwd -1</code> считает md5-хеш формата <code>$1$соль$хеш</code>. Сам пароль нигде не сохраняется — ни в env, ни в черновике панели, ни в localStorage браузера.</p>
          <p>Хеш кладётся в env <code>BASIC_AUTH_HASH</code>, entrypoint пишет из него <code>/etc/httpd.conf</code> строкой <code>/:логин:хеш</code>, и busybox httpd закрывает весь сайт целиком — и страницы, и <code>/cgi-bin</code>.</p>
          <p>Забыли пароль — удалите env <code>BASIC_AUTH_HASH</code> и перезапустите контейнер: вернётся дефолтный <code>admin</code>/<code>admin</code>.</p>
        </div>
      </details>
    </article>
    <article class="tool-pane" data-tool-pane="b64enc" hidden>
      <div class="group-pane-head">
        <label class="field"><span><b>Исходный текст</b><em>UTF-8</em></span><textarea id="toolB64Plain" rows="12" spellcheck="false" placeholder="Любой текст"></textarea></label>
      </div>
      <div class="bc-actions">
        <button type="button" onclick="toolCopy('toolB64Encoded', this)">Скопировать</button>
      </div>
      <label class="field field-wide"><span><b>Base64</b><em>результат</em></span><textarea id="toolB64Encoded" rows="8" readonly spellcheck="false"></textarea></label>
    </article>
    <article class="tool-pane" data-tool-pane="b64dec" hidden>
      <div class="group-pane-head">
        <label class="field"><span><b>Base64</b><em>standard / URL-safe</em></span><textarea id="toolB64Input" rows="10" spellcheck="false" placeholder="SGVsbG8="></textarea></label>
      </div>
      <div class="bc-actions">
        <button type="button" onclick="toolCopy('toolB64Decoded', this)">Скопировать</button>
      </div>
      <label class="field field-wide"><span><b>Текст</b><em>UTF-8</em></span><textarea id="toolB64Decoded" rows="10" readonly spellcheck="false"></textarea></label>
      <div class="tool-status" id="toolB64DecodeStatus"></div>
    </article>
    <article class="tool-pane" data-tool-pane="mrs" hidden>
      <div class="notice"><b>Декомпиляция MRS</b><span>Файл скачивается во временную папку <code>/dev/shm</code>, Mihomo преобразует его в текст, затем оба файла удаляются. MRS поддерживает только типы <code>domain</code> и <code>ipcidr</code>; для mixed/classical YAML используйте исходный YAML.</span></div>
      <div class="tool-compact-grid cols2">
        <label class="field"><span><b>URL MRS</b><em>http:// или https://</em></span><input id="toolMrsUrl" spellcheck="false" placeholder="https://example.com/ruleset.mrs"></label>
        <label class="field"><span><b>Тип rule-set</b><em>должен совпадать с исходным MRS</em></span><select id="toolMrsBehavior"><option value="domain">domain</option><option value="ipcidr">ipcidr</option></select></label>
      </div>
      <div class="bc-actions">
        <button type="button" class="primary" onclick="toolMrsDecompile()">Декомпилировать</button>
        <button type="button" onclick="toolCopy('toolMrsResult', this)">Скопировать результат</button>
        <span class="tool-status" id="toolMrsStatus"></span>
      </div>
      <label class="field field-wide"><span><b>Текстовый rule-set</b><em>результат в памяти браузера</em></span><textarea id="toolMrsResult" rows="18" readonly spellcheck="false" placeholder="После декомпиляции здесь появятся правила."></textarea></label>
    </article>
    <article class="tool-pane" data-tool-pane="regex" hidden>
      <label class="field field-wide"><span><b>Regex</b><em>/pattern/flags или просто pattern</em></span><input id="toolRegexSource" spellcheck="false" placeholder="/^(https?:\/\/)?([a-z0-9-]+\.)*[a-z0-9-]+\.video(\/.*)?$/i"></label>
      <label class="field field-wide"><span><b>Строки для проверки</b><em>по одной в строке</em></span><textarea id="toolRegexText" rows="12" spellcheck="false" placeholder="Hong Kong 01&#10;Japan test&#10;RU direct"></textarea></label>
      <div class="tool-regex-rows" id="toolRegexRows"></div>
      <div class="tool-status" id="toolRegexStatus"></div>
    </article>
    <article class="tool-pane" data-tool-pane="xray" hidden>
      <details class="bc-tier-info">
        <summary>Пример вставки</summary>
        <div class="bc-tier-info-body">
          <p>Вставьте JSON целиком или объект с секцией <code>outbounds</code>. Конвертер берёт только <code>outbounds</code> и пробует собрать share-ссылки для поддерживаемых протоколов.</p>
          <pre><code>{
  "outbounds": [
    {
      "tag": "vless-reality",
      "protocol": "vless",
      "settings": {
        "vnext": [{
          "address": "example.com",
          "port": 443,
          "users": [{ "id": "UUID", "encryption": "none", "flow": "xtls-rprx-vision" }]
        }]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": { "serverName": "www.microsoft.com", "fingerprint": "chrome", "publicKey": "PUBLIC_KEY", "shortId": "SHORT_ID" }
      }
    }
  ]
}</code></pre>
        </div>
      </details>
      <label class="field field-wide"><span><b>Xray JSON</b><em>outbounds</em></span><textarea id="toolXrayJson" rows="18" spellcheck="false"></textarea></label>
      <div class="bc-actions">
        <button type="button" class="primary" onclick="toolXrayConvert()">Конвертировать</button>
        <button type="button" onclick="toolCopy('toolXrayLinks', this)">Скопировать все</button>
        <span class="tool-status" id="toolXrayStatus"></span>
      </div>
      <textarea id="toolXrayLinks" class="tool-hidden-copy" readonly spellcheck="false"></textarea>
      <div class="tool-link-list" id="toolXrayCards"></div>
      <label class="field field-wide"><span><b>Диагностика</b><em>пропущенные outbounds и замечания</em></span><textarea id="toolXrayDiag" rows="8" readonly spellcheck="false"></textarea></label>
    </article>
    <article class="tool-pane" data-tool-pane="happ" hidden>
      <label class="field field-wide"><span><b>Happ link</b><em>happ://crypt, crypt2, crypt3, crypt4, crypt5</em></span><textarea id="toolHappInput" rows="8" spellcheck="false" placeholder="happ://crypt5/..."></textarea></label>
      <div class="bc-actions">
        <button type="button" onclick="toolCopy('toolHappResult', this)">Скопировать результат</button>
      </div>
      <label class="field field-wide"><span><b>Результат</b><em>URL подписки после decrypt</em></span><textarea id="toolHappResult" rows="8" readonly spellcheck="false"></textarea></label>
      <div class="tool-status" id="toolHappStatus"></div>
    </article>
    <article class="tool-pane" data-tool-pane="vanya" hidden>
      <div class="notice"><b>Ключ — в SUB_LINK</b><span>Сам <code>ssconf://</code> кладите в <code>SUB_LINKxx</code>: контейнер будет получать конфиг заново по интервалу подписки, и смена сервера или ключей у сервиса подхватится сама. Ссылки ниже — снимок на сейчас: в <code>LINKxx</code> они работают, пока сервис их не сменит.</span></div>
      <label class="field field-wide"><span><b>UUID или ssconf://</b><em>чистый UUID соберётся в ssconf автоматически</em></span><textarea id="toolVanyaInput" rows="7" spellcheck="false" placeholder="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx&#10;ssconf://домен/vanya/UUID"></textarea></label>
      <div class="tool-compact-grid">
        <label class="field"><span><b>Домен по умолчанию</b><em>для чистого UUID</em></span><input id="toolVanyaDomain" spellcheck="false" value="berezochka.ru" placeholder="berezochka.ru"></label>
      </div>
      <div class="bc-actions">
        <button type="button" onclick="toolVanyaFetch()">Запросить config</button>
        <button type="button" onclick="toolCopy('toolVanyaSs', this)">Скопировать ссылки</button>
        <button type="button" onclick="toolCopy('toolVanyaYaml', this)">Скопировать YAML</button>
      </div>
      <label class="field field-wide"><span><b>Ссылки</b><em>ss://, vless:// и другие, основной узел первым; можно класть в LINK</em></span><textarea id="toolVanyaSs" rows="4" readonly spellcheck="false"></textarea></label>
      <label class="field field-wide"><span><b>mihomo YAML</b><em>proxy entry</em></span><textarea id="toolVanyaYaml" rows="9" readonly spellcheck="false"></textarea></label>
      <details class="bc-tier-info">
        <summary>Сведения и сырой ответ</summary>
        <div class="bc-tier-info-body">
          <label class="field field-wide"><span><b>Endpoint</b><em>куда ходит приложение</em></span><input id="toolVanyaEndpoint" readonly spellcheck="false"></label>
          <label class="field field-wide"><span><b>Сведения</b><em>token и live status</em></span><textarea id="toolVanyaDiag" rows="5" readonly spellcheck="false"></textarea></label>
          <label class="field field-wide"><span><b>JSON config</b><em>как отдал backend</em></span><textarea id="toolVanyaResponse" rows="8" readonly spellcheck="false"></textarea></label>
        </div>
      </details>
      <div class="tool-status" id="toolVanyaStatus"></div>
    </article>
    <article class="tool-pane" data-tool-pane="http" hidden>
      <label class="field field-wide"><span><b>URL</b><em>http:// или https://</em></span><textarea id="toolHttpUrl" rows="2" spellcheck="false" placeholder="https://example.com/api/config"></textarea></label>
      <div class="tool-compact-grid">
        <label class="field"><span><b>Метод</b><em>GET или POST</em></span><select id="toolHttpMethod"><option>GET</option><option>POST</option></select></label>
      </div>
      <div class="field field-wide">
        <div class="headers-editor" data-http-headers data-wired="true">
          <span>Заголовки</span>
          <input type="hidden" id="toolHttpHeaders">
          <div class="headers-rows"></div>
          <button type="button" class="headers-add">Добавить header</button>
        </div>
      </div>
      <label class="field field-wide"><span><b>Тело запроса</b><em>для POST</em></span><textarea id="toolHttpBody" rows="4" spellcheck="false" placeholder="{ }"></textarea></label>
      <div class="bc-actions">
        <button type="button" onclick="toolHttpFetch()">Запросить</button>
        <button type="button" onclick="toolCopy('toolHttpResult', this)">Скопировать ответ</button>
      </div>
      <label class="field field-wide"><span><b>Ответ</b><em>JSON автоформат, иначе как есть</em></span><textarea id="toolHttpResult" rows="14" readonly spellcheck="false"></textarea></label>
      <div class="tool-status" id="toolHttpStatus"></div>
    </article>
    <article class="tool-pane" data-tool-pane="x2m" hidden>
      <label class="field field-wide"><span><b>Endpoint</b><em>локально: http://127.0.0.1:81/cgi-bin/xray2mihomo-sub</em></span><input id="toolX2mEndpoint" spellcheck="false" value="http://127.0.0.1:81/cgi-bin/xray2mihomo-sub"></label>
      <label class="field field-wide"><span><b>URL подписки</b><em>Xray JSON sub (sub/url/target)</em></span><textarea id="toolX2mSub" rows="2" spellcheck="false" placeholder="https://provider.example/sub/path"></textarea></label>
      <label class="field field-wide"><span><b>Готовая ссылка</b><em>для mihomo provider url или проверки</em></span><textarea id="toolX2mLink" rows="3" readonly spellcheck="false"></textarea></label>
      <div class="notice"><b>Готовую ссылку можно класть в <code>SUB_LINK</code></b><span>Порт <code>81</code> — служебный слушатель внутри контейнера: только <code>127.0.0.1</code>, без пароля, и в нём лежит ровно один этот конвертер. Его качает сам mihomo по <code>interval</code>, поэтому basic auth панели (порт <code>80</code>) ему не мешает. Из LAN порт 81 недоступен. Выключается через <code>WEB_API_PORT=0</code>.<br>Кнопка «Запросить» ниже к порту 81 не ходит: браузеру loopback контейнера не виден, поэтому предпросмотр идёт через панель на порту 80 с вашими кредами. Результат тот же — CGI один и тот же.</span></div>
      <div class="tool-compact-grid cols2">
        <label class="field"><span><b>Формат</b><em>uri / mihomo yaml / base64</em></span><select id="toolX2mFormat"><option value="uri">URI строки</option><option value="yaml">mihomo YAML</option><option value="base64">base64</option></select></label>
        <label class="field"><span><b>DNS/fetch</b><em>openssl резолв как в DPI (для локального endpoint)</em></span><select id="toolX2mResolve"><option value="openssl">openssl</option><option value="wget">wget</option></select></label>
      </div>
      <div class="notice notice-warn">
        <b>Подписка работает «только в Happ или INCY»? Нужны заголовки — все</b>
        <span>Такие провайдеры отдают подписку, только если запрос выглядит как от их приложения. Одного <code>User-Agent</code> обычно мало: сервер сверяет весь набор — <code>User-Agent</code>, <code>x-hwid</code> (идентификатор устройства), <code>x-device-os</code>, <code>x-ver-os</code>, <code>x-device-model</code> и другие. Заполните строки ниже <b>1 в 1 как их шлёт ваш телефон</b>, все до одной. Если в логе mihomo <code>pull error: 422</code> (или 401/403), сервер не признал клиента — заголовков не хватает или они не совпадают.</span>
        <span><b>Как узнать, что шлёт телефон.</b> Откройте <a class="doc-link" href="https://webhook.site/" target="_blank" rel="noopener">webhook.site</a> — он сразу выдаст уникальный адрес. Добавьте этот адрес в Happ как подписку и обновите её. На странице webhook.site появится запрос: перепишите из него заголовки сюда, кроме служебных (<code>Host</code>, <code>Connection</code>, <code>Accept-Encoding</code>, <code>Content-Length</code>). Адрес webhook.site никому не отдавайте — по нему виден ваш <code>x-hwid</code>.</span>
        <span><b>Порядок важен:</b> заголовки зашиваются прямо в «Готовую ссылку», поэтому сначала заполните их и только потом копируйте ссылку в <code>SUB_LINK</code>. Ссылка, скопированная раньше, уйдёт без заголовков.</span>
      </div>
      <div class="field field-wide">
        <div class="headers-editor" data-x2m-headers data-wired="true">
          <span>Заголовки <em>уходят апстриму как HTTP headers и зашиваются в готовую ссылку</em></span>
          <input type="hidden" id="toolX2mHeaders">
          <div class="headers-rows"></div>
          <button type="button" class="headers-add">Добавить header</button>
        </div>
      </div>
      <div class="bc-actions">
        <button type="button" onclick="toolX2mFetch()">Запросить</button>
        <button type="button" onclick="toolCopy('toolX2mLink', this)">Скопировать ссылку</button>
        <button type="button" onclick="toolCopy('toolX2mResult', this)">Скопировать ответ</button>
      </div>
      <label class="field field-wide"><span><b>Ответ</b><em>результат конвертера как есть</em></span><textarea id="toolX2mResult" rows="14" readonly spellcheck="false"></textarea></label>
      <div class="tool-status" id="toolX2mStatus"></div>
    </article>
      </div>
</div>
EOF
  section_end
}

header
case "$page" in
  overview) overview_page ;;
  core) core_page ;;
  providers) providers_page ;;
  listeners) listeners_page ;;
  dpi) dpi_page ;;
  groups) groups_page ;;
  rules) rules_page ;;
  rulesets) rulesets_page ;;
  yaml) yaml_page ;;
  tools) tools_page ;;
  *) overview_page ;;
esac
footer
