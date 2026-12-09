-- ============================================================================
-- # Search Market News: Step 04, Hybrid search
-- ============================================================================
-- Steps 02 and 03 failed in opposite places. Keyword search found
-- "Blackwell" and missed the executives who left in other words. Semantic
-- search found the executives, and returned noise for "Blackwell". Hybrid
-- search runs both and merges the two rankings into one.
--
-- The scores can't be merged directly: a BM25 score of -9.2 and a cosine
-- distance of 0.31 measure different things on different scales. Reciprocal
-- Rank Fusion (RRF) uses only each passage's RANK in each list:
--
--   rrf(passage) = sum over the lists it appears in of 1 / (60 + rank)
--
-- First place in one list is worth 1/61 = 0.0164. Fifth place in both lists
-- is worth 2/65 = 0.0308. So a passage that both searches rank well beats
-- one that only one search ranks first. The constant 60 comes from the paper
-- that introduced RRF (Cormack, Clarke and Büttcher, SIGIR 2009); it keeps
-- the gap between rank 1 and rank 2 small, so one list can't dominate.
--
-- Run steps 01 to 03 first.
-- ============================================================================
-- ## What You'll Learn
-- ============================================================================
-- - RRF in plain SQL: two ranked lists, a UNION ALL and a GROUP BY
-- - Reading a hybrid result: which list each passage came from
-- - What fusion fixes, and what it can't
-- ============================================================================


