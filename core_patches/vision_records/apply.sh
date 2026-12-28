#!/bin/sh
# Vision переходит на прямую передачу только на границе внутренней TLS-записи,
# XTLS/Xray-core#7452 (3f47266d, v26.12.22). Апстрим mihomo переходит на первой
# же записи данных, даже если она пришла не целиком: начало уходило внутри
# внешнего TLS, остаток — голым с середины записи, и поток снаружи переставал
# быть похож на TLS. Теперь записи считаются через границы write'ов, паддинг
# кончается на последней целой, хвост идёт после перехода. В отличие от Xray,
# write с ChangeCipherSpec перехода не даёт: Finished клиента остаётся в
# паддинге вместе с первым запросом, как и было в mihomo.
#
# Код — в transport/vless/vision/records.go; в conn.go меняются поле
# writeRecords и цикл WriteBuffer. Запуск из корня исходников mihomo.
set -eu
dir=$(dirname "$0")
f=transport/vless/vision/conn.go
one() { # anchor name
  n=$(grep -Fc "$1" "$f" || true)
  [ "$n" = "1" ] || { echo "vision_records: anchor $2 found $n times in $f, expected 1" >&2; exit 1; }
}
one '	writeOnceUserUUID          []byte' field
one '		buffers := vc.ReshapeBuffer(buffer)' reshape
one 'if vc.isTLS && buffer.Len() > 6 && bytes.Equal(tlsApplicationDataStart, buffer.To(3)) {' switch
one '				buf.ReleaseMulti(buffers[i:]) // release unwritten buffers' release
one '				//time.Sleep(5 * time.Millisecond)' loopEnd
cp "$dir"/records*.go transport/vless/vision/
sed -i \
  -e 's|^\twriteOnceUserUUID          \[\]byte$|&\n\t// writeRecords: where the inner TLS records stand, see records.go.\n\twriteRecords innerRecords|' \
  -e 's|^\t\tbuffers := vc.ReshapeBuffer(buffer)$|\t\tends, rest := vc.splitRecords(buffer)\n&|' \
  -e 's|if vc.isTLS && buffer.Len() > 6 && bytes.Equal(tlsApplicationDataStart, buffer.To(3)) {|if ends \&\& i < len(buffers)-1 {\n\t\t\t\t\t// the padding goes on to the end of the record\n\t\t\t\t} else if ends {|' \
  -e 's|^\t\t\t\tbuf.ReleaseMulti(buffers\[i:\]) // release unwritten buffers$|&\n\t\t\t\tif rest != nil {\n\t\t\t\t\trest.Release()\n\t\t\t\t}|' \
  "$f"
# Хвост после перехода — сразу за циклом: первый «return err» после него.
sed -i '/\/\/time.Sleep(5 \* time.Millisecond)$/,/^\t\treturn err$/s|^\t\treturn err$|\t\tif rest != nil {\n\t\t\treturn vc.ExtendedWriter.WriteBuffer(rest)\n\t\t}\n&|' "$f"
for s in 'writeRecords innerRecords' 'ends, rest := vc.splitRecords(buffer)' '} else if ends {' 'rest.Release()' 'return vc.ExtendedWriter.WriteBuffer(rest)'; do
  one "$s" "result: $s"
done
echo "Vision: the padding ends on a whole inner record"
