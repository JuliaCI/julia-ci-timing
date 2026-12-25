# Information for AI agents

This repo collects timing data for Julia CI runs. Beyond the website,
it ships a small set of Julia helper scripts under `analysis/` that turn
the raw history into something an agent can mine for optimization
opportunities in JuliaLang/julia or JuliaCI/BaseBenchmarks.jl.

## Where the data lives

The source of truth is a SQLite database on the site's host; the twelve
`fetch_*.jl` scripts write to it every half hour (at :05 and :35 UTC), and
`fetch_timing.jl`, `fetch_agents.jl` and `fetch_github.jl` also at :15, :25, :45
and :55. `docs/querying.md` is the
guide to reading it (tables by topic, example queries, conventions), and
`llms.txt`, served at `https://perf.julialang.org/llms.txt`, is the short
version for agents arriving at the site. Four ways in, cheapest first:

- **The API**: `https://perf.julialang.org/api/` lists every route with its
  parameters, generated from the route table in `src/api.jl` that the
  router uses (`db/serve.jl` is the command line entry point). It serves what the site's pages show, with a time window
  (`since`), compressed (zstd or gzip) and with ETags. `api/commit/<sha or PR number>` gathers
  one commit across every source. The shapes are the site's own and can
  change with it.
- **SQL over HTTP**: Datasette at `https://perf.julialang.org/db/`, public
  and read-only, limited to 2 s and 5000 rows per query and 120 requests a
  minute per client. Table and column
  descriptions and a set of saved queries come from
  `db/datasette-metadata.json` (passed by `infra/docker/entrypoint.sh`).
- **The whole database**: `https://perf.julialang.org/data/ci-timing.sqlite.gz`,
  taken once a week (about 300 MB, 900 MB unpacked). Download once
  and run any SQL locally with `sqlite3`, no limits and no load on the host.
- **The extracts**: the gzipped JSON files described below, at
  `https://perf.julialang.org/data/<file>`, rendered from the database
  by `db/export.jl` at most hourly, after an ingest that changed them. The site itself reads the API, not
  these. `julia --project analysis/fetch_data.jl` downloads
  them all into `data/` (revalidating by ETag), which is what the analysis
  scripts and `tools/inspect-bench.mjs` read.

When you add or change an API route, give it a description and parameter
docs in the route table, and update `llms.txt` and `docs/querying.md` if
it is one an agent would reach for. When you add a table or column,
describe it in `db/datasette-metadata.json`.

Each tab's `?tab=` value is in `TABS` in `assets/app.js`. Its data comes
from one of the `fetch_*.jl` scripts, whose headers say what they record, and the route table in `src/api.jl`
describes every route, `status` and `ready` included.

Per-group BaseBenchmarks history is the extract
`data/benchmarks/<group>.json.gz`. Each file has the shape:

```text
{
  "minimum": {
    "benchmarks": { "<bench-name>": [t1_ns, t2_ns, ...], ... },
    "dates":      [...],
    "date_paths": [...],
    "commits":    [...]
  },
  "mean": { ... same shape ... }
}
```

The arrays are aligned: the i-th entry in any benchmark series
corresponds to the i-th `dates`/`commits` entry. `nothing` (or 0)
means the benchmark was missing on that date, so always filter
those out before computing anything. Times are nanoseconds.

TTFX history (the Benchmarks → TTFX tab) is `data/ttfx_summary.json.gz`, rendered
from what `fetch_ttfx.jl` records from the artifacts of the `TTFX` job on every julia-ci
master build (JuliaCI/julia-buildkite, `utilities/ttfx/`):

```text
{
  "metrics": ["precompile", "load", ...],
  "tasks":  ["Package/Task", ...],
  "builds": [ { "build", "job_id", "commit", "date", "version", "state",
                "tasks":  { "Package/Task": [precompile, load, run, warm, ...] },
                "startup": [startup, startup_repl, ...],
                "failed": { "Package/Task": "error" } }, ... ],
  "startup_metrics": ["startup", "startup_repl", ...]
}
```

