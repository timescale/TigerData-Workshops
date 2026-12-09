-- Dataset build, step 4: write the two published files.
-- Maintainer tooling. Run from the directory the files should land in:
--   psql -X -v ON_ERROR_STOP=1 -f export.sql
-- gzip -n leaves the timestamp out, so the same rows give the same bytes
-- (and the same SHA-256) every time.
SET TIME ZONE 'UTC';
SET extra_float_digits = 0;

\copy (SELECT p.id, p.filing_id, p.n AS passage, f.ticker, f.company, f.form, p.items, p.accepted_at, f.url, p.words, p.content, p.embedding FROM sec8k_build_passages p JOIN sec8k_build_filings f ON f.id = p.filing_id WHERE p.embedding IS NOT NULL ORDER BY p.id) TO PROGRAM 'gzip -n -9 > sec-8k-2026q3-passages-nomic768.csv.gz' WITH (FORMAT csv, HEADER)

\copy (SELECT query, embedding FROM sec8k_build_queries ORDER BY query) TO PROGRAM 'gzip -n -9 > sec-8k-2026q3-queries-nomic768.csv.gz' WITH (FORMAT csv, HEADER)

SELECT (SELECT count(*) FROM sec8k_build_passages WHERE embedding IS NOT NULL) AS passages_written,
       (SELECT count(*) FROM sec8k_build_passages WHERE embedding IS NULL)     AS passages_missing_embedding,
       (SELECT count(*) FROM sec8k_build_queries)                              AS queries_written;
