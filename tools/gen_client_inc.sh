#!/bin/sh
# Regenera src/wd_clientfiles.inc a partir de client/ (rodar apos editar o cliente web).
# Uso: tools/gen_client_inc.sh [caminho/do/data2inc]
set -e
cd "$(dirname "$0")/.."
D2I="${1:-$(command -v data2inc || echo /home/fabiolg/fpclaz/Ffix_Lfix/fpc/bin/x86_64-linux/data2inc)}"
OUT=src/wd_clientfiles.inc
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
: > "$TMP/all.inc"
for spec in "index.html:WDC_INDEX_HTML" "webdesktop.js:WDC_WEBDESKTOP_JS" "fzstd.js:WDC_FZSTD_JS"; do
  f=${spec%%:*}; c=${spec##*:}
  "$D2I" -b -a "client/$f" "$TMP/$c.inc" "$c" >/dev/null
  cat "$TMP/$c.inc" >> "$TMP/all.inc"
done
{
  echo "{ GERADO por tools/gen_client_inc.sh - nao editar. Fonte: client/ }"
  cat "$TMP/all.inc"
} > "$OUT"
echo "gerado $OUT"
