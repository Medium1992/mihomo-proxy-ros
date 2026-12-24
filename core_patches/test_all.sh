#!/bin/sh
# Кладёт патчи на MetaCubeX/mihomo так же, как Dockerfile-release
# (apply_all.sh), и гоняет их тесты. Вызывает CI до сборки: патч, который не
# лёг или не прошёл тесты, останавливает релиз; альфа без склейки dial'ов
# проверяется с XHTTP_DIAL=0.
#
#   REF=v1.19.34 sh core_patches/test_all.sh Dockerfile-release
#
# Нужны git и Go той версии, что в сборке (golang:<go>-alpine). Исходники
# кладутся в SRC (/src), uTLS в UTLS_DIR (/utls), metacubex/http в MHTTP_DIR
# (/mhttp): скрипт рассчитан на одноразовый контейнер. MIHOMO_GIT и UTLS_GIT
# меняют адреса клонов, например на локальные. Выключатели — как у
# apply_all.sh; UTLS_OVERRIDE_COMMIT и H2_SCRATCH_KB по умолчанию берутся из
# Dockerfile-release.
set -eu
dir=$(cd "$(dirname "$0")" && pwd)
dockerfile=$(cd "$(dirname "${1:?path to Dockerfile-release}")" && pwd)/$(basename "$1")
: "${REF:?REF is the mihomo tag or commit}"
arg() { sed -n "s/^ARG $1=//p" "$dockerfile"; }
: "${UTLS_OVERRIDE_COMMIT=$(arg UTLS_OVERRIDE_COMMIT)}"
: "${H2_SCRATCH_KB=$(arg H2_SCRATCH_KB)}"
export UTLS_OVERRIDE_COMMIT H2_SCRATCH_KB

SRC=${SRC:-/src}
git clone -q "${MIHOMO_GIT:-https://github.com/MetaCubeX/mihomo.git}" "$SRC"
cd "$SRC"
git fetch -q --tags origin
git checkout -q --detach "$REF"
export GOTOOLCHAIN=local CGO_ENABLED=0

sh "$dir/apply_all.sh"

go vet ./transport/xhttp/ ./adapter/ ./adapter/outbound/ ./adapter/provider/ ./hub/route/ ./component/tls/ \
  ./component/updater/ ./dns/ ./component/fakeip/ ./config/ .
go build ./...
if [ "${MIHOMO_CUSTOM_PATCHES:-1}" = "1" ]; then
  go test -count=1 -timeout 2m -run 'URLTestUnifiedDelay' ./adapter/
  go test -count=1 -timeout 2m -run 'RestartClosesFiles' ./hub/route/
  go vet ./tunnel/ ./component/udpnat/
  go test -count=1 -timeout 5m -run 'UDPRoutes|UDPNat' ./tunnel/ ./component/udpnat/ ./adapter/outbound/
fi
if [ "${XHTTP_DIAL:-1}" = "1" ] && [ "${MIHOMO_CUSTOM_PATCHES:-1}" = "1" ]; then
  go test -short -count=1 -timeout 10m -run 'CoalesceDials|BoundedDial|GuardedDial' ./transport/xhttp/
fi
echo "all core patches apply and pass on $REF"
