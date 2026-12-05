#!/bin/sh
# Обновление ядра из панели (/upgrade) берёт бинарники с релизов
# mihomo-proxy-ros, а не MetaCubeX: стабильные — с latest, альфы — с тега
# alpha. Репозиторий меняет UPDATE_REPO (по умолчанию
# Medium1992/mihomo-proxy-ros).
#
# Запуск из корня исходников mihomo: sh apply.sh.
set -eu
repo=${UPDATE_REPO:-Medium1992/mihomo-proxy-ros}
target=component/updater/update_core.go

one() { # anchor name
  n=$(grep -Fc "$1" "$target" || true)
  [ "$n" = "1" ] || { echo "updater: anchor $2 found $n times in $target, expected 1" >&2; exit 1; }
}
one 'baseReleaseURL    = "https://github.com/MetaCubeX/mihomo/releases/latest/download/"' baseRelease
one 'versionReleaseURL = "https://github.com/MetaCubeX/mihomo/releases/latest/download/version.txt"' versionRelease
one 'baseAlphaURL    = "https://github.com/MetaCubeX/mihomo/releases/download/Prerelease-Alpha/"' baseAlpha
one 'versionAlphaURL = "https://github.com/MetaCubeX/mihomo/releases/download/Prerelease-Alpha/version.txt"' versionAlpha

sed -i \
  -e "s|baseReleaseURL    = \"https://github.com/MetaCubeX/mihomo/releases/latest/download/\"|baseReleaseURL    = \"https://github.com/$repo/releases/latest/download/\"|" \
  -e "s|versionReleaseURL = \"https://github.com/MetaCubeX/mihomo/releases/latest/download/version.txt\"|versionReleaseURL = \"https://github.com/$repo/releases/latest/download/version.txt\"|" \
  -e "s|baseAlphaURL    = \"https://github.com/MetaCubeX/mihomo/releases/download/Prerelease-Alpha/\"|baseAlphaURL    = \"https://github.com/$repo/releases/download/alpha/\"|" \
  -e "s|versionAlphaURL = \"https://github.com/MetaCubeX/mihomo/releases/download/Prerelease-Alpha/version.txt\"|versionAlphaURL = \"https://github.com/$repo/releases/download/alpha/version.txt\"|" \
  "$target"

for url in "$repo/releases/latest/download/\"" "$repo/releases/latest/download/version.txt" \
           "$repo/releases/download/alpha/\"" "$repo/releases/download/alpha/version.txt"; do
  grep -Fq "$url" "$target" || { echo "updater: $url did not apply ($target)" >&2; exit 1; }
done
echo "Updater: releases of $repo"
