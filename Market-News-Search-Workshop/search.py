#!/usr/bin/env python3
"""
search.py: search the 8-K passages with your own words.

Steps 03 and 04 can search by meaning only with the 8 queries in
sec8k_queries, because SQL can't run the embedding model. This script can: it
embeds the text you type with the same model and settings that made those
queries, then runs the same SQL as steps 02 to 04 with your vector as a
parameter.

Show all three rankings (keyword, semantic and hybrid):

    python search.py "the CEO is stepping down for health reasons"

Show one ranking, or more rows:

    python search.py "new credit facility with banks" --mode semantic -k 10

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
# embedded by the same model, or its distances to the passages mean nothing.
# nomic-embed-text-v1.5 also expects a task prefix: 'search_query: ' for a
# query, 'search_document: ' for the passages (dataset/embed.py).
MODEL = "nomic-ai/nomic-embed-text-v1.5"
QUERY_PREFIX = "search_query: "
# Downloaded on first use (about 0.5 GB) and kept here; _data/ is gitignored.
MODEL_CACHE = os.path.join(HERE, "_data", "models")

# ---------------------------------------------------------------------------
# Keyword search: step 02's query. %(q)s is your text.
# ---------------------------------------------------------------------------
KEYWORD_SQL = """
SELECT round((content <@> to_bm25query(%(q)s, 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, %(q)s) AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(%(q)s, 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(%(q)s, 'sec8k_passages_bm25_idx')
 LIMIT %(k)s
"""

# ---------------------------------------------------------------------------
# Semantic search: step 03's inner query, with your text's vector as %(v)s.
# Step 03 reads the vector from sec8k_queries with a LATERAL join, so that a
# mistyped query can't hand PRISM a NULL vector. Here the vector is always the
# one this script just computed, so the plain ORDER BY is safe.
# ---------------------------------------------------------------------------
SEMANTIC_SQL = """
SELECT round((embedding <=> %(v)s::vector)::numeric, 3) AS distance,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, %(q)s) AS passage
  FROM sec8k_passages
 ORDER BY embedding <=> %(v)s::vector
 LIMIT %(k)s
"""

# ---------------------------------------------------------------------------
# Hybrid search: step 04's query. The top 20 of each search, merged with
# Reciprocal Rank Fusion: each list adds 1 / (60 + rank) for each passage.
# ---------------------------------------------------------------------------
HYBRID_SQL = """
WITH keyword AS (
  SELECT id, row_number() OVER (ORDER BY score) AS rank
    FROM (SELECT id, content <@> to_bm25query(%(q)s, 'sec8k_passages_bm25_idx') AS score
            FROM sec8k_passages
           WHERE content <@> to_bm25query(%(q)s, 'sec8k_passages_bm25_idx') < 0
           ORDER BY score
           LIMIT 20) k
), semantic AS (
  SELECT id, row_number() OVER (ORDER BY distance) AS rank
    FROM (SELECT id, embedding <=> %(v)s::vector AS distance
            FROM sec8k_passages
           ORDER BY distance
           LIMIT 20) s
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
       p.ticker, p.accepted_at::date AS filed, sec8k_highlight(p.content, %(q)s) AS passage
  FROM fused f
  JOIN sec8k_passages p USING (id)
 ORDER BY f.rrf DESC, p.id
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
    """Connect like reset_demo.sh: a workshop .env, else the repo-root .env, else the shell's PG* variables."""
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
            print_table("Semantic (cosine distance, lower is closer)", cur)
        if mode in ("hybrid", "all"):
            cur.execute(HYBRID_SQL, params)
            print_table("Hybrid (Reciprocal Rank Fusion, higher is better)", cur)
    conn.commit()


def main():
    ap = argparse.ArgumentParser(description="Search the 8-K passages with your own words.")
    ap.add_argument("query", nargs="?", help="what to search for; omit it to be asked")
    ap.add_argument("--mode", choices=["all", "keyword", "semantic", "hybrid"], default="all")
    ap.add_argument("-k", type=int, default=5, help="rows per ranking (default 5)")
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
