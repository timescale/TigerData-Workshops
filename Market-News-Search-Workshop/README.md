# Market News Search: BM25, PRISM and Hybrid Search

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

The SQL files here run both kinds of search, and the combination of them, in
plain SQL on PostgreSQL, over 23,844 sentences from 103 real 8-K filings by 40
large-cap companies (July to September 2026). Everything runs in a TimescaleDB
Docker container on your machine, with `psql`.

## Search Methods

- **Keyword search with BM25** (`pg_textsearch`): the `bm25` index, its
  settings, the search pattern, and what stemming does and doesn't do.
- **Semantic search with PRISM** (`pg_vectorsearch`): a vector index over
  pgvector embeddings, how to search with SQL only, "more like this", and how
  to see and control what the approximate index misses.
- **Chunking: search sentences, return passages**: why the piece of text you
  embed and the piece you show the reader differ, and how to score a passage
  from its sentences.
- **Hybrid search with Reciprocal Rank Fusion**: both rankings merged into
  one ranking of passages in one SQL query, what fusion fixes, what it can't,
  and a distance cut-off that does.
- **Search with any text**: a small Python script embeds your text and runs
  the same SQL.

## Contents

| File | What it does |
|---|---|
| `01_load.sql` | Creates the extensions and tables, and loads the two data files |
| `02_keyword_search.sql` | Builds the `bm25` index and runs keyword searches |
| `03_semantic_search.sql` | Builds the PRISM index and runs semantic searches |
| `04_hybrid_search.sql` | Combines both with Reciprocal Rank Fusion |
| `search.py` | Keyword, semantic and hybrid search of any text you type (optional, Python) |
| `requirements.txt` | The Python packages `search.py` needs |
| `reset_demo.sh` | Runs all four steps, for a quick rebuild |
| `dataset/` | How the data files were made (maintainers only, see `dataset/README.md`) |

Every SQL file shows the expected output under each query. Steps 5 to 7 below
repeat every statement of the three search files, with an explanation and the
expected output, so you can run a whole file or copy one block at a time.

## Prerequisites

