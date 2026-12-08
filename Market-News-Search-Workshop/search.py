#!/usr/bin/env python3
"""
search.py: search the 8-K filings with any text.

Steps 03 and 04 can search by meaning only with the 8 queries in
sec8k_queries, because SQL can't run the embedding model. This script can: it
embeds the text you type with the same model and settings that made those
queries, then runs the same SQL as steps 02 to 04 with your vector as a
parameter.

Show all three rankings (keyword, semantic and hybrid):

    python search.py "the CEO is stepping down for health reasons"

Show one ranking, or more rows:

    python search.py "new credit facility with banks" --mode semantic -k 10

Keyword search returns sentences, as step 02 does. Semantic and hybrid
search return passages, as steps 03 and 04 do.

With no query, it asks for one query after another (an empty line quits):

    python search.py

Python embeds the text, sends the SQL and prints the rows. The searches
themselves are the SQL below.
"""
import argparse
import os
import sys
import warnings

warnings.filterwarnings("ignore")
os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
os.environ.setdefault("HF_HUB_VERBOSITY", "error")

import numpy as np
import psycopg2
from dotenv import load_dotenv
from fastembed import TextEmbedding

HERE = os.path.dirname(os.path.abspath(__file__))

# The model that made every embedding in the data files. A query must be
# embedded by the same model, or its distances to the sentences mean nothing.
# nomic-embed-text-v1.5 also expects a task prefix: 'search_query: ' for a
# query, 'search_document: ' for the sentences (dataset/embed.py).
MODEL = "nomic-ai/nomic-embed-text-v1.5"
QUERY_PREFIX = "search_query: "
# Downloaded on first use (about 0.5 GB) and kept here; _data/ is gitignored.
MODEL_CACHE = os.path.join(HERE, "_data", "models")

# ---------------------------------------------------------------------------
# Keyword search: step 02's query. %(q)s is your text.
# ---------------------------------------------------------------------------
KEYWORD_SQL = """
SELECT round((sentence <@> to_bm25query(%(q)s, 'sec8k_sentences_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(sentence, %(q)s) AS sentence
  FROM sec8k_sentences
 WHERE sentence <@> to_bm25query(%(q)s, 'sec8k_sentences_bm25_idx') < 0
 ORDER BY sentence <@> to_bm25query(%(q)s, 'sec8k_sentences_bm25_idx')
 LIMIT %(k)s
"""

# ---------------------------------------------------------------------------
# Semantic search: step 03's passage search, with your text's vector as
# %(v)s. The 50 nearest sentences, grouped by passage: each sentence adds
# 1 / (60 + rank) to its passage's score.
# ---------------------------------------------------------------------------
SEMANTIC_SQL = """
WITH hits AS (
  SELECT passage_id, ticker, accepted_at, sentence, distance,
         row_number() OVER (ORDER BY distance) AS rank
    FROM (SELECT passage_id, ticker, accepted_at, sentence, embedding <=> %(v)s::vector AS distance
            FROM sec8k_sentences
           ORDER BY distance
           LIMIT 50) p
)
SELECT round(sum(1.0 / (60 + rank)), 4)                         AS score,
       count(*)                                                AS hits,
       round(min(distance)::numeric, 3)                        AS best,
       ticker, accepted_at::date                               AS filed,
       (array_agg(sec8k_preview(sentence, 70) ORDER BY rank))[1] AS sentence
  FROM hits
 GROUP BY passage_id, ticker, accepted_at
 ORDER BY score DESC, passage_id
 LIMIT %(k)s
"""

# ---------------------------------------------------------------------------
# Hybrid search: step 04's query. The top 50 sentences of each search; each
# sentence adds 1 / (60 + rank) to its passage's score (Reciprocal Rank
# Fusion).
# ---------------------------------------------------------------------------
HYBRID_SQL = """
WITH keyword AS (
  SELECT id, row_number() OVER (ORDER BY score) AS rank
    FROM (SELECT id, sentence <@> to_bm25query(%(q)s, 'sec8k_sentences_bm25_idx') AS score
            FROM sec8k_sentences
           WHERE sentence <@> to_bm25query(%(q)s, 'sec8k_sentences_bm25_idx') < 0
           ORDER BY score
           LIMIT 50) k
), semantic AS (
  SELECT id, row_number() OVER (ORDER BY distance) AS rank
    FROM (SELECT id, embedding <=> %(v)s::vector AS distance
            FROM sec8k_sentences
           ORDER BY distance
           LIMIT 50) p
), hits AS (
  SELECT id, rank, 'keyword'  AS list FROM keyword
  UNION ALL
  SELECT id, rank, 'semantic' AS list FROM semantic
)
SELECT round(sum(1.0 / (60 + h.rank)), 4)          AS score,
       count(*) FILTER (WHERE h.list = 'keyword')  AS keyword_hits,
       count(*) FILTER (WHERE h.list = 'semantic') AS semantic_hits,
       s.ticker, s.accepted_at::date               AS filed,
       (array_agg(sec8k_highlight(s.sentence, %(q)s) ORDER BY h.rank, h.list, s.id))[1] AS sentence
  FROM hits h
  JOIN sec8k_sentences s USING (id)
 GROUP BY s.passage_id, s.ticker, s.accepted_at
 ORDER BY score DESC, s.passage_id
 LIMIT %(k)s
"""

