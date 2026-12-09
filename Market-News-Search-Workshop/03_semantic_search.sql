-- ============================================================================
-- # Search Market News: Step 03, Semantic search with PRISM
-- ============================================================================
-- Semantic search ranks passages by meaning instead of shared words. Each
-- passage has an embedding: 768 numbers that the model nomic-embed-text-v1.5
-- computed from its text. Texts with similar meaning get vectors that point
-- in similar directions, so "executive leaving the company" lands near a
-- passage about an officer who "will step down", with no word in common.
--
-- The distance between two vectors is the cosine distance, pgvector's <=>
-- operator: 0 for the same direction, 1 for unrelated, 2 for opposite.
-- Smaller is closer.
--
-- Comparing a query with every passage works, but the cost grows with the
-- table. pg_vectorsearch's PRISM index finds the nearest vectors without
-- reading them all.
--
-- Run steps 01 and 02 first.
-- ============================================================================
-- ## What You'll Learn
-- ============================================================================
-- - The PRISM index: what it decides at build time, and why the build is
--   serial here
-- - The search pattern, and why it starts from the query row
-- - What semantic search finds that keyword search can't, and the reverse
-- - "More like this": searching with a passage instead of a query
-- - PRISM is approximate: how to see it, and the settings that trade speed
--   for completeness
-- ============================================================================


-- ============================================================================
-- ## Reset
-- ============================================================================
-- (highlight and run this block to reset the workshop environment)

DROP INDEX IF EXISTS sec8k_passages_prism_idx;


-- ============================================================================
-- ## The PRISM index
-- ============================================================================
-- PRISM groups the vectors into clusters with k-means when the index is
-- built. A search compares the query with the cluster centres first, then
-- reads only the passages in the nearest clusters. Reading fewer passages is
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
--     results change from build to build. A serial build of rows in a fixed
--     order (step 01 ran CLUSTER for that) gives every attendee the same
--     index and the expected output below. At 724 rows, parallel workers
--     would save nothing anyway.

SET max_parallel_maintenance_workers = 0;

CREATE INDEX IF NOT EXISTS sec8k_passages_prism_idx
    ON sec8k_passages
 USING prism (embedding vec32_cosine_ops);

RESET max_parallel_maintenance_workers;

-- What PRISM decided:

SELECT name, setting, source
  FROM prism_index_settings('sec8k_passages_prism_idx')
 WHERE name IN ('dim', 'metric', 'nlist', 'nprobe');

-- Expected:
--   name  | setting | source
-- --------+---------+---------
--  dim    | 768     | column
--  metric | cosine  | opclass
--  nlist  | 26      | auto
--  nprobe | 10      | auto
--
-- nlist: the 724 passages are in 26 clusters, about 28 each.
-- nprobe: by default a search reads the 10 clusters nearest the query and
-- skips the other 16.


-- ============================================================================
-- ## The search pattern
-- ============================================================================
-- The query's vector comes from sec8k_queries (step 01 explains why). The
-- search starts from that row, and for it, runs the nearest-neighbour scan:
--
--   FROM sec8k_queries q
--   CROSS JOIN LATERAL (... ORDER BY p.embedding <=> q.embedding LIMIT 5) p
--   WHERE q.query = :'q'
--
-- LATERAL lets the inner query use q.embedding. ORDER BY distance with a
-- LIMIT is what the PRISM index serves.
--
-- The passage column uses sec8k_highlight, as in step 02. Here the brackets
-- don't explain the ranking: semantic search compares vectors, not words. They
-- show which query words the passage happens to contain, and a passage with
-- none of them shows its start, with no brackets.
--
-- Starting from the query row also makes a typo safe: if :'q' isn't one of
-- the 8 queries, there is no row, the scan never runs, and you get 0 rows.
-- The tempting shorter form, ORDER BY embedding <=> (SELECT embedding FROM
-- sec8k_queries WHERE query = :'q'), hands the scan a NULL vector on a typo,
-- and pg_vectorsearch 0.1.0 then crashes the database session (fixed
-- upstream after 0.1.0, issue #377). Never let a NULL vector reach a PRISM
-- scan.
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
-- Keyword search (step 02) found 3 relevant passages for this query, all in
-- press releases that happened to share its words.

\set q 'executive leaving the company'

SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_highlight(p.content, :'q') AS passage
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT ticker, accepted_at, items, content, embedding <=> q.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';

-- Expected:
--  distance | ticker |   filed    | items  |                                          passage
-- ----------+--------+------------+--------+--------------------------------------------------------------------------------------------
--     0.293 | NFLX   | 2026-07-30 | {5.02} | Sweeney notified Netflix, Inc. (the “[Company]”) that she was resigning from
--     0.296 | CRM    | 2026-08-05 | {5.02} | Salesforce, Inc. (the “[Company]”) announced that Srini Tallapragada has decided to step
--     0.311 | NKE    | 2026-08-10 | {5.02} | Nielsen informed NIKE, Inc. (the “[Company]”) of her intent to resign
--     0.311 | NVDA   | 2026-07-02 | {5.02} | Ajay K. Puri, [Executive] Vice President, Worldwide Field Operations of NVIDIA Corporation
--     0.324 | WFC    | 2026-09-23 | {5.02} | September 23, 2026, Wells Fargo & [Company] (the “[Company]”) announced the appointment
--
-- Five Item 5.02 filings: a Salesforce president steps down, a Nike officer
-- resigns, an NVIDIA executive retires, a Wells Fargo officer changes role,
-- and a Netflix director resigns. None of them says "leaving"; the meaning
-- matches.

\set q 'company borrowed money by selling bonds'

SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_highlight(p.content, :'q') AS passage
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT ticker, accepted_at, items, content, embedding <=> q.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';

-- Expected:
--  distance | ticker |   filed    |      items       |                                     passage
-- ----------+--------+------------+------------------+----------------------------------------------------------------------------------
--     0.325 | AMD    | 2026-08-17 | {1.01,2.03,9.01} | series of Notes, unless the [Company] has given notice to redeem such
--     0.339 | BA     | 2026-08-28 | {1.01,2.03,9.01} | August 24, 2026, The Boeing [Company] (“Boeing”) entered into a $3.0 billion
--     0.345 | BA     | 2026-08-28 | {1.01,2.03,9.01} | Reference is hereby made to that certain five-year revolving
--     0.345 | BA     | 2026-08-28 | {1.01,2.03,9.01} | among The Boeing [Company] for itself and on behalf of its Subsidiaries
--     0.347 | MRK    | 2026-08-04 | {2.02,9.01}      | loss) income attributable to the [Company]. 3 The [Company] is providing certain
--
-- AMD's notes offering and three passages of Boeing's credit agreement,
-- all filed with item 2.03, "Creation of a Direct Financial Obligation". No
-- Ken Bond: the model reads "bonds" as debt, from the words around it. The
-- fifth row, from Merck, is not about debt at all; step 04 shows how
-- combining both searches handles rows like it.


