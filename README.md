# clickhouse-s3queue-upgrade-lab

What changes for **ClickHouse S3Queue** pipelines between **24.3 and 25.3**, shown on stock images, one script per claim.
Companion repo to the Medium post [**ClickHouse S3Queue, 24.3 to 25.3: two silent changes, a rollback trap, and how we proved nothing was lost**](https://medium.com/@sjksingh/clickhouse-s3queue-24-3-6a8d865ade6d).

![What changes between 24.3 and 25.3, by version](graphics/04-version-strip.png)

## Run it

Needs Docker with Compose v2, about 4 GB free RAM, and no published ports.

```bash
git clone https://github.com/sjksingh/clickhouse-s3queue-upgrade-lab.git
cd clickhouse-s3queue-upgrade-lab
./run-all.sh   # pulls the pinned images, runs every claim, writes results/, then removes the lab (~25 min)
```

Or one claim at a time, after `docker compose up -d --wait`, e.g. `bash scripts/c16-rollback-trap.sh 24.3.5.46 25.3.14.14`.

The lab is S3-compatible storage (SeaweedFS) plus a ClickHouse 24.3 container that writes the test files. Each script starts the version under test itself: a single node with an embedded Keeper ([`scripts/config/keeper.xml`](scripts/config/keeper.xml)), on a fresh table and a fresh Keeper path, so runs do not interfere.

## The claims

| Script | Question | Result in [`results/`](results) |
|---|---|---|
| [`c1-bisect.sh`](scripts/c1-bisect.sh) | Does S3Queue's `_path` include the bucket? | 24.3.18.7-24.5.8.10: `lab/bisect-…/a=1/b=2/f.csv` (with bucket). 24.6.1.4423-25.8.33.6: `bisect-…/a=1/b=2/f.csv` (no bucket) |
| [`c2-fix.sh`](scripts/c2-fix.sh) | What happens to an MV that reads folders by position, and does reading by key name fix it? | 24.3: all three MVs right. 25.3, 25.8: the date MV fails the file (`Code: 38`), the string MV loads `n=eu` instead of `alpha`, the `extract()` MV is right |
| [`c5-hive.sh`](scripts/c5-hive.sh) | What does the `use_hive_partitioning` default do to `s3()` and to S3Queue? | default: not a setting (24.3), 0 (24.12), 1 (25.1+). 25.1/25.3: `s3()` write `Code: 20`, read `Code: 27`; write with the setting at 0 works. 25.8: the read returns the folder's value. S3Queue loads the file's value on every version |
| [`c3-probe.sh`](scripts/c3-probe.sh) | What happens to a file whose MV throws (`s3queue_loading_retries = 2`, 60 s)? | 24.3, 24.5: `processed`, 0 rows. 24.6-24.12: stuck in `processing`. 25.1, 25.2: ~60 failed attempts in 60 s. 25.3, 25.8: 3 attempts, then `failed` with the exception |
| [`c16-rollback-trap.sh`](scripts/c16-rollback-trap.sh) | Can 24.3 start with a profile that pins a 25.x-only setting? | pin kept: 24.3 exits with code 115 (`Setting use_hive_partitioning is neither a builtin setting …`). Pin removed: starts, ids `[1,2,3,4]`, 4 processed |
| [`c18-log-rename.sh`](scripts/c18-log-rename.sh) | When does 25.3 rename the 24.3 `system.s3queue_log`? | unchanged at startup; at the first file on 25.3 the 24.3 table (13 columns, 2 rows) becomes `s3queue_log_0` and a new 12-column `s3queue_log` holds only the new file |
| [`c7-rollback.sh`](scripts/c7-rollback.sh) | Upgrade and roll back on the same data and Keeper: anything lost or re-read? | ids `[1,2,3,4,5]` and `[11,12,13,14,15]` after upgrade and rollback; no duplicates; 25.3's `registry` node is ignored by 24.3 |

## Why these changed

- `_path` lost the bucket in **24.6** with [PR #59767](https://github.com/ClickHouse/ClickHouse/pull/59767), which moved S3, Azure and HDFS (and the Queue engines) onto one object-storage implementation. The PR is labelled `pr-not-for-changelog`; no changelog entry mentions `_path`.
- `use_hive_partitioning` became **1 by default in 25.1** with [PR #71636](https://github.com/ClickHouse/ClickHouse/pull/71636), listed under Improvement.

## Traps

- **Positional reads of `_path`** (`splitByChar('/', _path)[N]`) shift by one from 24.6. A date parse fails the file; a string cut loads the wrong value with no error. Use `extract(_path, '(?:^|/)key=([^/]*)')` and ship it on the old version first.
- **`s3()` tests do not show it.** `s3()` still includes the bucket in `_path`.
- **A settings pin for the new version blocks the rollback.** Remove it in the same change as the image rollback (`Code: 115`).
- **`system.s3queue_log` history moves to `s3queue_log_0`** at the first file processed on 25.3, not at restart. On 24.3, S3Queue logs only with `s3queue_enable_logging_to_s3queue_log = 1`; 25.3 logged without it.

## What this lab does not prove

- It is single-node with an embedded Keeper. Replica-by-replica rollouts, timings and log noise in the post come from a 2-replica rehearsal cluster on Kubernetes, not from this lab.
- The failure probe watches each file for 60 seconds. It does not test what a file stuck in `processing` (24.6-24.12) does after a restart, or whether the 25.1/25.2 retry loop ever ends.
- Results are for the pinned tags in [`run-all.sh`](run-all.sh). Behaviour changed again after 25.3 (see `c5-hive.sh` on 25.8); re-run on the versions you run.

## License

MIT. Demo credentials only (`lab` / `lab`).
