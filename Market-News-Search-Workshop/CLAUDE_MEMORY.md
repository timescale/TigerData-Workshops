# Market News Search Workshop: working notes

Status as of 2026-12-08. Branch `market-news-search-passages`, worktree
`~/Documents/git/TigerData-Workshops-marketnews`.

## State

- The workshop is complete and verified: `01_load.sql` to `04_hybrid_search.sql`,
  `search.py`, `reset_demo.sh`, the README (Docker + psql, step by step) and the root README
  entry.
- All 26 `-- Expected:` blocks match a fresh build on `timescale/timescaledb-ha:pg18.6-ts2.31.0`
  (arm64 and amd64) and on Tiger Cloud (PostgreSQL 18.7). The only Cloud difference is the
  extra `Allocated Memory` line in `EXPLAIN`, noted in step 02.
- `search.py` (added 2026-11-30, user request): the optional Python way to search with any text.
  It embeds the query only (same model, prefix and normalization as dataset/embed.py; all 8
  stored query vectors reproduce at cosine 1.000000) and runs the SQL of steps 02-04 with the
  vector as a parameter. It writes nothing, so rule 7 holds. Needs Python 3.12; the model
  (523 MB) is cached in `_data/models/`. README step 8 shows its output, verified.
- Design decisions (user, 2026-11-30): keep it simple, no boilerplate filter; all SQL; the
  embeddings, including the 8 query embeddings, ship precomputed in two files on S3; one plain
  table `sec8k_passages` plus `sec8k_queries`; 768 dims only (the 256-dim cut was dropped).
- `dataset/` is maintainer tooling that rebuilds the files. The build tables are named
  `sec8k_build_*` and still exist on the dev service (edd6xmvrqm), embeddings included.

## Next session starts here

1. **2026-12-08: back to passages (user decision).** A sentence-level version (search sentences,
   return passages) was merged in PR #17 and then reverted to this passage design, restored from
   commit `c0f05ff` (kept on branch `market-news-search-passages-v1`). The passages file was
   removed from S3 during the sentence work. It was re-exported from the dev service's build
   tables and is byte-identical to the original (sha256 `f62ab762…e09d`); the user uploads it to
   `s3://timescale-demo-data/market-news-search/`. Then run `./reset_demo.sh --yes` from a copy
   with an empty `_data/` to confirm the download path.
   - `sec-8k-2026q3-passages-nomic768.csv.gz`, sha256 `f62ab762…e09d`
   - `sec-8k-2026q3-queries-nomic768.csv.gz`, sha256 `e2f04df5…7ea4` (still on S3)
2. The S3 prefix also holds `sec-8k-2026q3-sentences-nomic768.csv.gz` (36.7 MB), which this design
   doesn't use. The local container `sec8k-build` (127.0.0.1:5434) holds the sentence build.
3. When the Hybrid-Search branch merges, its `TIGER_PLATFORM.md` search section overlaps the one
   added here (same heading). Merge them into one section; the "builds are identical across CPU
   architectures" entry answers that branch's "not tested" note.

## Lessons

- A NULL query vector reaching a PRISM index scan crashes the backend (pg_vectorsearch 0.1.0,
  upstream #377). All semantic queries use `FROM sec8k_queries q CROSS JOIN LATERAL (...)` so a
  mistyped query gives 0 rows. Recorded in TIGER_PLATFORM.md.
- PRISM's default top-k depends on the LIMIT (re-rank pool). The hybrid query takes the top 20, so
  its semantic list is exact. Recorded in TIGER_PLATFORM.md.
- Every passage begins with "COMPANY: item names", so "more like this" returns the same company's
  other filings first. Step 03 shows that and then excludes the ticker.
- `embed.py` needs Python 3.12: onnxruntime has no wheels for the default 3.15.
- `embed.py` with fastembed `batch_size=16` was killed for low memory on a 24 GB Mac;
  `batch_size=4` finished 524 passages in 428 s.
- A LATERAL subquery expression gets inlined, so an expensive decode runs once per column
  reference. `build.sql` materializes it into a temp table first (load went from 9+ min, killed,
  to 43 s).
- EDGAR: data.sec.gov accepts a generic User-Agent; www.sec.gov/Archives returns 403 without a
  contact email. ACCEPTANCE-DATETIME is Eastern time.
- Test harness used to fill and check expected outputs (session scratchpad, not committed):
  replace each `-- Expected:` line with `\echo @@E` and compare the output between markers.
