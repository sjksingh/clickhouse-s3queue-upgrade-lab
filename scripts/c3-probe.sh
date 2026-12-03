#!/usr/bin/env bash
# C3 probe: where does a failing file end up in Keeper, and how often is it retried?
# f1 (MV throws) only. Dumps the whole keeper subtree after 60 s and counts attempts per minute.
# Usage: bash c3-probe.sh 24.6.1.4423 25.2
set -u
cd "$(dirname "$0")"
NET=$(docker compose ps -q s3 | xargs docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}')
for tag in "$@"; do
  PFX="probe-$(date +%s)-${tag//./-}"; KP=/s3queue/$PFX; name=c3p-${tag//./-}
  docker compose exec -T ch243 clickhouse-client --user lab --password lab -q "INSERT INTO FUNCTION s3('http://s3:8333/lab/$PFX/f1.csv', 'lab', 'lab', 'CSV', 'id UInt32') SELECT 1 SETTINGS s3_truncate_on_insert = 1"
  docker rm -f $name >/dev/null 2>&1
  docker run -d --init --name $name --network $NET --memory 2g --cpus 1 -e CLICKHOUSE_USER=lab -e CLICKHOUSE_PASSWORD=lab -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
    -v "$PWD/config/keeper.xml:/etc/clickhouse-server/config.d/keeper.xml:ro" clickhouse/clickhouse-server:$tag >/dev/null || { echo "$tag: image not available"; continue; }
  for i in $(seq 1 30); do docker exec $name clickhouse-client --user lab --password lab -q "SELECT 1" >/dev/null 2>&1 && break; sleep 2; done
  qq() { docker exec $name clickhouse-client --user lab --password lab -q "$1" 2>&1; }
  echo "=== $tag $(qq 'SELECT version()')"
  qq "CREATE TABLE d (id UInt32, x UInt8) ENGINE = MergeTree ORDER BY id"
  qq "CREATE TABLE q (id UInt32) ENGINE = S3Queue('http://s3:8333/lab/$PFX/*.csv', 'lab', 'lab', 'CSV') SETTINGS mode = 'unordered', keeper_path = '$KP', s3queue_loading_retries = 2"
  echo "   effective settings: $(qq "SHOW CREATE TABLE q" | grep -o 'SETTINGS.*' | cut -c1-200)"
  qq "CREATE MATERIALIZED VIEW mv TO d AS SELECT id, throwIf(id = 1, 'c3 boom') AS x FROM q"
  sleep 60
  echo "-- keeper subtree (path / name / value)"
  for c in $(qq "SELECT name FROM system.zookeeper WHERE path = '$KP' ORDER BY name FORMAT TSV"); do
    n=$(qq "SELECT count() FROM system.zookeeper WHERE path = '$KP/$c'")
    printf '   %-22s %s child(ren)\n' "$c" "$n"
    qq "SELECT name, left(replaceAll(value,'\n',' '),150) FROM system.zookeeper WHERE path = '$KP/$c' LIMIT 5 FORMAT TSV" | sed 's/^/      /'
  done
  qq "SYSTEM FLUSH LOGS" >/dev/null
  echo "-- attempts in s3queue_log over 60 s: $(qq "SELECT count() FROM system.s3queue_log WHERE file_name LIKE '%$PFX%'") ; statuses: $(qq "SELECT groupArray(status) FROM (SELECT status FROM system.s3queue_log WHERE file_name LIKE '%$PFX%' ORDER BY event_time DESC LIMIT 3)")"
  echo "-- target rows: $(qq 'SELECT count() FROM d')"
  docker rm -f $name >/dev/null 2>&1
done
