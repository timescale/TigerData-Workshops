-- ============================================================================
-- # Search Market News: Step 03, Semantic search with PRISM
-- ============================================================================
-- Semantic search ranks sentences by meaning instead of shared words. Each
-- sentence has an embedding: 768 numbers that the model nomic-embed-text-v1.5
-- computed from its text. Texts with similar meaning get vectors that point
-- in similar directions, so "executive leaving the company" lands near a
-- sentence about an officer who "will step down", with no word in common.
--
-- The distance between two vectors is the cosine distance, pgvector's <=>
-- operator: 0 for the same direction, 1 for unrelated, 2 for opposite.
-- Smaller is closer.
--
-- Comparing a query with every sentence works, but the cost grows with the
-- table. pg_vectorsearch's PRISM index finds the nearest vectors without
-- reading them all.
--
-- Run steps 01 and 02 first.
-- ============================================================================
-- ## In This File
-- ============================================================================
-- - The PRISM index: what it decides at build time, and why the build is
--   serial
-- - The search pattern, and why it starts from the query row
-- - What semantic search finds that keyword search can't, and the reverse
-- - Search sentences, return passages: why the unit you embed and the unit
--   you show are not the same, and how to score a passage from its
--   sentences
-- - "More like this": searching with a sentence instead of a query
-- - PRISM is approximate: how to see it, and the settings that trade speed
--   for completeness
-- ============================================================================


-- ============================================================================
-- ## Reset
-- ============================================================================
-- Run this block to drop the index this file creates.

DROP INDEX IF EXISTS sec8k_sentences_prism_idx;


-- ============================================================================
-- ## The PRISM index
-- ============================================================================
-- PRISM groups the vectors into clusters with k-means when the index is
-- built. A search compares the query with the cluster centres first, then
-- reads only the sentences in the nearest clusters. Reading fewer sentences is
-- where the speed comes from, and also how a search can miss one (see
-- "PRISM is approximate" below).
--
-- vec32_cosine_ops
--     the distance the index serves: cosine, the one the model was trained
--     for. The column is pgvector's vector type; the operator class is named
--     after pg_vectorsearch's own vec32 type, and the two are
--     binary-compatible, so PRISM indexes a pgvector column directly.
--
-- No WITH options: PRISM sizes itself from the rows that exist at build time.
-- Build it after the data is loaded, never on an empty table.
--
-- max_parallel_maintenance_workers = 0
--     k-means starts from a sample of the rows. A parallel build splits the
--     table between workers by timing, so its sample, its clusters and its
--     results change from build to build. A serial build over rows in a
--     fixed order (step 01 runs CLUSTER for that) makes the same clusters
--     on every build, so the results match the expected output below. At
--     23,844 vectors the build takes about 3 seconds, so parallel workers
--     would save little anyway.

SET max_parallel_maintenance_workers = 0;

CREATE INDEX IF NOT EXISTS sec8k_sentences_prism_idx
    ON sec8k_sentences
 USING prism (embedding vec32_cosine_ops);

RESET max_parallel_maintenance_workers;

-- What PRISM decided:

SELECT name, setting, source
  FROM prism_index_settings('sec8k_sentences_prism_idx')
 WHERE name IN ('dim', 'metric', 'nlist', 'nprobe');

-- Expected:
--   name  | setting | source
-- --------+---------+---------
--  dim    | 768     | column
--  metric | cosine  | opclass
--  nlist  | 169     | auto
--  nprobe | 10      | auto
--
-- nlist: the 23,844 sentences are in 169 clusters, about 141 each.
-- nprobe: by default a search reads the 10 clusters nearest the query and
-- skips the other 159.


