#!/usr/bin/env bash
# C7: upgrade 24.3 -> 25.3 -> roll back to 24.3 on the SAME data volume and the SAME (embedded) Keeper state.
# Two queues: unordered and ordered (prod uses both). At every stage: does it start, is anything re-read, do new files flow?
# Usage: bash c7-rollback.sh [from_tag] [to_tag]    default 24.3.5.46 25.3.14.14
set -u
cd "$(dirname "$0")"
FROM=${1:-24.3.5.46}; TO=${2:-25.3.14.14}
NET=$(docker compose ps -q s3 | xargs docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}')
PFX="rb-$(date +%s)"; VOL=c7-$PFX; name=c7
w() { docker compose exec -T ch243 clickhouse-client --user lab --password lab -q "INSERT INTO FUNCTION s3('http://s3:8333/lab/$PFX/$1/$2.csv', 'lab', 'lab', 'CSV', 'id UInt32') SELECT $3 SETTINGS s3_truncate_on_insert = 1"; }
start() { docker rm -f $name >/dev/null 2>&1
  docker run -d --init --name $name --network $NET --memory 2g --cpus 1 -e CLICKHOUSE_USER=lab -e CLICKHOUSE_PASSWORD=lab -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
    -v $VOL:/var/lib/clickhouse -v "$PWD/config/keeper.xml:/etc/clickhouse-server/config.d/keeper.xml:ro" clickhouse/clickhouse-server:$1 >/dev/null
  for i in $(seq 1 45); do docker exec $name clickhouse-client --user lab --password lab -q "SELECT 1" >/dev/null 2>&1 && return 0; sleep 2; done
  echo "!! server did not answer in 90 s"; docker logs --tail 15 $name 2>&1 | sed 's/^/   log: /'; return 1; }
qq() { docker exec $name clickhouse-client --user lab --password lab -q "$1" 2>&1; }
waitrows() { for i in $(seq 1 60); do [ "$(qq "SELECT count() FROM $1")" -ge "$2" ] 2>/dev/null && return; sleep 2; done; }
report() {
  echo "-- $1: $(qq 'SELECT version()')"
  for t in du do_; do echo "   $t rows: $(qq "SELECT count() FROM $t")  distinct ids: $(qq "SELECT uniqExact(id) FROM $t")  ids: $(qq "SELECT groupArray(id) FROM (SELECT id FROM $t ORDER BY id)")"; done
  for k in u o; do echo "   keeper /s3queue/$PFX/$k: $(qq "SELECT arrayStringConcat(groupArray(name || '(' || toString(numChildren) || ')'), ' ') FROM (SELECT name, numChildren FROM system.zookeeper WHERE path = '/s3queue/$PFX/$k' ORDER BY name)")"; done
  echo "   tables: $(qq "SELECT arrayStringConcat(groupArray(name), ' ') FROM system.tables WHERE database = 'default'")"
  # stock 24.3 has no system.text_log: report n/a there instead of an exception
  if [ "$(qq 'EXISTS TABLE system.text_log')" = 1 ]; then
    echo "   errors S3Queue/Keeper in log: $(qq "SELECT count() FROM system.text_log WHERE level IN ('Error','Fatal') AND (logger_name LIKE '%S3Queue%' OR message LIKE '%s3queue%')")"
  else echo "   errors S3Queue/Keeper in log: n/a (no system.text_log on this version)"; fi
}
docker volume create $VOL >/dev/null
echo "=== stage 1: create on $FROM, ingest f1-f3"
for i in 1 2 3; do w u f$i $i; w o f$i $((i+10)); done
start $FROM || exit 1
qq "CREATE TABLE du (id UInt32) ENGINE = MergeTree ORDER BY id"
qq "CREATE TABLE do_ (id UInt32) ENGINE = MergeTree ORDER BY id"
qq "CREATE TABLE qu (id UInt32) ENGINE = S3Queue('http://s3:8333/lab/$PFX/u/*.csv', 'lab', 'lab', 'CSV') SETTINGS mode = 'unordered', keeper_path = '/s3queue/$PFX/u'"
qq "CREATE TABLE qo (id UInt32) ENGINE = S3Queue('http://s3:8333/lab/$PFX/o/*.csv', 'lab', 'lab', 'CSV') SETTINGS mode = 'ordered', keeper_path = '/s3queue/$PFX/o'"
qq "CREATE MATERIALIZED VIEW mu TO du AS SELECT id FROM qu"
qq "CREATE MATERIALIZED VIEW mo TO do_ AS SELECT id FROM qo"
waitrows du 3; waitrows do_ 3; qq "SYSTEM FLUSH LOGS" >/dev/null; report "after stage 1"
echo "=== stage 2: upgrade to $TO (same volume), ingest f4"
docker stop -t 30 $name >/dev/null; start $TO || exit 1
sleep 20; w u f4 4; w o f4 14; waitrows du 4; waitrows do_ 4; sleep 15; qq "SYSTEM FLUSH LOGS" >/dev/null; report "after stage 2"
echo "   SHOW CREATE qu after upgrade: $(qq 'SHOW CREATE TABLE qu' | grep -o 'SETTINGS.*' | cut -c1-200)"
echo "=== stage 3: roll back to $FROM (same volume), ingest f5"
docker stop -t 30 $name >/dev/null; start $FROM || { echo "ROLLBACK: server failed to start"; exit 1; }
sleep 20; w u f5 5; w o f5 15; waitrows du 5; waitrows do_ 5; sleep 15; qq "SYSTEM FLUSH LOGS" >/dev/null; report "after rollback"
echo "   S3Queue errors after rollback (last 5):"; qq "SELECT left(message, 200) FROM system.text_log WHERE level IN ('Error','Warning') AND logger_name LIKE '%S3Queue%' ORDER BY event_time DESC LIMIT 5 FORMAT TSV" | sed 's/^/     /'
docker rm -f $name >/dev/null 2>&1; docker volume rm $VOL >/dev/null 2>&1
echo "=== expected if rollback is clean: du ids [1,2,3,4,5], do_ ids [11,12,13,14,15], no duplicates"
