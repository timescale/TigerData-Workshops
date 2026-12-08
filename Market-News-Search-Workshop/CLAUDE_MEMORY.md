# Market News Search Workshop: working notes

Status as of 2026-12-07. Branch `market-news-search-workshop`, worktree
`~/Documents/git/TigerData-Workshops-marketreader`.

## State

- The workshop is complete and verified: `01_load.sql` to `04_hybrid_search.sql`,
  `search.py`, `reset_demo.sh`, the README (Docker + psql, step by step) and the root README
  entry.
- **2026-12-07, user decision: sentences and queries only.** The workshop searches one table,
  `sec8k_sentences` (23,844 rows, every one embedded since 2026-12-08), plus `sec8k_queries`. There is no
  passages table and no passages file; `passage_id` + `sentence_number` group the sentences and
  rebuild each passage exactly with `string_agg`. Vectors are rounded to 4 decimals (user choice).
  Every expected output in steps 01-04 and the README was refilled from a local load of the new file.
- All `-- Expected:` blocks matched a fresh build (before the sentences change) on `timescale/timescaledb-ha:pg18.6-ts2.31.0`
  (arm64 and amd64) and on Tiger Cloud (PostgreSQL 18.7). The only Cloud difference is the
  extra `Allocated Memory` line in `EXPLAIN`, noted in step 02.
- `search.py` (added 2026-11-30, user request): the optional Python way to search with any text.
  It embeds the query only (same model, prefix and normalization as dataset/embed.py; all 8
  stored query vectors reproduce at cosine 1.000000) and runs the SQL of steps 02-04 with the
  vector as a parameter. It writes nothing, so rule 7 holds. Needs Python 3.12; the model
  (523 MB) is cached in `_data/models/`. README step 8 shows its output, verified.
- Design decisions (user, 2026-11-30): keep it simple, no boilerplate filter; all SQL; the
  embeddings, including the 8 query embeddings, ship precomputed in two files on S3; 768 dims only
  (the 256-dim cut was dropped). Since 2026-12-07 the table is `sec8k_sentences`, not passages.
- `dataset/` is maintainer tooling that rebuilds the files. The build tables are named
  `sec8k_build_*` and still exist on the dev service (edd6xmvrqm), embeddings included.

## Next session starts here

0. **2026-12-08: every sentence embedded; semantic and hybrid search return passages.** The
   2026-12-07 file had vectors only for 10,481 sentences of 8+ words, so `embedding NOT NULL` failed.
   Re-exported from the local build container `sec8k-build` (127.0.0.1:5434, the build database of
   record) and uploaded by the user: 36,650,716 bytes, SHA-256 `3323ae46…0ed8`, verified on S3.
   With title lines embedded, semantic results filled with copies of the repeated title line (29 of the
   top 50 for 'executive leaving'). **User decision:** return one row per passage and make it a chunking
   lesson. Steps 03, 04 and `search.py` now take the top 50 sentences and score each passage by
   sum(1/(60+rank)) of its sentences (k=60 beat k=10, which brought title copies back); step 04 fuses
   both lists in the same GROUP BY and demonstrates a 0.4 distance cut-off that fixes 'Blackwell'.
   Step 02 stays sentence-level. All 24 Expected blocks match a fresh `reset_demo.sh` from S3 on the
   local container; README refreshed. Not yet rerun on Tiger Cloud.
00. **Superseded: Done 2026-12-07 21:31 UTC: new sentences file uploaded**, byte-identical on S3 (size and SHA-256 checked), and `01_load.sql` loads it from S3 with the expected summary. Original note: `01_load.sql` now loads two files:
   `sec-8k-2026q3-sentences-nomic768.csv.gz` (17,417,685 bytes, SHA-256 `2583868f…2a36`, built in
   `_data/`, with the filing columns on every row) and the queries file already on S3. The new
   sentences file is NOT on S3 yet, so `01_load.sql` fails until it is uploaded to
   `s3://timescale-demo-data/market-news-search/` (public read). Once uploaded, the old
   `sec-8k-2026q3-passages-nomic768.csv.gz` there is unused and can be deleted. The build ran in a
   scratch database from passages restored from the published passages file, not on the dev
   service, so `sec8k_build_sentences` doesn't exist there: run `dataset/sentences.sql` and
   `embed.py sentences` on it if it should stay the build of record.

1. **Done 2026-12-07 (passage design, now superseded):** both files were on S3, byte-identical to the pinned checksums.
   01_load.sql streams them with `\copy ... FROM PROGRAM 'curl -sfL URL | gzip -dc'`;
   the README has no download step. All 135 expected-output lines verified on the local
   container after the change.
2. When the Hybrid-Search branch merges, its `TIGER_PLATFORM.md` search section overlaps the one
   added here (same heading). Merge them into one section; the "builds are identical across CPU
   architectures" entry answers that branch's "not tested" note.

## Lessons

- A NULL query vector reaching a PRISM index scan crashes the backend (pg_vectorsearch 0.1.0,
  upstream #377). All semantic queries use `FROM sec8k_queries q CROSS JOIN LATERAL (...)` so a
  mistyped query gives 0 rows. Recorded in TIGER_PLATFORM.md.
- PRISM's default top-k depends on the LIMIT (re-rank pool). On 724 passages a LIMIT 20 was exact;
  on 23,844 sentences it isn't (145 of 160; LIMIT 50: 350 of 400, nprobe 40: 397), and the first 5
  of a longer LIMIT are no better than LIMIT 5. TIGER_PLATFORM.md corrected in place.
- "More like this" from a sentence returns the rest of the same announcement first. Step 03
  excludes the ticker.
- With sentences, keyword and semantic top-20 lists often don't overlap at all (executive, bonds),
  so step 04 leads with 'raised full-year guidance', where four sentences are in both lists.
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
