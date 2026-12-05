#!/bin/sh
# Баннер версии (mihomo -v и лог запуска) называет сборку по
# constant.MihomoName, который задаёт -ldflags: "mihomo-proxy-ros Meta ...".
#
# Запуск из корня исходников mihomo: sh apply.sh.
set -eu
target=main.go
one() { # anchor name
  n=$(grep -Fc "$1" "$target" || true)
  [ "$n" = "1" ] || { echo "version_banner: anchor $2 found $n times in $target, expected 1" >&2; exit 1; }
}
one '"Mihomo Meta %s %s %s with %s %s' banner
one 'C.Version, runtime.GOOS' bannerArgs
sed -i 's|"Mihomo Meta %s %s %s with %s %s|"%s Meta %s %s %s with %s %s|' "$target"
sed -i 's|C.Version, runtime.GOOS|C.MihomoName, C.Version, runtime.GOOS|' "$target"
grep -Fq '"%s Meta %s %s %s with %s %s' "$target" && grep -Fq 'C.MihomoName, C.Version, runtime.GOOS' "$target" \
  || { echo "version_banner: did not apply ($target)" >&2; exit 1; }
echo "Version banner: named by MihomoName"
