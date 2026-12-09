-- ============================================================================
-- # Search Market News: Step 01, Load the 8-K passages
-- ============================================================================
-- A company that has material news must tell the market within four business
-- days, and it does that by filing a Form 8-K with the SEC. Earnings, a CEO
-- leaving, a buyback, a new debt issue, an acquisition: each arrives as an
-- 8-K, often with the press release attached as exhibit 99.1.
--
-- This workshop searches three months of those filings three ways:
--
--   02_keyword_search.sql   BM25 ranking with pg_textsearch
--   03_semantic_search.sql  vector similarity with a PRISM index (pg_vectorsearch)
--   04_hybrid_search.sql    both, fused into one ranking
--
-- This step creates the tables and loads the data.
-- ============================================================================
-- ## Prerequisites
-- ============================================================================
-- 1. PostgreSQL 18 with the extensions vector, pg_textsearch and
--    pg_vectorsearch. The README starts one in Docker:
--      timescale/timescaledb-ha:pg18.6-ts2.31.0
-- 2. psql, run FROM THE WORKSHOP DIRECTORY: \copy below reads _data/...
--    relative to where psql started.
-- 3. The two data files in _data/, downloaded and checksum-verified (README,
--    step 3).
-- ============================================================================
-- ## What You'll Learn
-- ============================================================================
-- - The data:      what an 8-K is, and how a filing becomes searchable passages
-- - Embeddings:    a stored vector(768) column next to the text it came from
-- - Fixed queries: how SQL alone can run a semantic search, when the query
--                  vectors are computed ahead of time
-- ============================================================================


-- ============================================================================
-- ## Reset
-- ============================================================================
-- (highlight and run this block to reset the workshop environment)
-- Dropping the tables also drops the search indexes of steps 02 and 03.

DROP TABLE IF EXISTS sec8k_queries CASCADE;
DROP TABLE IF EXISTS sec8k_passages CASCADE;
DROP FUNCTION IF EXISTS sec8k_preview(TEXT, INT);
DROP FUNCTION IF EXISTS sec8k_highlight(TEXT, TEXT);


-- ============================================================================
-- ## Extensions
-- ============================================================================
-- vector          pgvector: the vector(n) column type and the distance
--                 operators, such as <=> for cosine distance.
-- pg_textsearch   the bm25 index and the <@> scoring operator (step 02).
-- pg_vectorsearch the prism index for nearest-neighbour search (step 03).

CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_textsearch;
CREATE EXTENSION IF NOT EXISTS pg_vectorsearch;

SELECT extname, extversion FROM pg_extension
 WHERE extname IN ('vector', 'pg_textsearch', 'pg_vectorsearch') ORDER BY 1;

-- Expected:
--      extname     | extversion
-- -----------------+------------
--  pg_textsearch   | 1.5.1
--  pg_vectorsearch | 0.1.0
--  vector          | 0.8.7


-- ============================================================================
-- ## The passages table
-- ============================================================================
-- Search works on passages, not whole filings. A press release can run to
-- 4,000 words, and an embedding of all of it blurs every topic in it into one
-- vector. So each filing is split on paragraph breaks into passages of about
-- 350 words (about 500 tokens for the embedding model). Every passage starts
-- with the filing's title, "COMPANY: 8-K item names", so a passage still
-- names its company and event when it is read alone.
--
-- One filing gives one or more passages. The filing columns (ticker, company,
-- form, items, url) repeat on each of its passages, so every query in this
-- workshop reads one table.

CREATE TABLE sec8k_passages (
  id          BIGINT PRIMARY KEY,     -- filing_id * 1000 + passage
  filing_id   BIGINT NOT NULL,        -- the SEC accession number, digits only
  passage     INT NOT NULL,           -- position in the filing, from 0
  ticker      TEXT NOT NULL,
  company     TEXT NOT NULL,
  form        TEXT NOT NULL,          -- 8-K, or 8-K/A for an amendment
  items       TEXT[] NOT NULL,        -- 8-K item numbers, e.g. {2.02,9.01}
  accepted_at TIMESTAMPTZ NOT NULL,   -- when EDGAR accepted the filing
  url         TEXT NOT NULL,          -- the document on sec.gov
  words       INT NOT NULL,           -- words in this passage
  content     TEXT NOT NULL,          -- title line + passage text
  embedding   VECTOR(768) NOT NULL    -- nomic-embed-text-v1.5, unit length
);

-- The queries that step 03 and step 04 can search by meaning.
--
-- Semantic search compares the query's vector with each passage's vector.
-- SQL can't run the embedding model, so the queries below were embedded ahead
-- of time with the same model, and their vectors ship in a second file.
-- Keyword search (step 02) needs no vector, so there you can type anything.
-- To search by meaning with your own words, use search.py after step 04: it
-- runs the model in Python and passes the vector to the same SQL.

CREATE TABLE sec8k_queries (
  query     TEXT PRIMARY KEY,
  embedding VECTOR(768) NOT NULL      -- nomic-embed-text-v1.5, unit length
);

-- Two display helpers. Neither plays any part in a ranking.
--
-- sec8k_preview, for searches with no query text ("more like this" in step
-- 03): the start of a passage's text, without its title line and on one
-- line, so a result fits the terminal.
CREATE OR REPLACE FUNCTION sec8k_preview(content TEXT, len INT DEFAULT 60)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
  SELECT left(regexp_replace(substr(content, strpos(content, E'\n') + 1), '\s+', ' ', 'g'), len)
$$;

