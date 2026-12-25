# The site's API: the shapes of db/Render.jl served on demand from the
# database, with a time window where the data is large, so the browser
# loads what it shows instead of the whole extract. db/serve.jl is the
# command line entry point.
#
# GET /api/ lists every route with its parameters, from the route table
# below that the router matches against.
#
# Every response but /api/status, /api/ready and /api/notes/<name> (the
# hand-maintained files, tagged by their content) carries an ETag from its
# source's change sequence (the last commit that changed that source's
# rows) and the build, so a browser's revalidation costs nothing until an
# ingest changes that source or a deploy changes what a route renders.
# Bodies are rendered once per (request, sequence) and kept gzipped and in
# zstd in a bounded cache. Requests take a query-only connection from a small
# pool, so a slow render (all of timing, a big benchmark group) does not
# hold up the rest.
#
# --site DIR and --data DIR serve the static site and the extracts too, for
# local development; on the host Caddy does that.

# Part of every ETag: the deployed commit (BUILD_COMMIT is written into the
# image by deploy.yml), or a hash of the renderer's, the search's and the
# router's source on a checkout, so a deploy that changes a route's shape is not answered
# from a browser's cache with 304 until that source's data happens to change.
# Read when the package loads, not when it is precompiled.
const BUILD_ID = Ref("")
function build_id()
    f = joinpath(dirname(@__DIR__), "BUILD_COMMIT")
    isfile(f) && return first(strip(read(f, String)), 12)
    return string(hash(read(joinpath(@__DIR__, "api.jl")), hash(read(joinpath(@__DIR__, "search.jl")), hash(read(joinpath(dirname(@__DIR__), "db", "Render.jl"))))); base=16)
end

const CACHE_MAX_ENTRIES = 256
const CACHE_MAX_BYTES = 128 * 1024 * 1024
const POOL_SIZE = 4
# The refresher's pass interval, how long it may go without finishing a pass
# before stale entries are rendered inline again, how recently an entry
# nobody asked for since its last render must have been served to be rendered
# again, and how long before midnight UTC the landing windows of the next day
# are rendered
const REFRESH_INTERVAL_S = 20
const REFRESH_HEALTHY_S = 120
const SEARCH_READ_INTERVAL_S = 60
const REFRESH_RECENT_S = 3600
const NEXT_DAY_AHEAD = Minute(15)
# How long a /healthz body is reused: it runs df and a few queries per source
const HEALTH_TTL_S = 10

function parse_args(args)
    opts = Dict{String,Any}("db" => Store.db_path(args), "host" => "127.0.0.1", "port" => 8002, "site" => nothing, "data" => nothing)
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--db"
            opts["db"] = args[i+1]; i += 2
        elseif a == "--host"
            opts["host"] = args[i+1]; i += 2
        elseif a == "--port"
            opts["port"] = parse(Int, args[i+1]); i += 2
        elseif a == "--site"
            opts["site"] = abspath(args[i+1]); i += 2
        elseif a == "--data"
            opts["data"] = abspath(args[i+1]); i += 2
        elseif a == "--notes"
            opts["notes"] = abspath(args[i+1]); i += 2
        elseif a == "--runtime-runs"
            opts["runtime-runs"] = abspath(args[i+1]); i += 2
        else
            error("unknown argument $a")
        end
    end
    return opts
end

# --- database ----------------------------------------------------------------

# A rendered body and what it takes to render it again
mutable struct CacheEntry
    seq::Int                      # the route's change sequence it was rendered at
    body::Vector{UInt8}           # gzipped
    zbody::Vector{UInt8}          # the same in zstd
    segments::Vector{String}
    params::Dict{String,String}
    hit_at::Float64               # last served, for eviction and for dropping what nobody asks for
    rendered_at::Float64
end

mutable struct Server
    pool::Channel{SQLite.DB}
    seqdb::Channel{SQLite.DB}                      # a connection of its own for the cheap reads every request makes
    lock::ReentrantLock                            # the cache
    cache::Dict{String,CacheEntry}
    cache_bytes::Int
    site::Union{Nothing,String}
    data::Union{Nothing,String}
    refreshed_at::Float64                          # the refresher's last finished pass
    inflight::Dict{String,Base.Event}              # renders under way, by cache key (under `lock`)
    ready::Bool                                    # the warm-up has finished
    health_at::Float64
    health::String                                 # the last /healthz body
end

function open_readonly(path)
    isfile(path) || error("database $path does not exist")
    db = SQLite.DB(path)
    # A reader of a WAL database; never a writer, even by accident
    SQLite.execute(db, "PRAGMA query_only = 1")
    # WAL recovery after a restore or crash, or the ingest's schema
    # migration on open, would otherwise answer SQLITE_BUSY at once
    SQLite.busy_timeout(db, 5000)
    return db
end

function withdb(f, s::Server; pool=s.pool)
    db = take!(pool)
    try
        return f(db)
    finally
        put!(pool, db)
    end
end

# HTTP.jl serves every request on the one interactive thread, and a render
# blocks its thread for up to seconds. Run there, it would hold up every other
# request, cache hits included, so it runs on the default pool instead.
function offload(f)
    t = Threads.@spawn :default f()
    try
        return fetch(t)
    catch e
        e isa TaskFailedException && throw(e.task.exception)
        rethrow()
    end
end

# The sources each route family reads, for its ETag; nothing means global.
# Some PkgEval routes rank the packages by their downloads. The index reads no
# source, so only a deploy changes it.
const ROUTE_SOURCES = Dict("timing" => ["timing"], "benchmarks" => ["benchmarks"], "pkgeval" => ["pkgeval"],
                           "ttfx" => ["ttfx"], "runtime" => ["runtime"], "sizes" => ["sizes"], "sysimage" => ["sysimage"], "docs" => ["docs"], "coverage" => ["timing"], "downloads" => ["packages"], "search" => ["readmes"], "agents" => ["agents"],
                           "github" => ["github"], "commits" => ["timing", "benchmarks", "pkgeval"],
                           "commit" => ["timing", "benchmarks", "pkgeval", "ttfx", "runtime", "sizes", "github"],
                           "package" => ["pkgeval", "packages", "ttfx"])
const ROUTE_SOURCES_EXACT = Dict(String[] => String[], ["pkgeval", "popular"] => ["pkgeval", "packages"], ["pkgeval", "failures"] => ["pkgeval", "packages"],
                                 ["pkgeval", "changes"] => ["pkgeval", "packages"])

function route_seq(s::Server, segments)
    sources = get(ROUTE_SOURCES_EXACT, segments, nothing)
    sources === nothing && (sources = isempty(segments) ? nothing : get(ROUTE_SOURCES, segments[1], nothing))
    return withdb(s; pool=s.seqdb) do db
        sources === nothing ? Store.current_seq(db) : maximum(src -> Store.source_seq(db, src), sources; init=0)
    end
end

# --- parameters --------------------------------------------------------------

const ISO_INSTANT = r"^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2})?Z)?$"

struct BadRequest <: Exception
    msg::String
end

# A window bound is a date or an instant; anything else is refused rather
# than compared as text
function instant(params, key)
    v = get(params, key, "")
    isempty(v) && return ""
    bad = BadRequest("$key must be YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ")
    occursin(ISO_INSTANT, v) || throw(bad)
    # The database's instants carry seconds, and the bounds are compared as text
    v = length(v) == 17 ? v[1:16] * ":00Z" : v
    # The pattern lets through dates such as February 30
    tryparse(DateTime, chopsuffix(v, "Z")) === nothing && throw(bad)
    return v
end

function cursor(params, key)
    v = get(params, key, "")
    isempty(v) && return 0
    n = tryparse(Int, v)
    (n === nothing || n < 0) && throw(BadRequest("$key must be a non-negative integer"))
    return n
end

# --- routes ------------------------------------------------------------------

const SOURCES = ("timing", "benchmarks", "pkgeval", "ttfx", "runtime", "sizes", "sysimage", "docs", "packages", "readmes", "agents", "github")

# The host's ingest timers, for the site's ingest indicator. The tests check
# these against the timer and service files.
const INGEST_SCHEDULE = Dict(
    "full" => Dict("minutes" => [5, 35], "delay_s" => 300, "sources" => collect(SOURCES)),
    "fast" => Dict("minutes" => [0, 10, 15, 20, 25, 30, 40, 45, 50, 55], "delay_s" => 60,
                   "sources" => ["timing", "agents", "github"]))

# A run with no finish older than the ingest's per-fetcher limit (30 minutes)
# was killed, not still running
const RUN_LIMIT_S = 35 * 60