-- ============================================================================
-- ## The search pattern
-- ============================================================================
-- SQL can't run the embedding model, so these searches use query embeddings
-- computed ahead of time and stored in sec8k_queries. Each search reads the
-- query's row, then finds the sentences nearest to its vector:
--
--   FROM sec8k_queries q
--   CROSS JOIN LATERAL (... ORDER BY p.embedding <=> q.embedding LIMIT 5) p
--   WHERE q.query = :'q'
--
-- LATERAL lets the inner query use q.embedding. ORDER BY distance with a
-- LIMIT is what the PRISM index serves.
--
-- If :'q' isn't one of the 8 queries, the search returns 0 rows.
--
-- The 8 queries you can use here (search.py, after step 04, takes any text):

SELECT query FROM sec8k_queries ORDER BY query;

-- Expected:
--                   query
-- -----------------------------------------
--  Blackwell
--  company borrowed money by selling bonds
--  demand for AI chips
--  executive leaving the company
--  quarterly dividend
--  raised full-year guidance
--  senior notes due 2035
--  share repurchase authorization


-- ============================================================================
-- ## Meaning, not words
-- ============================================================================
-- Keyword search (step 02) found two sentences about an executive leaving,
-- both from one McDonald's release that happened to use the word "leave".

\set q 'executive leaving the company'

SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_preview(p.sentence) AS sentence
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT ticker, accepted_at, items, sentence, embedding <=> q.embedding AS distance
          FROM sec8k_sentences
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';

-- Expected:
--  distance | ticker |   filed    | items  |                                     sentence
-- ----------+--------+------------+--------+----------------------------------------------------------------------------------
--     0.310 | CRM    | 2026-09-04 | {5.02} | Salesforce, Inc.: Departure or Appointment of Directors or Officers; Compensator
--     0.310 | CRM    | 2026-08-05 | {5.02} | Salesforce, Inc.: Departure or Appointment of Directors or Officers; Compensator
--     0.310 | CRM    | 2026-09-04 | {5.02} | Salesforce, Inc.: Departure or Appointment of Directors or Officers; Compensator
--     0.317 | AAPL   | 2026-09-01 | {5.02} | Apple Inc.: Departure or Appointment of Directors or Officers; Compensatory Arra
--     0.317 | AAPL   | 2026-09-01 | {5.02} | Apple Inc.: Departure or Appointment of Directors or Officers; Compensatory Arra
--
-- The model got the meaning right: "Departure or Appointment of Directors or
-- Officers" is the SEC's name for item 5.02, the item a company files when
-- an executive leaves. But the five rows hold only two lines: three copies
-- of Salesforce's title line and two of Apple's. Copies have the same text,
-- so they have the same vector and the same distance.
--
-- The copies come from how the text was cut (step 01). Every passage starts
-- with its filing's title line, so a filing of 7 passages has 7 copies of it.
-- For this query, 29 of the 50 nearest sentences are title lines. The next
-- section fixes this.


-- ============================================================================
-- ## Search sentences, return passages
-- ============================================================================
-- Before text can be embedded it has to be cut into pieces, often called
-- chunks. The size of the piece decides what a search can do:
--
--   * A small piece, such as a sentence, is about one thing, so its vector
--     means one thing and a search can find it precisely. But a sentence
--     alone doesn't say which company or event it belongs to, and short
--     lines repeat, as the title lines above do.
--   * A large piece, such as a passage of about 350 words, gives the reader
--     context. But its vector averages every topic in it, so a passage that
--     mentions a departure in one sentence among 30 looks less like the
--     query.
--
-- A common answer is to use both: search the small pieces, and return the
-- large piece each one belongs to. passage_id makes that one GROUP BY.
--
-- Each passage then needs one score from its sentences. Two ways:
--
--   the best sentence's distance
--       The simplest. But the copies of a title line tie: three Salesforce
--       passages would score 0.310 each. And a passage wins on one heading
--       alone, however little the rest of it says about the query.
--
--   the sentences' ranks, added up
--       Take the 50 nearest sentences, and give each one 1 / (60 + rank):
--       0.0164 for the nearest, 0.0091 for the 50th. A passage scores the
--       sum for its sentences in the list. A passage with several close
--       sentences is about the query, and it beats one with a single close
--       line. Every passage of a filing has the title line, so the title
--       adds the same amount to each of them, and the rest of the passage
--       decides between them. This is the formula step 04 uses to merge
--       keyword and semantic results, Reciprocal Rank Fusion.
--
-- The query below uses the second way. hits is the number of the passage's
-- sentences in the 50, best is the distance of its nearest one, and sentence
-- is that nearest sentence. LIMIT 50 sets the size of the list: a longer list
-- lets more sentences of each passage count, and a list of 1 is the same as
-- taking the best sentence.

