-- ============================================================================
-- # Search Market News: Step 04, Hybrid search
-- ============================================================================
-- Steps 02 and 03 failed in opposite places. Keyword search found
-- "Blackwell" and missed the executives who left in other words. Semantic
-- search found the executives, and for "Blackwell" returned noise. Hybrid
-- search runs both and merges the two rankings into one.
--
-- The scores can't be merged directly: a BM25 score of -9.2 and a cosine
-- distance of 0.31 measure different things on different scales. Reciprocal
-- Rank Fusion (RRF) uses only each sentence's RANK in each list:
--
--   rrf = sum over the lists of 1 / (60 + rank)
--
-- First place in one list is worth 1/61 = 0.0164. Fifth place in both lists
-- is worth 2/65 = 0.0308. So a sentence that both searches rank well beats
-- one that only one search ranks first. The constant 60 comes from the paper
-- that introduced RRF (Cormack, Clarke and Büttcher, SIGIR 2009); it keeps
-- the gap between rank 1 and rank 2 small, so one list can't dominate.
--
-- Step 03 used the same sum to turn a list of sentences into a list of
-- passages. Hybrid search does both at once: each list gives each of its
-- sentences 1 / (60 + rank), and each passage adds up what its sentences got
-- from both lists. The result is one row per passage, as in step 03.
--
-- Run steps 01 to 03 first.
-- ============================================================================
-- ## In This File
-- ============================================================================
-- - RRF in plain SQL: two ranked lists, a UNION ALL and a GROUP BY
-- - Reading a hybrid result: how many of a passage's sentences each list
--   found
-- - Why the two lists agree more on passages than on sentences
-- - What fusion can't fix, and a distance cut-off that does
-- ============================================================================