function ingest_runs(db)
    now = Dates.now(Dates.UTC)
    runs = Dict{String,Any}()
    for source in SOURCES
        r = Render.rows(db, "SELECT started_at, finished_at, ok FROM source_runs WHERE source = ? ORDER BY started_at DESC LIMIT 1", (source,))
        isempty(r) && continue
        r = r[1]
        started = String(r.started_at)
        age = Dates.value(now - DateTime(rstrip(started, 'Z'))) / 1000
        state = r.finished_at !== missing ? (r.ok == 1 ? "ok" : "failed") : age < RUN_LIMIT_S ? "running" : "killed"
        runs[source] = Dict("started_at" => started, "finished_at" => Render.js(r.finished_at), "state" => state)
    end
    return runs
end

function status(db)
    return Dict("change_seq" => Store.current_seq(db),
                "source_seq" => Dict(source => Store.source_seq(db, source) for source in SOURCES),
                "generated_at" => Dict(source => Render.generated_at(db, source) for source in SOURCES),
                "ingest" => Dict("runs" => ingest_runs(db), "schedule" => INGEST_SCHEDULE),
                "server_time" => Store.iso_now())
end

function bench_metric(params)
    metric = get(params, "metric", "time")
    haskey(Render.BENCH_METRICS, metric) || throw(BadRequest("metric must be one of " * join(sort(collect(keys(Render.BENCH_METRICS))), ", ")))
    return metric
end

# An API route: its path under /api/ (`<name>` marks a path argument), the
# query parameters it reads, what it returns, and the handler rendering it
# from the database, the path arguments and the parameters. GET /api/ lists
# this table, so the index is the router and cannot drift from it.
struct Route
    path::String
    params::Vector{Pair{String,String}}
    description::String
    handler::Function
end

const SINCE = "since" => "start of the window: YYYY-MM-DD, or YYYY-MM-DDTHH:MM:SSZ. Omitted means all history, so pass it."
const CLIENT = "client" => "whose downloads rank the packages: user (default), ci or all"

function days_param(params, default)
    n = cursor(params, "days")
    return n == 0 ? default : min(n, 366)
end

function client_param(params)
    client = get(params, "client", "user")
    client in ("user", "ci", "all") || throw(BadRequest("client must be user, ci or all"))
    return client
end