- **Docker** (Docker Desktop on macOS or Windows). The image is about 3 GB.
- **psql**, the PostgreSQL command-line client, installed on your machine.
  Tested with psql 18.4.
  [How to install psql](https://www.tigerdata.com/blog/how-to-install-psql-on-mac-ubuntu-debian-windows).
- **curl** and **gzip**. macOS and Linux include them. Step 01 uses them to
  stream the data (about 37 MB) from S3 into the database.

The four SQL steps need no Python and no embedding model: the embeddings come
with the data. Only the optional last step, `search.py`, needs **Python 3.12**
and about 0.5 GB of disk for the model it downloads. It was tested with 3.12;
on the newest Python releases, pip may not find a build of `onnxruntime`,
which the embedding library needs.

## Data Structure

`sec8k_sentences`: one row per sentence. A press release can run to 4,000
words about a dozen topics. A sentence is usually about one thing, so its
embedding means one thing, and a search can find it precisely. Steps 03 and
04 then return the passage each sentence belongs to, for context.

Each filing was cut into passages of about 350 words on paragraph breaks, each
starting with the filing's title line, "COMPANY: 8-K item names". Each passage
was then split into sentences. `passage_id` and `sentence_number` keep that
order, so the sentences of a passage, joined in order, give back the passage
exactly. The filing columns repeat on each sentence, so every search reads one
table, with no join.

| Column | Type | Meaning |
|---|---|---|
| `id` | `bigint` | 1 to 23,844, in passage and sentence order |
| `passage_id` | `bigint` | `filing_id * 1000 +` the passage's position in the filing |
| `sentence_number` | `int` | Position in the passage, from 1. Sentence 1 is the title line. |
| `filing_id` | `bigint` | SEC accession number, digits only |
| `ticker`, `company` | `text` | The filer |
| `form` | `text` | `8-K`, or `8-K/A` for an amendment |
| `items` | `text[]` | 8-K item numbers, for example `{5.02}` for an officer change |
| `accepted_at` | `timestamptz` | When EDGAR accepted the filing |
| `url` | `text` | The source document on sec.gov |
| `words` | `int` | Words in the sentence |
| `sentence` | `text` | The sentence, with the whitespace that follows it |
| `embedding` | `vector(768)` | `nomic-embed-text-v1.5` embedding of the sentence, rounded to 4 decimal places. Every sentence has one, headings and table cells included. |

Every passage can be rebuilt from its sentences:

```sql
SELECT string_agg(sentence, '' ORDER BY sentence_number) AS passage
  FROM sec8k_sentences
 WHERE passage_id = 35495026000141000;
```

`sec8k_queries`: the 8 queries you can search by meaning, with their
embeddings. SQL can't run the embedding model, so the query vectors were
computed ahead of time with the same model. Keyword search needs no vector, so
there you can type anything.

## Features Used

| Feature | Where | Result |
|---|---|---|
| `bm25` index, `<@>` scoring | Step 02 | Ranked keyword search in one `SELECT` |
| Stemming with `text_config = 'english'` | Step 02 | `repurchased` and `repurchases` match; `buyback` doesn't |
| PRISM index on a pgvector column | Step 03 | Nearest-neighbor search on 768-dim embeddings |
| `CROSS JOIN LATERAL` search pattern | Step 03 | Semantic search with SQL only |
| Lossless sentence split | Step 01 | Search ranks sentences; `string_agg` rebuilds the passage |
| Sentence hits grouped by passage | Step 03 | One row per passage, scored from the ranks of its sentences |
| "More like this" | Step 03 | A sentence's own embedding as the query |
| `prism.rerank_pool`, `prism.nprobe` | Step 03 | The approximate index's misses, measured, and the settings that close them |
| Reciprocal Rank Fusion | Step 04 | Hybrid ranking of passages with a `UNION ALL` and a `GROUP BY` |
| Distance cut-off | Step 04 | Semantic hits that aren't close stop outranking keyword hits |
| Query embedding at search time | `search.py` | Semantic and hybrid search of any text, with the SQL unchanged |

## Getting Started

### 1. Get the files

Clone the repository and go to the `Market-News-Search-Workshop` directory:

```bash
git clone https://github.com/timescale/TigerData-Workshops.git
cd TigerData-Workshops/Market-News-Search-Workshop
```

### 2. Start TimescaleDB in Docker

The `timescale/timescaledb-ha` image includes PostgreSQL 18 with `pgvector`,
`pg_textsearch` and `pg_vectorsearch`. These files need PostgreSQL 18,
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

### 3. Open psql

Start psql in `Market-News-Search-Workshop/`, so `\i` finds the SQL files:

```bash
psql
```

Steps 4 to 7 each match one SQL file. Run them in order, because each step
uses the tables and indexes of the steps before it. Step 4 runs as a whole
file. Steps 5 to 7 can also run one SQL block at a time. To repeat a step, run
its "Start clean" block first.

### 4. Step 01: load the data

```sql
\i 01_load.sql
```

This creates the three extensions, the two tables and two display helpers,
then loads the two data files. psql runs `curl` and `gzip` on your machine and
streams the files from S3 into the tables, so nothing is saved to disk. The
file explains each statement in its comments. Its first check is this summary:

```
 sentences | passages | filings | tickers | first_filed | last_filed
-----------+----------+---------+---------+-------------+------------
     23844 |      724 |     103 |      40 | 2026-07-01  | 2026-09-29
```

Its last checks show the first sentences of one passage, a Home Depot
announcement, and then rebuild that passage from its sentences.

If the download breaks between two rows, psql keeps the rows it received and
reports the error after them. A count below 23,844 sentences means a broken
load: run `\i 01_load.sql` again.

### 5. Step 02: keyword search

You can run this step in one of two ways:

- **All at once.** Run the whole file, and compare each result with the
  expected output below:

  ```sql
  \i 02_keyword_search.sql
  ```

- **Step by step.** Copy each SQL block below into psql, in order, and
  compare the result with the expected output under the block.

Keyword search finds sentences that contain the words of the query, and ranks
them with BM25, the ranking function behind most search engines:

- A sentence that uses a query word more often ranks higher, but each extra
  use counts for less than the one before.
- A rare word counts for more than a common one. "Blackwell" appears in 3 of
  the 23,844 sentences, "company" in 849.
- A long sentence is discounted, so it can't win just by containing more
  words.

`pg_textsearch` adds BM25 to PostgreSQL as an index type, `bm25`, and an
operator, `<@>`, that scores a row against a query.

#### Start clean

```sql
DROP INDEX IF EXISTS sec8k_sentences_bm25_idx;
```

#### Build the bm25 index

| Setting | What it does |
|---|---|
| `text_config = 'english'` | How text becomes terms, with the same configurations as PostgreSQL full-text search. `'english'` lowercases, drops stop words ("the", "of") and stems each word to its root, so "repurchased" and "repurchases" match a query for "repurchase". `'simple'` would keep every word as it is. See [Text Search Configurations](https://www.postgresql.org/docs/18/textsearch-configuration.html) in the PostgreSQL docs for how configurations work and how to list them. |
| `k1 = 1.2` | How fast repeated uses of a word stop adding to the score. Allowed values: 0.1 to 10. 1.2 is the usual default. "How `k1` works", below the table, shows what the values mean. |
| `b = 0.75` | How much a long sentence is discounted, and a short one rewarded. Allowed values: 0 to 1, where 0 means not at all and 1 means fully. 0.75 is the usual default. "How `b` works", below the table, shows what the values mean. |

**How `k1` works.** BM25 scores each query word separately and adds the
results. A word that appears `tf` times in a sentence of average length adds
this much to the score, multiplied by the word's weight (rare words weigh
more):

```
tf × (k1 + 1) / (tf + k1)
```

`k1` sets how fast repeated uses stop counting. The table shows the score for
a word used several times, relative to a single use. These are the ratios
pg_textsearch 1.5.1 returns on a test table with `b = 0`, which takes length
out of the score.

| Uses of the word | k1 = 0.1 | k1 = 1.2 (default) | k1 = 10 |
|---|---|---|---|
| 1 | 1.00 | 1.00 | 1.00 |
| 2 | 1.05 | 1.38 | 1.83 |
| 5 | 1.08 | 1.77 | 3.67 |
| No limit | 1.10 | 2.20 | 11.00 |

- **`k1 = 0.1`:** the first use earns almost the whole score, and more uses add
  almost nothing. A sentence that says "dividend" five times scores only 8%
  higher than one that says it once. The score is close to "contains the word
  or doesn't".
- **`k1 = 1.2`:** repetition helps, but levels off at 2.2 times a single use.
- **`k1 = 10`:** repetition keeps paying for a long time, so a sentence that
  repeats a word ranks much higher.

The extension doesn't accept 0, so a repeated word always counts for at least
a little. A low `k1` fits short text where repeating a word means nothing, such
as titles or product names. A high `k1` fits long documents, where a word that
comes up again and again marks the main topic.

**How `b` works.** A long sentence contains more words, so it matches more
queries by chance. `b` sets how much BM25 discounts it for that. The full
formula replaces `k1` with a value that grows with the sentence's length:

```
tf × (k1 + 1) / (tf + k1 × (1 − b + b × length / average length))
```

At `b = 0` the length term is 1 for every sentence, and length has no effect.
At `b = 1` the length term is the sentence's length relative to the average,
so a sentence twice as long counts its words as if they were half as frequent.
A sentence of exactly average length scores the same at every `b`.

The table shows the score for one use of a word, relative to the same word in
a sentence of average length, with `k1 = 1.2`. These are the ratios
pg_textsearch 1.5.1 returns on a test table with an average length of 4 words.

| Length | b = 0 | b = 0.75 (default) | b = 1 |
|---|---|---|---|
| Half the average | 1.00 | 1.26 | 1.38 |
| The average | 1.00 | 1.00 | 1.00 |
| Twice the average | 1.00 | 0.71 | 0.65 |
| Four times the average | 1.00 | 0.45 | 0.38 |

- **`b = 0`:** length is ignored. A long sentence that mentions "dividend" once
  in a list of topics scores the same as a short one about the dividend.
- **`b = 0.75`:** a sentence four times the average length keeps less than
  half the score for the same word.
- **`b = 1`:** the full discount. Short sentences gain the most.

Sentences in this data are short and uneven: the average is 11.6 words, and
the middle 80% have 2 to 25. At the default `b`, one use of a word scores
about 1.5 times as much in a 2-word line as in a sentence of average length,
and about two-thirds as much in a 25-word sentence. The last search of this
step shows what that does. Lower `b` when length says little about relevance,
for example when every document has a fixed size. Raise it when long
documents keep winning only because they cover more topics.

```sql
CREATE INDEX IF NOT EXISTS sec8k_sentences_bm25_idx
    ON sec8k_sentences
 USING bm25 (sentence)
  WITH (text_config = 'english', k1 = 1.2, b = 0.75);
```

#### Search for a rare word

Blackwell is the name of an NVIDIA chip family. A product name is the easiest
case for keyword search: one rare word, used only where it is meant. Every
keyword search in this step uses the same pattern:

- `sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx')` is the BM25
  score of the sentence for the query. `to_bm25query` names the index, because
  the index holds the word statistics the score needs.
- `WHERE ... < 0` keeps only the matches. Scores are negative, lower is better,
  and a sentence with none of the query's words scores exactly 0.
- `ORDER BY ... LIMIT 5` returns the five best matches, which the index
  returns in score order.
- `sec8k_highlight(sentence, :'q')` is a display helper from step 01. It shows
  the sentence with each of the query's words in `[brackets]`, so you can see
  why it matched. It uses the same `english` configuration as the index, so it
  marks stemmed forms too. It plays no part in the ranking.

`\set` stores the query text in a psql variable, and `:'q'` inserts it as a
quoted string. Paste the `\set` block first, then the query block. To search
for other words, change the `\set` line and paste both blocks again.

```sql
\set q 'Blackwell'
```

```sql
SELECT round((sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(sentence, :'q') AS sentence
  FROM sec8k_sentences
 WHERE sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') < 0
 ORDER BY sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx')
 LIMIT 5;
```

```
 score | ticker |   filed    |    items    |                                           sentence
-------+--------+------------+-------------+-----------------------------------------------------------------------------------------------
 -6.08 | NVDA   | 2026-08-26 | {2.02,9.01} | Revealed that NVIDIA [Blackwell] led across every category in the MLPerf Training
 -5.00 | NVDA   | 2026-08-26 | {2.02,9.01} | products, services and technologies, including [Blackwell] and Vera Rubin, and related trends
 -4.26 | INTC   | 2026-07-23 | {2.02,9.01} | processors, SambaNova RDUs and NVIDIA [Blackwell] GPUs
```

Three sentences use the word, and all three come back: two from NVIDIA's
earnings release, and one from Intel's. Nothing else matches, so the query
returns 3 rows, not 5.

The plan shows the bm25 index does the work:

```sql
EXPLAIN (COSTS OFF)
SELECT id
  FROM sec8k_sentences
 WHERE sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') < 0
 ORDER BY sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx')
 LIMIT 5;
```

```
                                                QUERY PLAN
----------------------------------------------------------------------------------------------------------
 Limit
   ->  Index Scan using sec8k_sentences_bm25_idx on sec8k_sentences
         Order By: (sentence <@> 'sec8k_sentences_bm25_idx:Blackwell'::bm25query)
         Filter: ((sentence <@> 'sec8k_sentences_bm25_idx:Blackwell'::bm25query) < '0'::double precision)
```

On Tiger Cloud the plan has one more line, `Allocated Memory: ...`. It reports
the plan's memory use and changes nothing else.

#### See what the index stores

The index doesn't store your words. It stores the terms `text_config` makes of
them, and the query goes through the same steps. `to_tsvector` shows the
terms:

```sql
SELECT to_tsvector('english', 'repurchased repurchases repurchase buybacks authorization authorized') AS terms;
```

```
                   terms
--------------------------------------------
 'author':5,6 'buyback':4 'repurchas':1,2,3
```

Each term is followed by the positions where it occurs. "repurchased",
"repurchases" and "repurchase" become one term, `repurchas`. "authorization"
and "authorized" become `author`, a stem that also matches the word "author":
stemming is a set of suffix rules, not a dictionary. "buyback" stays a
different term. Stemming joins forms of one word, never two words with the
same meaning, so a query for "repurchase" doesn't find a sentence that says
only "buyback".

#### Where keyword search fails

A query in everyday words is harder. The SEC calls a departing executive an
"Item 5.02" event, and the filings say "resigned", "retire", "depart" or
"succession". They rarely say "leaving".

```sql
\set q 'executive leaving the company'
```

```sql
SELECT round((sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(sentence, :'q') AS sentence
  FROM sec8k_sentences
 WHERE sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') < 0
 ORDER BY sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx')
 LIMIT 5;
```

```
 score | ticker |   filed    |      items       |                                     sentence
-------+--------+------------+------------------+----------------------------------------------------------------------------------
 -7.82 | MCD    | 2026-08-04 | {5.02,7.01,9.01} | Erlinger, who has decided to [leave] the [Company] after more than
 -7.48 | MCD    | 2026-08-04 | {5.02,7.01,9.01} | [leaves] an indelible mark on our culture and business
 -7.28 | PFE    | 2026-08-04 | {2.02,9.01}      | [EXECUTIVE] COMMENTARY
 -7.16 | INTC   | 2026-07-23 | {2.02,9.01}      | culture organizations with the [company]’s innovation and [execution] priorities
 -7.16 | COP    | 2026-08-11 | {5.02,9.01}      | becoming a member of the [company]’s [executive]
```

The first two are about an executive leaving: McDonald's says Erlinger "has
decided to leave the Company", and that he "leaves an indelible mark" ("leave",
"leaves" and "leaving" stem to one term). The other three only share words:
Pfizer's heading "EXECUTIVE COMMENTARY", Intel's "execution" (the same stem as
"executive"), and a ConocoPhillips sentence about someone joining the
executive team. 20 filings carry item 5.02, and keyword search finds only the
few that use the query's words.

