#!/bin/sh
# Кладёт патчи mihomo-proxy-ros на исходники MetaCubeX/mihomo в порядке
# сборки. Его зовут Dockerfile-release и test_all.sh, поэтому порядок и
# выключатели живут в одном месте.
#
# Запуск из корня исходников mihomo: sh apply_all.sh. Выключатели — те же
# аргументы, что у Dockerfile-release, через окружение:
#   MIHOMO_CUSTOM_PATCHES=0  без патчей ядра (ниже — всё, кроме utls и h2_scratch);
#   FAKEIP_SRC_RULES=0       без fakeip_src;
#   XHTTP_DIAL=0             без склейки dial'ов XHTTP;
#   UDP_ROUTES=0             маршрут UDP-сокета по первому пакету, как у апстрима;
#   UTLS_OVERRIDE_COMMIT=    (пусто) uTLS из go.mod; иначе MetaCubeX/utls на этом
#                            коммите плюс core_patches/utls, в UTLS_DIR (/utls);
#   H2_SCRATCH_KB=           (пусто) буфер HTTP/2 как у апстрима;
#   UPDATE_REPO              откуда панель берёт обновления ядра.
set -eu
dir=$(cd "$(dirname "$0")" && pwd)
: "${MIHOMO_CUSTOM_PATCHES:=1}" "${FAKEIP_SRC_RULES:=1}" "${XHTTP_DIAL:=1}" "${UDP_ROUTES:=1}"
: "${UTLS_DIR:=/utls}"

if [ "$MIHOMO_CUSTOM_PATCHES" = "1" ]; then
  sh "$dir/updater/apply.sh"
  sh "$dir/restart_fd/apply.sh"
  sh "$dir/provider_skip/apply.sh"
  sh "$dir/version_banner/apply.sh"
  sh "$dir/reality_version/apply.sh"
  sh "$dir/url_test/apply.sh"
  if [ "$FAKEIP_SRC_RULES" = "1" ]; then sh "$dir/fakeip_src/apply.sh"; else echo "fakeip_src: off"; fi
  if [ "$XHTTP_DIAL" = "1" ]; then sh "$dir/xhttp_dial/apply.sh"; else echo "XHTTP dial coalescing: off"; fi
  if [ "$UDP_ROUTES" = "1" ]; then sh "$dir/udp_routes/apply.sh"; else echo "UDP routes: as upstream"; fi
  sh "$dir/udp_nat/apply.sh"
else
  echo "mihomo-proxy-ros core patches: off"
fi

if [ -n "${UTLS_OVERRIDE_COMMIT:-}" ]; then
  git init -q "$UTLS_DIR"
  git -C "$UTLS_DIR" fetch -q --depth=1 "${UTLS_GIT:-https://github.com/MetaCubeX/utls.git}" "$UTLS_OVERRIDE_COMMIT"
  git -C "$UTLS_DIR" checkout -q FETCH_HEAD
  grep -Fqx 'module github.com/metacubex/utls' "$UTLS_DIR/go.mod" \
    || { echo "unexpected module path in $UTLS_DIR/go.mod" >&2; exit 1; }
  (cd "$UTLS_DIR" && sh "$dir/utls/apply.sh")
  go mod edit -replace github.com/metacubex/utls="$UTLS_DIR"
  go list -m github.com/metacubex/utls | grep -Fq "=> $UTLS_DIR" \
    || { echo "utls override did not apply" >&2; exit 1; }
  echo "utls: MetaCubeX $(git -C "$UTLS_DIR" rev-parse --short HEAD) + core_patches/utls"
else
  echo "utls: as in go.mod"
fi

if [ -n "${H2_SCRATCH_KB:-}" ]; then
  sh "$dir/h2_scratch/apply.sh" "$H2_SCRATCH_KB"
else
  echo "HTTP/2 scratch buffer: as upstream"
fi
