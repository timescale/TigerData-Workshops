# How the Market News Search data files are made

Maintainers only. Attendees download the published files and never run
anything in this directory.

The workshop loads two files:

| File | Rows | What it holds |
|---|---|---|
| `sec-8k-2026q3-passages-nomic768.csv.gz` | 724 | Passages of 103 8-K filings, with their embeddings |
| `sec-8k-2026q3-queries-nomic768.csv.gz` | 8 | The workshop's fixed queries, with their embeddings |

Both are built in a scratch database from SEC EDGAR, in five steps. The
parsing and splitting are SQL. Python computes only the embeddings, because
SQL can't run the model.

| Step | File | Result |
|---|---|---|
| 1 | `fetch.sh` | Raw EDGAR files in `raw/` (about 180 MB) |
| 2 | `load.sh`, which runs `build.sql` | `sec8k_build_filings`: one cleaned row per filing |
| 3 | `passages.sql` | `sec8k_build_passages`: passages of about 350 words |
| 4 | `embed.py` | Embeddings for the passages, and `sec8k_build_queries` |
| 5 | `export.sql` | The two `.csv.gz` files |

The `sec8k_build_*` tables don't collide with the workshop's `sec8k_*` tables,
so both can live in one database.

## Requirements

- `curl`, `jq` and `psql`.
- Python 3.12 for `embed.py`. onnxruntime, which fastembed needs, has no
  wheels for Python 3.13 or newer at the pinned version.
- A connection to the scratch database in the repository's root `.env`, or in
  a `.env` in the workshop directory.

## 1. Download from EDGAR

SEC's archive server returns 403 unless the User-Agent names a contact, so set
`SEC_USER_AGENT` to your name and email address. Don't write it into a script.

```bash
export SEC_USER_AGENT="Your Name you@example.com"
./fetch.sh
```

The list of tickers and the date window are at the top of `fetch.sh`. The
script waits 0.2 s between requests, within SEC's limit of 10 per second.

## 2 and 3. Parse and split

```bash
./load.sh
set -a; . ../../.env; set +a
psql -X -v ON_ERROR_STOP=1 -f passages.sql
```

`load.sh` sends each raw file to the database byte for byte (base64), and
`build.sql` does all the parsing: HTML to text, the press release or the 8-K
body, company names and 8-K items from the submissions JSON. It takes about
45 s. Each step prints a summary.

## 4. Embed

```bash
/opt/homebrew/bin/python3.12 -m venv .venv
.venv/bin/pip install -r requirements.txt
.venv/bin/python embed.py passages
.venv/bin/python embed.py queries
.venv/bin/python embed.py check
```

`embed.py passages` embeds the passages that have no embedding yet, so it can
be stopped and run again. It took 428 s for 524 passages on a laptop.
`batch_size` is 4: at 16 the process was killed for lack of memory on a 24 GB
Mac, because some passages run to 1,200 words.

`embed.py queries` embeds each line of `queries.txt`. Edit that file to change
the workshop's queries.

`embed.py check` embeds 3 stored passages again and prints their cosine
similarity to the stored vectors. It must print 1.000000 for each: that proves
the query vectors come from the same model and settings as the passages.

## 5. Export

Run from the directory the files should land in. The workshop's `_data/` is
gitignored:

```bash
cd ../_data
psql -X -v ON_ERROR_STOP=1 -f ../dataset/export.sql
shasum -a 256 *.gz
```

`gzip -n` leaves the timestamp out of the file, so the same rows always give
the same SHA-256. Then:

1. Put the new checksums in `../reset_demo.sh` and `../README.md`.
2. Rebuild the workshop from the new files and refresh every `-- Expected:`
   block in the four SQL files.
3. Upload both files to
   `s3://timescale-demo-data/market-news-search/` (public read).

## What has and hasn't been rerun

The published files were exported on 2026-11-30 from tables built with these
scripts. Exporting twice gave the same SHA-256 for the passages file. A full
rebuild from a fresh EDGAR download has not been run since the scripts were
renamed from the prototype, so check the summaries of steps 2 and 3 (103
filings, 724 passages) the first time you run it.
