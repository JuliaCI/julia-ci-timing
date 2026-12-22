# Querying the data

Everything perf.julialang.org shows comes from one SQLite database (`db/schema.sql` is
the authoritative description of every table). There are four ways to read it, all
public and read-only. Pick by the size of the answer:

| Need | Use |
|---|---|
| What one page of the site shows, or one commit, package or task | the API, `https://perf.julialang.org/api/` |
| A few rows or an aggregate | Datasette SQL, `https://perf.julialang.org/db/` (2 s and 5000 rows per query, 120 requests a minute per client) |
| Many queries, or scans of the large tables | the snapshot, `https://perf.julialang.org/data/ci-timing.sqlite.gz` |
| A whole history in one file, for scripts | the extracts, `https://perf.julialang.org/data/*.json.gz` |

Set `B=https://perf.julialang.org` for the examples below.

## The API

`curl -s --compressed $B/api/` lists every route with its parameters. Pass `since`
(`YYYY-MM-DD`) wherever a route takes it: without it the route returns all history.
The shapes are the site's own and can change.

```sh
curl -s --compressed "$B/api/commit/95cbf209"            # one commit across every source
curl -s --compressed "$B/api/package/DataFrames"         # one package across every source
curl -s --compressed "$B/api/timing/builds?since=2026-09-01"
curl -s --compressed "$B/api/pkgeval/package/DataFrames"
```

## Datasette

Use `curl -s -G` with `--data-urlencode` so the SQL needs no escaping, and
`_shape=array` for a plain JSON array of rows:

```sh
curl -s -G "$B/db/ci-timing.json" --data-urlencode "_shape=array" --data-urlencode "sql=
SELECT date(b.created_at) AS day, round(avg(j.duration_s) / 60, 1) AS mean_min, count(*) AS runs
FROM jobs j JOIN builds b ON b.id = j.build_id
WHERE j.name = ':linux: test x86_64-linux-gnu' AND b.pipeline = 'julia-ci'
  AND b.created_at >= date('now', '-7 days')
GROUP BY day ORDER BY day"
```

Aggregate in SQL; do not page through raw rows, that is what the snapshot is for. Table
and column descriptions are in `$B/db/-/metadata.json`, and the saved queries listed
under `queries` in `$B/db/ci-timing.json` run as
`$B/db/ci-timing/<name>.json?_shape=array&<parameter>=<value>`.

## The snapshot

```sh
curl -O $B/data/ci-timing.sqlite.gz && gunzip ci-timing.sqlite.gz   # about 300 MB, 900 MB unpacked
sqlite3 ci-timing.sqlite
```

It is taken once a week. No row or time limits, and no load on the host.

## The extracts

After every ingest, `db/export.jl` renders the API's main shapes to gzipped JSON files
under `$B/data/`: `timing_summary.json.gz`, `benchmark_summary.json.gz` and one
`benchmarks/<group>.json.gz` per group, `pkgeval_summary.json.gz`, `ttfx_summary.json.gz`,
`sizes_summary.json.gz`, `packages_downloads_summary.json.gz`, and `agents/latest.json`
with the month files `agents/history-YYYY-MM.ndjson`. They hold all history, with no
`since`. `julia --project analysis/fetch_data.jl` downloads them into `data/`, fetching
only the files that changed. `AGENTS.md` describes their shapes.

## Tables by topic

- **CI timing.** `builds` (one per Buildkite build: pipeline, number, commit_prefix,
  commit_sha, state, author, message, created_at, started_at, finished_at) and `jobs` (one
  per job attempt: build_id, name, retry, state, duration_s, runnable_at, started_at,
  agent_hostname). Pipelines: `julia-ci` (current), `julia-master` and
  `julia-master-scheduled` (stopped in July 2026). `coverage` holds Codecov and Coveralls
  percentages per commit, and `coverage_reports` and `coverage_files` Codecov's report of
  a master commit file by file (lines and hits), one a day since May 2026.
