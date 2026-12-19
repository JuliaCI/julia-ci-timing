-- Schema for the julia-ci-timing database. Source of truth for the tables
-- described in docs/database-migration.md; Store.jl applies it on open.
--
-- Conventions
--   * Instants are ISO 8601 UTC TEXT with a trailing Z, at the source's
--     precision (seconds, or minutes for legacy timing/TTFX rows, stored as
--     :00Z). Columns named *_at. Days (YYYY-MM-DD) are named date.
--   * Durations are REAL seconds (*_s); benchmark times are REAL nanoseconds
--     (*_ns): BenchmarkTools estimates are Float64 and the legacy data has
--     fractional values.
--   * Every fact table carries change_seq, a monotonic integer taken from
--     meta.change_seq. Store.transaction advances it only when a commit
--     changed a row (and records it per source under change_seq:<source>),
--     so "change_seq > N" is a reliable incremental cursor and the API's
--     ETags hold still across runs that fetched nothing new.
--   * Legacy rows imported from the committed data/ files leave upstream
--     identifiers (job UUIDs, full SHAs, timestamps) NULL rather than
--     fabricating them.

PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
INSERT OR IGNORE INTO meta VALUES ('schema_version', '1');
INSERT OR IGNORE INTO meta VALUES ('change_seq', '0');

-- One row per fetcher invocation; the freshness signal for /healthz and alerts.
CREATE TABLE IF NOT EXISTS source_runs (
    id           INTEGER PRIMARY KEY,
    source       TEXT NOT NULL,
    started_at   TEXT NOT NULL,
    finished_at  TEXT,
    ok           INTEGER,
    rows_written INTEGER,
    error        TEXT
);
CREATE INDEX IF NOT EXISTS source_runs_source ON source_runs (source, started_at);

-- Commits on master, from GitHub's commits listing (fetch_github.jl). author is
-- the GitHub login, or the git name without a linked account. pr_number is
-- parsed from the subject's trailing "(#NNNN)" and may be NULL.
CREATE TABLE IF NOT EXISTS commits (
    sha          TEXT PRIMARY KEY CHECK (length(sha) = 40),
    author       TEXT,
    authored_at  TEXT,
    committed_at TEXT,
    subject      TEXT,
    pr_number    INTEGER
);
CREATE INDEX IF NOT EXISTS commits_committed ON commits (committed_at);

-- ---------------------------------------------------------------- timing --

CREATE TABLE IF NOT EXISTS builds (
    id            INTEGER PRIMARY KEY,
    pipeline      TEXT NOT NULL,
    number        INTEGER NOT NULL,
    commit_prefix TEXT NOT NULL,            -- 8 chars, what the legacy data has
    commit_sha    TEXT,                     -- 40 chars once fetched from the API
    branch        TEXT,
    state         TEXT,
    source        TEXT,                     -- webhook | schedule | api | ui
    blocked       INTEGER,
    pull_request  INTEGER,
    author        TEXT NOT NULL DEFAULT '',
    message       TEXT NOT NULL DEFAULT '', -- first line, <= 80 chars, as today
    created_at    TEXT NOT NULL,
    scheduled_at  TEXT,
    started_at    TEXT,
    finished_at   TEXT,
    web_url       TEXT,
    change_seq    INTEGER NOT NULL,
    UNIQUE (pipeline, number)
);
CREATE INDEX IF NOT EXISTS builds_created ON builds (created_at);
CREATE INDEX IF NOT EXISTS builds_commit ON builds (commit_prefix);
CREATE INDEX IF NOT EXISTS builds_seq ON builds (change_seq);

-- Buildkite step names carry emoji and drift; classify once at ingest.
CREATE TABLE IF NOT EXISTS job_kinds (
    id      INTEGER PRIMARY KEY,
    name    TEXT NOT NULL UNIQUE,
    kind    TEXT,                            -- build | test | coverage | docs | upload | pipeline | special
    os      TEXT,
    triplet TEXT,
    flags   TEXT                             -- comma separated: assert, rr, gcoff, profiling, ...
);

CREATE TABLE IF NOT EXISTS jobs (
    id                   INTEGER PRIMARY KEY,
    build_id             INTEGER NOT NULL REFERENCES builds (id),
    name                 TEXT NOT NULL,
    retry                INTEGER NOT NULL DEFAULT 0, -- legacy per-name ordinal within the build
    job_uuid             TEXT UNIQUE,                -- NULL on imported rows
    step_key             TEXT,
    kind_id              INTEGER REFERENCES job_kinds (id),
    agent_hostname       TEXT NOT NULL DEFAULT '',
    agent_name           TEXT,
    queue                TEXT,
    state                TEXT NOT NULL,
    exit_status          INTEGER,
    soft_failed          INTEGER,
    retried              INTEGER,
    retries_count        INTEGER,
    retry_type           TEXT,
    parallel_group_index INTEGER,
    duration_s           REAL NOT NULL,              -- finished - started; the only timing legacy rows have
    created_at           TEXT,
    scheduled_at         TEXT,
    runnable_at          TEXT,
    started_at           TEXT,
    finished_at          TEXT,
    web_url              TEXT,
    change_seq           INTEGER NOT NULL,
    UNIQUE (build_id, name, retry)
);
CREATE INDEX IF NOT EXISTS jobs_name ON jobs (name, build_id);
CREATE INDEX IF NOT EXISTS jobs_seq ON jobs (change_seq);

-- Buildkite only retains a window of builds, so keep what it said.
CREATE TABLE IF NOT EXISTS raw_builds (
    pipeline   TEXT NOT NULL,
    number     INTEGER NOT NULL,
    fetched_at TEXT NOT NULL,
    json_zst   BLOB NOT NULL,
    PRIMARY KEY (pipeline, number)
);

-- Provider timestamps are kept verbatim: the two providers format them
-- differently and the legacy export copies them through.
CREATE TABLE IF NOT EXISTS coverage (
    commit_sha  TEXT PRIMARY KEY,
    measured_at TEXT,
    codecov     REAL,
    coveralls   REAL,
    change_seq  INTEGER NOT NULL
);

-- Codecov's report of a master commit, file by file. The report's totals are
-- kept as fetched: Codecov updates a commit's total as each platform's upload
-- is processed, so a commit whose coverage.codecov has moved since is fetched
-- again. sessions is the number of uploads the report merges.
CREATE TABLE IF NOT EXISTS coverage_reports (
    commit_sha TEXT PRIMARY KEY,
    fetched_at TEXT NOT NULL,
    coverage   REAL,
    files      INTEGER NOT NULL,
    lines      INTEGER NOT NULL,
    hits       INTEGER NOT NULL,
    sessions   INTEGER,
    change_seq INTEGER NOT NULL
);

