#!/bin/sh
# Перезапуск ядра из дашборда (POST /restart и обновление ядра) — это exec в том
# же процессе. /dev/net/tun открыт без O_CLOEXEC, а TUN из listeners: при
# остановке не закрывается, поэтому его дескриптор переживал exec: устройство
# Meta оставалось занятым, новое ядро получало "device or resource busy", и UDP
# пропадал до перезапуска контейнера. Перед exec всё, кроме stdin, stdout и
# stderr, помечается на закрытие.
#
# Запуск из корня исходников mihomo: sh apply.sh.
set -eu
dir=$(cd "$(dirname "$0")" && pwd)
target=hub/route/restart.go
anchor='	err = syscall.Exec(execPath, os.Args, os.Environ())'

[ "$(grep -Fxc "$anchor" "$target" || true)" = 1 ] || { echo "restart_fd: anchor not found in $target" >&2; exit 1; }
cp "$dir/restart_fd_linux.go" "$dir/restart_fd_other.go" "$dir/restart_fd_linux_test.go" hub/route/
sed -i 's@^	err = syscall.Exec(execPath, os.Args, os.Environ())$@	closeFilesOnExec()\n&@' "$target"

[ "$(grep -Fxc '	closeFilesOnExec()' "$target" || true)" = 1 ] || { echo "restart_fd: did not apply ($target)" >&2; exit 1; }
echo "Restart: descriptors stay out of the new core"