Keyword search also can't tell what a word refers to:

```sql
\set q 'company borrowed money by selling bonds'
```

```sql
SELECT round((sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(sentence, :'q') AS sentence
  FROM sec8k_sentences
 WHERE sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') < 0
 ORDER BY sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx')
 LIMIT 5;
```

```
 score  | ticker |   filed    |         items         |                               sentence
--------+--------+------------+-----------------------+----------------------------------------------------------------------
 -12.49 | ORCL   | 2026-09-10 | {2.02,8.01,9.01}      | [Bond]
 -12.49 | ORCL   | 2026-09-14 | {8.01,9.01}           | [Bond]
  -8.83 | TSLA   | 2026-09-29 | {1.01,1.02,2.03,9.01} | [Borrowings] denominated
  -8.48 | AMD    | 2026-08-04 | {2.02,7.01,9.01}      | From time to time, the [Company] may also [sell] or license portions
  -7.80 | AAPL   | 2026-07-30 | {2.02,9.01}           | [Selling], general and administrative
```

The top two are one word on a line of its own: "Bond", the surname of Oracle's
investor-relations contact, Ken Bond, in two press releases. "bonds" stems to
`bond`, the word is rare in this data, and a one-word line gets the largest
length bonus from `b`, so the name wins. The rest share single words: a table
heading in Tesla's credit agreement ("Borrowings denominated"), a licensing
sentence from AMD, and Apple's expense line "Selling, general and
administrative". None says that a company sold bonds: the filings about new
debt say "notes" and "credit agreement". Step 03 runs these two queries again
by meaning.

### 6. Step 03: semantic search

You can run this step in one of two ways:

- **All at once.** Run the whole file, and compare each result with the
  expected output below:

  ```sql
  \i 03_semantic_search.sql
  ```

- **Step by step.** Copy each SQL block below into psql, in order, and
  compare the result with the expected output under the block.

Semantic search ranks sentences by meaning instead of shared words. Each
sentence has an embedding: 768 numbers that the model `nomic-embed-text-v1.5`
computed from its text. Texts with similar meaning get vectors that point in
similar directions, so "executive leaving the company" lands near a sentence
about an officer who "will step down", with no word in common.

The distance between two vectors is the cosine distance, pgvector's `<=>`
operator: 0 for the same direction, 1 for unrelated, 2 for opposite. Smaller
is closer. Comparing a query with every sentence works, but the cost grows
with the table. The PRISM index of `pg_vectorsearch` finds the nearest vectors
without reading them all.

#### Start clean

```sql
DROP INDEX IF EXISTS sec8k_sentences_prism_idx;
```

#### Build the PRISM index

