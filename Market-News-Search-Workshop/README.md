# Market News Search Workshop: BM25, PRISM and Hybrid Search

## Overview

When a US public company has material news, it files a Form 8-K with the SEC
within four business days: earnings, a CEO leaving, a buyback, a new bond, an
acquisition. These filings are one of the first public records of
market-moving events, and an analyst or an AI agent that reads market news needs
to search them two ways at once:

- **By exact terms.** A product name ("Blackwell"), a security ("senior notes
  due 2035"), a ticker. The words must match.
- **By meaning.** "Executive leaving the company" must find the officer who
  "will step down" or "intends to retire", with no word in common.

This workshop runs both kinds of search, and the combination of them, in plain
SQL on PostgreSQL, over 724 passages from 103 real 8-K filings by 40 large-cap
companies (July to September 2026). Everything runs on your laptop in a
TimescaleDB Docker container, with `psql`.

## What You'll Learn

- **Keyword search with BM25** (`pg_textsearch`): the `bm25` index, its
  settings, the search pattern, and what stemming does and doesn't do.
- **Semantic search with PRISM** (`pg_vectorsearch`): a vector index over
  pgvector embeddings, how to search with SQL only, "more like this", and how
  to see and control what the approximate index misses.
- **Hybrid search with Reciprocal Rank Fusion**: both rankings merged in one
  SQL query, what fusion fixes, and what it can't.
- **Searching with your own words** from a small Python script that embeds
  your text and runs the same SQL.

## Contents

| File | What it does |
|---|---|
| `01_load.sql` | Creates the extensions and tables, and loads the two data files |
| `02_keyword_search.sql` | Builds the `bm25` index and runs keyword searches |
| `03_semantic_search.sql` | Builds the PRISM index and runs semantic searches |
| `04_hybrid_search.sql` | Combines both with Reciprocal Rank Fusion |
| `search.py` | Keyword, semantic and hybrid search of any text you type (optional, Python) |
| `requirements.txt` | The Python packages `search.py` needs |
| `reset_demo.sh` | Downloads the data and runs all four steps, for a quick rebuild |
| `dataset/` | How the data files were made (maintainers only, see `dataset/README.md`) |

Every SQL file shows the expected output under each query, so you can check
your results as you go. Each file is safe to run again.

## Prerequisites

- **Docker** (Docker Desktop on macOS or Windows). The image is about 3 GB.
- **psql**, the PostgreSQL command-line client, installed on your machine.
  Tested with psql 18.4.
  [How to install psql](https://www.tigerdata.com/blog/how-to-install-psql-on-mac-ubuntu-debian-windows).
- **curl**, **gzip**, and **shasum** or **sha256sum**. macOS and Linux include
  them.

The four SQL steps need no Python and no embedding model: the embeddings come
with the data. Only the optional last step, `search.py`, needs **Python 3.12**
and about 0.5 GB of disk for the model it downloads. It was tested with 3.12;
on the newest Python releases, pip may not find a build of `onnxruntime`,
which the embedding library needs.

## Data Structure

`sec8k_passages`: one row per passage. A filing is split on paragraph breaks
into passages of about 350 words, and each passage starts with a title line,
"COMPANY: 8-K item names", so it still names its company and event when read
alone.

| Column | Type | Meaning |
|---|---|---|
| `id` | `bigint` | `filing_id * 1000 + passage` |
| `filing_id` | `bigint` | SEC accession number, digits only |
| `passage` | `int` | Position in the filing, from 0 |
| `ticker`, `company` | `text` | The filer |
| `form` | `text` | `8-K`, or `8-K/A` for an amendment |
| `items` | `text[]` | 8-K item numbers, for example `{5.02}` for an officer change |
| `accepted_at` | `timestamptz` | When EDGAR accepted the filing |
| `url` | `text` | The source document on sec.gov |
| `words` | `int` | Words in the passage |
| `content` | `text` | Title line and passage text |
| `embedding` | `vector(768)` | `nomic-embed-text-v1.5` embedding of `content` |

`sec8k_queries`: the 8 queries you can search by meaning, with their
embeddings. SQL can't run the embedding model, so the query vectors were
computed ahead of time with the same model. Keyword search needs no vector, so
there you can type anything.

## Key Features Demonstrated

| Feature | Where | What you see |
|---|---|---|
| `bm25` index, `<@>` scoring | Step 02 | Ranked keyword search in one `SELECT` |
| Stemming with `text_config = 'english'` | Step 02 | `repurchased` and `repurchases` match; `buyback` doesn't |
| PRISM index on a pgvector column | Step 03 | Nearest-neighbour search on 768-dim embeddings |
| `CROSS JOIN LATERAL` search pattern | Step 03 | Semantic search with SQL only, safe against a missing query |
| "More like this" | Step 03 | A passage's own embedding as the query |
| `prism.rerank_pool`, `prism.nprobe` | Step 03 | The approximate index's misses, measured and closed |
| Reciprocal Rank Fusion | Step 04 | Hybrid ranking with a `UNION ALL` and a `GROUP BY` |
| Query embedding at search time | `search.py` | Semantic and hybrid search of any text, with the SQL unchanged |

## Getting Started

### 1. Start TimescaleDB in Docker

The `timescale/timescaledb-ha` image includes PostgreSQL 18 with `pgvector`,
`pg_textsearch` and `pg_vectorsearch`. This workshop needs PostgreSQL 18,
because `pg_vectorsearch` isn't in the PostgreSQL 17 images.

Choose a password for the database's `postgres` user, and keep it in
`PGPASSWORD`, where psql reads it:

```bash
export PGPASSWORD='choose-a-password'
```

Start the container. It listens on port 5433 of your machine, so it doesn't
clash with a local PostgreSQL on 5432, and only on `127.0.0.1`, so other
machines can't reach it:

```bash
docker run -d --name market-news-db -e POSTGRES_PASSWORD="$PGPASSWORD" -p 127.0.0.1:5433:5432 timescale/timescaledb-ha:pg18.6-ts2.31.0
```

Tell psql where the database is:

```bash
export PGHOST=127.0.0.1 PGPORT=5433 PGUSER=postgres PGDATABASE=postgres
```

Wait until the database accepts connections:

```bash
until pg_isready; do sleep 1; done
```

The command prints `127.0.0.1:5433 - no response` while the database starts,
then `127.0.0.1:5433 - accepting connections`. That takes a few seconds once
the image is downloaded.

### 2. Get the workshop and the data

Clone the repository and go to the workshop directory:

```bash
git clone https://github.com/timescale/TigerData-Workshops.git
cd TigerData-Workshops/Market-News-Search-Workshop
```

Download the two data files (about 3 MB in total) into `_data/`:

```bash
mkdir -p _data
curl -fL -o _data/sec-8k-2026q3-passages-nomic768.csv.gz https://timescale-demo-data.s3.us-east-1.amazonaws.com/market-news-search/sec-8k-2026q3-passages-nomic768.csv.gz
curl -fL -o _data/sec-8k-2026q3-queries-nomic768.csv.gz https://timescale-demo-data.s3.us-east-1.amazonaws.com/market-news-search/sec-8k-2026q3-queries-nomic768.csv.gz
```

Check that you have exactly the files the expected outputs were made from:

```bash
shasum -a 256 -c <<'EOF'
f62ab762ac12122f29ee41368501658530c32740ffc1ccac505991a3fe85e09d  _data/sec-8k-2026q3-passages-nomic768.csv.gz
e2f04df5be74a734175f097b9dfe4a114df9aeaf13af13cc649776edfba67ea4  _data/sec-8k-2026q3-queries-nomic768.csv.gz
EOF
```

The command prints `OK` for each file. On Linux without `shasum`, use
`sha256sum -c` with the same input.

### 3. Open psql in the workshop directory

```bash
psql
```

Run psql from `Market-News-Search-Workshop/`: step 01 reads `_data/...` relative to
the directory psql started in.

Each step is a SQL file. Step 01 loads the data, so run it whole with `\i`.
Steps 02 to 04 teach the searches, and you can run each one in two ways:

- **All at once.** Run the file with `\i`. psql runs every statement and
  prints every result. Use this to catch up, or to rebuild a step quickly.
- **Step by step.** Copy each block of this README into psql, in order, and
  compare the result with the expected output under the block. This README
  has every statement of steps 02 to 04, in the same order as the files, and
  step 8 runs the same searches from Python with your own words.

Step by step teaches more. The SQL files hold the same statements, with
longer comments.

Most searches use a psql variable for the query text. `\set q '...'` stores
the text, and `:'q'` inserts it as a quoted string. Each `\set` is in its own
block: paste it first, then paste the query block under it.

### 4. Step 01: load the data

```sql
\i 01_load.sql
```

This creates the three extensions, the two tables and two display helpers, then
loads both files. It ends with a summary:

```
 passages | filings | tickers | first_filed | last_filed | avg_words
----------+---------+---------+-------------+------------+-----------
      724 |     103 |      40 | 2026-07-01  | 2026-09-29 |       346
```

### 5. Step 02: keyword search

To run the whole step at once:

```sql
\i 02_keyword_search.sql
```

To run it step by step, paste the blocks below in order.

Keyword search finds passages that contain the words of the query, and ranks
them with BM25, the ranking function behind most search engines:

- a passage that uses a query word more often ranks higher, but each extra
  use counts for less than the one before;
- a rare word counts for more than a common one: "Blackwell" appears in 3 of
  the 724 passages, "company" in 318;
- a long passage is discounted, so it can't win just by containing more
  words.

pg_textsearch adds BM25 to PostgreSQL as an index type, `bm25`, and an
operator, `<@>`, that scores a row against a query.

#### Start clean

```sql
DROP INDEX IF EXISTS sec8k_passages_bm25_idx;
```

#### Build the bm25 index

- `text_config = 'english'` sets how text becomes terms. It lowercases, drops
  stop words ("the", "of") and stems each word to its root, so "repurchased"
  and "repurchases" match a query for "repurchase".
- `k1 = 1.2` sets how fast repeated uses of a word stop adding to the score.
  1.2 is the usual default.
- `b = 0.75` sets how much a long passage is discounted, from 0 (not at all)
  to 1 (fully). Passages here are about 350 words each, so the default is
  fine.

Keep one bm25 index per column. With two (say `english` and `simple`), a
query that names one can fail when the planner picks the other.

```sql
CREATE INDEX IF NOT EXISTS sec8k_passages_bm25_idx
    ON sec8k_passages
 USING bm25 (content)
  WITH (text_config = 'english', k1 = 1.2, b = 0.75);
```

#### A first search

Blackwell is the name of an NVIDIA chip family. A product name is the easiest
case for keyword search: one rare word, used only where it is meant.

Every keyword search in this workshop has the same shape:

- `content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')` is the BM25
  score of the passage. `to_bm25query` names the index, because the index
  holds the word statistics the score needs.
- `WHERE ... < 0` keeps only matches. Scores are negative, lower is better,
  and a passage with none of the query's words scores exactly 0. Without the
  filter, a sequential scan can pad the result with zero-score rows.
- `ORDER BY ... LIMIT 5` returns the five best matches, in score order.
- `sec8k_highlight(content, :'q')` is for display only. It shows the part of
  the passage where the query's words occur, with each of them in
  `[brackets]`, so you can see why the passage matched. Step 01 defines it.
  It plays no part in the ranking.

```sql
\set q 'Blackwell'
```

```sql
SELECT round((content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, :'q') AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;
```

```
 score | ticker |   filed    |    items    |                                            passage
-------+--------+------------+-------------+-----------------------------------------------------------------------------------------------
 -7.35 | NVDA   | 2026-08-26 | {2.02,9.01} | products, services and technologies, including [Blackwell] and Vera Rubin, and related trends
 -5.61 | INTC   | 2026-07-23 | {2.02,9.01} | processors, SambaNova RDUs and NVIDIA [Blackwell] GPUs. ▪Intel launched next-generation data
 -5.35 | NVDA   | 2026-08-26 | {2.02,9.01} | NVIDIA compute. •Revealed that NVIDIA [Blackwell] led across every category
```

Three passages use the word, and all three come back: two from NVIDIA's
earnings release, and one from Intel's. `LIMIT 5` asked for five, but nothing
else matches.

The plan shows that the index does the work:

```sql
EXPLAIN (COSTS OFF)
SELECT id
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;
```

```
                                               QUERY PLAN
--------------------------------------------------------------------------------------------------------
 Limit
   ->  Index Scan using sec8k_passages_bm25_idx on sec8k_passages
         Order By: (content <@> 'sec8k_passages_bm25_idx:Blackwell'::bm25query)
         Filter: ((content <@> 'sec8k_passages_bm25_idx:Blackwell'::bm25query) < '0'::double precision)
```

On Tiger Cloud the plan has one more line, `Allocated Memory: ...`. It
reports the plan's memory use and changes nothing else.

#### What the index sees

The index doesn't store your words. It stores the terms `text_config` makes of
them, and the query goes through the same steps. `to_tsvector` shows them:

```sql
SELECT to_tsvector('english', 'repurchased repurchases repurchase buybacks authorization authorized') AS terms;
```

```
                   terms
--------------------------------------------
 'author':5,6 'buyback':4 'repurchas':1,2,3
```

Each term is followed by the positions where it occurs. "repurchased",
"repurchases" and "repurchase" are one term, `repurchas`. "authorization" and
"authorized" are one term, `author`, and that stem would match the word
"author" too: stemming is a set of suffix rules, not a dictionary.

"buyback" stays a different term. Stemming joins forms of one word, never two
words with the same meaning, so a query for "repurchase" won't find a passage
that says only "buyback".

#### Exact phrases from the filings

Companies describe a bond with a fixed phrase: "4.875% Senior Notes due
2035". A query in that vocabulary does well, because the matching passages
use every word in it.

```sql
\set q 'senior notes due 2035'
```

```sql
SELECT round((content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, :'q') AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;
```

```
 score  | ticker |   filed    |      items       |                                            passage
--------+--------+------------+------------------+-----------------------------------------------------------------------------------------------
 -11.73 | ABBV   | 2026-08-05 | {8.01,9.01}      | aggregate principal amount of its [senior] floating rate [notes] [due]
 -11.73 | ABBV   | 2026-08-18 | {8.01,9.01}      | announced underwritten public offering (the “[Notes] Offering”) of $500,000,000 aggregate
 -11.03 | WFC    | 2026-09-24 | {9.01}           | issued the following Medium-Term [Notes], Series
 -10.84 | AMD    | 2026-08-17 | {1.01,2.03,9.01} | billion aggregate principal amount of [senior] [notes], consisting of $1.25 billion aggregate
 -10.75 | JPM    | 2026-07-23 | {8.01,9.01}      | principal amount of Floating Rate [Notes] [due] 2030 (the “Floating Rate [Notes]
```

Debt offerings from AbbVie, AMD and JPMorgan, and the exhibit list of a Wells
Fargo offering. BM25 doesn't know the words form a phrase: a passage scores
for "senior", "notes", "due" and "2035" wherever they occur in it.

#### Where keyword search fails

Now ask in plain words, the way a person would. The SEC calls a departing
executive an "Item 5.02" event, and the filings say "resigned", "retire",
"depart" or "succession". They rarely say "leaving".

```sql
\set q 'executive leaving the company'
```

```sql
SELECT round((content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, :'q') AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;
```

```
 score  | ticker |   filed    |      items       |                                      passage
--------+--------+------------+------------------+-----------------------------------------------------------------------------------
 -12.14 | HD     | 2026-08-12 | {5.02,7.01,9.01} | While CEO Takes Temporary Medical [Leave] ATLANTA, Aug. 12, 2026 – The Home
  -9.22 | MCD    | 2026-08-04 | {5.02,7.01,9.01} | Proven McDonald's [executive] to lead the [Company]’s largest market, advancing
  -8.00 | MCD    | 2026-08-04 | {5.02,7.01,9.01} | States, the creation of the [Company]’s Global Business Services and, most
  -7.91 | AMZN   | 2026-07-30 | {2.02,9.01}      | provides the building blocks that [companies] need to quickly and securely deploy
  -6.21 | MA     | 2026-07-30 | {2.02,9.01}      | date through July 27, the [company] repurchased 1.3 million shares
```

The first three are about executives: Home Depot's CEO takes medical leave
("leave" and "leaving" stem to one term), and two passages of McDonald's
appointing a president. The Amazon and Mastercard passages matched
"executive" and "company" in unrelated text. 20 filings carry item 5.02, and
keyword search finds only the few that share the query's words.

Keyword search also can't tell what a word refers to:

```sql
\set q 'company borrowed money by selling bonds'
```

```sql
SELECT round((content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, :'q') AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;
```

```
 score  | ticker |   filed    |      items       |                                            passage
--------+--------+------------+------------------+-----------------------------------------------------------------------------------------------
 -11.18 | ORCL   | 2026-09-14 | {8.01,9.01}      | Exhibit 99.1 Contact: Ken [Bond] Deborah Hellinger Oracle Investor Relations Oracle Corporate
  -7.39 | BAC    | 2026-07-14 | {2.02,7.01,9.01} | Corporation’s anti-[money] laundering and economic sanctions programs and the processing
  -6.70 | BAC    | 2026-07-14 | {2.02,7.01,9.01} | research analysts covering 3,600+ [companies]; ~1,400 corporate [bond] issuers across
  -6.68 | AMD    | 2026-08-04 | {2.02,7.01,9.01} | From time to time, the [Company] may also [sell] or license portions
  -6.36 | BA     | 2026-08-28 | {1.01,2.03,9.01} | among The Boeing [Company] for itself and on behalf of its Subsidiaries
```

The top result is an Oracle press release whose investor-relations contact is
named Ken Bond. "bonds" stems to `bond`, and "Bond" is rare in this data, so
the name scores high. Of the filings about new debt, only Boeing's credit
agreement makes the top five, in fifth place. AMD's notes offering is
missing: it says "notes", not "bonds" or "borrowed".

Step 03 runs these two queries again by meaning.

#### Your turn

Keyword search needs no model, so any words work. Some to try: `tariffs`,
`Agentforce`, `cybersecurity incident`, `medical leave`, `dividend increase`.
Change the `\set` block and paste both blocks again.

```sql
\set q 'tariffs'
```

```sql
SELECT round((content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, :'q') AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;
```

```
 score | ticker |   filed    |    items    |                                                         passage
-------+--------+------------+-------------+-------------------------------------------------------------------------------------------------------------------------
 -5.60 | PFE    | 2026-08-04 | {2.02,9.01} | risk and impact of [tariffs] on our business, which is subject
 -4.82 | WMT    | 2026-08-20 | {2.02,9.01} | Walmart U.S., primarily impacted by [tariff] refund impacts noted below •Operating income
 -4.55 | PFE    | 2026-08-04 | {2.02,9.01} | controls, economic conditions, expropriation, sanctions, [tariffs] and/or other restrictive government actions, changes
 -4.47 | GE     | 2026-07-16 | {2.02,9.01} | risks, including evolving impacts from [tariffs], sanctions or other trade tensions between
 -4.32 | INTC   | 2026-07-23 | {2.02,9.01} | policies in areas such as [tariffs] and export controls, and their potential
```

Most of these are risk-factor lists ("the risk and impact of tariffs on our
business"). Companies repeat these lists in every earnings release, so a word
like "tariffs" finds them before any passage about the effect of tariffs.

### 6. Step 03: semantic search

To run the whole step at once:

```sql
\i 03_semantic_search.sql
```

To run it step by step, paste the blocks below in order.

Semantic search ranks passages by meaning instead of shared words. Each
passage has an embedding: 768 numbers that the model nomic-embed-text-v1.5
computed from its text. Texts with similar meaning get vectors that point in
similar directions, so "executive leaving the company" lands near a passage
about an officer who "will step down", with no word in common.

The distance between two vectors is the cosine distance, pgvector's `<=>`
operator: 0 for the same direction, 1 for unrelated, 2 for opposite. Smaller
is closer.

Comparing a query with every passage works, but the cost grows with the
table. pg_vectorsearch's PRISM index finds the nearest vectors without
reading them all.

#### Start clean

```sql
DROP INDEX IF EXISTS sec8k_passages_prism_idx;
```

#### Build the PRISM index

PRISM groups the vectors into clusters with k-means when the index is built.
A search compares the query with the cluster centres first, then reads only
the passages in the nearest clusters. Reading fewer passages makes the search
fast, and is also how a search can miss one (see *PRISM is approximate*,
the last part of this step).

- `vec32_cosine_ops` is the distance the index serves: cosine, the one the
  model was trained for. The column is pgvector's `vector` type. The operator
  class is named after pg_vectorsearch's own `vec32` type, and the two are
  binary-compatible, so PRISM indexes a pgvector column directly.
- There are no `WITH` options. PRISM sizes itself from the rows that exist at
  build time, so build it after the data is loaded, never on an empty table.
- `max_parallel_maintenance_workers = 0` makes the build serial. k-means
  starts from a sample of the rows, and a parallel build splits the table
  between workers by timing, so its clusters change from build to build. A
  serial build of rows in a fixed order (step 01 ran `CLUSTER` for that) gives
  every attendee the same index and the expected output below.

```sql
SET max_parallel_maintenance_workers = 0;

CREATE INDEX IF NOT EXISTS sec8k_passages_prism_idx
    ON sec8k_passages
 USING prism (embedding vec32_cosine_ops);

RESET max_parallel_maintenance_workers;
```

What PRISM decided:

```sql
SELECT name, setting, source
  FROM prism_index_settings('sec8k_passages_prism_idx')
 WHERE name IN ('dim', 'metric', 'nlist', 'nprobe');
```

```
  name  | setting | source
--------+---------+---------
 dim    | 768     | column
 metric | cosine  | opclass
 nlist  | 26      | auto
 nprobe | 10      | auto
```

`nlist`: the 724 passages are in 26 clusters, about 28 each. `nprobe`: by
default a search reads the 10 clusters nearest the query and skips the other
16.

#### The search pattern

The query's vector comes from `sec8k_queries` (step 01 explains why). The
search starts from that row and, for it, runs the nearest-neighbour scan:

```
FROM sec8k_queries q
CROSS JOIN LATERAL (... ORDER BY embedding <=> q.embedding LIMIT 5) p
WHERE q.query = :'q'
```

`LATERAL` lets the inner query use `q.embedding`. `ORDER BY` distance with a
`LIMIT` is what the PRISM index serves.

The passage column uses `sec8k_highlight`, as in step 02. Here the brackets
don't explain the ranking: semantic search compares vectors, not words. They
show which query words the passage happens to contain, and a passage with
none of them shows its start, with no brackets.

Starting from the query row also makes a typo safe. If `:'q'` isn't one of the
8 queries, there is no row, the scan never runs, and you get 0 rows. The
shorter form, `ORDER BY embedding <=> (SELECT embedding FROM sec8k_queries
WHERE query = :'q')`, hands the scan a NULL vector on a typo, and
pg_vectorsearch 0.1.0 then crashes the database session (fixed upstream after
0.1.0, issue #377). Never let a NULL vector reach a PRISM scan.

The 8 queries you can use here:

```sql
SELECT query FROM sec8k_queries ORDER BY query;
```

```
                  query
-----------------------------------------
 Blackwell
 company borrowed money by selling bonds
 demand for AI chips
 executive leaving the company
 quarterly dividend
 raised full-year guidance
 senior notes due 2035
 share repurchase authorization
```

#### Meaning, not words

Keyword search found 3 relevant passages for this query, all in press
releases that happened to share its words.

```sql
\set q 'executive leaving the company'
```

```sql
SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_highlight(p.content, :'q') AS passage
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT ticker, accepted_at, items, content, embedding <=> q.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';
```

```
 distance | ticker |   filed    | items  |                                          passage
----------+--------+------------+--------+--------------------------------------------------------------------------------------------
    0.293 | NFLX   | 2026-07-30 | {5.02} | Sweeney notified Netflix, Inc. (the “[Company]”) that she was resigning from
    0.296 | CRM    | 2026-08-05 | {5.02} | Salesforce, Inc. (the “[Company]”) announced that Srini Tallapragada has decided to step
    0.311 | NKE    | 2026-08-10 | {5.02} | Nielsen informed NIKE, Inc. (the “[Company]”) of her intent to resign
    0.311 | NVDA   | 2026-07-02 | {5.02} | Ajay K. Puri, [Executive] Vice President, Worldwide Field Operations of NVIDIA Corporation
    0.324 | WFC    | 2026-09-23 | {5.02} | September 23, 2026, Wells Fargo & [Company] (the “[Company]”) announced the appointment
```

Five Item 5.02 filings: a Salesforce president steps down, a Nike officer
resigns, an NVIDIA executive retires, a Wells Fargo officer changes role, and
a Netflix director resigns. None of them says "leaving". The meaning matches.

```sql
\set q 'company borrowed money by selling bonds'
```

```sql
SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_highlight(p.content, :'q') AS passage
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT ticker, accepted_at, items, content, embedding <=> q.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';
```

```
 distance | ticker |   filed    |      items       |                                     passage
----------+--------+------------+------------------+----------------------------------------------------------------------------------
    0.325 | AMD    | 2026-08-17 | {1.01,2.03,9.01} | series of Notes, unless the [Company] has given notice to redeem such
    0.339 | BA     | 2026-08-28 | {1.01,2.03,9.01} | August 24, 2026, The Boeing [Company] (“Boeing”) entered into a $3.0 billion
    0.345 | BA     | 2026-08-28 | {1.01,2.03,9.01} | Reference is hereby made to that certain five-year revolving
    0.345 | BA     | 2026-08-28 | {1.01,2.03,9.01} | among The Boeing [Company] for itself and on behalf of its Subsidiaries
    0.347 | MRK    | 2026-08-04 | {2.02,9.01}      | loss) income attributable to the [Company]. 3 The [Company] is providing certain
```

AMD's notes offering and three passages of Boeing's credit agreement, all
filed with item 2.03, "Creation of a Direct Financial Obligation". No Ken
Bond: the model reads "bonds" as debt, from the words around it. The fifth
row, from Merck, is not about debt at all. Step 04 shows how combining both
searches handles rows like it.

#### Where semantic search fails

A rare name is the reverse case. The model has no meaning for "Blackwell"
that ties it to NVIDIA's chips in these filings.

```sql
\set q 'Blackwell'
```

```sql
SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_highlight(p.content, :'q') AS passage
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT ticker, accepted_at, items, content, embedding <=> q.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';
```

```
 distance | ticker |   filed    |      items       |                           passage
----------+--------+------------+------------------+--------------------------------------------------------------
    0.459 | ORCL   | 2026-09-10 | {2.02,8.01,9.01} | New 100% Agentic AI Health Care Management System for Hospit
    0.481 | ABBV   | 2026-09-03 | {7.01,9.01}      | guidance excludes any impact from acquired IPR&D and milesto
    0.483 | JNJ    | 2026-08-04 | {5.02,9.01}      | Tom Cavanaugh joined Johnson & Johnson in 2017, and has held
    0.485 | ABBV   | 2026-07-31 | {2.02,9.01}      | •AbbVie announced topline results from the Phase 3 EPCORE DL
    0.488 | ABBV   | 2026-07-31 | {2.02,9.01}      | •AbbVie announced the U.S. Food and Drug Administration (FDA
```

None of these mention Blackwell. Keyword search found the three that do. The
distances show it: about 0.46 here, against 0.29 for the best "executive
leaving" match. Semantic search always returns its `LIMIT`, even when nothing
is close. It never says "no match".

#### More like this

Any passage's embedding works as a query, so semantic search can find
passages like one you already have, with no query text at all. Start from the
Home Depot passage of step 01 (its CEO takes medical leave) and find the
closest passages in other filings.

The `LIMIT` inside is larger than the 5 rows shown, because the outer `WHERE`
drops rows after the scan has picked them.

```sql
SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_preview(p.content) AS passage
  FROM sec8k_passages src
 CROSS JOIN LATERAL (
        SELECT filing_id, ticker, accepted_at, items, content, embedding <=> src.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 10) p
 WHERE src.id = 35495026000141000
   AND p.filing_id <> src.filing_id
 ORDER BY p.distance
 LIMIT 5;
```

```
 distance | ticker |   filed    |    items    |                           passage
----------+--------+------------+-------------+--------------------------------------------------------------
    0.126 | HD     | 2026-08-21 | {5.02}      | Item 5.02 Departure of Directors or Certain Officers; Electi
    0.137 | HD     | 2026-08-18 | {2.02,9.01} | •Adjusted(1) diluted earnings-per-share to grow approximatel
    0.192 | HD     | 2026-08-18 | {2.02,9.01} | These statements are not guarantees of future performance an
    0.194 | HD     | 2026-08-18 | {2.02,9.01} | Document Exhibit 99.1 The Home Depot Announces Second Quarte
    0.198 | HD     | 2026-08-18 | {2.02,9.01} | Non-GAAP Financial Measures To provide additional transparen
```

All Home Depot. Every passage starts with its title line, which names the
company, so the closest passages are the same company's other filings. To
find the same kind of event at other companies, leave the company out:

```sql
SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_preview(p.content) AS passage
  FROM sec8k_passages src
 CROSS JOIN LATERAL (
        SELECT ticker, accepted_at, items, content, embedding <=> src.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 40) p
 WHERE src.id = 35495026000141000
   AND p.ticker <> src.ticker
 ORDER BY p.distance
 LIMIT 5;
```

```
 distance | ticker |   filed    |    items    |                           passage
----------+--------+------------+-------------+--------------------------------------------------------------
    0.237 | JNJ    | 2026-08-04 | {5.02,9.01} | Tom Cavanaugh joined Johnson & Johnson in 2017, and has held
    0.244 | NKE    | 2026-08-10 | {5.02}      | Item 5.02. Departure of Directors or Certain Officers; Elect
    0.256 | CRM    | 2026-08-05 | {5.02}      | Item 5.02 Departure of Directors or Certain Officers; Electi
    0.263 | WFC    | 2026-09-23 | {5.02}      | Item 5.02 Departure of Directors or Certain Officers; Electi
    0.263 | NFLX   | 2026-07-30 | {5.02}      | Item 5.02 Departure of Directors or Certain Officers; Electi
```

Executive changes at five other companies. The `LIMIT` is now 40, because
Home Depot's own passages fill the nearest places and the `WHERE` drops them.
If the filter removes more rows than the `LIMIT` leaves, you get fewer than 5.

#### PRISM is approximate

A PRISM search reads only the clusters nearest the query, then re-ranks a
pool of candidates with exact distances. A true neighbour can sit in a
cluster it skipped, or fall outside the pool. To see the exact answer, turn
index scans off: the database then computes all 724 distances.

```sql
\set q 'share repurchase authorization'
```

With the index:

```sql
SELECT round(p.distance::numeric, 4) AS distance, p.id, p.ticker, sec8k_highlight(p.content, :'q') AS passage
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT id, ticker, content, embedding <=> q.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';
```

```
 distance |         id         | ticker |                                 passage
----------+--------------------+--------+--------------------------------------------------------------------------
   0.3697 | 119312526318147000 | GS     | purchase, redeem or otherwise acquire, [shares] of its common stock will
   0.3738 | 110465926098367002 | ABBV   | series being redeemed plus accrued and unpaid interest there
   0.3781 | 119312526373026001 | XOM    | Registered & Certified Mail: Regular Mail or Courier: In Per
   0.3853 | 119312526354029004 | AMD    | Upon the occurrence of a Change of Control Triggering Event
   0.3901 | 119312526373026000 | XOM    | EX-99.1 Exhibit 99.1 NOTICE OF FULL REDEMPTION XTO ENERGY IN
```

Exact, with every distance computed:

```sql
SET enable_indexscan = off;

SELECT round(p.distance::numeric, 4) AS distance, p.id, p.ticker, sec8k_highlight(p.content, :'q') AS passage
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT id, ticker, content, embedding <=> q.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';

RESET enable_indexscan;
```

```
 distance |         id         | ticker |                                    passage
----------+--------------------+--------+-------------------------------------------------------------------------------
   0.3697 | 119312526318147000 | GS     | purchase, redeem or otherwise acquire, [shares] of its common stock will
   0.3738 | 110465926098367002 | ABBV   | series being redeemed plus accrued and unpaid interest there
   0.3781 | 119312526373026001 | XOM    | Registered & Certified Mail: Regular Mail or Courier: In Per
   0.3853 | 119312526354029004 | AMD    | Upon the occurrence of a Change of Control Triggering Event
   0.3895 |   7085826000364000 | BAC    | Dividend 14% to $0.32 Per [Share] CHARLOTTE, NC – Bank of America Corporation
```

The index scan missed one of the true five. Over the 8 queries, the default
settings return 38 of the 40 exact top-5 rows. The two misses are this query
and `quarterly dividend`.

Three ways to close the gap, each measured on these 8 queries:

- **Ask for more rows.** The re-rank pool grows with the `LIMIT`: with
  `LIMIT 20`, the first 5 rows are exact for all 8 queries. Step 04 uses this.
- **`SET prism.rerank_pool = -1`** re-ranks every candidate from the clusters
  the search reads, not a pool sized from the `LIMIT`. 40 of 40.
- **`SET prism.nprobe = 26`** reads all 26 clusters. 40 of 40, but the index
  then saves nothing over computing every distance.

Try the second one. With it set, the index query matches the exact list:

```sql
SET prism.rerank_pool = -1;

SELECT round(p.distance::numeric, 4) AS distance, p.id, p.ticker, sec8k_highlight(p.content, :'q') AS passage
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT id, ticker, content, embedding <=> q.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';

RESET prism.rerank_pool;
```

```
 distance |         id         | ticker |                                    passage
----------+--------------------+--------+-------------------------------------------------------------------------------
   0.3697 | 119312526318147000 | GS     | purchase, redeem or otherwise acquire, [shares] of its common stock will
   0.3738 | 110465926098367002 | ABBV   | series being redeemed plus accrued and unpaid interest there
   0.3781 | 119312526373026001 | XOM    | Registered & Certified Mail: Regular Mail or Courier: In Per
   0.3853 | 119312526354029004 | AMD    | Upon the occurrence of a Change of Control Triggering Event
   0.3895 |   7085826000364000 | BAC    | Dividend 14% to $0.32 Per [Share] CHARLOTTE, NC – Bank of America Corporation
```

At 724 passages, all of this takes a millisecond or two, and an exact scan
would do. The index matters at millions of rows, where reading every vector
is too slow. There, measure the miss rate on your own queries, the way this
section does, before you choose the settings.

### 7. Step 04: hybrid search

To run the whole step at once:

```sql
\i 04_hybrid_search.sql
```

To run it step by step, paste the blocks below in order.

Steps 02 and 03 failed in opposite places. Keyword search found "Blackwell"
and missed the executives who left in other words. Semantic search found the
executives, and returned noise for "Blackwell". Hybrid search runs both and
merges the two rankings into one.

The scores can't be merged directly: a BM25 score of -9.2 and a cosine
distance of 0.31 measure different things on different scales. Reciprocal
Rank Fusion (RRF) uses only each passage's rank in each list:

```
rrf(passage) = sum over the lists it appears in of 1 / (60 + rank)
```

First place in one list is worth 1/61 = 0.0164. Fifth place in both lists is
worth 2/65 = 0.0308. So a passage that both searches rank well beats one that
only one search ranks first. The constant 60 comes from the paper that
introduced RRF (Cormack, Clarke and Büttcher, SIGIR 2009). It keeps the gap
between rank 1 and rank 2 small, so one list can't dominate.

#### Fuse the two rankings

The query has three common table expressions:

- `keyword`: the top 20 passages by BM25, with their rank (the step 02
  pattern).
- `semantic`: the top 20 passages by cosine distance, with their rank (the
  step 03 pattern). Asking for 20, not 5, also makes the PRISM results exact
  for these queries (step 03, *PRISM is approximate*).
- `fused`: one row per passage, with its RRF score.

`keyword_rank` and `semantic_rank` show where each passage placed in each
list. An empty cell means that list didn't return it. The passage column uses
`sec8k_highlight`, as in step 02: the query's words in `[brackets]`. A passage
that only semantic search found may have none of the words, and then shows its
start, with no brackets. `ORDER BY` ends with
`p.id` so that equal RRF scores always list in the same order.

No step needs a function or an extension beyond the two indexes, so the same
query runs from any application that can send SQL.

```sql
\set q 'company borrowed money by selling bonds'
```

```sql
WITH keyword AS (
  SELECT id, row_number() OVER (ORDER BY score) AS rank
    FROM (SELECT id, content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') AS score
            FROM sec8k_passages
           WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
           ORDER BY score
           LIMIT 20) k
), semantic AS (
  SELECT p.id, row_number() OVER (ORDER BY p.distance) AS rank
    FROM sec8k_queries q
   CROSS JOIN LATERAL (
          SELECT id, embedding <=> q.embedding AS distance
            FROM sec8k_passages
           ORDER BY distance
           LIMIT 20) p
   WHERE q.query = :'q'
), fused AS (
  SELECT id,
         sum(1.0 / (60 + rank))                     AS rrf,
         min(rank) FILTER (WHERE list = 'keyword')  AS keyword_rank,
         min(rank) FILTER (WHERE list = 'semantic') AS semantic_rank
    FROM (SELECT id, rank, 'keyword'  AS list FROM keyword
          UNION ALL
          SELECT id, rank, 'semantic' AS list FROM semantic) both_lists
   GROUP BY id
)
SELECT round(f.rrf, 4) AS rrf, f.keyword_rank, f.semantic_rank,
       p.ticker, p.accepted_at::date AS filed, sec8k_highlight(p.content, :'q') AS passage
  FROM fused f
  JOIN sec8k_passages p USING (id)
 ORDER BY f.rrf DESC, p.id
 LIMIT 5;
```

```
  rrf   | keyword_rank | semantic_rank | ticker |   filed    |                                            passage
--------+--------------+---------------+--------+------------+-----------------------------------------------------------------------------------------------
 0.0310 |            5 |             4 | BA     | 2026-08-28 | among The Boeing [Company] for itself and on behalf of its Subsidiaries
 0.0308 |            8 |             2 | BA     | 2026-08-28 | August 24, 2026, The Boeing [Company] (“Boeing”) entered into a $3.0 billion
 0.0289 |            2 |            18 | BAC    | 2026-07-14 | Corporation’s anti-[money] laundering and economic sanctions programs and the processing
 0.0289 |           20 |             1 | AMD    | 2026-08-17 | series of Notes, unless the [Company] has given notice to redeem such
 0.0164 |            1 |               | ORCL   | 2026-09-14 | Exhibit 99.1 Contact: Ken [Bond] Deborah Hellinger Oracle Investor Relations Oracle Corporate
```

Two passages of Boeing's credit agreement come first: both lists ranked them
in their top 10. AMD's notes, first for semantic search and 20th for keyword
search, are fourth. Ken Bond's press release, first for keyword search alone,
drops to fifth, and Merck's off-topic passage from step 03 is gone.

Third is a Bank of America passage of forward-looking-statement text: second
for keyword search, 18th for semantic search. Two middling places add up to
more than one first place. That is how RRF works, and why it needs both lists
to be reasonable.

#### Meaning, with the exact words on top

```sql
\set q 'executive leaving the company'
```

```sql
WITH keyword AS (
  SELECT id, row_number() OVER (ORDER BY score) AS rank
    FROM (SELECT id, content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') AS score
            FROM sec8k_passages
           WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
           ORDER BY score
           LIMIT 20) k
), semantic AS (
  SELECT p.id, row_number() OVER (ORDER BY p.distance) AS rank
    FROM sec8k_queries q
   CROSS JOIN LATERAL (
          SELECT id, embedding <=> q.embedding AS distance
            FROM sec8k_passages
           ORDER BY distance
           LIMIT 20) p
   WHERE q.query = :'q'
), fused AS (
  SELECT id,
         sum(1.0 / (60 + rank))                     AS rrf,
         min(rank) FILTER (WHERE list = 'keyword')  AS keyword_rank,
         min(rank) FILTER (WHERE list = 'semantic') AS semantic_rank
    FROM (SELECT id, rank, 'keyword'  AS list FROM keyword
          UNION ALL
          SELECT id, rank, 'semantic' AS list FROM semantic) both_lists
   GROUP BY id
)
SELECT round(f.rrf, 4) AS rrf, f.keyword_rank, f.semantic_rank,
       p.ticker, p.accepted_at::date AS filed, sec8k_highlight(p.content, :'q') AS passage
  FROM fused f
  JOIN sec8k_passages p USING (id)
 ORDER BY f.rrf DESC, p.id
 LIMIT 5;
```

```
  rrf   | keyword_rank | semantic_rank | ticker |   filed    |                                            passage
--------+--------------+---------------+--------+------------+-----------------------------------------------------------------------------------------------
 0.0315 |            1 |             6 | HD     | 2026-08-12 | While CEO Takes Temporary Medical [Leave] ATLANTA, Aug. 12, 2026 – The Home
 0.0298 |           12 |             3 | NKE    | 2026-08-10 | Nielsen informed NIKE, Inc. (the “[Company]”) of her intent to resign
 0.0297 |           11 |             4 | NVDA   | 2026-07-02 | Ajay K. Puri, [Executive] Vice President, Worldwide Field Operations of NVIDIA Corporation
 0.0290 |            9 |             9 | HD     | 2026-08-21 | Home Depot, Inc. (the “[Company]”) has recently effected the following [executive] leadership
 0.0277 |           18 |             7 | AAPL   | 2026-09-01 | Apple”) previously announced its Chief [Executive] Officer transition plan in its Current
```

Home Depot's CEO leave, first for keyword search and sixth for semantic
search, now leads, and four Item 5.02 filings follow. Netflix and Salesforce,
first and second for semantic search, drop out: keyword search didn't place
them in its top 20, and the filings both lists placed score higher.

#### What fusion can't fix

RRF gives both lists the same weight. When one list is right and the other is
noise, the result is half noise.

```sql
\set q 'Blackwell'
```

```sql
WITH keyword AS (
  SELECT id, row_number() OVER (ORDER BY score) AS rank
    FROM (SELECT id, content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') AS score
            FROM sec8k_passages
           WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
           ORDER BY score
           LIMIT 20) k
), semantic AS (
  SELECT p.id, row_number() OVER (ORDER BY p.distance) AS rank
    FROM sec8k_queries q
   CROSS JOIN LATERAL (
          SELECT id, embedding <=> q.embedding AS distance
            FROM sec8k_passages
           ORDER BY distance
           LIMIT 20) p
   WHERE q.query = :'q'
), fused AS (
  SELECT id,
         sum(1.0 / (60 + rank))                     AS rrf,
         min(rank) FILTER (WHERE list = 'keyword')  AS keyword_rank,
         min(rank) FILTER (WHERE list = 'semantic') AS semantic_rank
    FROM (SELECT id, rank, 'keyword'  AS list FROM keyword
          UNION ALL
          SELECT id, rank, 'semantic' AS list FROM semantic) both_lists
   GROUP BY id
)
SELECT round(f.rrf, 4) AS rrf, f.keyword_rank, f.semantic_rank,
       p.ticker, p.accepted_at::date AS filed, sec8k_highlight(p.content, :'q') AS passage
  FROM fused f
  JOIN sec8k_passages p USING (id)
 ORDER BY f.rrf DESC, p.id
 LIMIT 5;
```

```
  rrf   | keyword_rank | semantic_rank | ticker |   filed    |                                            passage
--------+--------------+---------------+--------+------------+-----------------------------------------------------------------------------------------------
 0.0164 |            1 |               | NVDA   | 2026-08-26 | products, services and technologies, including [Blackwell] and Vera Rubin, and related trends
 0.0164 |              |             1 | ORCL   | 2026-09-10 | New 100% Agentic AI Health Care Management System for Hospit
 0.0161 |            2 |               | INTC   | 2026-07-23 | processors, SambaNova RDUs and NVIDIA [Blackwell] GPUs. ▪Intel launched next-generation data
 0.0161 |              |             2 | ABBV   | 2026-09-03 | guidance excludes any impact from acquired IPR&D and milesto
 0.0159 |              |             3 | JNJ    | 2026-08-04 | Tom Cavanaugh joined Johnson & Johnson in 2017, and has held
```

Keyword search's first two (NVIDIA and Intel) alternate with semantic
search's unrelated passages, and the third Blackwell passage falls out of the
top 5. No passage is in both lists, so first place in either list scores the
same. An application can handle this in two ways:

- Weight the lists: multiply the keyword term by 2 when the query is a name
  or code, the kind of query keyword search answers best.
- Drop a semantic result whose distance is above a cut-off, for example 0.4
  for this model and data. The Blackwell results start at 0.459, the good
  "executive leaving" results at 0.293.

Both are a change to one line of the query. Pick the numbers by running your
own queries, the way this workshop does, not from this example.

#### Your turn

Hybrid search needs a query vector, so in SQL it works with the 8 queries in
`sec8k_queries`. Try `raised full-year guidance` and `quarterly dividend`:
change the `\set` block of the last query, paste both blocks again, and
compare each result with steps 02 and 03.

A query that isn't in the table still runs. The semantic list is empty, and
the result is the keyword ranking alone. To search with your own words, use
`search.py` in step 8.

### 8. Search with your own words (Python)

Steps 03 and 04 search by meaning only with the 8 queries in `sec8k_queries`,
because SQL can't run the embedding model. `search.py` can. It embeds the text
you type with the same model and settings that made the stored vectors, and
runs the SQL of steps 02 to 04 with your vector as a parameter. The SQL is
written out at the top of the file. Python only embeds, sends the SQL and
prints.

In a second terminal, go to the workshop directory and set the same connection
variables as in step 1:

```bash
cd TigerData-Workshops/Market-News-Search-Workshop
export PGHOST=127.0.0.1 PGPORT=5433 PGUSER=postgres PGDATABASE=postgres PGPASSWORD='choose-a-password'
```

Create a Python environment and install the packages, once:

```bash
python3.12 -m venv .venv
.venv/bin/pip install -r requirements.txt
```

Search. The first run downloads the model (about 0.5 GB) into `_data/models/`:

```bash
.venv/bin/python search.py "the CEO is stepping down for health reasons"
```

It prints the three rankings:

```
Keyword (BM25, lower score is better)
 score | ticker |   filed    |    items    |                                         passage
-------+--------+------------+-------------+------------------------------------------------------------------------------------------
 -7.94 | CRM    | 2026-08-05 | {5.02}      | Srini Tallapragada has decided to [step] down from his role as President
 -7.57 | UNH    | 2026-07-16 | {2.02,9.01} | Optum [Health] > $2,275 > $2,215 Optum Insight
 -7.18 | PFE    | 2026-08-04 | {2.02,9.01} | Announced Dave Denton will [step] down from his current role as Chief
 -7.12 | AMD    | 2026-08-19 | {5.02,9.01} | Joseph Householder, who is [stepping] down after more than 11 years
 -6.63 | LLY    | 2026-08-05 | {2.02,9.01} | world's most significant [health] challenges: redefining diabetes care; treating obesity

Semantic (cosine distance, lower is closer)
 distance | ticker |   filed    |      items       |                                           passage
----------+--------+------------+------------------+---------------------------------------------------------------------------------------------
    0.270 | JNJ    | 2026-08-04 | {5.02,9.01}      | Document Exhibit 99.1 Media contact: media-relations@its.jnj
    0.271 | HD     | 2026-08-12 | {5.02,7.01,9.01} | Announces Interim Management Plans While [CEO] Takes Temporary Medical Leave ATLANTA
    0.282 | NKE    | 2026-08-10 | {5.02}           | Item 5.02. Departure of Directors or Certain Officers; Elect
    0.287 | JNJ    | 2026-08-04 | {5.02,9.01}      | Johnson & Johnson, we believe [health] is everything. Our strength in healthcare innovation
    0.289 | CRM    | 2026-08-05 | {5.02}           | Srini Tallapragada has decided to [step] down from his role as President

Hybrid (Reciprocal Rank Fusion, higher is better)
  rrf   | keyword_rank | semantic_rank | ticker |   filed    |                                       passage
--------+--------------+---------------+--------+------------+--------------------------------------------------------------------------------------
 0.0318 |            1 |             5 | CRM    | 2026-08-05 | Srini Tallapragada has decided to [step] down from his role as President
 0.0298 |            3 |            12 | PFE    | 2026-08-04 | Announced Dave Denton will [step] down from his current role as Chief
 0.0291 |           17 |             2 | HD     | 2026-08-12 | Announces Interim Management Plans While [CEO] Takes Temporary Medical Leave ATLANTA
 0.0284 |           14 |             7 | COP    | 2026-08-11 | Brien named president and [CEO], Ryan Lance to assume transitional executive chair
 0.0260 |           15 |            19 | GE     | 2026-09-22 | Board. GE Aerospace Chairman and [CEO] H. Lawrence Culp, Jr., said
```

Semantic search puts the Home Depot CEO's medical leave second. Keyword search
doesn't have it in its top 5, because the release says "medical leave", not
"health" or "stepping down". Hybrid search keeps it in third place.

Show one ranking, or more rows:

```bash
.venv/bin/python search.py "new credit facility with banks" --mode semantic -k 10
```

With no query, the script asks for one query after another, and an empty line
quits. The model then loads once:

```bash
.venv/bin/python search.py
```

Some to try:

- `strong demand for data center GPUs`: all three agree on AMD and NVIDIA.
- `settling a legal dispute`: Johnson & Johnson's talc litigation update.
- `a company is cutting jobs to save money`: no filing in this data reports
  job cuts (there is no item 2.05). See what each method returns when nothing
  matches: semantic search still returns 5 rows, at larger distances.
- Any of the 8 stored queries, such as `executive leaving the company`: the
  results match steps 03 and 04, because the script's vector for that text is
  the stored one.

`search.py` reads the connection like `reset_demo.sh`: from a `.env` file at
the repository root if there is one, and otherwise from the `PG*` variables in
your shell.

### 9. Start again, or clean up

To rebuild everything in a few seconds, from the workshop directory:

```bash
./reset_demo.sh
```

It reads the connection from a `.env` file at the repository root if there is
one, and otherwise from the `PG*` variables in your shell. It downloads the
data files only if `_data/` doesn't already hold them with the right checksums.

To remove the workshop's tables and keep the database:

```bash
./reset_demo.sh --teardown
```

To remove the container and everything in it:

```bash
docker rm -f market-news-db
```

To remove the Python environment and the downloaded model:

```bash
rm -rf .venv _data/models
```

### Using Tiger Cloud instead of Docker

The same files run unchanged on a Tiger Cloud service with PostgreSQL 18: the
three extensions are available there. Put the service's connection details in
the repository's root `.env` (copy `.env.example`), then run the steps the
same way. The expected outputs match, with one addition: on Tiger Cloud,
`EXPLAIN` prints an extra `Allocated Memory` line.

## Why TigerData for Market News Search

| Challenge | TigerData Solution |
|---|---|
| Exact names, tickers and security descriptions must match | BM25 ranking inside PostgreSQL with `pg_textsearch`, no separate search engine |
| Analysts ask in their own words, not the filing's | Embeddings in a pgvector column, indexed with PRISM from `pg_vectorsearch` |
| Neither method is right for every query | Reciprocal Rank Fusion of both, in one SQL query |
| Search results must join company, event and time data | Passages, embeddings and metadata in one table, queried with ordinary SQL |
| A second system means a second copy of the data to keep in sync | Text, vectors and indexes live in the same database as the rest of the data |

## Data Source

- **Filings:** SEC EDGAR, Form 8-K and 8-K/A filings by 40 large-cap
  companies, accepted 2026-07-01 to 2026-09-29. For each filing the data keeps
  the press release (exhibit 99.1 or 99) if there is one, and otherwise the
  8-K body. Each passage's `url` column links to its source document on
  sec.gov.
- **Embeddings:** [`nomic-ai/nomic-embed-text-v1.5`](https://huggingface.co/nomic-ai/nomic-embed-text-v1.5)
  (Apache 2.0 licence), run locally with
  [fastembed](https://github.com/qdrant/fastembed). 768 dimensions, unit
  length. `search.py` downloads the same model from Hugging Face on first
  use.
- **Rebuilding the data:** `dataset/README.md` describes every step, from the
  EDGAR download to the published files.

## License

This workshop is released under the repository's [LICENSE](../LICENSE).

## Acknowledgments

- The U.S. Securities and Exchange Commission, for EDGAR.
- Nomic AI, for `nomic-embed-text-v1.5`.
- The `pg_textsearch` and `pg_vectorsearch` teams at TigerData.
