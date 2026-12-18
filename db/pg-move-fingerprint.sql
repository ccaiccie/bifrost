-- Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.3
-- SPDX-License-Identifier: AGPL-3.0-or-later
-- What must be the same in PostgreSQL 16 and in PostgreSQL 18 when the database is moved: the row
-- count of every table, the totals of the readings, the rows in each summary, and the number of
-- chunks, compressed chunks and policies. Run on both sides and compared as text.
SELECT format('%s.%s=%s', schemaname, tablename,
       (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', schemaname, tablename), false, true, '')))[1]::text)
  FROM pg_tables
 WHERE schemaname NOT IN ('pg_catalog', 'information_schema') AND schemaname NOT LIKE '\_timescaledb%'
 ORDER BY 1;
SELECT format('summary %s.%s=%s', view_schema, view_name,
       (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', view_schema, view_name), false, true, '')))[1]::text)
  FROM timescaledb_information.continuous_aggregates ORDER BY 1;
SELECT format('if_sample in=%s out=%s first=%s last=%s', coalesce(sum(in_octets::numeric), 0), coalesce(sum(out_octets::numeric), 0),
       extract(epoch from min(time)), extract(epoch from max(time))) FROM if_sample;
SELECT format('chunks=%s compressed=%s', count(*), count(*) FILTER (WHERE is_compressed)) FROM timescaledb_information.chunks;
SELECT format('policies=%s', count(*)) FROM timescaledb_information.jobs WHERE job_id >= 1000;
SELECT format('timescaledb=%s', extversion) FROM pg_extension WHERE extname = 'timescaledb';
