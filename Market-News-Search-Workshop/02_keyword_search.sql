-- ============================================================================
-- # Search Market News: Step 02, Keyword search with BM25
-- ============================================================================
-- Keyword search finds passages that contain the words of the query, and
-- ranks them with BM25, the ranking function behind most search engines:
--
--   * a passage that uses a query word more often ranks higher, but each
--     extra use counts for less than the one before;
--   * a rare word counts for more than a common one: "Blackwell" appears in
--     3 of the 724 passages, "company" in 318;
--   * a long passage is discounted, so it can't win just by containing more
--     words.
--
-- pg_textsearch adds BM25 to PostgreSQL as an index type, bm25, and an
-- operator, <@>, that scores a row against a query.
--
-- Run step 01 first.
-- ============================================================================
-- ## What You'll Learn
-- ============================================================================
-- - The bm25 index and its settings: text_config, k1 and b
-- - The search pattern: score with <@>, keep rows that match, sort, limit
-- - What the index sees: stemmed words, not the text you typed
-- - What keyword search can't do: find a meaning stated in other words
-- ============================================================================


-- ============================================================================
-- ## Reset
-- ============================================================================
-- (highlight and run this block to reset the workshop environment)

DROP INDEX IF EXISTS sec8k_passages_bm25_idx;


-- ============================================================================
-- ## The bm25 index
-- ============================================================================
-- text_config = 'english'
--     How text becomes terms, the same configurations PostgreSQL full-text
--     search uses. 'english' lowercases, drops stop words ("the", "of") and
--     stems each word to its root, so "repurchased" and "repurchases" match
--     a query for "repurchase". Filings are written in English, so this is
--     the right choice here; 'simple' would keep every word as it is.
--
-- k1 = 1.2
--     How fast repeated uses of a word stop adding to the score. 1.2 is the
--     usual default. Higher values reward repetition more.
--
-- b = 0.75
--     How much a long passage is discounted: 0 means not at all, 1 means
--     fully. Passages here are about 350 words each, so length matters
--     little, and the default is fine.
--
-- Keep ONE bm25 index per column. With two (say 'english' and 'simple'), a
-- query that names one can fail when the planner picks the other.

CREATE INDEX IF NOT EXISTS sec8k_passages_bm25_idx
    ON sec8k_passages
 USING bm25 (content)
  WITH (text_config = 'english', k1 = 1.2, b = 0.75);


-- ============================================================================
-- ## A first search
-- ============================================================================
-- Blackwell is the name of an NVIDIA chip family. A product name is the
-- easiest case for keyword search: one rare word, used only where it is
-- meant.
--
-- The pattern, used in every keyword search of this workshop:
--
--   content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
--       the BM25 score of the passage for the query. to_bm25query names the
--       index, because the index holds the word statistics the score needs.
--
--   WHERE ... < 0
--       pg_textsearch scores are NEGATIVE: lower is better, and a passage
--       with none of the query's words scores exactly 0. Without this filter
--       the rows you get back depend on the plan the database picks: an index
--       scan returns only matches, a sequential scan can pad the result with
--       zero-score rows. With it, the result is always the matches.
--
--   ORDER BY ... LIMIT 5
--       the five best matches. The index returns them in score order.
--
--   sec8k_highlight(content, :'q')
--       for display only: the part of the passage where the query's words
--       occur, with each of them in [brackets], so you can see why the
--       passage matched. Step 01 defines it. It plays no part in the ranking.
--
-- \set stores the query text in a psql variable; :'q' inserts it as a quoted
-- string. To search for something else, change the \set line and run again.

\set q 'Blackwell'