\set q 'executive leaving the company'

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

-- Expected:
--  score  | hits | best  | ticker |   filed    |                                sentence
-- --------+------+-------+--------+------------+------------------------------------------------------------------------
--  0.0407 |    4 | 0.347 | HD     | 2026-08-12 | HOME DEPOT, INC.: Departure or Appointment of Directors or Officers; C
--  0.0380 |    3 | 0.327 | NKE    | 2026-08-10 | On August 4, 2026, Johanna Nielsen informed NIKE, Inc. (the “Company”)
--  0.0357 |    3 | 0.333 | NFLX   | 2026-07-30 | NETFLIX INC: Departure or Appointment of Directors or Officers; Compen
--  0.0351 |    3 | 0.337 | JNJ    | 2026-08-04 | JOHNSON & JOHNSON: Departure or Appointment of Directors or Officers;
--  0.0316 |    3 | 0.354 | MCD    | 2026-08-04 | Anderson succeeds Joe Erlinger, who has decided to leave the Company a
--
-- Five passages, and five departures at five companies: Home Depot's CEO
-- takes medical leave, a Nike vice president resigns, a Netflix director
-- leaves the board, a Johnson & Johnson executive vice president retires and
-- McDonald's CEO leaves. Each passage has 3 or 4 sentences in the 50: its
-- title line, and the sentences that tell the story. None of the five
-- passages repeats a filing.
--
-- The sentence column shows each passage's nearest sentence. For three of
-- them that is the title line, which says what kind of event it is but not
-- who left. To read a whole passage, rebuild it with string_agg, as step 01
-- does.

\set q 'company borrowed money by selling bonds'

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

