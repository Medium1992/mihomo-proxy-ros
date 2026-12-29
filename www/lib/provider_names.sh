#!/bin/sh
# Имена провайдеров из смонтированных файлов — одни для entrypoint.sh и панели.
#   . /www/lib/provider_names.sh; provider_names > table
#
# Строка таблицы: тип, имя провайдера, имя файла, через табуляцию. Типы — как у
# list-files: proxy, awg, trusttunnel, openvpn. Имя — имя файла без расширения,
# где пробелы, запятые, кавычки и косые черты заменены на "_": список
# провайдеров разделён пробелами, *_USE — запятыми, а в конфиге это ключ YAML.
# Занятое имя получает номер. Заняты прежде всего имена, которые конфиг даёт сам:
# LINK*, SUB_LINK*, SOCKS*, DPI, интерфейсы, REJECT и config — его файл лежал бы
# на месте config.yaml. Файл, чьё имя менять не надо, получает его раньше того,
# чьё приходится.

provider_names_reserved() {
  printf 'REJECT\nREJECT-DROP\nconfig\n'
  env | sed -n -e 's/^\(LINK[0-9]*\)=.*/\1/p' -e 's/^\(SUB_LINK[0-9][0-9]*\)=.*/\1/p' -e 's/^\(SOCKS[0-9][0-9]*\)=.*/\1/p' \
    -e 's/^\(BYEDPI\|ZAPRET\|ZAPRET2\)_CMD0*=.*/\1/p' -e 's/^\(BYEDPI\|ZAPRET\|ZAPRET2\)_CMD\([0-9][0-9]*\)=.*/\1_\2/p'
  ip -o link show up 2>/dev/null | awk -F': ' '/link\/ether/ {gsub(/@.*$/,"",$2); if($2!="lo") print $2}'
}

provider_names_files() {
  local dir="${CONFIG_DIR:-/root/.config/mihomo}" f
  for f in "$dir"/proxies_mount/*.yaml "$dir"/proxies_mount/*.yml; do [ ! -f "$f" ] || printf 'proxy\t%s\n' "${f##*/}"; done
  for f in "$dir"/awg/*.conf; do [ ! -f "$f" ] || printf 'awg\t%s\n' "${f##*/}"; done
  for f in "$dir"/trusttunnel/*.toml; do [ ! -f "$f" ] || printf 'trusttunnel\t%s\n' "${f##*/}"; done
  for f in "$dir"/openvpn/*.ovpn "$dir"/openvpn/*.conf; do [ ! -f "$f" ] || printf 'openvpn\t%s\n' "${f##*/}"; done
}

provider_names() {
  { provider_names_reserved; echo; provider_names_files; } | LC_ALL=C awk -F'\t' '
    !files && $0 == "" { files = 1; next }
    !files { taken[$0] = 1; next }
    {
      n++; type[n] = $1; file[n] = substr($0, length($1) + 2)
      stem = file[n]; sub(/\.[^.]*$/, "", stem)
      name = stem; gsub(/[ \t\r,"\047\\\/]/, "_", name)
      if (index("[]{}*&!%@`#|>", substr(name, 1, 1))) name = "_" substr(name, 2)
      want[n] = name; same[n] = (name == stem)
    }
    END {
      for (pass = 1; pass >= 0; pass--)
        for (i = 1; i <= n; i++) {
          if (same[i] != pass) continue
          name = want[i]
          for (k = 2; name in taken; k++) name = want[i] "_" k
          taken[name] = 1; got[i] = name
        }
      for (i = 1; i <= n; i++) printf "%s\t%s\t%s\n", type[i], got[i], file[i]
    }'
}

# provider_name_in TABLE TYPE FILE — имя из готовой таблицы.
provider_name_in() {
  PN_TYPE="$2" PN_FILE="$3" awk -F'\t' '$1 == ENVIRON["PN_TYPE"] && substr($0, length($1) + length($2) + 3) == ENVIRON["PN_FILE"] { print $2; exit }' "$1"
}

# Имена из таблицы на stdin через запятую, строками JSON. «<» экранируется, чтобы
# имя не закрыло <script>, в который его печатают.
provider_names_json() {
  LC_ALL=C awk -F'\t' '
    BEGIN { for (i = 1; i < 32; i++) ctrl[sprintf("%c", i)] = sprintf("\\u%04x", i) }
    {
      s = $2; gsub(/"/, "\\\"", s); gsub(/</, "\\u003c", s) # черт в именах нет
      for (c in ctrl) gsub(c, ctrl[c], s)
      printf "%s\"%s\"", (NR > 1 ? "," : ""), s
    }'
}
