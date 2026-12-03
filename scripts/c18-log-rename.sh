#!/usr/bin/env bash
# C18: after 24.3 -> 25.3 the system.s3queue_log table has a new structure. 25.3 renames the old table to
# s3queue_log_0 and starts an empty s3queue_log. Dashboards/alerts on s3queue_log lose their history at the upgrade.
# When does the rename happen: at startup, or at the first new log entry? This script shows it.
# On 24.3 S3Queue logs only with the table setting s3queue_enable_logging_to_s3queue_log = 1, so the queue sets it.
# Usage: bash c18-log-rename.sh [from_tag] [to_tag]    default 24.3.5.46 25.3.14.14
set -u
cd "$(dirname "$0")"
FROM=${1:-24.3.5.46}; TO=${2:-25.3.14.14}
NET=$(docker compose ps -q s3 | xargs docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}')
PFX="log-$(date +%s)"; VOL=c18-$PFX; name=c18
w() { docker compose exec -T ch243 clickhouse-client --user lab --password lab -q "INSERT INTO FUNCTION s3('http://s3:8333/lab/$PFX/$1.csv', 'lab', 'lab', 'CSV', 'id UInt32') SELECT $2 SETTINGS s3_truncate_on_insert = 1"; }
start() { docker rm -f $name >/dev/null 2>&1
  docker run -d --init --name $name --network $NET --memory 2g --cpus 1 -e CLICKHOUSE_USER=lab -e CLICKHOUSE_PASSWORD=lab -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
    -v $VOL:/var/lib/clickhouse -v "$PWD/config/keeper.xml:/etc/clickhouse-server/config.d/keeper.xml:ro" clickhouse/clickhouse-server:$1 >/dev/null
  for i in $(seq 1 45); do docker exec $name clickhouse-client --user lab --password lab -q "SELECT 1" >/dev/null 2>&1 && return 0; sleep 2; done; echo "!! no start"; return 1; }
qq() { docker exec $name clickhouse-client --user lab --password lab -q "$1" 2>&1; }
waitrows() { for i in $(seq 1 60); do [ "$(qq "SELECT count() FROM t")" -ge "$1" ] 2>/dev/null && return; sleep 2; done; }
logs() { echo "   $1"; qq "SELECT t.name, t.total_rows, c.columns FROM system.tables AS t LEFT JOIN (SELECT table, count() AS columns FROM system.columns WHERE database = 'system' AND table LIKE 's3queue_log%' GROUP BY table) AS c ON c.table = t.name WHERE t.database = 'system' AND t.name LIKE 's3queue_log%' ORDER BY t.name FORMAT PrettyCompactMonoBlock" | sed 's/^/     /'; }
docker volume create $VOL >/dev/null
echo "=== 1. on $FROM: ingest f1 f2, s3queue_log enabled (config/keeper.xml)"
w f1 1; w f2 2; start $FROM || exit 1
qq "CREATE TABLE t (id UInt32) ENGINE = MergeTree ORDER BY id"
qq "CREATE TABLE q (id UInt32) ENGINE = S3Queue('http://s3:8333/lab/$PFX/*.csv', 'lab', 'lab', 'CSV') SETTINGS mode = 'unordered', keeper_path = '/s3queue/$PFX', s3queue_enable_logging_to_s3queue_log = 1"
qq "CREATE MATERIALIZED VIEW mv TO t AS SELECT id FROM q"
waitrows 2; qq "SYSTEM FLUSH LOGS" >/dev/null; logs "on $FROM:"
echo "=== 2. upgrade to $TO, no new files yet"
docker stop -t 30 $name >/dev/null; start $TO || exit 1; sleep 15
logs "on $TO right after startup:"
echo "=== 3. one new file f3 on $TO"
w f3 3; waitrows 3; sleep 5; qq "SYSTEM FLUSH LOGS" >/dev/null
logs "on $TO after the first new log entry:"
echo "   rows in s3queue_log now: $(qq "SELECT groupArray((toString(status), file_name)) FROM system.s3queue_log")"
echo "   rows in s3queue_log_0 (24.3 history): $(qq "SELECT groupArray((toString(status), file_name)) FROM system.s3queue_log_0" 2>&1 | head -1)"
echo "=== expected: after step 3, s3queue_log holds only f3; the 24.3 history (f1, f2) is in s3queue_log_0"
docker rm -f $name >/dev/null 2>&1; docker volume rm $VOL >/dev/null 2>&1