const ROUTES = [
    Route("status", [], "The global change sequence, each source's sequence (the ETag of its routes, which moves when an ingest changes its rows), when each source's last successful ingest finished, the latest run of each source under `ingest.runs` (its start, finish and state: running, ok, failed, or killed when it never finished), the ingest timers under `ingest.schedule` (the minutes past the hour each starts, the most it is delayed by, and its sources), and the server's time. Never cached, so it is the cheap thing to poll.",
          (db, _, _) -> status(db)),
    Route("notes/<name>", [], "A hand-maintained file from the repository's data/ directory: ttfx_annotations (notes on TTFX jobs, drawn on the TTFX charts), runtime_annotations (notes on julia-ci builds where the runtime benchmarks' machine or suite changed, drawn on the Runtime charts), sysimage_annotations (notes on julia-ci builds where how CI builds julia changed, drawn on the Build stages charts) or methodology_changes (benchmark methodology changes). Served from the deployed code itself, so it changes at a deploy rather than at the next ingest.",
          (_, a, _) -> JSON3.read(note_file(a[1]))),
    Route("ready", [], "Whether this server has finished warming up: 200 once the routes the site loads on landing are rendered into its cache, 503 before. A deploy starts the new server beside the old one and switches to it when this answers 200.",
          (db, _, _) -> Dict("ready" => true)),
    Route("timing/runs",
          [SINCE, "until" => "end of the window (exclusive), same forms as since",
           "changed_since" => "a change_seq from an earlier response: only the builds changed since then, for an incremental refresh"],
          "CI job runs by job name, newest first, plus a map of their builds (commit, author, message, date) and coverage per commit. The window is on the build's creation time; 30 days is about 0.2 MB gzipped.",
          (db, _, p) -> Render.timing(db; since=instant(p, "since"), until=instant(p, "until"), changed_since=cursor(p, "changed_since"))),
    Route("timing/builds", [SINCE],
          "Master builds newest first: state, source (what started the build in Buildkite: webhook for a push, schedule for a scheduled build), wall time, job count and time, and the queue wait of their jobs (median, max, total). Builds before September 2026 have no timestamps and are left out.",
          (db, _, p) -> Render.timing_builds(db; since=instant(p, "since"))),
    Route("benchmarks/summary", [SINCE, "metric" => "time (default), gctime, memory or allocs"],
          "Geometric mean of every Nanosoldier benchmark group on every daily report in the window (all of them without since), and the reports' dates and commits.",
          (db, _, p) -> Render.bench_summary(db; metric=bench_metric(p), since=instant(p, "since"))),
    Route("benchmarks/groups/<group>", [SINCE, "metric" => "time (default), gctime, memory or allocs"],
          "Every benchmark of one group on every daily report in the window, for the minimum and mean estimates. The group names are the keys of benchmarks/summary.",
          (db, a, p) -> a[1] in Render.bench_groups(db) ? Render.bench_group(db, a[1]; since=instant(p, "since"), metric=bench_metric(p)) : nothing),
    Route("benchmarks/verdicts", [SINCE],
          "Nanosoldier's own regressions and improvements on each daily report: benchmark, time and memory ratios and tolerances.",
          (db, _, p) -> Render.bench_verdicts(db; since=instant(p, "since"))),
    Route("pkgeval/summary", [],
          "PkgEval daily reports: date, Julia version, commit and the counts of ok, fail, crash, skip and kill, and under reasons, on reports from 2024-02 on, the packages per failure reason of each status but ok (reasons.fail.test_errors, say).",
          (db, _, _) -> Render.pkgeval(db)),
    Route("pkgeval/packages", ["q" => "a name prefix, case-insensitive"],
          "Up to 25 package names starting with q, for looking a package up.",
          (db, _, p) -> Render.pkgeval_packages(db, get(p, "q", ""))),
    Route("pkgeval/package/<name>", [],
          "One package's status, reason, version and test duration on every daily report with package results, and on PkgEval farm reports the failure's first error line and the URL of the package's log.",
          (db, a, _) -> Render.pkgeval_package(db, a[1])),
    Route("pkgeval/reasons", ["path" => "a report as YYYY-MM/DD; the newest by default"],
          "How many packages failed each way (status and reason) on one report.",
          (db, _, p) -> begin
              path = get(p, "path", "")
              (isempty(path) || occursin(r"^\d{4}-\d{2}/\d{2}$", path)) || throw(BadRequest("path must be YYYY-MM/DD"))
              Render.pkgeval_reasons(db, path)
          end),
    Route("pkgeval/signatures", ["path" => "a report as YYYY-MM/DD; the newest with signatures by default"],
          "The common failure signatures of one PkgEval farm daily: the packages that failed or crashed (hard) and how many of them have an error line (lines), and the groups of two or more packages sharing a normalized error line, most common first, each with its label (the first raw line seen), its key (the normalized line it was grouped by), its size, its packages with their log URLs (and a package's own error line where it differs from the label), and seen: on how many of the previous_reports (up to 7 reports before it) a group had the same key. Nanosoldier's reports and the farm dailies from before the farm grouped failures have none.",
          (db, _, p) -> begin
              path = get(p, "path", "")
              (isempty(path) || occursin(r"^\d{4}-\d{2}/\d{2}$", path)) || throw(BadRequest("path must be YYYY-MM/DD"))
              Render.pkgeval_signatures(db, path)
          end),
    Route("pkgeval/popular", ["days" => "download window in days, 30 by default", CLIENT, "limit" => "packages to list, 50 by default, at most 500"],
          "The most downloaded packages not passing the newest report, with their download rank, reason and how long each has been failing; the download-weighted pass rate; how many packages broke (passed the report before, then failed, crashed or were killed; a move to skip is not a break) and the most downloaded of them. On a PkgEval farm report each listed package, newly broken ones too, also has its error line and log URL.",
          (db, _, p) -> begin
              limit = cursor(p, "limit")
              Render.pkgeval_popular(db; days=days_param(p, 30), limit=limit == 0 ? 50 : min(limit, 500), client=client_param(p))
          end),
    Route("pkgeval/failures", ["reason" => "failure reasons as in pkgeval/reasons (precompile, test_errors, time_limit, ...), comma-separated; precompile by default",
                               "days" => "download window in days, 30 by default", CLIENT],
          "Every package that did not pass the newest report for one of those reasons, by download rank (packages without downloads in the window last), with its status, reason, version, downloads and how long it has been failing, and on a PkgEval farm report its error line and log URL.",
          (db, _, p) -> begin
              reasons = sort!(unique(String[strip(r) for r in split(get(p, "reason", ""), ',') if !isempty(strip(r))]))
              isempty(reasons) && push!(reasons, "precompile")
              (length(reasons) <= 20 && all(r -> occursin(r"^[a-z_]{1,40}$", r), reasons)) ||
                  throw(BadRequest("reason must be up to 20 reason names such as precompile,test_errors"))
              Render.pkgeval_failures(db; reasons, days=days_param(p, 30), client=client_param(p))
          end),
    Route("pkgeval/changes", ["days" => "reports in the last days days, 30 by default, at most 180",
                              "sustain" => "reports a state must hold either side of a flip, 2 by default, 1 to 5", CLIENT],
          "Packages that went from passing to not passing (broke) or back (fixed) on a daily report in the window and held the new state, having held the old one on the sustain reports before: the changes that are not flaky tests. A flip too recent to be confirmed, and not undone yet, is pending. Per report: the sustained, pending and raw counts each way, its commit and the previous report's, and the days between them. Per change: the states either side, the package's state now, its download rank (over 30 days) and flips, how often it changed state over the last 30 reports, and for the failure it began or ended, the error line and log URL when a PkgEval farm report recorded them.",
          (db, _, p) -> begin
              sustain = cursor(p, "sustain")
              sustain = sustain == 0 ? 2 : sustain
              sustain <= 5 || throw(BadRequest("sustain must be 1 to 5"))
              Render.pkgeval_changes(db; days=min(days_param(p, 30), 180), sustain, client=client_param(p))
          end),
    Route("ttfx/summary", [SINCE],
          "TTFX on every master build: per task, an array in the order of metrics: the precompile, load, run and warm seconds (and load, run and warm with the GC off), the MethodInstances the task script invalidated, the load with every stdlib added to the project and loaded first, that project's added precompile seconds and the run after that load, startup+load (from spawning the cold run's process to the end of its load), the retired instructions of the precompile, load and run and then their CPU cycles (counts read from the CPU's counters, for jobs whose driver reads them: for the precompile over every process of it together, for the load and run over the task script's own thread in one more untimed cold run; instructions follow the work done and repeat far more closely than the seconds), the warm run and its GC-off repeat (the best run phase alone of the later runs, each a fresh process that loads the packages again, where warm is their load and run together), and from the trace logs the methods compiled again after an invalidation and their compile seconds; null where the job did not record it. Plus failed tasks, and startup: julia's own startup, timed once per job before the tasks, as seconds in the order of startup_metrics (julia -e '' to its exit, and an interactive julia to its first prompt; each the lowest over blocks of the block's median run), followed by the whole process's retired instructions of each and then their CPU cycles, reduced the same way (null for jobs whose driver did not read the counters), absent for jobs before 2026-11-12. releases holds the same for the weekly runs of the newest stable release on the same tasks and machines, each with the release's version and commit, as a reference; lts the same for the newest release of the LTS series; branch_nightly the same for the nightly of the next release's branch (none for a week when no release branch is ahead of the latest release), and for the julia-ci builds of that branch's own commits. opt holds the same for the nightly optimized build (PGO and ThinLTO) of master, plus base: the time metrics of the regular build of the same commit, measured interleaved with it in the same job, for a paired comparison (and base_startup its startup). A build whose job recorded the package versions each task resolved has packages_changed, the tasks whose versions differ from the previous job of its series that recorded them (ttfx/job/<job_id> has the versions); absent when none did.",
          (db, _, p) -> Render.ttfx(db; since=instant(p, "since"))),
    Route("ttfx/prs", [],
          "Open julia pull requests ranked by their latest TTFX comparison (head against the master build of the merge-base), best first, each listed once by its preferred job variant: variant is '' for the regular TTFX job, 'src' for TTFX src (both arms built from source with USE_BINARYBUILDER=0, run for the needs source build and needs extended CI labels) and so on, and variants names every variant the pull request has, the listed one first (api/commit/<number> has them all). Per entry: the job's verdict and robust improvements and regressions, the suite geomean ratio per metric and block (warm_run and warm_run_gcoff marked derived were computed here from the job's results.json, for a job whose driver did not compare them; startup and startup_repl are julia's own startup, measured once per job, with base and head seconds per block; the metrics ending in _instructions are the retired instructions of the same phases, head against base, for jobs whose driver reads the CPU's counters: reported by the job and never judged, so their verdict is always same), and the flagged tasks. score is a weighted geometric mean of the metric ratios with the weights in score_weights (precompile and warm_run, the warm run without its load, a quarter each, load and run an eighth each, startup, startup_repl, load_stdlibs and run_stdlibs a sixteenth each; a job without one of them is scored on the rest), taking per metric the block nearest no change (1 when the blocks disagree, or when the metric's GC-off repeat, <metric>_gcoff, does not move the same way); below 1 is faster. outdated means the pull request has moved on since the job's commit. stack is null unless the pull request targets another one's branch: then the job measured it against that branch, own_score is that comparison, and score and stack.suite estimate the whole stack against master by multiplying in the suite geomeans of the pull requests below it (stack.parents, nearest first; complete false when one has no comparison, which leaves score null; exact false when a lower one has moved on since this job's base). ci is the state of the newest julia-pr build of the pull request's current head (null until looked up, state none when it has no build). counts has, from the job's untimed trace run, the MethodInstances the task scripts invalidated (invalidated) and the methods compiled again after an invalidation (recompiled): per metric the head and base totals over the n_tasks tasks both arms have, and under tasks the tasks whose counts differ most, each with its [head, base] per metric; null until fetched, {} when the job's artifacts had neither.",
          (db, _, _) -> Render.ttfx_prs(db)),
    Route("ttfx/job/<job_id>", ["task" => "a task as Package/Task; every task by default"],
          "What one TTFX job (the job_id of a ttfx/summary build) recorded about compilation, per task: from its trace logs, the precompile statements and those compiled again because an invalidation had dropped their code (recompiles, with milliseconds), and the MethodInstances the task script invalidated (by a method definition, or package-image code rejected on load) with the top causes of each kind per phase. trace is ok, none (no trace logs, or they expired) or null (not fetched yet). packages, per task whose resolved package versions differ from those of packages_against (the previous job of the same kind with manifests), lists changed (name, from, to), added and removed (name, version) registered packages; null for a task whose versions did not change. manifests is ok, none or null as trace is, for the job's manifests.tar.gz.",
          (db, a, p) -> Render.ttfx_job(db, a[1]; task=get(p, "task", ""))),
    Route("sizes/summary", [SINCE, "metrics" => "comma-separated metric names (the summary set by default, all for every one)",
                            "source" => "ci or manyjulias for that source alone"],
          "Size of the unpacked linux-x86_64 distribution of master commits: the commits in merge order with their merge time, version, julia-ci build, subject and source, and one array per metric aligned with them, in bytes (files and pkgimg.count are counts). metrics lists every metric there is. The sizes are of the tarball CI built from the first commit measured that way (the nightlies bucket keeps them about 60 days), and of manyjulias builds of master back to 2020 before it; markers has that switch, where the series steps because the manyjulias builds have fewer CPU targets, and the known steps that came from a change to how CI builds julia rather than from the commit measured there (each with at, commit, label and description). releases has the same metrics for the official tarball of every stable release since 1.10, in publication order, release the newest by version and lts the long-term support series (empty and null with source).",
          (db, _, p) -> begin
              metrics = unique(String[strip(m) for m in split(get(p, "metrics", ""), ',') if !isempty(strip(m))])
              all_metrics = Render.size_metric_names(db)
              (metrics == ["all"] || all(in(all_metrics), metrics)) ||
                  throw(BadRequest("metrics must be all or names from the metrics list of /api/sizes/summary"))
              source = get(p, "source", "")
              source in ("", "ci", "manyjulias") || throw(BadRequest("source must be ci or manyjulias"))
              Render.sizes(db; since=instant(p, "since"), metrics, source, all_metrics)
          end),
    Route("sizes/commit/<sha>", [],
          "One commit's size measurement in each source next to the previous commit that source measured: every metric, and every file of at least 1 MiB in either, the files that changed most first.",
          (db, a, _) -> Render.size_commit(db, a[1])),
    Route("sizes/prs", [],
          "Every open julia pull request with a measured julia-pr build, newest build first: the pull request, its build and head commit, its merge-base with master, base (the merge-base's measurement as a master commit, null until its julia-ci build job has finished and it is measured), and values and base_values, the summary metrics of the head and the base in bytes. The tarball is left out: julia-pr builds compress theirs differently. stack is null unless the pull request targets another one's branch: then it names that branch (base_ref), its open pull request (below, null when none has it), below's measured head (below_head) and whether that is where this one branched off (exact), and below_values is set when both merge-bases are measured: values less the pull request's own change, its change against master net of below's, so values - below_values is its own change. build_change is null unless the comparison with master spans one of the build-change markers of sizes/summary (the merge-base measured before it, the build made after it): then it has that marker's label, description and commit, and part of the change is CI's, not the pull request's. Pull request builds leave out the HTML manual, so total and files are counted without it on both sides once every measurement compared knows its size; manual is then the merge-base's manual in bytes, and null otherwise.",
          (db, _, _) -> Render.size_prs(db)),
    Route("sizes/pr/<number>", [],
          "One open pull request's measurement next to its merge-base's: every metric, and every file of at least 1 MiB in either, the files that changed most first. For a stacked one, stack as in sizes/prs, below_metrics, its own change against the pull request below it as [value, value before] per metric, and below_files, the files against below's build when both have the same merge-base with master. build_change and manual as in sizes/prs; when the manual is left out, so are its metrics and files.",
          (db, a, _) -> Render.size_pr(db, a[1])),
    Route("runtime/summary", [SINCE, "source" => "ci (the julia-ci master builds; the default once there are any), manyjulias (the backfill of master commits from manyjulias builds, on another machine) or all (the backfill up to CI's first job, then CI)"],
          "The runtime benchmarks (JuliaCI/julia-ci-benchmarks, about 200 benchmarks in 14 categories, on the macOS aarch64 agent) of every julia-ci master build in the window, or with source=all preceded by the backfill: the master commits measured before CI's first job, from manyjulias builds on another machine (source=manyjulias gives the backfill alone; without source, CI's builds, or all while CI has none). The two machines' numbers are not comparable; markers has the switch (at, commit, label, description), where the series step. source is the one returned; sources what each has (jobs with results, first and last date, machine). builds lists them in time order (build, 0 for a backfilled commit, job_id, source, commit, date (for a backfilled commit its merge time), julia version, LLVM, job state, message, agent, machine, suite commit, counters backend, blocks, Buildkite URL) with failed, the benchmarks that did not run in that build and their first error. benchmarks lists each benchmark's name (category/name), category, metric (cycles; instructions for the inference benchmarks; or time for work that leaves the calling thread) and ops, the work items per call, in category order. series has per benchmark one array per key of series_keys, aligned with builds and null where the build has no value: value is the judged metric (cycles, instructions, or nanoseconds for time), the minimum over the job's blocks of each block's minimum, and value_max the largest of those block minima; instructions the minimum retired instructions per call (exact across processes, so a change means the code or the work changed; null without counters); min_ns the minimum wall time per call (min_ns / ops is the time per item); allocs and bytes the minimum allocations and bytes per call.",
          (db, _, p) -> begin
              source = get(p, "source", "")
              source in ("", "ci", "manyjulias", "all") || throw(BadRequest("source must be ci, manyjulias or all"))
              Render.runtime(db; since=instant(p, "since"), source)
          end),
    Route("runtime/prs", ["brief" => "1 to leave out categories, notable and changes, about a twentieth of the size"],
          "Open julia pull requests by their latest runtime benchmark comparison (the head against the master build of the merge-base, interleaved in one julia-pr job), each listed once by its preferred job variant (variant and variants as for ttfx/prs: '' the regular job, 'src' Runtime benchmarks src, built from source), best first by geomean, the geometric mean of every benchmark's ratio head/base (below 1 is faster). verdict is regression when a benchmark or a category regressed robustly, else improvement when one improved; n_regressions, n_improvements and n_instr_changed count the benchmarks, n_errors those that failed on either arm. categories is the job's per-category verdict (geomean and per-block geomeans). changes has every benchmark's ratio, per-block ratios, instruction ratio and verdict. worst and best are the benchmarks with the largest and smallest ratio, notable every benchmark with a robust change or a changed instruction count plus the five furthest from no change; each has its ratio, per-block ratios, instruction ratio, head and base values (cycles or ns) and wall times, and allocations. outdated means the pull request has moved on since the job's commit.",
          (db, _, p) -> begin
              brief = get(p, "brief", "")
              brief in ("", "0", "1") || throw(BadRequest("brief must be 0 or 1"))
              Render.runtime_prs(db; brief=brief == "1")
          end),
    Route("runtime/job/<job_id>", [],
          "Everything one runtime benchmark job (the job_id of a runtime/summary build) recorded: the build, julia version and LLVM, machine, settings and failed processes, the previous master job with results on another commit (previous), and per benchmark its status and first error, value and value_max over blocks, instructions, min_ns, median_ns, allocs, bytes, ops, the benchmark's own tolerance and per_block, each block's value, min_ns and instructions.",
          (db, a, _) -> Render.runtime_job(db, a[1])),
    Route("runtime/run/<pipeline>/<build>/<job_id>",
          ["bench" => "a benchmark (category/name): its samples instead of the summary",
           "run" => "with bench: main (the comparison, default) or confirm (the confirmation run with the control arm)"],
          "One Runtime benchmarks job of julia-pr, julia-ci or julia-buildkite-ci, read from its Buildkite artifacts when first asked for (the run page, /runtime-run?pipeline=...&build=...&job=..., draws it). The job and its build (job_url, state, message, commit, branch, pr), and per run (main, and confirm when the job measured flagged regressions again against a control build): the arms (name, commit, julia version, LLVM, date), machine, settings, suite commit, failures and incomplete benchmarks, compared (false for a build measured alone), categories (compare.json's per-category geomean, per-block geomeans and verdict, vetoed when the control build dropped it) and benchmarks: name, category, metric, ops, its own tolerance, compare (verdict, ratio, per-block ratios, instruction ratio, vetoed, the ratios against the control) and per arm one entry per block (value: the 5th percentile of the samples, as compare.jl judges; q: minimum, quartiles and maximum; instructions, wall times, allocations, bytes and mean GC time per call). With bench, that benchmark's samples per arm and block (values in the judged metric, instructions). 409 while the job runs, 429 when too many uncached jobs were asked for lately.",
          (_, _, _) -> nothing),
    Route("sysimage/summary", [SINCE],
          "How long the build job of every julia-ci master build spent making the system image, stage by stage, in seconds, from the job logs. stages lists the stages in build order: compiler (compiling the compiler, Base_compiler.jl), compiler_output (emitting basecompiler: from the end of that to its link, from the log's line timestamps), base and stdlibs (loading Base and the sysimage's stdlibs, sysimg.jl), sysbase_output (emitting sysbase, timed like compiler_output), precompile (running the precompile statements, generate_precompile.jl), sys_output (emitting sys), then stdlib_pkgimages, the stdlib pkgimages precompiled after the image (stdlib_pkgimages_count of them: about 110 before build 1002, both bounds-checking configurations, and 55 since). platforms has per build triplet the jobs that started in the window in time order (job UUID, build, commit, start, agent), one array per stage aligned with them, the precompile statements run, and stdlibs, the seconds of each stdlib loaded into the image (null where the log does not have them). subjects has the subject of each commit. Linux jobs share their machine with other jobs, so the times are noisy.",
          (db, _, p) -> Render.sysimage(db; since=instant(p, "since"))),
    Route("docs/summary", [SINCE],
          "What the docs jobs of every julia-ci master build print about the manual, from their logs: doctest (the doctests, then the HTML manual, deployed to docs.julialang.org) and pdf_docs_build (the PDF manual). stages lists each job's stages in job order, in seconds from the log's line timestamps: setup (installing and precompiling Documenter), doctest, document (expanding the pages, cross-references, checks, indices), render (writing the HTML pages or the LaTeX file), deploy (deploydocs: cloning docs.julialang.org and pushing) and latexmk (compiling the PDF). jobs has per job the runs that started in the window in time order (job UUID, build, commit, start, agent, Buildkite state), one array per stage aligned with them, missing_docs (the public docstrings not in the manual, which Documenter warns about since JuliaLang/julia#55267 in November 2026; doc/make.jl fails the build when the count differs from the one it records) and missing_set (the id of their list in missing_sets), search_index_kib, output_kib (the uploaded HTML tarball or PDF) and pages (each HTML page over Documenter's 200 KiB warning limit, null where it was under). missing_sets has each list's names, sorted. subjects has the subject of each commit.",
          (db, _, p) -> Render.docs(db; since=instant(p, "since"))),
    Route("coverage/files", [SINCE, "days" => "how far back the files are compared, 30 days by default"],
          "Codecov's file-level coverage of julia master, one report a day from the coverage job. commits has each report in the window (commit, time, coverage %, lines Codecov counts as code, hits, files, sessions: the uploads merged into it, whose number moves the total) and groups the lines and hits of each top-level directory (base, Compiler, stdlib, ...) per report, aligned with commits. files has every file of head, the latest report that merged every platform's upload (as many as any report of the week before), with its lines and hits, and base_lines and base_hits in base, the latest report at least days older (null where the file is new). Line by line coverage is on app.codecov.io.",
          (db, _, p) -> Render.coverage_files(db; since=instant(p, "since"), days=days_param(p, 30))),
    Route("coverage/commit/<sha>", [],
          "Every file of one commit's Codecov report, as recorded: path, lines Codecov counts as code and hits. Any commit under commits in coverage/files has one, and a commit without one is a 404.",
          (db, a, _) -> Render.coverage_report(db, a[1])),
    Route("downloads/summary", [],
          "Package server requests per day (total, user, CI), by Julia version and release stage, with Julia release tags.",
          (db, _, _) -> Render.downloads(db)),
    Route("downloads/packages", ["q" => "a name prefix, case-insensitive"],
          "Up to 25 General registry package names starting with q.",
          (db, _, p) -> Render.download_packages(db, get(p, "q", ""))),
    Route("downloads/package/<name>", [],
          "One registered package's successful requests per day, user and CI.",
          (db, a, _) -> Render.download_package(db, a[1])),
    Route("downloads/top", ["days" => "window in days, 7 by default", CLIENT],
          "The 50 most requested packages over the window.",
          (db, _, p) -> Render.download_top(db; days=days_param(p, 7), client=client_param(p))),
    Route("search", ["q" => "what the package should do, in words: a task (read a spreadsheet), a topic or a name; what is in double quotes must be in the package's own text as it is spelt, in any case", "limit" => "packages to list, 60 by default and at most; 10 are about 6 KB", "literal" => "1 to search for q as it is spelt"],
          "The registered packages (JLLs aside) that best match q, up to 60, by their name, description, topics and README, by word and by meaning, by what other READMEs say about them, and by the answers to similar questions on Stack Overflow. match is relative to the best result (1), rank is match with a lift for popular packages and orders the list, downloads the user addresses a day over 30 days, dependents the packages depending on it directly, rising its downloads a day before (two to three months ago) and now, how many times as many that is, and each week's, oldest first, all scaled to the traffic of the last 4 weeks (null unless it clearly rose), registered_at the day it entered the registry (which took in the older ones between 2018-08 and 2018-10), released_at the day of its latest version, snippet the README passage that matched with \\u0002 and \\u0003 around the words, deprecated the reason and the alternative General gives for a deprecated package (null for the rest), question the title and url of a similar question on Stack Overflow that an answer naming the package solved (null without one), and intro the start of the README of a package without a description. When q has a word that no package has but many have a close one, corrected is q with its spelling corrected, which was then searched for instead. suggested is a correction that was not applied, as some package does have the word. Both are null otherwise.",
          function (db, _, p)
              limit = cursor(p, "limit")
              Search.search(db, get(p, "q", ""); limit=limit == 0 ? 60 : min(limit, 60), literal=get(p, "literal", "") == "1")
          end),
    Route("search/readme/<name>", [],
          "One registered package with its README as of the last look at its repository (after each release, and about monthly). markdown is false for another markup, and cut is true when only the first 60,000 characters are kept.",
          (db, a, _) -> Search.readme(db, a[1])),
    Route("agents/latest", ["queue" => "only this queue's agents, whichever cluster they are in (the server room asks for yggdrasil this way)"],
          "Every Buildkite agent of the Julia and Secure clusters seen in the last year: host, queue, OS, state, first and last seen, its job if it has one now, and sched, the size its job asked the scheduler for (cpus, cpus_limit, mem_gib, mem_limit_gib, from the agent's sched_* tags; null without them, which on a macOS host of the build and test queues means the job has the whole host to itself).",
          (db, _, p) -> Render.agents_latest(db; queue=get(p, "queue", ""))),
    Route("agents/snapshots", [SINCE],
          "The connected agents of the Julia and Secure clusters at every ingest, as a list of snapshots.",
          (db, _, p) -> Render.agent_snapshots(db; since=instant(p, "since"))),
    Route("agents/backlog", [SINCE],
          "Per agent pool (queue, os, arch): how many julia-pr and julia-ci jobs were waiting for an agent and how many were running, sampled every step_s seconds from start (the jobs are kept for 60 days), with the longest current wait in seconds at each sample, the agent slots seen for the pool in the last 30 days (capped per host at the most jobs the host was seen running at once), its hosts, and shared_with, the other pools that draw on the same hosts' slots; host_slots has the most jobs each host was seen running at once; by_pipeline has the same series for julia-ci (master) and julia-pr (pull requests) jobs separately, and under other the pool's agents busy with any other pipeline's jobs at the latest agents snapshot (running only; those jobs' waits are not known); by_priority, on the pool and on each julia-ci and julia-pr entry, splits the same series by the jobs' Buildkite priority (\"1\" high, \"0\" normal, \"-1\" low), highest first; waiting_jobs lists the pool's jobs waiting now in the order an agent takes them, each with its job id, pipeline, build, name, priority, runnable_at, benchmark (\"TTFX\", \"Runtime benchmarks\" or \"\"), and the build's pull_request and branch; now has the pool as of generated_at, which the samples round down to 5 minutes: waiting, running, oldest_wait_s and blocked (jobs of unfinished builds whose dependencies have not finished, so not yet in waiting), in total and by_priority and by_pipeline, each with benchmarks, the same counts of the TTFX and Runtime benchmarks jobs.",
          (db, _, p) -> Render.pool_backlog(db; since=instant(p, "since"))),
    Route("agents/usage", ["days" => "window in days before the latest agents snapshot, 7 by default, at most 60 (the jobs are kept for 60 days)"],
          "Agent time spent on julia-pr and julia-ci jobs that finished in the window, from start to finish: seconds and job count per pipeline, job name, pool (queue, os, arch) and final state, busiest first. Jobs still running are left out.",
          (db, _, p) -> Render.worker_time(db; days=min(days_param(p, 7), 60))),
    Route("agents/build-hours", [SINCE],
          "Agent time per julia-pr and julia-ci build from start (the jobs are kept for 60 days): per pipeline, columns of the build number, when its first job became runnable (created), the seconds its jobs ran from start to finish, its job count and its outcome (passed when every job passed or was skipped, canceled when any job was, failed otherwise), oldest first. Builds with a job still waiting or running are left out.",
          (db, _, p) -> Render.build_hours(db; since=instant(p, "since"))),
    Route("github/activity", [SINCE],
          "JuliaLang/julia activity per day from start: open issues and pull requests at the end of each day; issues opened and closed, pull requests opened, merged and closed unmerged, and master commits on each day; and over the trailing window_days days the distinct commit authors and pull request openers and the median days merged pull requests were open (null without merges). The open counts and windows count everything before since too.",
          (db, _, p) -> Render.github_activity(db; since=instant(p, "since"))),
    Route("commits", ["before" => "the first_at of the last commit already listed, to page back",
                      "before_commit" => "that commit, so commits sharing its first_at are not skipped",
                      "limit" => "commits per page, 100 by default, at most 500"],
          "Master commits newest first, one row per commit: first build time, latest build state, author, subject, and whether a daily benchmark or PkgEval report ran on it.",
          (db, _, p) -> begin
              limit = cursor(p, "limit")
              before_commit = lowercase(get(p, "before_commit", ""))
              (isempty(before_commit) || occursin(r"^[0-9a-f]{1,40}$", before_commit)) || throw(BadRequest("before_commit must be a commit SHA prefix"))
              Render.commit_list(db; before=instant(p, "before"), before_commit, limit=limit == 0 ? 100 : min(limit, 500))
          end),
    Route("commit/<ref>", [],
          "Everything recorded for one master commit: its builds, each job's time and state against the previous commit's build, TTFX against the previous master run (metrics, then gcoff_metrics and counter_metrics, the instructions of each phase, name what each task's now and previous arrays hold) and under releases against the latest run of the release, LTS and branch nightly series (ratio, the geomean task ratio per metric), its runtime benchmarks (runtime: each benchmark's value, instructions and allocations against the previous master job with results), ttfx_variants and runtime_variants: every kind of job measured on the commit in the shape of ttfx and runtime, the regular build's first (it is ttfx or runtime again), each with kind (master, release_branch, src for the nightly build from source, opt for the nightly optimized build) and variant ('' for the regular build, else the kind) and compared with the previous job of its kind (releases only for master), its CI tarball's size against the previous measured commit (as one source of sizes/commit/<sha>) and under releases the newest measured patch of each minor release series, newest first, the first benchmark and PkgEval daily reports that include it (with the packages newly broken on that PkgEval report, and on a farm report each one's error line and log URL), and coverage. ref is a SHA prefix of 7 to 40 hex digits or a PR number; a ref matching several commits returns them under matches. A PR number with no master commit (an open pull request, say) returns no matches and, under pr, what is recorded for the pull request: its GitHub listing, its TTFX comparison (ttfx: the preferred variant's entry of ttfx/prs, with the metrics, and releases: as for a commit, for the merge-base's master job, with head, the head's estimate, that ratio times the pull request's change; null for a stacked pull request, a merge-base without a master job or a variant other than the regular one), its size measurement (as sizes/pr/<number>, plus releases as for a commit) and its runtime benchmark comparison (runtime, the preferred variant's entry of runtime/prs), each null when missing, ttfx_variants and runtime_variants: every job variant's comparison in the same shapes, the preferred first, each with variant ('' for the regular job, 'src' for one built from source, ...), and stack, the pull requests it is stacked with from the one on master up (position is its place, 1 the lowest; missing the branch where the walk down stopped for want of a TTFX comparison), null when it is not stacked; pr is null when there is none.",
          (db, a, _) -> begin
              ref = lowercase(a[1])
              occursin(r"^(\d{1,6}|[0-9a-f]{7,40})$", ref) || throw(BadRequest("ref must be a PR number or a commit SHA of at least 7 characters"))
              Render.commit(db, ref)
          end),
    Route("package/<name>", [],
          "Everything recorded for one package, by its registered name (case-sensitive): its General registry entries (registry: uuid and path; empty when it is not registered), its downloads (downloads: rank, its place among every registered package by user downloads over the last 30 days with those totals, and series, its requests per day, user and CI, over the last days days of data), its PkgEval results (pkgeval: badge, the README badge's state, and history, as pkgeval/package/<name>) and its TTFX tasks (ttfx: under jobs, the newest master, release and lts job with results, each with its tasks' values in the order of metrics and the tasks that failed, and invalidations_caused, the MethodInstances the package's own methods invalidated in any task of that master job, largest first).",
          (db, a, _) -> begin
              occursin(r"^[A-Za-z_][A-Za-z0-9_]{0,99}$", a[1]) || throw(BadRequest("name must be a package name"))
              Render.package(db, a[1])
          end),
]

