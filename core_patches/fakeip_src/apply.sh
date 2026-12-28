#!/bin/sh
# SRC-IP-CIDR в dns.fake-ip-filter: выбранным клиентам локальной сети ядро
# отдаёт настоящие IP вместо fake-ip. Апстрим эту возможность не принял
# (MetaCubeX/mihomo#2894, отказ принципиальный). Почти весь код — в трёх
# наших файлах, в файлах апстрима меняются ровно три строки: чем меньше
# якорей, тем реже патч ломается после рефакторингов ядра.
#
# Запуск из корня исходников mihomo: sh apply.sh.
set -eu
dir=$(dirname "$0")
# Ровно одно вхождение якоря: если апстрим заведёт второй такой вызов, мы
# пропатчим один путь и молча забудем второй.
one() { # anchor file name
  n=$(grep -Fc "$1" "$2" || true)
  [ "$n" = "1" ] || { echo "fakeip_src: anchor $3 found $n times in $2, expected 1" >&2; exit 1; }
}
one 's.service.ServeMsg(context.Background(), r)' dns/server.go serveMsg
one 'if skipper.ShouldSkipped(host) {' dns/middleware.go shouldSkip
one 'parsed.RuleType() != C.MATCH {' config/config.go fakeIPRule
cp "$dir"/context_dns_srcip.go  context/dns_srcip.go
cp "$dir"/fakeip_skipper_src.go component/fakeip/skipper_src.go
cp "$dir"/dns_srcip_patch.go    dns/srcip_patch.go
cp "$dir"/fakeip_src_config_test.go config/
cp "$dir"/fakeip_src_dns_test.go    dns/
sed -i 's|s.service.ServeMsg(context.Background(), r)|s.service.ServeMsg(ctxWithSrc(w), r)|' dns/server.go
sed -i 's|if skipper.ShouldSkipped(host) {|if shouldSkippedCtx(ctx, skipper, host) {|' dns/middleware.go
sed -i 's|parsed.RuleType() != C.MATCH {|parsed.RuleType() != C.MATCH \&\& parsed.RuleType() != C.SrcIPCIDR {|' config/config.go
chk() { grep -Fq "$2" "$3" || { echo "fakeip_src: $1 did not apply ($3)" >&2; exit 1; }; }
chk serveMsg   'ServeMsg(ctxWithSrc(w), r)'            dns/server.go
chk shouldSkip 'shouldSkippedCtx(ctx, skipper, host)'  dns/middleware.go
chk fakeIPRule 'parsed.RuleType() != C.SrcIPCIDR'      config/config.go
echo "fakeip_src: SRC-IP-CIDR in fake-ip-filter"
