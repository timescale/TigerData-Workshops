-- Dataset build, step 1: parse EDGAR 8-K filings into one row per filing.
-- Maintainer tooling. Attendees never run this; they load the published file.
SET client_min_messages = warning;
DROP TABLE IF EXISTS sec8k_build_raw, sec8k_build_sub, sec8k_build_items,
                     sec8k_build_filings CASCADE;

CREATE TABLE sec8k_build_raw (accession TEXT PRIMARY KEY, cik INT, b64 TEXT);
CREATE TABLE sec8k_build_sub (cik INT PRIMARY KEY, b64 TEXT);
\copy sec8k_build_raw FROM 'filings.tsv'
\copy sec8k_build_sub FROM 'sub.tsv'

-- Filings are mostly ASCII or UTF-8; a few older-style ones are Latin-1.
CREATE OR REPLACE FUNCTION sec8k_build_decode(b BYTEA) RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  RETURN convert_from(b, 'UTF8');
EXCEPTION WHEN others THEN
  RETURN convert_from(b, 'LATIN1');
END $$;

-- HTML to plain text: drop hidden XBRL and scripts, turn block ends into line
-- breaks, strip tags, decode entities, tidy whitespace.
CREATE OR REPLACE FUNCTION sec8k_build_clean(h TEXT) RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE s TEXT := h; e TEXT; code INT;
BEGIN
  s := regexp_replace(s, '<ix:header>.*?</ix:header>', '', 'gi');
  s := regexp_replace(s, '<script[^>]*>.*?</script>', '', 'gi');
  s := regexp_replace(s, '<style[^>]*>.*?</style>', '', 'gi');
  s := regexp_replace(s, '<(br|/p|/div|/tr|/h[1-6]|/li|/table)[^>]*>', E'\n', 'gi');
  s := regexp_replace(s, '</t[dh]>', ' ', 'gi');
  s := regexp_replace(s, '<[^>]+>', '', 'g');
  FOR e IN SELECT DISTINCT m[1] FROM regexp_matches(s, '&#([xX]?[0-9a-fA-F]+);', 'g') m LOOP
    code := CASE WHEN e ILIKE 'x%' THEN ('x' || lpad(substr(e, 2), 8, '0'))::bit(32)::int ELSE e::int END;
    s := replace(s, '&#' || e || ';', CASE WHEN code IN (160, 8203) THEN ' ' WHEN code BETWEEN 1 AND 1114111 THEN chr(code) ELSE ' ' END);
  END LOOP;
  s := replace(replace(replace(replace(s, '&nbsp;', ' '), '&rsquo;', '’'), '&lsquo;', '‘'), '&ldquo;', '“');
  s := replace(replace(replace(replace(s, '&rdquo;', '”'), '&mdash;', '—'), '&ndash;', '–'), '&bull;', '•');
  s := replace(replace(replace(replace(s, '&reg;', '®'), '&trade;', '™'), '&copy;', '©'), '&quot;', '"');
  s := replace(replace(replace(replace(s, '&apos;', ''''), '&lt;', '<'), '&gt;', '>'), '&amp;', '&');
  s := regexp_replace(s, '[ \t\r\f\u00a0\u200b]+', ' ', 'g');
  s := regexp_replace(s, ' *\n *', E'\n', 'g');
  s := regexp_replace(s, '\n{3,}', E'\n\n', 'g');
  RETURN btrim(s, E' \n');
END $$;

-- The 8-K items, as the SEC names them.
CREATE TABLE sec8k_build_items (item TEXT PRIMARY KEY, name TEXT);
INSERT INTO sec8k_build_items VALUES
 ('1.01','Entry into a Material Definitive Agreement'),
 ('1.02','Termination of a Material Definitive Agreement'),
 ('1.05','Material Cybersecurity Incidents'),
 ('2.01','Completion of Acquisition or Disposition of Assets'),
 ('2.02','Results of Operations and Financial Condition'),
 ('2.03','Creation of a Direct Financial Obligation'),
 ('2.05','Costs Associated with Exit or Disposal Activities'),
 ('2.06','Material Impairments'),
 ('3.01','Notice of Delisting or Failure to Satisfy a Continued Listing Rule'),
 ('3.02','Unregistered Sales of Equity Securities'),
 ('3.03','Material Modification to Rights of Security Holders'),
 ('4.01','Changes in Registrant''s Certifying Accountant'),
 ('5.02','Departure or Appointment of Directors or Officers; Compensatory Arrangements'),
 ('5.03','Amendments to Articles of Incorporation or Bylaws'),
 ('5.07','Submission of Matters to a Vote of Security Holders'),
 ('7.01','Regulation FD Disclosure'),
 ('8.01','Other Events'),
 ('9.01','Financial Statements and Exhibits');

-- Decode each file once. (In a LATERAL subquery PostgreSQL inlines the
-- expression, so the decode would run again for every column that uses it.)
CREATE TEMP TABLE subj AS
SELECT cik, sec8k_build_decode(decode(b64, 'base64'))::jsonb AS j FROM sec8k_build_sub;
CREATE TEMP TABLE rawtxt AS
SELECT accession, cik, sec8k_build_decode(decode(b64, 'base64')) AS txt FROM sec8k_build_raw;

-- Company name, ticker and items per filing, from the submissions JSON.
CREATE TEMP TABLE meta AS
SELECT s.cik, s.j->>'name' AS company, s.j->'tickers'->>0 AS ticker,
       u.accession, u.form, string_to_array(nullif(u.items, ''), ',') AS items
  FROM subj s
 CROSS JOIN LATERAL unnest(
        ARRAY(SELECT jsonb_array_elements_text(s.j->'filings'->'recent'->'accessionNumber')),
        ARRAY(SELECT jsonb_array_elements_text(s.j->'filings'->'recent'->'form')),
        ARRAY(SELECT jsonb_array_elements_text(s.j->'filings'->'recent'->'items'))) AS u(accession, form, items)
 WHERE u.accession IN (SELECT accession FROM sec8k_build_raw);

-- Each filing's documents: split on the <DOCUMENT> marker (no regex over
-- images), keep the 8-K body and the press-release exhibit.
CREATE TEMP TABLE docs AS
SELECT accession, cik, accepted, doc_type, filename,
       substring(piece FROM '<TEXT>(.*)</TEXT>') AS html
  FROM (SELECT r.accession, r.cik,
               substring(r.txt FROM '<ACCEPTANCE-DATETIME>(\d{14})') AS accepted,
               btrim(substring(left(p, 300) FROM '<TYPE>([^\n<]+)')) AS doc_type,
               btrim(substring(left(p, 400) FROM '<FILENAME>([^\n<]+)')) AS filename,
               p AS piece
          FROM rawtxt r, unnest(string_to_array(r.txt, '<DOCUMENT>')) AS p) x
 WHERE doc_type IN ('8-K', '8-K/A', 'EX-99.1', 'EX-99');

CREATE TABLE sec8k_build_filings (
  id          BIGINT PRIMARY KEY,         -- accession number, digits only
  accession   TEXT NOT NULL,
  cik         INT NOT NULL,
  ticker      TEXT,
  company     TEXT,
  form        TEXT,
  items       TEXT[],                     -- e.g. {2.02,9.01}
  accepted_at TIMESTAMPTZ NOT NULL,       -- EDGAR acceptance time (Eastern in the header)
  source_doc  TEXT,                       -- EX-99.1 (press release) or 8-K (filing body)
  title       TEXT,
  body        TEXT,
  url         TEXT,
  content     TEXT GENERATED ALWAYS AS (title || E'\n' || body) STORED
);

-- One row per filing: the press release if there is one, else the 8-K body
-- from its first "Item x.xx" on (skipping the cover page).
INSERT INTO sec8k_build_filings (id, accession, cik, ticker, company, form, items, accepted_at, source_doc, title, body, url)
SELECT replace(d.accession, '-', '')::bigint, d.accession, d.cik, m.ticker, m.company, m.form, m.items,
       (to_timestamp(d.accepted, 'YYYYMMDDHH24MISS')::timestamp AT TIME ZONE 'America/New_York'),
       d.doc_type,
       m.company || ': ' || coalesce((SELECT string_agg(coalesce(it.name, x), '; ' ORDER BY x)
                                        FROM unnest(m.items) x LEFT JOIN sec8k_build_items it ON it.item = x
                                       WHERE x <> '9.01'), m.form),
       CASE WHEN d.doc_type LIKE 'EX-99%' THEN sec8k_build_clean(d.html)
            ELSE coalesce(substring(sec8k_build_clean(d.html) FROM '(?i)(item\s+\d\.\d\d.*)'), sec8k_build_clean(d.html)) END,
       format('https://www.sec.gov/Archives/edgar/data/%s/%s/%s', d.cik, replace(d.accession, '-', ''), d.filename)
  FROM (SELECT DISTINCT ON (accession) * FROM docs
         ORDER BY accession, (doc_type LIKE 'EX-99%') DESC, doc_type DESC) d
  JOIN meta m USING (accession);

DROP TABLE sec8k_build_raw, sec8k_build_sub, rawtxt, subj;

SELECT count(*) AS filings, count(DISTINCT ticker) AS tickers,
       count(*) FILTER (WHERE source_doc LIKE 'EX-99%') AS press_releases,
       min(accepted_at)::date AS first, max(accepted_at)::date AS last,
       round(avg(length(body))) AS avg_chars, max(length(body)) AS max_chars
  FROM sec8k_build_filings;
