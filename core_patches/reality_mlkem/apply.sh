#!/bin/sh
# REALITY предлагает серверу X25519MLKEM768, если в узле не сказано
# support-x25519mlkem768: false.
#
# Апстрим без явного true вырезает этот ключ из hello браузера: старые серверы
# REALITY с ним не справлялись. С сентября 2026 (XTLS/REALITY 8cdf7bf9) сервер
# Xray, наоборот, отвергает hello без него как устаревший и отдаёт чужой сайт,
# и узел, в котором строки нет, молча не работает.
#
# Запуск из корня исходников mihomo: sh apply.sh.
set -eu
dir=$(dirname "$0")
target=adapter/outbound/reality.go
one() { # anchor
  n=$(grep -Fc "$1" "$target" || true)
  [ "$n" = "1" ] || { echo "reality_mlkem: \"$1\" found $n times in $target, expected 1" >&2; exit 1; }
}
field='SupportX25519MLKEM768 bool `proxy:"support-x25519mlkem768,omitempty"`'
set='config.SupportX25519MLKEM768 = o.SupportX25519MLKEM768'
one "$field"
one "$set"
sed -i \
  -e 's#^\(\t*\)SupportX25519MLKEM768 bool `proxy:"support-x25519mlkem768,omitempty"`$#&\n\1// X25519MLKEM768 is the same key again: nil where the node has none, and\n\1// then it is on (mihomo-proxy-ros core_patches/reality_mlkem).\n\1X25519MLKEM768 *bool `proxy:"support-x25519mlkem768,omitempty"`#' \
  -e 's#config\.SupportX25519MLKEM768 = o\.SupportX25519MLKEM768$#config.SupportX25519MLKEM768 = o.SupportX25519MLKEM768 || o.X25519MLKEM768 == nil#' "$target"
one 'X25519MLKEM768 *bool `proxy:"support-x25519mlkem768,omitempty"`'
one "$set || o.X25519MLKEM768 == nil"
cp "$dir"/reality_mlkem_test.go adapter/outbound/
echo "REALITY: X25519MLKEM768 is offered unless the node says false"