-- sec8k_highlight, for every search with query text (steps 02 to 04): the
-- part of the passage where the query's words occur, with each of those
-- words in [brackets].
--
-- ts_headline finds the words with the same 'english' configuration as the
-- bm25 index of step 02, so it marks the stemmed forms that matched ("Leave"
-- for "leaving"). BM25 matches a passage that has ANY of the query's words,
-- so the query becomes an OR: plainto_tsquery joins the words with &, and
-- the function replaces each & with |. MaxFragments=1 picks the one stretch
-- of 6 to 12 words with the most matches. A passage with none of the words
-- (which semantic search can return) shows its start.
CREATE OR REPLACE FUNCTION sec8k_highlight(content TEXT, q TEXT)
RETURNS TEXT LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN to_tsvector('english', body) @@ query
              THEN ts_headline('english', body, query,
                               'StartSel=[, StopSel=], MaxWords=12, MinWords=6, MaxFragments=1')
              ELSE left(body, 60)
         END
    FROM (SELECT btrim(regexp_replace(substr(content, strpos(content, E'\n') + 1), '\s+', ' ', 'g')) AS body,
                 replace(plainto_tsquery('english', q)::text, '&', '|')::tsquery AS query) t
$$;


-- ============================================================================
-- ## Load
-- ============================================================================
-- \copy ... FROM PROGRAM runs gzip on YOUR machine and streams the CSV to the
-- database. items arrive as array literals ('{2.02,9.01}') and embeddings as
-- pgvector literals ('[0.012,-0.034,...]'), so no conversion is needed.

\copy sec8k_passages FROM PROGRAM 'gzip -dc _data/sec-8k-2026q3-passages-nomic768.csv.gz' WITH (FORMAT csv, HEADER)
\copy sec8k_queries  FROM PROGRAM 'gzip -dc _data/sec-8k-2026q3-queries-nomic768.csv.gz'  WITH (FORMAT csv, HEADER)

-- Rewrite the table in id order. Step 03's PRISM index samples rows in
-- physical order when it builds, and a bulk load does not leave the rows in
-- file order: a row that doesn't fit on the current page can land on an
-- earlier page with free space. CLUSTER gives every attendee the same order,
-- so the same index, so the same results as the expected output in step 03.
CLUSTER sec8k_passages USING sec8k_passages_pkey;
ANALYZE sec8k_passages, sec8k_queries;


-- ============================================================================
-- ## What was loaded
-- ============================================================================

SELECT count(*)                    AS passages,
       count(DISTINCT filing_id)   AS filings,
       count(DISTINCT ticker)      AS tickers,
       min(accepted_at)::date      AS first_filed,
       max(accepted_at)::date      AS last_filed,
       round(avg(words))           AS avg_words
  FROM sec8k_passages;

-- Expected:
--  passages | filings | tickers | first_filed | last_filed | avg_words
-- ----------+---------+---------+-------------+------------+-----------
--       724 |     103 |      40 | 2026-07-01  | 2026-09-29 |       346

-- The 8-K items say what kind of event a filing reports. The ones that matter
-- most in this data:
--   2.02  Results of Operations and Financial Condition (earnings)
--   5.02  Departure or Appointment of Directors or Officers
--   7.01  Regulation FD Disclosure (investor presentations, outlooks)
--   8.01  Other Events (debt offerings, buybacks, dividends, and more)
--   1.01  Entry into a Material Definitive Agreement
--   2.03  Creation of a Direct Financial Obligation (new debt)
-- Item 9.01 only lists the attached exhibits, so it is left out here.

SELECT item, count(DISTINCT filing_id) AS filings
  FROM sec8k_passages, unnest(items) AS item
 WHERE item <> '9.01'
 GROUP BY item
 ORDER BY filings DESC, item;

-- Expected:
--  item | filings
-- ------+---------
--  2.02 |      41
--  8.01 |      23
--  7.01 |      21
--  5.02 |      20
--  1.01 |       5
--  2.03 |       5
--  5.03 |       5
--  1.02 |       1
--  3.02 |       1
--  3.03 |       1
--  5.07 |       1

-- One passage, to see the shape of the data. Step 03 comes back to it.

SELECT id, filing_id, passage, ticker, accepted_at::date AS filed, items, words
  FROM sec8k_passages
 WHERE id = 35495026000141000;

-- Expected:
--         id         |   filing_id    | passage | ticker |   filed    |      items       | words
-- -------------------+----------------+---------+--------+------------+------------------+-------
--  35495026000141000 | 35495026000141 |       0 | HD     | 2026-08-12 | {5.02,7.01,9.01} |   395

SELECT left(content, 330) AS content_starts
  FROM sec8k_passages
 WHERE id = 35495026000141000;

-- Expected:
--                                                       content_starts
-- --------------------------------------------------------------------------------------------------------------------------
--  HOME DEPOT, INC.: Departure or Appointment of Directors or Officers; Compensatory Arrangements; Regulation FD Disclosure+
--  Document                                                                                                                +
--  Exhibit 99.1                                                                                                            +
--  The Home Depot Announces Interim Management Plans While CEO Takes Temporary Medical Leave                               +
--  ATLANTA, Aug. 12, 2026 – The Home Depot®, the world's largest home improvement retailer, today an

-- The fixed queries, ready for steps 03 and 04:

SELECT query, vector_dims(embedding) AS dims FROM sec8k_queries ORDER BY query;

-- Expected:
--                   query                  | dims
-- -----------------------------------------+------
--  Blackwell                               |  768
--  company borrowed money by selling bonds |  768
--  demand for AI chips                     |  768
--  executive leaving the company           |  768
--  quarterly dividend                      |  768
--  raised full-year guidance               |  768
--  senior notes due 2035                   |  768
--  share repurchase authorization          |  768
