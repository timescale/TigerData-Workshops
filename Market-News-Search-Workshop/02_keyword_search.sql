-- ============================================================================
-- # Search Market News: Step 02, Keyword search with BM25
-- ============================================================================
-- Keyword search finds sentences that contain the words of the query, and
-- ranks them with BM25, the ranking function behind most search engines:
--
--   * a sentence that uses a query word more often ranks higher, but each
--     extra use counts for less than the one before;
--   * a rare word counts for more than a common one: "Blackwell" appears in
--     3 of the 23,844 sentences, "company" in 849;
--   * a long sentence is discounted, so it can't win just by containing more
--     words.
--
-- pg_textsearch adds BM25 to PostgreSQL as an index type, bm25, and an
-- operator, <@>, that scores a row against a query.
--
-- Run step 01 first.
-- ============================================================================
-- ## In This File
-- ============================================================================
-- - The bm25 index and its settings: text_config, k1 and b
-- - The search pattern: score with <@>, keep rows that match, sort, limit
-- - What the index sees: stemmed words, not the text you typed
-- - What keyword search can't do: find a meaning stated in other words
-- ============================================================================


-- ============================================================================
-- ## Reset
-- ============================================================================
-- Run this block to drop the index this file creates.

DROP INDEX IF EXISTS sec8k_sentences_bm25_idx;


-- ============================================================================
-- ## The bm25 index
-- ============================================================================
-- text_config = 'english'
--     How text becomes terms, the same configurations PostgreSQL full-text
--     search uses. 'english' lowercases, drops stop words ("the", "of") and
--     stems each word to its root, so "repurchased" and "repurchases" match
--     a query for "repurchase". Filings are written in English, so this is
--     the right choice here; 'simple' would keep every word as it is.
--     How configurations work, and how to list them:
--     https://www.postgresql.org/docs/18/textsearch-configuration.html
--
-- k1 = 1.2
--     How fast repeated uses of a word stop adding to the score. Allowed
--     values: 0.1 to 10. 1.2 is the usual default. Higher values reward
--     repetition more.
--
-- b = 0.75
--     How much a long sentence is discounted, and a short one rewarded.
--     Allowed values: 0 to 1, where 0 means not at all and 1 means fully.
--     0.75 is the usual default. Sentences here are short and uneven: the
--     average is 11.6 words, the middle 80% have 2 to 25. At the default, one
--     use of a word scores about 1.5 times as much in a 2-word line as in a
--     sentence of average length, and about two-thirds as much in a 25-word
--     sentence. The last search below shows what that does.

CREATE INDEX IF NOT EXISTS sec8k_sentences_bm25_idx
    ON sec8k_sentences
 USING bm25 (sentence)
  WITH (text_config = 'english', k1 = 1.2, b = 0.75);


-- ============================================================================
-- ## A first search
-- ============================================================================
-- Blackwell is the name of an NVIDIA chip family. A product name is the
-- easiest case for keyword search: one rare word, used only where it is
-- meant.
--
-- Every keyword search below uses this pattern:
--
--   sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx')
--       the BM25 score of the sentence for the query. to_bm25query names the
--       index, because the index holds the word statistics the score needs.
--
--   WHERE ... < 0
--       keeps only the matches. pg_textsearch scores are NEGATIVE: lower is
--       better, and a sentence with none of the query's words scores exactly 0.
--
--   ORDER BY ... LIMIT 5
--       the five best matches. The index returns them in score order.
--
--   sec8k_highlight(sentence, :'q')
--       a display helper from step 01. It shows the sentence with each of
--       the query's words in [brackets], so you can see why it matched. It
--       plays no part in the ranking.
--
-- \set stores the query text in a psql variable; :'q' inserts it as a quoted
-- string. To search for something else, change the \set line and run again.

\set q 'Blackwell'