-- Lines Codecov counts as code, and those run, per file
CREATE TABLE IF NOT EXISTS coverage_files (
    commit_sha TEXT NOT NULL REFERENCES coverage_reports (commit_sha),
    path       TEXT NOT NULL,
    lines      INTEGER NOT NULL,
    hits       INTEGER NOT NULL,
    PRIMARY KEY (commit_sha, path)
) WITHOUT ROWID;

-- ------------------------------------------------------------ benchmarks --

-- path is the directory under NanosoldierReports/benchmark, e.g. by_date/2026-09/13.
-- Daily reports are one per day; by_hash PR reports can share a day, hence
-- path rather than date is the identity.
CREATE TABLE IF NOT EXISTS bench_reports (
    id                     INTEGER PRIMARY KEY,
    path                   TEXT NOT NULL UNIQUE,
    kind                   TEXT NOT NULL DEFAULT 'daily',
    date                   TEXT NOT NULL,
    commit_sha             TEXT NOT NULL DEFAULT '',
    baseline_commit_sha    TEXT,
    baseline_date          TEXT,
    julia_version          TEXT,
    llvm                   TEXT,
    cpu                    TEXT,
    os                     TEXT,
    benchmarktools_version TEXT,
    nanosoldier_commit     TEXT,
    report_total           INTEGER,
    report_regressions     INTEGER,
    report_improvements    INTEGER,
    change_seq             INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS bench_reports_date ON bench_reports (kind, date);

CREATE TABLE IF NOT EXISTS bench_names (
    id   INTEGER PRIMARY KEY,
    grp  TEXT NOT NULL,
    name TEXT NOT NULL,
    UNIQUE (grp, name)
);

-- One row per (report, benchmark, statistic); only benchmarks that ran.
CREATE TABLE IF NOT EXISTS bench_results (
    report_id    INTEGER NOT NULL REFERENCES bench_reports (id),
    bench_id     INTEGER NOT NULL REFERENCES bench_names (id),
    stat         TEXT NOT NULL,              -- minimum | median | mean | std
    time_ns      REAL,
    gctime_ns    REAL,
    memory_bytes INTEGER,
    allocs       INTEGER,
    PRIMARY KEY (report_id, bench_id, stat)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS bench_results_bench ON bench_results (bench_id, stat, report_id);

-- Nanosoldier's own comparison against the baseline, from report.md.
CREATE TABLE IF NOT EXISTS bench_verdicts (
    report_id        INTEGER NOT NULL REFERENCES bench_reports (id),
    bench_id         INTEGER NOT NULL REFERENCES bench_names (id),
    time_ratio       REAL,
    time_tolerance   REAL,
    memory_ratio     REAL,
    memory_tolerance REAL,
    verdict          TEXT,                   -- regression | improvement | invariant
    PRIMARY KEY (report_id, bench_id)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS bench_errors (
    report_id INTEGER NOT NULL REFERENCES bench_reports (id),
    bench_id  INTEGER NOT NULL REFERENCES bench_names (id),
    error     TEXT,
    PRIMARY KEY (report_id, bench_id)
) WITHOUT ROWID;

-- Presence and summary per (report, group, statistic). A row means the
-- statistic's detail data was read for that group on that report; the
-- geomean/count are what benchmark_summary.json carries per group. The
-- other estimates get their own geomean over the benchmarks with a
-- positive value (added by Store's column migrations; NULL until a report
-- is parsed from its tarball).
CREATE TABLE IF NOT EXISTS bench_report_groups (
    report_id            INTEGER NOT NULL REFERENCES bench_reports (id),
    grp                  TEXT NOT NULL,
    stat                 TEXT NOT NULL,
    geomean_ns           REAL NOT NULL,
    count                INTEGER NOT NULL,
    gctime_geomean_ns    REAL,
    gctime_count         INTEGER,
    memory_geomean_bytes REAL,
    memory_count         INTEGER,
    allocs_geomean       REAL,
    allocs_count         INTEGER,
    PRIMARY KEY (report_id, grp, stat)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS bench_report_groups_grp ON bench_report_groups (grp, stat, report_id);

-- --------------------------------------------------------------- pkgeval --

CREATE TABLE IF NOT EXISTS pkgeval_reports (
    id            INTEGER PRIMARY KEY,
    path          TEXT NOT NULL UNIQUE,     -- by_date/2026-09/09
    kind          TEXT NOT NULL DEFAULT 'daily',
    date          TEXT NOT NULL,            -- db.json's own date field
    commit_sha    TEXT NOT NULL DEFAULT '', -- 8 chars in legacy rows
    julia_version TEXT NOT NULL DEFAULT '',
    total         INTEGER NOT NULL,
    ok            INTEGER NOT NULL,
    fail          INTEGER NOT NULL,
    crash         INTEGER NOT NULL,
    skip          INTEGER NOT NULL,
    kill          INTEGER NOT NULL,
    change_seq    INTEGER NOT NULL,
    -- From the farm's failure signatures; NULL on reports without them
    signatures_hard  INTEGER,                -- failures and crashes
    signatures_lines INTEGER,                -- how many of those have an error line
    logs_url         TEXT                    -- the farm's folder of package logs; NULL without one
);
CREATE INDEX IF NOT EXISTS pkgeval_reports_date ON pkgeval_reports (kind, date);

CREATE TABLE IF NOT EXISTS pkgeval_reasons (
    report_id INTEGER NOT NULL REFERENCES pkgeval_reports (id),
    status    TEXT NOT NULL,
    reason    TEXT NOT NULL DEFAULT '',
    count     INTEGER NOT NULL,
    PRIMARY KEY (report_id, status, reason)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS packages (
    id   INTEGER PRIMARY KEY,
    name TEXT NOT NULL UNIQUE
);

CREATE TABLE IF NOT EXISTS pkgeval_results (
    report_id  INTEGER NOT NULL REFERENCES pkgeval_reports (id),
    package_id INTEGER NOT NULL REFERENCES packages (id),
    version    TEXT,
    status     TEXT NOT NULL,
    reason     TEXT,
    duration_s REAL,
    error      TEXT,                        -- the failure's first error line, on farm reports
    -- On farm reports, the log when it is not <logs_url><name>.log: a file
    -- name in that folder or a full URL, or '' for no log
    log        TEXT,
    PRIMARY KEY (report_id, package_id)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS pkgeval_results_pkg ON pkgeval_results (package_id, report_id);

-- Failing packages of one farm report grouped by a shared error line, most
-- common first. The farm groups them; label is the first raw line it saw, and
-- key the normalized line it grouped by, which stays the same across days.
CREATE TABLE IF NOT EXISTS pkgeval_signatures (
    report_id INTEGER NOT NULL REFERENCES pkgeval_reports (id),
    rank      INTEGER NOT NULL,             -- 1 for the most common
    label     TEXT NOT NULL,
    key       TEXT NOT NULL,
    n         INTEGER NOT NULL,
    packages  TEXT NOT NULL,                -- JSON array of package names
    PRIMARY KEY (report_id, rank)
) WITHOUT ROWID;

-- ------------------------------------------------------------------ ttfx --

CREATE TABLE IF NOT EXISTS ttfx_jobs (
    job_uuid         TEXT PRIMARY KEY,
    pipeline         TEXT NOT NULL DEFAULT 'julia-ci',
    build            INTEGER NOT NULL,
    triplet          TEXT NOT NULL,
    kind             TEXT NOT NULL DEFAULT 'master', -- 'master', 'release' for the weekly run of the newest stable release, 'lts' for that of the LTS, 'branch_nightly' for that of the next release's branch nightly, 'release_branch' for the job of a release branch's own build, or 'opt' for the nightly optimized build
    state            TEXT NOT NULL,
    build_created_at TEXT NOT NULL,          -- seconds; minutes in rows written before 2026-10-13
    commit_sha       TEXT NOT NULL DEFAULT '',
    version          TEXT NOT NULL DEFAULT '',
    message          TEXT NOT NULL DEFAULT '',
    agent            TEXT NOT NULL DEFAULT '',
    cpu              TEXT NOT NULL DEFAULT '',
    snippets         TEXT NOT NULL DEFAULT '',
    blocks           INTEGER,
    n_tasks          INTEGER,
    n_metrics        INTEGER NOT NULL,       -- length of the legacy metric arrays; < length(METRICS) in fetch_ttfx.jl means "re-fetch me"
    selected_arm     TEXT,
    started_at       TEXT,
    finished_at      TEXT,
    web_url          TEXT,
    has_samples      INTEGER NOT NULL DEFAULT 0,
    change_seq       INTEGER NOT NULL,
    trace_state      TEXT,                   -- trace-compile.tar.gz: NULL not looked at yet, 'ok' parsed, 'none' not uploaded or expired
    manifest_state   TEXT                    -- manifests.tar.gz: the same
);
CREATE INDEX IF NOT EXISTS ttfx_jobs_build ON ttfx_jobs (build_created_at, build);

-- Materialized (not derived at export): legacy rows have only these minima
-- and their artifacts are gone.
CREATE TABLE IF NOT EXISTS ttfx_results (
    job_uuid   TEXT NOT NULL REFERENCES ttfx_jobs (job_uuid),
    task       TEXT NOT NULL,
    precompile REAL,
    load       REAL,
    run        REAL,
    warm       REAL,
    load_gcoff REAL,
    run_gcoff  REAL,
    warm_gcoff REAL,
    invalidated               INTEGER,       -- MethodInstances invalidated by the task script (load and run phases)
    invalidated_by_definition INTEGER,       -- of those, by a method definition
    invalidated_rejected      INTEGER,       -- of those, package-image code not reinstated on load
    load_stdlibs       REAL,                 -- load in a copy of the project with every stdlib added and loaded first
    precompile_stdlibs REAL,                 -- precompile of that copy, after the task's own
    run_stdlibs        REAL,                 -- run in that copy, after its load
    startup_load       REAL,                 -- from spawning the cold process to the end of its load: startup plus load
    -- Retired instructions and CPU cycles, the minimum over blocks: of every process of
    -- the precompile together, and of the task script's own thread over the load and run
    -- phases of one more, untimed, cold run. NULL for jobs before the driver read them.
    precompile_instructions INTEGER,
    load_instructions       INTEGER,
    run_instructions        INTEGER,
    precompile_cycles       INTEGER,
    load_cycles             INTEGER,
    run_cycles              INTEGER,
    -- The run alone in the later repeats, which load the packages again in a fresh
    -- process: the best run of repeats 2 and on, without the load that warm includes
    warm_run       REAL,
    warm_run_gcoff REAL,
    PRIMARY KEY (job_uuid, task)
) WITHOUT ROWID;

-- julia's own startup, timed before the tasks (startup.json): per arm, the minimum
-- over blocks of each block's median over many runs.
CREATE TABLE IF NOT EXISTS ttfx_startup (
    job_uuid     TEXT NOT NULL REFERENCES ttfx_jobs (job_uuid),
    arm          TEXT NOT NULL,
    startup      REAL,                       -- seconds from spawning `julia --startup-file=no -e ''` to its exit
    startup_repl REAL,                       -- seconds from spawning an interactive julia to its first `julia> ` prompt
    runs         INTEGER NOT NULL,           -- timed `-e ''` runs over the blocks
    error        TEXT,                       -- the first failure, of either
    -- The whole process's retired instructions and CPU cycles, reduced like the times:
    -- of one more `julia -e ''` per timed run, start to exit, and of the REPL runs up
    -- to their prompt. NULL for jobs before the driver read them.
    startup_instructions      INTEGER,
    startup_repl_instructions INTEGER,
    startup_cycles            INTEGER,
    startup_repl_cycles       INTEGER,
    PRIMARY KEY (job_uuid, arm)
) WITHOUT ROWID;

-- The causes behind invalidated: the top five of each kind per task and phase,
-- as the job's untimed invalidation run reported them.
CREATE TABLE IF NOT EXISTS ttfx_invalidation_causes (
    job_uuid TEXT NOT NULL REFERENCES ttfx_jobs (job_uuid),
    task     TEXT NOT NULL,
    phase    TEXT NOT NULL,                  -- 'load' or 'run'
    kind     TEXT NOT NULL,                  -- 'definition' (a new method) or 'rejected' (the root of package code dropped on load)
    rank     INTEGER NOT NULL,
    cause    TEXT NOT NULL,                  -- module and signature of the method
    n        INTEGER NOT NULL,               -- MethodInstances it invalidated
    PRIMARY KEY (job_uuid, task, phase, kind, rank)
) WITHOUT ROWID;

-- From the job's trace-compile.tar.gz (one --trace-compile --trace-compile-timing
-- run of each task script, untimed): per task, what it compiled and which of it
-- was compiled again because invalidation had dropped the earlier code.
CREATE TABLE IF NOT EXISTS ttfx_traces (
    job_uuid    TEXT NOT NULL REFERENCES ttfx_jobs (job_uuid),
    task        TEXT NOT NULL,
    statements  INTEGER NOT NULL,            -- precompile statements in the trace
    recompiled  INTEGER NOT NULL,            -- of those, marked "# recompile"
    recompile_s REAL NOT NULL,               -- their compile time, seconds
    PRIMARY KEY (job_uuid, task)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS ttfx_recompiles (
    job_uuid  TEXT NOT NULL REFERENCES ttfx_jobs (job_uuid),
    task      TEXT NOT NULL,
    seq       INTEGER NOT NULL,              -- order in the trace
    ms        REAL,                          -- compile time
    statement TEXT NOT NULL,                 -- the precompile(...) statement
    PRIMARY KEY (job_uuid, task, seq)
) WITHOUT ROWID;

-- From the job's manifests.tar.gz: the registered packages each task resolved, as
-- name => version. Most jobs resolve the same versions as the one before, so each
-- distinct set is kept once.
CREATE TABLE IF NOT EXISTS ttfx_package_sets (
    id       INTEGER PRIMARY KEY,
    packages TEXT NOT NULL UNIQUE            -- JSON object, keys sorted
);

CREATE TABLE IF NOT EXISTS ttfx_packages (
    job_uuid TEXT NOT NULL REFERENCES ttfx_jobs (job_uuid),
    task     TEXT NOT NULL,
    set_id   INTEGER NOT NULL REFERENCES ttfx_package_sets (id),
    PRIMARY KEY (job_uuid, task)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS ttfx_failures (
    job_uuid TEXT NOT NULL REFERENCES ttfx_jobs (job_uuid),
    task     TEXT NOT NULL,
    error    TEXT NOT NULL,
    PRIMARY KEY (job_uuid, task)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS ttfx_arms (
    job_uuid   TEXT NOT NULL REFERENCES ttfx_jobs (job_uuid),
    arm        TEXT NOT NULL,
    commit_sha TEXT,
    version    TEXT,
    PRIMARY KEY (job_uuid, arm)
) WITHOUT ROWID;

-- One row per record in results.json, in file order (seq), so minima,
-- medians and the first reported error can all be recomputed.
CREATE TABLE IF NOT EXISTS ttfx_samples (
    job_uuid      TEXT NOT NULL REFERENCES ttfx_jobs (job_uuid),
    seq           INTEGER NOT NULL,
    task          TEXT NOT NULL,
    arm           TEXT NOT NULL,
    block         INTEGER,
    status        TEXT,
    error         TEXT,
    error_gcoff   TEXT,
    precompile_s  REAL,
    load_s        TEXT,                      -- JSON arrays of seconds
    run_s         TEXT,
    total_s       TEXT,
    load_gcoff_s  TEXT,
    run_gcoff_s   TEXT,
    total_gcoff_s TEXT,
    error_stdlibs        TEXT,
    precompile_stdlibs_s REAL,
    load_stdlibs_s       TEXT,
    run_stdlibs_s        TEXT,
    preload_s            TEXT,               -- per repeat, from spawning the process to the script's first marker
    precompile_instructions INTEGER,         -- of every process of the precompile (precompile_counters)
    precompile_cycles       INTEGER,
    load_instructions       INTEGER,         -- of the script's thread over the phase, in the untimed counter run
    load_cycles             INTEGER,
    run_instructions        INTEGER,
    run_cycles              INTEGER,
    error_counters          TEXT,            -- why the counter run has no values
    PRIMARY KEY (job_uuid, seq)
) WITHOUT ROWID;

-- The latest finished TTFX comparison (head against the master build of the
-- merge-base) of every open julia pull request that has one, per variant of
-- the job. Current state only: a run replaces a row when a newer job of its
-- variant finishes and deletes the pull request's rows once it is closed.
CREATE TABLE IF NOT EXISTS ttfx_prs (
    pr_number        INTEGER NOT NULL,
    variant          TEXT NOT NULL DEFAULT '',   -- the job's qualifier: '' for the regular job, 'src' for `TTFX src` (built with USE_BINARYBUILDER=0), 'opt', ...
    title            TEXT NOT NULL DEFAULT '',
    author           TEXT NOT NULL DEFAULT '',
    draft            INTEGER NOT NULL DEFAULT 0,
    pr_head_sha      TEXT NOT NULL DEFAULT '',   -- the pull request's head now; the job may be older
    head_ref         TEXT NOT NULL DEFAULT '',   -- its branch, '' when it is not in JuliaLang/julia
    base_ref         TEXT NOT NULL DEFAULT '',   -- the branch it targets; not master when it is stacked on another pull request
    build            INTEGER NOT NULL,           -- julia-pr build number
    job_uuid         TEXT NOT NULL,
    job_state        TEXT NOT NULL,
    build_created_at TEXT NOT NULL,
    finished_at      TEXT,
    web_url          TEXT,
    head_commit      TEXT NOT NULL DEFAULT '',
    head_version     TEXT NOT NULL DEFAULT '',
    base_commit      TEXT NOT NULL DEFAULT '',
    base_version     TEXT NOT NULL DEFAULT '',
    blocks           INTEGER,
    n_tasks          INTEGER,
    verdict          TEXT NOT NULL,              -- improvement, regression or same, as the job judged it
    n_improvements   INTEGER NOT NULL,
    n_regressions    INTEGER NOT NULL,
    suite            TEXT NOT NULL,              -- JSON: metric => {geomeans (head/base per block), verdict, n_tasks}; startup and startup_repl are the julia/startup row's, with base and head seconds per block
    tasks            TEXT NOT NULL,              -- JSON: the tasks with an improvement or regression, and their notes
    change_seq       INTEGER NOT NULL,
    ci_commit        TEXT,                       -- the head the CI columns were looked up for
    ci_build         INTEGER,                    -- newest julia-pr build of ci_commit, NULL if none
    ci_state         TEXT,                       -- its Buildkite state, or 'none' when the commit has no build
    ci_url           TEXT,
    counts           TEXT,                       -- JSON: invalidations and recompiled methods per arm; NULL until fetched
    PRIMARY KEY (pr_number, variant)
);

-- Buildkite artifacts expire; keep the pair we parsed.
CREATE TABLE IF NOT EXISTS raw_ttfx (
    job_uuid    TEXT PRIMARY KEY REFERENCES ttfx_jobs (job_uuid),
    fetched_at  TEXT NOT NULL,
    results_zst BLOB,
    meta_zst    BLOB,
    startup_zst BLOB
);

-- ----------------------------------------------------------------- sizes --
-- Sizes of the unpacked binary distribution of master commits, as
-- tools/measure_sizes.jl measures them. Source 'ci' is the tarball the
-- julia-ci build uploaded to the nightlies bucket, measured by fetch_sizes.jl
-- while the bucket still has it (about 60 days). Source 'manyjulias' is a
-- rebuild from the manyjulias store, imported once by db/import_sizes.jl to
-- seed the history back to 2020. Source 'pr' is the latest julia-pr build of
-- an open pull request (size_prs). Source 'release' is the official tarball of
-- every stable release since 1.10, as a reference. Compare within a source: those rebuilds have
-- three CPU targets where CI has had four since March 2024 (the code and DWARF
-- of sys.so and the pkgimages are about a fifth smaller), and lack share/doc
-- and share/man.

CREATE TABLE IF NOT EXISTS size_builds (
    id          INTEGER PRIMARY KEY,
    source      TEXT NOT NULL,              -- ci | manyjulias | pr | release
    triplet     TEXT NOT NULL,              -- x86_64-linux-gnu
    commit_sha  TEXT NOT NULL,
    merged_at   TEXT NOT NULL,              -- ci: the build's created_at; manyjulias: the committer date; release: the tag's publication
    version     TEXT NOT NULL DEFAULT '',   -- the distribution's JULIA_VERSION_STRING
    build       INTEGER,                    -- the julia-ci build (ci only)
    message     TEXT NOT NULL DEFAULT '',   -- the commit's subject
    measured_at TEXT NOT NULL,
    change_seq  INTEGER NOT NULL,
    UNIQUE (source, triplet, commit_sha)
);
CREATE INDEX IF NOT EXISTS size_builds_merged ON size_builds (source, triplet, merged_at);
CREATE INDEX IF NOT EXISTS size_builds_commit ON size_builds (commit_sha);

-- Bytes, except the counts `files` and `pkgimg.count`. See measure() in
-- tools/measure_sizes.jl for what each metric covers.
CREATE TABLE IF NOT EXISTS size_metrics (
    size_build_id INTEGER NOT NULL REFERENCES size_builds (id),
    metric        TEXT NOT NULL,
    value         INTEGER NOT NULL,
    PRIMARY KEY (size_build_id, metric)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS size_metrics_metric ON size_metrics (metric, size_build_id);

-- Every file of at least 1 MiB, for telling which files a jump came from.
CREATE TABLE IF NOT EXISTS size_files (
    size_build_id INTEGER NOT NULL REFERENCES size_builds (id),
    path          TEXT NOT NULL,
    bytes         INTEGER NOT NULL,
    PRIMARY KEY (size_build_id, path)
) WITHOUT ROWID;

-- The latest measured julia-pr build of every open pull request that has one
-- (its measurement is the size_builds row of source 'pr' and its head_commit),
-- and its merge-base with master, compared with once that is measured as a
-- master commit (source 'ci'). Current state only, like ttfx_prs:
-- a newer build replaces the row and a closed pull request's row goes.
CREATE TABLE IF NOT EXISTS size_prs (
    pr_number        INTEGER PRIMARY KEY,
    title            TEXT NOT NULL DEFAULT '',
    author           TEXT NOT NULL DEFAULT '',
    draft            INTEGER NOT NULL DEFAULT 0,
    base_ref         TEXT NOT NULL DEFAULT '',   -- the branch it targets
    build            INTEGER NOT NULL,           -- julia-pr build number
    build_created_at TEXT NOT NULL,
    web_url          TEXT,
    head_commit      TEXT NOT NULL,              -- the commit the build measured
    merge_base       TEXT NOT NULL DEFAULT '',   -- with master
    base_commit      TEXT,                       -- merge_base once it is measured (source ci), NULL until then
    change_seq       INTEGER NOT NULL,
    stack_base       TEXT                        -- merge-base with base_ref when that is not master, NULL otherwise
);

-- Every open pull request, as fetch_sizes.jl last listed them from GitHub (at
-- meta sizes:open_prs_at): only their builds are measured.
CREATE TABLE IF NOT EXISTS size_open_prs (
    pr_number INTEGER PRIMARY KEY,
    title     TEXT NOT NULL DEFAULT '',
    author    TEXT NOT NULL DEFAULT '',
    draft     INTEGER NOT NULL DEFAULT 0,
    base_ref  TEXT NOT NULL DEFAULT '',
    head_ref  TEXT NOT NULL DEFAULT ''   -- its branch, '' when it is not in JuliaLang/julia
);

-- -------------------------------------------------------------- sysimage --
-- How long the build jobs of julia-ci master builds spend making the system
-- image, stage by stage, from their logs (fetch_sysimage.jl). Seconds. The
-- stages the build prints a time for are as printed; compiler_output_s and
-- sysbase_output_s, which it prints nothing for, are the time from the
-- summary line before them to the link of the image, from Buildkite's line
-- timestamps. A log without the stage lines (expired, or a build that
-- printed something else) is kept as state 'unparsed' with NULL stages, so it
-- is not fetched again. A 'pending' row is a job listed from the Buildkite API
-- (the builds the jobs table has no UUIDs for) whose log is still to fetch.

CREATE TABLE IF NOT EXISTS sysimage_jobs (
    job_uuid              TEXT PRIMARY KEY,
    build                 INTEGER NOT NULL,   -- the julia-ci build
    commit_sha            TEXT NOT NULL,
    job_name              TEXT NOT NULL,      -- e.g. ":linux: build x86_64-linux-gnu"
    triplet               TEXT NOT NULL,      -- from the job's name, e.g. x86_64-linux-gnu
    agent                 TEXT,
    started_at            TEXT,
    finished_at           TEXT,
    state                 TEXT NOT NULL,      -- ok | unparsed | pending
    compiler_s            REAL,               -- Base_compiler.jl: "Base.Compiler ──"
    compiler_output_s     REAL,               -- from that line to the link of basecompiler
    base_s                REAL,               -- sysimg.jl: "Base ──" of the Sysimage built summary
    stdlibs_s             REAL,               -- "Stdlibs ──" of that summary
    sysbase_output_s      REAL,               -- from that summary to the link of sysbase
    precompile_s          REAL,               -- generate_precompile.jl: "Precompilation complete"
    precompile_statements INTEGER,            -- "Executed N precompile statements"
    sys_output_s          REAL,               -- "Output ──": emitting sys
    stdlib_pkgimages_s    REAL,               -- the stdlib pkgimages after the image
    stdlib_pkgimages      INTEGER,            -- how many that precompiled
    change_seq            INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS sysimage_jobs_started ON sysimage_jobs (started_at);

-- The time of each stdlib loaded into the image, where the log has it
CREATE TABLE IF NOT EXISTS sysimage_stdlibs (
    job_uuid TEXT NOT NULL REFERENCES sysimage_jobs (job_uuid),
    stdlib   TEXT NOT NULL,
    seconds  REAL NOT NULL,
    PRIMARY KEY (job_uuid, stdlib)
) WITHOUT ROWID;

-- ------------------------------------------------------------------ docs --
-- What the docs jobs of julia-ci master builds print about the manual
-- (fetch_docs.jl): `doctest` (the doctests, then the HTML manual, deployed)
-- and `pdf_docs_build` (the PDF manual). The stage seconds are from
-- Buildkite's line timestamps, each from its first line to the next stage's.
-- A log without any of it (expired, or a job that failed early) is kept as
-- state 'unparsed' with NULLs, so it is not fetched again.

CREATE TABLE IF NOT EXISTS docs_jobs (
    job_uuid         TEXT PRIMARY KEY,
    build            INTEGER NOT NULL,   -- the julia-ci build
    commit_sha       TEXT NOT NULL,
    job_name         TEXT NOT NULL,      -- doctest | pdf_docs_build
    agent            TEXT,
    job_state        TEXT NOT NULL,      -- the job's Buildkite state: passed | failed
    started_at       TEXT,
    finished_at      TEXT,
    state            TEXT NOT NULL,      -- ok | unparsed
    setup_s          REAL,               -- from running doc/make.jl to Documenter's first stage: installing and precompiling Documenter
    doctest_s        REAL,               -- the doctests (NULL in the PDF job, which skips them)
    document_s       REAL,               -- expanding the pages, cross-references, checks, indices
    render_s         REAL,               -- writing the HTML pages, or the LaTeX file
    deploy_s         REAL,               -- deploydocs: cloning docs.julialang.org and pushing the HTML
    latexmk_s        REAL,               -- compiling the PDF with latexmk
    missing_docs     INTEGER,            -- "N docstrings not included in the manual", from Nov 2026
    missing_set      INTEGER REFERENCES docs_missing_sets (id), -- the names of those
    search_index_kib REAL,               -- search_index.js, when over Documenter's 500 KiB warning limit
    output_kib       REAL,               -- the uploaded HTML tarball or PDF
    change_seq       INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS docs_jobs_started ON docs_jobs (started_at);

-- Each distinct list of missing docstrings once, newline-separated and sorted.
-- It only changes when someone documents a name or adds one, so jobs share it.
CREATE TABLE IF NOT EXISTS docs_missing_sets (
    id    INTEGER PRIMARY KEY,
    names TEXT NOT NULL UNIQUE,
    count INTEGER NOT NULL
);

-- The HTML pages over Documenter's 200 KiB warning limit, the only ones it
-- prints the size of
CREATE TABLE IF NOT EXISTS docs_pages (
    job_uuid TEXT NOT NULL REFERENCES docs_jobs (job_uuid),
    page     TEXT NOT NULL,      -- its source, e.g. manual/unicode-input.md
    kib      REAL NOT NULL,
    PRIMARY KEY (job_uuid, page)
) WITHOUT ROWID;

-- --------------------------------------------------------------- runtime --
-- The runtime benchmarks (JuliaCI/julia-ci-benchmarks) of julia-ci builds, from
-- the artifacts of the `Runtime benchmarks` job (fetch_runtime.jl). Each job
-- runs every benchmark in several blocks, each block its own process. A
-- benchmark is judged on `metric`: the cycles of the calling thread, or wall
-- time for work that leaves it. Instruction counts are exact from process to
-- process, so a change in them means the generated code or the work changed.
-- Rows of pipeline 'manyjulias' are master commits measured before CI ran the
-- job, from manyjulias builds on another machine; never compare them with the
-- julia-ci rows.

CREATE TABLE IF NOT EXISTS rtb_jobs (
    job_uuid         TEXT PRIMARY KEY,
    pipeline         TEXT NOT NULL DEFAULT 'julia-ci', -- or 'manyjulias': the backfill of master commits (db/import_runtime.jl), on another machine
    build            INTEGER NOT NULL,
    kind             TEXT NOT NULL DEFAULT 'master', -- 'master', 'release_branch' for a release branch's own build, or 'release', 'lts', 'branch_nightly' for the weekly runs of a published julia
    state            TEXT NOT NULL,                  -- the job's Buildkite state
    build_created_at TEXT NOT NULL,
    commit_sha       TEXT NOT NULL DEFAULT '',       -- the measured julia's commit, else the build's
    message          TEXT NOT NULL DEFAULT '',       -- the build's message, first line, cut at 80 characters
    version          TEXT NOT NULL DEFAULT '',       -- the measured julia's VERSION
    llvm             TEXT NOT NULL DEFAULT '',       -- its LLVM version
    cpu_target       TEXT NOT NULL DEFAULT '',
    agent            TEXT NOT NULL DEFAULT '',       -- the agent's hostname
    machine          TEXT NOT NULL DEFAULT '',       -- the CPU, e.g. Apple M4 Pro
    suite_commit     TEXT NOT NULL DEFAULT '',       -- julia-ci-benchmarks commit
    counters_backend TEXT NOT NULL DEFAULT '',       -- what recorded the counters: thread, kperf, or none
    blocks           INTEGER,                        -- blocks the job was set to run
    threads          INTEGER,                        -- threads of the parallel category
    n_benchmarks     INTEGER,                        -- benchmarks in its results
    n_failed         INTEGER,                        -- of those, with no block ok
    failures         TEXT,                           -- JSON: processes that failed, as results-meta.json lists them
    duration_s       REAL,                           -- the suite's own run time
    started_at       TEXT,
    finished_at      TEXT,
    web_url          TEXT,
    has_results      INTEGER NOT NULL DEFAULT 0,     -- 0 when the job uploaded no results.json
    change_seq       INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS rtb_jobs_build ON rtb_jobs (build_created_at, build);

-- One row per job and benchmark, reduced over the blocks that ran it. value is
-- the minimum over blocks of each block's 5th percentile over samples of the judged
-- metric (cycles, or ns for time; the minimum for instructions), value_max the
-- maximum of those block values (the backfill, pipeline manyjulias, has no samples
-- and keeps each block's minimum); the per-block values are kept in block order, as
-- JSON arrays.
CREATE TABLE IF NOT EXISTS rtb_results (
    job_uuid           TEXT NOT NULL REFERENCES rtb_jobs (job_uuid),
    name               TEXT NOT NULL,                -- category/benchmark, e.g. simd/sum_f64
    category           TEXT NOT NULL,
    metric             TEXT NOT NULL,                -- 'cycles', 'instructions' or 'time'
    status             TEXT NOT NULL,                -- 'ok' when any block ran, else 'error' or 'skipped'
    error              TEXT,                         -- the first error, also when other blocks ran
    blocks             INTEGER NOT NULL,             -- blocks that ran it
    value              REAL,                         -- cycles, instructions or ns
    value_max          REAL,
    instructions       REAL,                         -- minimum retired instructions per call, NULL without counters
    min_ns             REAL,                         -- minimum wall time per call
    median_ns          REAL,                         -- lowest per-block median wall time
    allocs             INTEGER,                      -- minimum allocations per call
    bytes              INTEGER,                      -- minimum bytes allocated per call
    ops                INTEGER,                      -- work items per call: min_ns / ops is the time per item
    tolerance          REAL,                         -- the benchmark's own tolerance, NULL for the default
    block_values       TEXT,                         -- JSON: value per block
    block_ns           TEXT,                         -- JSON: min_ns per block
    block_instructions TEXT,                         -- JSON: instructions per block
    PRIMARY KEY (job_uuid, name)
) WITHOUT ROWID;

-- The latest finished runtime benchmark comparison (head against the master
-- build of the merge-base, interleaved in one job) of every open julia pull
-- request that has one, per variant of the job. Current state only, like ttfx_prs.
CREATE TABLE IF NOT EXISTS rtb_prs (
    pr_number        INTEGER NOT NULL,
    variant          TEXT NOT NULL DEFAULT '',   -- '' for the regular job, 'src' for `Runtime benchmarks src` (USE_BINARYBUILDER=0), ...
    title            TEXT NOT NULL DEFAULT '',
    author           TEXT NOT NULL DEFAULT '',
    draft            INTEGER NOT NULL DEFAULT 0,
    pr_head_sha      TEXT NOT NULL DEFAULT '',   -- the pull request's head now; the job may be older
    base_ref         TEXT NOT NULL DEFAULT '',
    build            INTEGER NOT NULL,           -- julia-pr build number
    job_uuid         TEXT NOT NULL,
    job_state        TEXT NOT NULL,
    build_created_at TEXT NOT NULL,
    finished_at      TEXT,
    web_url          TEXT,
    head_commit      TEXT NOT NULL DEFAULT '',
    head_version     TEXT NOT NULL DEFAULT '',
    head_llvm        TEXT NOT NULL DEFAULT '',
    base_commit      TEXT NOT NULL DEFAULT '',
    base_version     TEXT NOT NULL DEFAULT '',
    base_llvm        TEXT NOT NULL DEFAULT '',
    blocks           INTEGER,
    verdict          TEXT NOT NULL,              -- regression (a benchmark's or a category's), improvement or same
    n_benchmarks     INTEGER NOT NULL,
    n_regressions    INTEGER NOT NULL,           -- benchmarks
    n_improvements   INTEGER NOT NULL,
    n_instr_changed  INTEGER NOT NULL,           -- benchmarks retiring a different number of instructions
    n_errors         INTEGER NOT NULL,           -- benchmarks that failed on either arm
    geomean          REAL,                       -- head/base over every benchmark
    categories       TEXT NOT NULL,              -- JSON: compare.json's categories
    benchmarks       TEXT NOT NULL,              -- JSON: compare.json's benchmarks
    errors           TEXT NOT NULL,              -- JSON: compare.json's errors and failures
    change_seq       INTEGER NOT NULL,
    PRIMARY KEY (pr_number, variant)
);

-- Buildkite artifacts expire; keep the pair we parsed.
CREATE TABLE IF NOT EXISTS raw_rtb (
    job_uuid    TEXT PRIMARY KEY REFERENCES rtb_jobs (job_uuid),
    fetched_at  TEXT NOT NULL,
    results_zst BLOB,
    meta_zst    BLOB
);

-- ------------------------------------------------------------- downloads --
-- Rollup rows from julialang-logs public_outputs, stored as published.
-- request_addrs counts distinct addresses within its own row only and must
-- not be summed across rows.

CREATE TABLE IF NOT EXISTS dl_resource_types (
    date            TEXT NOT NULL,
    resource_type   TEXT NOT NULL,
    status          INTEGER NOT NULL,
    client_type     TEXT NOT NULL DEFAULT '',
    request_addrs   INTEGER,
    request_count   INTEGER,
    cache_misses    INTEGER,
    body_bytes_sent INTEGER,
    request_time_s  REAL,
    PRIMARY KEY (date, resource_type, status, client_type)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS dl_julia_versions (
    date            TEXT NOT NULL,
    julia_version   TEXT NOT NULL,
    client_type     TEXT NOT NULL DEFAULT '',
    request_addrs   INTEGER,
    request_count   INTEGER,
    successes       INTEGER,
    cache_misses    INTEGER,
    body_bytes_sent INTEGER,
    request_time_s  REAL,
    PRIMARY KEY (date, julia_version, client_type)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS dl_julia_systems (
    date            TEXT NOT NULL,
    julia_system    TEXT NOT NULL,
    client_type     TEXT NOT NULL DEFAULT '',
    request_addrs   INTEGER,
    request_count   INTEGER,
    successes       INTEGER,
    cache_misses    INTEGER,
    body_bytes_sent INTEGER,
    request_time_s  REAL,
    PRIMARY KEY (date, julia_system, client_type)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS dl_client_types (
    date            TEXT NOT NULL,
    client_type     TEXT NOT NULL DEFAULT '',
    request_addrs   INTEGER,
    request_count   INTEGER,
    successes       INTEGER,
    cache_misses    INTEGER,
    body_bytes_sent INTEGER,
    request_time_s  REAL,
    PRIMARY KEY (date, client_type)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS dl_package_uuids (
    id   INTEGER PRIMARY KEY,
    uuid TEXT NOT NULL UNIQUE
);

-- Names for the uuids, from the General registry's Registry.toml on every
-- downloads run. A uuid missing here is not in General.
CREATE TABLE IF NOT EXISTS registry_packages (
    uuid TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    path TEXT
);
CREATE INDEX IF NOT EXISTS registry_packages_name ON registry_packages (name);

-- The package search (src/search.jl), kept by fetch_readmes.jl: every package of
-- General that is not a JLL, with what GitHub says about its repository.
CREATE TABLE IF NOT EXISTS pkg_info (
    id              INTEGER PRIMARY KEY,
    uuid            TEXT NOT NULL UNIQUE,
    name            TEXT NOT NULL,
    version         TEXT NOT NULL,           -- the latest registered one
    repo            TEXT NOT NULL,
    subdir          TEXT NOT NULL DEFAULT '',
    dependents      INTEGER NOT NULL DEFAULT 0, -- packages whose latest version depends on it directly
    downloads       REAL,                    -- user addresses a day, the mean over 30 days
    rising          TEXT,                    -- for a clear rise in downloads, its size and the weeks behind it, as JSON
    registered_at   TEXT,                    -- the day it entered General; 2018-08 to 2018-10 for those from before it
    released_at     TEXT,                    -- the day of its latest version
    description     TEXT,
    topics          TEXT,                    -- space separated
    stars           INTEGER,
    archived        INTEGER,
    deprecated      TEXT,                    -- for one marked so in General, the reason and the alternative it gives, as JSON
    pushed_at       TEXT,
    fetched_version TEXT,                    -- the version when GitHub was last asked
    fetched_at      TEXT
);
CREATE INDEX IF NOT EXISTS pkg_info_name ON pkg_info (name COLLATE NOCASE);

CREATE TABLE IF NOT EXISTS pkg_readmes (
    id         INTEGER PRIMARY KEY REFERENCES pkg_info (id),
    readme_zst BLOB NOT NULL
);

-- Word embeddings as signed bytes, one per dimension: of the name, description
-- and topics, and of the start of the README
CREATE TABLE IF NOT EXISTS pkg_vectors (
    id     INTEGER PRIMARY KEY REFERENCES pkg_info (id),
    about  BLOB NOT NULL,
    readme BLOB NOT NULL
);

-- The searched text, by pkg_info id as the rowid; readme is its prose alone
CREATE VIRTUAL TABLE IF NOT EXISTS pkg_fts USING fts5(name, description, topics, readme, tokenize = 'porter unicode61 remove_diacritics 2');

-- What the READMEs of other projects say where they name a package, by pkg_info id as the rowid
CREATE VIRTUAL TABLE IF NOT EXISTS pkg_mentions USING fts5(text, tokenize = 'porter unicode61 remove_diacritics 2');

-- The titles of Stack Overflow's Julia questions whose answers name a package (CC BY-SA). The
-- rowid is the question's id there: https://stackoverflow.com/q/<id>
CREATE VIRTUAL TABLE IF NOT EXISTS pkg_questions USING fts5(title, tokenize = 'porter unicode61 remove_diacritics 2');
CREATE TABLE IF NOT EXISTS pkg_answers (
    question_id INTEGER NOT NULL,
    package_id  INTEGER NOT NULL REFERENCES pkg_info (id),
    weight      REAL NOT NULL,               -- more for answers with votes and the accepted one
    PRIMARY KEY (question_id, package_id)
) WITHOUT ROWID;

-- ~20k rows/day after filtering to successful package requests; upstream
-- keeps 3 days, so this table is the only history there is.
CREATE TABLE IF NOT EXISTS dl_packages (
    date            TEXT NOT NULL,
    package_id      INTEGER NOT NULL REFERENCES dl_package_uuids (id),
    status          INTEGER NOT NULL,
    client_type     TEXT NOT NULL DEFAULT '',
    request_addrs   INTEGER,
    request_count   INTEGER,
    cache_misses    INTEGER,
    body_bytes_sent INTEGER,
    PRIMARY KEY (date, package_id, status, client_type)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS dl_packages_pkg ON dl_packages (package_id, date);

-- The series the site draws, materialized: for dates before the rollup
-- window these come from the legacy export and cannot be recomputed.
CREATE TABLE IF NOT EXISTS dl_series (
    date           TEXT PRIMARY KEY,
    total_requests INTEGER NOT NULL,
    user_requests  INTEGER NOT NULL,
    ci_requests    INTEGER NOT NULL,
    change_seq     INTEGER NOT NULL
);

-- kind = version (key = minor like "1.12") or stage (key = stable | rc |
-- beta | alpha | other); key '*' is the date's total.
CREATE TABLE IF NOT EXISTS dl_mix (
    date           TEXT NOT NULL,
    kind           TEXT NOT NULL,
    key            TEXT NOT NULL,
    total_requests INTEGER NOT NULL,
    user_requests  INTEGER NOT NULL,
    ci_requests    INTEGER NOT NULL,
    PRIMARY KEY (date, kind, key)
) WITHOUT ROWID;

-- published_at is UTC with a Z, except rows written before 2026-10-13.
CREATE TABLE IF NOT EXISTS julia_tags (
    tag          TEXT PRIMARY KEY,
    date         TEXT NOT NULL,
    published_at TEXT NOT NULL,
    url          TEXT NOT NULL,
    prerelease   INTEGER NOT NULL
);

-- ---------------------------------------------------------------- agents --

CREATE TABLE IF NOT EXISTS agent_snapshots (
    time TEXT PRIMARY KEY
);

CREATE TABLE IF NOT EXISTS agent_snapshot_members (
    time       TEXT NOT NULL REFERENCES agent_snapshots (time),
    agent_name TEXT NOT NULL,
    pipeline   TEXT,                         -- of the agent's job then, '' when idle, NULL before it was recorded
    PRIMARY KEY (time, agent_name)
) WITHOUT ROWID;

-- fold_key is the name without its ".N" slot suffix, the key the Workers
-- tab folds ephemeral per-job agents on. cluster_id is the Buildkite cluster's
-- ID, NULL for an agent not seen since it was first recorded.
CREATE TABLE IF NOT EXISTS agents (
    name         TEXT PRIMARY KEY,
    fold_key     TEXT NOT NULL,
    agent_id     TEXT,
    cluster_id   TEXT,
    hostname     TEXT NOT NULL DEFAULT '',
    queue        TEXT NOT NULL DEFAULT '',
    os           TEXT NOT NULL DEFAULT '',
    arch         TEXT NOT NULL DEFAULT '',
    version      TEXT NOT NULL DEFAULT '',
    meta_data    TEXT,                       -- JSON array of "key=value" tags
    state        TEXT NOT NULL DEFAULT '',
    connected_at TEXT,
    first_seen   TEXT,
    last_seen    TEXT,
    job_json     TEXT,                       -- {"name","pipeline","build","started_at"} or NULL
    change_seq   INTEGER NOT NULL
);

-- One row per script job of the julia-pr and julia-ci builds that could run
-- (it has a runnable_at), from fetch_agents.jl: the agent pool it asked for
-- (queue, os and arch of its agent query rules), its Buildkite priority, and
-- when it became runnable, started and finished. A job canceled while queued has no started_at and
-- finishes when it was canceled. Kept for POOL_JOB_RETAIN_DAYS; the Workers
-- tab draws each pool's backlog from it.
CREATE TABLE IF NOT EXISTS pool_jobs (
    job_uuid    TEXT PRIMARY KEY,
    pipeline    TEXT NOT NULL,
    build       INTEGER NOT NULL,
    name        TEXT NOT NULL,
    queue       TEXT NOT NULL DEFAULT '',
    os          TEXT NOT NULL DEFAULT '',
    arch        TEXT NOT NULL DEFAULT '',
    priority    INTEGER NOT NULL DEFAULT 0,   -- 1 high, 0 normal, -1 low
    pull_request INTEGER,                     -- the build's pull request (julia-pr)
    branch      TEXT,
    state       TEXT NOT NULL,
    runnable_at TEXT NOT NULL,
    started_at  TEXT,
    finished_at TEXT,
    change_seq  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS pool_jobs_runnable ON pool_jobs (runnable_at);

-- ---------------------------------------------------------------- github --

-- Every issue and pull request of JuliaLang/julia, from fetch_github.jl, as
-- GitHub's issues listing has it now (one row each, updated in place). kind is
-- issue or pr; a merged pull request has merged_at and a closed one closed_at.
-- labels is a comma separated list. The Activity tab draws how many were open
-- each day and how many were opened, closed and merged.
CREATE TABLE IF NOT EXISTS gh_items (
    number      INTEGER PRIMARY KEY,
    kind        TEXT NOT NULL,              -- issue | pr
    title       TEXT NOT NULL DEFAULT '',
    author      TEXT,
    labels      TEXT NOT NULL DEFAULT '',
    created_at  TEXT NOT NULL,
    closed_at   TEXT,
    merged_at   TEXT,
    gh_updated_at TEXT NOT NULL,            -- GitHub's updated_at, the fetch cursor
    change_seq  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS gh_items_updated ON gh_items (gh_updated_at);