# The path arguments when `segments` match the route's path, else nothing
function match_route(route, segments)
    parts = split(route.path, '/')
    length(parts) == length(segments) || return nothing
    args = String[]
    for (part, seg) in zip(parts, segments)
        if startswith(part, "<")
            push!(args, seg)
        elseif part != seg
            return nothing
        end
    end
    return args
end

# The route `segments` match and its path arguments, else nothing
function find_route(segments)
    for route in ROUTES
        args = match_route(route, segments)
        args === nothing || return (route, args)
    end
    return nothing
end

# GET /api/: what the API serves and where the rest of the data is
function api_index()
    routes = [OrderedDict("path" => "/api/" * r.path, "params" => OrderedDict(r.params), "description" => r.description) for r in ROUTES]
    return OrderedDict(
        "about" => "The API behind perf.julialang.org: Julia's CI timing, Nanosoldier benchmarks, PkgEval, TTFX, runtime benchmarks, distribution sizes, sysimage build times, the docs build, package downloads and Buildkite agents, from one SQLite database refreshed every 5 to 30 minutes. All routes are GET and answer JSON, compressed with zstd or gzip when asked (curl --compressed), with an ETag for revalidation. It is the site's own interface, so shapes can change; the database schema is the stable reference.",
        "guide" => "https://perf.julialang.org/llms.txt",
        "sql" => "https://perf.julialang.org/db/ (Datasette, read-only SQL; 2 s and 5000 rows per query)",
        "snapshot" => "https://perf.julialang.org/data/ci-timing.sqlite.gz (the whole database, taken once a week, about 300 MB)",
        "schema" => "https://github.com/JuliaCI/julia-ci-timing/blob/main/db/schema.sql",
        "health" => "https://perf.julialang.org/healthz",
        "routes" => routes)