-- ============================================================================
-- ## The query
-- ============================================================================
-- Three common table expressions:
--
--   keyword   the top 50 sentences by BM25, with their rank (step 02's pattern)
--   semantic  the top 50 sentences by cosine distance, with their rank
--             (step 03's pattern)
--   hits      both lists in one, with a column that says which list
--
-- The final SELECT groups the hits by passage and adds up 1 / (60 + rank).
-- keyword_hits and semantic_hits count the passage's sentences in each list.
-- A sentence in both lists counts in both, and adds to the score twice.
--
-- The sentence column shows the passage's best-ranked sentence, through
-- sec8k_highlight from step 01, as step 02 does: the query's words are in
-- [brackets]. A sentence with none of the words shows its first 80
-- characters, with no brackets.
--
-- Apart from the sec8k_highlight display helper, the query needs no function
-- and no extension beyond the two indexes, so it runs from any application
-- that can send SQL.

\set q 'raised full-year guidance'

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

-- Expected:
--  score  | keyword_hits | semantic_hits | ticker |   filed    |                                          sentence
-- --------+--------------+---------------+--------+------------+--------------------------------------------------------------------------------------------
--  0.0973 |            4 |             4 | CRM    | 2026-08-26 | [Full] [Year] FY27 [Guidance]
--  0.0842 |            5 |             2 | PFE    | 2026-08-04 | updated [full]-[year] 2026 [guidance] reflects the continued strength of and confidence
--  0.0707 |            3 |             3 | CRM    | 2026-08-26 | [Raises] [full] [year] FY27 subscription and support revenue growth [guidance] to slightly
--  0.0618 |            3 |             2 | LLY    | 2026-08-05 | Increased 2026 [full]-[year] revenue [guidance] to be in the range
--  0.0611 |            2 |             2 | GE     | 2026-07-16 | services growth drives strong 2Q, [raising] [full]-[year] [guidance] across the board
--
-- Four of the five passages report raised guidance: Pfizer raises its
-- full-year revenue guidance by $500 million, Salesforce raises its revenue
-- guidance, Lilly increases its revenue guidance, and GE raises its guidance
-- "across the board". Each has sentences in both lists.
--
-- The first row is Salesforce's guidance section, the passage after its
-- highlights. Most of its 8 hits are headings ("Full Year FY27 Guidance")
-- and lines that keep guidance where it was ("Maintains full year FY27
-- operating cash flow growth guidance"). It shares many words with the
-- query and is close in meaning, so it ranks first without saying the
-- guidance went up. Adding up hits favors a passage that has many of them,
-- as step 03 showed.
--
-- (ORDER BY ends with passage_id so that equal scores always list in the
-- same order.)


-- ============================================================================
-- ## The lists agree on passages
-- ============================================================================
-- At the sentence level, keyword and semantic search often find different
-- things. For 'executive leaving the company', the two top-50 lists share 3
-- sentences. Keyword search finds the sentences that use the words, and
-- semantic search finds the title lines and the sentences that say it in
-- other words.
--
-- The two kinds of sentence often sit in the same passage. The same two
-- lists share 15 passages, and hybrid search ranks those first.

\set q 'executive leaving the company'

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

-- Expected:
--  score  | keyword_hits | semantic_hits | ticker |   filed    |                                          sentence
-- --------+--------------+---------------+--------+------------+--------------------------------------------------------------------------------------------
--  0.0793 |            3 |             4 | HD     | 2026-08-12 | board during Decker’s [leave]
--  0.0634 |            3 |             2 | NVDA   | 2026-07-02 | Ajay K. Puri, [Executive] Vice President, Worldwide Field Operations of NVIDIA Corporation
--  0.0605 |            2 |             3 | MCD    | 2026-08-04 | Erlinger, who has decided to [leave] the [Company] after more than
--  0.0492 |            1 |             3 | NKE    | 2026-08-10 | Nielsen informed NIKE, Inc. (the “[Company]”) of her intent to resign
--  0.0451 |            1 |             3 | JNJ    | 2026-08-04 | JOHNSON & JOHNSON: Departure or Appointment of Directors or Officers; Compensato
--
-- Five departures, and each passage has sentences from both lists:
-- Home Depot's CEO on medical leave, an NVIDIA executive vice president who
-- retires, a McDonald's CEO who "decided to leave the Company", a Nike vice
-- president who resigns, and a Johnson & Johnson executive vice president
-- who retires. Keyword search found the words "leave", "executive" and
-- "company" in them. Semantic search found the title lines and the
-- sentences that say "resign" or "retire".


-- ============================================================================
-- ## What fusion can't fix
-- ============================================================================
-- RRF gives both lists the same weight. When one list runs out of good
-- results and the other doesn't, the noise from the first fills the gaps.

\set q 'Blackwell'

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

-- Expected:
--  score  | keyword_hits | semantic_hits | ticker |   filed    |                                           sentence
-- --------+--------------+---------------+--------+------------+-----------------------------------------------------------------------------------------------
--  0.0416 |            0 |             3 | BAC    | 2026-07-24 | jocelyn.seidenfeld@bofa.com
--  0.0373 |            0 |             3 | ORCL   | 2026-09-14 | ken.bond@oracle.com
--  0.0328 |            1 |             1 | NVDA   | 2026-08-26 | Revealed that NVIDIA [Blackwell] led across every category in the MLPerf Training
--  0.0320 |            1 |             1 | NVDA   | 2026-08-26 | products, services and technologies, including [Blackwell] and Vera Rubin, and related trends
--  0.0292 |            0 |             2 | JPM    | 2026-07-23 | Consent of Simpson Thacher & Bartlett LLP (included as part of Exhibit 5.1).
--
-- Both NVIDIA passages that name Blackwell are here, with one sentence from
-- each list, but they are third and fourth. Bank of America's and Oracle's
-- contact lines come first, with three semantic hits each and no keyword
-- hit. Keyword search stops at 3 sentences, because only 3 use the word;
-- semantic search always returns 50, close or not. Intel's Blackwell
-- sentence, the third keyword hit, is in a passage below these five.
--
-- Two ways to handle this in an application:
--
--   * Weight the lists: multiply the keyword term by 2 when the query is a
--     name or code, the kind of query keyword search answers best. Measured
--     on this data, that puts both NVIDIA passages first for 'Blackwell'.
--     For 'executive leaving the company' it also brings in AMD's salary
--     table and Home Depot's share grants, so it needs a rule for when to
--     use it.
--   * Drop the semantic hits that aren't close: a distance cut-off. The
--     query below is the same as the one above, with one more line in
--     semantic: AND p.distance < 0.4.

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

-- Expected:
--  score  | keyword_hits | semantic_hits | ticker |   filed    |                                           sentence
-- --------+--------------+---------------+--------+------------+-----------------------------------------------------------------------------------------------
--  0.0328 |            1 |             1 | NVDA   | 2026-08-26 | Revealed that NVIDIA [Blackwell] led across every category in the MLPerf Training
--  0.0161 |            1 |             0 | NVDA   | 2026-08-26 | products, services and technologies, including [Blackwell] and Vera Rubin, and related trends
--  0.0159 |            1 |             0 | INTC   | 2026-07-23 | processors, SambaNova RDUs and NVIDIA [Blackwell] GPUs
--
-- Only three passages are left, and each has a sentence that names
-- Blackwell: NVIDIA's two and Intel's. The cut-off removed every semantic
-- hit except NVIDIA's MLPerf sentence, at 0.356.
--
-- The same cut-off changes little for the other two queries in this file.
-- 'executive leaving the company' gives the same five passages, because its
-- 50 nearest sentences are all at 0.370 or less. 'raised full-year guidance'
-- gives the same five passages, with GE and Lilly in swapped places.
--
-- 0.4 fits this model and this data. A different model spreads distances
-- differently, so measure the cut-off on your own queries.


-- ============================================================================
-- ## Other queries
-- ============================================================================
-- Hybrid search needs a query vector, so it works with the 8 queries in
-- sec8k_queries (SELECT query FROM sec8k_queries;). Set q to
-- 'quarterly dividend' or 'share repurchase authorization', run the query,
-- and compare the result with steps 02 and 03.
--
-- A query that isn't in the table still runs: the semantic list is empty,
-- and the result is the keyword ranking alone.
--
-- To search with any text, run search.py (README, step 8). It embeds the
-- text with the same model, then runs this query with that vector in place
-- of the one from sec8k_queries:
--
--   .venv/bin/python search.py "the CEO is stepping down for health reasons"
