-- Dataset build, step 3b: split each passage into its sentences.
-- Maintainer tooling. Attendees never run this; they load the published file.
--
-- The split is lossless. Each sentence keeps the whitespace that follows it,
-- so the sentences of a passage, joined in sentence_number order, give back
-- the passage's content exactly. The last query below checks that for every
-- passage, and passages themselves rebuild a filing by filing_id and n.
--
-- A sentence ends at:
--   * ". ", "! " or "? " (with any closing quote or bracket), when the next
--     character starts a new sentence (a capital, a digit, a quote or a
--     bullet) and the word before the stop isn't an abbreviation: a title
--     (Mr, Ms, Mrs, Dr, Jr, Sr, St), a company suffix (Inc, Corp, Co, Ltd, in
--     either case), No, Nos, vs, U.S, a month (Aug. 12), a table heading
--     (Chg, Oper, Adv), or a single capital, as in "Ajay K. Puri". "3.5%"
--     doesn't split, and neither does "Inc. (the";
--   * a line break. A passage's lines are its paragraphs, and table rows and
--     headings are lines without a full stop.
-- Sentence 1 is always the passage's first line: the filing's title, which
-- passages.sql repeats at the top of every passage of the filing.
--
-- embed.py embeds every sentence, headings and table cells included. A short
-- fragment's vector lands far from any real query, so its distance keeps it
-- out of the results; no rule here decides what is worth embedding.
SET client_min_messages = warning;
DROP TABLE IF EXISTS sec8k_build_sentences;
CREATE TABLE sec8k_build_sentences (
  passage_id      BIGINT NOT NULL REFERENCES sec8k_build_passages(id),
  sentence_number INT NOT NULL,           -- position in the passage, from 1 (the title)
  words           INT NOT NULL,
  sentence        TEXT NOT NULL,          -- with its trailing whitespace
  embedding       VECTOR(768),            -- nomic-embed-text-v1.5, written by embed.py
  PRIMARY KEY (passage_id, sentence_number)
);

INSERT INTO sec8k_build_sentences (passage_id, sentence_number, words, sentence)
SELECT p.id, s.n, w.words, s.sentence
  FROM sec8k_build_passages p
 CROSS JOIN LATERAL (
        SELECT left(p.content, strpos(p.content, E'\n'))       AS title,  -- with its line break
               substr(p.content, strpos(p.content, E'\n') + 1) AS body) t
 CROSS JOIN LATERAL (
        SELECT t.title AS sentence, 1::bigint AS n
        UNION ALL
        SELECT b.sentence, b.n + 1
          FROM regexp_split_to_table(
                 -- put a \x01 marker after each sentence end, then split on it
                 regexp_replace(t.body,
                                '((?<!\m(?:Mr|Ms|Mrs|Dr|Jr|Sr|St|Inc|INC|Corp|CORP|Co|CO|Ltd|LTD|No|Nos|vs|U\.S|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec|Chg|Oper|Adv|[A-Z]))[.!?]["”’)]*[ \t]+(?=["“‘•▪◦A-Z0-9])|\n+)',
                                '\1' || chr(1), 'g'),
                 chr(1)) WITH ORDINALITY AS b(sentence, n)
         WHERE b.sentence <> '') s                                        -- the piece after a final marker
 CROSS JOIN LATERAL (
        SELECT coalesce(array_length(regexp_split_to_array(btrim(s.sentence), '\s+'), 1), 0) AS words) w;

SELECT count(*)                          AS sentences,
       round(count(*)::numeric / count(DISTINCT passage_id), 1) AS per_passage,
       max(sentence_number)              AS most_in_one_passage
  FROM sec8k_build_sentences;

-- Every passage must come back exactly from its sentences.
SELECT count(*)                                   AS passages,
       count(*) FILTER (WHERE s.rebuilt = p.content) AS rebuilt_exactly
  FROM sec8k_build_passages p
  JOIN (SELECT passage_id, string_agg(sentence, '' ORDER BY sentence_number) AS rebuilt
          FROM sec8k_build_sentences GROUP BY passage_id) s ON s.passage_id = p.id;