end

# path segments after /api/ and the query parameters -> the rendered value
function render(db, segments, params)
    isempty(segments) && return api_index()
    found = find_route(segments)
    return found === nothing ? nothing : found[1].handler(db, found[2], params)
end

# --- cache -------------------------------------------------------------------

# The entry for a key at whatever sequence it was rendered, marking it used
# unless the refresher is only checking for it
function cache_get(s::Server, key; touch=true)
    lock(s.lock) do
        e = get(s.cache, key, nothing)
        e === nothing && return nothing
        touch && (e.hit_at = time())
        return (e.seq, (e.body, e.zbody))
    end
end

# A new entry counts as used now; a render of an existing one (the
# refresher's) keeps its last use, so what nobody asks for still ages out.
# The refresher does not bring back an entry evicted while it rendered.
entry_bytes(e::CacheEntry) = length(e.body) + length(e.zbody)

function cache_put!(s::Server, key, seq, bodies, segments, params; refresh=false)
    lock(s.lock) do
        old = get(s.cache, key, nothing)
        refresh && old === nothing && return
        t = time()
        hit_at = old === nothing ? t : old.hit_at
        old === nothing || (s.cache_bytes -= entry_bytes(old))
        s.cache[key] = CacheEntry(seq, bodies..., segments, params, hit_at, t)
        s.cache_bytes += entry_bytes(s.cache[key])
        (length(s.cache) > CACHE_MAX_ENTRIES || s.cache_bytes > CACHE_MAX_BYTES) || return
        # The least recently served goes first. The landing routes stay, so
        # that a crawler walking every package cannot make a visitor wait.
        pinned = landing_keys()
        evictable = sort!([(e.hit_at, k) for (k, e) in s.cache if k != key && !(k in pinned)])
        for (_, k) in evictable
            (length(s.cache) > CACHE_MAX_ENTRIES || s.cache_bytes > CACHE_MAX_BYTES) || break
            s.cache_bytes -= entry_bytes(s.cache[k])
            delete!(s.cache, k)
        end
    end
