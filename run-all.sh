#!/usr/bin/env bash
# Runs every claim in the post with the exact image tags used for it, and saves raw output to results/.
# Needs Docker with Compose v2, about 4 GB free RAM, and roughly 25 minutes (it pulls 13 ClickHouse images).
set -u
cd "$(dirname "$0")"
# pull every image first, one at a time, so the runs below measure ClickHouse and not image downloads
for t in 24.3.18.7 24.3.5.46 24.4.4.113 24.5.8.10 24.6.1.4423 24.6.6.6 24.7.6.8 24.8.14.39 24.12.6.70 25.1.8.25 25.2.2.39 25.3.14.14 25.8.33.6; do
  docker pull -q clickhouse/clickhouse-server:$t >/dev/null || { echo "cannot pull clickhouse-server:$t"; exit 1; }
done
docker compose up -d --wait || { echo "lab did not become healthy"; exit 1; }
mkdir -p results
run() { local out=$1; shift; echo "### $*"; bash "$@" 2>&1 | tee "results/$out.txt"; }
run c1-bisect   scripts/c1-bisect.sh   24.3.18.7 24.4.4.113 24.5.8.10 24.6.1.4423 24.6.6.6 24.7.6.8 24.8.14.39 24.12.6.70 25.1.8.25 25.2.2.39 25.3.14.14 25.8.33.6
run c2-fix      scripts/c2-fix.sh      24.3.5.46 25.3.14.14 25.8.33.6
run c5-hive     scripts/c5-hive.sh     24.3.5.46 24.12.6.70 25.1.8.25 25.3.14.14 25.8.33.6
run c3-probe    scripts/c3-probe.sh    24.3.5.46 24.5.8.10 24.6.1.4423 24.8.14.39 24.12.6.70 25.1.8.25 25.2.2.39 25.3.14.14 25.8.33.6
run c16-trap    scripts/c16-rollback-trap.sh 24.3.5.46 25.3.14.14
run c18-rename  scripts/c18-log-rename.sh    24.3.5.46 25.3.14.14
run c7-rollback scripts/c7-rollback.sh       24.3.5.46 25.3.14.14
docker compose down -v
echo "done: raw output in results/ (lab stopped and removed)"
