#!/usr/bin/env bash
# C2 + fix: MVs that read key=value folders by POSITION in _path vs by KEY NAME.
# File: lab/<pfx>/effective_date=2026-01-01/kind=alpha/region=eu/f.csv  (with bucket: [1]=lab [2]=<pfx> [3]=effective_date=... [4]=kind=... [5]=region=...)
#   pos_date  : toDate(substring(splitByChar('/', _path)[3], 16))   positional, written against 24.3
#   pos_kind  : substring(splitByChar('/', _path)[4], 6)            positional, written against 24.3
#   fixed     : extract(_path, 'effective_date=([^/]+)'), extract(_path, 'kind=([^/]+)')   by key name
# One queue per MV so each effect is seen alone.  Usage: bash c2-fix.sh 24.3.5.46 25.3 25.8
set -u
cd "$(dirname "$0")"
NET=$(docker compose ps -q s3 | xargs docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}')
PFX="c2-$(date +%s)"; G="http://s3:8333/lab/$PFX/**/*.csv"
docker compose exec -T ch243 clickhouse-client --user lab --password lab -q "INSERT INTO FUNCTION s3('http://s3:8333/lab/$PFX/effective_date=2026-01-01/kind=alpha/region=eu/f.csv', 'lab', 'lab', 'CSV', 'v UInt32') SELECT 7 SETTINGS s3_truncate_on_insert = 1"
for tag in "$@"; do
  name=c2-${tag//./-}; T=${tag//./-}
  docker rm -f $name >/dev/null 2>&1
  docker run -d --init --name $name --network $NET --memory 2g --cpus 1 -e CLICKHOUSE_USER=lab -e CLICKHOUSE_PASSWORD=lab -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
    -v "$PWD/config/keeper.xml:/etc/clickhouse-server/config.d/keeper.xml:ro" clickhouse/clickhouse-server:$tag >/dev/null || { echo "$tag: image not available"; continue; }
  for i in $(seq 1 30); do docker exec $name clickhouse-client --user lab --password lab -q "SELECT 1" >/dev/null 2>&1 && break; sleep 2; done
  qq() { docker exec $name clickhouse-client --user lab --password lab -q "$1" 2>&1; }
  echo "=== $tag $(qq 'SELECT version()')"
  for m in pos_date pos_kind fixed; do
    qq "CREATE TABLE q_$m (v UInt32) ENGINE = S3Queue('$G', 'lab', 'lab', 'CSV') SETTINGS mode = 'unordered', keeper_path = '/s3queue/$PFX/$T/$m', s3queue_loading_retries = 0"
  done
  qq "CREATE TABLE t_pos_date (d Date, v UInt32) ENGINE = MergeTree ORDER BY v"
  qq "CREATE TABLE t_pos_kind (kind String, v UInt32) ENGINE = MergeTree ORDER BY v"
  qq "CREATE TABLE t_fixed (d Date, kind String, v UInt32) ENGINE = MergeTree ORDER BY v"
  qq "CREATE MATERIALIZED VIEW m_pos_date TO t_pos_date AS SELECT toDate(substring(splitByChar('/', _path)[3], 16)) AS d, v FROM q_pos_date"
  qq "CREATE MATERIALIZED VIEW m_pos_kind TO t_pos_kind AS SELECT substring(splitByChar('/', _path)[4], 6) AS kind, v FROM q_pos_kind"
  qq "CREATE MATERIALIZED VIEW m_fixed TO t_fixed AS SELECT toDate(extract(_path, 'effective_date=([^/]+)')) AS d, extract(_path, 'kind=([^/]+)') AS kind, v FROM q_fixed"
  sleep 25
  echo "   pos_date -> rows: $(qq 'SELECT groupArray((d, v)) FROM t_pos_date')   keeper failed: $(qq "SELECT count() FROM system.zookeeper WHERE path = '/s3queue/$PFX/$T/pos_date/failed'")"
  echo "   pos_kind -> rows: $(qq 'SELECT groupArray((kind, v)) FROM t_pos_kind')   (expected kind = alpha)"
  echo "   fixed    -> rows: $(qq 'SELECT groupArray((d, kind, v)) FROM t_fixed')"
  qq "SYSTEM FLUSH LOGS" >/dev/null
  echo "   pos_date error: $(qq "SELECT left(exception, 110) FROM system.s3queue_log WHERE table = 'q_pos_date' AND exception != '' LIMIT 1" 2>/dev/null)"
  docker rm -f $name >/dev/null 2>&1
done