end

function cache_delete!(s::Server, key)
    lock(s.lock) do
        e = pop!(s.cache, key, nothing)
        e === nothing && return
        s.cache_bytes -= entry_bytes(e)
    end
end

# Render a key into the cache, once at a time: a request, the warm-up and the
# refresher asking for the same key while it renders wait for that render
# rather than starting another (after a restart they would all compile and
# run the same heavy query side by side). Returns (seq, (gzip body, zstd
# body)), or nothing when the route has no such resource.
function render_cached!(s::Server, key, segments, params, seq; refresh=false)
    while true
        ev, mine = lock(s.lock) do
            e = get(s.inflight, key, nothing)
            e === nothing || return (e, false)
            e = s.inflight[key] = Base.Event()
            return (e, true)
        end
        if mine
            try
                bodies = render_compressed(s, segments, params)
                bodies === nothing && return nothing
                cache_put!(s, key, seq, bodies, segments, params; refresh)
                return (seq, bodies)
            finally
                lock(() -> delete!(s.inflight, key), s.lock)
                notify(ev)
            end
        end
        wait(ev)
        hit = cache_get(s, key)
        # The other render found nothing or failed: try it here
        hit === nothing || return hit
    end
end

# An ingest moves a source's sequence and so outdates the entries that read
# it; rendering them again here, rather than for the next visitor, means
# nobody waits on a render the cache has already been asked for (pkgeval's
# popular list takes seconds). Until the new body is in, the old one is
# served with its own ETag. Besides the landing routes, only what was asked
# for since its last render, or lately, is rendered again; the rest, such as
# a page a crawler fetched once, is dropped instead.
function refresh_stale!(s::Server)
    entries = lock(s.lock) do
        [(k, e.seq, e.segments, e.params, e.hit_at, e.rendered_at) for (k, e) in s.cache]
    end
    pinned = landing_keys()
    for (key, old, segments, params, hit_at, rendered_at) in entries
        try
            seq = route_seq(s, segments)
            seq == old && continue
            if !(key in pinned) && hit_at <= rendered_at && time() - hit_at > REFRESH_RECENT_S
                cache_delete!(s, key)
                continue
            end
            render_cached!(s, key, segments, params, seq; refresh=true) === nothing && cache_delete!(s, key)
        catch e
            @error "cache refresh failed" key exception=(e, catch_backtrace())
        end
    end
end

# Render any landing route the cache lacks. Its windows move at midnight UTC,
# so the next day's are rendered shortly before, and none is left for the
# first visitor of the day.
function fill_landing!(s::Server)
    for target in landing_targets_now()
        key, segments, params = split_target(target)
        cache_get(s, key; touch=false) === nothing || continue
        try
            render_cached!(s, key, segments, params, route_seq(s, segments))
        catch e
            @error "landing render failed" key exception=(e, catch_backtrace())
        end
    end
end

function refresh_loop(s::Server)
    search_read_at = 0.0
    while true
        try
            refresh_stale!(s)
            fill_landing!(s)
            s.refreshed_at = time()
            if time() - search_read_at > SEARCH_READ_INTERVAL_S
                withdb(Search.keep_in_memory, s)
                search_read_at = time()
            end
        catch e
            @error "cache refresh failed" exception=(e, catch_backtrace())
        end
        sleep(REFRESH_INTERVAL_S)
    end
end

refresher_healthy(s::Server) = time() - s.refreshed_at < REFRESH_HEALTHY_S