Each task's array follows the file's `metrics` list. Times are seconds,
the minimum over the job's ABBA blocks; `load` and `run` are the cold
first run of the task script, `warm` the best total of the later runs,
and the `_gcoff` ones the same from repeats with the GC disabled. Each later
run is a fresh process that loads the packages again, so `warm` is mostly a
second load for most tasks; `warm_run` and `warm_run_gcoff`, at the end of the
results (after `run_cycles`), are the best run phase alone of those runs. The
site's Warm panel draws `warm_run`; `warm` is a detail there (the per-task
chart's "Load+run (warm)"). Jobs recorded before `warm_run` existed had it
computed from `ttfx_samples` (`backfill_warm_run!` in `fetch_ttfx.jl`, once).
The pull request score counts `warm_run` in place of `warm`. A job whose driver
did not compare it (before `warm_run` in julia-buildkite's `ttfx_metrics.jl`)
gets its suite `warm_run` and `warm_run_gcoff` from its `results.json`, marked
`derived` (`pr_warm_run_suite` in `fetch_ttfx.jl`), with no per-task verdicts. Then
come counts: `invalidated`, the MethodInstances the task script
invalidated (from an untimed run that logs them; null for jobs before
the driver did). Then `load_stdlibs`, the cold load in a copy of the
task's project with every stdlib added and imported first, and
`precompile_stdlibs`, that copy's precompile after the task's own, and
`run_stdlibs`, the cold run after that load, and `startup_load`, from
spawning the cold run's process to the end of its load (null
for jobs before the driver measured them; the site has no summary panel or
builds-table column for them (the Open PRs table has the load and run, and startup+load): the stdlibs-first load and run are drawn as a dotted
twin of load and run with "Show stdlibs first" (`tl=1`), and the precompile
and startup+load by the per-task chart when picked). Then `precompile_instructions`,
`load_instructions`, `run_instructions` and the same three `_cycles`: retired instructions
and CPU cycles, read from the CPU's counters by jobs whose driver does (`TTFX_COUNTERS`
in julia-buildkite's `utilities/ttfx/`; null before, and on anything but macOS), the minimum
over blocks like the times. The precompile's are those of every process of it together
(its workers run several at a time, so its seconds also depend on scheduling); the load's
and run's are those of the task script's own thread in one more untimed cold run.
Instructions follow the work done rather than how long the machine took, so they repeat
far more closely than seconds do: prefer them for telling whether a commit changed
anything. The TTFX tab's Time / Instructions / Cycles control (`tu=instructions`) shows
precompile, load, run and the two startups in them, everywhere, and the Commit page gives
the instruction change of each. Then from the job's trace logs (`trace-compile.tar.gz`)
`recompiled`, the methods compiled again because an invalidation had
dropped their code, with their compile seconds `recompile_s`; a job
without trace logs has the array end before them. `api/ttfx/job/<job_id>`
has the recompiled statements and the top causes of the invalidations.
The job resolves each task's packages from the registry when it starts, so a package
release shows in a task's series like a Julia change. Jobs whose driver uploads
`ttfx/manifests.tar.gz` (JuliaCI/julia-buildkite, `utilities/ttfx/`) record the
registered package versions each task resolved (`ttfx_packages`, each distinct set once in
`ttfx_package_sets`; `manifest_state` on the job, like `trace_state`). A build's
`packages_changed` lists the tasks whose set differs from the previous job of its series
that has manifests (absent when none did), and `api/ttfx/job/<job_id>` has per task
`packages`: changed, added and removed versions against that job (`packages_against`).
The per-task chart rings those builds' points on the changed tasks' lines, and the build's
popup lists the versions.
A build's `startup` is julia's own startup, which the job times once before the tasks
(JuliaCI/julia-buildkite#777, `ttfx/startup.json`, kept in `ttfx_startup`): seconds from
spawning `julia -e ''` to its exit, and an interactive julia to its first prompt, each the
lowest over blocks of the block's median run, in the order of `startup_metrics`. After the
two times come `startup_instructions`, `startup_repl_instructions` and the two `_cycles`:
the whole process's retired instructions and CPU cycles, reduced the same way, of one more
untimed `julia -e ''` per timed run and of each REPL run up to its prompt (null for jobs
whose driver does not read the counters). Jobs before
2026-11-12 have none. The TTFX tab draws them in its Startup view (`ts=startup`), as
Startup and Interactive startup, and puts them first in its tables; the Overview's card has
the first. A build that moves work from startup into the first package load shows in
`load` but not in `startup_load`; the pull request comparison does not count such a load
change, and on pull requests `suite` has `startup` and `startup_repl` too.
`builds` is sorted by date. A build whose job failed
before uploading has an empty `tasks`. `releases` is a second array of
the same shape for the weekly `TTFX release` job, which measures the
newest stable release on the same tasks and machines as a reference;
its `version` and `commit` are the release's. The site draws it as a
separate series and computes nothing else from it. `lts` is the same for the
weekly `TTFX lts` job, which measures the newest patch release of the LTS series,
and `branch_nightly` for the weekly `TTFX branch nightly` job, which measures the
nightly of the next release's branch (its `version` is the nightly's). A week
when no release branch is ahead of the latest release has no entry. Once that
branch has commits of its own, julia-ci measures each of its builds too; those
jobs have kind `release_branch` in the database and join `branch_nightly`.
`opt` is a third array of the same shape for the `TTFX opt` job of the daily
schedule, which measures the nightly optimized build (PGO and ThinLTO) against
the regular master build of the same commit, interleaved in the same job. Each
entry adds `base`, the regular build's times per task (the time metrics only,
from the job's `base` samples), so `tasks[t][i] / base[t][i]` is the paired
effect of the optimizations, and `base_startup`, the regular build's startup. The site draws the optimized build as a separate
series and shows the paired difference in its tooltip and details.
The `TTFX src` job measures the nightly build with its dependencies, LLVM included,
built from source (`USE_BINARYBUILDER=0`). Its rows have kind `src` and only the Commit
view shows them: the summary and the tab leave them out, since they follow the regular
build. The job also runs on pull requests with the `needs source build` or
`needs extended CI` label, to measure LLVM changes, comparing head and merge-base both
built from source; those comparisons are kept as the pull request's `src` variant (below).
The TTFX tab's Latest view (`ts=latest`) puts the newest run of each series side
by side, one bar chart per metric, over the selected tasks all of those runs
measured; it ignores the time range.

