#!/usr/bin/env bash
# Orchestration only: ship each downloaded file into a staging table, byte for
# byte (base64 is lossless transport), then run build.sql, which does all the
# parsing and cleaning in SQL.
set -euo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
# Prefer a workshop-local .env, else the one at the repo root.
ENV="$D/../.env"; [ -f "$ENV" ] || ENV="$D/../../.env"
set -a; . "$ENV"; set +a
: > "$D/raw/filings.tsv"; : > "$D/raw/sub.tsv"
while IFS=$'\t' read -r cik acc; do
  f="$D/raw/filings/$acc.txt"; [ -s "$f" ] || continue
  printf '%s\t%s\t%s\n' "$acc" "$cik" "$(base64 -i "$f" | tr -d '\n')" >> "$D/raw/filings.tsv"
done < "$D/raw/list.tsv"
for f in "$D"/raw/sub/*.json; do
  printf '%s\t%s\n' "$(basename "$f" .json | sed 's/^0*//')" "$(base64 -i "$f" | tr -d '\n')" >> "$D/raw/sub.tsv"
done
cd "$D/raw"
psql -X -v ON_ERROR_STOP=1 -q -f "$D/build.sql"