PRISM groups the vectors into clusters with k-means when the index is built. A
search compares the query with the cluster centers first, then reads only the
sentences in the nearest clusters. Reading fewer sentences makes the search
fast, and it is also how a search can miss a sentence (see "PRISM is
approximate" below).

- `vec32_cosine_ops` sets the distance the index serves: cosine, the one the
  model was trained for. The operator class is named after pg_vectorsearch's
  own `vec32` type, which is binary-compatible with pgvector's `vector`, so
  PRISM indexes a pgvector column directly.
- There are no `WITH` options: PRISM sizes itself from the rows that exist at
  build time. Build it after the data is loaded, never on an empty table.
- `max_parallel_maintenance_workers = 0` makes the build serial. k-means starts
  from a sample of the rows, and a parallel build splits the table between
  workers by timing, so its clusters change from build to build. A serial
  build over rows in a fixed order (step 01 runs `CLUSTER` for that) makes the
  same clusters every time, so the results match the expected output below.
  At 23,844 vectors the build takes about 3 seconds.

```sql
SET max_parallel_maintenance_workers = 0;

CREATE INDEX IF NOT EXISTS sec8k_sentences_prism_idx
    ON sec8k_sentences
 USING prism (embedding vec32_cosine_ops);

RESET max_parallel_maintenance_workers;
```

What PRISM decided:

```sql
SELECT name, setting, source
  FROM prism_index_settings('sec8k_sentences_prism_idx')
 WHERE name IN ('dim', 'metric', 'nlist', 'nprobe');
```

```
  name  | setting | source
--------+---------+---------
 dim    | 768     | column
 metric | cosine  | opclass
 nlist  | 169     | auto
 nprobe | 10      | auto
```

`nlist`: the 23,844 sentences are in 169 clusters, about 141 each.
`nprobe`: by default a search reads the 10 clusters nearest the query and
skips the other 159.

#### The search pattern

SQL can't run the embedding model, so these searches use query embeddings
computed ahead of time and stored in `sec8k_queries`. Each search reads the
query's row, then finds the sentences nearest to its vector:

```
FROM sec8k_queries q
CROSS JOIN LATERAL (... ORDER BY p.embedding <=> q.embedding LIMIT 5) p
WHERE q.query = :'q'
```

`LATERAL` lets the inner query use `q.embedding`. `ORDER BY` distance with a
`LIMIT` is what the PRISM index serves. The `sentence` column uses
`sec8k_preview`, a display helper from step 01 that puts the sentence on one
line and cuts it to 80 characters.

If `:'q'` isn't one of the 8 queries, the search returns 0 rows.

The 8 queries you can search by meaning:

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

#### Search by meaning

Keyword search found two sentences about an executive leaving, both from one
McDonald's release that happened to use the word "leave".

```sql
\set q 'executive leaving the company'
```

```sql
SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_preview(p.sentence) AS sentence
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT ticker, accepted_at, items, sentence, embedding <=> q.embedding AS distance
          FROM sec8k_sentences
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';
```

```
 distance | ticker |   filed    | items  |                                     sentence
----------+--------+------------+--------+----------------------------------------------------------------------------------
    0.310 | CRM    | 2026-09-04 | {5.02} | Salesforce, Inc.: Departure or Appointment of Directors or Officers; Compensator
    0.310 | CRM    | 2026-08-05 | {5.02} | Salesforce, Inc.: Departure or Appointment of Directors or Officers; Compensator
    0.310 | CRM    | 2026-09-04 | {5.02} | Salesforce, Inc.: Departure or Appointment of Directors or Officers; Compensator
    0.317 | AAPL   | 2026-09-01 | {5.02} | Apple Inc.: Departure or Appointment of Directors or Officers; Compensatory Arra
    0.317 | AAPL   | 2026-09-01 | {5.02} | Apple Inc.: Departure or Appointment of Directors or Officers; Compensatory Arra
```

The model got the meaning right: "Departure or Appointment of Directors or
Officers" is the SEC's name for item 5.02, the item a company files when an
executive leaves. But the five rows hold only two lines: three copies of
Salesforce's title line and two of Apple's. Copies have the same text, so they
have the same vector and the same distance.

The copies come from how the text was cut (see [Data Structure](#data-structure)).
Every passage starts with its filing's title line, so a filing of 7 passages
has 7 copies of it. For this query, 29 of the 50 nearest sentences are title
lines. The next section fixes this.

#### Search sentences, return passages

Before text can be embedded it has to be cut into pieces, often called chunks.
The size of the piece decides what a search can do:

| Piece | Good at | Bad at |
|---|---|---|
| A sentence | It's about one thing, so its vector means one thing and a search finds it precisely. | It doesn't say which company or event it belongs to, and short lines repeat, as the title lines above do. |
| A passage of about 350 words | It gives the reader context. | Its vector averages every topic in it, so a passage that mentions a departure in one sentence among 30 looks less like the query. |

A common answer is to use both: search the sentences, and return the passage
each one belongs to. `passage_id` makes that one `GROUP BY`. Each passage then
needs one score from its sentences:

- **The best sentence's distance.** The simplest. But the copies of a title
  line tie: three Salesforce passages would score 0.310 each. And a passage
  wins on one heading alone, however little the rest of it says about the
  query.
- **The sentences' ranks, added up.** Take the 50 nearest sentences, and give
  each one 1 / (60 + rank): 0.0164 for the nearest, 0.0091 for the 50th. A
  passage scores the sum for its sentences in the list. A passage with several
  close sentences is about the query, and it beats one with a single close
  line. Every passage of a filing has the title line, so the title adds the
  same amount to each of them, and the rest of the passage decides between
  them. Step 04 uses the same formula, Reciprocal Rank Fusion, to merge keyword
  and semantic results.

The query below uses the second way. `hits` is the number of the passage's
sentences in the 50, `best` is the distance of its nearest one, and `sentence`
is that nearest sentence. `LIMIT 50` sets the size of the list: a longer list
lets more sentences of each passage count, and a list of 1 is the same as
taking the best sentence.

```sql
WITH hits AS (
  SELECT p.*, row_number() OVER (ORDER BY p.distance) AS rank
    FROM sec8k_queries q
   CROSS JOIN LATERAL (
          SELECT passage_id, ticker, accepted_at, sentence, embedding <=> q.embedding AS distance
            FROM sec8k_sentences
           ORDER BY distance
           LIMIT 50) p
   WHERE q.query = :'q'
)
SELECT round(sum(1.0 / (60 + rank)), 4)                         AS score,
       count(*)                                                AS hits,
       round(min(distance)::numeric, 3)                        AS best,
       ticker, accepted_at::date                               AS filed,
       (array_agg(sec8k_preview(sentence, 70) ORDER BY rank))[1] AS sentence
  FROM hits
 GROUP BY passage_id, ticker, accepted_at
 ORDER BY score DESC, passage_id
 LIMIT 5;
```

```
 score  | hits | best  | ticker |   filed    |                                sentence
--------+------+-------+--------+------------+------------------------------------------------------------------------
 0.0407 |    4 | 0.347 | HD     | 2026-08-12 | HOME DEPOT, INC.: Departure or Appointment of Directors or Officers; C
 0.0380 |    3 | 0.327 | NKE    | 2026-08-10 | On August 4, 2026, Johanna Nielsen informed NIKE, Inc. (the “Company”)
 0.0357 |    3 | 0.333 | NFLX   | 2026-07-30 | NETFLIX INC: Departure or Appointment of Directors or Officers; Compen
 0.0351 |    3 | 0.337 | JNJ    | 2026-08-04 | JOHNSON & JOHNSON: Departure or Appointment of Directors or Officers;
 0.0316 |    3 | 0.354 | MCD    | 2026-08-04 | Anderson succeeds Joe Erlinger, who has decided to leave the Company a
```

Five passages, and five departures at five companies: Home Depot's CEO takes
medical leave, a Nike vice president resigns, a Netflix director leaves the
board, a Johnson & Johnson executive vice president retires and McDonald's CEO
leaves. Each passage has 3 or 4 sentences in the 50: its title line, and the
sentences that tell the story. None of the five passages repeats a filing.

The `sentence` column shows each passage's nearest sentence. For three of them
that is the title line, which says what kind of event it is but not who left.
To read a whole passage, rebuild it with `string_agg`, as step 01 does.

```sql
\set q 'company borrowed money by selling bonds'
```

Then run the same passage query again:

```
 score  | hits | best  | ticker |   filed    |                                sentence
--------+------+-------+--------+------------+------------------------------------------------------------------------
 0.0477 |    4 | 0.327 | BA     | 2026-08-28 | Certain of the lenders and their affiliates have performed, and may in
 0.0437 |    4 | 0.334 | CAT    | 2026-09-01 | Borrowers in an aggregate amount of up to $3.5 billion (the “364-Day A
 0.0406 |    3 | 0.306 | AMD    | 2026-08-17 | The Company intends to use the net proceeds from the Offering for gene
 0.0383 |    3 | 0.302 | CAT    | 2026-08-04 | Proceeds from intercompany borrowings (original maturities greater tha
 0.0276 |    2 | 0.319 | BA     | 2026-08-28 | On August 24, 2026, The Boeing Company (“Boeing”) entered into a $3.0
```

No Ken Bond: the model reads "bonds" as debt, from the words around it. All
five passages are about borrowing. Two are on Boeing's new $3.0 billion credit
agreement with its banks, and one on Caterpillar's $3.5 billion credit
facility. AMD's passage is on its notes offering, the one case of debt sold to
investors. The fourth row is Caterpillar's cash-flow statement, with lines for
borrowings and debt issued.

#### Where semantic search fails

A rare name is the reverse case. The model has no meaning for "Blackwell" that
ties it to NVIDIA's chips in these filings. First the nearest sentences, with
the sentence query from "Search by meaning":

```sql
\set q 'Blackwell'
```

```
 distance | ticker |   filed    |      items       |                                     sentence
----------+--------+------------+------------------+----------------------------------------------------------------------------------
    0.356 | NVDA   | 2026-08-26 | {2.02,9.01}      | •Revealed that NVIDIA Blackwell led across every category in the MLPerf Training
    0.421 | HD     | 2026-08-12 | {5.02,7.01,9.01} | In his role as independent lead director, Greg Brenneman will chair the board du
    0.440 | NVDA   | 2026-08-26 | {2.02,9.01}      | Certain statements in this press release including, but not limited to, statemen
    0.441 | ORCL   | 2026-09-10 | {2.02,8.01,9.01} | ken.bond@oracle.com
    0.441 | ORCL   | 2026-09-14 | {8.01,9.01}      | ken.bond@oracle.com
```

NVIDIA's MLPerf sentence comes first, at 0.356: it also says "NVIDIA" and
"MLPerf", which the model does know. The third row, NVIDIA's forward-looking
statements, names Blackwell too, but at 0.440 it is no closer than the rows
around it. Intel's Blackwell sentence is missing, and the other three rows have
nothing to do with chips: a Home Depot board change, and Oracle's
investor-relations email address twice. Their distances tell you: 0.42 and
above, against 0.31 for the nearest "executive leaving" sentence. Semantic
search always returns its `LIMIT`, even when nothing is close. It never says
"no match".

The passage query does worse:

```
 score  | hits | best  | ticker |   filed    |                                sentence
--------+------+-------+--------+------------+------------------------------------------------------------------------
 0.0416 |    3 | 0.446 | BAC    | 2026-07-24 | jocelyn.seidenfeld@bofa.com
 0.0373 |    3 | 0.441 | ORCL   | 2026-09-14 | ken.bond@oracle.com
 0.0292 |    2 | 0.447 | JPM    | 2026-07-23 | Consent of Simpson Thacher & Bartlett LLP (included as part of Exhibit
 0.0283 |    2 | 0.421 | HD     | 2026-08-12 | In his role as independent lead director, Greg Brenneman will chair th
 0.0275 |    2 | 0.441 | ORCL   | 2026-09-10 | ken.bond@oracle.com
```

None of these passages mentions Blackwell. Each has two or three sentences in
the 50, all at 0.42 or more: contact lines, a law firm's consent, the Home
Depot board sentence. The two NVIDIA passages that name Blackwell have one
sentence each in the list, and two weak sentences add up to more than one close
one. Adding up ranks counts every sentence in the 50, close or not. When a
query has only a few real matches, the passages with many weak ones win. Step
04 adds keyword search, which finds the word, and shows two ways to stop the
weak matches.

#### More like this

Any sentence's embedding works as a query, so semantic search can find
passages like one you already have, with no query text at all. This search
starts from sentence 6924 of step 01, Home Depot's headline "The Home Depot
Announces Interim Management Plans While CEO Takes Temporary Medical Leave".

The nearest sentences are the rest of the same Home Depot announcement. To find
the same kind of event at other companies, the `WHERE` drops Home Depot's rows.
It drops them after the scan has picked its rows, so the inner `LIMIT` is 100,
not 50: Home Depot's own sentences take some of the places. `rank` counts only
the rows that are left, because PostgreSQL applies `WHERE` before it computes
`row_number()`.

```sql
WITH hits AS (
  SELECT p.*, row_number() OVER (ORDER BY p.distance) AS rank
    FROM sec8k_sentences src
   CROSS JOIN LATERAL (
          SELECT passage_id, ticker, accepted_at, sentence, embedding <=> src.embedding AS distance
            FROM sec8k_sentences
           ORDER BY distance
           LIMIT 100) p
   WHERE src.id = 6924
     AND p.ticker <> src.ticker
)
SELECT round(sum(1.0 / (60 + rank)), 4)                         AS score,
       count(*)                                                AS hits,
       round(min(distance)::numeric, 3)                        AS best,
       ticker, accepted_at::date                               AS filed,
       (array_agg(sec8k_preview(sentence, 70) ORDER BY rank))[1] AS sentence
  FROM hits
 GROUP BY passage_id, ticker, accepted_at
 ORDER BY score DESC, passage_id
 LIMIT 5;
```

```
 score  | hits | best  | ticker |   filed    |                                sentence
--------+------+-------+--------+------------+------------------------------------------------------------------------
 0.0618 |    5 | 0.289 | NKE    | 2026-08-10 | There are no arrangements or understandings between Mr. Denton and any
 0.0460 |    4 | 0.297 | AAPL   | 2026-09-01 | In the event of Mr. Cook’s termination due to retirement on or
 0.0449 |    4 | 0.302 | CRM    | 2026-08-05 | The Transition Period may be terminated earlier by the Company for cau
 0.0353 |    3 | 0.316 | CRM    | 2026-09-04 | Salesforce, Inc.: Departure or Appointment of Directors or Officers; C
 0.0301 |    3 | 0.314 | AMD    | 2026-07-01 | ADVANCED MICRO DEVICES INC: Departure or Appointment of Directors or O
```

The first three are executive changes at other companies: Nike's new chief
financial officer, Apple's terms for Tim Cook's move to Executive Chair, and a
Salesforce executive who steps down. The last two match mostly through their
title line: they are item 5.02 filings, which also covers compensation, and
these two are about a Salesforce savings plan and AMD's share awards. Nobody
leaves in them.

#### PRISM is approximate

A PRISM search reads only the clusters nearest the query, then re-ranks a pool
of candidates with exact distances. A true neighbor can sit in a cluster the
search skipped, or fall outside the pool. To see the exact answer, turn index
scans off: the database then computes all 23,844 distances.

```sql
\set q 'raised full-year guidance'
```

With the index:

```sql
SELECT round(p.distance::numeric, 4) AS distance, p.id, p.ticker, sec8k_preview(p.sentence, 40) AS sentence
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT id, ticker, sentence, embedding <=> q.embedding AS distance
          FROM sec8k_sentences
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';
```

```
 distance |  id   | ticker |                 sentence
----------+-------+--------+------------------------------------------
   0.2831 | 15384 | COP    | All full-year guidance items remain unch
   0.2869 | 14081 | CRM    | Full Year FY27 Guidance
   0.2924 | 17236 | ORCL   | Guidance for Full FY 2027
   0.2949 |  1461 | GE     | Culp continued, “Given our exceptional y
   0.2996 | 15342 | COP    | •Reaffirmed full-year guidance items.
```

Exact, with every distance computed:

```sql
SET enable_indexscan = off;

SELECT round(p.distance::numeric, 4) AS distance, p.id, p.ticker, sec8k_preview(p.sentence, 40) AS sentence
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT id, ticker, sentence, embedding <=> q.embedding AS distance
          FROM sec8k_sentences
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';

RESET enable_indexscan;
```

```
 distance |  id   | ticker |                 sentence
----------+-------+--------+------------------------------------------
   0.2831 | 15384 | COP    | All full-year guidance items remain unch
   0.2869 | 14081 | CRM    | Full Year FY27 Guidance
   0.2900 | 20428 | KO     | Full Year 2026 Guidance
   0.2924 | 17236 | ORCL   | Guidance for Full FY 2027
   0.2949 |  1461 | GE     | Culp continued, “Given our exceptional y
```

The index scan missed the third-closest sentence, Coca-Cola's heading "Full
Year 2026 Guidance" at 0.2900, and returned ConocoPhillips' "Reaffirmed
full-year guidance items" at 0.2996 in its place, farther than any row of the
exact top 5. Over the 8 queries, the default settings return 37 of the 40 exact
top-5 rows. The other two misses are both in 'quarterly dividend'.

Two settings close the gap, each measured on these 8 queries:

| Setting | Effect |
|---|---|
| `SET prism.rerank_pool = -1` | Re-ranks every candidate from the clusters the search reads, not a pool sized from the `LIMIT`. 40 of 40. |
| `SET prism.nprobe = 40` | Reads the 40 clusters nearest the query instead of 10. 40 of 40; `nprobe = 20` gives 39 of 40. |

The passage searches take the top 50 sentences, and a longer list misses more:
at `LIMIT 50` the default settings return 350 of the 400 exact rows, and
`nprobe = 40` returns 397.

On a laptop, the 8 searches took about 3 ms with the default settings, 5 ms
with `nprobe = 40`, and about 420 ms with every distance computed or with
`rerank_pool = -1`. The index saves more as the table grows: at millions of rows, reading every vector
is too slow. There, measure the miss rate on your own queries before you
choose the settings: compare the indexed result with the result under
`enable_indexscan = off`, as above.

### 7. Step 04: hybrid search

You can run this step in one of two ways:

- **All at once.** Run the whole file, and compare each result with the
  expected output below:

  ```sql
  \i 04_hybrid_search.sql
  ```

- **Step by step.** Copy each SQL block below into psql, in order, and
  compare the result with the expected output under the block.

Steps 02 and 03 failed in opposite places. Keyword search found "Blackwell"
and missed the executives who left in other words. Semantic search found the
executives, and for "Blackwell" returned noise. Hybrid search runs both and
merges the two rankings into one.

The scores can't be merged directly: a BM25 score of -9.2 and a cosine
distance of 0.31 measure different things on different scales. Reciprocal
Rank Fusion (RRF) uses only each sentence's rank in each list:

```
rrf = sum over the lists of 1 / (60 + rank)
```

First place in one list is worth 1/61 = 0.0164. Fifth place in both lists is
worth 2/65 = 0.0308. So a sentence that both searches rank well beats one that
only one search ranks first. The constant 60 comes from the paper that
introduced RRF (Cormack, Clarke and Büttcher, SIGIR 2009). It keeps the gap
between rank 1 and rank 2 small, so one list can't dominate.

Step 03 used the same sum to turn a list of sentences into a list of passages.
Hybrid search does both at once: each list gives each of its sentences
1 / (60 + rank), and each passage adds up what its sentences got from both
lists. The result is one row per passage, as in step 03.

#### Fuse the two rankings

The query has three common table expressions:

| CTE | What it returns |
|---|---|
| `keyword` | The top 50 sentences by BM25, with their rank (the pattern of step 02) |
| `semantic` | The top 50 sentences by cosine distance, with their rank (the pattern of step 03) |
| `hits` | Both lists in one, with a column that says which list |

The final `SELECT` groups the hits by passage and adds up 1 / (60 + rank).
`keyword_hits` and `semantic_hits` count the passage's sentences in each list.
A sentence in both lists counts in both, and adds to the score twice. The
`sentence` column shows the passage's best-ranked sentence through
`sec8k_highlight` from step 01, as step 02 does: the query's words are in
`[brackets]`, and a sentence with none of them shows its first 80 characters.
Apart from that display helper, the query needs no function and no extension
beyond the two indexes, so it runs from any application that can send SQL.
`ORDER BY` ends with `passage_id` so that equal scores always list in the same
order.

```sql
\set q 'raised full-year guidance'
```

```sql
WITH keyword AS (
  SELECT id, row_number() OVER (ORDER BY score) AS rank
    FROM (SELECT id, sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') AS score
            FROM sec8k_sentences
           WHERE sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') < 0
           ORDER BY score
           LIMIT 50) k
), semantic AS (
  SELECT p.id, row_number() OVER (ORDER BY p.distance) AS rank
    FROM sec8k_queries q
   CROSS JOIN LATERAL (
          SELECT id, embedding <=> q.embedding AS distance
            FROM sec8k_sentences
           ORDER BY distance
           LIMIT 50) p
   WHERE q.query = :'q'
), hits AS (
  SELECT id, rank, 'keyword'  AS list FROM keyword
  UNION ALL
  SELECT id, rank, 'semantic' AS list FROM semantic
)
SELECT round(sum(1.0 / (60 + h.rank)), 4)          AS score,
       count(*) FILTER (WHERE h.list = 'keyword')  AS keyword_hits,
       count(*) FILTER (WHERE h.list = 'semantic') AS semantic_hits,
       s.ticker, s.accepted_at::date               AS filed,
       (array_agg(sec8k_highlight(s.sentence, :'q') ORDER BY h.rank, h.list, s.id))[1] AS sentence
  FROM hits h
  JOIN sec8k_sentences s USING (id)
 GROUP BY s.passage_id, s.ticker, s.accepted_at
 ORDER BY score DESC, s.passage_id
 LIMIT 5;
```

```
 score  | keyword_hits | semantic_hits | ticker |   filed    |                                          sentence
--------+--------------+---------------+--------+------------+--------------------------------------------------------------------------------------------
 0.0973 |            4 |             4 | CRM    | 2026-08-26 | [Full] [Year] FY27 [Guidance]
 0.0842 |            5 |             2 | PFE    | 2026-08-04 | updated [full]-[year] 2026 [guidance] reflects the continued strength of and confidence
 0.0707 |            3 |             3 | CRM    | 2026-08-26 | [Raises] [full] [year] FY27 subscription and support revenue growth [guidance] to slightly
 0.0618 |            3 |             2 | LLY    | 2026-08-05 | Increased 2026 [full]-[year] revenue [guidance] to be in the range
 0.0611 |            2 |             2 | GE     | 2026-07-16 | services growth drives strong 2Q, [raising] [full]-[year] [guidance] across the board
```

Four of the five passages report raised guidance: Pfizer raises its full-year
revenue guidance by $500 million, Salesforce raises its revenue guidance, Lilly
increases its revenue guidance, and GE raises its guidance "across the board".
Each has sentences in both lists.

The first row is Salesforce's guidance section, the passage after its
highlights. Most of its 8 hits are headings ("Full Year FY27 Guidance") and
lines that keep guidance where it was ("Maintains full year FY27 operating cash
flow growth guidance"). It shares many words with the query and is close in
meaning, so it ranks first without saying the guidance went up. Adding up hits
favors a passage that has many of them, as step 03 showed.

#### The lists agree on passages

At the sentence level, keyword and semantic search often find different
things. For 'executive leaving the company', the two top-50 lists share 3
sentences. Keyword search finds the sentences that use the words, and semantic
search finds the title lines and the sentences that say it in other words. The
two kinds of sentence often sit in the same passage: the same two lists share
15 passages, and hybrid search ranks those first.

```sql
\set q 'executive leaving the company'
```

Then run the same hybrid query again:

```
 score  | keyword_hits | semantic_hits | ticker |   filed    |                                          sentence
--------+--------------+---------------+--------+------------+--------------------------------------------------------------------------------------------
 0.0793 |            3 |             4 | HD     | 2026-08-12 | board during Decker’s [leave]
 0.0634 |            3 |             2 | NVDA   | 2026-07-02 | Ajay K. Puri, [Executive] Vice President, Worldwide Field Operations of NVIDIA Corporation
 0.0605 |            2 |             3 | MCD    | 2026-08-04 | Erlinger, who has decided to [leave] the [Company] after more than
 0.0492 |            1 |             3 | NKE    | 2026-08-10 | Nielsen informed NIKE, Inc. (the “[Company]”) of her intent to resign
 0.0451 |            1 |             3 | JNJ    | 2026-08-04 | JOHNSON & JOHNSON: Departure or Appointment of Directors or Officers; Compensato
```

Five departures, and each passage has sentences from both lists: Home Depot's
CEO on medical leave, an NVIDIA executive vice president who retires, a
McDonald's CEO who "decided to leave the Company", a Nike vice president who
resigns, and a Johnson & Johnson executive vice president who retires. Keyword
search found the words "leave", "executive" and "company" in them. Semantic
search found the title lines and the sentences that say "resign" or "retire".

#### What fusion can't fix

RRF gives both lists the same weight. When one list runs out of good results
and the other doesn't, the noise from the first fills the gaps.

```sql
\set q 'Blackwell'
```

Then run the same hybrid query again:

```
 score  | keyword_hits | semantic_hits | ticker |   filed    |                                           sentence
--------+--------------+---------------+--------+------------+-----------------------------------------------------------------------------------------------
 0.0416 |            0 |             3 | BAC    | 2026-07-24 | jocelyn.seidenfeld@bofa.com
 0.0373 |            0 |             3 | ORCL   | 2026-09-14 | ken.bond@oracle.com
 0.0328 |            1 |             1 | NVDA   | 2026-08-26 | Revealed that NVIDIA [Blackwell] led across every category in the MLPerf Training
 0.0320 |            1 |             1 | NVDA   | 2026-08-26 | products, services and technologies, including [Blackwell] and Vera Rubin, and related trends
 0.0292 |            0 |             2 | JPM    | 2026-07-23 | Consent of Simpson Thacher & Bartlett LLP (included as part of Exhibit 5.1).
```

Both NVIDIA passages that name Blackwell are here, with one sentence from each
list, but they are third and fourth. Bank of America's and Oracle's contact
lines come first, with three semantic hits each and no keyword hit. Keyword
search stops at 3 sentences, because only 3 use the word; semantic search
always returns 50, close or not. Intel's Blackwell sentence, the third keyword
hit, is in a passage below these five.

An application can handle this in two ways:

- **Weight the lists.** Multiply the keyword term by 2 when the query is a name
  or code, the kind of query keyword search answers best. Measured on this
  data, that puts both NVIDIA passages first for 'Blackwell'. For 'executive
  leaving the company' it also brings in AMD's salary table and Home Depot's
  share grants, so it needs a rule for when to use it.
- **Drop the semantic hits that aren't close.** A distance cut-off. The query
  below is the same as the one above, with one more line in `semantic`:
  `AND p.distance < 0.4`.

```sql
WITH keyword AS (
  SELECT id, row_number() OVER (ORDER BY score) AS rank
    FROM (SELECT id, sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') AS score
            FROM sec8k_sentences
           WHERE sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') < 0
           ORDER BY score
           LIMIT 50) k
), semantic AS (
  SELECT p.id, row_number() OVER (ORDER BY p.distance) AS rank
    FROM sec8k_queries q
   CROSS JOIN LATERAL (
          SELECT id, embedding <=> q.embedding AS distance
            FROM sec8k_sentences
           ORDER BY distance
           LIMIT 50) p
   WHERE q.query = :'q'
     AND p.distance < 0.4
), hits AS (
  SELECT id, rank, 'keyword'  AS list FROM keyword
  UNION ALL
  SELECT id, rank, 'semantic' AS list FROM semantic
)
SELECT round(sum(1.0 / (60 + h.rank)), 4)          AS score,
       count(*) FILTER (WHERE h.list = 'keyword')  AS keyword_hits,
       count(*) FILTER (WHERE h.list = 'semantic') AS semantic_hits,
       s.ticker, s.accepted_at::date               AS filed,
       (array_agg(sec8k_highlight(s.sentence, :'q') ORDER BY h.rank, h.list, s.id))[1] AS sentence
  FROM hits h
  JOIN sec8k_sentences s USING (id)
 GROUP BY s.passage_id, s.ticker, s.accepted_at
 ORDER BY score DESC, s.passage_id
 LIMIT 5;
```

```
 score  | keyword_hits | semantic_hits | ticker |   filed    |                                           sentence
--------+--------------+---------------+--------+------------+-----------------------------------------------------------------------------------------------
 0.0328 |            1 |             1 | NVDA   | 2026-08-26 | Revealed that NVIDIA [Blackwell] led across every category in the MLPerf Training
 0.0161 |            1 |             0 | NVDA   | 2026-08-26 | products, services and technologies, including [Blackwell] and Vera Rubin, and related trends
 0.0159 |            1 |             0 | INTC   | 2026-07-23 | processors, SambaNova RDUs and NVIDIA [Blackwell] GPUs
```

Only three passages are left, and each has a sentence that names Blackwell:
NVIDIA's two and Intel's. The cut-off removed every semantic hit except
NVIDIA's MLPerf sentence, at 0.356.

The same cut-off changes little for the other two queries of this step.
'executive leaving the company' gives the same five passages, because its 50
nearest sentences are all at 0.370 or less. 'raised full-year guidance' gives
the same five passages, with GE and Lilly in swapped places. 0.4 fits this
model and this data. A different model spreads distances differently, so
measure the cut-off on your own queries.

#### Other queries

Hybrid search needs a query vector, so it works with the 8 queries in
`sec8k_queries`. Set `q` to `'quarterly dividend'` or
`'share repurchase authorization'`, run the query again, and compare the
result with steps 02 and 03. A query that isn't in the table still runs: the
semantic list is empty, and the result is the keyword ranking alone. To search
with any text, use `search.py` (step 8).

### 8. Search with your own words (Python)

Steps 03 and 04 search by meaning only with the 8 queries in `sec8k_queries`,
because SQL can't run the embedding model. `search.py` can. It embeds the text
you type with the same model and settings that made the stored vectors, and
runs the SQL of steps 02 to 04 with your vector as a parameter. Keyword search
returns sentences, as in step 02. Semantic and hybrid search return passages,
as in steps 03 and 04. The SQL is
written out at the top of the file. Python only embeds, sends the SQL and
prints.

In a second terminal, go to `Market-News-Search-Workshop/` and set the same
connection variables as in step 2:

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
 score | ticker |   filed    |    items    |                                         sentence
-------+--------+------------+-------------+-----------------------------------------------------------------------------------------
 -9.06 | C      | 2026-07-14 | {2.02,9.01} | CHAIR AND [CEO]
 -9.01 | ABBV   | 2026-09-03 | {7.01,9.01} | Apogee acquisition is an important [step]
 -8.50 | UNH    | 2026-07-16 | {2.02,9.01} | United [Health] Foundation The United [Health] Foundation has been refreshed, expanding
 -8.47 | WMT    | 2026-08-20 | {2.02,9.01} | President and [CEO], Walmart
 -8.22 | MRK    | 2026-08-04 | {2.02,9.01} | Animal [Health]

Semantic, by passage (higher score is better)
 score  | hits |  best | ticker |   filed    |                                sentence
--------+------+-------+--------+------------+------------------------------------------------------------------------
 0.0658 |    5 | 0.287 | JNJ    | 2026-08-04 | NEW BRUNSWICK, N.J. — August 4, 2026 — Johnson & Johnson (NYSE: JNJ) t
 0.0526 |    4 | 0.259 | COP    | 2026-08-11 | Lance will retire as president and CEO
 0.0519 |    4 | 0.257 | HD     | 2026-08-12 | ATLANTA, Aug. 12, 2026 – The Home Depot®, the world's largest home imp
 0.0467 |    4 | 0.313 | GE     | 2026-09-22 | He is the former Chairman and CEO of Northrop Grumman Corporation and
 0.0347 |    3 | 0.319 | AAPL   | 2026-09-01 | of CEO, and Tim Cook’s new compensation arrangement in connection with

Hybrid, by passage (Reciprocal Rank Fusion, higher is better)
 score  | keyword_hits | semantic_hits | ticker |   filed    |                                     sentence
--------+--------------+---------------+--------+------------+----------------------------------------------------------------------------------
 0.0810 |            2 |             4 | COP    | 2026-08-11 | will retire as president and [CEO]
 0.0658 |            0 |             5 | JNJ    | 2026-08-04 | NEW BRUNSWICK, N.J. — August 4, 2026 — Johnson & Johnson (NYSE: JNJ) today annou
 0.0633 |            1 |             4 | HD     | 2026-08-12 | announced that chair, president and [CEO] Ted Decker will take a temporary
 0.0569 |            1 |             4 | GE     | 2026-09-22 | former Chairman and [CEO] of Northrop Grumman Corporation and serves
 0.0442 |            1 |             3 | AAPL   | 2026-09-01 | [CEO], and Tim Cook’s new compensation arrangement in connection with
```

Semantic search returns five passages about changes at the top: a Johnson &
Johnson executive vice president retires, ConocoPhillips' CEO retires, Home
Depot's CEO takes medical leave, GE's board elects a new independent lead
director, and Apple's CEO moves to Executive Chair. Keyword search returns
short headings and job titles that share one word with the query, such as
"CHAIR AND CEO" and "Animal Health": they are rare words in short lines, which
BM25 rewards. Hybrid search puts ConocoPhillips first, because both lists
found sentences in that passage, then the other four passages of the semantic
ranking.

Show one ranking, or more rows:

```bash
.venv/bin/python search.py "new credit facility with banks" --mode semantic -k 10
```

With no query, the script asks for one query after another, and an empty line
quits. The model then loads once:

```bash
.venv/bin/python search.py
```

Other queries, and what they return:

- `strong demand for data center GPUs`: all three rankings put AMD's second
  quarter first, with its data center revenue up 107%, and NVIDIA follows.
- `settling a legal dispute`: semantic and hybrid search put two passages on
  Johnson & Johnson's talc litigation settlement first. Keyword search puts
  risk-factor text about "legal disputes" first.
- `a company is cutting jobs to save money`: no filing in this data reports
  job cuts (there is no item 2.05). See what each method returns when nothing
  matches: keyword search finds "Tax Cuts and Jobs", and semantic search
  returns cost-cutting passages, with their nearest sentences at 0.31 and
  more.
- Any of the 8 stored queries, such as `executive leaving the company`: the
  results match steps 03 and 04, because the script's vector for that text is
  the stored one.

`search.py` reads the connection like `reset_demo.sh`: from a `.env` file at
the repository root if there is one, and otherwise from the `PG*` variables in
your shell.

### 9. Start again, or clean up

To rebuild everything in a few seconds, from `Market-News-Search-Workshop/`:

```bash
./reset_demo.sh
```

It reads the connection from a `.env` file at the repository root if there is
one, and otherwise from the `PG*` variables in your shell.

To remove the `sec8k_*` tables and the `sec8k_preview` and `sec8k_highlight`
functions, and keep the database:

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

## Data Source

- **Filings:** SEC EDGAR, Form 8-K and 8-K/A filings by 40 large-cap
  companies, accepted 2026-07-01 to 2026-09-29. For each filing the data keeps
  the press release (exhibit 99.1 or 99) if there is one, and otherwise the
  8-K body. Each sentence's `url` column links to its source document on
  sec.gov.
- **Embeddings:** [`nomic-ai/nomic-embed-text-v1.5`](https://huggingface.co/nomic-ai/nomic-embed-text-v1.5)
  (Apache 2.0 license), run locally with
  [fastembed](https://github.com/qdrant/fastembed). 768 dimensions, unit
  length. `search.py` downloads the same model from Hugging Face on first
  use.
- **Rebuilding the data:** `dataset/README.md` describes every step, from the
  EDGAR download to the published files.

## License

These files are released under the repository's [LICENSE](../LICENSE).

## Acknowledgments

- The U.S. Securities and Exchange Commission, for EDGAR.
- Nomic AI, for `nomic-embed-text-v1.5`.
- The `pg_textsearch` and `pg_vectorsearch` teams at TigerData.