SELECT round((sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(sentence, :'q') AS sentence
  FROM sec8k_sentences
 WHERE sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') < 0
 ORDER BY sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx')
 LIMIT 5;

-- Expected:
--  score | ticker |   filed    |    items    |                                           sentence
-- -------+--------+------------+-------------+-----------------------------------------------------------------------------------------------
--  -6.08 | NVDA   | 2026-08-26 | {2.02,9.01} | Revealed that NVIDIA [Blackwell] led across every category in the MLPerf Training
--  -5.00 | NVDA   | 2026-08-26 | {2.02,9.01} | products, services and technologies, including [Blackwell] and Vera Rubin, and related trends
--  -4.26 | INTC   | 2026-07-23 | {2.02,9.01} | processors, SambaNova RDUs and NVIDIA [Blackwell] GPUs
--
-- Three sentences use the word, and all three come back: two from NVIDIA's
-- earnings release, and one from Intel's. LIMIT 5 asked for five, but
-- nothing else matches, so nothing else is returned.

-- The plan confirms the index does the work:

EXPLAIN (COSTS OFF)
SELECT id
  FROM sec8k_sentences
 WHERE sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') < 0
 ORDER BY sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx')
 LIMIT 5;

-- Expected:
--                                                 QUERY PLAN
-- ----------------------------------------------------------------------------------------------------------
--  Limit
--    ->  Index Scan using sec8k_sentences_bm25_idx on sec8k_sentences
--          Order By: (sentence <@> 'sec8k_sentences_bm25_idx:Blackwell'::bm25query)
--          Filter: ((sentence <@> 'sec8k_sentences_bm25_idx:Blackwell'::bm25query) < '0'::double precision)
--
-- On Tiger Cloud the plan has one more line, "Allocated Memory: ...". It
-- reports the plan's memory use and changes nothing else.


-- ============================================================================
-- ## What the index sees
-- ============================================================================
-- The index doesn't store your words. It stores the terms text_config makes
-- of them, and the query goes through the same steps. to_tsvector shows them:

SELECT to_tsvector('english', 'repurchased repurchases repurchase buybacks authorization authorized') AS terms;

-- Expected:
--                    terms
-- --------------------------------------------
--  'author':5,6 'buyback':4 'repurchas':1,2,3
--
-- Each term is followed by the positions where it occurs. "repurchased",
-- "repurchases" and "repurchase" are one term, 'repurchas', and
-- "authorization" and "authorized" are one term, 'author'. That stem would
-- match the word "author" too: stemming is a set of suffix rules, not a
-- dictionary.
--
-- "buyback" stays a different term. Stemming joins forms of one word, never
-- two words with the same meaning, so a query for "repurchase" will not find
-- a sentence that says only "buyback".


-- ============================================================================
-- ## Where keyword search fails
-- ============================================================================
-- A query in everyday words is harder. The SEC calls a departing
-- executive an "Item 5.02" event, and the filings say "resigned", "retire",
-- "depart" or "succession". They rarely say "leaving".

\set q 'executive leaving the company'

SELECT round((sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(sentence, :'q') AS sentence
  FROM sec8k_sentences
 WHERE sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') < 0
 ORDER BY sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx')
 LIMIT 5;

-- Expected:
--  score | ticker |   filed    |      items       |                                     sentence
-- -------+--------+------------+------------------+----------------------------------------------------------------------------------
--  -7.82 | MCD    | 2026-08-04 | {5.02,7.01,9.01} | Erlinger, who has decided to [leave] the [Company] after more than
--  -7.48 | MCD    | 2026-08-04 | {5.02,7.01,9.01} | [leaves] an indelible mark on our culture and business
--  -7.28 | PFE    | 2026-08-04 | {2.02,9.01}      | [EXECUTIVE] COMMENTARY
--  -7.16 | INTC   | 2026-07-23 | {2.02,9.01}      | culture organizations with the [company]’s innovation and [execution] priorities
--  -7.16 | COP    | 2026-08-11 | {5.02,9.01}      | becoming a member of the [company]’s [executive]
--
-- The first two are about an executive leaving: McDonald's says Erlinger
-- "has decided to leave the Company", and that he "leaves an indelible mark"
-- ("leave", "leaves" and "leaving" stem to one term). The other three only
-- share words: Pfizer's heading "EXECUTIVE COMMENTARY", Intel's
-- "execution" (the same stem as "executive"), and a ConocoPhillips sentence
-- about someone JOINING the executive team. 20 filings carry item 5.02, and
-- keyword search finds only the few that use the query's words.

-- Keyword search also can't tell what a word refers to:

\set q 'company borrowed money by selling bonds'

SELECT round((sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(sentence, :'q') AS sentence
  FROM sec8k_sentences
 WHERE sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx') < 0
 ORDER BY sentence <@> to_bm25query(:'q', 'sec8k_sentences_bm25_idx')
 LIMIT 5;

-- Expected:
--  score  | ticker |   filed    |         items         |                               sentence
-- --------+--------+------------+-----------------------+----------------------------------------------------------------------
--  -12.49 | ORCL   | 2026-09-10 | {2.02,8.01,9.01}      | [Bond]
--  -12.49 | ORCL   | 2026-09-14 | {8.01,9.01}           | [Bond]
--   -8.83 | TSLA   | 2026-09-29 | {1.01,1.02,2.03,9.01} | [Borrowings] denominated
--   -8.48 | AMD    | 2026-08-04 | {2.02,7.01,9.01}      | From time to time, the [Company] may also [sell] or license portions
--   -7.80 | AAPL   | 2026-07-30 | {2.02,9.01}           | [Selling], general and administrative
--
-- The top two are one word on a line of its own: "Bond", the surname of
-- Oracle's investor-relations contact, Ken Bond, in two press releases.
-- "bonds" stems to 'bond', the word is rare in this data, and a one-word
-- line gets the largest length bonus from b, so the name wins. The rest
-- share single words: a table heading in Tesla's credit agreement
-- ("Borrowings denominated"), a licensing sentence from AMD, and Apple's
-- expense line "Selling, general and administrative". None says that a
-- company sold bonds: the filings about new debt say "notes" and "credit
-- agreement".
--
-- Step 03 runs these two queries again by meaning.