SELECT round((content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, :'q') AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;

-- Expected:
--  score | ticker |   filed    |    items    |                                            passage
-- -------+--------+------------+-------------+-----------------------------------------------------------------------------------------------
--  -7.35 | NVDA   | 2026-08-26 | {2.02,9.01} | products, services and technologies, including [Blackwell] and Vera Rubin, and related trends
--  -5.61 | INTC   | 2026-07-23 | {2.02,9.01} | processors, SambaNova RDUs and NVIDIA [Blackwell] GPUs. ▪Intel launched next-generation data
--  -5.35 | NVDA   | 2026-08-26 | {2.02,9.01} | NVIDIA compute. •Revealed that NVIDIA [Blackwell] led across every category
--
-- Three passages use the word, and all three come back: two from NVIDIA's
-- earnings release, and one from Intel's. LIMIT 5 asked for five, but
-- nothing else matches, so nothing else is returned.

-- The plan confirms the index does the work:

EXPLAIN (COSTS OFF)
SELECT id
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;

-- Expected:
--                                                QUERY PLAN
-- --------------------------------------------------------------------------------------------------------
--  Limit
--    ->  Index Scan using sec8k_passages_bm25_idx on sec8k_passages
--          Order By: (content <@> 'sec8k_passages_bm25_idx:Blackwell'::bm25query)
--          Filter: ((content <@> 'sec8k_passages_bm25_idx:Blackwell'::bm25query) < '0'::double precision)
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
-- a passage that says only "buyback".


-- ============================================================================
-- ## Exact phrases from the filings
-- ============================================================================
-- Companies describe a bond with a fixed phrase: "4.875% Senior Notes due
-- 2035". A query in that vocabulary does well, because every word in it is
-- one the matching passages also use.

\set q 'senior notes due 2035'

SELECT round((content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, :'q') AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;

-- Expected:
--  score  | ticker |   filed    |      items       |                                            passage
-- --------+--------+------------+------------------+-----------------------------------------------------------------------------------------------
--  -11.73 | ABBV   | 2026-08-05 | {8.01,9.01}      | aggregate principal amount of its [senior] floating rate [notes] [due]
--  -11.73 | ABBV   | 2026-08-18 | {8.01,9.01}      | announced underwritten public offering (the “[Notes] Offering”) of $500,000,000 aggregate
--  -11.03 | WFC    | 2026-09-24 | {9.01}           | issued the following Medium-Term [Notes], Series
--  -10.84 | AMD    | 2026-08-17 | {1.01,2.03,9.01} | billion aggregate principal amount of [senior] [notes], consisting of $1.25 billion aggregate
--  -10.75 | JPM    | 2026-07-23 | {8.01,9.01}      | principal amount of Floating Rate [Notes] [due] 2030 (the “Floating Rate [Notes]
--
-- Debt offerings from AbbVie, AMD and JPMorgan, and the exhibit list of a
-- Wells Fargo offering. BM25 doesn't know the words form a phrase: a passage
-- scores for "senior", "notes", "due" and "2035" wherever they occur in it.


-- ============================================================================
-- ## Where keyword search fails
-- ============================================================================
-- Now ask in plain words, the way a person would. The SEC calls a departing
-- executive an "Item 5.02" event, and the filings say "resigned", "retire",
-- "depart" or "succession". They rarely say "leaving".

\set q 'executive leaving the company'

SELECT round((content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, :'q') AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;

-- Expected:
--  score  | ticker |   filed    |      items       |                                      passage
-- --------+--------+------------+------------------+-----------------------------------------------------------------------------------
--  -12.14 | HD     | 2026-08-12 | {5.02,7.01,9.01} | While CEO Takes Temporary Medical [Leave] ATLANTA, Aug. 12, 2026 – The Home
--   -9.22 | MCD    | 2026-08-04 | {5.02,7.01,9.01} | Proven McDonald's [executive] to lead the [Company]’s largest market, advancing
--   -8.00 | MCD    | 2026-08-04 | {5.02,7.01,9.01} | States, the creation of the [Company]’s Global Business Services and, most
--   -7.91 | AMZN   | 2026-07-30 | {2.02,9.01}      | provides the building blocks that [companies] need to quickly and securely deploy
--   -6.21 | MA     | 2026-07-30 | {2.02,9.01}      | date through July 27, the [company] repurchased 1.3 million shares
--
-- The first three are about executives: Home Depot's CEO takes medical
-- leave ("leave" and "leaving" stem to one term), and two passages of
-- McDonald's appointing a president. The Amazon and Mastercard passages
-- matched "executive" and "company" in unrelated text. 20 filings carry item
-- 5.02, and keyword search finds only the few that share the query's words.

-- Keyword search also can't tell what a word refers to:

\set q 'company borrowed money by selling bonds'

SELECT round((content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, :'q') AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;

-- Expected:
--  score  | ticker |   filed    |      items       |                                            passage
-- --------+--------+------------+------------------+-----------------------------------------------------------------------------------------------
--  -11.18 | ORCL   | 2026-09-14 | {8.01,9.01}      | Exhibit 99.1 Contact: Ken [Bond] Deborah Hellinger Oracle Investor Relations Oracle Corporate
--   -7.39 | BAC    | 2026-07-14 | {2.02,7.01,9.01} | Corporation’s anti-[money] laundering and economic sanctions programs and the processing
--   -6.70 | BAC    | 2026-07-14 | {2.02,7.01,9.01} | research analysts covering 3,600+ [companies]; ~1,400 corporate [bond] issuers across
--   -6.68 | AMD    | 2026-08-04 | {2.02,7.01,9.01} | From time to time, the [Company] may also [sell] or license portions
--   -6.36 | BA     | 2026-08-28 | {1.01,2.03,9.01} | among The Boeing [Company] for itself and on behalf of its Subsidiaries
--
-- The top result is an Oracle press release whose investor-relations
-- contact is named Ken Bond. "bonds" stems to 'bond', and "Bond" is rare in
-- this data, so the name scores high. Of the filings about new debt, only
-- Boeing's credit agreement makes the top five, in fifth place, and AMD's
-- notes offering is missing: they say "notes" and "credit agreement", not
-- "bonds" or "borrowed".
--
-- Step 03 runs these two queries again by meaning.


-- ============================================================================
-- ## Your turn
-- ============================================================================
-- Keyword search needs no model, so any words work here. Some to try:
-- 'tariffs', 'Agentforce', 'cybersecurity incident', 'medical leave',
-- 'dividend increase'. Edit the \set line and run the query again.

\set q 'tariffs'

SELECT round((content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx'))::numeric, 2) AS score,
       ticker, accepted_at::date AS filed, items, sec8k_highlight(content, :'q') AS passage
  FROM sec8k_passages
 WHERE content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx') < 0
 ORDER BY content <@> to_bm25query(:'q', 'sec8k_passages_bm25_idx')
 LIMIT 5;

-- Expected:
--  score | ticker |   filed    |    items    |                                                         passage
-- -------+--------+------------+-------------+-------------------------------------------------------------------------------------------------------------------------
--  -5.60 | PFE    | 2026-08-04 | {2.02,9.01} | risk and impact of [tariffs] on our business, which is subject
--  -4.82 | WMT    | 2026-08-20 | {2.02,9.01} | Walmart U.S., primarily impacted by [tariff] refund impacts noted below •Operating income
--  -4.55 | PFE    | 2026-08-04 | {2.02,9.01} | controls, economic conditions, expropriation, sanctions, [tariffs] and/or other restrictive government actions, changes
--  -4.47 | GE     | 2026-07-16 | {2.02,9.01} | risks, including evolving impacts from [tariffs], sanctions or other trade tensions between
--  -4.32 | INTC   | 2026-07-23 | {2.02,9.01} | policies in areas such as [tariffs] and export controls, and their potential
--
-- Most of these are risk-factor lists ("the risk and impact of tariffs on our
-- business"). Companies repeat these lists in every earnings release, so a
-- word like "tariffs" finds them before any passage about tariffs' effect.
