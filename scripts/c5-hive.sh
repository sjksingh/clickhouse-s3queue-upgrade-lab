#!/usr/bin/env bash
# C5/C6: what the use_hive_partitioning default does to s3() writes, s3() reads and S3Queue ingestion.
# Fixture (written by 24.3, no hive logic): lab/<pfx>/fx/effective_date=2026-01-01/f.csv containing "2026-02-02,7"
#   -> the folder says 2026-01-01, the file's own column says 2026-02-02.
# Usage: bash c5-hive.sh 24.3.5.46 24.12 25.1 25.3 25.8 latest
set -u
cd "$(dirname "$0")"
NET=$(docker compose ps -q s3 | xargs docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}')
PFX="hive-$(date +%s)"; B=http://s3:8333/lab/$PFX
docker compose exec -T ch243 clickhouse-client --user lab --password lab -q "INSERT INTO FUNCTION s3('$B/fx/effective_date=2026-01-01/f.csv', 'lab', 'lab', 'CSV', 'effective_date Date, v UInt32') SELECT toDate('2026-02-02'), 7 SETTINGS s3_truncate_on_insert = 1"
for tag in "$@"; do
  name=c5-${tag//./-}; T=${tag//./-}
  docker rm -f $name >/dev/null 2>&1
  docker run -d --init --name $name --network $NET --memory 2g --cpus 1 -e CLICKHOUSE_USER=lab -e CLICKHOUSE_PASSWORD=lab -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
    -v "$PWD/config/keeper.xml:/etc/clickhouse-server/config.d/keeper.xml:ro" clickhouse/clickhouse-server:$tag >/dev/null || { echo "$tag: image not available"; continue; }
  for i in $(seq 1 30); do docker exec $name clickhouse-client --user lab --password lab -q "SELECT 1" >/dev/null 2>&1 && break; sleep 2; done
  qq() { docker exec $name clickhouse-client --user lab --password lab -q "$1" 2>&1 | tr '\n' ' ' | sed 's/ *$//' | cut -c1-170; }
  r() { o=$(qq "$1"); case "$1" in INSERT*) [ -z "$o" ] && o=OK;; *) [ -z "$o" ] && o="(empty)";; esac; echo "$o"; }
  HAS=$(qq "SELECT count() FROM system.settings WHERE name = 'use_hive_partitioning'")
  echo "=== $tag $(qq 'SELECT version()')  use_hive_partitioning: $( [ "$HAS" = 1 ] && qq "SELECT value FROM system.settings WHERE name='use_hive_partitioning'" || echo 'not a setting')"
  OFF=""; [ "$HAS" = 1 ] && OFF=", use_hive_partitioning = 0"
  echo "C5 W1 write, column in schema   : $(r "INSERT INTO FUNCTION s3('$B/w/$T/effective_date=2026-01-01/w1.csv', 'lab', 'lab', 'CSV', 'effective_date Date, v UInt32') SELECT toDate('2026-01-01'), 1 SETTINGS s3_truncate_on_insert = 1")"
  echo "C5 W2 write, column not in schema: $(r "INSERT INTO FUNCTION s3('$B/w/$T/effective_date=2026-01-01/w2.csv', 'lab', 'lab', 'CSV', 'v UInt32') SELECT 1 SETTINGS s3_truncate_on_insert = 1")"
  [ "$HAS" = 1 ] && echo "C5 W3 W1 with hive off          : $(r "INSERT INTO FUNCTION s3('$B/w/$T/effective_date=2026-01-01/w3.csv', 'lab', 'lab', 'CSV', 'effective_date Date, v UInt32') SELECT toDate('2026-01-01'), 1 SETTINGS s3_truncate_on_insert = 1 $OFF")"
  echo "C5 R1 read, explicit schema      : $(r "SELECT effective_date, v FROM s3('$B/fx/*/f.csv', 'lab', 'lab', 'CSV', 'effective_date Date, v UInt32')")"
  echo "C5 R2 read, inferred schema      : $(r "DESCRIBE s3('$B/fx/*/f.csv', 'lab', 'lab', 'CSV') FORMAT TSV" )"
  echo "C5 R3 select * inferred          : $(r "SELECT * FROM s3('$B/fx/*/f.csv', 'lab', 'lab', 'CSV')")"
  qq "CREATE TABLE d (effective_date Date, v UInt32, p String) ENGINE = MergeTree ORDER BY v" >/dev/null
  qq "CREATE TABLE q (effective_date Date, v UInt32) ENGINE = S3Queue('$B/fx/*/f.csv', 'lab', 'lab', 'CSV') SETTINGS mode = 'unordered', keeper_path = '/s3queue/$PFX/$T'" >/dev/null
  qq "CREATE MATERIALIZED VIEW mv TO d AS SELECT effective_date, v, _path AS p FROM q" >/dev/null
  for i in $(seq 1 45); do [ "$(qq 'SELECT count() FROM d')" != 0 ] && break; sleep 2; done
  echo "C6 S3Queue loads                 : $(r "SELECT effective_date, v FROM d")   (file says 2026-02-02, folder says 2026-01-01)"
  docker rm -f $name >/dev/null 2>&1
done