-- ============================================================================
-- ## The query
-- ============================================================================
-- Three common table expressions:
--
--   keyword   the top 20 passages by BM25, with their rank (step 02's pattern)
--   semantic  the top 20 passages by cosine distance, with their rank
--             (step 03's pattern). Asking for 20, not 5, also makes the PRISM
--             results exact for these queries (step 03, "PRISM is
--             approximate").
--   fused     one row per passage, with its RRF score
--
-- keyword_rank and semantic_rank show where each passage placed in each
-- list. An empty cell means that list didn't return it. The passage column
-- uses sec8k_highlight, as in step 02: the query's words in [brackets]. A
-- passage that only semantic search found may have none of the words, and
-- then shows its start, with no brackets.
--
-- Nothing else is new. No step needs a function or an extension beyond the
-- two indexes, so the same query runs from any application that can send
-- SQL.

\set q 'company borrowed money by selling bonds'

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

-- Expected:
--   rrf   | keyword_rank | semantic_rank | ticker |   filed    |                                            passage
-- --------+--------------+---------------+--------+------------+-----------------------------------------------------------------------------------------------
--  0.0310 |            5 |             4 | BA     | 2026-08-28 | among The Boeing [Company] for itself and on behalf of its Subsidiaries
--  0.0308 |            8 |             2 | BA     | 2026-08-28 | August 24, 2026, The Boeing [Company] (“Boeing”) entered into a $3.0 billion
--  0.0289 |            2 |            18 | BAC    | 2026-07-14 | Corporation’s anti-[money] laundering and economic sanctions programs and the processing
--  0.0289 |           20 |             1 | AMD    | 2026-08-17 | series of Notes, unless the [Company] has given notice to redeem such
--  0.0164 |            1 |               | ORCL   | 2026-09-14 | Exhibit 99.1 Contact: Ken [Bond] Deborah Hellinger Oracle Investor Relations Oracle Corporate
--
-- Two passages of Boeing's credit agreement come first: both lists ranked
-- them in their top 10. AMD's notes, first for semantic search and 20th for
-- keyword search, are fourth. Ken Bond's press release, first for keyword
-- search alone, drops to fifth, and Merck's off-topic passage from step 03
-- is gone.
--
-- Third is a Bank of America passage of forward-looking-statement text:
-- second for keyword search, 18th for semantic search. Two middling places
-- add up to more than one first place. That is how RRF works, and why it
-- needs both lists to be reasonable.
--
-- (ORDER BY ends with p.id so that equal RRF scores always list in the
-- same order.)


-- ============================================================================
-- ## Meaning, with the exact words on top
-- ============================================================================

\set q 'executive leaving the company'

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

-- Expected:
--   rrf   | keyword_rank | semantic_rank | ticker |   filed    |                                            passage
-- --------+--------------+---------------+--------+------------+-----------------------------------------------------------------------------------------------
--  0.0315 |            1 |             6 | HD     | 2026-08-12 | While CEO Takes Temporary Medical [Leave] ATLANTA, Aug. 12, 2026 – The Home
--  0.0298 |           12 |             3 | NKE    | 2026-08-10 | Nielsen informed NIKE, Inc. (the “[Company]”) of her intent to resign
--  0.0297 |           11 |             4 | NVDA   | 2026-07-02 | Ajay K. Puri, [Executive] Vice President, Worldwide Field Operations of NVIDIA Corporation
--  0.0290 |            9 |             9 | HD     | 2026-08-21 | Home Depot, Inc. (the “[Company]”) has recently effected the following [executive] leadership
--  0.0277 |           18 |             7 | AAPL   | 2026-09-01 | Apple”) previously announced its Chief [Executive] Officer transition plan in its Current
--
-- Home Depot's CEO leave, first for keyword search and sixth for semantic
-- search, now leads, and four Item 5.02 filings follow. Netflix and
-- Salesforce, first and second for semantic search, drop out: keyword search
-- didn't place them in its top 20, and the filings both lists placed score
-- higher.


-- ============================================================================
-- ## What fusion can't fix
-- ============================================================================
-- RRF gives both lists the same weight. When one list is right and the other
-- is noise, the result is half noise.

\set q 'Blackwell'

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

-- Expected:
--   rrf   | keyword_rank | semantic_rank | ticker |   filed    |                                            passage
-- --------+--------------+---------------+--------+------------+-----------------------------------------------------------------------------------------------
--  0.0164 |            1 |               | NVDA   | 2026-08-26 | products, services and technologies, including [Blackwell] and Vera Rubin, and related trends
--  0.0164 |              |             1 | ORCL   | 2026-09-10 | New 100% Agentic AI Health Care Management System for Hospit
--  0.0161 |            2 |               | INTC   | 2026-07-23 | processors, SambaNova RDUs and NVIDIA [Blackwell] GPUs. ▪Intel launched next-generation data
--  0.0161 |              |             2 | ABBV   | 2026-09-03 | guidance excludes any impact from acquired IPR&D and milesto
--  0.0159 |              |             3 | JNJ    | 2026-08-04 | Tom Cavanaugh joined Johnson & Johnson in 2017, and has held
--
-- Keyword search's first two (NVIDIA and Intel) alternate with semantic
-- search's unrelated passages, and the third Blackwell passage falls out of
-- the top 5. No passage is in both lists, so first place in either list
-- scores the same. Two ways to handle this in an application:
--
--   * weight the lists: multiply the keyword term by 2 when the query is a
--     name or code, the kind of query keyword search answers best;
--   * drop a semantic result whose distance is above a cut-off, for example
--     0.4 for this model and data: the Blackwell results start at 0.459,
--     the good "executive leaving" results at 0.293.
--
-- Both are a change to one line of the query. Pick the numbers by running
-- your own queries, the way this workshop does, not from this example.


-- ============================================================================
-- ## Your turn
-- ============================================================================
-- Hybrid search needs a query vector, so it works with the 8 queries in
-- sec8k_queries (SELECT query FROM sec8k_queries;). Try
-- 'raised full-year guidance' and 'quarterly dividend', and compare each
-- with steps 02 and 03.
--
-- A query that isn't in the table still runs: the semantic list is empty,
-- and the result is the keyword ranking alone.
--
-- To search with your own words, run search.py (README, step 8). It embeds
-- your text with the same model, then runs this query with that vector in
-- place of the one from sec8k_queries:
--
--   .venv/bin/python search.py "the CEO is stepping down for health reasons"
