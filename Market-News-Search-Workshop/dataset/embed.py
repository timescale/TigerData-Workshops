#!/usr/bin/env python3
"""Dataset build, step 3: write embeddings with nomic-embed-text-v1.5 (768 dims).

Maintainer tooling. Attendees never run this: the published files already hold
every embedding, and the workshop itself is SQL only.

    embed.py sentences  embed every row of sec8k_build_sentences that has no embedding (resumable)
    embed.py queries    embed each line of queries.txt into sec8k_build_queries
    embed.py check      re-embed 3 stored sentences and compare with the database

The model wants a task prefix: 'search_document: ' for sentences and
'search_query: ' for queries. Vectors are stored at unit length, so cosine
distance (<=>) ranks them.
"""
import os, sys, time, warnings
warnings.filterwarnings("ignore")
import numpy as np, psycopg2, psycopg2.extras
from dotenv import load_dotenv
from fastembed import TextEmbedding

MODEL = "nomic-ai/nomic-embed-text-v1.5"
HERE = os.path.dirname(os.path.abspath(__file__))
_model = None


def embed(texts, prefix, batch_size=4):
    """Return an (n, 768) numpy array of unit-length vectors."""
    global _model
    if _model is None:
        _model = TextEmbedding(MODEL, threads=4)
    # batch_size 16 was killed for low memory on a 24 GB laptop (passages up to 1,200 words)
    v = np.array(list(_model.embed([prefix + t for t in texts], batch_size=batch_size)), dtype=np.float32)
    return v / np.linalg.norm(v, axis=1, keepdims=True)


def lit(a):
    return "[" + ",".join(f"{x:.7g}" for x in a) + "]"


def connect():
    # Prefer a .env next to the workshop, else the one at the repo root.
    for p in (os.path.join(HERE, "..", ".env"), os.path.join(HERE, "..", "..", ".env")):
        if os.path.exists(p):
            load_dotenv(p)
            break
    url = os.environ.get("TIMESCALE_SERVICE_URL")
    return psycopg2.connect("" if os.environ.get("PGHOST") or not url else url)


def sentences(cur, conn):
    # Sentences are short (most under 40 words), so a larger batch than the
    # default fits in memory.
    cur.execute("SELECT count(*) FROM sec8k_build_sentences WHERE embedding IS NULL")
    todo = cur.fetchone()[0]; done = 0; t0 = time.time()
    print(f"Embedding {todo} sentences with {MODEL}", flush=True)
    while True:
        cur.execute("SELECT passage_id, sentence_number, sentence FROM sec8k_build_sentences "
                    "WHERE embedding IS NULL ORDER BY passage_id, sentence_number LIMIT 500")
        rows = cur.fetchall()
        if not rows:
            break
        vecs = embed([t for _, _, t in rows], "search_document: ", batch_size=32)
        psycopg2.extras.execute_values(cur,
            "UPDATE sec8k_build_sentences s SET embedding = v.e::vector "
            "FROM (VALUES %s) v(pid, n, e) WHERE s.passage_id = v.pid AND s.sentence_number = v.n",
            [(p, n, lit(e)) for (p, n, _), e in zip(rows, vecs)])
        conn.commit(); done += len(rows)
        print(f"  {done}/{todo}, {time.time()-t0:.0f}s", flush=True)


def queries(cur, conn):
    with open(os.path.join(HERE, "queries.txt")) as f:
        qs = [l.strip() for l in f if l.strip() and not l.startswith("#")]
    vecs = embed(qs, "search_query: ")
    cur.execute("CREATE TABLE IF NOT EXISTS sec8k_build_queries (query TEXT PRIMARY KEY, embedding VECTOR(768) NOT NULL)")
    cur.execute("TRUNCATE sec8k_build_queries")
    psycopg2.extras.execute_values(cur, "INSERT INTO sec8k_build_queries VALUES %s",
                                   [(q, lit(e)) for q, e in zip(qs, vecs)], template="(%s, %s::vector)")
    conn.commit()
    print(f"Embedded {len(qs)} queries into sec8k_build_queries")


def check(cur, conn):
    cur.execute("SELECT passage_id, sentence_number, sentence, embedding::text FROM sec8k_build_sentences "
                "WHERE embedding IS NOT NULL ORDER BY passage_id, sentence_number LIMIT 3")
    rows = cur.fetchall()
    vecs = embed([t for _, _, t, _ in rows], "search_document: ", batch_size=1)
    for (p, n, _, stored), v in zip(rows, vecs):
        s = np.array([float(x) for x in stored.strip("[]").split(",")])
        print(f"sentence {p}/{n}: cosine similarity to stored embedding = {float(s @ v):.6f}")


if __name__ == "__main__":
    action = sys.argv[1] if len(sys.argv) > 1 else ""
    fn = {"sentences": sentences, "queries": queries, "check": check}.get(action)
    if fn is None:
        sys.exit(__doc__)
    with connect() as conn, conn.cursor() as cur:
        fn(cur, conn)