- **Benchmarks.** `bench_reports` (one per Nanosoldier report; `kind = 'daily'` for the
  regular ones), `bench_names` (grp, name), `bench_results` (report, benchmark and estimate:
  time_ns, gctime_ns, memory_bytes, allocs), `bench_verdicts` (Nanosoldier's comparison
  with the baseline: verdict, time_ratio, memory_ratio), `bench_report_groups` (group
  geometric means).
- **PkgEval.** `pkgeval_reports` (one per run, with outcome counts), `packages` (names),
  `pkgeval_results` (report and package: status, reason, version, duration_s, and on farm
  reports the failure's first error line and `log`), `pkgeval_reasons` (counts per status and
  reason), `pkgeval_signatures` (per farm report, failing packages grouped by a shared error
  line: label, key (the normalized line, for matching a group across reports), n and the
  package names as JSON). A farm report's package log is `pkgeval_reports.logs_url` plus
  `<name>.log`, unless `pkgeval_results.log` names another file in that folder, gives a full
  URL, or is `''` for no log; the API's `pkgeval/signatures`, `pkgeval/package`,
  `pkgeval/failures`, `pkgeval/popular`, `pkgeval/changes` and `commit/<ref>` return the
  resolved URLs, and a raw farm `daily.json` follows the same rule with its top-level `logs`
  and each test's optional `log` (null for no log).
- **TTFX.** `ttfx_jobs` (one per master build's TTFX job; `kind` is `release` for the
  weekly reference run of the newest stable release, `lts` for that of the LTS, `branch_nightly` for that of the next release's branch nightly, `release_branch` for the job of a release branch's own build, `opt` for the nightly optimized
  build, whose job also measures the regular build of the same commit: its samples have
  `arm = 'base'` in `ttfx_samples`), `ttfx_results` (job and task:
  precompile, load, run, warm, and load, run and warm with the GC off, in seconds, and
  the MethodInstances the task script invalidated; `load_stdlibs` is the load with every
  stdlib added to the project and loaded first, `precompile_stdlibs` that project's added
  precompile and `run_stdlibs` the run after that load; `startup_load` runs from spawning the
  process to the end of its load; `precompile_instructions`, `load_instructions`,
  `run_instructions` and the same three `_cycles` are retired instructions and CPU cycles
  from the CPU's counters, for the precompile over all its processes and for load and run
  over the script's thread in an untimed run, null for jobs that did not read them:
  instructions repeat far more closely than seconds; `warm` is the best load and run
  together of the repeats after the cold one, each a fresh process, and `warm_run` and
  `warm_run_gcoff` the best run alone of them, without the load), `ttfx_startup` (julia's own startup, timed once per job
  and arm before the tasks: `julia -e ''` and to the REPL's first prompt, with the whole
  process's instructions and cycles of each for jobs that read them), `ttfx_invalidation_causes` (the top
  causes of those), `ttfx_traces` and `ttfx_recompiles` (from the job's trace logs: the
  methods compiled again because an invalidation dropped their code), `ttfx_packages`
  and `ttfx_package_sets` (the registered package versions each task resolved, from the
  job's manifests, each distinct set once: a task whose set changed between two master
  jobs saw a package release, not only a Julia change),
  `ttfx_failures`, `ttfx_samples` (every repeat). `ttfx_prs` holds the latest TTFX
  comparison of each open pull request per job `variant` (`''` the regular job, `src` the
  one built from source; head against master: verdict, suite geomean ratios,
  flagged tasks) and the state of the newest julia-pr build of its current head (`ci_*`),
  current state only.