-- ============================================================================
-- ## Where semantic search fails
-- ============================================================================
-- A rare name is the reverse case. The model has no meaning for "Blackwell"
-- that ties it to NVIDIA's chips in these filings.

\set q 'Blackwell'

SELECT round(p.distance::numeric, 3) AS distance,
       p.ticker, p.accepted_at::date AS filed, p.items, sec8k_highlight(p.content, :'q') AS passage
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT ticker, accepted_at, items, content, embedding <=> q.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';

-- Expected:
--  distance | ticker |   filed    |      items       |                           passage
-- ----------+--------+------------+------------------+--------------------------------------------------------------
--     0.459 | ORCL   | 2026-09-10 | {2.02,8.01,9.01} | New 100% Agentic AI Health Care Management System for Hospit
--     0.481 | ABBV   | 2026-09-03 | {7.01,9.01}      | guidance excludes any impact from acquired IPR&D and milesto
--     0.483 | JNJ    | 2026-08-04 | {5.02,9.01}      | Tom Cavanaugh joined Johnson & Johnson in 2017, and has held
--     0.485 | ABBV   | 2026-07-31 | {2.02,9.01}      | •AbbVie announced topline results from the Phase 3 EPCORE DL
--     0.488 | ABBV   | 2026-07-31 | {2.02,9.01}      | •AbbVie announced the U.S. Food and Drug Administration (FDA
--
-- None of these mention Blackwell; keyword search found the three that do.
-- The distances tell you: about 0.46 here, against 0.29 for the best
-- "executive leaving" match. Semantic search always returns its LIMIT, even
-- when nothing is close. It never says "no match".


-- ============================================================================
-- ## More like this
-- ============================================================================
-- Any passage's embedding works as a query, so semantic search can find
-- passages like one you already have, with no query text at all. Start from
-- the Home Depot passage of step 01 (its CEO takes medical leave) and find
-- the closest passages in other filings.
--
-- The LIMIT inside is larger than the 5 rows shown, because the outer WHERE
-- drops rows after the scan has picked them.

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

-- Expected:
--  distance | ticker |   filed    |    items    |                           passage
-- ----------+--------+------------+-------------+--------------------------------------------------------------
--     0.126 | HD     | 2026-08-21 | {5.02}      | Item 5.02 Departure of Directors or Certain Officers; Electi
--     0.137 | HD     | 2026-08-18 | {2.02,9.01} | •Adjusted(1) diluted earnings-per-share to grow approximatel
--     0.192 | HD     | 2026-08-18 | {2.02,9.01} | These statements are not guarantees of future performance an
--     0.194 | HD     | 2026-08-18 | {2.02,9.01} | Document Exhibit 99.1 The Home Depot Announces Second Quarte
--     0.198 | HD     | 2026-08-18 | {2.02,9.01} | Non-GAAP Financial Measures To provide additional transparen
--
-- All Home Depot. Every passage starts with its title line, which names the
-- company, so the closest passages are the same company's other filings.
-- To find the same KIND of event at other companies, leave the company out:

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

-- Expected:
--  distance | ticker |   filed    |    items    |                           passage
-- ----------+--------+------------+-------------+--------------------------------------------------------------
--     0.237 | JNJ    | 2026-08-04 | {5.02,9.01} | Tom Cavanaugh joined Johnson & Johnson in 2017, and has held
--     0.244 | NKE    | 2026-08-10 | {5.02}      | Item 5.02. Departure of Directors or Certain Officers; Elect
--     0.256 | CRM    | 2026-08-05 | {5.02}      | Item 5.02 Departure of Directors or Certain Officers; Electi
--     0.263 | WFC    | 2026-09-23 | {5.02}      | Item 5.02 Departure of Directors or Certain Officers; Electi
--     0.263 | NFLX   | 2026-07-30 | {5.02}      | Item 5.02 Departure of Directors or Certain Officers; Electi
--
-- Executive changes at five other companies. The LIMIT is now 40, because
-- Home Depot's own passages fill the nearest places and the WHERE drops them.
-- If the filter removes more rows than the LIMIT leaves, you get fewer
-- than 5.


-- ============================================================================
-- ## PRISM is approximate
-- ============================================================================
-- A PRISM search reads only the clusters nearest the query, then re-ranks a
-- pool of candidates with exact distances. A true neighbour can sit in a
-- cluster it skipped, or fall outside the pool. To see the exact answer,
-- turn index scans off: the database then computes all 724 distances.

\set q 'share repurchase authorization'

-- With the index:

SELECT round(p.distance::numeric, 4) AS distance, p.id, p.ticker, sec8k_highlight(p.content, :'q') AS passage
  FROM sec8k_queries q
 CROSS JOIN LATERAL (
        SELECT id, ticker, content, embedding <=> q.embedding AS distance
          FROM sec8k_passages
         ORDER BY distance
         LIMIT 5) p
 WHERE q.query = :'q';

-- Expected:
--  distance |         id         | ticker |                                 passage
-- ----------+--------------------+--------+--------------------------------------------------------------------------
--    0.3697 | 119312526318147000 | GS     | purchase, redeem or otherwise acquire, [shares] of its common stock will
--    0.3738 | 110465926098367002 | ABBV   | series being redeemed plus accrued and unpaid interest there
--    0.3781 | 119312526373026001 | XOM    | Registered & Certified Mail: Regular Mail or Courier: In Per
--    0.3853 | 119312526354029004 | AMD    | Upon the occurrence of a Change of Control Triggering Event
--    0.3901 | 119312526373026000 | XOM    | EX-99.1 Exhibit 99.1 NOTICE OF FULL REDEMPTION XTO ENERGY IN

-- Exact, every distance computed:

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

-- Expected:
--  distance |         id         | ticker |                                    passage
-- ----------+--------------------+--------+-------------------------------------------------------------------------------
--    0.3697 | 119312526318147000 | GS     | purchase, redeem or otherwise acquire, [shares] of its common stock will
--    0.3738 | 110465926098367002 | ABBV   | series being redeemed plus accrued and unpaid interest there
--    0.3781 | 119312526373026001 | XOM    | Registered & Certified Mail: Regular Mail or Courier: In Per
--    0.3853 | 119312526354029004 | AMD    | Upon the occurrence of a Change of Control Triggering Event
--    0.3895 |   7085826000364000 | BAC    | Dividend 14% to $0.32 Per [Share] CHARLOTTE, NC – Bank of America Corporation
--
-- The index scan missed one of the true five. Over the 8 queries, the
-- default settings return 38 of the 40 exact top-5 rows; the two misses are
-- this query and 'quarterly dividend'.
--
-- Three ways to close the gap, each measured on these 8 queries:
--
--   Ask for more rows. The re-rank pool grows with the LIMIT: with LIMIT 20,
--   the first 5 rows are exact for all 8 queries. Step 04 uses this.
--
--   SET prism.rerank_pool = -1
--       re-rank every candidate from the clusters it reads, not a pool sized
--       from the LIMIT. 40 of 40.
--
--   SET prism.nprobe = 26
--       read all 26 clusters. 40 of 40, but the index then saves nothing
--       over computing every distance.
--
-- Try the second one: set it, rerun the "with the index" query above, and
-- it matches the exact list.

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

-- Expected:
--  distance |         id         | ticker |                                    passage
-- ----------+--------------------+--------+-------------------------------------------------------------------------------
--    0.3697 | 119312526318147000 | GS     | purchase, redeem or otherwise acquire, [shares] of its common stock will
--    0.3738 | 110465926098367002 | ABBV   | series being redeemed plus accrued and unpaid interest there
--    0.3781 | 119312526373026001 | XOM    | Registered & Certified Mail: Regular Mail or Courier: In Per
--    0.3853 | 119312526354029004 | AMD    | Upon the occurrence of a Change of Control Triggering Event
--    0.3895 |   7085826000364000 | BAC    | Dividend 14% to $0.32 Per [Share] CHARLOTTE, NC – Bank of America Corporation
--
-- At 724 passages, all of this takes a millisecond or two, and an exact scan
-- would do. The index matters at millions of rows, where reading every
-- vector is too slow. There, measure the miss rate on your own queries, the
-- way this section does, before you choose the settings.
