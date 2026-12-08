-- ============================================================================
-- # Search Market News: Step 01, Load the 8-K sentences
-- ============================================================================
-- A company that has material news must tell the market within four business
-- days, and it does that by filing a Form 8-K with the SEC. Earnings, a CEO
-- leaving, a buyback, a new debt issue, an acquisition: each arrives as an
-- 8-K, often with the press release attached as exhibit 99.1.
--
-- The SQL files in this directory search three months of those filings in
-- three ways:
--
--   02_keyword_search.sql   BM25 ranking with pg_textsearch
--   03_semantic_search.sql  vector similarity with a PRISM index (pg_vectorsearch)
--   04_hybrid_search.sql    both, fused into one ranking
--
-- This file creates the tables and loads the data.
-- ============================================================================
-- ## Prerequisites
-- ============================================================================
-- 1. PostgreSQL 18 with the extensions vector, pg_textsearch and
--    pg_vectorsearch. The README starts one in Docker:
--      timescale/timescaledb-ha:pg18.6-ts2.31.0
-- 2. psql, with curl and gzip on the same machine: \copy below runs them
--    there to stream the data from S3.
-- ============================================================================
-- ## In This File
-- ============================================================================
-- - The data:       what an 8-K is, and how a filing becomes searchable sentences
-- - Embeddings:     a stored vector(768) column next to the text it came from
-- - Stored queries: how SQL alone runs a semantic search when the query
--                   vectors are computed ahead of time
-- ============================================================================


-- ============================================================================
-- ## Reset
-- ============================================================================
-- Run this block to drop everything this file creates. Dropping the tables
-- also drops the search indexes of steps 02 and 03.

DROP TABLE IF EXISTS sec8k_sentences CASCADE;
DROP TABLE IF EXISTS sec8k_queries CASCADE;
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
-- ## The sentences table
-- ============================================================================
-- Search works on sentences, not whole filings. A press release can run to
-- 4,000 words about a dozen topics. A sentence is usually about one thing, so
-- its embedding means one thing, and a result shows exactly the words that
-- matched.
--
-- Each filing was cut into passages of about 350 words on paragraph breaks,
-- each starting with the filing's title line, "COMPANY: 8-K item names". Each
-- passage was then split into sentences. passage_id and sentence_number keep
-- that order: a passage's sentences, joined in sentence_number order, give
-- back the passage exactly, because each sentence keeps the whitespace after
-- it. Sentence 1 of every passage is the title line.
--
-- Every sentence has an embedding, headings and table cells included. A
-- fragment such as "SIGNATURES" means little, so its vector lands far from
-- any real query and its distance keeps it out of the results. The title
-- line is different: it names the 8-K items, so it is close to many queries,
-- and every passage of a filing repeats it. Step 03 shows what that does to
-- a search, and how returning passages instead of sentences fixes it. The
-- vectors are rounded to 4 decimal places to keep the download small.
--
-- The filing columns (filing_id, ticker, company, form, items, accepted_at,
-- url) repeat on each sentence, so every search reads one table, with no join.

CREATE TABLE sec8k_sentences (
  id              BIGINT PRIMARY KEY,     -- 1 to 23,844, in passage and sentence order
  passage_id      BIGINT NOT NULL,        -- filing_id * 1000 + passage number
  sentence_number INT NOT NULL,           -- position in the passage, from 1 (the title line)
  filing_id       BIGINT NOT NULL,        -- the SEC accession number, digits only
  ticker          TEXT NOT NULL,
  company         TEXT NOT NULL,
  form            TEXT NOT NULL,          -- 8-K, or 8-K/A for an amendment
  items           TEXT[] NOT NULL,        -- 8-K item numbers, e.g. {2.02,9.01}
  accepted_at     TIMESTAMPTZ NOT NULL,   -- when EDGAR accepted the filing
  url             TEXT NOT NULL,          -- the document on sec.gov
  words           INT NOT NULL,           -- words in this sentence
  sentence        TEXT NOT NULL,          -- with the whitespace that follows it
  embedding       VECTOR(768) NOT NULL,   -- nomic-embed-text-v1.5, unit length
  UNIQUE (passage_id, sentence_number)
);

-- The queries that step 03 and step 04 can search by meaning.
--
-- Semantic search compares the query's vector with each sentence's vector.
-- SQL can't run the embedding model, so the queries below were embedded ahead
-- of time with the same model, and their vectors ship in a second file.
-- Keyword search (step 02) needs no vector, so there you can type anything.
-- To search by meaning with any text, use search.py: it runs the model in
-- Python and passes the vector to the same SQL.

CREATE TABLE sec8k_queries (
  query     TEXT PRIMARY KEY,
  embedding VECTOR(768) NOT NULL      -- nomic-embed-text-v1.5, unit length
);

-- A display helper, used by every search in steps 02 to 04: a sentence on
-- one line, cut to a length, so a result fits the terminal. It plays no
-- part in any ranking.
CREATE OR REPLACE FUNCTION sec8k_preview(sentence TEXT, len INT DEFAULT 80)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
  SELECT left(btrim(regexp_replace(sentence, '\s+', ' ', 'g')), len)
$$;

