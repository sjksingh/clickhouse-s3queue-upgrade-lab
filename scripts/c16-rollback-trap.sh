#!/usr/bin/env bash
# C16: the rollback trap. On 25.x you pin use_hive_partitioning=0 (25.1 turned it on by default, PR #71636).
# 24.3 does not know that setting. Roll back the image but keep the pin -> 24.3 refuses to start.
# Remove the pin in the SAME change -> 24.3 starts, nothing lost, nothing re-read.
# Usage: bash c16-rollback-trap.sh [from_tag] [to_tag]    default 24.3.5.46 25.3.14.14
set -u
cd "$(dirname "$0")"
FROM=${1:-24.3.5.46}; TO=${2:-25.3.14.14}
NET=$(docker compose ps -q s3 | xargs docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}')
PFX="trap-$(date +%s)"; VOL=c16-$PFX; name=c16
PIN=$(mktemp -d)/hive-pin.xml
echo '<clickhouse><profiles><default><use_hive_partitioning>0</use_hive_partitioning></default></profiles></clickhouse>' > $PIN
w() { docker compose exec -T ch243 clickhouse-client --user lab --password lab -q "INSERT INTO FUNCTION s3('http://s3:8333/lab/$PFX/$1.csv', 'lab', 'lab', 'CSV', 'id UInt32') SELECT $2 SETTINGS s3_truncate_on_insert = 1"; }
start() { # start <tag> [pin]
  docker rm -f $name >/dev/null 2>&1
  local extra=(); [ "${2:-}" = pin ] && extra=(-v "$PIN:/etc/clickhouse-server/users.d/hive-pin.xml:ro")
  docker run -d --init --name $name --network $NET --memory 2g --cpus 1 -e CLICKHOUSE_USER=lab -e CLICKHOUSE_PASSWORD=lab -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
    -v $VOL:/var/lib/clickhouse -v "$PWD/config/keeper.xml:/etc/clickhouse-server/config.d/keeper.xml:ro" "${extra[@]}" clickhouse/clickhouse-server:$1 >/dev/null
  for i in $(seq 1 45); do docker exec $name clickhouse-client --user lab --password lab -q "SELECT 1" >/dev/null 2>&1 && return 0
    [ "$(docker inspect -f '{{.State.Running}}' $name 2>/dev/null)" = false ] && break; sleep 2; done
  echo "   !! server did not start. state: $(docker inspect -f 'running={{.State.Running}} exit={{.State.ExitCode}}' $name)"
  # the server writes its fatal error to the log file inside the container, not to stdout
  docker cp $name:/var/log/clickhouse-server/clickhouse-server.err.log - 2>/dev/null | tr -d '\0' | grep -a -m1 -E 'UNKNOWN_SETTING|Unknown setting' | grep -ao 'Code: 115.*' | cut -c1-200 | sed 's/^/   log: /'; return 1; }
qq() { docker exec $name clickhouse-client --user lab --password lab -q "$1" 2>&1; }
waitrows() { for i in $(seq 1 60); do [ "$(qq "SELECT count() FROM t")" -ge "$1" ] 2>/dev/null && return; sleep 2; done; }
report() { echo "-- $1: version $(qq 'SELECT version()')  rows $(qq 'SELECT count() FROM t')  ids $(qq 'SELECT groupArray(id) FROM (SELECT id FROM t ORDER BY id)')  keeper processed: $(qq "SELECT numChildren FROM system.zookeeper WHERE path = '/s3queue/$PFX' AND name = 'processed'")"; }
docker volume create $VOL >/dev/null
echo "=== 1. on $FROM: queue + MV, ingest f1 f2"
w f1 1; w f2 2; start $FROM || exit 1
qq "CREATE TABLE t (id UInt32) ENGINE = MergeTree ORDER BY id"
qq "CREATE TABLE q (id UInt32) ENGINE = S3Queue('http://s3:8333/lab/$PFX/*.csv', 'lab', 'lab', 'CSV') SETTINGS mode = 'unordered', keeper_path = '/s3queue/$PFX'"
qq "CREATE MATERIALIZED VIEW mv TO t AS SELECT id FROM q"
waitrows 2; report "after 1"
echo "=== 2. upgrade to $TO WITH the pin (users.d/hive-pin.xml), ingest f3"
docker stop -t 30 $name >/dev/null; start $TO pin || exit 1
echo "   use_hive_partitioning on $TO: $(qq "SELECT getSetting('use_hive_partitioning')")"
w f3 3; waitrows 3; report "after 2"
echo "=== 3. roll back to $FROM, pin STILL in place (image-only rollback)"
docker stop -t 30 $name >/dev/null
if start $FROM pin; then echo "   unexpected: $FROM started with the pin"; else echo "   RESULT: rollback FAILED to start (this is the trap)"; fi
echo "=== 4. roll back to $FROM with the pin REMOVED in the same change, ingest f4"
start $FROM || { echo "   RESULT: still failing"; exit 1; }
sleep 10; w f4 4; waitrows 4; sleep 10; report "after 4"
echo "=== expected: step 3 fails with Code 115 (UNKNOWN_SETTING); step 4 ids [1,2,3,4], no duplicates, keeper processed 4"
docker rm -f $name >/dev/null 2>&1; docker volume rm $VOL >/dev/null 2>&1; rm -f $PIN