# A body is compressed once per render and then served many times. Browsers
# that take zstd get a body about a fifth smaller than gzip's, and Caddy
# cannot recompress one that is already gzipped.
gzip(bytes) = Store.transcode_with(GzipCompressor(level=6), bytes)
zstd(bytes) = Store.transcode_with(ZstdCompressor(level=9), bytes)
compress(bytes) = (gzip(bytes), zstd(bytes))

# A large page takes seconds to render. At most two at once, so that the server's third
# thread is free for the searches, which are quick and waited for as they are typed.
const RENDERS = Base.Semaphore(2)

function render_compressed(s::Server, segments, params)
    work() = offload() do
        value = withdb(db -> render(db, segments, params), s)
        value === nothing ? nothing : compress(Vector{UInt8}(JSON3.write(value)))
    end
    return segments[1:min(1, end)] == ["search"] ? work() : Base.acquire(work, RENDERS)
end

target_key(target) = split_target(target)[1]

# --- responses ---------------------------------------------------------------

json_response(status, value) = HTTP.Response(status, ["Content-Type" => "application/json; charset=utf-8"], JSON3.write(value))

accepts_gzip(req) = occursin("gzip", HTTP.header(req, "Accept-Encoding", ""))
accepts_zstd(req) = occursin("zstd", HTTP.header(req, "Accept-Encoding", ""))

not_found() = json_response(404, Dict("error" => "not found", "routes" => "/api/ lists every route"))

# A request target under /api/ -> its cache key, path segments and the query
# parameters its route reads. The key lists those parameters in the route
# table's order, so a reordered query or an unknown parameter does not make an
# entry and a render of its own.
function split_target(target)
    uri = HTTP.URI(target)
    segments = String[String(x) for x in split(uri.path, '/'; keepempty=false)]
    popfirst!(segments)   # "api"
    query = Dict{String,String}(String(k) => String(v) for (k, v) in HTTP.queryparams(uri))
    found = find_route(segments)
    names = found === nothing ? String[] : first.(found[1].params)
    # An empty value reads the same as none
    known = [k => query[k] for k in names if !isempty(get(query, k, ""))]
    key = "/api/" * join(segments, "/") * "?" * join(("$k=$(HTTP.escapeuri(v))" for (k, v) in known), "&")
    return key, segments, Dict{String,String}(known)
end

# The hand-maintained files in data/. They ship with the code, so they are
# served from it rather than from the ingest's export, which a run started
# before a deploy would write from the old code.
const NOTE_FILES = Set(["ttfx_annotations", "runtime_annotations", "sysimage_annotations", "methodology_changes"])
# --notes DIR: for a local preview, the notes in DIR take the place of the repository's
const NOTES_DIR = Ref{Union{Nothing,String}}(nothing)
function note_file(name)
    name in NOTE_FILES || throw(BadRequest("notes are ttfx_annotations, runtime_annotations, sysimage_annotations or methodology_changes"))
    dir = NOTES_DIR[]
    dir !== nothing && isfile(joinpath(dir, name * ".json")) && return read(joinpath(dir, name * ".json"))
    return read(joinpath(dirname(@__DIR__), "data", name * ".json"))
end

function note_response(req::HTTP.Request, name)
    body = note_file(name)
    tag = "\"" * string(hash(body); base=16) * "\""
    headers = ["Content-Type" => "application/json; charset=utf-8", "ETag" => tag, "Cache-Control" => "no-cache"]
    HTTP.header(req, "If-None-Match", "") == tag && return HTTP.Response(304, headers)
    return HTTP.Response(200, headers, body)
end

# A finished job's artifacts never change: the job identifies the body, and the build
# id covers a change to its shape
function runtime_run_response(req::HTTP.Request, args, params)
    bench = get(params, "bench", "")
    run = get(params, "run", "main")
    err(status, msg; extra...) = HTTP.Response(status, ["Content-Type" => "application/json; charset=utf-8", "Cache-Control" => "no-store"],
                                               JSON3.write(Dict("error" => msg, extra...)))
    body = try
        offload(() -> isempty(bench) ? RuntimeRun.summary(args...) : RuntimeRun.samples(args..., run, bench))
    catch e
        e isa RuntimeRun.BadInput && return err(400, e.msg)
        e isa RuntimeRun.NotFound && return err(404, e.msg)
        e isa RuntimeRun.NotFinished && return err(409, "the job has not finished"; state=e.state)
        e isa RuntimeRun.Busy && return err(429, "too many jobs fetched lately; try again in a few minutes")
        e isa RuntimeRun.Unavailable && return err(503, "this server has no Buildkite token to read jobs with")
        rethrow()
    end
    tag = "W/\"rtb-$(args[3])-$(BUILD_ID[])\""
    headers = ["Content-Type" => "application/json; charset=utf-8", "ETag" => tag,
               "Cache-Control" => "public, max-age=86400", "Vary" => "Accept-Encoding"]
    HTTP.header(req, "If-None-Match", "") == tag && return HTTP.Response(304, headers)
    accepts_gzip(req) && return HTTP.Response(200, push!(headers, "Content-Encoding" => "gzip"), body)
    return HTTP.Response(200, headers, transcode(GzipDecompressor, body))
end

function api(s::Server, req::HTTP.Request)
    key, segments, params = split_target(req.target)
    # Read from the code, not the database, and never cached
    length(segments) == 2 && segments[1] == "notes" && return note_response(req, segments[2])
    # Read from Buildkite, not the database, and cached apart from the routes
    length(segments) == 5 && segments[1:2] == ["runtime", "run"] && return runtime_run_response(req, segments[3:5], params)
    # A deploy and the proxy's health checks ask; answered before anything
    # touches the database or the cache
    if segments == ["ready"]
        return HTTP.Response(s.ready ? 200 : 503, ["Content-Type" => "application/json; charset=utf-8", "Cache-Control" => "no-store"],
                             JSON3.write(Dict("ready" => s.ready)))
    end
    # An ingest that changes no rows still moves its finish time, so no
    # sequence can validate this one
    if segments == ["status"]
        return HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8", "Cache-Control" => "no-store"],
                             JSON3.write(withdb(status, s)))
    end
    seq = route_seq(s, segments)
    # Incremental refreshes are small and their cursors differ per client;
    # the cache is for the windows and extracts everyone asks for
    # What is typed into the search is rarely asked for twice and quick to
    # answer, and would push out what is.
    cacheable = !haskey(params, "changed_since") && segments[1:min(1, end)] != ["search"]
    hit = cacheable ? cache_get(s, key) : nothing
    # An outdated entry is served while the refresher renders it again,
    # unless the refresher has stopped
    hit !== nothing && hit[1] != seq && !refresher_healthy(s) && (hit = nothing)
    served = hit === nothing ? seq : hit[1]
    headers(n) = ["Content-Type" => "application/json; charset=utf-8", "ETag" => "W/\"$n-$(BUILD_ID[])\"",
                  "Cache-Control" => "no-cache", "Vary" => "Accept-Encoding"]
    # A browser revalidates per URL, so the window is implied by the match;
    # checked before any render, so a current browser is answered at once
    # even while the cache fills after a restart
    HTTP.header(req, "If-None-Match", "") == "W/\"$served-$(BUILD_ID[])\"" && return HTTP.Response(304, headers(served))
    if hit !== nothing
        gz, zs = hit[2]
    elseif cacheable
        r = render_cached!(s, key, segments, params, seq)
        r === nothing && return not_found()
        # A render already under way when this request came may be older
        served, (gz, zs) = r
    else
        r = render_compressed(s, segments, params)
        r === nothing && return not_found()
        gz, zs = r
    end
    # zstd comes out larger on the smallest bodies
    accepts_zstd(req) && length(zs) < length(gz) && return HTTP.Response(200, push!(headers(served), "Content-Encoding" => "zstd"), zs)
    accepts_gzip(req) && return HTTP.Response(200, push!(headers(served), "Content-Encoding" => "gzip"), gz)
    return HTTP.Response(200, headers(served), transcode(GzipDecompressor, gz))
end

const CONTENT_TYPES = Dict(".html" => "text/html; charset=utf-8", ".js" => "text/javascript; charset=utf-8",
                           ".css" => "text/css; charset=utf-8", ".json" => "application/json; charset=utf-8",
                           ".gz" => "application/gzip", ".svg" => "image/svg+xml", ".ndjson" => "application/x-ndjson",
                           ".png" => "image/png", ".ico" => "image/x-icon", ".txt" => "text/plain; charset=utf-8",
                           ".webmanifest" => "application/manifest+json")

