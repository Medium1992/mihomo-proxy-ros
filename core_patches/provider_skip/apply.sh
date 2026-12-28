#!/bin/sh
# Прокси-провайдер пропускает запись подписки, которая не разбирается, с
# предупреждением в лог, вместо того чтобы отбросить всю подписку: одна
# битая строка от панели не оставляет группу без серверов.
#
# Запуск из корня исходников mihomo: sh apply.sh.
set -eu
target=adapter/provider/provider.go
anchor='return nil, fmt.Errorf("proxy %d error: %w", idx, err)'

n=$(grep -Fc "$anchor" "$target" || true)
[ "$n" -ge 1 ] || { echo "provider_skip: anchor not found in $target" >&2; exit 1; }
grep -Fq '"github.com/metacubex/mihomo/log"' "$target" \
  || sed -i '/^import (/a\	"github.com/metacubex/mihomo/log"' "$target"
sed -i 's@return nil, fmt.Errorf("proxy %d error: %w", idx, err)@name, _ := mapping["name"].(string)\n\t\t\tlog.Warnln("[Provider %s] skip invalid proxy (idx=%d, name=%q): %v", pdName, idx, name, err)\n\t\t\tcontinue@g' "$target"

grep -Fq '"github.com/metacubex/mihomo/log"' "$target" && grep -Fq 'skip invalid proxy' "$target" \
  && ! grep -Fq "$anchor" "$target" \
  || { echo "provider_skip: did not apply ($target)" >&2; exit 1; }
cp "$(dirname "$0")/provider_skip_test.go" adapter/provider/
echo "Provider: invalid proxies skipped"
