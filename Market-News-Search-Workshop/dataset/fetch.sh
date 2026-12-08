#!/usr/bin/env bash
# Orchestration only: download EDGAR files as-is. No parsing or cleaning here.
# SEC's archive needs a contact in the User-Agent: set SEC_USER_AGENT before running.
set -euo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
UA="${SEC_USER_AGENT:?set SEC_USER_AGENT to a name and contact email}"
FROM=2026-07-01; TO=2026-09-30
TICKERS="AAPL MSFT NVDA AMZN GOOGL META TSLA AVGO ORCL CRM AMD INTC JPM BAC GS MS WFC C V MA UNH JNJ PFE LLY MRK ABBV XOM CVX COP WMT COST HD NKE MCD KO PEP BA CAT GE NFLX"
mkdir -p "$D/raw/sub" "$D/raw/filings"
get() { curl -sf --retry 3 -A "$UA" -o "$2" "$1"; sleep 0.2; }

[ -s "$D/raw/company_tickers.json" ] || get https://www.sec.gov/files/company_tickers.json "$D/raw/company_tickers.json"
: > "$D/raw/list.tsv"
for t in $TICKERS; do
  cik=$(jq -r --arg t "$t" '.[] | select(.ticker==$t) | .cik_str' "$D/raw/company_tickers.json")
  [ -n "$cik" ] || { echo "no CIK for $t" >&2; continue; }
  c10=$(printf '%010d' "$cik")
  [ -s "$D/raw/sub/$c10.json" ] || get "https://data.sec.gov/submissions/CIK$c10.json" "$D/raw/sub/$c10.json"
  # choose which filings to download: 8-K and 8-K/A filed in the window
  jq -r --arg f $FROM --arg to $TO --arg cik "$cik" '.filings.recent | [.form,.accessionNumber,.filingDate] | transpose[]
        | select((.[0]=="8-K" or .[0]=="8-K/A") and .[2] >= $f and .[2] <= $to) | [$cik, .[1]] | @tsv' \
     "$D/raw/sub/$c10.json" >> "$D/raw/list.tsv"
done
echo "$(wc -l < "$D/raw/list.tsv") filings to download"
while IFS=$'\t' read -r cik acc; do
  f="$D/raw/filings/$acc.txt"
  [ -s "$f" ] || get "https://www.sec.gov/Archives/edgar/data/$cik/${acc//-/}/$acc.txt" "$f" || echo "failed $acc" >&2
done < "$D/raw/list.tsv"
ls "$D/raw/filings" | wc -l; du -sh "$D/raw/filings"
