#!/bin/sh
# Общий CSRF-guard для CGI, которые что-то меняют или ходят наружу.
# Подключение: . /www/cgi-bin/_guard.sh   (после вывода заголовков)
#
# Заголовок Origin busybox httpd в CGI НЕ пробрасывает — список экспортируемых
# заголовков в нём фиксированный (Host, Referer, Cookie, User-Agent, Auth...).
# Поэтому опираемся на Referer: наши страницы отдаются с
# `Referrer-Policy: same-origin`, значит свои же запросы Referer несут всегда,
# а сторонний сайт при cross-site POST его либо не пришлёт, либо пришлёт чужой
# хост. Оба случая режутся.
#
# Отключить проверку (например, чтобы дёргать API из скриптов):
#   /container/envs/add ... key="WEB_CSRF" value="off"

csrf_ok() {
  [ "${WEB_CSRF:-on}" = "off" ] && return 0
  _ref="${HTTP_REFERER:-}"
  _host="${HTTP_HOST:-}"
  [ -n "$_ref" ] || return 1
  [ -n "$_host" ] || return 1
  _rest="${_ref#*://}"
  _refhost="${_rest%%/*}"
  [ "$_refhost" = "$_host" ]
}

# Печатает готовый JSON-отказ и выходит. Заголовки должны быть уже выведены.
csrf_guard_json() {
  csrf_ok && return 0
  printf '{"ok":false,"error":"cross-origin request blocked"}\n'
  exit 0
}

# То же самое для text/plain-эндпоинтов.
csrf_guard_text() {
  csrf_ok && return 0
  echo "Error: cross-origin request blocked"
  exit 1
}

# --- SSRF ---
# http-fetch / xray2mihomo-sub ходят по URL, который пришёл из браузера.
# Без фильтра через них достаётся всё, что видно изнутри контейнера:
# mihomo API на 127.0.0.1:9090, соседи по LAN, metadata-сервисы облаков.
# Разрешить приватные адреса (например, подписка на своём же NAS):
#   /container/envs/add ... key="ALLOW_PRIVATE_FETCH" value="true"
host_is_private() {
  [ "${ALLOW_PRIVATE_FETCH:-false}" = "true" ] && return 1
  _h=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  _h="${_h%.}"
  case "$_h" in
    ''|localhost|localhost.*|*.localhost) return 0 ;;
    # из IPv6 — только глобальные адреса, 2000::/3
    \[[23][0-9a-f][0-9a-f][0-9a-f]:*) return 1 ;;
    \[*) return 0 ;;
  esac
  # Только литеральные IP: имена не резолвим (лишний DNS-запрос на каждый
  # вызов и всё равно гонка TOCTOU). Публичные имена, ведущие в приватную
  # сеть, отсекает уже сам факт basic auth на панели.
  # Имя не кончается числом, адрес — всегда. Одно число, восьмеричную и
  # шестнадцатеричную запись wget тоже понимает как IPv4, честным ссылкам они
  # не нужны.
  case "${_h##*.}" in
    0x*) return 0 ;;
    *[!0-9]*) return 1 ;;
  esac
  IFS='.' read -r _a _b _c _d _e <<EOF
$_h
EOF
  [ -z "$_e" ] || return 0
  for _n in "$_a" "$_b" "$_c" "$_d"; do
    case "$_n" in ''|*[!0-9]*|0?*|????*) return 0 ;; esac
    [ "$_n" -le 255 ] || return 0
  done
  case "$_a.$_b" in
    0.*|10.*|127.*|169.254|192.168) return 0 ;;
    172.*) [ "$_b" -ge 16 ] && [ "$_b" -le 31 ] && return 0 ;;
  esac
  return 1
}

# Достаёт host (без порта) из http(s)-URL.
url_host() {
  _rest="${1#*://}"
  # сначала конец адреса, потом логин: в http://127.0.0.1?x@8.8.8.8 хост — первый
  _rest="${_rest%%[/?#\\]*}"
  _rest="${_rest##*@}"
  case "$_rest" in
    \[*\]*) printf '%s' "${_rest%%]*}]" ;;
    *) printf '%s' "${_rest%%:*}" ;;
  esac
}

# Вёл ли ответ куда-нибудь внутрь: $1 — файл с заголовками всех переходов, от
# `wget -S` или `curl -D`. Запретить редиректы busybox wget не умеет, поэтому
# содержимое такого ответа не отдаём.
redirected_private() {
  [ -s "$1" ] || return 1
  while IFS= read -r _to; do
    [ -n "$_to" ] && host_is_private "$(url_host "$_to")" && return 0
  done <<EOF
$(tr -d '\r' < "$1" | sed -n 's/^[[:space:]]*[Ll][Oo][Cc][Aa][Tt][Ii][Oo][Nn]:[[:space:]]*//p' | sed -n 's#^//#http://#; /^[Hh][Tt][Tt][Pp]/p')
EOF
  return 1
}
