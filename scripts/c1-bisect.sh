#!/usr/bin/env bash
# C1 bisect: which ClickHouse release dropped the bucket from S3Queue's _path?
# Runs each version as a throwaway container on the lab network (same S3, same keeper config).
# Usage: bash c1-bisect.sh 24.8 24.5 ...   (image tags of clickhouse/clickhouse-server)
set -u
cd "$(dirname "$0")"
NET=$(docker compose ps -q s3 | xargs docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}')
PFX="bisect-$(date +%s)"
# write the file with 24.3: newer versions refuse key=value paths unless the columns exist (hive partitioning default)
docker compose exec -T ch243 clickhouse-client --user lab --password lab -q "INSERT INTO FUNCTION s3('http://s3:8333/lab/$PFX/a=1/b=2/f.csv', 'lab', 'lab', 'CSV', 'id UInt32') SELECT 1 SETTINGS s3_truncate_on_insert = 1"
for tag in "$@"; do
  name=c1-bisect-${tag//./-}
  docker rm -f $name >/dev/null 2>&1
  docker run -d --init --name $name --network $NET --memory 2g --cpus 1 -e CLICKHOUSE_USER=lab -e CLICKHOUSE_PASSWORD=lab -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
    -v "$PWD/config/keeper.xml:/etc/clickhouse-server/config.d/keeper.xml:ro" clickhouse/clickhouse-server:$tag >/dev/null || { echo "$tag: image not available"; continue; }
  for i in $(seq 1 30); do docker exec $name clickhouse-client --user lab --password lab -q "SELECT 1" >/dev/null 2>&1 && break; sleep 2; done
  qq() { docker exec $name clickhouse-client --user lab --password lab -q "$1" 2>&1; }
  qq "CREATE TABLE d (id UInt32, p String) ENGINE = MergeTree ORDER BY id"
  qq "CREATE TABLE q (id UInt32) ENGINE = S3Queue('http://s3:8333/lab/$PFX/**.csv', 'lab', 'lab', 'CSV') SETTINGS mode = 'unordered', keeper_path = '/s3queue/$PFX/$tag'"
  qq "CREATE MATERIALIZED VIEW mv TO d AS SELECT id, _path AS p FROM q"
  for i in $(seq 1 60); do [ "$(qq 'SELECT count() FROM d')" != 0 ] && break; sleep 2; done
  p=$(qq 'SELECT p FROM d')
  printf '%-10s %-22s S3Queue _path: %s\n' "$tag" "$(qq 'SELECT version()')" "${p:-<nothing ingested in 120 s>}"
  if [ -z "$p" ]; then   # keep the evidence: why did nothing arrive?
    echo "  s3queue state:"; qq "SELECT file_name, status, left(exception, 150) FROM system.s3queue FORMAT TSV" | sed 's/^/    /'
    echo "  recent S3Queue errors:"; qq "SELECT left(message, 200) FROM system.text_log WHERE logger_name LIKE '%S3Queue%' AND level IN ('Error','Warning') ORDER BY event_time DESC LIMIT 5 FORMAT TSV" | sed 's/^/    /'
    echo "  create statement:"; qq "SHOW CREATE TABLE q" | sed 's/^/    /' | head -3
  fi
  docker rm -f $name >/dev/null 2>&1
done
