#!/bin/sh
# Кладёт патчи на MetaCubeX/mihomo так же, как Dockerfile-release
# (apply_all.sh), и гоняет их тесты. Вызывает CI до сборки: патч, который не
# лёг или не прошёл тесты, останавливает релиз; альфа без склейки dial'ов
# проверяется с XHTTP_DIAL=0.
#
#   REF=v1.19.34 sh core_patches/test_all.sh Dockerfile-release
#
# Нужны git и Go той версии, что в сборке (golang:<go>-alpine). Исходники
# кладутся в SRC (по умолчанию /src), UTLS_DIR (/utls) и MHTTP_DIR (/mhttp),
# которых ещё нет: скрипт рассчитан на одноразовый контейнер. MIHOMO_GIT и
# UTLS_GIT меняют адреса клонов, например на локальные. Выключатели — как у
# apply_all.sh; UTLS_OVERRIDE_COMMIT и H2_SCRATCH_KB по умолчанию берутся из
# Dockerfile-release.
set -eu
dir=$(cd "$(dirname "$0")" && pwd)
dockerfile=${1:?path to Dockerfile-release}
: "${REF:?REF is the mihomo tag or commit}"
arg() { sed -n "s/^ARG $1=//p" "$dockerfile"; }
: "${UTLS_OVERRIDE_COMMIT=$(arg UTLS_OVERRIDE_COMMIT)}" "${H2_SCRATCH_KB=$(arg H2_SCRATCH_KB)}"
export UTLS_OVERRIDE_COMMIT H2_SCRATCH_KB

SRC=${SRC:-/src}
git clone -q "${MIHOMO_GIT:-https://github.com/MetaCubeX/mihomo.git}" "$SRC"
cd "$SRC"
git fetch -q --tags origin
git checkout -q --detach "$REF"
export GOTOOLCHAIN=local CGO_ENABLED=0

sh "$dir/apply_all.sh"

# Тест, которого не выбирает ни один run ниже, не запускался бы никогда.
runs=$(sed -n "s/^run [0-9]*m '\([A-Za-z|]*\)'.*$/\1/p" "$dir/test_all.sh" | paste -sd'|' -)
missed=$(grep -rhoE '^func Test[A-Za-z0-9_]+' "$dir" | sed 's/^func //' | sort -u | grep -Ev "$runs" || true)
[ -z "$missed" ] || { echo "tests that no run below selects: $missed" >&2; exit 1; }

# С выключенным патчем его пакетов в дереве нет.
present() { for p in "$@"; do [ ! -d "${p%/...}" ] || echo "$p"; done; }
run() { # timeout tests package...
  limit=$1 tests=$2; shift 2
  go test $short -count=1 -timeout "$limit" -run "$tests" $(present "$@")
}
short=

go build ./...
go vet $(present . ./adapter/ ./adapter/outbound/ ./adapter/provider/ ./common/net/ ./common/replay/ \
  ./component/fakeip/ ./component/tls/ ./component/udpnat/ ./component/updater/ ./config/ ./context/ ./dns/ \
  ./hub/route/ ./listener/inbound/ ./transport/anytls/... ./transport/gun/ ./transport/vless/... \
  ./transport/xhttp/ ./tunnel/)
run 2m 'ProviderSkips' ./adapter/provider/
run 2m 'FakeIPSrc' ./config/ ./dns/
run 2m 'URLTestUnifiedDelay' ./adapter/
run 2m 'RealityMLKEM' ./adapter/outbound/
run 2m 'RestartClosesFiles' ./hub/route/
run 5m 'UDPRoutes|UDPNat' ./tunnel/ ./component/udpnat/ ./adapter/outbound/
short=-short
run 10m 'CoalesceDials|BoundedDial|GuardedDial' ./transport/xhttp/
short=
run 5m 'Replay|BrokenTunnels|StaleTicket' ./common/replay/ ./common/net/ ./transport/xhttp/ ./transport/gun/ ./transport/vless/encryption/ ./listener/inbound/
run 2m 'UTLSConn|XHTTPPing' ./component/tls/ ./adapter/outbound/
run 2m 'VisionRecords' ./transport/vless/vision/
run 2m 'BodyCredit|IdleTimer' ./transport/xhttp/
# Без -race эти тесты видят только целость данных: детектору нужен cgo, а в
# golang:alpine его нет. С детектором — go test -race на машине разработчика.
run 2m 'DataRaces' ./transport/vless/vision/ ./transport/anytls/session/
echo "all core patches apply and pass on $REF"