- **Runtime benchmarks.** `rtb_jobs` (one julia-ci master build's `Runtime benchmarks` job:
  julia version and commit, LLVM, machine, suite commit, blocks; `pipeline` `manyjulias` for
  the backfill of earlier master commits from manyjulias builds on another machine, never
  comparable with `julia-ci`'s) and `rtb_results` (job and
  benchmark: `value`, the minimum over blocks of each block's 5th percentile of the judged metric (the minimum for instructions), cycles, instructions or ns per
  `metric`; `value_max`; `instructions`, exact across processes; `min_ns`, `allocs`,
  `bytes`, `ops`; `status` and `error`; the per-block values as JSON). `rtb_prs` holds the
  latest comparison of each open pull request per job `variant`, as `ttfx_prs` (verdict, counts, geomean, and
  `compare.json`'s categories and benchmarks as JSON), current state only.
- **Sizes.** `size_builds` (one measurement of the unpacked linux-x86_64 distribution of a
  commit: source `ci` for the tarballs of julia-ci master builds, `manyjulias` for the
  imported history back to 2020, `pr` for open pull requests' latest julia-pr builds,
  `release` for the official tarball of every stable release since 1.10),
  `size_metrics` (its sizes in bytes: total, per directory, sys.so and the runtime
  libraries by ELF section, sys.so.ji, the stdlib pkgimages), `size_files` (every file of at least
  1 MiB), `size_prs` (each open pull request's measured build and the master commit to
  compare it with). Compare within a source: the manyjulias builds have fewer CPU targets.
- **Sysimage.** `sysimage_jobs` (one build job of a julia-ci master build, for the x86_64
  and aarch64 Linux, aarch64 macOS and x86_64 Windows build jobs: how long each stage of
  making the system image took, in seconds, parsed from the job's log) and
  `sysimage_stdlibs` (each stdlib loaded into the image). The Linux jobs share their
  machine with other jobs, so compare medians over several builds rather than two builds.
- **Docs.** `docs_jobs` (one `doctest` or `pdf_docs_build` job of a julia-ci master
  build: the seconds of each Documenter stage, the public docstrings missing from the
  manual, the search index and the uploaded HTML tarball or PDF, parsed from its log),
  `docs_missing_sets` (each distinct list of those missing names, once) and `docs_pages`
  (every HTML page over Documenter's 200 KiB warning limit).
- **Downloads.** `dl_series` (requests per day), `dl_mix` (by Julia version and release
  stage), `dl_packages` (per package, day and client type), `dl_package_uuids` and
  `registry_packages` (uuid to name), `julia_tags`.
- **Agents.** `agents` (every Buildkite agent seen, with its cluster; the site shows the Julia
  and Secure clusters', and Yggdrasil's in the server room), `agent_snapshots` and
  `agent_snapshot_members` (who was connected at each ingest, and the pipeline of each one's job). `pool_jobs` holds every
  runnable job of julia-pr and julia-ci builds from the last 60 days with the pool it asked
  for (queue, os, arch), its Buildkite `priority` (1 high, 0 normal, -1 low) and when it became runnable, started and finished: the queue
  backlog behind `api/agents/backlog`, the worker time shares behind `api/agents/usage`
  and the agent time per build behind `api/agents/build-hours`.
- **GitHub.** `gh_items` (every issue and pull request of JuliaLang/julia: kind, author,
  labels, created_at, closed_at, merged_at; a reopened item keeps only its latest close)
  and `commits` (master commits: author, dates, subject, PR number), behind
  `api/github/activity`.
- **Freshness.** `source_runs`: when each fetcher ran and whether it succeeded.

## Example queries

Slowest jobs of the latest julia-ci build:

```sql
SELECT j.name, round(j.duration_s / 60, 1) AS min, j.state, j.agent_hostname
FROM jobs j JOIN builds b ON b.id = j.build_id
WHERE b.pipeline = 'julia-ci' AND b.number = (SELECT max(number) FROM builds WHERE pipeline = 'julia-ci')
ORDER BY j.duration_s DESC LIMIT 15
```

Queue wait per build over two weeks (runnable to started):

```sql
SELECT b.number, b.commit_prefix, count(*) AS jobs,
       round(avg((julianday(j.started_at) - julianday(j.runnable_at)) * 86400)) AS mean_wait_s,
       round(max((julianday(j.started_at) - julianday(j.runnable_at)) * 86400)) AS max_wait_s
FROM jobs j JOIN builds b ON b.id = j.build_id
WHERE b.pipeline = 'julia-ci' AND j.runnable_at IS NOT NULL AND b.created_at >= date('now', '-14 days')
GROUP BY b.id ORDER BY b.number DESC
```

Nanosoldier's regressions in the latest daily report:

```sql
SELECT n.grp, n.name, round(v.time_ratio, 2) AS time_ratio, round(v.memory_ratio, 2) AS memory_ratio
FROM bench_verdicts v JOIN bench_names n ON n.id = v.bench_id
WHERE v.verdict = 'regression'
  AND v.report_id = (SELECT id FROM bench_reports WHERE kind = 'daily' ORDER BY date DESC LIMIT 1)
ORDER BY v.time_ratio DESC LIMIT 30
```

One benchmark's minimum time over 60 days. Benchmark names are the strings
BaseBenchmarks writes; find one with
`SELECT name FROM bench_names WHERE grp = 'array' AND name LIKE '%sumelt%'`.

```sql
SELECT r.date, r.commit_sha, res.time_ns, res.memory_bytes, res.allocs
FROM bench_results res JOIN bench_names n ON n.id = res.bench_id JOIN bench_reports r ON r.id = res.report_id
WHERE n.grp = 'array' AND n.name = 'index/(''sumelt'', ''1.0:1.0:100000.0'')' AND res.stat = 'minimum'
  AND r.date >= date('now', '-60 days')
ORDER BY r.date
```

A package's PkgEval history:

```sql
SELECT r.date, p.status, p.reason, p.version, r.julia_version
FROM pkgeval_results p JOIN packages k ON k.id = p.package_id JOIN pkgeval_reports r ON r.id = p.report_id
WHERE k.name = 'DataFrames' ORDER BY r.date DESC LIMIT 20
```

TTFX of one task per build over 30 days:

```sql
SELECT j.build, j.commit_sha, j.build_created_at, r.precompile, r.load, r.run, r.load_gcoff, r.run_gcoff
FROM ttfx_results r JOIN ttfx_jobs j ON j.job_uuid = r.job_uuid
WHERE r.task = 'BaseDirs/Project-Path' AND j.kind = 'master' AND j.build_created_at >= date('now', '-30 days')
ORDER BY j.build_created_at
```

The methods master builds of the last 30 days compiled again after an invalidation, by how
many tasks did so (the saved query `ttfx_recompile_steps` lists the builds where one
appeared or went away):

```sql
SELECT j.build, substr(j.commit_sha, 1, 10) AS commit_sha, count(*) AS tasks, c.statement
FROM ttfx_recompiles c JOIN ttfx_jobs j ON j.job_uuid = c.job_uuid
WHERE j.kind = 'master' AND j.build_created_at >= date('now', '-30 days')
GROUP BY j.build, c.statement ORDER BY j.build_created_at DESC, tasks DESC
```

The master builds of the last 30 days where a task resolved different package versions
from the master job before it with manifests (`api/ttfx/job/<job_id>` lists the versions):

```sql
WITH m AS (
  SELECT job_uuid, build, build_created_at,
    lag(job_uuid) OVER (ORDER BY build_created_at, build) AS prev
  FROM ttfx_jobs WHERE kind = 'master' AND manifest_state = 'ok'
)
SELECT m.build, p.task, b.packages AS was, a.packages AS now
FROM m JOIN ttfx_packages p ON p.job_uuid = m.job_uuid
JOIN ttfx_packages q ON q.job_uuid = m.prev AND q.task = p.task AND q.set_id != p.set_id
JOIN ttfx_package_sets a ON a.id = p.set_id JOIN ttfx_package_sets b ON b.id = q.set_id
WHERE m.build_created_at >= date('now', '-30 days')
ORDER BY m.build_created_at DESC, p.task
```

The sysimage size of master commits over 90 days, from the CI tarballs (sys.so plus
sys.so.ji, which holds the image's data from julia-ci build 2007, JuliaLang/julia#64840;
named sys.ji before build 2052):

```sql
SELECT b.merged_at, b.commit_sha, b.version, sum(m.value) AS bytes
FROM size_metrics m JOIN size_builds b ON b.id = m.size_build_id
WHERE m.metric IN ('sysimg', 'sysimg.ji') AND b.source = 'ci' AND b.merged_at >= date('now', '-90 days')
GROUP BY b.id ORDER BY b.merged_at
```

How long compiling the compiler and emitting sys took on x86_64 Linux, per day:

```sql
SELECT date(started_at) AS day, count(*) AS jobs,
  round(avg(compiler_s)) AS compiler_s, round(avg(sys_output_s)) AS sys_output_s
FROM sysimage_jobs WHERE state = 'ok' AND triplet = 'x86_64-linux-gnu'
GROUP BY day ORDER BY day
```

The public docstrings missing from the manual in the latest doctest job:

```sql
SELECT d.build, s.count, s.names
FROM docs_jobs d JOIN docs_missing_sets s ON s.id = d.missing_set
WHERE d.job_name = 'doctest' ORDER BY d.started_at DESC LIMIT 1
```

The files of the latest Codecov report with the most lines the tests never run:

```sql
SELECT f.path, f.lines, f.lines - f.hits AS missed, round(100.0 * f.hits / f.lines, 1) AS pct
FROM coverage_files f
WHERE f.commit_sha = (SELECT r.commit_sha FROM coverage_reports r JOIN coverage c USING (commit_sha)
                      WHERE r.files > 0 ORDER BY c.measured_at DESC LIMIT 1)
ORDER BY missed DESC LIMIT 20
```

One runtime benchmark per master build over 30 days, with its instruction count:

```sql
SELECT j.build, substr(j.commit_sha, 1, 10) AS commit_sha, j.llvm, r.metric, r.value, r.value_max, r.instructions, r.min_ns
FROM rtb_results r JOIN rtb_jobs j ON j.job_uuid = r.job_uuid
WHERE r.name = 'simd/sum_f64_simd' AND j.kind = 'master' AND j.build_created_at >= date('now', '-30 days')
ORDER BY j.build_created_at
```

One package's downloads per day, user and CI:

```sql
SELECT d.date, sum(CASE WHEN d.client_type = 'user' THEN d.request_count ELSE 0 END) AS user,
       sum(CASE WHEN d.client_type = 'ci' THEN d.request_count ELSE 0 END) AS ci
FROM dl_packages d JOIN dl_package_uuids u ON u.id = d.package_id JOIN registry_packages g ON g.uuid = u.uuid
WHERE g.name = 'DataFrames' GROUP BY d.date ORDER BY d.date
```

## Things to know

- Times are UTC ISO 8601 (`...Z`). Durations are seconds, benchmark times nanoseconds,
  memory bytes. The `date` of the API's timing run rows and TTFX builds uses the older
  `yyyy-mm-dd HH:MM` form.
- Many older builds have only `commit_prefix` (8 characters); `commit_sha` is filled for
  builds fetched from the Buildkite API.
- Queue waits and build wall times exist only for builds since September 2026.
- Per-package PkgEval results exist for reports since 2025-09. The `packages` table also
  holds about 2.9k uuid-shaped names from 2019-20 reports; ignore them.
- `dl_packages.request_addrs` counts distinct addresses within one row only; never sum it.
- Data is refreshed every half hour, CI timing, agents and GitHub every 5 minutes;
  `$B/healthz` says when each source last ran.
- To share a result, link the site with the view in its URL: `$B/commit?c=<sha>`,
  `$B/package/DataFrames`, `$B/pkgeval/DataFrames`,
  `$B/downloads/DataFrames`, `$B/timing?t=30`,
  `$B/history?bt=90&bm=memory&bv=verdicts`.