-- Expected:
--  score  | hits | best  | ticker |   filed    |                                sentence
-- --------+------+-------+--------+------------+------------------------------------------------------------------------
--  0.0477 |    4 | 0.327 | BA     | 2026-08-28 | Certain of the lenders and their affiliates have performed, and may in
--  0.0437 |    4 | 0.334 | CAT    | 2026-09-01 | Borrowers in an aggregate amount of up to $3.5 billion (the “364-Day A
--  0.0406 |    3 | 0.306 | AMD    | 2026-08-17 | The Company intends to use the net proceeds from the Offering for gene
--  0.0383 |    3 | 0.302 | CAT    | 2026-08-04 | Proceeds from intercompany borrowings (original maturities greater tha
--  0.0276 |    2 | 0.319 | BA     | 2026-08-28 | On August 24, 2026, The Boeing Company (“Boeing”) entered into a $3.0
--
-- No Ken Bond: the model reads "bonds" as debt, from the words around it.
-- All five passages are about borrowing. Two are on Boeing's new $3.0
-- billion credit agreement with its banks, and one on Caterpillar's $3.5
-- billion credit facility. AMD's passage is on its notes offering, the one
-- case of debt sold to investors. The fourth row is Caterpillar's cash-flow
-- statement, with lines for borrowings and debt issued.


-- ============================================================================
-- ## Where semantic search fails
-- ============================================================================
-- A rare name is the reverse case. The model has no meaning for "Blackwell"
-- that ties it to NVIDIA's chips in these filings. First the nearest
-- sentences:

\set q 'Blackwell'

SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_preview(p.sentence) AS sentence
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT ticker, accepted_at, items, sentence, embedding <=> q.embedding AS distance
          FROM sec8k_sentences
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';

-- Expected:
--  distance | ticker |   filed    |      items       |                                     sentence
-- ----------+--------+------------+------------------+----------------------------------------------------------------------------------
--     0.356 | NVDA   | 2026-08-26 | {2.02,9.01}      | •Revealed that NVIDIA Blackwell led across every category in the MLPerf Training
--     0.421 | HD     | 2026-08-12 | {5.02,7.01,9.01} | In his role as independent lead director, Greg Brenneman will chair the board du
--     0.440 | NVDA   | 2026-08-26 | {2.02,9.01}      | Certain statements in this press release including, but not limited to, statemen
--     0.441 | ORCL   | 2026-09-10 | {2.02,8.01,9.01} | ken.bond@oracle.com
--     0.441 | ORCL   | 2026-09-14 | {8.01,9.01}      | ken.bond@oracle.com
--
-- NVIDIA's MLPerf sentence comes first, at 0.356: it also says "NVIDIA" and
-- "MLPerf", which the model does know. The third row, NVIDIA's
-- forward-looking statements, names Blackwell too, but at 0.440 it is no
-- closer than the rows around it. Intel's Blackwell sentence is missing, and
-- the other three rows have nothing to do with chips: a Home Depot board
-- change, and Oracle's investor-relations email address twice. Their
-- distances tell you: 0.42 and above, against 0.31 for the nearest
-- "executive leaving" sentence. Semantic search always returns its LIMIT,
-- even when nothing is close. It never says "no match".
--
-- The passage search does worse:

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

-- Expected:
--  score  | hits | best  | ticker |   filed    |                                sentence
-- --------+------+-------+--------+------------+------------------------------------------------------------------------
--  0.0416 |    3 | 0.446 | BAC    | 2026-07-24 | jocelyn.seidenfeld@bofa.com
--  0.0373 |    3 | 0.441 | ORCL   | 2026-09-14 | ken.bond@oracle.com
--  0.0292 |    2 | 0.447 | JPM    | 2026-07-23 | Consent of Simpson Thacher & Bartlett LLP (included as part of Exhibit
--  0.0283 |    2 | 0.421 | HD     | 2026-08-12 | In his role as independent lead director, Greg Brenneman will chair th
--  0.0275 |    2 | 0.441 | ORCL   | 2026-09-10 | ken.bond@oracle.com
--
-- None of these passages mentions Blackwell. Each has two or three
-- sentences in the 50, all at 0.42 or more: contact lines, a law firm's
-- consent, the Home Depot board sentence. The two NVIDIA passages that name
-- Blackwell have one sentence each in the list, and two weak sentences add
-- up to more than one close one. Adding up ranks counts every sentence in
-- the 50, close or not. When a query has only a few real matches, the
-- passages with many weak ones win. Step 04 adds keyword search, which
-- finds the word, and shows two ways to stop the weak matches.


-- ============================================================================
-- ## More like this
-- ============================================================================
-- Any sentence's embedding works as a query, so semantic search can find
-- passages like one you already have, with no query text at all. This
-- search starts from sentence 6924 of step 01, Home Depot's headline "The
-- Home Depot Announces Interim Management Plans While CEO Takes Temporary
-- Medical Leave".
--
-- The nearest sentences are the rest of the same Home Depot announcement.
-- To find the same KIND of event at other companies, the WHERE drops Home
-- Depot's rows. It drops them after the scan has picked its rows, so the
-- inner LIMIT is 100, not 50: Home Depot's own sentences take some of the
-- places. rank counts only the rows that are left, because PostgreSQL
-- applies WHERE before it computes row_number().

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

-- Expected:
--  score  | hits | best  | ticker |   filed    |                                sentence
-- --------+------+-------+--------+------------+------------------------------------------------------------------------
--  0.0618 |    5 | 0.289 | NKE    | 2026-08-10 | There are no arrangements or understandings between Mr. Denton and any
--  0.0460 |    4 | 0.297 | AAPL   | 2026-09-01 | In the event of Mr. Cook’s termination due to retirement on or
--  0.0449 |    4 | 0.302 | CRM    | 2026-08-05 | The Transition Period may be terminated earlier by the Company for cau
--  0.0353 |    3 | 0.316 | CRM    | 2026-09-04 | Salesforce, Inc.: Departure or Appointment of Directors or Officers; C
--  0.0301 |    3 | 0.314 | AMD    | 2026-07-01 | ADVANCED MICRO DEVICES INC: Departure or Appointment of Directors or O
--
-- The first three are executive changes at other companies: Nike's new
-- chief financial officer, Apple's terms for Tim Cook's move to Executive
-- Chair, and a Salesforce executive who steps down. The last two match
-- mostly through their title line: they are item 5.02 filings, which also
-- covers compensation, and these two are about a Salesforce savings plan and
-- AMD's share awards. Nobody leaves in them.


-- ============================================================================
-- ## PRISM is approximate
-- ============================================================================
-- A PRISM search reads only the clusters nearest the query, then re-ranks a
-- pool of candidates with exact distances. A true neighbour can sit in a
-- cluster it skipped, or fall outside the pool. To see the exact answer,
-- turn index scans off: the database then computes all 23,844 distances.

\set q 'raised full-year guidance'

-- With the index:

SELECT round(p.distance::numeric, 4) AS distance, p.id, p.ticker, sec8k_preview(p.sentence, 40) AS sentence
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT id, ticker, sentence, embedding <=> q.embedding AS distance
          FROM sec8k_sentences
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';

-- Expected:
--  distance |  id   | ticker |                 sentence
-- ----------+-------+--------+------------------------------------------
--    0.2831 | 15384 | COP    | All full-year guidance items remain unch
--    0.2869 | 14081 | CRM    | Full Year FY27 Guidance
--    0.2924 | 17236 | ORCL   | Guidance for Full FY 2027
--    0.2949 |  1461 | GE     | Culp continued, “Given our exceptional y
--    0.2996 | 15342 | COP    | •Reaffirmed full-year guidance items.

-- Exact, every distance computed:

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

-- Expected:
--  distance |  id   | ticker |                 sentence
-- ----------+-------+--------+------------------------------------------
--    0.2831 | 15384 | COP    | All full-year guidance items remain unch
--    0.2869 | 14081 | CRM    | Full Year FY27 Guidance
--    0.2900 | 20428 | KO     | Full Year 2026 Guidance
--    0.2924 | 17236 | ORCL   | Guidance for Full FY 2027
--    0.2949 |  1461 | GE     | Culp continued, “Given our exceptional y
--
-- The index scan missed the third-closest sentence, Coca-Cola's heading
-- "Full Year 2026 Guidance" at 0.2900, and returned ConocoPhillips'
-- "Reaffirmed full-year guidance items" at 0.2996 in its place, farther than
-- any row of the exact top 5. Over the 8 queries, the default settings
-- return 37 of the 40 exact top-5 rows. The other two misses are both in
-- 'quarterly dividend'.
--
-- Two settings close the gap, each measured on these 8 queries:
--
--   SET prism.rerank_pool = -1
--       re-rank every candidate from the clusters it reads, not a pool sized
--       from the LIMIT. 40 of 40.
--
--   SET prism.nprobe = 40
--       read the 40 clusters nearest the query instead of 10. 40 of 40;
--       nprobe = 20 gives 39 of 40.
--
-- The passage searches above take the top 50 sentences, and a longer list
-- misses more: at LIMIT 50 the default settings return 350 of the 400 exact
-- rows, and nprobe = 40 returns 397.
--
-- On a laptop, the 8 searches took about 3 ms with the default settings,
-- 5 ms with nprobe = 40, and about 420 ms with every distance computed or
-- with rerank_pool = -1. The index saves more as the table grows: at
-- millions of rows, reading every vector is too slow. There, measure the miss rate on your own queries
-- before you choose the settings: compare the indexed result with the result
-- under enable_indexscan = off, as above.
