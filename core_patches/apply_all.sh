#!/bin/sh
# Кладёт патчи mihomo-proxy-ros на исходники MetaCubeX/mihomo в порядке
# сборки. Его зовут Dockerfile-release и test_all.sh, поэтому порядок и
# выключатели живут в одном месте.
#
# Запуск из корня исходников mihomo: sh apply_all.sh. Выключатели — те же
# аргументы, что у Dockerfile-release, через окружение:
#   MIHOMO_CUSTOM_PATCHES=0  без патчей ядра (ниже — всё, кроме utls и h2_lib);
#   FAKEIP_SRC_RULES=0       без fakeip_src;
#   XHTTP_DIAL=0             без склейки dial'ов XHTTP;
#   UDP_ROUTES=0             маршрут UDP-сокета по первому пакету, как у апстрима;
#   UTLS_CONN=0, VISION_RECORDS=0, VLESS_TICKET=0, BROKEN_TUNNELS=0
#                            без одноимённого патча;
#   UTLS_OVERRIDE_COMMIT=    (пусто) uTLS из go.mod, и без utls_conn; иначе
#                            MetaCubeX/utls на этом коммите плюс core_patches/utls,
#                            в UTLS_DIR (/utls);
#   H2_SCRATCH_KB=           (пусто) буфер HTTP/2 как у апстрима;
#   MHTTP_DIR                куда кладётся копия metacubex/http (/mhttp);
#   UPDATE_REPO              откуда панель берёт обновления ядра.
set -eu
dir=$(cd "$(dirname "$0")" && pwd)
: "${MIHOMO_CUSTOM_PATCHES:=1}" "${UTLS_OVERRIDE_COMMIT=}" "${UTLS_DIR:=/utls}" "${MHTTP_DIR:=/mhttp}"

patch() { sh "$dir/$1/apply.sh"; }
# Патч с выключателем: имя и значение переменной.
option() { if [ "$2" = "1" ]; then patch "$1"; else echo "$1: off"; fi; }

if [ "$MIHOMO_CUSTOM_PATCHES" = "1" ]; then
  patch updater
  patch restart_fd
  patch provider_skip
  patch version_banner
  patch reality_version
  patch url_test
  option fakeip_src "${FAKEIP_SRC_RULES:-1}"
  option xhttp_dial "${XHTTP_DIAL:-1}"
  option udp_routes "${UDP_ROUTES:-1}"
  patch udp_nat
else
  echo "mihomo-proxy-ros core patches: off"
fi

if [ -n "$UTLS_OVERRIDE_COMMIT" ]; then
  git init -q "$UTLS_DIR"
  git -C "$UTLS_DIR" fetch -q --depth=1 "${UTLS_GIT:-https://github.com/MetaCubeX/utls.git}" "$UTLS_OVERRIDE_COMMIT"
  git -C "$UTLS_DIR" checkout -q FETCH_HEAD
  grep -Fqx 'module github.com/metacubex/utls' "$UTLS_DIR/go.mod" \
    || { echo "unexpected module path in $UTLS_DIR/go.mod" >&2; exit 1; }
  (cd "$UTLS_DIR" && patch utls)
  go mod edit -replace github.com/metacubex/utls="$UTLS_DIR"
  go list -m github.com/metacubex/utls | grep -Fq "=> $UTLS_DIR" \
    || { echo "utls override did not apply" >&2; exit 1; }
  echo "utls: MetaCubeX $(git -C "$UTLS_DIR" rev-parse --short HEAD) + core_patches/utls"
else
  echo "utls: as in go.mod"
fi

if [ "$MIHOMO_CUSTOM_PATCHES" = "1" ]; then
  if [ -n "$UTLS_OVERRIDE_COMMIT" ]; then # ему нужен uTLS из core_patches/utls
    option utls_conn "${UTLS_CONN:-1}"
  else
    echo "utls_conn: off"
  fi
  option vision_records "${VISION_RECORDS:-1}"
  patch data_races
  patch reality_mlkem
  option vless_ticket "${VLESS_TICKET:-1}"
  option broken_tunnels "${BROKEN_TUNNELS:-1}"
fi
sh "$dir/h2_lib/apply.sh" "$MHTTP_DIR" # H2_SCRATCH_KB