-- A second display helper, for keyword and hybrid searches: the sentence
-- with each of the query's words in [brackets]. ts_headline finds the words
-- with the same 'english' configuration as the bm25 index of step 02, so it
-- marks the stemmed forms that matched ("leave" for "leaving"). BM25 matches
-- a sentence that has ANY of the query's words, so the query is turned into
-- an OR: plainto_tsquery joins words with &, replaced by |. A long sentence
-- shows the part around the matches. A sentence with none of the words (a
-- hybrid result that only semantic search found) shows its start.
CREATE OR REPLACE FUNCTION sec8k_highlight(sentence TEXT, q TEXT)
RETURNS TEXT LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN to_tsvector('english', body) @@ query
              THEN ts_headline('english', body, query,
                               'StartSel=[, StopSel=], MaxWords=12, MinWords=6, MaxFragments=1')
              ELSE left(body, 80)
         END
    FROM (SELECT btrim(regexp_replace(sentence, '\s+', ' ', 'g'))                  AS body,
                 replace(plainto_tsquery('english', q)::text, '&', '|')::tsquery AS query) t
$$;


-- ============================================================================
-- ## Load
-- ============================================================================
-- \copy ... FROM PROGRAM runs the command on YOUR machine, where psql runs, and
-- streams its output to the database: curl reads the file from S3 and gzip
-- unpacks it, so nothing is saved to disk. The server-side form, COPY ... FROM
-- PROGRAM, runs the command on the database server instead. It needs
-- superuser, and Tiger Cloud doesn't allow it.
--
-- If the download breaks between two rows, psql keeps the rows it received
-- and reports the error after them. The summary under "What was loaded"
-- shows the full count, 23,844 sentences; a smaller number means a broken
-- load.
--
-- items arrive as array literals ('{2.02,9.01}') and embeddings as pgvector
-- literals ('[0.012,-0.034,...]'), so no conversion is needed.

\copy sec8k_sentences FROM PROGRAM 'curl -sfL https://timescale-demo-data.s3.us-east-1.amazonaws.com/market-news-search/sec-8k-2026q3-sentences-nomic768.csv.gz | gzip -dc' WITH (FORMAT csv, HEADER)
\copy sec8k_queries   FROM PROGRAM 'curl -sfL https://timescale-demo-data.s3.us-east-1.amazonaws.com/market-news-search/sec-8k-2026q3-queries-nomic768.csv.gz | gzip -dc'   WITH (FORMAT csv, HEADER)

-- Rewrite the table in id order. Step 03's PRISM index samples rows in
-- physical order when it builds, and a bulk load does not leave the rows in
-- file order: a row that doesn't fit on the current page can land on an
-- earlier page with free space. CLUSTER puts the rows in the same order on
-- every load, so the PRISM build is repeatable and its results match the
-- expected output in step 03.
CLUSTER sec8k_sentences USING sec8k_sentences_pkey;
ANALYZE sec8k_sentences, sec8k_queries;


-- ============================================================================
-- ## What was loaded
-- ============================================================================

SELECT count(*)                    AS sentences,
       count(DISTINCT passage_id)  AS passages,
       count(DISTINCT filing_id)   AS filings,
       count(DISTINCT ticker)      AS tickers,
       min(accepted_at)::date      AS first_filed,
       max(accepted_at)::date      AS last_filed
  FROM sec8k_sentences;

-- Expected:
--  sentences | passages | filings | tickers | first_filed | last_filed
-- -----------+----------+---------+---------+-------------+------------
--      23844 |      724 |     103 |      40 | 2026-07-01  | 2026-09-29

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
  FROM sec8k_sentences, unnest(items) AS item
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

-- The first sentences of one passage, to show the shape of the data:
-- sentence 1 is the title line, then a heading, an exhibit label and the
-- press release itself. This is Home Depot's announcement that its CEO is
-- taking medical leave.

SELECT id, sentence_number, words, sec8k_preview(sentence, 70) AS sentence
  FROM sec8k_sentences
 WHERE passage_id = 35495026000141000
 ORDER BY sentence_number
 LIMIT 8;

-- Expected:
--   id  | sentence_number | words |                                sentence
-- ------+-----------------+-------+------------------------------------------------------------------------
--  6921 |               1 |    16 | HOME DEPOT, INC.: Departure or Appointment of Directors or Officers; C
--  6922 |               2 |     2 | Document
--  6923 |               3 |     3 | Exhibit 99.1
--  6924 |               4 |    14 | The Home Depot Announces Interim Management Plans While CEO Takes Temp
--  6925 |               5 |    31 | ATLANTA, Aug. 12, 2026 – The Home Depot®, the world's largest home imp
--  6926 |               6 |    12 | The company expects Decker to return within the next few months.
--  6927 |               7 |    29 | The board of directors, in alignment with Decker’s recommendation, has
--  6928 |               8 |    29 | Ann-Marie Campbell, senior EVP, will provide oversight of Home Depot’s

-- The same passage, rebuilt from its sentences. Joining them in
-- sentence_number order gives back the original text, line breaks included.

SELECT left(string_agg(sentence, '' ORDER BY sentence_number), 330) AS passage_starts
  FROM sec8k_sentences
 WHERE passage_id = 35495026000141000;

-- Expected:
--                                                       passage_starts
-- --------------------------------------------------------------------------------------------------------------------------
--  HOME DEPOT, INC.: Departure or Appointment of Directors or Officers; Compensatory Arrangements; Regulation FD Disclosure+
--  Document                                                                                                                +
--  Exhibit 99.1                                                                                                            +
--  The Home Depot Announces Interim Management Plans While CEO Takes Temporary Medical Leave                               +
--  ATLANTA, Aug. 12, 2026 – The Home Depot®, the world's largest home improvement retailer, today an
