# How the Market News Search data files are made

Maintainers only. Attendees download the published files and never run
anything in this directory.

The workshop loads two files:

| File | Rows | What it holds |
|---|---|---|
| `sec-8k-2026q3-sentences-nomic768.csv.gz` | 23,844 | The sentences of 103 8-K filings, with their filing's columns, and an embedding for every sentence |
| `sec-8k-2026q3-queries-nomic768.csv.gz` | 8 | The workshop's fixed queries, with their embeddings |

Both are built in a scratch database from SEC EDGAR, in six steps. The
parsing and splitting are SQL. Python computes only the embeddings, because
SQL can't run the model.

| Step | File | Result |
|---|---|---|
| 1 | `fetch.sh` | Raw EDGAR files in `raw/` (about 180 MB) |
| 2 | `load.sh`, which runs `build.sql` | `sec8k_build_filings`: one cleaned row per filing |
| 3 | `passages.sql` | `sec8k_build_passages`: passages of about 350 words, which group the sentences |
| 3b | `sentences.sql` | `sec8k_build_sentences`: each passage split into sentences, losslessly |
| 4 | `embed.py` | Embeddings for the sentences, and `sec8k_build_queries` |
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
psql -X -v ON_ERROR_STOP=1 -f sentences.sql
```

`sentences.sql` splits each passage at `.`, `!` or `?` followed by a new
sentence, and at line breaks. Each sentence keeps its trailing whitespace, so
joining a passage's sentences in `sentence_number` order gives back its
`content`. The script's last query checks that for every passage and must
print 724 of 724. The published file keeps `passage_id` and `sentence_number`,
so the workshop can rebuild every passage with `string_agg`. Sentence 1 is
the title line, which every passage of a filing repeats. Every sentence gets
an embedding, the title lines included; the workshop's step 03 shows how
searching sentences and returning passages handles the repeated titles.

`load.sh` sends each raw file to the database byte for byte (base64), and
`build.sql` does all the parsing: HTML to text, the press release or the 8-K
body, company names and 8-K items from the submissions JSON. It takes about
45 s. Each step prints a summary.

## 4. Embed

```bash
/opt/homebrew/bin/python3.12 -m venv .venv
.venv/bin/pip install -r requirements.txt
.venv/bin/python embed.py sentences
.venv/bin/python embed.py queries
.venv/bin/python embed.py check
```

`embed.py sentences` embeds the sentences that have no embedding yet, with
the `search_document: ` prefix, so it can be stopped and run again. It took
841 s for 10,471 sentences on a laptop, with `batch_size` 32. The time for
all 23,844 wasn't recorded.

`embed.py queries` embeds each line of `queries.txt`. Edit that file to change
the workshop's queries.

`embed.py check` embeds 3 stored sentences again and prints their cosine
similarity to the stored vectors. It must print 1.000000 for each: that proves
the query vectors come from the same model and settings as the sentences.

## 5. Export

Run from the directory the files should land in. The workshop's `_data/` is
gitignored:

```bash
cd ../_data
psql -X -v ON_ERROR_STOP=1 -f ../dataset/export.sql
shasum -a 256 *.gz
```

`gzip -n` leaves the timestamp out of the file, so the same rows always give
the same SHA-256. `export.sql` writes one row per sentence, with its filing's
columns, and numbers the rows 1 to 23,844 in `passage_id`, `sentence_number`
order. It rounds the sentence vectors to 4 decimal places, which halves the
file. Each component is then off by at most 0.00005, so a cosine distance moves
by about 0.00003 typically: enough to swap two results that tie to 4 decimal
places, and nothing more. The workshop's expected outputs come from the rounded
file. Query vectors are written at full precision.

Then:

1. Rebuild the workshop from the new files and refresh every `-- Expected:`
   block in the four SQL files, and the expected output in `../README.md`.
2. Upload the files to
   `s3://timescale-demo-data/market-news-search/` (public read).

## What has and hasn't been rerun

The sentences file was built on 2026-12-07 without a fresh EDGAR download.
`sec8k_build_passages` was restored from the passages file published on
2026-11-30, which holds every column `sentences.sql` and `export.sql` read,
and steps 3b, 4 (`sentences` only) and 5 ran from there. The queries file was
not re-exported. The split was then refined (month and table abbreviations),
and only the 28 sentences whose text changed were embedded again; the rest
kept their vectors. That export embedded only sentences of 8 words or more,
not the title lines. The other 13,363 sentences were then embedded too, and
the file was exported again on 2026-12-08 from the same build database. The
sentences file is 36,650,716 bytes, SHA-256
`3323ae46b372bda175dca328f3461797f947fdb4ebbe6e7650f9c2c0774c0ed8`. The
queries file is 28,033 bytes, SHA-256
`e2f04df5be74a734175f097b9dfe4a114df9aeaf13af13cc649776edfba67ea4`.

A full rebuild from a fresh EDGAR download has not been run since the scripts
were renamed from the prototype, so check the summaries of steps 2 and 3 (103
filings, 724 passages) the first time you run it.