_model = None


def embed_query(text):
    """The query's 768-dim vector, at unit length like the stored ones, as a pgvector literal."""
    global _model
    if _model is None:
        print(f"Loading {MODEL} (the first run downloads it) ...", file=sys.stderr, flush=True)
        _model = TextEmbedding(MODEL, cache_dir=MODEL_CACHE)
    v = np.array(next(iter(_model.embed([QUERY_PREFIX + text]))), dtype=np.float32)
    v = v / np.linalg.norm(v)
    return "[" + ",".join(f"{x:.7g}" for x in v) + "]"


def connect():
    """Connect like reset_demo.sh: a .env in this directory, else the repo-root .env, else the shell's PG* variables."""
    for path in (os.path.join(HERE, ".env"), os.path.join(HERE, "..", ".env")):
        if os.path.exists(path):
            load_dotenv(path, override=True)
            break
    if not os.environ.get("PGHOST") and os.environ.get("TIMESCALE_SERVICE_URL"):
        return psycopg2.connect(os.environ["TIMESCALE_SERVICE_URL"])
    return psycopg2.connect("")  # libpq reads PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE


def print_table(title, cur):
    """Print the result like psql does, so it reads like the SQL files."""
    cols = [d.name for d in cur.description]
    def text(v):
        if v is None:
            return ""
        if isinstance(v, list):
            return "{" + ",".join(map(str, v)) + "}"  # an array, written the way psql writes it
        return str(v)
    rows = [[text(v) for v in r] for r in cur.fetchall()]
    widths = [max(len(c), *(len(r[i]) for r in rows)) if rows else len(c) for i, c in enumerate(cols)]
    numeric = [bool(rows) and all(r[i].lstrip("-").replace(".", "").isdigit() or r[i] == "" for r in rows)
               for i in range(len(cols))]
    print(f"\n{title}")
    print(" " + " | ".join(c.center(w) for c, w in zip(cols, widths)))
    print("-" + "-+-".join("-" * w for w in widths) + "-")
    for r in rows:
        print(" " + " | ".join(v.rjust(w) if n else v.ljust(w) for v, w, n in zip(r, widths, numeric)))
    if not rows:
        print(" (no rows)")


def search(conn, text, mode, k):
    params = {"q": text, "k": k}
    if mode in ("semantic", "hybrid", "all"):
        params["v"] = embed_query(text)
    with conn.cursor() as cur:
        if mode in ("keyword", "all"):
            cur.execute(KEYWORD_SQL, params)
            print_table("Keyword (BM25, lower score is better)", cur)
        if mode in ("semantic", "all"):
            cur.execute(SEMANTIC_SQL, params)
            print_table("Semantic, by passage (higher score is better)", cur)
        if mode in ("hybrid", "all"):
            cur.execute(HYBRID_SQL, params)
            print_table("Hybrid, by passage (Reciprocal Rank Fusion, higher is better)", cur)
    conn.commit()


def main():
    ap = argparse.ArgumentParser(description="Search the 8-K filings with your own words.")
    ap.add_argument("query", nargs="?", help="what to search for; omit it to be asked")
    ap.add_argument("--mode", choices=["all", "keyword", "semantic", "hybrid"], default="all")
    ap.add_argument("-k", type=int, default=5, help="rows per ranking: sentences for keyword, passages for semantic and hybrid (default 5)")
    args = ap.parse_args()

    conn = connect()
    if args.query:
        print(f'Query: "{args.query}"')
        search(conn, args.query, args.mode, args.k)
        return
    while True:
        try:
            text = input("\nSearch (empty line to quit): ").strip()
        except EOFError:
            break
        if not text:
            break
        search(conn, text, args.mode, args.k)


if __name__ == "__main__":
    main()