The TTFX job also runs on julia-pr builds of pull requests that touch the
paths it watches, comparing the head with the master build of the merge-base
(a pull request stacked on another is compared with the one below it, `ttfx_prs.base_ref`)
and uploading `ttfx/compare.json`. `fetch_ttfx.jl` keeps only the latest
comparison of each job variant (`ttfx_prs.variant`: `''` for the regular job, `src` for
`TTFX src`, the label's qualifier for any other) of each open pull request, in `ttfx_prs`
(no history: a closed pull request's rows are deleted). `api/ttfx/prs` ranks them for
the TTFX tab's "Open PRs" table, one entry per pull request: its regular comparison, or
its first other variant when it has none, with `variants` naming the rest. The Commit view
(`api/commit/<number>`, `ttfx_variants`) shows every variant, each in its own section;
`focus=ttfx-src` (`ttfx`, `runtime`, `runtime-src`, ...) in its URL scrolls to one. For a
master commit it shows the `src` and `opt` jobs of the daily schedule the same way. A job whose driver reads the CPU's counters also reports the
instruction changes, which it never judges: `suite` has `precompile_instructions`,
`load_instructions`, `run_instructions`, `startup_instructions` and
`startup_repl_instructions`, head against base per block, with verdict `same`. The
table's Instructions columns show them once a pull request has them, coloured when every
block moved more than 0.5% the same way. `compare.json` has no invalidation or recompile counts, so
each job's `results.json` and trace logs are fetched too, once, into `ttfx_prs.counts`:
the head and base totals and the tasks that changed most. It lists the open pull requests from GitHub
anonymously, at most every two hours, out of the 60 requests an hour GitHub
allows the host, which `fetch_github.jl`, `fetch_sizes.jl` and `fetch_packages.jl`
share (`GITHUB_TOKEN` is used if set).

Hand-written notes on individual TTFX jobs live in `data/ttfx_annotations.json`
(`{ "schema_version": 1, "annotations": [...] }`, not touched by `fetch_ttfx.jl`; the site reads it, and
`data/methodology_changes.json`, from `api/notes/<name>`, served from the
deployed code, so an edit is live as soon as the deploy is): each entry names a `job_id` from the summary
plus a short `label` and a fuller `description`. The site draws a dashed line
with the label at that job on every TTFX chart, shows the full text while the
pointer is over the line or label, adds it to the build's tooltip, and flags
the row in the builds table. Use it for changes to the runners or to the
benchmark itself that shift the numbers without a Julia commit being
responsible: a macOS update on the agents, a change to how the driver runs the
task scripts.
An optional `kind` colours the line and its label by what changed: `runner`
(the CI machines: an OS update, the object cache), `driver` (how the TTFX job
measures) or `packages` (a package release a task resolved); a note without
one is grey.
An optional `url` links the change (a pull request, say): the build's popup
links it and clicking the line opens it.
An optional `tasks` list names the tasks the change affected. The TTFX tab's
"Hide annotated jumps" toggle (`th=1`) scales each series before an annotated
job by the step it measures there, over all tasks or just the listed ones.
An optional `versions` range, `{ "min": "1.14" }` with `max` too if needed
(both inclusive; a bound such as `1.14` covers every 1.14 patch and
prerelease), limits that to the runs of those Julia versions. Use it for a
change that only some versions see, so the release and LTS series are not
scaled by a step they never had: the object cache, for one, is 1.14 and later.

Agent snapshots (the CI → Workers tab) live under `data/agents/`, rendered
from what `fetch_agents.jl` records from the Buildkite agents API on every
ingest. `history-YYYY-MM.ndjson` has one line per run, and each export
rewrites every month file in full:

```text
{ "time": "2026-09-12T02:00:00Z", "connected": ["<agent name>", ...] }
```

and `latest.json` holds the latest details of every agent seen in the
last year, keys sorted:

```text
{ "generated_at": "...",
  "agents": { "<agent name>": { "hostname", "queue", "os", "arch", "version",
                                "state", "connected_at", "first_seen", "last_seen",
                                "sched": { "cpus", "cpus_limit", "mem_gib", "mem_limit_gib" } | null,
                                "job": { "name", "pipeline", "build", "started_at" } | null } } }
```

`state` is the API's connection state at the last listing and `job` is
only set for agents connected in the latest snapshot. `sched` is the size the
agent's job asked the scheduler for, from the agent's `sched_*` tags. A Mac runs
a job without them alone (JuliaCI/sandboxed-buildkite-agent, "Job sizes"): only
steps that declare a size share one, so a macOS agent of the per-job queues with
a null `sched` has the whole host, whatever the host's slots. The server room
draws such a host with a single light. Month files older
than a year are not rendered.

The `build`, `test` and `launch` queues (the Julia cluster) and the Secure
cluster's `default` queue have no resident agents: each host's scheduler (JuliaCI/sandboxed-buildkite-agent) starts one
agent per job with `--acquire-job`, named `<group>-<host>.<slot>`, and it
disconnects when the job ends. A snapshot only lists the slots mid-job, so
an absent `tester-amdci4.3` means an idle slot, not a down host; the site
folds those names per host and flags a host as quiet after three days without
a job, or sooner when a pool it serves had jobs waiting for half an hour while
the host ran nothing and another host of the pool ran jobs. Only the Julia
cluster's queues (`build`, `test`, `launch`, `default`) colour the Overview's
CI workers card; machines of the other queues are listed there without it.

`fetch_agents.jl` also records every runnable job of julia-pr and julia-ci
builds in `pool_jobs` (kept 60 days, backfilled 30 on the first run), with the
pool it asked for (the queue, os and arch of its agent query rules), its
Buildkite priority (1 high, 0 normal, -1 low; JuliaCI/julia-buildkite#702 sets
it per build) and when it became runnable, started and finished.
`api/agents/backlog` samples from it how many jobs wait for each pool and for
how long, at each priority, which the Workers tab charts as the queue backlog,
per platform (its pools merged in the browser, each machine counted once), with a line of its own for each priority that had jobs waiting. Other pipelines (julia-buildkite-ci, for one) run on the
same agents, so each snapshot also keeps the pipeline of every agent's job in
`agent_snapshot_members`, and the backlog counts those agents as running under
`other`. Its `now` has each pool at the latest ingest, as the samples round down to 10
minutes, with `blocked`: the jobs of unfinished builds still waiting for another job to
finish. They have no runnable time so are not in `pool_jobs`; the fetcher keeps only their
latest counts, in `meta` under `pool_blocked`. `now` splits out the TTFX and Runtime benchmarks jobs under
`benchmarks`, which the Workers tab outlines in its bars and lists below them. `api/agents/usage` sums the agent time of the jobs that
finished in the last 7 days, which the Timing tab's Worker time view
(`?tab=ci-timing&jv=usage`) splits by pipeline, job type, OS and so on;
clicking slices filters the other charts (`jf=os.Linux~queue.test`).
`api/agents/build-hours` sums the agent time of each finished build's jobs,
which the Workers tab charts per day as the CI time per passed build, of
pull requests and of master.

Repository activity (the Repo → Activity tab) comes from `fetch_github.jl`:
`gh_items` holds every issue and pull request of JuliaLang/julia as GitHub lists
it now, and `commits` the master commits. `api/github/activity` renders per-day series
from them: open counts, opened/closed/merged and commits per day, and over a
trailing 30 days the distinct commit authors and PR openers and the median
days to merge. A reopened item keeps only its latest close, so the open
counts are slightly off for items that were closed and reopened.

Sysimage build times (the CI → Build stages tab) come from `fetch_sysimage.jl`, which
parses the log of the x86_64 and aarch64 Linux, aarch64 macOS and x86_64 Windows
build jobs of every julia-ci master build into `sysimage_jobs`: the seconds of each
stage of making the system image (compiling the compiler, emitting basecompiler,
Base, the sysimage's stdlibs, emitting sysbase, the precompile statements, emitting
sys) and of the stdlib pkgimages after it, with each stdlib's load in
`sysimage_stdlibs`. The build prints most of these; the two emit stages it prints
nothing for are timed from Buildkite's line timestamps. `api/sysimage/summary`
serves them per platform. The Linux jobs share their machine with other jobs, so
compare medians over several builds. A platform's pool can also mix kinds of machine about twice as fast
as each other (the M6 Mac minis, `jonagold-*`, from build 1448), so the tab follows one
kind at a time: the hostname without its serial or index, by default the one that ran
most of the platform's latest 20 jobs, picked with `im=` (`all` for every kind).

Hand-written notes on julia-ci builds where how CI builds julia changed live in
`data/sysimage_annotations.json` (same wrapper), served like the TTFX notes from
`api/notes/sysimage_annotations`: each names a `build` plus a short `label` and a
fuller `description`, with an optional `kind` (`build` for a change to what the
build job does, `runner` for the CI machines), `url`, `stages` (the stages it
affected; every one when left out) and `platforms` (build triplets). The tab draws
a dashed line at that build in the panels of those stages and shows the note in
the build's popup. Use it for a step that is not the commit being slower, such as
build 1002, from which the build precompiles 55 stdlib pkgimages instead of 110.

The manual's build (the CI → Docs tab, `/manual`) comes from `fetch_docs.jl`, which
parses the log of the `doctest` and `pdf_docs_build` jobs of every julia-ci master build
into `docs_jobs`: the seconds of each Documenter stage (setup, the doctests, document,
writing the HTML or LaTeX, deploydocs, latexmk), the search index and the uploaded HTML
tarball or PDF, and `missing_docs`, the public docstrings Documenter's `checkdocs` finds
missing from the manual. Their names are in `docs_missing_sets`, each distinct list once,
since the list only changes when a name is documented or added: doc/make.jl records the
count and fails the build when it differs (JuliaLang/julia#55267, from November 2026, so
earlier jobs have none). `docs_pages` has every HTML page over Documenter's 200 KiB
warning limit, the only ones it prints a size for. `api/docs/summary` serves them.

File-level coverage (the CI → Coverage tab, `/coverage`) comes from `fetch_timing.jl`,
which besides each commit's Codecov and Coveralls totals (`coverage`) fetches Codecov's
report of the newest master commits of the last 180 days, for up to a minute per run, into
`coverage_reports` and `coverage_files` (lines and hits per file). A report is fetched
again when Codecov's total for the commit moves, since Codecov merges the Linux, Windows
and macOS uploads as they arrive (`sessions`); a report with fewer of them than usual is
partial, and its totals can move as more arrive. The tab fades reports with fewer than three
and labels them in its charts and By commit table. `api/coverage/files` serves the totals per top-level directory over
time and every file of the latest report with every upload merged (as many as any report
of the week before) against the latest one at least `days` older, preferring one that
merged as many uploads. The tab links each file to Codecov for
line-by-line detail, and draws the same files as a sunburst beside the charts: zooming in on
a directory sets the table's filter (`vq`), which is all the state it keeps. Hovering a chart or
a row of the By commit table marks that report on the charts and the row, and draws it in the
sunburst, from `api/coverage/commit/<sha>`. With nothing hovered the charts mark the report
the sunburst and the table show.

The package search (`/package-search`) finds registered packages by what they do. It is being
tried out and will move to a domain of its own, so it is `noindex` and the
other pages do not link to it: keep it out of the navigation until then. `llms.txt` has its API, for
agents. `fetch_readmes.jl` keeps its tables
(`pkg_info`, `pkg_readmes`, `pkg_vectors`, `pkg_fts`), from the registry, GitHub and
JuliaRegistries/GeneralMetadata.jl (the registration dates); its header says when a package
is looked up again. `src/search.jl` prepares the text, embeds it and ranks: a keyword score
(FTS5's BM25) and a concept score (averaged word embeddings) are combined into `match`,
so that either alone can make a good one. What others say about a package adds to it, since
packages rarely describe themselves in the words of somebody looking for one: the sentences of other
READMEs that name it (`pkg_mentions`, collected daily), and Stack Overflow questions like the
query whose answers name it (`pkg_questions` and `pkg_answers`, fetched weekly; CC BY-SA, so the
start page has a small credit; the API gives the question behind a result, the page does not). `rank` adds a lift for popular packages, and puts
a package that General marks as deprecated just after its alternative when both match. A
descriptive name must not outrank a package that is not named after what it does, so names
are left out of the embeddings and weigh no more than the description. A word or phrase in double
quotes only filters the ranked packages, to those whose own text has it as it is spelt. `api/search` serves it uncached. The embeddings are
in `data/search-model/`, which the image build makes; run `tools/search_model.jl` once for a
checkout, without which only words match. After changing the text preparation or the model,
raise `INDEX_VERSION`. `tools/eval_search.jl` scores the ranking on queries with known good
answers: run it before and after a change, and add any query that comes out wrong. READMEs
are untrusted, so the page sanitizes them (DOMPurify) before showing one. In its plot, match
is the vertical axis so that a popular but poor match never stands out, and new
packages are orange.

Runtime benchmarks (the Benchmarks → Runtime tab, `/runtime`) come from `fetch_runtime.jl`, which
records the artifacts of the `Runtime benchmarks` job (JuliaCI/julia-ci-benchmarks on the macOS aarch64 agent;
the header of `fetch_runtime.jl` says which builds and what each row keeps):
one `rtb_jobs` row per job and one `rtb_results` row per benchmark, reduced over the job's
blocks (each block its own process). A benchmark is judged on `metric`: `cycles` of the
calling thread, `instructions` for the inference benchmarks, or `time` for work that leaves
it. `value` is the minimum over blocks of each block's 5th percentile over samples of that
metric (cycles or ns; for instructions the minimum), what `compare.jl` judges (the
backfill's bundle has no samples, so its rows keep each block's minimum), and
`value_max` the largest of those block values; `instructions` (retired, per call) are exact from process to process, so a
change there means the code or the work changed, whether or not it costs time.
`api/runtime/summary` serves them per benchmark as arrays aligned with `builds`:

```text
{ "categories": ["scalar", ...], "series_keys": ["value", "value_max", "instructions", "min_ns", "allocs", "bytes"],
  "benchmarks": [ { "name": "simd/sum_f64_simd", "category", "metric", "ops" }, ... ],
  "builds": [ { "build", "job_id", "commit", "date", "version", "llvm", "state", "message", ...,
                "failed": { "<name>": "error" } }, ... ],
  "series": { "<name>": { "value": [...], "value_max": [...], ... } }, ... }
```

Older master commits come from a backfill measured on manyjulias builds on another
machine (`db/import_runtime.jl`; the `source` parameter of `runtime/summary` picks one).
Broken backfilled commits are listed in `BACKFILL_SKIP` in `fetch_runtime.jl`, which the
import skips and the fetcher deletes. Benchmarks dropped from the suite because their
numbers follow something other than the commit (`dispatch/deprecated_call`, which follows
the code layout) are listed in `RETIRED_BENCHMARKS`: the fetcher leaves them out of new
jobs and pull request comparisons and deletes their rows once (raw_rtb keeps them).
The run page, `/runtime-run`, reads a job's artifacts from Buildkite live, so the API
server needs the Buildkite token.
The `Runtime benchmarks src` job of the daily schedule measures the build with its
dependencies, LLVM included, built from source (`USE_BINARYBUILDER=0`); its rows have
kind `src`, which `api/runtime/summary` leaves out (the weekly references are under
`releases`, `lts` and `branch_nightly`). Like `TTFX src` it also runs on labelled
pull requests; `rtb_prs` keeps those as the `src` variant, like `ttfx_prs`.

`min_ns / ops` is the time per work item. On julia-pr the job compares the head with the
master build of the merge-base and uploads `compare.json`; `rtb_prs` keeps the latest one
of each open pull request (current state only, like `ttfx_prs`), and `api/runtime/prs`
ranks them by the geometric mean of every benchmark's ratio, with every benchmark's change
under `changes`. The tab's table switches between the benchmarks and those pull requests;
hovering one projects it onto the charts, and Show (`rp=<number>`) adds its change of every
benchmark to the benchmarks table. The open pull requests come
from the list `fetch_ttfx.jl` keeps in `meta`, so this fetcher spends no GitHub requests
unless that list is older than six hours.

Hand-written notes on julia-ci builds where the benchmark machine or the suite changed live
in `data/runtime_annotations.json` (`{ "schema_version": 1, "annotations": [...] }`), served
like the others from `api/notes/runtime_annotations`: each names a julia-ci `build` plus a
short `label` and a fuller `description`, with an optional `kind` (`runner` or `driver`, as
for TTFX), `url`, and `categories` or `benchmarks` to limit it to those (every chart when
left out). The tab draws a dashed line at that build and shows the note in the build's
popup. It also draws one, unlabelled in the file, wherever the measured julia's LLVM
version changes, since that moves many benchmarks at once.

`tools/fake_runtime_data.jl` writes a database of synthetic history around the values of a
real `results.json` (with an LLVM bump, a regression that is fixed, a GC improvement, a
compiler slowdown, failing benchmarks, an annotated runner change and four open pull
requests), through the fetcher's own row functions, for previewing the tab with
`db/serve.jl --notes`; its header has the commands.

## Previewing and deploying

A push to main deploys (the `paths` of `.github/workflows/deploy.yml`;
`infra/terraform/files/ci-timing-deploy` says what happens on the host). So check
a site change locally before pushing it:

- Over the weekly database snapshot: `julia --project db/serve.jl --db
  ci-timing.sqlite --site .` (its header has the options).
- Over live data (rows newer than the snapshot, open pull requests): serve the
  working tree with a small static server that forwards `/api/` and `/data/` to
  `https://perf.julialang.org`. The pages fetch the relative `api/` path, so
  they need no change. This only covers front-end changes.

Check the phone layout too, by loading the page in an iframe about 390 px wide.

CI (`.github/workflows/ci.yml`) runs on every pull request and push, and the
deploy runs it first, so a push that fails it does not deploy (a manual deploy
can skip it). Run the same checks locally before pushing:
`julia --project test/runtests.jl` (every API route over the precompile
fixture, the export, the fetchers loading, the Datasette metadata against the
schema) and `node tools/check-site.mjs` (scripts parse, inline handlers and
`?tab=` links resolve, local files exist). A new API route needs an example
request in `other_targets` in `src/api.jl`, or the tests fail.

The image serves the scripts under `assets/` minified, with source maps beside
them (the first stage of the `Dockerfile`); a local preview serves them as they
are. The minifier keeps every name, since the pages' `onclick` attributes call
the scripts' functions by name.

**The deploy ships only the image.** The host scripts, units, `host.env` and
Caddyfile under `infra/terraform/files/` reach the machine only through
cloud-init, when Terraform creates the instance. After merging a change to one,
someone with AWS access to the ci-timing account (Ian) has to put it on the host
by hand (recipe in `infra/terraform/README.md`), then restart what reads it; for
the API's files, run the deploy workflow again. Say in the pull request that this
step is needed. Until it is done the feature fails only in production: #82's run
page returned 503 until its `ci-timing-run-api` change was applied by hand.

## Analysis helpers (`analysis/`)

All scripts activate the repo's `Project.toml` automatically. Run
from the repo root with the bundled juliaup (`julia +nightly` is
fine).

### `BenchHistory.jl`

Library module. Import with:

```julia
# in `julia --project`, from the repository root
include("analysis/BenchHistory.jl"); using .BenchHistory
```

Useful exports:

- `load_group(name)` — read one gzipped JSON file into a `JSON3` view.
- `all_groups()` — list groups with on-disk data.
- `all_benches([groups]; stat=:minimum)` — channel of
  `(group, bench, raw_series)` tuples across the corpus.
- `clean_times(v)` — drop `nothing`/0 entries, return `Vector{Float64}`.
- `recent_minimum(v; n=10)` — minimum of the last `n` valid samples.
  It hides a step up in the last few samples.
- `recent_level(v; n=20, step=0.2)`: median of the valid samples since the
  last step of more than `step` (20%) among the last `n`, so a recent
  regression shows. `find_family_outliers` ranks by it.
- `noise_pct(v; n=20)` — median |Δlog| over recent samples, in percent.
  A practical "is this benchmark stable enough to trust?" signal.
- `family_key(name)` — strip type tokens (`Int64`, `Float32`, ...) and
  long integer literals so that variants of the same benchmark map
  to the same key.
- `find_family_outliers(; ratio=5, min_time_ns=100, ...)` — return
  variants whose `recent_level` is `ratio`× the median of their family.
  This is the main hook for finding suspicious type specializations.

### `find_outliers.jl`

CLI wrapper around `find_family_outliers`. Examples:

```sh
julia analysis/find_outliers.jl
julia analysis/find_outliers.jl --ratio 10 --min-ns 500
julia analysis/find_outliers.jl --groups array,union,scalar --limit 100
```

### `top_slow.jl`

Slowest benchmarks per group, after dropping BigInt/BigFloat (they
dominate by GMP cost, not codegen):

```sh
julia analysis/top_slow.jl array         # top 25 in `array`
julia analysis/top_slow.jl array 50      # top 50
julia analysis/top_slow.jl --all 10      # top 10 in every group
```

### `show_history.jl`

Dump the time series for a benchmark with commit hashes, annotating
step changes >10% so a regression can be bisected:

```sh
julia analysis/show_history.jl array "sub2ind"
julia analysis/show_history.jl tuple "longtuple"
julia analysis/show_history.jl array "sumlinear_view" mean
```

## Dashboard inspector (`tools/inspect-bench.mjs`)

Node CLI that reproduces what the website's bench chart computes
(including the time range, with `--days`),
using the same shared module (`assets/bench-core.js`) that the
browser loads. Use it when you want to diagnose a discrepancy
between the group geomean line and the individual benchmark lines
on the live dashboard without opening a browser.

```sh
node tools/inspect-bench.mjs                  # sparse, minimum, all dates
node tools/inspect-bench.mjs sparse mean
node tools/inspect-bench.mjs array minimum --days 14   # the site's default range
```

It prints:

1. The group geomean series in the range in ns and as `%` from
   baseline (the first point in the range). Like the chart's group and
   "Overall" lines it is chain-linked: each step is the geomean of the
   benchmarks' ratios to their previous sample, so a benchmark missing
   on some dates, or added or removed, does not make the line jump. The
   ns value is the first date's geomean carried forward by those steps.
2. A table of per-benchmark `%` from baseline at the three most
   recent dates, sorted by `|last %|` — i.e. the benchmarks moving
   the chart most. Benchmarks with an entry in
   `data/methodology_changes.json` are flagged; like the chart, the CLI
   does not cut their series at the change (the chart only fades the
   older points), so their `%` can be huge over a long range.
3. A spread summary (`min / p25 / median / p75 / max`) of the
   per-benchmark `%` at each recent date, alongside the geomean
   line's `%`. If those columns disagree, the geomean line is not
   representing the visible benchmarks.

The shared logic (the methodology-change registry, series construction,
baselining) lives in `assets/bench-core.js` so the CLI and the
browser stay in sync; do not duplicate that math elsewhere.

## Suggested workflow for finding optimization candidates

1. `find_outliers.jl` to surface variants that are dramatically
   slower than their siblings (often a missed specialization).
2. `top_slow.jl <group>` for absolute outliers within a group.
3. `show_history.jl <group> <name>` to confirm the slowness is
   stable and to spot the commit where a regression entered.
4. Reproduce locally with `BenchmarkTools.@btime` against the same
   commit (or `julia +nightly`) before writing a fix.
5. Record findings in the JuliaLang/julia issue or PR that acts on them.

## These scripts are not finished

They are deliberately small. Improvements that would help future
agents include:

- A "regression detector" that walks each series with changepoint
  detection and reports the most recent step.
- Cross-version comparison (the benchmark data is master only; a
  release series would let us compare nightly vs release on the
  same benchmark).
- Correlating regressions with the commits in each report's range.
  `api/commit/<ref>` and `bench_reports.baseline_commit_sha` give the
  range; the `commits` table (subjects, authors, PR numbers) has master's
  commits from `fetch_github.jl`.
- Filtering by inferred noise floor (`noise_pct`) so we don't chase
  benchmarks that bounce ±20% run to run.

If you extend the scripts, keep them dependency-light (just what is
already in `Project.toml`) and runnable as standalone CLIs. Update
this file with whatever new entry points you add.

## When invoked by an automation

- Read data with the helpers in `BenchHistory.jl`; do not parse
  the JSON yourself.
- Always drop `nothing`/0 before computing statistics.
- Don't extrapolate from a single sample; use `recent_level` or
  `recent_minimum` over at least the last 5–10 points.
- Cross-check any candidate against `show_history.jl` before
  claiming a regression — many "outliers" are simply noisy
  benchmarks, not real regressions.
