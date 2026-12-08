-- Dataset build, step 5: write the two published files.
-- Maintainer tooling. Run from the directory the files should land in:
--   psql -X -v ON_ERROR_STOP=1 -f export.sql
-- gzip -n leaves the timestamp out, so the same rows give the same bytes
-- (and the same SHA-256) every time.
SET TIME ZONE 'UTC';
SET extra_float_digits = 0;

-- One row per sentence, with its filing's columns, so every search reads one
-- table. id numbers the sentences in (passage_id, sentence_number) order.
-- passage_id and sentence_number rebuild each passage exactly.
--
-- Sentence vectors are rounded to 4 decimal places, which halves the file.
-- Every sentence has one; the check below must report 0 missing.
\copy (SELECT row_number() OVER (ORDER BY s.passage_id, s.sentence_number) AS id, s.passage_id, s.sentence_number, p.filing_id, f.ticker, f.company, f.form, p.items, p.accepted_at, f.url, s.words, s.sentence, (SELECT '[' || string_agg(round(x::numeric, 4)::text, ',' ORDER BY i) || ']' FROM unnest(s.embedding::real[]) WITH ORDINALITY AS u(x, i)) AS embedding FROM sec8k_build_sentences s JOIN sec8k_build_passages p ON p.id = s.passage_id JOIN sec8k_build_filings f ON f.id = p.filing_id ORDER BY s.passage_id, s.sentence_number) TO PROGRAM 'gzip -n -9 > sec-8k-2026q3-sentences-nomic768.csv.gz' WITH (FORMAT csv, HEADER)

\copy (SELECT query, embedding FROM sec8k_build_queries ORDER BY query) TO PROGRAM 'gzip -n -9 > sec-8k-2026q3-queries-nomic768.csv.gz' WITH (FORMAT csv, HEADER)

SELECT (SELECT count(*) FROM sec8k_build_sentences)                                     AS sentences_written,
       (SELECT count(*) FROM sec8k_build_sentences WHERE embedding IS NULL)             AS sentences_missing_embedding,
       (SELECT count(*) FROM sec8k_build_queries)                                       AS queries_written;
