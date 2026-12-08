-- Dataset build, step 3: group each filing's paragraphs into passages of
-- about 350 words, on line breaks, so a passage never cuts a paragraph in
-- half. Each passage starts with the filing's title. sentences.sql then
-- splits the passages into sentences, which are what the workshop searches;
-- passage_id and sentence_number keep the grouping, so a passage can be
-- rebuilt from its sentences.
-- Maintainer tooling. Attendees never run this; they load the published file.
SET client_min_messages = warning;
DROP TABLE IF EXISTS sec8k_build_passages;
CREATE TABLE sec8k_build_passages (
  id            BIGINT PRIMARY KEY,     -- filing id * 1000 + passage number
  filing_id     BIGINT NOT NULL REFERENCES sec8k_build_filings(id),
  n             INT NOT NULL,           -- passage number within the filing, from 0
  ticker        TEXT,
  accepted_at   TIMESTAMPTZ NOT NULL,
  items         TEXT[],
  words         INT,
  content       TEXT NOT NULL
);

WITH paras AS (
  SELECT f.id AS filing_id, p.ord, p.para,
         array_length(regexp_split_to_array(btrim(p.para), '\s+'), 1) AS words
    FROM sec8k_build_filings f,
         regexp_split_to_table(f.body, '\n+') WITH ORDINALITY AS p(para, ord)
   WHERE btrim(p.para) <> ''
), numbered AS (
  SELECT *, ((sum(words) OVER w - words) / 350)::int AS n
    FROM paras
  WINDOW w AS (PARTITION BY filing_id ORDER BY ord)
)
INSERT INTO sec8k_build_passages (id, filing_id, n, ticker, accepted_at, items, words, content)
SELECT f.id * 1000 + x.n, f.id, x.n, f.ticker, f.accepted_at, f.items, x.words,
       f.title || E'\n' || x.text
  FROM (SELECT filing_id, n, sum(words)::int AS words, string_agg(para, E'\n' ORDER BY ord) AS text
          FROM numbered GROUP BY filing_id, n) x
  JOIN sec8k_build_filings f ON f.id = x.filing_id;

SELECT count(*) AS passages, count(DISTINCT filing_id) AS filings,
       round(avg(words)) AS avg_words, max(words) AS max_words,
       max(n) + 1 AS most_passages_in_one_filing
  FROM sec8k_build_passages;