# Development only: what Caddy serves on the host, and nothing else of a
# checkout (--site is usually the repository, which also holds .git and
# Terraform state): index.html, favicon.svg, assets/, the tab directories
# and data/. Paths are resolved before the containment check, so a
# symbolic link cannot lead outside either.
const SITE_PATHS = Set(["index.html", "favicon.svg", "site.webmanifest", "llms.txt", "assets", "data",
                        "overview", "commit", "diff", "history", "timing", "builds", "commits", "workers", "ttfx", "runtime", "runtime-run", "package-search", "sizes", "build-stages", "coverage", "downloads", "pkgeval", "activity", "manual"])

function static(root, path; allowed=SITE_PATHS)
    rel = HTTP.unescapeuri(path)
    occursin('\0', rel) && return HTTP.Response(400, "bad path")
    parts = String[String(p) for p in split(rel, '/'; keepempty=false)]
    isempty(parts) && (parts = ["index.html"])
    ((allowed === nothing || parts[1] in allowed) && all(p -> p != "." && p != "..", parts)) || return HTTP.Response(404, "not found")
    file = joinpath(root, parts...)
    isdir(file) && (file = joinpath(file, "index.html"))
    isfile(file) || return HTTP.Response(404, "not found")
    startswith(realpath(file), realpath(root) * "/") || return HTTP.Response(404, "not found")
    ctype = get(CONTENT_TYPES, lowercase(splitext(file)[2]), "application/octet-stream")
    return HTTP.Response(200, ["Content-Type" => ctype, "Cache-Control" => "no-cache"], read(file))
end

function health(s::Server)
    if time() - s.health_at > HEALTH_TTL_S
        s.health = JSON3.write(withdb(Render.health, s))
        s.health_at = time()
    end
    return HTTP.Response(200, ["Content-Type" => "application/json; charset=utf-8"], s.health)
end

function handle(s::Server, req::HTTP.Request)
    path = HTTP.URI(req.target).path
    try
        if startswith(path, "/api/")
            return api(s, req)
        elseif path == "/healthz"
            return health(s)
        elseif s.data !== nothing && startswith(path, "/data/")
            return static(s.data, path[6:end]; allowed=nothing)   # the export directory holds only extracts
        elseif s.data !== nothing && startswith(path, "/badges/")
            return static(s.data, path; allowed=nothing)
        elseif s.site !== nothing
            return static(s.site, path)
        end
        return HTTP.Response(404, "not found")
    catch e
        e isa BadRequest && return json_response(400, Dict("error" => e.msg))
        @error "request failed" target=req.target exception=(e, catch_backtrace())
        return json_response(500, Dict("error" => "internal error"))
    end
end

# What the Overview and the Commit tab ask for on landing, under the query
# strings the browser sends (assets/app.js: apiGet keeps its
# parameters' order, windows are UTC days)
function landing_targets(today=Date(now(UTC)))
    day(n) = Dates.format(today - Day(n), dateformat"yyyy-mm-dd")
    return ["/api/timing/runs?since=$(day(30))", "/api/timing/builds?since=$(day(14))",
            "/api/pkgeval/summary", "/api/benchmarks/summary", "/api/benchmarks/summary?since=$(day(90))", "/api/ttfx/summary", "/api/ttfx/summary?since=$(day(30))", "/api/ttfx/prs",
            "/api/runtime/summary?since=$(day(30))", "/api/runtime/prs", "/api/runtime/prs?brief=1", "/api/downloads/summary",
            "/api/sizes/summary?since=$(day(30))", "/api/sizes/prs", "/api/agents/backlog?since=$(day(14))",
            "/api/agents/latest", "/api/pkgeval/reasons", "/api/downloads/top?days=7&client=user",
            "/api/pkgeval/popular?days=30&client=user&limit=50", "/api/github/activity?since=$(day(30))",
            "/api/coverage/files?since=$(day(30))&days=7", "/api/commits?limit=100"]
end

# Today's landing targets, and the next day's as well once midnight UTC is near
function landing_targets_now()
    t = now(UTC)
    targets = landing_targets(Date(t))
    Date(t + NEXT_DAY_AHEAD) == Date(t) || append!(targets, landing_targets(Date(t) + Day(1)))
    return targets
end

landing_keys() = Set(target_key(t) for t in landing_targets_now())

function sizes_commit_example(db)
    r = Store.query(db, "SELECT commit_sha FROM size_builds WHERE source = 'ci' ORDER BY merged_at DESC LIMIT 1")
    return isempty(r) ? "0000000" : first(String(r[1].commit_sha), 10)
end

function coverage_commit_example(db)
    r = Store.query(db, "SELECT commit_sha FROM coverage_reports WHERE files > 0 ORDER BY fetched_at DESC LIMIT 1")
    return isempty(r) ? "0000000" : first(String(r[1].commit_sha), 10)
end

function sizes_pr_example(db)
    r = Store.query(db, "SELECT pr_number FROM size_prs ORDER BY build DESC LIMIT 1")
    return isempty(r) ? "0" : string(r[1].pr_number)
end

function runtime_job_example(db)
    r = Store.query(db, "SELECT job_uuid FROM rtb_jobs ORDER BY build_created_at DESC LIMIT 1")
    return isempty(r) ? "0" : String(r[1].job_uuid)
end

function ttfx_job_example(db)
    r = Store.query(db, "SELECT job_uuid FROM ttfx_jobs ORDER BY build_created_at DESC LIMIT 1")
    return isempty(r) ? "0" : String(r[1].job_uuid)
end

# One request of every other route, with arguments the database has
function other_targets(db)
    since = Dates.format(Date(now(UTC)) - Day(7), dateformat"yyyy-mm-dd")
    latest = Render.commit_list(db; limit=1)["commits"]
    groups = Render.bench_groups(db)
    return ["/api/timing/runs?since=$since&changed_since=1", "/api/benchmarks/verdicts?since=$since",
            "/api/pkgeval/packages?q=A", "/api/pkgeval/failures?reason=precompile", "/api/pkgeval/changes", "/api/pkgeval/signatures", "/api/pkgeval/package/Example", "/api/downloads/packages?q=A", "/api/downloads/package/Example", "/api/package/Example", "/api/search?q=plot+data", "/api/search/readme/Example",
            "/api/agents/snapshots?since=$since", "/api/agents/backlog?since=$since", "/api/agents/usage?days=7",
            "/api/agents/build-hours?since=$since",
            "/api/sizes/summary", "/api/sizes/commit/$(sizes_commit_example(db))", "/api/sizes/prs", "/api/sizes/pr/$(sizes_pr_example(db))",
            "/api/ttfx/job/$(ttfx_job_example(db))", "/api/runtime/summary", "/api/runtime/job/$(runtime_job_example(db))",
            "/api/sysimage/summary", "/api/docs/summary", "/api/coverage/files?since=$since", "/api/coverage/commit/$(coverage_commit_example(db))",
            "/api/commit/$(isempty(latest) ? "0000000" : latest[1]["commit"])",
            (isempty(groups) ? String[] : ["/api/benchmarks/groups/$(groups[1])?since=$since"])...]
end

# Right after start, on another thread, so a page loading meanwhile is
# served slowly rather than refused: render what the site asks for on
# landing into the cache, and run the other routes once without caching
# them, so nothing is left to compile for a visitor. The package is
# precompiled with the same requests (src/precompile.jl), which leaves
# this the time of the renders themselves.
function warm_up(s::Server)
    t = @elapsed begin
        for target in landing_targets()
            handle(s, HTTP.Request("GET", target, ["Accept-Encoding" => "gzip"]))
        end
        withdb(s) do db
            for target in other_targets(db)
                # A new route's tables are missing until the first ingest after its deploy
                try
                    _, segments, params = split_target(target)
                    compress(Vector{UInt8}(JSON3.write(render(db, segments, params))))
                catch e
                    @error "warm-up of a route failed" target exception=e
                end
            end
        end
    end
    @info "warmed up" seconds=round(t; digits=1)
end

function main(args)
    opts = parse_args(args)
    NOTES_DIR[] = get(opts, "notes", nothing)
    RuntimeRun.LOCAL_DIR[] = get(opts, "runtime-runs", nothing)
    pool = Channel{SQLite.DB}(POOL_SIZE)
    foreach(_ -> put!(pool, open_readonly(opts["db"])), 1:POOL_SIZE)
    seqdb = Channel{SQLite.DB}(1)
    put!(seqdb, open_readonly(opts["db"]))
    s = Server(pool, seqdb, ReentrantLock(), Dict(), 0, opts["site"], opts["data"], 0.0, Dict(), false, 0.0, "")
    server = HTTP.serve!(req -> handle(s, req), opts["host"], opts["port"])
    @info "serving" host=opts["host"] port=opts["port"] db=opts["db"] site=opts["site"] data=opts["data"]
    Threads.@spawn begin
        try
            warm_up(s)
        catch e
            @error "warm-up failed" exception=(e, catch_backtrace())
        end
        s.ready = true
        refresh_loop(s)
    end
    wait(server)
end
