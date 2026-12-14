"""
Render: the shapes the site reads, built from the database.

    include("db/Render.jl"); using .Render
    Render.timing(db; since="2026-08-01T00:00:00Z")

`db/export.jl` writes these to `data/*` (the extracts scripts download);
`db/serve.jl` serves them on demand with a window, so the browser only
loads what it shows. Every function takes an open
`SQLite.DB` and returns a JSON-serializable value in the shape the
fetchers wrote before the database existed (`docs/database-migration.md`).
"""
module Render

using ..Store
using SQLite, DBInterface, JSON3, DataStructures, Dates, Statistics

rows(db, sql, params=()) = query(db, sql, params)

# SQL NULL comes back as `missing`; the files use null (or "" where the
# fetcher wrote strings).
js(x) = x === missing ? nothing : x
jstr(x) = x === missing ? "" : String(x)

"Finish time of the last successful run of a source, or now if it never ran."
function generated_at(db, source)
    r = rows(db, "SELECT finished_at FROM source_runs WHERE source = ? AND ok = 1 ORDER BY id DESC LIMIT 1", (source,))
    return isempty(r) ? Store.iso_now() : String(r[1].finished_at)
end

# Windows arrive as dates or instants; '' means unbounded. A cursor of 0
# means everything, and is left out so the planner can use the window's
# index.
function where_clause(col, since, until; seq_col=nothing, changed_since=0)
    clauses = String[]
    params = Any[]
    isempty(since) || (push!(clauses, "$col >= ?"); push!(params, since))
    isempty(until) || (push!(clauses, "$col < ?"); push!(params, until))
    changed_since > 0 && (push!(clauses, "$seq_col > ?"); push!(params, changed_since))
    return (isempty(clauses) ? "" : " WHERE " * join(clauses, " AND ")), params
end

# --- timing ----------------------------------------------------------------

# Runs per job, newest first. `since`/`until` bound the build's created_at,
# `changed_since` selects every job of the builds touched after that change
# sequence (an incremental refresh: the client replaces those builds' runs,
# so a row the fetcher deleted, a job moved to another retry slot, goes
# away too, and a build-only change is carried); with `stats` each job also carries the all-time
# duration statistics the legacy file had. With a `builds` dictionary the
# runs carry only what is theirs (agent, state, duration) and the build's
# commit, author, message and date go into it once, keyed pipeline#number:
# the API's shape, a third the size of the legacy one where every run
# repeats its build.
function timing_jobs(db; since="", until="", changed_since=0, stats=false, builds=nothing)
    # Legacy order: date descending, then retry ascending. Number descending
    # settles ties within a pipeline the way the fetcher's merge did; ties
    # across pipelines in the same minute were fetch-order accidents.
    where, params = where_clause("b.created_at", since, until)
    if changed_since > 0
        where *= (isempty(where) ? " WHERE " : " AND ") *
                 "j.build_id IN (SELECT build_id FROM jobs WHERE change_seq > ? UNION SELECT id FROM builds WHERE change_seq > ?)"
        push!(params, changed_since, changed_since)
    end
    q = rows(db, "SELECT j.name, j.retry, j.agent_hostname, j.state, j.duration_s, " *
                 "b.pipeline, b.number, b.commit_prefix, b.author, b.message, b.created_at " *
                 "FROM jobs j JOIN builds b ON b.id = j.build_id" * where *
                 " ORDER BY j.name, b.created_at DESC, j.retry ASC, b.number DESC", params)
    jobs = SortedDict{String,Any}()
    # Every job the database knows, so the selector is complete even when
    # none of a job's runs fall in the window. Not for incremental refreshes:
    # those only carry what changed.
    if changed_since == 0
        for r in rows(db, "SELECT DISTINCT name FROM jobs")
            jobs[String(r.name)] = OrderedDict{String,Any}("recent" => Any[])
        end
    end
    current = nothing
    recent = Any[]
    durations = Float64[]
    function flush!()
        current === nothing && return
        job = OrderedDict{String,Any}("recent" => copy(recent))
        if stats
            n = length(durations)
            job["stats"] = SortedDict(
                "count" => n,
                "max_seconds" => round(maximum(durations); digits=1),
                "mean_seconds" => round(mean(durations); digits=1),
                "median_seconds" => round(median(durations); digits=1),
                "min_seconds" => round(minimum(durations); digits=1),
                "std_seconds" => round(n > 1 ? std(durations) : 0.0; digits=1))
        end
        jobs[current] = job
    end
    for r in q
        name = String(r.name)
        if name != current
            flush!()
            current = name
            empty!(recent); empty!(durations)
        end
        if builds === nothing
            push!(recent, (
                agent = String(r.agent_hostname), author = String(r.author), build = Int(r.number),
                commit = String(r.commit_prefix), date = iso_to_legacy_minute(String(r.created_at)),
                duration = Float64(r.duration_s), message = String(r.message), pipeline = String(r.pipeline),
                retry = Int(r.retry), state = String(r.state)))
        else
            key = "$(r.pipeline)#$(r.number)"
            haskey(builds, key) || (builds[key] = (commit = String(r.commit_prefix), author = String(r.author),
                                                    message = String(r.message), date = iso_to_legacy_minute(String(r.created_at))))
            push!(recent, (agent = String(r.agent_hostname), build = Int(r.number), duration = Float64(r.duration_s),
                           pipeline = String(r.pipeline), retry = Int(r.retry), state = String(r.state)))
        end
        push!(durations, Float64(r.duration_s))
    end
    flush!()
    return jobs
end

# With a window, only the commits of the builds in it
function coverage(db; since="", until="", changed_since=0)
    out = SortedDict{String,Any}()
    where, params = where_clause("", "", ""; seq_col="change_seq", changed_since)
    if !isempty(since) || !isempty(until)
        bwhere, bparams = where_clause("created_at", since, until)
        where *= (isempty(where) ? " WHERE " : " AND ") * "substr(commit_sha, 1, 8) IN (SELECT commit_prefix FROM builds" * bwhere * ")"
        append!(params, bparams)
    end
    for r in rows(db, "SELECT commit_sha, measured_at, codecov, coveralls FROM coverage" * where, params)
        out[String(r.commit_sha)] = SortedDict("coveralls" => js(r.coveralls), "codecov" => js(r.codecov), "date" => js(r.measured_at))
    end
    return out
end

"The timing extract: all history, with the per-job statistics."
timing_file(db) = SortedDict("coverage" => coverage(db), "generated_at" => generated_at(db, "timing"),
                             "jobs" => timing_jobs(db; stats=true))

"The API's timing window; `change_seq` is the cursor for the next incremental refresh."
function timing(db; since="", until="", changed_since=0)
    # The cursor is read before the rows: an ingest landing in between is
    # then fetched again by the next refresh rather than skipped for good
    seq = Store.current_seq(db)
    builds = Dict{String,Any}()
    jobs = timing_jobs(db; since, until, changed_since, builds)
    return OrderedDict(
        "generated_at" => generated_at(db, "timing"), "change_seq" => seq,
        "since" => since, "until" => until, "builds" => builds, "jobs" => jobs,
        "coverage" => changed_since > 0 ? coverage(db; changed_since) : coverage(db; since, until))
end

seconds_between(a, b) = (a === missing || b === missing) ? nothing : round((DateTime(String(b), Store.ISO_SECONDS) - DateTime(String(a), Store.ISO_SECONDS)).value / 1000; digits=1)

# Builds with their wall time and the queue wait of their jobs (time from
# runnable to started), newest first. Only builds fetched from the API have
# the timestamps; legacy rows are left out.
function timing_builds(db; since="")
    where, params = where_clause("b.created_at", since, "")
    builds = OrderedDict{Int,Any}()
    for b in rows(db, "SELECT id, pipeline, number, commit_prefix, author, message, state, source, created_at, started_at, finished_at, web_url " *
                      "FROM builds b" * where * (isempty(where) ? " WHERE" : " AND") * " b.started_at IS NOT NULL ORDER BY b.created_at DESC", params)
        builds[Int(b.id)] = OrderedDict{String,Any}(
            "pipeline" => String(b.pipeline), "build" => Int(b.number), "commit" => String(b.commit_prefix),
            "author" => String(b.author), "message" => String(b.message), "state" => jstr(b.state), "source" => jstr(b.source),
            "created_at" => String(b.created_at), "started_at" => jstr(b.started_at), "finished_at" => jstr(b.finished_at),
            "url" => js(b.web_url), "wall_s" => seconds_between(b.started_at, b.finished_at),
            "jobs" => 0, "run_total_s" => 0.0, "queue_waits" => Float64[])
    end
    isempty(builds) && return Any[]
    for j in rows(db, "SELECT build_id, duration_s, runnable_at, started_at FROM jobs WHERE build_id IN (SELECT value FROM json_each(?))",
                  (JSON3.write(collect(keys(builds))),))
        b = builds[Int(j.build_id)]
        b["jobs"] += 1
        b["run_total_s"] += Float64(j.duration_s)
        w = seconds_between(j.runnable_at, j.started_at)
        w === nothing || push!(b["queue_waits"], w)
    end
    for b in values(builds)
        w = sort!(b["queue_waits"])
        b["queue_median_s"] = isempty(w) ? nothing : round(median(w); digits=1)
        b["queue_max_s"] = isempty(w) ? nothing : w[end]
        b["queue_total_s"] = round(sum(w; init=0.0); digits=1)
        b["run_total_s"] = round(b["run_total_s"]; digits=1)
        delete!(b, "queue_waits")
    end
    return collect(values(builds))
end

# --- benchmarks --------------------------------------------------------------

date_path(path) = replace(path, "by_date/" => "")

const BENCH_METRICS = Dict("time" => "time_ns", "gctime" => "gctime_ns", "memory" => "memory_bytes", "allocs" => "allocs")

const BENCH_GROUP_COLUMNS = Dict("time" => ("geomean_ns", "count"), "gctime" => ("gctime_geomean_ns", "gctime_count"),
                                 "memory" => ("memory_geomean_bytes", "memory_count"), "allocs" => ("allocs_geomean", "allocs_count"))

# Per (report, group, statistic) geomean and count of a metric, as the
# fetcher summarized them
function bench_group_geomeans(db, metric; since="")
    geomean, count = BENCH_GROUP_COLUMNS[metric]
    isempty(since) && return rows(db, "SELECT report_id, grp, stat, $geomean AS geomean, $count AS count FROM bench_report_groups " *
                                      "WHERE stat IN ('minimum', 'mean') AND $count > 0")
    return rows(db, "SELECT g.report_id, g.grp, g.stat, g.$geomean AS geomean, g.$count AS count FROM bench_report_groups g " *
                    "JOIN bench_reports r ON r.id = g.report_id WHERE r.date >= ? AND g.stat IN ('minimum', 'mean') AND g.$count > 0", (since,))
end

function bench_summary(db; metric="time", since="")
    reports = rows(db, "SELECT id, date, path, commit_sha, baseline_date, report_total, report_regressions, report_improvements " *
                       "FROM bench_reports WHERE kind = 'daily'" * (isempty(since) ? "" : " AND date >= ?") * " ORDER BY date",
                   isempty(since) ? () : (since,))
    # The files carry the two legacy statistics; median and std stay in the database
    by_report = Dict{Int,Dict{String,Dict{String,Any}}}()
    for g in bench_group_geomeans(db, metric; since)
        d = get!(by_report, Int(g.report_id), Dict{String,Dict{String,Any}}())
        e = get!(d, String(g.grp), Dict{String,Any}())
        e["$(g.stat)_geomean_ns"] = Float64(g.geomean)
        e["$(g.stat)_count"] = Int(g.count)
    end
    out = Any[]
    for r in reports
        e = OrderedDict{String,Any}("date" => String(r.date), "date_path" => date_path(String(r.path)),
                                    "commit" => String(r.commit_sha), "by_group" => get(by_report, Int(r.id), Dict()))
        r.report_total === missing || (e["report_total"] = Int(r.report_total))
        r.report_regressions === missing || (e["report_regressions"] = Int(r.report_regressions))
        r.report_improvements === missing || (e["report_improvements"] = Int(r.report_improvements))
        r.baseline_date === missing || (e["report_baseline_date"] = String(r.baseline_date))
        push!(out, e)
    end
    return OrderedDict("generated_at" => generated_at(db, "benchmarks"), "metric" => metric, "reports" => out)
end

bench_groups(db) = String[String(r.grp) for r in rows(db, "SELECT DISTINCT grp FROM bench_names ORDER BY grp")]

# One group's detail: per statistic, every benchmark's series over the
# reports that have a summary row for the (group, statistic), aligned with
# `dates`. `since` bounds the report date; `metric` picks the estimate
# (time by default; gctime, memory and allocs exist where the report
# tarball was parsed, not for rows imported from the legacy files).
function bench_group(db, grp; since="", metric="time")
    column = BENCH_METRICS[metric]
    names = rows(db, "SELECT id, name FROM bench_names WHERE grp = ? ORDER BY name", (grp,))
    detail = OrderedDict{String,Any}()
    for stat in ("minimum", "mean")
        reports = rows(db, "SELECT r.id, r.date, r.path, r.commit_sha FROM bench_report_groups g JOIN bench_reports r ON r.id = g.report_id " *
                           "WHERE g.grp = ? AND g.stat = ? AND r.kind = 'daily'" * (isempty(since) ? "" : " AND r.date >= ?") * " ORDER BY r.date",
                       isempty(since) ? (grp, stat) : (grp, stat, since))
        ids = Int[Int(r.id) for r in reports]
        pos = Dict(id => i for (i, id) in enumerate(ids))
        series = OrderedDict{String,Vector{Union{Nothing,Float64}}}()
        bench_by_id = Dict{Int,Vector{Union{Nothing,Float64}}}()
        for n in names
            v = Vector{Union{Nothing,Float64}}(nothing, length(ids))
            series[String(n.name)] = v
            bench_by_id[Int(n.id)] = v
        end
        if !isempty(ids)
            # The report list is a JSON array parameter: a window is a few
            # reports out of hundreds, and the primary key serves the lookups
            for r in DBInterface.execute(db, "SELECT r.report_id, r.bench_id, r.$column AS value FROM bench_results r " *
                                             "WHERE r.stat = ? AND r.bench_id IN (SELECT id FROM bench_names WHERE grp = ?) " *
                                             "AND r.report_id IN (SELECT value FROM json_each(?))", (stat, grp, JSON3.write(ids)))
                i = get(pos, Int(r.report_id), nothing)
                (i === nothing || r.value === missing) && continue
                bench_by_id[Int(r.bench_id)][i] = Float64(r.value)
            end
        end
        detail[stat] = OrderedDict("benchmarks" => series,
                                   "dates" => [String(r.date) for r in reports],
                                   "date_paths" => [date_path(String(r.path)) for r in reports],
                                   "commits" => [String(r.commit_sha) for r in reports])
    end
    return detail
end

# Nanosoldier's verdicts (report.md) for the daily reports since a date:
# the benchmarks it flagged as regressions or improvements against the
# baseline, with the time and memory ratios.
function bench_verdicts(db; since="")
    where, params = where_clause("r.date", since, "")
    out = Any[]
    for v in rows(db, "SELECT r.date, r.path, r.commit_sha, r.baseline_date, n.grp, n.name, v.verdict, " *
                      "v.time_ratio, v.time_tolerance, v.memory_ratio, v.memory_tolerance " *
                      "FROM bench_verdicts v JOIN bench_reports r ON r.id = v.report_id JOIN bench_names n ON n.id = v.bench_id" *
                      where * (isempty(where) ? " WHERE" : " AND") * " r.kind = 'daily' AND v.verdict IN ('regression', 'improvement') " *
                      "ORDER BY r.date DESC, n.grp, n.name", params)
        push!(out, OrderedDict("date" => String(v.date), "date_path" => date_path(String(v.path)), "commit" => String(v.commit_sha),
                               "baseline_date" => js(v.baseline_date), "group" => String(v.grp), "name" => String(v.name),
                               "verdict" => String(v.verdict), "time_ratio" => js(v.time_ratio), "time_tolerance" => js(v.time_tolerance),
                               "memory_ratio" => js(v.memory_ratio), "memory_tolerance" => js(v.memory_tolerance)))
    end
    return OrderedDict("generated_at" => generated_at(db, "benchmarks"), "since" => since, "verdicts" => out)
end

# --- pkgeval -----------------------------------------------------------------

# Package names matching a prefix (case-insensitive), for a search box
function pkgeval_packages(db, q; limit=25)
    isempty(q) && return String[]
    return String[String(r.name) for r in rows(db, "SELECT name FROM packages WHERE name LIKE ? ESCAPE '\\' ORDER BY length(name), name LIMIT ?",
                                                (replace(q, "%" => "\\%", "_" => "\\_") * "%", limit))]
end

# A result's log on a farm report: the report's logs folder plus the
# package's own file name, or a full URL the farm gave for it. Nothing on
# reports without a logs folder, or when the package has no log.
function pkgeval_log_url(logs_url, name, log)
    log isa AbstractString && startswith(log, "https://") && return String(log)
    (logs_url === missing || isequal(log, "")) && return nothing
    return String(logs_url) * (log === missing ? String(name) * ".log" : String(log))
end

# One package's status on every daily report that has package rows
function pkgeval_package(db, name)
    history = Any[]
    for r in rows(db, "SELECT r.date, r.path, r.julia_version, r.logs_url, p.version, p.status, p.reason, p.duration_s, p.error, p.log " *
                      "FROM pkgeval_results p JOIN packages k ON k.id = p.package_id JOIN pkgeval_reports r ON r.id = p.report_id " *
                      "WHERE k.name = ? AND r.kind = 'daily' ORDER BY r.date", (name,))
        push!(history, OrderedDict("date" => String(r.date), "date_path" => date_path(String(r.path)), "julia" => String(r.julia_version),
                                   "version" => js(r.version), "status" => String(r.status), "reason" => js(r.reason),
                                   "duration_s" => js(r.duration_s), "error" => js(r.error),
                                   "log" => pkgeval_log_url(r.logs_url, name, r.log)))
    end
    return OrderedDict("name" => name, "history" => history)
end

# The farm's failure signatures of one report (the newest that has them by
# default): failing packages grouped by a shared error line, most common
# first. Each group carries on how many of the last few reports before it a
# group had the same key, so a new cause stands out.
const PKGEVAL_SIGNATURE_HISTORY = 7

function pkgeval_signatures(db, path="")
    r = if isempty(path)
        rows(db, "SELECT id, date, path, signatures_hard, signatures_lines, logs_url FROM pkgeval_reports " *
                 "WHERE kind = 'daily' AND signatures_hard IS NOT NULL ORDER BY date DESC LIMIT 1")
    else
        rows(db, "SELECT id, date, path, signatures_hard, signatures_lines, logs_url FROM pkgeval_reports " *
                 "WHERE path = ? AND signatures_hard IS NOT NULL", ("by_date/" * path,))
    end
    isempty(r) && return nothing
    r = r[1]
    previous = rows(db, "SELECT id, date FROM pkgeval_reports WHERE kind = 'daily' AND signatures_hard IS NOT NULL AND date < ? " *
                        "ORDER BY date DESC LIMIT ?", (String(r.date), PKGEVAL_SIGNATURE_HISTORY))
    seen = Dict{String,Int}()
    for x in rows(db, "SELECT DISTINCT report_id, key FROM pkgeval_signatures WHERE report_id IN (SELECT value FROM json_each(?))",
                  (JSON3.write([Int(p.id) for p in previous]),))
        seen[String(x.key)] = get(seen, String(x.key), 0) + 1
    end
    # The grouped packages' own error lines and logs
    failed = Dict(String(x.name) => x for x in rows(db, "SELECT k.name, p.error, p.log FROM pkgeval_results p JOIN packages k ON k.id = p.package_id " *
                                                        "WHERE p.report_id = ? AND p.error IS NOT NULL", (Int(r.id),)))
    clusters = Any[]
    for x in rows(db, "SELECT rank, label, key, n, packages FROM pkgeval_signatures WHERE report_id = ? ORDER BY rank", (Int(r.id),))
        packages = Any[]
        for name in JSON3.read(String(x.packages))
            f = get(failed, name, nothing)
            p = OrderedDict{String,Any}("name" => String(name), "log" => pkgeval_log_url(r.logs_url, name, f === nothing ? missing : f.log))
            # Most lines repeat the label word for word; only the others are sent
            f === nothing || f.error == x.label || (p["error"] = String(f.error))
            push!(packages, p)
        end
        push!(clusters, OrderedDict("rank" => Int(x.rank), "label" => String(x.label), "key" => String(x.key),
                                    "n" => Int(x.n), "seen" => get(seen, String(x.key), 0), "packages" => packages))
    end
    return OrderedDict("date" => String(r.date), "date_path" => date_path(String(r.path)),
                       "hard" => Int(r.signatures_hard), "lines" => Int(r.signatures_lines),
                       "previous_reports" => length(previous), "clusters" => clusters)
end

# Status and reason counts of one report (the newest with package rows by default)
function pkgeval_reasons(db, path="")
    r = if isempty(path)
        rows(db, "SELECT r.id, r.date, r.path FROM pkgeval_reports r WHERE r.kind = 'daily' AND EXISTS " *
                 "(SELECT 1 FROM pkgeval_reasons x WHERE x.report_id = r.id) ORDER BY r.date DESC LIMIT 1")
    else
        rows(db, "SELECT id, date, path FROM pkgeval_reports WHERE path = ?", ("by_date/" * path,))
    end
    isempty(r) && return nothing
    reasons = [OrderedDict("status" => String(x.status), "reason" => String(x.reason), "count" => Int(x.count))
               for x in rows(db, "SELECT status, reason, count FROM pkgeval_reasons WHERE report_id = ? ORDER BY count DESC", (Int(r[1].id),))]
    return OrderedDict("date" => String(r[1].date), "date_path" => date_path(String(r[1].path)), "reasons" => reasons)
end

# Packages that did not pass the newest report with package rows, ranked by
# their downloads over the last `days` days of rollups: the failures that
# matter most. `rank` is the package's place among every package by the
# same downloads, so a caller can say "the 12th most downloaded package".
# Alongside: how many of the `top_n` most downloaded are not passing, the
# share of downloads going to passing packages (with a history over the
# reports of the past year, weighted by today's downloads), and the
# packages that passed the previous report but not this one. Each listed
# package carries how long it has been failing (`failing_runs`). The weighting
# counts the `PKGEVAL_WEIGHT_N` most downloaded packages, which carry
# nearly all downloads; over every package the year's history takes five
# seconds instead of under one.
const PKGEVAL_TOP_N = 100
const PKGEVAL_WEIGHT_N = 2000

# Each package's current run of failures: the first daily report after the
# last one it passed (or its first report with package rows, when it never
# passed; `last_passed` is then null and the run may be longer), and how
# many reports the run spans
function failing_runs(db, names)
    out = Dict{String,Any}()
    isempty(names) && return out
    for r in rows(db, "WITH k AS (SELECT id, name FROM packages WHERE name IN (SELECT value FROM json_each(?))), " *
                      "h AS (SELECT k.name, r.date, p.status FROM k JOIN pkgeval_results p ON p.package_id = k.id " *
                      "JOIN pkgeval_reports r ON r.id = p.report_id WHERE r.kind = 'daily'), " *
                      "ok AS (SELECT name, MAX(date) AS d FROM h WHERE status = 'ok' GROUP BY name) " *
                      "SELECT h.name, MIN(h.date) AS since, COUNT(*) AS n, ok.d AS last_passed FROM h LEFT JOIN ok ON ok.name = h.name " *
                      "WHERE ok.d IS NULL OR h.date > ok.d GROUP BY h.name", (JSON3.write(names),))
        out[String(r.name)] = Dict("failing_since" => String(r.since), "failing_reports" => Int(r.n), "last_passed" => js(r.last_passed))
    end
    return out
end

# The newest two daily reports with package rows, newest first
pkgeval_latest_reports(db) = rows(db, "SELECT r.id, r.date, r.path, r.logs_url FROM pkgeval_reports r WHERE r.kind = 'daily' AND EXISTS " *
                                      "(SELECT 1 FROM pkgeval_results x WHERE x.report_id = r.id) ORDER BY r.date DESC LIMIT 2")

# Downloads per registry package name over the last `days` days of rollups,
# ranked by the client's downloads, with the window; nothing without rollups.
# Summing the window's rollups is the slow part, so callers run it once, and
# a ranking is kept until the downloads change. The sequence is read first, so
# a ranking is never kept under a sequence newer than what it read.
const RANKINGS = Dict{Tuple{String,Int,String},Tuple{Int,Any}}()
const RANKINGS_LOCK = ReentrantLock()

function pkgeval_ranking(db, days, client)
    # An in-memory database has no name to key it by
    (db.file in ("", ":memory:") || SQLite.intransaction(db)) && return pkgeval_ranking_uncached(db, days, client)
    key = (db.file, days, client)
    seq = Store.source_seq(db, "packages")
    hit = lock(() -> get(RANKINGS, key, nothing), RANKINGS_LOCK)
    hit !== nothing && hit[1] == seq && return hit[2]
    r = pkgeval_ranking_uncached(db, days, client)
    lock(RANKINGS_LOCK) do
        # Any days value can be asked for, so only a few rankings are kept
        !haskey(RANKINGS, key) && length(RANKINGS) >= 8 && empty!(RANKINGS)
        RANKINGS[key] = (seq, r)
    end
    return r
end

function pkgeval_ranking_uncached(db, days, client)
    last = rows(db, "SELECT MAX(date) AS d FROM dl_packages")
    (isempty(last) || last[1].d === missing) && return nothing
    until = String(last[1].d)
    since = Dates.format(Date(until) - Day(days - 1), dateformat"yyyy-mm-dd")
    metric = client == "all" ? "total" : client
    ranking = rows(db, "WITH dl AS (SELECT g.name, SUM(d.request_count) AS total, " *
                       "SUM(CASE WHEN d.client_type = 'user' THEN d.request_count ELSE 0 END) AS user, " *
                       "SUM(CASE WHEN d.client_type = 'ci' THEN d.request_count ELSE 0 END) AS ci " *
                       "FROM dl_packages d JOIN dl_package_uuids u ON u.id = d.package_id JOIN registry_packages g ON g.uuid = u.uuid " *
                       "WHERE d.date >= ? AND d.date <= ? GROUP BY g.name) " *
                       "SELECT name, total, user, ci, RANK() OVER (ORDER BY $metric DESC) AS rank FROM dl ORDER BY rank", (since, until))
    return (; since, until, metric, ranking)
end

function pkgeval_popular(db; days=30, limit=50, client="user", statuses=("fail", "crash", "skip", "kill"))
    reports = pkgeval_latest_reports(db)
    isempty(reports) && return nothing
    r = pkgeval_ranking(db, days, client)
    r === nothing && return nothing
    (; since, until, metric, ranking) = r
    report_id = Int(reports[1].id)
    # The queries below read the ranking back as a JSON parameter
    ranked_json(n=length(ranking)) = JSON3.write([(String(r.name), Int(r.total), Int(r.user), Int(r.ci), Int(r.rank)) for r in ranking if r.rank <= n])
    all_ranked = ranked_json()
    dl = "WITH ranked AS (SELECT value ->> 0 AS name, value ->> 1 AS total, value ->> 2 AS user, value ->> 3 AS ci, " *
         "value ->> 4 AS rank FROM json_each(?)) "
    logs_url = reports[1].logs_url
    packages = [OrderedDict("rank" => Int(r.rank), "name" => String(r.name), "status" => String(r.status), "reason" => js(r.reason),
                            "version" => js(r.version), "all" => Int(r.total), "user" => Int(r.user), "ci" => Int(r.ci),
                            "error" => js(r.error), "log" => pkgeval_log_url(logs_url, r.name, r.log))
                for r in rows(db, dl * "SELECT ranked.rank, k.name, p.status, p.reason, p.version, p.error, p.log, ranked.total, ranked.user, ranked.ci " *
                                  "FROM ranked CROSS JOIN packages k ON k.name = ranked.name CROSS JOIN pkgeval_results p ON p.package_id = k.id " *
                                  "WHERE p.report_id = ? AND p.status IN (SELECT value FROM json_each(?)) " *
                                  "ORDER BY ranked.rank, p.package_id LIMIT ?", (all_ranked, report_id, JSON3.write(collect(statuses)), limit))]
    # How long each has been failing
    runs = failing_runs(db, [p["name"] for p in packages])
    for p in packages
        merge!(p, get(runs, p["name"], Dict("failing_since" => nothing, "failing_reports" => 0, "last_passed" => nothing)))
    end
    # Of the top N by these downloads that the report tested, how many are not ok
    top = rows(db, dl * "SELECT COUNT(*) AS tested, SUM(CASE WHEN p.status != 'ok' THEN 1 ELSE 0 END) AS not_ok " *
                        "FROM ranked CROSS JOIN packages k ON k.name = ranked.name CROSS JOIN pkgeval_results p ON p.package_id = k.id AND p.report_id = ? " *
                        "WHERE ranked.rank <= ?", (ranked_json(PKGEVAL_TOP_N), report_id, PKGEVAL_TOP_N))[1]
    # Downloads to tested packages, and the share of them going to passing ones
    w = rows(db, dl * "SELECT SUM(ranked.$metric) AS total, SUM(CASE WHEN p.status = 'ok' THEN ranked.$metric ELSE 0 END) AS ok " *
                      "FROM ranked CROSS JOIN packages k ON k.name = ranked.name CROSS JOIN pkgeval_results p ON p.package_id = k.id AND p.report_id = ? " *
                      "WHERE ranked.rank <= ?", (ranked_json(PKGEVAL_WEIGHT_N), report_id, PKGEVAL_WEIGHT_N))[1]
    pass_pct(x) = x.total === missing || x.total == 0 ? nothing : round(100 * Float64(x.ok) / Float64(x.total); digits=1)
    # The same share on every report of the past year, weighted by today's downloads
    year_ago = Dates.format(Date(String(reports[1].date)) - Year(1), dateformat"yyyy-mm-dd")
    # Each report's results are looked up by key, so the year's rows are never scanned
    history = [OrderedDict("date" => String(r.date), "pass_pct" => pass_pct(r))
               for r in rows(db, dl * ", top AS MATERIALIZED (SELECT k.id, ranked.$metric AS n FROM ranked JOIN packages k ON k.name = ranked.name WHERE ranked.rank <= ?) " *
                                      "SELECT r.date, SUM(top.n) AS total, SUM(CASE WHEN p.status = 'ok' THEN top.n ELSE 0 END) AS ok " *
                                      "FROM pkgeval_reports r CROSS JOIN top CROSS JOIN pkgeval_results p ON p.report_id = r.id AND p.package_id = top.id " *
                                      "WHERE r.kind = 'daily' AND r.date >= ? GROUP BY r.id ORDER BY r.date",
                                  (ranked_json(PKGEVAL_WEIGHT_N), PKGEVAL_WEIGHT_N, year_ago))]
    # Passed the previous report, not this one: the nightly breakage. A skip is the package being left out, not broken.
    newly_broken = Any[]
    n_broken = nothing
    previous = nothing
    if length(reports) == 2
        previous = String(reports[2].date)
        n_broken = Int(rows(db, "SELECT COUNT(*) AS n FROM pkgeval_results p JOIN pkgeval_results q ON q.package_id = p.package_id AND q.report_id = ? " *
                                "WHERE p.report_id = ? AND p.status NOT IN ('ok', 'skip') AND q.status = 'ok'", (Int(reports[2].id), report_id))[1].n)
        newly_broken = [OrderedDict("rank" => Int(r.rank), "name" => String(r.name), "status" => String(r.status), "reason" => js(r.reason),
                                    "user" => Int(r.user), "error" => js(r.error), "log" => pkgeval_log_url(logs_url, r.name, r.log))
                        for r in rows(db, dl * "SELECT ranked.rank, k.name, p.status, p.reason, p.error, p.log, ranked.user " *
                                          "FROM ranked CROSS JOIN packages k ON k.name = ranked.name CROSS JOIN pkgeval_results p ON p.package_id = k.id " *
                                          "JOIN pkgeval_results q ON q.package_id = p.package_id AND q.report_id = ? " *
                                          "WHERE p.report_id = ? AND p.status NOT IN ('ok', 'skip') AND q.status = 'ok' ORDER BY ranked.rank, p.package_id LIMIT ?",
                                      (all_ranked, Int(reports[2].id), report_id, limit))]
    end
    return OrderedDict("date" => String(reports[1].date), "date_path" => date_path(String(reports[1].path)),
                       "days" => days, "since" => since, "until" => until, "client" => client, "packages" => packages,
                       "top_n" => PKGEVAL_TOP_N, "top_tested" => Int(top.tested), "top_not_ok" => top.not_ok === missing ? 0 : Int(top.not_ok),
                       "weight_n" => PKGEVAL_WEIGHT_N, "weighted_pass_pct" => pass_pct(w), "history" => history,
                       "previous_date" => previous, "newly_broken_count" => n_broken, "newly_broken" => newly_broken)
end

# Every package that did not pass the newest report for one of `reasons`
# (precompile, test_errors, time_limit, ...), by download rank; packages
# without downloads in the window come last, by name. Each carries how long
# it has been failing.
function pkgeval_failures(db; reasons, days=30, client="user")
    reports = pkgeval_latest_reports(db)
    isempty(reports) && return nothing
    r = pkgeval_ranking(db, days, client)
    r === nothing && return nothing
    report_id = Int(reports[1].id)
    ranked = Dict(String(x.name) => x for x in r.ranking)
    packages = OrderedDict{String,Any}[]
    for x in rows(db, "SELECT k.name, p.status, p.reason, p.version, p.error, p.log FROM pkgeval_results p JOIN packages k ON k.id = p.package_id " *
                      "WHERE p.report_id = ? AND p.status != 'ok' AND p.reason IN (SELECT value FROM json_each(?))",
                      (report_id, JSON3.write(reasons)))
        name = String(x.name)
        d = get(ranked, name, nothing)
        push!(packages, OrderedDict("rank" => d === nothing ? nothing : Int(d.rank), "name" => name, "status" => String(x.status),
                                    "reason" => js(x.reason), "version" => js(x.version),
                                    "all" => d === nothing ? 0 : Int(d.total), "user" => d === nothing ? 0 : Int(d.user),
                                    "ci" => d === nothing ? 0 : Int(d.ci), "error" => js(x.error),
                                    "log" => pkgeval_log_url(reports[1].logs_url, name, x.log)))
    end
    sort!(packages; by=p -> (p["rank"] === nothing, something(p["rank"], 0), p["name"]))
    runs = failing_runs(db, [p["name"] for p in packages])
    for p in packages
        merge!(p, get(runs, p["name"], Dict("failing_since" => nothing, "failing_reports" => 0, "last_passed" => nothing)))
    end
    return OrderedDict("date" => String(reports[1].date), "date_path" => date_path(String(reports[1].path)), "reasons" => reasons,
                       "days" => days, "since" => r.since, "until" => r.until, "client" => client, "packages" => packages)
end

# Packages whose pass/fail state flipped on a daily report within the last
# `days` days, and stayed flipped. Hundreds of packages flip between any
# two reports, mostly from flaky tests, so a flip counts only when the
# package held its old state on the `sustain` reports before (it was not
# already flapping) and its new state on the `sustain` from the flip on.
# A flip too recent to have that many reports after it, and not undone yet,
# is `pending`. Skipped packages were not tested, so a skip is no
# observation. Per report: the sustained and pending breaks and fixes, every
# flip (`raw_*`), the commit range and the days since the report before
# (a long gap spans many commits). Per change: the package, the states
# either side, where it is now, its download rank, and `flips`, how often
# it changed state over the last PKGEVAL_FLAKY_REPORTS reports.
const PKGEVAL_FLAKY_REPORTS = 30

function pkgeval_changes(db; days=30, sustain=2, client="user")
    reports = rows(db, "SELECT r.id, r.date, r.path, r.commit_sha, r.logs_url FROM pkgeval_reports r WHERE r.kind = 'daily' AND r.date != '' AND EXISTS " *
                       "(SELECT 1 FROM pkgeval_results x WHERE x.report_id = r.id) ORDER BY r.date")
    n = length(reports)
    n < 2 && return nothing
    last_date = Date(String(reports[n].date))
    w = something(findfirst(r -> Date(String(r.date)) > last_date - Day(days), reports), n)
    w = max(w, 2)
    lo = max(1, min(w - sustain, n - PKGEVAL_FLAKY_REPORTS + 1))
    idx = Dict(Int(reports[i].id) => i for i in lo:n)
    obs = Dict{Int,Vector{Tuple{Int,Bool,String,Union{String,Nothing}}}}()
    for r in rows(db, "SELECT report_id, package_id, status, reason FROM pkgeval_results " *
                      "WHERE report_id IN (SELECT value FROM json_each(?)) AND status != 'skip'", (JSON3.write(collect(keys(idx))),))
        status = String(r.status)
        push!(get!(() -> [], obs, Int(r.package_id)), (idx[Int(r.report_id)], status == "ok", status, r.reason === missing ? nothing : String(r.reason)))
    end
    counts = Dict(i => OrderedDict("breaks" => 0, "fixes" => 0, "pending_breaks" => 0, "pending_fixes" => 0, "raw_breaks" => 0, "raw_fixes" => 0)
                  for i in w:n)
    changes = Any[]
    for (pkg, o) in obs
        sort!(o; by=first)
        flips = count(k -> o[k][2] != o[k-1][2] && o[k][1] > n - PKGEVAL_FLAKY_REPORTS, 2:length(o))
        for k in 2:length(o)
            i, now_ok = o[k][1], o[k][2]
            (i < w || now_ok == o[k-1][2]) && continue
            kind = now_ok ? "fixes" : "breaks"
            counts[i]["raw_" * kind] += 1
            before = o[max(1, k - sustain):k-1]
            (length(before) == sustain && all(x -> x[2] != now_ok, before)) || continue
            after = o[k:min(end, k + sustain - 1)]
            all(x -> x[2] == now_ok, after) || continue
            pending = length(after) < sustain
            counts[i][pending ? "pending_" * kind : kind] += 1
            push!(changes, (; pkg, i, kind, pending, from=o[k-1], to=o[k], now=o[end], flips))
        end
    end
    names = Dict(Int(r.id) => String(r.name) for r in rows(db, "SELECT id, name FROM packages WHERE id IN (SELECT value FROM json_each(?))",
                                                            (JSON3.write(unique(c.pkg for c in changes)),)))
    # The failure each change is about (the one it began, or the one it
    # ended): its error line and log, read for just those results
    failure(c) = c.kind == "breaks" ? c.to[1] : c.from[1]
    details = Dict((Int(x.report_id), Int(x.package_id)) => x
                   for x in rows(db, "SELECT p.report_id, p.package_id, p.error, p.log FROM json_each(?) j JOIN pkgeval_results p " *
                                     "ON p.report_id = j.value ->> 0 AND p.package_id = j.value ->> 1",
                                 (JSON3.write([(Int(reports[failure(c)].id), c.pkg) for c in changes]),)))
    r = pkgeval_ranking(db, 30, client)
    ranked = r === nothing ? Dict() : Dict(String(x.name) => x for x in r.ranking)
    out_changes = Any[]
    for c in sort(changes; by=c -> (-c.i, c.kind, names[c.pkg]))
        d = get(ranked, names[c.pkg], nothing)
        f = reports[failure(c)]
        x = get(details, (Int(f.id), c.pkg), nothing)
        push!(out_changes, OrderedDict("date" => String(reports[c.i].date), "name" => names[c.pkg], "kind" => c.kind == "breaks" ? "broke" : "fixed",
                                       "pending" => c.pending, "from_status" => c.from[3], "from_reason" => c.from[4],
                                       "to_status" => c.to[3], "to_reason" => c.to[4], "now_status" => c.now[3], "now_reason" => c.now[4],
                                       "now_date" => String(reports[c.now[1]].date), "flips" => c.flips,
                                       "rank" => d === nothing ? nothing : Int(d.rank), "user" => d === nothing ? 0 : Int(d.user),
                                       "error" => x === nothing ? nothing : js(x.error),
                                       "log" => x === nothing ? nothing : pkgeval_log_url(f.logs_url, names[c.pkg], x.log)))
    end
    out_reports = [OrderedDict("date" => String(reports[i].date), "date_path" => date_path(String(reports[i].path)),
                               "commit" => String(reports[i].commit_sha), "prev_commit" => String(reports[i-1].commit_sha),
                               "prev_date" => String(reports[i-1].date),
                               "gap_days" => Dates.value(Date(String(reports[i].date)) - Date(String(reports[i-1].date))), counts[i]...)
                   for i in w:n]
    return OrderedDict("days" => days, "sustain" => sustain, "flaky_reports" => min(PKGEVAL_FLAKY_REPORTS, n),
                       "downloads_since" => r === nothing ? nothing : r.since, "downloads_until" => r === nothing ? nothing : r.until,
                       "client" => client, "reports" => out_reports, "changes" => out_changes)
end

# A flat shields.io-style badge with the Julia logo, for a README. Text widths are
# estimated, at 11px Verdana.
function badge_svg(label, message, color)
    w(s) = 7 * length(s) + 10
    lw, mw = w(label) + 17, w(message)
    return """<svg xmlns="http://www.w3.org/2000/svg" width="$(lw + mw)" height="20" role="img" aria-label="$label: $message">
    <title>$label: $message</title><linearGradient id="s" x2="0" y2="100%"><stop offset="0" stop-color="#bbb" stop-opacity=".1"/><stop offset="1" stop-opacity=".1"/></linearGradient>
    <clipPath id="r"><rect width="$(lw + mw)" height="20" rx="3" fill="#fff"/></clipPath>
    <g clip-path="url(#r)"><rect width="$lw" height="20" fill="#555"/><rect x="$lw" width="$mw" height="20" fill="$color"/><rect width="$(lw + mw)" height="20" fill="url(#s)"/></g>
    <circle cx="12" cy="6.3" r="3.2" fill="#389826"/><circle cx="8.3" cy="12.7" r="3.2" fill="#cb3c33"/><circle cx="15.7" cy="12.7" r="3.2" fill="#9558b2"/>
    <g fill="#fff" text-anchor="middle" font-family="Verdana,Geneva,DejaVu Sans,sans-serif" font-size="11">
    <text x="$((lw + 17) / 2)" y="14">$label</text><text x="$(lw + mw / 2)" y="14">$message</text></g></svg>
    """
end

const PKGEVAL_BADGES = Dict("passing" => "#4c1", "failing" => "#e05d44", "flaky" => "#dfb317", "skipped" => "#9f9f9f")
# The flips over the last PKGEVAL_FLAKY_REPORTS reports that make a package flaky, as on the site
const PKGEVAL_FLAKY_FLIPS = 4

# The badge state of every package on the newest daily report: flaky if it flipped
# between passing and not often enough over the recent reports, else whether its newest
# test passed. Skips are not tests, so a package only ever skipped is "skipped".
# With `name`, only that package's state.
function pkgeval_badge_states(db; name=nothing)
    reports = [Int(r.id) for r in rows(db, "SELECT r.id FROM pkgeval_reports r WHERE r.kind = 'daily' AND r.date != '' AND EXISTS " *
                                           "(SELECT 1 FROM pkgeval_results x WHERE x.report_id = r.id) ORDER BY r.date DESC LIMIT ?",
                                       (PKGEVAL_FLAKY_REPORTS,))]
    isempty(reports) && return Dict{String,String}()
    order = Dict(id => i for (i, id) in enumerate(reverse(reports)))
    obs = Dict{String,Vector{Tuple{Int,Bool}}}()
    for r in rows(db, "SELECT p.name, x.report_id, x.status FROM pkgeval_results x JOIN packages p ON p.id = x.package_id " *
                      "WHERE x.report_id IN (SELECT value FROM json_each(?)) " *
                      "AND x.package_id IN (SELECT package_id FROM pkgeval_results WHERE report_id = ?)" *
                      (name === nothing ? "" : " AND p.name = ?"),
                  name === nothing ? (JSON3.write(reports), reports[1]) : (JSON3.write(reports), reports[1], name))
        o = get!(() -> Tuple{Int,Bool}[], obs, String(r.name))
        String(r.status) == "skip" || push!(o, (order[Int(r.report_id)], String(r.status) == "ok"))
    end
    return Dict(name => begin
        sort!(o; by=first)
        flips = count(k -> o[k][2] != o[k-1][2], 2:length(o))
        isempty(o) ? "skipped" : flips >= PKGEVAL_FLAKY_FLIPS ? "flaky" : o[end][2] ? "passing" : "failing"
    end for (name, o) in obs)
end

function pkgeval(db)
    # The reasons behind each report's counts, for the reports that have them
    # (2024-02 on): status => reason => packages, passing ones left out
    reasons = Dict{Int,OrderedDict{String,OrderedDict{String,Int}}}()
    for x in rows(db, "SELECT x.report_id, x.status, x.reason, x.count FROM pkgeval_reasons x JOIN pkgeval_reports r ON r.id = x.report_id " *
                      "WHERE r.kind = 'daily' AND x.status != 'ok' AND x.reason != '' ORDER BY x.report_id, x.status, x.count DESC, x.reason")
        by_status = get!(() -> OrderedDict{String,OrderedDict{String,Int}}(), reasons, Int(x.report_id))
        get!(() -> OrderedDict{String,Int}(), by_status, String(x.status))[String(x.reason)] = Int(x.count)
    end
    reports = Any[]
    for r in rows(db, "SELECT id, date, path, commit_sha, julia_version, total, ok, fail, crash, skip, kill " *
                      "FROM pkgeval_reports WHERE kind = 'daily' ORDER BY date")
        report = OrderedDict{String,Any}("date" => String(r.date), "date_path" => date_path(String(r.path)),
                                         "total" => Int(r.total), "ok" => Int(r.ok), "fail" => Int(r.fail), "crash" => Int(r.crash),
                                         "skip" => Int(r.skip), "kill" => Int(r.kill), "version" => String(r.julia_version),
                                         "commit" => first(String(r.commit_sha), 8))
        haskey(reasons, Int(r.id)) && (report["reasons"] = reasons[Int(r.id)])
        push!(reports, report)
    end
    return OrderedDict("generated_at" => generated_at(db, "pkgeval"), "reports" => reports)
end

# --- ttfx --------------------------------------------------------------------

# The first TTFX_RESULT_METRICS come from the job's results (ttfx_results, as many as
# the job's n_metrics), the rest from its trace logs (ttfx_traces)
const TTFX_METRICS = ["precompile", "load", "run", "warm", "load_gcoff", "run_gcoff", "warm_gcoff", "invalidated",
                      "load_stdlibs", "precompile_stdlibs", "run_stdlibs", "startup_load",
                      "precompile_instructions", "load_instructions", "run_instructions",
                      "precompile_cycles", "load_cycles", "run_cycles", "warm_run", "warm_run_gcoff", "recompiled", "recompile_s"]
const TTFX_RESULT_METRICS = 20
# Measured once per job rather than per task (ttfx_startup), in each build's `startup`
# The two times, in seconds, then the whole process's instructions and cycles of each
const TTFX_STARTUP_METRICS = ["startup", "startup_repl", "startup_instructions", "startup_repl_instructions",
                              "startup_cycles", "startup_repl_cycles"]
const TTFX_STARTUP_COLS = join(TTFX_STARTUP_METRICS, ", ")
startup_values(r) = Any[js(getproperty(r, Symbol(m))) for m in TTFX_STARTUP_METRICS]

# Each job's startup values per arm, in the order of TTFX_STARTUP_METRICS; `where` limits the jobs
function ttfx_startup_values(db, where="", params=())
    out = Dict{String,Dict{String,Any}}()
    for r in rows(db, "SELECT job_uuid, arm, $TTFX_STARTUP_COLS FROM ttfx_startup$where", params)
        r.startup === missing && r.startup_repl === missing && continue
        get!(out, String(r.job_uuid), Dict{String,Any}())[String(r.arm)] = startup_values(r)
    end
    return out
end

# One job's startup values for the arm it reports, nothing when it has none
function ttfx_job_startup(db, uuid)
    r = rows(db, "SELECT $(join("s." .* TTFX_STARTUP_METRICS, ", ")) FROM ttfx_startup s JOIN ttfx_jobs j ON j.job_uuid = s.job_uuid " *
                 "WHERE s.job_uuid = ? AND s.arm = coalesce(j.selected_arm, 'head')", (uuid,))
    return isempty(r) ? nothing : startup_values(r[1])
end

# The columns ttfx_results has. The API server opens the database read-only, so a column
# added in a deploy only exists once the fetcher's next ingest has migrated it; until
# then its values read as null.
ttfx_result_columns(db) = Set(String(r.name) for r in rows(db, "PRAGMA table_info(ttfx_results)"))
ttfx_result_select(db, metrics) = (have = ttfx_result_columns(db); join([m in have ? m : "NULL AS $m" for m in metrics], ", "))
# The same for the manifest tables, which the migration adds with this column
ttfx_has_manifests(db) = any(r -> String(r.name) == "manifest_state", rows(db, "PRAGMA table_info(ttfx_jobs)"))

# Per job, the tasks whose packages differ from those of the previous job of its kind
# that has manifests. A task new in the job has nothing to differ from.
function ttfx_packages_changed(db, since)
    out = Dict{String,Vector{String}}()
    ttfx_has_manifests(db) || return out
    sql = "WITH m AS (SELECT job_uuid, build_created_at, lag(job_uuid) OVER (PARTITION BY kind ORDER BY build_created_at, build) AS prev " *
          "FROM ttfx_jobs WHERE manifest_state = 'ok') " *
          "SELECT m.job_uuid, p.task FROM m JOIN ttfx_packages p ON p.job_uuid = m.job_uuid " *
          "JOIN ttfx_packages q ON q.job_uuid = m.prev AND q.task = p.task WHERE p.set_id != q.set_id" *
          (isempty(since) ? "" : " AND m.build_created_at >= ?") * " ORDER BY p.task"
    for r in rows(db, sql, isempty(since) ? () : (since,))
        push!(get!(out, String(r.job_uuid), String[]), String(r.task))
    end
    return out
end

# What changed between two sets of packages (name => version)
function ttfx_package_diff(was, now)
    changed = [OrderedDict("name" => k, "from" => was[k], "to" => v) for (k, v) in sort!(collect(now)) if haskey(was, k) && was[k] != v]
    added = [OrderedDict("name" => k, "version" => v) for (k, v) in sort!(collect(now)) if !haskey(was, k)]
    removed = [OrderedDict("name" => k, "version" => v) for (k, v) in sort!(collect(was)) if !haskey(now, k)]
    return OrderedDict("changed" => changed, "added" => added, "removed" => removed)
end

function ttfx(db; since="")
    where, params = where_clause("build_created_at", since, "")
    # The per-task tables are read for the window's jobs alone
    windowed = isempty(where) ? "" : " WHERE job_uuid IN (SELECT job_uuid FROM ttfx_jobs$where)"
    results = Dict{String,Dict{String,Any}}()
    cols = ttfx_result_select(db, TTFX_METRICS[1:TTFX_RESULT_METRICS])
    for r in rows(db, "SELECT job_uuid, task, $cols FROM ttfx_results" * windowed, params)
        vals = Any[js(getproperty(r, Symbol(m))) for m in TTFX_METRICS[1:TTFX_RESULT_METRICS]]
        get!(results, String(r.job_uuid), Dict{String,Any}())[String(r.task)] = vals
    end
    traces = Dict{String,Dict{String,Any}}()
    for r in rows(db, "SELECT job_uuid, task, recompiled, recompile_s FROM ttfx_traces" * windowed, params)
        get!(traces, String(r.job_uuid), Dict{String,Any}())[String(r.task)] = Any[Int(r.recompiled), Float64(r.recompile_s)]
    end
    # A job's results cut to the metrics it recorded, then its trace values when it has them
    function task_values(v, n, tr)
        vals = v[1:min(n, TTFX_RESULT_METRICS)]
        tr === nothing && return vals
        return Any[vals; fill(nothing, TTFX_RESULT_METRICS - length(vals)); tr]
    end
    startup = ttfx_startup_values(db, windowed, params)
    packages_changed = ttfx_packages_changed(db, since)
    failures = Dict{String,Dict{String,String}}()
    for r in rows(db, "SELECT job_uuid, task, error FROM ttfx_failures" * windowed, params)
        get!(failures, String(r.job_uuid), Dict{String,String}())[String(r.task)] = String(r.error)
    end
    # An optimized build's job measures the regular build of the same
    # commit beside it, interleaved (arm `base`); its time metrics per task come from the
    # samples, reduced as fetch_ttfx.jl reduces the head arm's into ttfx_results
    bases = Dict{String,Dict{String,Any}}()
    paired_where = where * (isempty(where) ? " WHERE" : " AND") * " kind = 'opt'"
    let samples = Dict{Tuple{String,String},Vector{Any}}()
        for r in rows(db, "SELECT job_uuid, task, precompile_s, load_s, run_s, total_s, load_gcoff_s, run_gcoff_s, total_gcoff_s " *
                          "FROM ttfx_samples WHERE arm = 'base' AND status = 'ok' AND job_uuid IN (SELECT job_uuid FROM ttfx_jobs$paired_where)", params)
            push!(get!(samples, (String(r.job_uuid), String(r.task)), Any[]), r)
        end
        arr(x) = x === missing ? Float64[] : Float64.(JSON3.read(String(x)))
        nanmin(v) = isempty(v) ? nothing : round(minimum(v); digits=3)
        first_of(rs, col) = nanmin([a[1] for a in (arr(getproperty(r, col)) for r in rs) if !isempty(a)])
        warm_of(rs, col) = nanmin([minimum(a[2:end]) for a in (arr(getproperty(r, col)) for r in rs) if length(a) >= 2])
        # In the order of TTFX_METRICS, with nothing for the metrics that are not times
        slot = Dict(m => i for (i, m) in enumerate(TTFX_METRICS))
        for ((uuid, task), rs) in samples
            v = Vector{Any}(nothing, slot["warm_run_gcoff"])
            for (m, x) in ("precompile" => nanmin([Float64(r.precompile_s) for r in rs if r.precompile_s !== missing]),
                           "load" => first_of(rs, :load_s), "run" => first_of(rs, :run_s), "warm" => warm_of(rs, :total_s),
                           "load_gcoff" => first_of(rs, :load_gcoff_s), "run_gcoff" => first_of(rs, :run_gcoff_s),
                           "warm_gcoff" => warm_of(rs, :total_gcoff_s),
                           "warm_run" => warm_of(rs, :run_s), "warm_run_gcoff" => warm_of(rs, :run_gcoff_s))
                v[slot[m]] = x
            end
            get!(bases, uuid, Dict{String,Any}())[task] = v
        end
    end
    pipeline = "julia-ci"
    function jobs(kind)
        out = Any[]
        sql = "SELECT * FROM ttfx_jobs" * (isempty(where) ? " WHERE" : where * " AND") * " kind = ? ORDER BY build_created_at, build"
        for j in rows(db, sql, (params..., kind))
            pipeline = String(j.pipeline)
            tasks = get(results, String(j.job_uuid), Dict{String,Any}())
            # The branch nightly job passes without measuring anything when no release
            # branch is ahead of the latest release
            kind == "branch_nightly" && String(j.state) == "passed" && isempty(tasks) &&
                !haskey(failures, String(j.job_uuid)) && continue
            job_traces = get(traces, String(j.job_uuid), Dict{String,Any}())
            n = Int(j.n_metrics)
            push!(out, Dict{String,Any}(
                "build" => Int(j.build), "job_id" => String(j.job_uuid), "triplet" => String(j.triplet), "state" => String(j.state),
                "date" => iso_to_legacy_minute(String(j.build_created_at)), "commit" => String(j.commit_sha),
                "version" => String(j.version), "message" => String(j.message), "agent" => String(j.agent), "cpu" => String(j.cpu),
                "snippets" => String(j.snippets), "blocks" => js(j.blocks), "n_tasks" => js(j.n_tasks),
                "tasks" => Dict(k => task_values(v, n, get(job_traces, k, nothing)) for (k, v) in tasks),
                "failed" => get(failures, String(j.job_uuid), Dict{String,String}())))
            changed = get(packages_changed, String(j.job_uuid), nothing)
            changed === nothing || (out[end]["packages_changed"] = changed)
            arms = get(startup, String(j.job_uuid), nothing)
            if arms !== nothing
                s = get(arms, String(coalesce(j.selected_arm, "head")), nothing)
                s === nothing || (out[end]["startup"] = s)
                kind == "opt" && haskey(arms, "base") && (out[end]["base_startup"] = arms["base"])
            end
            kind == "opt" && (out[end]["base"] = get(bases, String(j.job_uuid), Dict{String,Any}()))
        end
        return out
    end
    builds = jobs("master")
    releases = jobs("release")
    lts = jobs("lts")
    branch_nightly = jobs("branch_nightly")
    # The release branch's own builds join its weekly nightly runs, once the branch has
    # commits of its own. Only the branch ahead of the latest release counts: a backport
    # to an older release branch is not the next release.
    versions = filter(!isnothing, [tryparse(VersionNumber, r["version"]) for r in releases])
    latest = isempty(versions) ? nothing : maximum(versions)
    ahead(b) = (v = tryparse(VersionNumber, b["version"]); v !== nothing && latest !== nothing &&
                (v.major, v.minor) > (latest.major, latest.minor))
    branch_builds = filter(ahead, jobs("release_branch"))
    isempty(branch_builds) || sort!(append!(branch_nightly, branch_builds); by=b -> (b["date"], b["build"]))
    opt = jobs("opt")
    task_names = sort!(unique(String[k for b in builds for d in (b["tasks"], b["failed"]) for k in keys(d)]))
    return OrderedDict("generated_at" => generated_at(db, "ttfx"), "pipeline" => pipeline, "branch" => "master",
                       "metrics" => TTFX_METRICS, "startup_metrics" => TTFX_STARTUP_METRICS, "tasks" => task_names, "builds" => builds, "releases" => releases, "lts" => lts,
                       "branch_nightly" => branch_nightly, "opt" => opt)
end

# What one job recorded about compilation, per task: the statements its trace marks as
# recompiled, the invalidations of the task script with their top causes, and the
# packages it resolved differently from the previous job of its kind with manifests. `task`
# narrows it to one task. Nothing when there is no such job.
function ttfx_job(db, job_id; task="")
    manifest_col = ttfx_has_manifests(db) ? "manifest_state" : "NULL AS manifest_state"
    j = rows(db, "SELECT job_uuid, build, kind, commit_sha, build_created_at, trace_state, $manifest_col FROM ttfx_jobs WHERE job_uuid = ?", (job_id,))
    isempty(j) && return nothing
    j = j[1]
    filter_sql = isempty(task) ? "" : " AND task = ?"
    params = isempty(task) ? (job_id,) : (job_id, task)
    tasks = OrderedDict{String,Any}()
    entry(t) = get!(() -> OrderedDict{String,Any}("statements" => nothing, "recompiles" => Any[], "invalidated" => nothing,
                                                    "invalidated_by_definition" => nothing, "invalidated_rejected" => nothing,
                                                    "causes" => Any[], "packages" => nothing), tasks, t)
    against = nothing
    if coalesce(j.manifest_state, "") == "ok"
        prev = rows(db, "SELECT job_uuid FROM ttfx_jobs WHERE kind = ? AND manifest_state = 'ok' AND (build_created_at, build) < (?, ?) " *
                        "ORDER BY build_created_at DESC, build DESC LIMIT 1", (j.kind, j.build_created_at, j.build))
        if !isempty(prev)
            against = String(prev[1].job_uuid)
            for r in rows(db, "SELECT p.task, a.packages AS now, b.packages AS was FROM ttfx_packages p " *
                              "JOIN ttfx_packages q ON q.job_uuid = ? AND q.task = p.task AND q.set_id != p.set_id " *
                              "JOIN ttfx_package_sets a ON a.id = p.set_id JOIN ttfx_package_sets b ON b.id = q.set_id " *
                              "WHERE p.job_uuid = ?$(isempty(task) ? "" : " AND p.task = ?") ORDER BY p.task", (against, params...))
                entry(String(r.task))["packages"] = ttfx_package_diff(JSON3.read(String(r.was), Dict{String,String}),
                                                                      JSON3.read(String(r.now), Dict{String,String}))
            end
        end
    end
    for r in rows(db, "SELECT task, statements FROM ttfx_traces WHERE job_uuid = ?$filter_sql ORDER BY task", params)
        entry(String(r.task))["statements"] = Int(r.statements)
    end
    for r in rows(db, "SELECT task, ms, statement FROM ttfx_recompiles WHERE job_uuid = ?$filter_sql ORDER BY task, seq", params)
        push!(entry(String(r.task))["recompiles"], OrderedDict("ms" => js(r.ms), "statement" => String(r.statement)))
    end
    for r in rows(db, "SELECT task, invalidated, invalidated_by_definition, invalidated_rejected FROM ttfx_results " *
                      "WHERE job_uuid = ? AND invalidated IS NOT NULL$filter_sql ORDER BY task", params)
        e = entry(String(r.task))
        e["invalidated"] = Int(r.invalidated)
        e["invalidated_by_definition"] = js(r.invalidated_by_definition)
        e["invalidated_rejected"] = js(r.invalidated_rejected)
    end
    for r in rows(db, "SELECT task, phase, kind, cause, n FROM ttfx_invalidation_causes WHERE job_uuid = ?$filter_sql " *
                      "ORDER BY task, phase, kind, rank", params)
        push!(entry(String(r.task))["causes"], OrderedDict("phase" => String(r.phase), "kind" => String(r.kind),
                                                          "cause" => String(r.cause), "n" => Int(r.n)))
    end
    return OrderedDict("job_id" => String(j.job_uuid), "build" => Int(j.build), "kind" => String(j.kind),
                       "commit" => String(j.commit_sha), "trace" => js(j.trace_state), "manifests" => js(j.manifest_state),
                       "packages_against" => against, "tasks" => sort!(tasks))
end

# Open pull requests by how their latest TTFX comparison looks, best first.
# The score is a weighted geometric mean of the per-metric ratios (head/base, below 1
# is faster), weighted by what a user pays: a quarter each for precompile once per
# install, cold load and run in the first session, and the warm run in every later
# one (its load is the cold load's again, so it is left out), then an eighth each for julia's own startup (to exit and to the REPL prompt)
# and for the cold load and run with every stdlib loaded first.
# Fixed weights rather than seconds on master, which would leave the score almost
# only precompile, and a geomean to match the suite geomeans it combines. A job that
# did not measure a metric is scored on the others.
const TTFX_PR_WEIGHTS = ["precompile" => 1/4, "load" => 1/8, "run" => 1/8, "warm_run" => 1/4,
                         "startup" => 1/16, "startup_repl" => 1/16, "load_stdlibs" => 1/16, "run_stdlibs" => 1/16]
# The per-task metrics compared on every job
const TTFX_PR_METRICS = ["precompile", "load", "run", "warm_run"]

# A metric's ratio is the block nearest no change, and no change when the blocks
# disagree on the direction, so one noisy block moves the score neither way.
function ttfx_pr_ratio(geomeans)
    all(>(1), geomeans) && return minimum(geomeans)
    all(<(1), geomeans) && return maximum(geomeans)
    return 1.0
end

# A metric with a GC-off repeat (load, run, warm and their stdlibs-first twins) counts
# as no change when the repeat does not move the same way: a change that is gone with
# the GC disabled is most likely a collection landing in one arm's run, as on #65002,
# whose stdlibs-first load was 21% faster with the GC on and 1% slower with it off.
function ttfx_pr_metric_ratio(suite, m)
    r = ttfx_pr_ratio(suite[m].geomeans)
    off = get(suite, string(m, "_gcoff"), nothing)
    (off === nothing || isempty(off.geomeans)) && return r
    return sign(log(ttfx_pr_ratio(off.geomeans))) == sign(log(r)) ? r : 1.0
end

function ttfx_pr_score(suite)
    total = logratio = 0.0
    for (m, w) in TTFX_PR_WEIGHTS
        (haskey(suite, m) && !isempty(suite[m].geomeans)) || continue
        total += w
        logratio += w * log(ttfx_pr_metric_ratio(suite, m))
    end
    return total > 0 ? exp(logratio / total) : nothing
end

# Per-block product of two layers' suite geomeans, metric by metric. Layers measured with
# different block counts are combined through the ratio each one is scored by.
function ttfx_chain_suite(lower, upper)
    out = OrderedDict{String,Any}()
    for (m, u) in pairs(upper)
        haskey(lower, m) || continue
        a, b = lower[m].geomeans, u.geomeans
        (isempty(a) || isempty(b)) && continue
        g = length(a) == length(b) ? a .* b : [ttfx_pr_ratio(a) * ttfx_pr_ratio(b)]
        out[String(m)] = (geomeans=g,)
    end
    return out
end

# A pull request that targets another one's branch is measured against that branch, so
# its own suite ratios leave out everything below it. Chaining the layers down to the
# one based on master estimates the whole stack against master. The links are exact
# when each layer's base is the commit the layer below was measured at; otherwise a
# layer has moved on since and the estimate is approximate.
function ttfx_pr_stack(r, by_ref)
    base_ref = String(r.base_ref)
    (isempty(base_ref) || base_ref == "master") && return nothing
    parents, exact, child = Int[], true, r
    suite = JSON3.read(String(r.suite))
    while true
        ref = String(child.base_ref)
        (isempty(ref) || ref == "master") && break
        parent = get(by_ref, ref, nothing)
        if parent === nothing || Int(parent.pr_number) in parents || Int(parent.pr_number) == Int(r.pr_number)
            return OrderedDict("base_ref" => base_ref, "parents" => parents, "complete" => false,
                               "missing" => ref, "exact" => exact, "suite" => nothing)
        end
        push!(parents, Int(parent.pr_number))
        exact &= startswith(String(parent.head_commit), first(String(child.base_commit), 10)) && !isempty(String(child.base_commit))
        suite = ttfx_chain_suite(JSON3.read(String(parent.suite)), suite)
        child = parent
    end
    return OrderedDict("base_ref" => base_ref, "parents" => parents, "complete" => true, "missing" => nothing,
                       "exact" => exact, "suite" => suite)
end

# A pull request's job variants, the regular one ('') first: a pull request is ranked by
# the first of these it has, and its other variants follow in this order
const PR_VARIANT_ORDER = ("", "src", "opt")
pr_variant_rank(v) = something(findfirst(==(v), PR_VARIANT_ORDER), length(PR_VARIANT_ORDER) + 1)
# The column is added by the next ingest after a deploy, not by the server
row_variant(r) = String(coalesce(get(r, :variant, ""), ""))

# Each pull request's rows of ttfx_prs or rtb_prs, its preferred variant first
function pr_rows_by_number(all_rows)
    by = Dict{Int,Vector{Any}}()
    for r in all_rows
        push!(get!(by, Int(r.pr_number), Any[]), r)
    end
    for list in values(by)
        sort!(list; by=r -> (pr_variant_rank(row_variant(r)), row_variant(r)))
    end
    return by
end

# The open pull requests' TTFX comparisons: the ranked entries, one per pull request
# (its preferred variant), and every variant's entry by pull request, preferred first.
# A stack is walked through each layer's preferred comparison, and only that one gets it.
function ttfx_pr_entries(db)
    by_number = pr_rows_by_number(rows(db, "SELECT * FROM ttfx_prs"))
    by_ref = Dict(String(list[1].head_ref) => list[1] for list in values(by_number) if !isempty(String(list[1].head_ref)))
    variants = Dict{Int,Vector{Any}}()
    for (n, list) in by_number
        names = [row_variant(r) for r in list]
        variants[n] = [ttfx_pr_entry(r, i == 1 ? by_ref : nothing, names) for (i, r) in enumerate(list)]
    end
    prs = [first(v) for v in values(variants)]
    sort!(prs; by=p -> (p["score"] === nothing, something(p["score"], 0.0), -p["n_improvements"], p["n_regressions"], p["pr"]))
    return prs, variants
end

function ttfx_prs(db)
    prs, _ = ttfx_pr_entries(db)
    return OrderedDict("generated_at" => generated_at(db, "ttfx"), "pipeline" => "julia-pr", "metrics" => TTFX_PR_METRICS,
                       "score_weights" => OrderedDict(TTFX_PR_WEIGHTS), "prs" => prs)
end

function ttfx_pr_entry(r, by_ref, variants)
    suite = JSON3.read(String(r.suite))
    own_score = ttfx_pr_score(suite)
    stack = by_ref === nothing ? nothing : ttfx_pr_stack(r, by_ref)
    stack === nothing || (stack["score"] = stack["suite"] === nothing ? nothing : ttfx_pr_score(stack["suite"]))
    return OrderedDict(
        "pr" => Int(r.pr_number), "variant" => row_variant(r), "variants" => variants,
        "title" => String(r.title), "author" => String(r.author), "draft" => r.draft == 1,
        "head_ref" => String(r.head_ref), "base_ref" => String(r.base_ref),
        # Ranked by the estimate against master: a stacked layer's own gains may only undo a regression below it
        "score" => stack === nothing ? own_score : stack["score"], "own_score" => own_score,
        "stack" => stack, "verdict" => String(r.verdict),
        "n_improvements" => Int(r.n_improvements), "n_regressions" => Int(r.n_regressions),
        "suite" => suite, "tasks" => JSON3.read(String(r.tasks)),
        "build" => Int(r.build), "job_id" => String(r.job_uuid), "state" => String(r.job_state), "web_url" => js(r.web_url),
        "date" => String(r.build_created_at), "finished_at" => js(r.finished_at),
        "head" => OrderedDict("commit" => String(r.head_commit), "version" => String(r.head_version)),
        "base" => OrderedDict("commit" => String(r.base_commit), "version" => String(r.base_version)),
        "outdated" => String(r.pr_head_sha) != String(r.head_commit),
        # CI on the pull request's current head, which may be newer than the measured commit
        "ci" => r.ci_state === missing || !isequal(r.ci_commit, r.pr_head_sha) ? nothing :
                OrderedDict("state" => String(r.ci_state), "build" => js(r.ci_build), "url" => js(r.ci_url)),
        "blocks" => js(r.blocks), "n_tasks" => js(r.n_tasks),
        # The column is added by the next ingest after a deploy, not by the server
        "counts" => coalesce(get(r, :counts, missing), nothing) === nothing ? nothing : JSON3.read(String(r.counts)))
end

# --- commit lookup -------------------------------------------------------------

# Everything recorded about one julia commit, for the Commit view: its
# builds, its jobs' times and TTFX against the previous commit's, the
# Nanosoldier and PkgEval reports that first included it, and coverage.
# `ref` is a lowercase hex SHA prefix of 7 to 40 characters, or a PR number
# matched against the merge commit's subject ("... (#123)" or "Merge pull
# request #123 ..."; subjects are cut at 80 characters, so a long one can
# lose its number). Most builds only carry the 8-character prefix, so that
# is a commit's identity here. A ref matching several commits gets the list
# of them instead.
const COMMIT_LIST_LIMIT = 50
const COMMIT_PIPELINES = ("julia-ci", "julia-master", "julia-master-scheduled")
const SCHEDULED_MESSAGE = "Scheduled build"

pr_number(message) = (m = match(r"\(#(\d+)\)|^Merge pull request #(\d+) ", message); m === nothing ? nothing : parse(Int, something(m[1], m[2])))

# (prefix, sha) pairs, sha "" when no source has the full one
function commit_candidates(db, ref)
    found = OrderedDict{String,String}()
    note!(prefix, sha) = (sha = jstr(sha); get(found, prefix, "") == "" && (found[prefix] = length(sha) == 40 ? sha : ""))
    if (m = match(r"^(\d{1,6})$", ref)) !== nothing
        n = m[1]
        for b in rows(db, "SELECT commit_prefix, commit_sha FROM builds WHERE message GLOB ? OR message GLOB ? ORDER BY created_at",
                      ("*(#$n)*", "Merge pull request #$n *"))
            note!(String(b.commit_prefix), b.commit_sha)
        end
        return found
    end
    p8 = first(ref, 8)
    fits(sha) = sha === missing || length(sha) < length(ref) || startswith(String(sha), ref)
    for b in rows(db, "SELECT commit_prefix, commit_sha FROM builds WHERE commit_prefix GLOB ? ORDER BY created_at", (p8 * "*",))
        fits(b.commit_sha) && note!(String(b.commit_prefix), b.commit_sha)
    end
    for table in ("ttfx_jobs", "rtb_jobs", "bench_reports", "pkgeval_reports")
        master = table in ("ttfx_jobs", "rtb_jobs") ? " AND kind = 'master'" : ""
        for r in rows(db, "SELECT DISTINCT commit_sha FROM $table WHERE (commit_sha GLOB ? OR commit_sha = ?)" * master, (ref * "*", p8))
            sha = String(r.commit_sha)
            length(sha) >= 8 && note!(first(sha, 8), sha)
        end
    end
    return found
end

commit_glob(prefix, sha) = (isempty(sha) ? prefix : sha) * "*"

# When a commit's first build was created, the closest thing to its merge time
function commit_time(db, sha)
    length(sha) < 8 && return nothing
    r = rows(db, "SELECT MIN(created_at) AS t FROM builds WHERE commit_prefix = ?", (first(sha, 8),))
    return r[1].t === missing ? nothing : String(r[1].t)
end

function commit_summary(db, prefix, sha)
    b = rows(db, "SELECT commit_sha, author, message, created_at FROM builds WHERE commit_prefix = ? " *
                 "ORDER BY message = '$SCHEDULED_MESSAGE', created_at LIMIT 1", (prefix,))
    if isempty(b)
        t = rows(db, "SELECT message, build_created_at FROM ttfx_jobs WHERE commit_sha GLOB ? AND kind = 'master' ORDER BY build_created_at LIMIT 1", (commit_glob(prefix, sha),))
        isempty(t) && (t = rows(db, "SELECT message, build_created_at FROM rtb_jobs WHERE commit_sha GLOB ? AND kind = 'master' ORDER BY build_created_at LIMIT 1", (commit_glob(prefix, sha),)))
        message = isempty(t) ? "" : String(t[1].message)
        return OrderedDict{String,Any}("prefix" => prefix, "sha" => sha, "author" => "", "message" => message,
                                       "pr" => pr_number(message), "created_at" => isempty(t) ? nothing : String(t[1].build_created_at))
    end
    message = String(b[1].message)
    return OrderedDict{String,Any}("prefix" => prefix, "sha" => isempty(sha) ? jstr(b[1].commit_sha) : sha, "author" => String(b[1].author),
                                   "message" => message, "pr" => pr_number(message), "created_at" => commit_time(db, prefix))
end

# The last attempt of every job of a build, by name
function last_attempts(jobs)
    out = Dict{String,Any}()
    for j in jobs
        name = String(j.name)
        (haskey(out, name) && out[name].retry >= j.retry) || (out[name] = j)
    end
    return out
end

function commit_builds(db, prefix, sha)
    out = Any[]
    for b in rows(db, "SELECT id, pipeline, number, commit_sha, state, message, created_at, started_at, finished_at, web_url " *
                      "FROM builds WHERE commit_prefix = ? ORDER BY created_at", (prefix,))
        (isempty(sha) || b.commit_sha === missing || String(b.commit_sha) == sha) || continue
        waits = Float64[]
        for j in rows(db, "SELECT runnable_at, started_at FROM jobs WHERE build_id = ?", (Int(b.id),))
            w = seconds_between(j.runnable_at, j.started_at)
            w === nothing || push!(waits, w)
        end
        prev = rows(db, "SELECT number, commit_prefix, state, started_at, finished_at FROM builds " *
                        "WHERE pipeline = ? AND number < ? AND commit_prefix != ? ORDER BY number DESC LIMIT 1", (b.pipeline, b.number, prefix))
        push!(out, OrderedDict{String,Any}(
            "id" => Int(b.id), "pipeline" => String(b.pipeline), "build" => Int(b.number), "commit" => prefix, "state" => jstr(b.state),
            "scheduled" => b.message == SCHEDULED_MESSAGE,
            "created_at" => String(b.created_at), "url" => js(b.web_url), "wall_s" => seconds_between(b.started_at, b.finished_at),
            "queue_median_s" => isempty(waits) ? nothing : round(median(waits); digits=1),
            "previous" => isempty(prev) ? nothing : OrderedDict(
                "build" => Int(prev[1].number), "commit" => String(prev[1].commit_prefix), "state" => jstr(prev[1].state),
                "wall_s" => seconds_between(prev[1].started_at, prev[1].finished_at))))
    end
    return out
end

# The build the view compares: the newest on the current pipeline, else the
# legacy ones, passing over scheduled rebuilds (they run a subset of the jobs)
# when the commit has another build
function primary_build(builds)
    for p in COMMIT_PIPELINES, scheduled in (false, true)
        i = findlast(b -> b["pipeline"] == p && b["scheduled"] == scheduled, builds)
        i === nothing || return builds[i]
    end
    return nothing
end

function neighbour(db, pipeline, number, prefix, dir)
    op, order = dir == :prev ? ("<", "DESC") : (">", "ASC")
    r = rows(db, "SELECT commit_prefix, message FROM builds WHERE pipeline = ? AND number $op ? AND commit_prefix != ? " *
                 "ORDER BY number $order LIMIT 1", (pipeline, number, prefix))
    return isempty(r) ? nothing : OrderedDict("commit" => String(r[1].commit_prefix), "message" => String(r[1].message))
end

# Every job of the build against the same job on the latest earlier build of
# another commit on the pipeline (the previous commit; a scheduled rebuild of
# the same commit does not count)
function commit_jobs(db, build)
    job_rows(id) = rows(db, "SELECT name, retry, state, duration_s, agent_hostname, web_url, soft_failed FROM jobs WHERE build_id = ?", (id,))
    current = last_attempts(job_rows(build["id"]))
    prev = rows(db, "SELECT id, number, commit_prefix FROM builds WHERE pipeline = ? AND number < ? AND commit_prefix != ? " *
                    "ORDER BY number DESC LIMIT 1", (build["pipeline"], build["build"], build["commit"]))
    before = isempty(prev) ? Dict{String,Any}() : last_attempts(job_rows(Int(prev[1].id)))
    jobs = Any[]
    for name in sort!(collect(keys(current)))
        j = current[name]
        p = get(before, name, nothing)
        push!(jobs, OrderedDict("name" => name, "state" => String(j.state), "soft_failed" => j.soft_failed === 1,
                                "duration_s" => round(Float64(j.duration_s); digits=1), "agent" => String(j.agent_hostname),
                                "url" => js(j.web_url), "previous_state" => p === nothing ? nothing : String(p.state),
                                "previous_s" => p === nothing ? nothing : round(Float64(p.duration_s); digits=1)))
    end
    return OrderedDict("pipeline" => build["pipeline"], "build" => build["build"],
                       "previous" => isempty(prev) ? nothing : OrderedDict("build" => Int(prev[1].number), "commit" => String(prev[1].commit_prefix)),
                       "jobs" => jobs)
end

# The commit's TTFX job of `kind` against the latest earlier one of that kind with
# results on another commit
function commit_ttfx(db, prefix, sha; kind="master")
    tj = rows(db, "SELECT job_uuid, build, state, build_created_at, version, web_url FROM ttfx_jobs WHERE commit_sha GLOB ? AND kind = ? " *
                  "ORDER BY build_created_at DESC LIMIT 1", (commit_glob(prefix, sha), kind))
    isempty(tj) && return nothing
    j = tj[1]
    prev = rows(db, "SELECT job_uuid, build, commit_sha FROM ttfx_jobs t WHERE kind = ? AND build_created_at < ? AND commit_sha NOT GLOB ? AND EXISTS " *
                    "(SELECT 1 FROM ttfx_results r WHERE r.job_uuid = t.job_uuid) ORDER BY build_created_at DESC LIMIT 1",
                (kind, j.build_created_at, commit_glob(prefix, sha)))
    have = ttfx_result_columns(db)
    # The load and run with every stdlib loaded first only when the job measured them
    stdlibs = filter(["load_stdlibs", "run_stdlibs"]) do m
        !isempty(rows(db, "SELECT 1 FROM ttfx_results WHERE job_uuid = ? AND $m IS NOT NULL LIMIT 1", (String(j.job_uuid),)))
    end
    metrics = [TTFX_METRICS[1:3]; "warm_run" in have ? "warm_run" : "warm"; stdlibs]
    # Only in the overall changes, so after the metrics the task rows show
    gcoff = filter(["load_gcoff", "run_gcoff", "warm_run_gcoff"]) do m
        m in have && !isempty(rows(db, "SELECT 1 FROM ttfx_results WHERE job_uuid = ? AND $m IS NOT NULL LIMIT 1", (String(j.job_uuid),)))
    end
    # So are the instructions of each phase, when the job read the counters
    counters = filter(["precompile_instructions", "load_instructions", "run_instructions"]) do m
        !isempty(rows(db, "SELECT 1 FROM ttfx_results WHERE job_uuid = ? AND $m IS NOT NULL LIMIT 1", (String(j.job_uuid),)))
    end
    results(uuid) = Dict(String(r.task) => Any[js(getproperty(r, Symbol(m))) for m in [metrics; gcoff; counters]]
                         for r in rows(db, "SELECT * FROM ttfx_results WHERE job_uuid = ?", (uuid,)))
    failures(uuid) = Dict(String(r.task) => String(r.error) for r in rows(db, "SELECT task, error FROM ttfx_failures WHERE job_uuid = ?", (uuid,)))
    now_ = results(String(j.job_uuid))
    startup_now = ttfx_job_startup(db, String(j.job_uuid))
    failed = failures(String(j.job_uuid))
    before = isempty(prev) ? Dict{String,Any}() : results(String(prev[1].job_uuid))
    failed_before = isempty(prev) ? Dict{String,String}() : failures(String(prev[1].job_uuid))
    # The next job tells a lasting failure from a one-off, such as a broken
    # package release that was yanked before the next build
    next = isempty(failed) ? [] :
           rows(db, "SELECT job_uuid FROM ttfx_jobs t WHERE kind = ? AND build_created_at > ? AND commit_sha NOT GLOB ? AND EXISTS " *
                    "(SELECT 1 FROM ttfx_results r WHERE r.job_uuid = t.job_uuid) ORDER BY build_created_at LIMIT 1",
                (kind, j.build_created_at, commit_glob(prefix, sha)))
    failed_after = isempty(next) ? nothing : failures(String(next[1].job_uuid))
    tasks = Any[]
    for task in sort!(unique([collect(keys(now_)); collect(keys(failed))]))
        push!(tasks, OrderedDict("task" => task, "now" => get(now_, task, nothing), "previous" => get(before, task, nothing),
                                 "failed" => get(failed, task, nothing), "failed_before" => haskey(failed_before, task),
                                 "failed_after" => failed_after === nothing || !haskey(failed, task) ? nothing : haskey(failed_after, task)))
    end
    return OrderedDict("kind" => kind, "variant" => kind_variant(kind),
                       "build" => Int(j.build), "job_id" => String(j.job_uuid), "state" => String(j.state), "version" => String(j.version),
                       "url" => js(j.web_url), "metrics" => metrics, "gcoff_metrics" => gcoff, "counter_metrics" => counters,
                       "previous" => isempty(prev) ? nothing : OrderedDict("build" => Int(prev[1].build), "commit" => first(String(prev[1].commit_sha), 8)),
                       "counts" => isempty(prev) ? nothing : ttfx_job_counts(db, String(j.job_uuid), String(prev[1].job_uuid)),
                       "startup" => startup_now === nothing ? nothing :
                                    OrderedDict("metrics" => TTFX_STARTUP_METRICS, "now" => startup_now,
                                                "previous" => isempty(prev) ? nothing : ttfx_job_startup(db, String(prev[1].job_uuid))),
                       # The release series are measured with the regular build
                       "tasks" => tasks, "releases" => isempty(now_) || kind != "master" ? Any[] : ttfx_release_ratios(db, String(j.job_uuid), metrics))
end

# The kinds of julia-ci TTFX and runtime benchmark job the Commit view shows for a
# commit, the regular build's first: master or release branch, then the nightly
# schedule's builds from source and optimized
const COMMIT_JOB_KINDS = ("master", "release_branch", "src", "opt")
# A kind as the variant of a pull request's job is named: '' for the regular build
kind_variant(kind) = kind in ("master", "release_branch") ? "" : kind

# `f(kind)` for each kind of job of `table` the commit has, `regular` for master's
function commit_variants(f, db, table, prefix, sha, regular)
    kinds = Set(String(r.kind) for r in rows(db, "SELECT DISTINCT kind FROM $table WHERE commit_sha GLOB ?", (commit_glob(prefix, sha),)))
    out = Any[]
    for kind in COMMIT_JOB_KINDS
        kind in kinds || continue
        v = kind == "master" ? regular : f(kind)
        v === nothing || push!(out, v)
    end
    return out
end

const TTFX_COUNT_TASKS = 10

# The invalidations and recompiled methods of a TTFX job against an earlier one,
# shaped like a pull request's counts (head is `uuid`, base `prev`): per metric
# the totals over the tasks both have, and the tasks whose counts differ most
function ttfx_job_counts(db, uuid, prev)
    invalidated(u) = Dict(String(r.task) => Int(r.invalidated)
                          for r in rows(db, "SELECT task, invalidated FROM ttfx_results WHERE job_uuid = ? AND invalidated IS NOT NULL", (u,)))
    recompiled(u) = Dict(String(r.task) => Int(r.recompiled) for r in rows(db, "SELECT task, recompiled FROM ttfx_traces WHERE job_uuid = ?", (u,)))
    out = OrderedDict{String,Any}()
    per = Dict{String,OrderedDict{String,Any}}()
    for (key, f) in (("invalidated", invalidated), ("recompiled", recompiled))
        head, base = f(uuid), f(prev)
        both = [t for t in keys(head) if haskey(base, t)]
        isempty(both) && continue
        out[key] = OrderedDict("head" => sum(head[t] for t in both), "base" => sum(base[t] for t in both), "n_tasks" => length(both))
        for t in both
            get!(per, t, OrderedDict{String,Any}("name" => t))[key] = [head[t], base[t]]
        end
    end
    diff(m) = maximum((abs(v[1] - v[2]) for (k, v) in m if k != "name"); init=0)
    out["tasks"] = first(sort!([m for m in values(per) if diff(m) > 0]; by=m -> (-diff(m), m["name"])), TTFX_COUNT_TASKS)
    return out
end

# The daily report run on the commit, or failing that the first one run on a
# later commit (by the time its first build was created), so the one whose
# range holds it
function first_report(db, table, prefix, sha, t)
    r = rows(db, "SELECT * FROM $table WHERE kind = 'daily' AND (commit_sha GLOB ? OR commit_sha = ?) ORDER BY date LIMIT 1",
             (commit_glob(prefix, sha), prefix))
    isempty(r) || return (r[1], "tested")
    t === nothing && return (nothing, nothing)
    day = first(t, 10)
    for c in rows(db, "SELECT * FROM $table WHERE kind = 'daily' AND date >= ? ORDER BY date LIMIT 5", (day,))
        ct = commit_time(db, String(c.commit_sha))
        (ct === nothing ? String(c.date) > day : ct >= t) && return (c, "included")
    end
    return (nothing, nothing)
end

function commit_benchmarks(db, prefix, sha, t)
    r, relation = first_report(db, "bench_reports", prefix, sha, t)
    r === nothing && return nothing
    verdicts = Any[]
    for v in rows(db, "SELECT n.grp, n.name, v.verdict, v.time_ratio, v.memory_ratio FROM bench_verdicts v JOIN bench_names n ON n.id = v.bench_id " *
                      "WHERE v.report_id = ? AND v.verdict IN ('regression', 'improvement')", (Int(r.id),))
        push!(verdicts, OrderedDict("group" => String(v.grp), "name" => String(v.name), "verdict" => String(v.verdict),
                                    "time_ratio" => js(v.time_ratio), "memory_ratio" => js(v.memory_ratio)))
    end
    sort!(verdicts; by=v -> v["time_ratio"] === nothing ? 0.0 : -abs(log(v["time_ratio"])))
    # How many commits the report's range spans, when both ends have builds
    t0 = r.baseline_commit_sha === missing ? nothing : commit_time(db, String(r.baseline_commit_sha))
    t1 = commit_time(db, String(r.commit_sha))
    in_range = (t0 === nothing || t1 === nothing) ? nothing :
        Int(rows(db, "SELECT COUNT(DISTINCT commit_prefix) AS n FROM builds WHERE pipeline IN ('julia-ci', 'julia-master') " *
                     "AND created_at > ? AND created_at <= ?", (t0, t1))[1].n)
    return OrderedDict("relation" => relation, "date" => String(r.date), "date_path" => date_path(String(r.path)),
                       "commit" => String(r.commit_sha), "baseline_commit" => js(r.baseline_commit_sha), "baseline_date" => js(r.baseline_date),
                       "julia_version" => js(r.julia_version), "total" => js(r.report_total), "regressions" => js(r.report_regressions),
                       "improvements" => js(r.report_improvements), "commits_in_range" => in_range,
                       "verdicts" => first(verdicts, COMMIT_LIST_LIMIT))
end

function commit_pkgeval(db, prefix, sha, t)
    r, relation = first_report(db, "pkgeval_reports", prefix, sha, t)
    r === nothing && return nothing
    counts(x) = OrderedDict(k => Int(getproperty(x, Symbol(k))) for k in ("total", "ok", "fail", "crash", "skip", "kill"))
    prev = rows(db, "SELECT * FROM pkgeval_reports WHERE kind = 'daily' AND date < ? ORDER BY date DESC LIMIT 1", (r.date,))
    broken = nothing
    n_broken = nothing
    if !isempty(prev)
        rs = rows(db, "SELECT k.name, p.status, p.reason, p.error, p.log FROM pkgeval_results p JOIN packages k ON k.id = p.package_id " *
                      "JOIN pkgeval_results q ON q.package_id = p.package_id AND q.report_id = ? " *
                      "WHERE p.report_id = ? AND p.status NOT IN ('ok', 'skip') AND q.status = 'ok' ORDER BY k.name", (Int(prev[1].id), Int(r.id)))
        # Reports imported without package rows cannot say
        has_rows = !isempty(rows(db, "SELECT 1 FROM pkgeval_results WHERE report_id = ? LIMIT 1", (Int(r.id),))) &&
                   !isempty(rows(db, "SELECT 1 FROM pkgeval_results WHERE report_id = ? LIMIT 1", (Int(prev[1].id),)))
        if has_rows
            n_broken = length(rs)
            broken = [OrderedDict("name" => String(x.name), "status" => String(x.status), "reason" => js(x.reason),
                                  "error" => js(x.error), "log" => pkgeval_log_url(r.logs_url, x.name, x.log))
                      for x in first(rs, COMMIT_LIST_LIMIT)]
        end
    end
    return OrderedDict("relation" => relation, "date" => String(r.date), "date_path" => date_path(String(r.path)),
                       "commit" => String(r.commit_sha), "julia_version" => String(r.julia_version), "counts" => counts(r),
                       "previous" => isempty(prev) ? nothing : OrderedDict("date" => String(prev[1].date), "counts" => counts(prev[1])),
                       "newly_broken_count" => n_broken, "newly_broken" => broken)
end

function commit_coverage(db, prefix, sha)
    c = rows(db, "SELECT * FROM coverage WHERE commit_sha GLOB ? LIMIT 1", (commit_glob(prefix, sha),))
    isempty(c) && return nothing
    p = c[1].measured_at === missing ? [] :
        rows(db, "SELECT * FROM coverage WHERE measured_at < ? ORDER BY measured_at DESC LIMIT 1", (c[1].measured_at,))
    row(x) = OrderedDict("commit" => String(x.commit_sha), "measured_at" => js(x.measured_at), "codecov" => js(x.codecov), "coveralls" => js(x.coveralls))
    return OrderedDict("current" => row(c[1]), "previous" => isempty(p) ? nothing : row(p[1]))
end

# Master commits newest first, for the Commit view's list: one row per
# commit in the order of its first build (a rebuild does not move it), with
# the state of its latest build and whether a daily benchmark or PkgEval
# report ran on it. `before` is the first_at of the last row already shown.
# The scheduled pipeline only rebuilt commits julia-master already had.
# Scheduled builds of julia-ci rebuild a commit under the message
# "Scheduled build", so the subject comes from another build when there is one.
# Paged by (first_at, commit): several commits can share a first build time,
# so `before_commit` carries on past the last one listed at `before`
function commit_list(db; before="", before_commit="", limit=100)
    where, params = if isempty(before)
        "", (limit,)
    elseif isempty(before_commit)
        " WHERE c.first_at < ?", (before, limit)
    else
        " WHERE (c.first_at < ? OR (c.first_at = ? AND c.commit_prefix < ?))", (before, before, before_commit, limit)
    end
    reports(table) = Set(first(String(r.c), 8) for r in rows(db, "SELECT DISTINCT commit_sha AS c FROM $table WHERE kind = 'daily' AND length(commit_sha) >= 8"))
    bench = reports("bench_reports")
    pkgeval = reports("pkgeval_reports")
    out = Any[]
    for r in rows(db, "WITH c AS (SELECT commit_prefix, MIN(created_at) AS first_at, MAX(id) AS last_id FROM builds " *
                      "WHERE pipeline IN ('julia-ci', 'julia-master') GROUP BY commit_prefix) " *
                      "SELECT c.commit_prefix, c.first_at, b.state, f.author, f.message FROM c JOIN builds b ON b.id = c.last_id " *
                      "JOIN builds f ON f.id = (SELECT id FROM builds x WHERE x.commit_prefix = c.commit_prefix " *
                      "ORDER BY x.message = '$SCHEDULED_MESSAGE', x.created_at LIMIT 1)" *
                      where * " ORDER BY c.first_at DESC, c.commit_prefix DESC LIMIT ?", params)
        prefix = String(r.commit_prefix)
        push!(out, OrderedDict("commit" => prefix, "first_at" => String(r.first_at), "state" => jstr(r.state),
                               "author" => String(r.author), "message" => String(r.message),
                               "benchmarks" => prefix in bench, "pkgeval" => prefix in pkgeval))
    end
    return OrderedDict("before" => before, "commits" => out)
end

# What is recorded for a pull request that has no master commit here, usually because it
# is still open: its GitHub listing, and its TTFX and size comparisons with master.
# Nothing when none of them has it.
function commit_pr(db, n)
    gh = rows(db, "SELECT title, author, labels, created_at, closed_at, merged_at FROM gh_items WHERE number = ? AND kind = 'pr'", (n,))
    github = isempty(gh) ? nothing :
        OrderedDict("title" => String(gh[1].title), "author" => js(gh[1].author),
                    "labels" => String(gh[1].labels), "created_at" => String(gh[1].created_at),
                    "closed_at" => js(gh[1].closed_at), "merged_at" => js(gh[1].merged_at))
    ttfx_all, ttfx_by = ttfx_pr_entries(db)
    # Only the regular job's merge-base has a master job to compare with the releases
    ttfx_variants = [OrderedDict("variant" => p["variant"], "metrics" => TTFX_PR_METRICS, "score_weights" => OrderedDict(TTFX_PR_WEIGHTS),
                                 "pr" => p, "releases" => isempty(p["variant"]) ? commit_pr_ttfx_releases(db, p) : nothing)
                     for p in get(ttfx_by, n, Any[])]
    sizes = size_pr(db, string(n))
    sizes === nothing || (sizes["releases"] = size_release_series(db))
    rt = get(pr_rows_by_number(rows(db, "SELECT * FROM rtb_prs WHERE pr_number = ?", (n,))), n, Any[])
    runtime_variants = [runtime_pr_entry(r; variants=[row_variant(x) for x in rt]) for r in rt]
    ttfx, runtime = get(ttfx_variants, 1, nothing), get(runtime_variants, 1, nothing)
    github === nothing && ttfx === nothing && sizes === nothing && runtime === nothing && return nothing
    stack = commit_pr_stack(db, n, ttfx_all, size_prs(db)["prs"])
    return OrderedDict("number" => n, "github" => github, "ttfx" => ttfx, "ttfx_variants" => ttfx_variants, "sizes" => sizes,
                       "runtime" => runtime, "runtime_variants" => runtime_variants, "stack" => stack)
end

function latest_ttfx_job(db, cond, params=())
    r = rows(db, "SELECT job_uuid, build, version, build_created_at, web_url FROM ttfx_jobs t WHERE $cond AND EXISTS " *
                 "(SELECT 1 FROM ttfx_results r WHERE r.job_uuid = t.job_uuid) ORDER BY build_created_at DESC LIMIT 1", params)
    return isempty(r) ? nothing : r[1]
end

# The newest version's latest run among release jobs: a one-off run of an older patch
# release, measured after the newer one, is not the latest release
function newest_release_ttfx_job(db, cond)
    r = rows(db, "SELECT job_uuid, build, version, build_created_at, web_url FROM ttfx_jobs t WHERE $cond AND EXISTS " *
                 "(SELECT 1 FROM ttfx_results r WHERE r.job_uuid = t.job_uuid) ORDER BY build_created_at DESC")
    isempty(r) && return nothing
    v(j) = something(tryparse(VersionNumber, String(j.version)), v"0")
    best = r[1]
    for j in r
        v(j) > v(best) && (best = j)
    end
    return best
end

# Master job `uuid` against the latest run of each release series, by the geometric
# mean of the task ratios per metric (ratio), over the tasks both measured (n_tasks).
# `pr_suite`, a pull request's suite geomeans against that commit, adds head: an
# estimate of the pull request's head, the ratio times the mean of its blocks.
function ttfx_release_ratios(db, uuid, metrics; pr_suite=nothing)
    results(u) = Dict(String(r.task) => [js(get(r, Symbol(m), missing)) for m in metrics]
                      for r in rows(db, "SELECT * FROM ttfx_results WHERE job_uuid = ?", (u,)))
    now_ = results(uuid)
    now_startup = ttfx_job_startup(db, uuid)
    release = newest_release_ttfx_job(db, "kind = 'release'")
    lts = newest_release_ttfx_job(db, "kind = 'lts'")
    branch = latest_ttfx_job(db, "kind IN ('branch_nightly', 'release_branch')")
    # A branch nightly from before the latest release is of that release's own branch
    minor(j) = (v = tryparse(VersionNumber, String(j.version)); v === nothing ? nothing : (v.major, v.minor))
    if branch !== nothing && release !== nothing
        b, r = minor(branch), minor(release)
        (b === nothing || r === nothing || b <= r) && (branch = nothing)
    end
    good(x) = x isa Real && x > 0
    against = Any[]
    for (kind, j) in (("branch_nightly", branch), ("release", release), ("lts", lts))
        j === nothing && continue
        ref = results(String(j.job_uuid))
        ratio, head, counts = Any[], Any[], Int[]
        for (i, m) in enumerate(metrics)
            logs = [log(v[i] / ref[t][i]) for (t, v) in now_ if haskey(ref, t) && good(v[i]) && good(ref[t][i])]
            g = isempty(logs) ? nothing : exp(sum(logs) / length(logs))
            push!(ratio, g)
            push!(counts, length(logs))
            if pr_suite !== nothing
                pr = haskey(pr_suite, m) ? collect(Float64, pr_suite[m].geomeans) : Float64[]
                push!(head, g === nothing || isempty(pr) ? nothing : g * exp(sum(log, pr) / length(pr)))
            end
        end
        e = OrderedDict{String,Any}("kind" => kind, "version" => String(j.version), "build" => Int(j.build),
                                    "job_id" => String(j.job_uuid), "date" => String(j.build_created_at), "url" => js(j.web_url),
                                    "ratio" => ratio, "n_tasks" => counts)
        pr_suite === nothing || (e["head"] = head)
        # Startup, measured once per job, in the order of TTFX_STARTUP_METRICS
        s, rs = now_startup, ttfx_job_startup(db, String(j.job_uuid))
        if s !== nothing && rs !== nothing
            e["startup"] = Any[good(s[k]) && good(rs[k]) ? s[k] / rs[k] : nothing for k in eachindex(TTFX_STARTUP_METRICS)]
            if pr_suite !== nothing
                pr(m) = haskey(pr_suite, m) ? collect(Float64, pr_suite[m].geomeans) : Float64[]
                e["startup_head"] = Any[(g = e["startup"][k]; p = pr(m); g === nothing || isempty(p) ? nothing : g * exp(sum(log, p) / length(p)))
                                        for (k, m) in enumerate(TTFX_STARTUP_METRICS)]
            end
        end
        push!(against, e)
    end
    return against
end

# A pull request's merge-base, and its head (estimated), against the latest run of each
# release series. Nothing for a stacked pull request, whose base is another branch, or
# when the merge-base has no master job with results.
function commit_pr_ttfx_releases(db, p)
    p["stack"] === nothing || return nothing
    base = latest_ttfx_job(db, "kind = 'master' AND commit_sha = ?", (p["base"]["commit"],))
    base === nothing && return nothing
    return OrderedDict("base" => OrderedDict("build" => Int(base.build), "job_id" => String(base.job_uuid), "url" => js(base.web_url)),
                       "against" => ttfx_release_ratios(db, String(base.job_uuid), TTFX_PR_METRICS; pr_suite=p["suite"]))
end

# The stack a pull request is part of, from the one on master up: the layers below it
# through the branches they target, then those that target its branch, and theirs. The
# branches of every open pull request come from the sizes' listing, and those with a TTFX
# comparison from that too. A branch no open pull request has ends the walk down there
# (missing). Each layer carries its TTFX scores and its total size change against the
# layer below, when they were measured. Nothing when the pull request is not stacked.
function commit_pr_stack(db, n, ttfx_all, size_all)
    info = Dict{Int,Any}()
    for r in rows(db, "SELECT pr_number, title, author, draft, base_ref, head_ref FROM size_open_prs")
        info[Int(r.pr_number)] = (title=String(r.title), author=String(r.author), draft=r.draft == 1,
                                  base_ref=String(r.base_ref), head_ref=String(r.head_ref))
    end
    ttfx_by = Dict(p["pr"] => p for p in ttfx_all)
    for p in ttfx_all
        old = get(info, p["pr"], nothing)
        head_ref = isempty(p["head_ref"]) && old !== nothing ? old.head_ref : p["head_ref"]
        info[p["pr"]] = (title=p["title"], author=p["author"], draft=p["draft"], base_ref=p["base_ref"], head_ref)
    end
    haskey(info, n) || return nothing
    by_head = Dict(v.head_ref => k for (k, v) in info if !isempty(v.head_ref))
    size_by = Dict(e["number"] => e for e in size_all)
    function size_own(k)
        e = get(size_by, k, nothing)
        e === nothing && return nothing
        before = e["stack"] === nothing ? e["base_values"] : e["below_values"]
        (before === nothing || !haskey(before, "total") || !haskey(e["values"], "total")) && return nothing
        return e["values"]["total"] - before["total"]
    end
    function layer(k)
        v = info[k]
        t = get(ttfx_by, k, nothing)
        return OrderedDict("pr" => k, "title" => v.title, "author" => v.author, "draft" => v.draft,
                           "head_ref" => v.head_ref, "base_ref" => v.base_ref,
                           "own_score" => t === nothing ? nothing : t["own_score"], "score" => t === nothing ? nothing : t["score"],
                           "outdated" => t === nothing ? false : t["outdated"], "size_own" => size_own(k))
    end
    below = Int[]
    missing_ref = nothing
    cur = n
    while true
        ref = info[cur].base_ref
        (isempty(ref) || ref == "master") && break
        k = get(by_head, ref, nothing)
        if k === nothing || k == n || k in below
            missing_ref = ref
            break
        end
        push!(below, k)
        cur = k
    end
    above = Int[]
    seen = Set([n; below])
    frontier = [n]
    while !isempty(frontier)
        next = Int[]
        for k in frontier
            ref = info[k].head_ref
            isempty(ref) && continue
            for c in sort!([c for (c, v) in info if v.base_ref == ref && !(c in seen)])
                push!(seen, c)
                push!(above, c)
                push!(next, c)
            end
        end
        frontier = next
    end
    isempty(below) && isempty(above) && missing_ref === nothing && return nothing
    return OrderedDict("missing" => missing_ref, "layers" => [layer(k) for k in [reverse(below); n; above]],
                       "position" => length(below) + 1)
end

function commit(db, ref)
    candidates = commit_candidates(db, ref)
    if length(candidates) != 1
        matches = [commit_summary(db, p, s) for (p, s) in Iterators.take(candidates, COMMIT_LIST_LIMIT)]
        out = OrderedDict{String,Any}("query" => ref, "matches" => matches)
        isempty(matches) && occursin(r"^\d+$", ref) && (out["pr"] = commit_pr(db, parse(Int, ref)))
        return out
    end
    prefix, sha = only(candidates)
    info = commit_summary(db, prefix, sha)
    sha = info["sha"]
    builds = commit_builds(db, prefix, sha)
    primary = primary_build(builds)
    t = info["created_at"]
    ttfx = commit_ttfx(db, prefix, sha)
    runtime = commit_runtime(db, prefix, sha)
    return OrderedDict(
        "query" => ref, "commit" => info,
        "previous" => primary === nothing ? nothing : neighbour(db, primary["pipeline"], primary["build"], prefix, :prev),
        "next" => primary === nothing ? nothing : neighbour(db, primary["pipeline"], primary["build"], prefix, :next),
        "builds" => builds,
        "jobs" => primary === nothing ? nothing : commit_jobs(db, primary),
        "ttfx" => ttfx,
        "ttfx_variants" => commit_variants(kind -> commit_ttfx(db, prefix, sha; kind), db, "ttfx_jobs", prefix, sha, ttfx),
        "runtime" => runtime,
        "runtime_variants" => commit_variants(kind -> commit_runtime(db, prefix, sha; kind), db, "rtb_jobs", prefix, sha, runtime),
        "benchmarks" => commit_benchmarks(db, prefix, sha, t),
        "sizes" => commit_sizes(db, something(sha, prefix)),
        "pkgeval" => commit_pkgeval(db, prefix, sha, t),
        "coverage" => commit_coverage(db, prefix, sha))
end

# --- sizes -------------------------------------------------------------------

const SIZE_TRIPLET = "x86_64-linux-gnu"
# What sizes/summary returns unless asked for other metrics: the whole and its
# largest parts
const SIZE_SUMMARY_METRICS = ["total", "tarball", "files", "sysimg", "sysimg.ji", "sysimg.text", "sysimg.image_data", "sysimg.dwarf",
                              "pkgimg.ji", "pkgimg.so", "libjulia-codegen", "libjulia-internal", "libLLVM", "libs.other",
                              "share.stdlib"]

# The CI tarballs replace the manyjulias builds from the first commit CI was
# measured on; the summary draws that switch as a marker
const SIZE_SWITCH_LABEL = "Measured from CI"
const SIZE_SWITCH_DESCRIPTION = "From here on the sizes are of the tarball each julia-ci master build uploaded. Before, they are of " *
    "manyjulias builds of the same commits, which have three CPU targets where CI has four (so the code and DWARF of sys.so and " *
    "the pkgimages are about a fifth smaller) and no share/doc or share/man: the step at this line is that difference, not a commit."

# Steps in the CI series that came from a change to how CI builds julia, not from
# the commit measured there. The summary draws each as a marker, and a pull request
# whose merge-base was measured before one and whose build ran after it is flagged.
const SIZE_BUILD_CHANGES = [
    (commit = "d70e83e75cf8bb26f6162c3cf5d785f865b28c1a", label = "Smaller codegen debug info",
     description = "From here on CI's builds of libjulia-codegen carry about 16 MB less DWARF debug info (libjulia-codegen goes from " *
         "95.7 MB to 79.1 MB). CI's build started producing smaller debug info here; the commit only changes Markdown, so the " *
         "step is not its doing."),
]

# The build changes measured in the CI series, oldest first, as markers
function size_build_change_markers(db)
    out = Any[]
    for c in SIZE_BUILD_CHANGES
        r = rows(db, "SELECT merged_at FROM size_builds WHERE source = 'ci' AND triplet = ? AND commit_sha = ?", (SIZE_TRIPLET, c.commit))
        isempty(r) || push!(out, OrderedDict("at" => String(r[1].merged_at), "commit" => c.commit, "label" => c.label,
                                             "description" => c.description))
    end
    return sort!(out; by=m -> m["at"])
end

# The build change a pull request's comparison with master spans, if any: its
# merge-base measured before the change and its build made after it
function size_pr_build_change(r, markers)
    r.base_id === missing && return nothing
    for m in markers
        String(r.base_merged_at) < m["at"] <= String(r.build_created_at) &&
            return OrderedDict("label" => m["label"], "description" => m["description"], "commit" => m["commit"])
    end
    return nothing
end

# One source's measured commits from `from` (inclusive) to `until` (exclusive)
# in merge order, with one array per metric aligned with them (null where a
# commit lacks the metric)
function size_series(db, src, wanted; from="", until="")
    window = (isempty(from) ? "" : " AND merged_at >= ?") * (isempty(until) ? "" : " AND merged_at < ?")
    params = Any[src, SIZE_TRIPLET]
    isempty(from) || push!(params, from)
    isempty(until) || push!(params, until)
    bs = rows(db, "SELECT id, commit_sha, merged_at, version, build, message FROM size_builds WHERE source = ? AND triplet = ?" * window *
                  " ORDER BY merged_at, commit_sha", params)
    index = Dict(Int(b.id) => i for (i, b) in enumerate(bs))
    values = OrderedDict(m => Vector{Any}(nothing, length(bs)) for m in wanted)
    if !isempty(bs)
        for r in rows(db, "SELECT size_build_id AS id, metric, value FROM size_metrics " *
                          "WHERE size_build_id IN (SELECT value FROM json_each(?)) AND metric IN (SELECT value FROM json_each(?))",
                      (JSON3.write(collect(keys(index))), JSON3.write(wanted)))
            i = get(index, Int(r.id), nothing)
            i === nothing || (values[String(r.metric)][i] = Int(r.value))
        end
    end
    return OrderedDict{String,Any}("commits" => [String(b.commit_sha) for b in bs], "merged_at" => [String(b.merged_at) for b in bs],
                                   "versions" => [String(b.version) for b in bs], "builds" => Any[js(b.build) for b in bs],
                                   "messages" => [String(b.message) for b in bs], "sources" => fill(src, length(bs)), "values" => values)
end

size_metric_names(db) = [String(r.metric) for r in rows(db, "SELECT DISTINCT metric FROM size_metrics ORDER BY metric")]

# The measured commits in merge order and one array per metric aligned with
# them: the manyjulias builds up to the first CI measurement and the CI
# tarballs from there, with a marker at the switch. `source` gives one source
# alone instead. `metrics` empty means the summary set, ["all"] every metric.
function sizes(db; since="", metrics=String[], source="", all_metrics=size_metric_names(db))
    wanted = isempty(metrics) ? SIZE_SUMMARY_METRICS : metrics == ["all"] ? all_metrics : metrics
    markers = source in ("", "ci") ? size_build_change_markers(db) : Any[]
    if !isempty(source)
        series = size_series(db, source, wanted; from=since)
    else
        first_ci = rows(db, "SELECT commit_sha, merged_at FROM size_builds WHERE source = 'ci' AND triplet = ? " *
                            "ORDER BY merged_at, commit_sha LIMIT 1", (SIZE_TRIPLET,))
        switch = isempty(first_ci) ? "" : String(first_ci[1].merged_at)
        series = size_series(db, "manyjulias", wanted; from=since, until=switch)
        if !isempty(switch)
            ci = size_series(db, "ci", wanted; from=max(since, switch))
            for k in ("commits", "merged_at", "versions", "builds", "messages", "sources")
                append!(series[k], ci[k])
            end
            for m in wanted
                append!(series["values"][m], ci["values"][m])
            end
            pushfirst!(markers, OrderedDict("at" => switch, "commit" => String(first_ci[1].commit_sha),
                                            "label" => SIZE_SWITCH_LABEL, "description" => SIZE_SWITCH_DESCRIPTION))
        end
    end
    return OrderedDict("generated_at" => generated_at(db, "sizes"), "triplet" => SIZE_TRIPLET, "metrics" => all_metrics,
                       series..., "markers" => markers, size_releases(db, wanted, isempty(source))...)
end

# The long-term support release series, which the Sizes tab draws apart from the newest
# release
const SIZE_LTS = "1.10"

# Every measured stable release in publication order, a reference for master: its
# commit, version, publication and the `wanted` metrics it has. `release` is the
# newest by version.
function size_releases(db, wanted, include)
    include || return ("releases" => Any[], "release" => nothing, "lts" => SIZE_LTS)
    bs = rows(db, "SELECT id, commit_sha, merged_at, version FROM size_builds WHERE source = 'release' AND triplet = ? " *
                  "ORDER BY merged_at", (SIZE_TRIPLET,))
    index = Dict(Int(b.id) => i for (i, b) in enumerate(bs))
    out = [OrderedDict{String,Any}("commit" => String(b.commit_sha), "published_at" => String(b.merged_at),
                                   "version" => String(b.version), "values" => OrderedDict{String,Any}(m => nothing for m in wanted))
           for b in bs]
    if !isempty(bs)
        for r in rows(db, "SELECT size_build_id AS id, metric, value FROM size_metrics " *
                          "WHERE size_build_id IN (SELECT value FROM json_each(?)) AND metric IN (SELECT value FROM json_each(?))",
                      (JSON3.write(collect(keys(index))), JSON3.write(wanted)))
            out[index[Int(r.id)]]["values"][String(r.metric)] = Int(r.value)
        end
    end
    newest = isempty(out) ? nothing : out[argmax([something(tryparse(VersionNumber, r["version"]), v"0") for r in out])]
    return ("releases" => out, "release" => newest, "lts" => SIZE_LTS)
end

# The metrics a pull request's size is compared with the releases on, the Sizes tab's
# default ones (the tarball is left out: julia-pr builds compress theirs differently)
const SIZE_RELEASE_METRICS = ["total", "sysimg", "sysimg.ji", "pkgimg.ji", "pkgimg.so"]

# The newest measured patch of each minor release series, newest series first
function size_release_series(db)
    newest = Dict{Tuple{UInt32,UInt32},Any}()
    for r in last(first(size_releases(db, SIZE_RELEASE_METRICS, true)))
        v = tryparse(VersionNumber, r["version"])
        v === nothing && continue
        k = (v.major, v.minor)
        (haskey(newest, k) && VersionNumber(newest[k]["version"]) >= v) || (newest[k] = r)
    end
    out = sort!(collect(values(newest)); by=r -> VersionNumber(r["version"]), rev=true)
    for r in out
        r["lts"] = startswith(r["version"], SIZE_LTS * ".")
    end
    return out
end

# Every metric of measurement `id` next to measurement `before`'s (0 for none),
# and every file of at least 1 MiB in either, the files that changed most first
function size_diff(db, id, before)
    metrics_of(i) = Dict(String(r.metric) => Int(r.value)
                         for r in rows(db, "SELECT metric, value FROM size_metrics WHERE size_build_id = ?", (i,)))
    files_of(i) = Dict(String(r.path) => Int(r.bytes)
                       for r in rows(db, "SELECT path, bytes FROM size_files WHERE size_build_id = ?", (i,)))
    metrics, metrics_before = metrics_of(id), metrics_of(before)
    files, files_before = files_of(id), files_of(before)
    paths = sort!(collect(union(keys(files), keys(files_before))),
                  by=p -> (-abs(get(files, p, 0) - get(files_before, p, 0)), p))
    return OrderedDict(
        "metrics" => OrderedDict(m => [metrics[m], get(metrics_before, m, nothing)] for m in sort!(collect(keys(metrics)))),
        "files" => [OrderedDict("path" => p, "bytes" => get(files, p, nothing), "previous" => get(files_before, p, nothing))
                    for p in paths])
end

# One commit's measurement in each source next to the previous commit that
# source measured. nothing when no source has the commit.
function size_commit(db, ref)
    occursin(r"^[0-9a-f]{7,40}$", ref) || return nothing
    out = OrderedDict{String,Any}()
    for b in rows(db, "SELECT * FROM size_builds WHERE commit_sha GLOB ? AND triplet = ? AND source != 'pr' ORDER BY source",
                  (ref * "*", SIZE_TRIPLET))
        src, sha = String(b.source), String(b.commit_sha)
        prev = rows(db, "SELECT id, commit_sha, merged_at, version FROM size_builds WHERE source = ? AND triplet = ? AND " *
                        "(merged_at < ? OR (merged_at = ? AND commit_sha < ?)) ORDER BY merged_at DESC, commit_sha DESC LIMIT 1",
                    (src, SIZE_TRIPLET, b.merged_at, b.merged_at, sha))
        out[src] = OrderedDict(
            "commit" => sha, "merged_at" => String(b.merged_at), "version" => String(b.version), "build" => js(b.build),
            "previous" => isempty(prev) ? nothing : OrderedDict("commit" => String(prev[1].commit_sha), "merged_at" => String(prev[1].merged_at),
                                                                 "version" => String(prev[1].version)),
            size_diff(db, Int(b.id), isempty(prev) ? 0 : Int(prev[1].id))...)
    end
    return isempty(out) ? nothing : OrderedDict("query" => ref, "triplet" => SIZE_TRIPLET, "sources" => out)
end

# The commit's measurement from its CI tarball against the previous one, with the
# releases. The manyjulias builds before CI have fewer CPU targets, so they are left
# out: they do not compare with the releases' tarballs.
function commit_sizes(db, sha)
    s = size_commit(db, sha)
    (s === nothing || !haskey(s["sources"], "ci")) && return nothing
    c = s["sources"]["ci"]
    c["releases"] = size_release_series(db)
    return c
end

const SIZE_PR_METRICS = filter(!=("tarball"), SIZE_SUMMARY_METRICS)

const SIZE_PR_QUERY = "SELECT p.*, h.id AS head_id, h.version AS head_version, h.measured_at AS measured_at, " *
    "b.id AS base_id, b.merged_at AS base_merged_at, b.version AS base_version, COALESCE(o.head_ref, '') AS head_ref FROM size_prs p " *
    "JOIN size_builds h ON h.source = 'pr' AND h.triplet = ?1 AND h.commit_sha = p.head_commit " *
    "LEFT JOIN size_builds b ON b.source = 'ci' AND b.triplet = ?1 AND b.commit_sha = p.base_commit " *
    "LEFT JOIN size_open_prs o ON o.pr_number = p.pr_number"

# The open pull request whose branch each branch is, by branch. The TTFX listing fills in
# branches the sizes' listing has not recorded yet; it lists the open pull requests only
# every two hours.
function size_open_heads(db)
    sql = "SELECT pr_number, head_ref FROM ttfx_prs WHERE head_ref != '' AND pr_number IN (SELECT pr_number FROM size_open_prs) " *
          "UNION ALL SELECT pr_number, head_ref FROM size_open_prs WHERE head_ref != ''"
    return Dict(String(r.head_ref) => Int(r.pr_number) for r in rows(db, sql))
end

# A stacked pull request's place: the branch it targets, the open pull request of that
# branch (below), and that one's measured build when there is one. Its own change is its
# change against master less the one below's, which cancels whatever master did between
# their merge-bases. That is exact when the build below is the commit this one branched
# off; otherwise the one below has moved on since. Nothing for a pull request on master.
# The values a stacked pull request's own change is from: its values less its change
# against master net of the one below's, so value - before is its own change. Nothing
# unless both merge-bases are measured.
function size_own_before(values, base_values, below_values, below_base_values)
    any(isnothing, (base_values, below_values, below_base_values)) && return nothing
    out = Dict{String,Int}()
    for (m, v) in values
        (haskey(base_values, m) && haskey(below_values, m) && haskey(below_base_values, m)) || continue
        out[m] = v - ((v - base_values[m]) - (below_values[m] - below_base_values[m]))
    end
    return out
end

# Pull request builds leave out the HTML manual (JuliaCI/julia-buildkite#751) and
# master builds keep it, so a pull request is compared without it on both sides
const SIZE_MANUAL = "share/doc/julia/html/"
const SIZE_MANUAL_METRICS = ["share.doc", "share.doc.files"]
const SIZE_MANUAL_PARTS = ["total" => "share.doc", "dir.share" => "share.doc", "files" => "share.doc.files"]

# The manual's metrics in each measurement of `ids`, or nothing where they are not known:
# a measurement older than those metrics that has the manual
function size_manuals(db, ids)
    ids = unique(ids)
    found = Dict{Int,Dict{String,Int}}()
    isempty(ids) && return Dict{Int,Any}()
    for r in rows(db, "SELECT size_build_id AS id, metric, value FROM size_metrics WHERE size_build_id IN (SELECT value FROM json_each(?)) " *
                      "AND metric IN (SELECT value FROM json_each(?))", (JSON3.write(ids), JSON3.write(SIZE_MANUAL_METRICS)))
        get!(found, Int(r.id), Dict{String,Int}())[String(r.metric)] = Int(r.value)
    end
    with_manual = Set(Int(r.id) for r in rows(db, "SELECT DISTINCT size_build_id AS id FROM size_files " *
                                                  "WHERE size_build_id IN (SELECT value FROM json_each(?)) AND path GLOB ?",
                                              (JSON3.write(ids), SIZE_MANUAL * "*")))
    none = Dict(m => 0 for m in SIZE_MANUAL_METRICS)
    return Dict{Int,Any}(id => haskey(found, id) ? found[id] : id in with_manual ? nothing : none for id in ids)
end

function size_net_of_manual(values, manual)
    out = copy(values)
    for (m, part) in SIZE_MANUAL_PARTS
        haskey(out, m) && (out[m] -= get(manual, part, 0))
    end
    return out
end

# A size_diff of measurement `id` against `before` without the manual, when both are known
function size_diff_net_of_manual!(d, manuals, id, before)
    mh, mb = get(manuals, id, nothing), get(manuals, before, nothing)
    (mh === nothing || mb === nothing) && return false
    for (m, part) in SIZE_MANUAL_PARTS
        v = get(d["metrics"], m, nothing)
        v === nothing && continue
        d["metrics"][m] = [v[1] - mh[part], v[2] === nothing ? nothing : v[2] - mb[part]]
    end
    foreach(m -> delete!(d["metrics"], m), SIZE_MANUAL_METRICS)
    filter!(f -> !startswith(f["path"], SIZE_MANUAL), d["files"])
    return true
end

# The merge-base's manual that the comparison leaves out, in bytes, or nothing
size_manual_left_out(manuals, base_id) = (m = manuals[base_id]; m["share.doc"] > 0 ? m["share.doc"] : nothing)

function size_pr_stack(r, heads, measured)
    base_ref = String(r.base_ref)
    (isempty(base_ref) || base_ref == "master") && return nothing, nothing
    below = get(heads, base_ref, nothing)
    m = below === nothing ? nothing : get(measured, below, nothing)
    exact = m !== nothing && isequal(r.stack_base, m.head_commit)
    info = OrderedDict("base_ref" => base_ref, "below" => below, "below_head" => m === nothing ? nothing : String(m.head_commit),
                       "exact" => exact)
    return info, m
end

function size_pr_info(r)
    base = r.base_id === missing ? nothing :
        OrderedDict("commit" => String(r.base_commit), "merged_at" => String(r.base_merged_at), "version" => String(r.base_version))
    return OrderedDict("number" => Int(r.pr_number), "title" => String(r.title), "author" => String(r.author), "draft" => r.draft == 1,
                       "base_ref" => String(r.base_ref), "head_ref" => String(r.head_ref), "build" => Int(r.build), "build_created_at" => String(r.build_created_at),
                       "web_url" => js(r.web_url), "measured_at" => String(r.measured_at),
                       "head" => OrderedDict("commit" => String(r.head_commit), "version" => String(r.head_version)),
                       "merge_base" => String(r.merge_base), "base" => base)
end

# Every open pull request with a measured build, newest build first: the summary
# metrics of its head and of its merge-base, once that is measured
function size_prs(db)
    prs = rows(db, SIZE_PR_QUERY * " ORDER BY p.build DESC", (SIZE_TRIPLET,))
    ids = unique(Int[id for r in prs for id in (r.head_id, r.base_id) if id !== missing])
    values = Dict{Int,Dict{String,Int}}()
    for r in rows(db, "SELECT size_build_id AS id, metric, value FROM size_metrics WHERE size_build_id IN (SELECT value FROM json_each(?)) " *
                      "AND metric IN (SELECT value FROM json_each(?))", (JSON3.write(ids), JSON3.write(SIZE_PR_METRICS)))
        get!(values, Int(r.id), Dict{String,Int}())[String(r.metric)] = Int(r.value)
    end
    heads = size_open_heads(db)
    measured = Dict(Int(r.pr_number) => r for r in prs)
    markers = size_build_change_markers(db)
    manuals = size_manuals(db, ids)
    out = Any[]
    for r in prs
        e = size_pr_info(r)
        e["build_change"] = size_pr_build_change(r, markers)
        e["stack"], below = size_pr_stack(r, heads, measured)
        below = below === nothing || below.base_id === missing ? nothing : below
        compared = Int[id for id in (r.head_id, r.base_id) if id !== missing]
        below === nothing || append!(compared, (Int(below.head_id), Int(below.base_id)))
        net = r.base_id !== missing && all(id -> manuals[id] !== nothing, compared)
        vals(id) = (v = get(values, Int(id), Dict{String,Int}()); net ? size_net_of_manual(v, manuals[Int(id)]) : v)
        e["manual"] = net ? size_manual_left_out(manuals, Int(r.base_id)) : nothing
        e["values"] = vals(r.head_id)
        e["base_values"] = r.base_id === missing ? nothing : vals(r.base_id)
        e["below_values"] = below === nothing ? nothing :
            size_own_before(e["values"], e["base_values"], vals(below.head_id), vals(below.base_id))
        push!(out, e)
    end
    return OrderedDict("generated_at" => generated_at(db, "sizes"), "triplet" => SIZE_TRIPLET, "metrics" => SIZE_PR_METRICS, "prs" => out)
end

# One open pull request's measurement next to its merge-base's: every metric and
# every file of at least 1 MiB in either
function size_pr(db, number)
    n = tryparse(Int, number)
    n === nothing && return nothing
    r = rows(db, SIZE_PR_QUERY * " WHERE p.pr_number = ?2", (SIZE_TRIPLET, n))
    isempty(r) && return nothing
    e = size_pr_info(r[1])
    e["build_change"] = size_pr_build_change(r[1], size_build_change_markers(db))
    head_id, base_id = Int(r[1].head_id), r[1].base_id === missing ? 0 : Int(r[1].base_id)
    d = size_diff(db, head_id, base_id)
    heads = size_open_heads(db)
    below_n = get(heads, String(r[1].base_ref), nothing)
    below_rows = below_n === nothing ? [] : rows(db, SIZE_PR_QUERY * " WHERE p.pr_number = ?2", (SIZE_TRIPLET, below_n))
    e["stack"], below = size_pr_stack(r[1], heads, Dict(Int(b.pr_number) => b for b in below_rows))
    below = below === nothing || below.base_id === missing ? nothing : below
    compared = base_id == 0 ? [head_id] : [head_id, base_id]
    below === nothing || append!(compared, (Int(below.head_id), Int(below.base_id)))
    manuals = size_manuals(db, compared)
    net = base_id != 0 && all(id -> manuals[id] !== nothing, compared)
    net && size_diff_net_of_manual!(d, manuals, head_id, base_id)
    e["manual"] = net ? size_manual_left_out(manuals, base_id) : nothing
    merge!(e, d)
    e["below_metrics"] = nothing
    e["below_files"] = nothing
    if below !== nothing && base_id != 0
        bd = size_diff(db, Int(below.head_id), Int(below.base_id))
        net && size_diff_net_of_manual!(bd, manuals, Int(below.head_id), Int(below.base_id))
        b = bd["metrics"]
        pick(i, d) = Dict(m => v[i] for (m, v) in d if v[i] !== nothing)
        before = size_own_before(pick(1, e["metrics"]), pick(2, e["metrics"]), pick(1, b), pick(2, b))
        e["below_metrics"] = OrderedDict(m => [v[1], get(before, m, nothing)] for (m, v) in e["metrics"])
        # Files compare directly only from the same master commit; otherwise master's own
        # changes between the merge-bases would show up as theirs
        if r[1].merge_base == below.merge_base
            e["below_files"] = size_diff(db, head_id, Int(below.head_id))["files"]
            net && filter!(f -> !startswith(f["path"], SIZE_MANUAL), e["below_files"])
        end
    end
    return e
end

# --- sysimage ----------------------------------------------------------------

# The sysimage_jobs columns of the stages, as the route names them: the seven of
# the image in build order, then the stdlib pkgimages made after it
const SYSIMAGE_STAGES = ["compiler", "compiler_output", "base", "stdlibs", "sysbase_output", "precompile", "sys_output",
                         "stdlib_pkgimages"]

# Per triplet, the build jobs that started in the window in time order, with one
# array per stage aligned with them, and the subject of each commit
function sysimage(db; since="")
    window = isempty(since) ? "" : " AND s.started_at >= ?"
    params = isempty(since) ? () : (since,)
    jobs = rows(db, "SELECT s.*, c.subject FROM sysimage_jobs s LEFT JOIN commits c ON c.sha = s.commit_sha " *
                   "WHERE s.state = 'ok'" * window * " ORDER BY s.started_at, s.build", params)
    libs = Dict{String,Vector{Tuple{String,Float64}}}()
    for r in rows(db, "SELECT t.job_uuid, t.stdlib, t.seconds FROM sysimage_stdlibs t JOIN sysimage_jobs s USING (job_uuid) " *
                      "WHERE s.state = 'ok'" * window, params)
        push!(get!(libs, String(r.job_uuid), Tuple{String,Float64}[]), (String(r.stdlib), Float64(r.seconds)))
    end
    platforms = OrderedDict{String,Any}()
    subjects = OrderedDict{String,Any}()
    for r in jobs
        t = String(r.triplet)
        p = get!(platforms, t) do
            OrderedDict{String,Any}("jobs" => String[], "builds" => Int[], "commits" => String[], "started_at" => Any[],
                                    "agents" => Any[], "stages" => OrderedDict(s => Any[] for s in SYSIMAGE_STAGES),
                                    "precompile_statements" => Any[], "stdlib_pkgimages_count" => Any[],
                                    "stdlibs" => OrderedDict{String,Any}())
        end
        n = length(p["jobs"])
        push!(p["jobs"], String(r.job_uuid))
        push!(p["builds"], Int(r.build))
        push!(p["commits"], String(r.commit_sha))
        push!(p["started_at"], js(r.started_at))
        push!(p["agents"], js(r.agent))
        for s in SYSIMAGE_STAGES
            v = getproperty(r, Symbol(s, "_s"))
            push!(p["stages"][s], v === missing ? nothing : round(v; digits=1))
        end
        push!(p["precompile_statements"], js(r.precompile_statements))
        push!(p["stdlib_pkgimages_count"], js(r.stdlib_pkgimages))
        # A stdlib a job did not load is null there, as is every stdlib for a log
        # without the per-module lines
        for (name, s) in get(libs, String(r.job_uuid), ())
            col = get!(() -> Vector{Any}(nothing, n), p["stdlibs"], name)
            push!(col, round(s; digits=2))
        end
        for col in values(p["stdlibs"])
            length(col) == n && push!(col, nothing)
        end
        r.subject === missing || (subjects[String(r.commit_sha)] = String(r.subject))
    end
    return OrderedDict("generated_at" => generated_at(db, "sysimage"), "pipeline" => "julia-ci", "branch" => "master",
                       "stages" => SYSIMAGE_STAGES, "platforms" => platforms, "subjects" => subjects)
end

# --- docs ----------------------------------------------------------------------

# The stages each docs job has, in job order, as docs_jobs columns without the _s
const DOCS_STAGES = OrderedDict("doctest" => ["setup", "doctest", "document", "render", "deploy"],
                                "pdf_docs_build" => ["setup", "document", "render", "latexmk"])

# Per docs job, the runs that started in the window in time order, with one array
# per measure aligned with them; each list of missing docstrings they point to; and
# the subject of each commit
function docs(db; since="")
    window = isempty(since) ? "" : " AND d.started_at >= ?"
    params = isempty(since) ? () : (since,)
    runs = rows(db, "SELECT d.*, c.subject FROM docs_jobs d LEFT JOIN commits c ON c.sha = d.commit_sha " *
                   "WHERE d.state = 'ok'" * window * " ORDER BY d.started_at, d.build", params)
    pages = Dict{String,Vector{Tuple{String,Float64}}}()
    for r in rows(db, "SELECT p.job_uuid, p.page, p.kib FROM docs_pages p JOIN docs_jobs d USING (job_uuid) " *
                      "WHERE d.state = 'ok'" * window, params)
        push!(get!(pages, String(r.job_uuid), Tuple{String,Float64}[]), (String(r.page), Float64(r.kib)))
    end
    jobs = OrderedDict{String,Any}()
    subjects = OrderedDict{String,Any}()
    sets = Set{Int}()
    for r in runs
        name = String(r.job_name)
        stages = get(DOCS_STAGES, name, nothing)
        stages === nothing && continue
        j = get!(jobs, name) do
            OrderedDict{String,Any}("jobs" => String[], "builds" => Int[], "commits" => String[], "started_at" => Any[],
                                    "agents" => Any[], "job_states" => String[],
                                    "stages" => OrderedDict(s => Any[] for s in stages),
                                    "missing_docs" => Any[], "missing_set" => Any[], "search_index_kib" => Any[],
                                    "output_kib" => Any[], "pages" => OrderedDict{String,Any}())
        end
        n = length(j["jobs"])
        push!(j["jobs"], String(r.job_uuid))
        push!(j["builds"], Int(r.build))
        push!(j["commits"], String(r.commit_sha))
        push!(j["started_at"], js(r.started_at))
        push!(j["agents"], js(r.agent))
        push!(j["job_states"], String(r.job_state))
        for s in stages
            push!(j["stages"][s], js(getproperty(r, Symbol(s, "_s"))))
        end
        push!(j["missing_docs"], js(r.missing_docs))
        push!(j["missing_set"], js(r.missing_set))
        r.missing_set === missing || push!(sets, Int(r.missing_set))
        push!(j["search_index_kib"], r.search_index_kib === missing ? nothing : round(r.search_index_kib; digits=1))
        push!(j["output_kib"], r.output_kib === missing ? nothing : round(r.output_kib))
        # A page under the warning limit in a job is null there
        for (page, k) in get(pages, String(r.job_uuid), ())
            col = get!(() -> Vector{Any}(nothing, n), j["pages"], page)
            push!(col, k)
        end
        for col in values(j["pages"])
            length(col) == n && push!(col, nothing)
        end
        r.subject === missing || (subjects[String(r.commit_sha)] = String(r.subject))
    end
    missing_sets = OrderedDict{String,Any}()
    for r in rows(db, "SELECT id, names FROM docs_missing_sets WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id",
                  (JSON3.write(collect(sets)),))
        missing_sets[string(r.id)] = isempty(r.names) ? String[] : split(String(r.names), '\n')
    end
    return OrderedDict("generated_at" => generated_at(db, "docs"), "pipeline" => "julia-ci", "branch" => "master",
                       "stages" => DOCS_STAGES, "jobs" => jobs, "missing_sets" => missing_sets, "subjects" => subjects)
end

# --- coverage files ---------------------------------------------------------------

# A path's top-level directory: base, Compiler, stdlib, JuliaSyntax, JuliaLowering
const COVERAGE_TOP = "CASE WHEN instr(path, '/') > 0 THEN substr(path, 1, instr(path, '/') - 1) ELSE path END"

function coverage_commit(r)
    return OrderedDict("commit" => String(r.commit_sha), "measured_at" => js(r.measured_at), "coverage" => js(r.coverage),
                       "lines" => Int(r.lines), "hits" => Int(r.hits), "files" => Int(r.files), "sessions" => js(r.sessions),
                       "subject" => js(r.subject))
end

# Codecov's file-level reports of master commits: every commit's totals in the
# window and per top-level directory, then the files of the latest report
# against the latest one at least `days` older
function coverage_files(db; since="", days=30)
    window = isempty(since) ? "" : " AND c.measured_at >= ?"
    params = isempty(since) ? () : (since,)
    reports = rows(db, "SELECT r.*, c.measured_at, m.subject FROM coverage_reports r JOIN coverage c USING (commit_sha) " *
                       "LEFT JOIN commits m ON m.sha = r.commit_sha WHERE r.files > 0" * window * " ORDER BY c.measured_at", params)
    commits = [coverage_commit(r) for r in reports]
    index = Dict(c["commit"] => i for (i, c) in enumerate(commits))
    groups = OrderedDict{String,Any}()
    for r in rows(db, "SELECT f.commit_sha, $COVERAGE_TOP AS top, SUM(f.lines) AS lines, SUM(f.hits) AS hits " *
                      "FROM coverage_files f JOIN coverage c USING (commit_sha) WHERE 1" * window * " GROUP BY 1, 2 ORDER BY 2", params)
        i = get(index, String(r.commit_sha), nothing)
        i === nothing && continue
        g = get!(() -> OrderedDict("lines" => Vector{Any}(nothing, length(commits)), "hits" => Vector{Any}(nothing, length(commits))),
                 groups, String(r.top))
        g["lines"][i] = Int(r.lines)
        g["hits"][i] = Int(r.hits)
    end
    # The platforms' uploads reach Codecov hours apart, so the head is the latest
    # report that merged as many as any report of the week before it
    latest = rows(db, "SELECT max(c.measured_at) AS at FROM coverage_reports r JOIN coverage c USING (commit_sha) WHERE r.files > 0")
    full = latest[1].at === missing ? 0 :
        rows(db, "SELECT coalesce(max(r.sessions), 0) AS n FROM coverage_reports r JOIN coverage c USING (commit_sha) " *
                 "WHERE r.files > 0 AND c.measured_at >= ?",
             (Store.iso(Store.parse_upstream(String(latest[1].at)) - Day(7)),))[1].n
    head = rows(db, "SELECT r.*, c.measured_at, m.subject FROM coverage_reports r JOIN coverage c USING (commit_sha) " *
                    "LEFT JOIN commits m ON m.sha = r.commit_sha WHERE r.files > 0 AND coalesce(r.sessions, 0) >= ? " *
                    "ORDER BY c.measured_at DESC LIMIT 1", (full,))
    head = isempty(head) ? nothing : head[1]
    # A report merging fewer uploads than the head is partial, so one that
    # merges as many is preferred when there is one in the 7 days before
    before = head === nothing ? "" : Store.iso(Store.parse_upstream(String(head.measured_at)) - Day(days))
    base = head === nothing ? [] :
        rows(db, "SELECT r.*, c.measured_at, m.subject FROM coverage_reports r JOIN coverage c USING (commit_sha) " *
                 "LEFT JOIN commits m ON m.sha = r.commit_sha WHERE r.files > 0 AND c.measured_at <= ? " *
                 "ORDER BY c.measured_at >= ? AND coalesce(r.sessions, 0) >= ? DESC, c.measured_at DESC LIMIT 1",
             (before, Store.iso(Store.parse_upstream(before) - Day(7)), head.sessions === missing ? 0 : head.sessions))
    base = isempty(base) ? nothing : base[1]
    files = OrderedDict{String,Any}()
    if head !== nothing
        for r in rows(db, "SELECT path, lines, hits FROM coverage_files WHERE commit_sha = ? ORDER BY path", (head.commit_sha,))
            files[String(r.path)] = OrderedDict("path" => String(r.path), "lines" => Int(r.lines), "hits" => Int(r.hits),
                                                "base_lines" => nothing, "base_hits" => nothing)
        end
    end
    if base !== nothing
        for r in rows(db, "SELECT path, lines, hits FROM coverage_files WHERE commit_sha = ?", (base.commit_sha,))
            f = get(files, String(r.path), nothing)
            f === nothing && continue
            f["base_lines"] = Int(r.lines)
            f["base_hits"] = Int(r.hits)
        end
    end
    return OrderedDict("generated_at" => generated_at(db, "timing"), "days" => days, "commits" => commits, "groups" => groups,
                       "head" => head === nothing ? nothing : coverage_commit(head),
                       "base" => base === nothing ? nothing : coverage_commit(base), "files" => collect(values(files)))
end

# Every file of one commit's Codecov report
function coverage_report(db, ref)
    occursin(r"^[0-9a-f]{7,40}$", ref) || return nothing
    r = rows(db, "SELECT commit_sha FROM coverage_reports WHERE commit_sha GLOB ? AND files > 0 LIMIT 1", (ref * "*",))
    isempty(r) && return nothing
    sha = String(r[1].commit_sha)
    files = [OrderedDict("path" => String(f.path), "lines" => Int(f.lines), "hits" => Int(f.hits))
             for f in rows(db, "SELECT path, lines, hits FROM coverage_files WHERE commit_sha = ? ORDER BY path", (sha,))]
    return OrderedDict("generated_at" => generated_at(db, "timing"), "commit" => sha, "files" => files)
end

# --- runtime benchmarks --------------------------------------------------------

# The suite's categories in its own order; one it adds later goes after them
const RUNTIME_CATEGORIES = ["scalar", "simd", "array", "collections", "strings", "io", "dispatch", "types", "runtime", "gc",
                            "compiler", "inference", "apps", "parallel"]
const RUNTIME_SERIES = ["value", "value_max", "instructions", "min_ns", "allocs", "bytes"]

runtime_category_rank(c) = (i = findfirst(==(c), RUNTIME_CATEGORIES); i === nothing ? (length(RUNTIME_CATEGORIES) + 1, c) : (i, ""))
rt_round(x) = x === missing ? nothing : x isa AbstractFloat ? (isinteger(x) || abs(x) >= 1e3 ? round(Int, x) : round(x; digits=2)) : x

# The series the Runtime tab can show, each on its own machine: what CI measures, and the
# backfill of master commits from manyjulias builds (db/import_runtime.jl) before that
const RUNTIME_SOURCES = ("ci" => "julia-ci", "manyjulias" => "manyjulias")
runtime_pipeline(source) = Dict(RUNTIME_SOURCES)[source]
runtime_source(pipeline) = pipeline == "manyjulias" ? "manyjulias" : "ci"

# A job's row as the summary and the commit page describe it. A backfilled commit has no
# build (0) and no Buildkite job.
runtime_build(j) = OrderedDict{String,Any}(
    "build" => Int(j.build), "job_id" => String(j.job_uuid), "source" => runtime_source(String(j.pipeline)),
    "commit" => String(j.commit_sha), "date" => String(j.build_created_at),
    "version" => String(j.version), "llvm" => String(j.llvm), "state" => String(j.state), "message" => String(j.message),
    "agent" => String(j.agent), "machine" => String(j.machine), "suite_commit" => String(j.suite_commit),
    "backend" => String(j.counters_backend), "blocks" => js(j.blocks), "url" => js(j.web_url))

# What each source has: its master jobs with results, their machine and time span
function runtime_sources(db)
    out = Any[]
    for (source, pipeline) in RUNTIME_SOURCES
        r = rows(db, "SELECT count(*) AS n, MIN(build_created_at) AS first, MAX(build_created_at) AS last, " *
                     "(SELECT machine FROM rtb_jobs WHERE pipeline = ?1 AND kind = 'master' ORDER BY build_created_at DESC LIMIT 1) AS machine " *
                     "FROM rtb_jobs WHERE pipeline = ?1 AND kind = 'master' AND has_results = 1", (pipeline,))[1]
        r.n > 0 && push!(out, OrderedDict("source" => source, "jobs" => Int(r.n), "first" => js(r.first), "last" => js(r.last),
                                          "machine" => js(r.machine)))
    end
    return out
end

const RUNTIME_SWITCH_LABEL = "Measured on CI"
runtime_switch_description(backfill, ci) =
    "From here on, each julia-ci master build's Runtime benchmarks job, on CI's machine$(isempty(ci) ? "" : " ($ci)"). " *
    "Before, the backfill: master commits measured from manyjulias builds on another machine$(isempty(backfill) ? "" : " ($backfill)"), " *
    "one block each. The numbers step here, and nothing is compared across this line."

# Every master build's runtime benchmarks in the window: the builds in time order, and per
# benchmark one array per series aligned with them (null where the build has no value).
# `source` "all" gives the backfill's commits up to CI's first job and CI's builds from
# there, with a marker at the switch; "ci" or "manyjulias" one source alone. By default
# CI's alone, or all while CI has no results yet.
function runtime(db; since="", source="")
    sources = runtime_sources(db)
    isempty(source) && (source = any(s -> s["source"] == "ci", sources) ? "ci" : "all")
    where, params = where_clause("build_created_at", since, "")
    switch = rows(db, "SELECT build_created_at AS t, commit_sha FROM rtb_jobs WHERE pipeline = 'julia-ci' AND kind = 'master' " *
                      "ORDER BY build_created_at LIMIT 1")
    switch_at = isempty(switch) ? "9999-12-31T00:00:00Z" : String(switch[1].t)
    cond, cparams = source == "all" ? ("(pipeline = 'julia-ci' OR (pipeline = 'manyjulias' AND build_created_at < ?))", (switch_at,)) :
                    ("pipeline = ?", (runtime_pipeline(source),))
    params = (params..., cparams...)
    jobs = rows(db, "SELECT * FROM rtb_jobs" * (isempty(where) ? " WHERE" : where * " AND") * " kind = 'master' AND $cond " *
                    "ORDER BY build_created_at, build", params)
    index = Dict(String(j.job_uuid) => k for (k, j) in enumerate(jobs))
    builds = [runtime_build(j) for j in jobs]
    for b in builds
        b["failed"] = OrderedDict{String,String}()
    end
    windowed = " WHERE job_uuid IN (SELECT job_uuid FROM rtb_jobs" * (isempty(where) ? " WHERE" : where * " AND") * " $cond)"
    series, newest = runtime_series(db, windowed, params, index, length(jobs))
    for r in rows(db, "SELECT job_uuid, name, status, error FROM rtb_results" * windowed * " AND status != 'ok'", params)
        k = get(index, String(r.job_uuid), nothing)
        k === nothing && continue
        builds[k]["failed"][String(r.name)] = r.error === missing ? String(r.status) : String(r.error)
    end
    # The newest build's category, metric and ops describe the benchmark
    info = Dict{String,Any}()
    for k in unique(values(newest)), r in rows(db, "SELECT name, category, metric, ops FROM rtb_results WHERE job_uuid = ?", (String(jobs[k].job_uuid),))
        name = String(r.name)
        get(newest, name, 0) == k && (info[name] = (category=String(r.category), metric=String(r.metric), ops=js(r.ops)))
    end
    names = sort!(collect(keys(info)); by=n -> (runtime_category_rank(info[n].category), n))
    benchmarks = [OrderedDict("name" => n, "category" => info[n].category, "metric" => info[n].metric, "ops" => info[n].ops) for n in names]
    categories = sort!(unique([info[n].category for n in names]); by=runtime_category_rank)
    # The references run on CI's machine
    refs = source != "manyjulias" ? (key => runtime_refs(db, kind, where, params[1:end-length(cparams)]) for (kind, key) in RUNTIME_REF_KINDS) :
           (key => Any[] for (_, key) in RUNTIME_REF_KINDS)
    markers = Any[]
    if source == "all" && any(b -> b["source"] == "manyjulias", builds) && any(b -> b["source"] == "ci", builds)
        machine(src) = (i = findfirst(x -> x["source"] == src, sources); i === nothing ? "" : something(sources[i]["machine"], ""))
        push!(markers, OrderedDict("at" => switch_at, "commit" => String(switch[1].commit_sha), "label" => RUNTIME_SWITCH_LABEL,
                                   "description" => runtime_switch_description(machine("manyjulias"), machine("ci"))))
    end
    return OrderedDict("generated_at" => generated_at(db, "runtime"), "branch" => "master",
                       "source" => source, "sources" => sources, "markers" => markers,
                       "categories" => categories, "series_keys" => RUNTIME_SERIES, "benchmarks" => benchmarks, "builds" => builds,
                       "series" => OrderedDict(n => series[n] for n in names), refs...)
end

# Per benchmark one array per series aligned with the `n` jobs of `index` (job id => its
# place), and the place of the newest job that has the benchmark. With the whole backfill
# that is a few hundred thousand rows, so they are read one by one into typed arrays rather
# than made into named tuples first.
function runtime_series(db, windowed, params, index::Dict{String,Int}, n)
    Col = Vector{Union{Nothing,Int,Float64}}
    series = Dict{String,OrderedDict{String,Col}}()
    newest = Dict{String,Int}()
    for r in DBInterface.execute(db, "SELECT job_uuid, name, $(join(RUNTIME_SERIES, ", ")) FROM rtb_results" * windowed, params)
        k = get(index, r[1]::String, 0)
        k == 0 && continue
        name = r[2]::String
        newest[name] = max(get(newest, name, 0), k)
        s = get!(() -> OrderedDict(c => Col(nothing, n) for c in RUNTIME_SERIES), series, name)
        for (i, c) in enumerate(RUNTIME_SERIES)
            s[c][k] = rt_round(r[i+2]::Union{Missing,Int,Float64})
        end
    end
    return series, newest
end

const RUNTIME_REF_KINDS = ("release" => "releases", "lts" => "lts", "branch_nightly" => "branch_nightly")

# The runs of one reference kind in the window, in time order, each with its fastest and
# slowest block per benchmark: the weekly runs of a published julia. A run that measured nothing (no release
# branch ahead of the latest release) is left out.
function runtime_refs(db, kind, where, params)
    jobs = rows(db, "SELECT * FROM rtb_jobs" * (isempty(where) ? " WHERE" : where * " AND") *
                    " kind = ? AND has_results = 1 ORDER BY build_created_at, build", (params..., kind))
    out = [runtime_build(j) for j in jobs]
    index = Dict(String(j.job_uuid) => k for (k, j) in enumerate(jobs))
    for b in out
        b["values"] = OrderedDict{String,Any}()
    end
    isempty(out) && return out
    for r in rows(db, "SELECT job_uuid, name, value, value_max FROM rtb_results WHERE status = 'ok' AND job_uuid IN " *
                      "(SELECT job_uuid FROM rtb_jobs" * (isempty(where) ? " WHERE" : where * " AND") * " kind = ?)", (params..., kind))
        k = get(index, String(r.job_uuid), nothing)
        k === nothing && continue
        out[k]["values"][String(r.name)] = [rt_round(r.value), rt_round(r.value_max)]
    end
    return out
end

# The job of `kind` with results before `j` on another commit and the same machine
# (source), nothing when there is none
function runtime_previous(db, j; kind="master")
    r = rows(db, "SELECT * FROM rtb_jobs WHERE kind = ? AND has_results = 1 AND build_created_at < ? AND commit_sha != ? " *
                 "AND pipeline = ? ORDER BY build_created_at DESC LIMIT 1", (kind, j.build_created_at, j.commit_sha, j.pipeline))
    return isempty(r) ? nothing : r[1]
end

parse_json_array(x) = x === missing ? Any[] : collect(Any, JSON3.read(String(x)))

# Everything one job recorded: its build, machine and settings, and per benchmark the
# values over blocks and each block's. Nothing when there is no such job.
function runtime_job(db, job_id)
    j = rows(db, "SELECT * FROM rtb_jobs WHERE job_uuid = ?", (job_id,))
    isempty(j) && return nothing
    j = j[1]
    prev = runtime_previous(db, j)
    out = runtime_build(j)
    merge!(out, OrderedDict("kind" => String(j.kind), "cpu_target" => String(j.cpu_target), "threads" => js(j.threads),
                            "duration_s" => js(j.duration_s), "started_at" => js(j.started_at), "finished_at" => js(j.finished_at),
                            "n_benchmarks" => js(j.n_benchmarks), "n_failed" => js(j.n_failed),
                            "failures" => j.failures === missing ? Any[] : JSON3.read(String(j.failures)),
                            "previous" => prev === nothing ? nothing : OrderedDict("build" => Int(prev.build), "job_id" => String(prev.job_uuid),
                                                                                   "commit" => String(prev.commit_sha))))
    benchmarks = Any[]
    for r in rows(db, "SELECT * FROM rtb_results WHERE job_uuid = ?", (job_id,))
        push!(benchmarks, OrderedDict(
            "name" => String(r.name), "category" => String(r.category), "metric" => String(r.metric), "status" => String(r.status),
            "error" => js(r.error), "blocks" => Int(r.blocks), "ops" => js(r.ops), "tolerance" => js(r.tolerance),
            (c => rt_round(getproperty(r, Symbol(c))) for c in ["value", "value_max", "instructions", "min_ns", "median_ns", "allocs", "bytes"])...,
            "per_block" => OrderedDict("value" => parse_json_array(r.block_values), "min_ns" => parse_json_array(r.block_ns),
                                       "instructions" => parse_json_array(r.block_instructions))))
    end
    sort!(benchmarks; by=b -> (runtime_category_rank(b["category"]), b["name"]))
    out["benchmarks"] = benchmarks
    return out
end

# The benchmarks of a comparison worth listing: every robust change and instruction
# change, and the RUNTIME_PR_TOP furthest from no change either way
const RUNTIME_PR_TOP = 5
const RUNTIME_PR_FIELDS = ("name", "category", "metric", "verdict", "ratio", "ratios", "instr_ratio", "instr_changed",
                           "base", "head", "base_time", "head_time", "allocs_base", "allocs_head", "tolerance")

function runtime_pr_notable(benchmarks)
    dist(b) = (x = get(b, :ratio, nothing); x isa Number && x > 0 ? abs(log(x)) : 0.0)
    flagged = Set(i for (i, b) in enumerate(benchmarks) if get(b, :verdict, "same") != "same" || get(b, :instr_changed, false) === true)
    order = sortperm(collect(benchmarks); by=b -> -dist(b))
    union!(flagged, first(order, RUNTIME_PR_TOP))
    out = [OrderedDict(f => get(benchmarks[i], Symbol(f), nothing) for f in RUNTIME_PR_FIELDS) for i in flagged]
    return sort!(out; by=b -> -(b["ratio"] isa Number ? b["ratio"] : 1.0))
end

# Every benchmark's change in a comparison, for the tab's table and its charts
r5(x) = x isa Number ? round(Float64(x); sigdigits=5) : nothing
runtime_pr_changes(benchmarks) = OrderedDict(
    String(b[:name]) => OrderedDict("ratio" => r5(get(b, :ratio, nothing)), "ratios" => [r5(x) for x in get(b, :ratios, [])],
                                    "instr_ratio" => r5(get(b, :instr_ratio, nothing)), "instr_changed" => get(b, :instr_changed, false) === true,
                                    "verdict" => String(get(b, :verdict, "same")))
    for b in benchmarks if haskey(b, :name))

function runtime_pr_entry(r; brief=false, variants=[row_variant(r)])
    benchmarks = JSON3.read(String(r.benchmarks))
    ratio(b) = (x = get(b, :ratio, nothing); x isa Number ? Float64(x) : 1.0)
    worst = isempty(benchmarks) ? nothing : benchmarks[argmax([ratio(b) for b in benchmarks])]
    best = isempty(benchmarks) ? nothing : benchmarks[argmin([ratio(b) for b in benchmarks])]
    pick(b) = b === nothing ? nothing : OrderedDict(f => get(b, Symbol(f), nothing) for f in RUNTIME_PR_FIELDS)
    errors = JSON3.read(String(r.errors))
    e = OrderedDict{String,Any}(
        "pr" => Int(r.pr_number), "variant" => row_variant(r), "variants" => variants,
        "title" => String(r.title), "author" => String(r.author), "draft" => r.draft == 1,
        "base_ref" => String(r.base_ref), "build" => Int(r.build), "job_id" => String(r.job_uuid), "state" => String(r.job_state),
        "web_url" => js(r.web_url), "date" => String(r.build_created_at), "finished_at" => js(r.finished_at),
        "head" => OrderedDict("commit" => String(r.head_commit), "version" => String(r.head_version), "llvm" => String(r.head_llvm)),
        "base" => OrderedDict("commit" => String(r.base_commit), "version" => String(r.base_version), "llvm" => String(r.base_llvm)),
        "outdated" => !isempty(String(r.pr_head_sha)) && String(r.pr_head_sha) != String(r.head_commit),
        "blocks" => js(r.blocks), "verdict" => String(r.verdict), "n_benchmarks" => Int(r.n_benchmarks),
        "n_regressions" => Int(r.n_regressions), "n_improvements" => Int(r.n_improvements),
        "n_instr_changed" => Int(r.n_instr_changed), "n_errors" => Int(r.n_errors), "geomean" => js(r.geomean),
        "worst" => pick(worst), "best" => pick(best), "errors" => errors[:errors], "failures" => errors[:failures])
    brief || merge!(e, OrderedDict("categories" => JSON3.read(String(r.categories)),
                                  "notable" => runtime_pr_notable(benchmarks), "changes" => runtime_pr_changes(benchmarks)))
    return e
end

# Open pull requests by their latest runtime benchmark comparison, best first: by the
# geometric mean of every benchmark's ratio, head against base. A pull request is listed
# once, by its preferred variant; `variants` names all it has.
function runtime_prs(db; brief=false)
    prs = [runtime_pr_entry(first(list); brief, variants=[row_variant(r) for r in list])
           for list in values(pr_rows_by_number(rows(db, "SELECT * FROM rtb_prs")))]
    sort!(prs; by=p -> (p["geomean"] === nothing, something(p["geomean"], 0.0), p["n_regressions"] - p["n_improvements"], p["pr"]))
    return OrderedDict("generated_at" => generated_at(db, "runtime"), "pipeline" => "julia-pr", "prs" => prs)
end

# The commit's runtime benchmark job of `kind` (CI's, else the backfill's) against the
# latest earlier one of that kind and source with results on another commit: every
# benchmark's value, instructions and allocations in both
function commit_runtime(db, prefix, sha; kind="master")
    tj = rows(db, "SELECT * FROM rtb_jobs WHERE commit_sha GLOB ? AND kind = ? " *
                  "ORDER BY pipeline = 'manyjulias', build_created_at DESC LIMIT 1",
              (commit_glob(prefix, sha), kind))
    isempty(tj) && return nothing
    j = tj[1]
    prev = runtime_previous(db, j; kind)
    results(uuid) = Dict(String(r.name) => r for r in rows(db, "SELECT name, category, metric, status, error, value, instructions, " *
                                                                   "min_ns, allocs, ops FROM rtb_results WHERE job_uuid = ?", (uuid,)))
    now_ = results(String(j.job_uuid))
    before = prev === nothing ? Dict{String,Any}() : results(String(prev.job_uuid))
    benchmarks = Any[]
    for name in sort!(collect(keys(now_)); by=n -> (runtime_category_rank(String(now_[n].category)), n))
        r = now_[name]
        p = get(before, name, nothing)
        push!(benchmarks, OrderedDict(
            "name" => name, "category" => String(r.category), "metric" => String(r.metric), "status" => String(r.status),
            "error" => js(r.error), "now" => rt_round(r.value), "previous" => p === nothing ? nothing : rt_round(p.value),
            "instructions" => rt_round(r.instructions), "instructions_previous" => p === nothing ? nothing : rt_round(p.instructions),
            "min_ns" => rt_round(r.min_ns), "allocs" => js(r.allocs), "allocs_previous" => p === nothing ? nothing : js(p.allocs),
            "ops" => js(r.ops), "failed_before" => p !== nothing && String(p.status) != "ok"))
    end
    out = runtime_build(j)
    out["kind"], out["variant"] = kind, kind_variant(kind)
    out["previous"] = prev === nothing ? nothing : OrderedDict("build" => Int(prev.build), "job_id" => String(prev.job_uuid),
                                                                "source" => runtime_source(String(prev.pipeline)),
                                                                "commit" => String(prev.commit_sha), "llvm" => String(prev.llvm))
    out["benchmarks"] = benchmarks
    return out
end

# --- downloads ---------------------------------------------------------------

const DL_SOURCE = "https://julialang-logs.s3.amazonaws.com/public_outputs/current/resource_types_by_date.csv.gz"
const DL_VERSIONS_SOURCE = "https://julialang-logs.s3.amazonaws.com/public_outputs/current/julia_versions_by_date.csv.gz"
const DL_TAGS_SOURCE = "https://api.github.com/repos/JuliaLang/julia/releases"

function downloads(db)
    series = [OrderedDict("date" => String(r.date), "all" => Int(r.total_requests), "user" => Int(r.user_requests), "ci" => Int(r.ci_requests))
              for r in rows(db, "SELECT date, total_requests, user_requests, ci_requests FROM dl_series ORDER BY date")]
    counts(r) = OrderedDict("all" => Int(r.total_requests), "user" => Int(r.user_requests), "ci" => Int(r.ci_requests))
    function mix(kind, member)
        per_date = OrderedDict{String,Any}()
        for r in rows(db, "SELECT date, key, total_requests, user_requests, ci_requests FROM dl_mix WHERE kind = ? ORDER BY date, key", (kind,))
            e = get!(per_date, String(r.date)) do
                OrderedDict("date" => String(r.date), "totals" => nothing, member => OrderedDict{String,Any}())
            end
            if r.key == "*"
                e["totals"] = counts(r)
            else
                e[member][String(r.key)] = counts(r)
            end
        end
        return collect(values(per_date))
    end
    tag(r) = OrderedDict("tag" => String(r.tag), "date" => String(r.date), "published_at" => String(r.published_at), "url" => String(r.url))
    # The fetcher lists releases of the last two years; the table keeps them all
    tag_cutoff = Dates.format(Date(now(UTC)) - Year(2), dateformat"yyyy-mm-dd")
    tags(pre) = [tag(r) for r in rows(db, "SELECT tag, date, published_at, url FROM julia_tags WHERE prerelease = ? AND date >= ? " *
                                          "ORDER BY date, published_at DESC", (pre, tag_cutoff))]
    return OrderedDict(
        "generated_at" => generated_at(db, "packages"),
        "source" => DL_SOURCE,
        "julia_versions_source" => DL_VERSIONS_SOURCE,
        "julia_tags_source" => DL_TAGS_SOURCE,
        "julia_tags_window_years" => 2,
        "julia_tags" => tags(0),
        "julia_prerelease_tags" => tags(1),
        "maxDate" => isempty(series) ? nothing : series[end]["date"],
        "series" => series,
        "version_mix" => mix("version", "minors"),
        "version_stage_mix" => mix("stage", "channels"))
end

# Registry names matching a prefix, for a search box; only packages with requests
function download_packages(db, q; limit=25)
    isempty(q) && return String[]
    return String[String(r.name) for r in rows(db, "SELECT DISTINCT g.name FROM registry_packages g JOIN dl_package_uuids u ON u.uuid = g.uuid " *
                                                "WHERE g.name LIKE ? ESCAPE '\\' ORDER BY length(g.name), g.name LIMIT ?",
                                                (replace(q, "%" => "\\%", "_" => "\\_") * "%", limit))]
end

counts_row(r) = OrderedDict("all" => Int(r.all), "user" => Int(r.user), "ci" => Int(r.ci))

# Daily successful requests for one package, user and CI clients apart
function download_package(db, name)
    series = [OrderedDict("date" => String(r.date), "all" => Int(r.all), "user" => Int(r.user), "ci" => Int(r.ci))
              for r in rows(db, "SELECT d.date, SUM(d.request_count) AS `all`, " *
                                "SUM(CASE WHEN d.client_type = 'user' THEN d.request_count ELSE 0 END) AS user, " *
                                "SUM(CASE WHEN d.client_type = 'ci' THEN d.request_count ELSE 0 END) AS ci " *
                                "FROM dl_packages d JOIN dl_package_uuids u ON u.id = d.package_id JOIN registry_packages g ON g.uuid = u.uuid " *
                                "WHERE g.name = ? GROUP BY d.date ORDER BY d.date", (name,))]
    return OrderedDict("name" => name, "series" => series)
end

# The most requested packages over the last `days` days of data
function download_top(db; days=7, limit=50, client="user")
    last = rows(db, "SELECT MAX(date) AS d FROM dl_packages")
    (isempty(last) || last[1].d === missing) && return OrderedDict("days" => days, "since" => nothing, "until" => nothing, "packages" => Any[])
    until = String(last[1].d)
    since = Dates.format(Date(until) - Day(days - 1), dateformat"yyyy-mm-dd")
    metric = client == "all" ? "SUM(d.request_count)" : "SUM(CASE WHEN d.client_type = '$client' THEN d.request_count ELSE 0 END)"
    packages = [OrderedDict("name" => js(r.name), "uuid" => String(r.uuid), "all" => Int(r.all), "user" => Int(r.user), "ci" => Int(r.ci))
                for r in rows(db, "SELECT g.name, u.uuid, SUM(d.request_count) AS `all`, " *
                                  "SUM(CASE WHEN d.client_type = 'user' THEN d.request_count ELSE 0 END) AS user, " *
                                  "SUM(CASE WHEN d.client_type = 'ci' THEN d.request_count ELSE 0 END) AS ci " *
                                  "FROM dl_packages d JOIN dl_package_uuids u ON u.id = d.package_id LEFT JOIN registry_packages g ON g.uuid = u.uuid " *
                                  "WHERE d.date >= ? AND d.date <= ? GROUP BY u.uuid ORDER BY $metric DESC LIMIT ?", (since, until, limit))]
    return OrderedDict("days" => days, "since" => since, "until" => until, "client" => client, "packages" => packages)
end

# --- package -----------------------------------------------------------------

# The Package page draws a year of downloads and ranks by the last 30 days, as
# the PkgEval tab does
const PACKAGE_DOWNLOAD_DAYS = 365
const PACKAGE_RANK_DAYS = 30
const PACKAGE_TTFX_METRICS = ["precompile", "load", "run", "invalidated"]
const PACKAGE_TTFX_KINDS = ["master", "release", "lts"]
const DOWNLOADS_BADGE_COLOR = "#007ec6"

# A count as a badge writes it: 950, 9.5k, 95k, 1.2M
function badge_count(n)
    n < 1000 && return string(n)
    for (unit, scale) in (("k", 1e3), ("M", 1e6))
        x = n / scale
        x < 9.95 && return replace(string(round(x; digits=1)), r"\.0$" => "") * unit
        (x < 999.5 || unit == "M") && return string(round(Int, x), unit)
    end
end

# Each registered package's user requests over the last PACKAGE_RANK_DAYS days of
# data, the number its downloads badge shows; CI requests are left out
function downloads_badge_counts(db)
    r = pkgeval_ranking(db, PACKAGE_RANK_DAYS, "user")
    r === nothing && return Dict{String,Int}()
    return Dict(String(x.name) => Int(x.user) for x in r.ranking)
end

# One TTFX job of each kind that has results: its package's tasks and their
# failures. A task is named Package/Task.
function package_ttfx(db, name)
    prefix = name * "/"
    jobs = OrderedDict{String,Any}()
    for kind in PACKAGE_TTFX_KINDS
        j = rows(db, "SELECT j.job_uuid, j.build, j.commit_sha, j.version, j.build_created_at, j.web_url FROM ttfx_jobs j " *
                     "WHERE j.kind = ? AND EXISTS (SELECT 1 FROM ttfx_results r WHERE r.job_uuid = j.job_uuid) " *
                     "ORDER BY j.build_created_at DESC LIMIT 1", (kind,))
        isempty(j) && continue
        j = j[1]
        tasks = OrderedDict{String,Any}()
        for r in rows(db, "SELECT task, $(ttfx_result_select(db, PACKAGE_TTFX_METRICS)) FROM ttfx_results " *
                          "WHERE job_uuid = ? AND substr(task, 1, ?) = ? ORDER BY task", (j.job_uuid, length(prefix), prefix))
            tasks[String(r.task)] = Any[js(getproperty(r, Symbol(m))) for m in PACKAGE_TTFX_METRICS]
        end
        failed = OrderedDict(String(r.task) => String(r.error)
                             for r in rows(db, "SELECT task, error FROM ttfx_failures WHERE job_uuid = ? AND substr(task, 1, ?) = ? ORDER BY task",
                                           (j.job_uuid, length(prefix), prefix)))
        jobs[kind] = OrderedDict("job_id" => String(j.job_uuid), "build" => Int(j.build), "commit" => String(j.commit_sha),
                                 "version" => String(j.version), "date" => String(j.build_created_at), "url" => js(j.web_url),
                                 "tasks" => tasks, "failed" => failed)
    end
    # What the package's own methods invalidated in any task of the latest master job;
    # a cause reads "Module: signature"
    caused = Any[]
    if haskey(jobs, "master")
        for r in rows(db, "SELECT task, phase, kind, cause, n FROM ttfx_invalidation_causes WHERE job_uuid = ? AND substr(cause, 1, ?) = ? " *
                          "ORDER BY n DESC, task LIMIT 50", (jobs["master"]["job_id"], length(name) + 2, name * ": "))
            push!(caused, OrderedDict("task" => String(r.task), "phase" => String(r.phase), "kind" => String(r.kind),
                                      "cause" => String(r.cause)[length(name)+3:end], "n" => Int(r.n)))
        end
    end
    return OrderedDict("metrics" => PACKAGE_TTFX_METRICS, "jobs" => jobs, "invalidations_caused" => caused)
end

# Everything recorded for one package, by its registered name
function package(db, name)
    reg = rows(db, "SELECT uuid, path FROM registry_packages WHERE name = ? ORDER BY uuid", (name,))
    ranking = pkgeval_ranking(db, PACKAGE_RANK_DAYS, "user")
    rank = nothing
    if ranking !== nothing
        i = findfirst(r -> String(r.name) == name, ranking.ranking)
        if i !== nothing
            r = ranking.ranking[i]
            rank = OrderedDict("since" => ranking.since, "until" => ranking.until, "rank" => Int(r.rank), "of" => length(ranking.ranking),
                               "all" => Int(r.total), "user" => Int(r.user), "ci" => Int(r.ci))
        end
    end
    series = download_package(db, name)["series"]
    if !isempty(series)
        cutoff = Dates.format(Date(series[end]["date"]) - Day(PACKAGE_DOWNLOAD_DAYS - 1), dateformat"yyyy-mm-dd")
        series = filter(s -> s["date"] >= cutoff, series)
    end
    history = pkgeval_package(db, name)["history"]
    badge = isempty(history) ? nothing : get(pkgeval_badge_states(db; name), name, nothing)
    return OrderedDict(
        "name" => name,
        "registry" => [OrderedDict("uuid" => String(r.uuid), "path" => js(r.path)) for r in reg],
        "downloads" => OrderedDict("rank" => rank, "days" => PACKAGE_DOWNLOAD_DAYS, "series" => series),
        "pkgeval" => OrderedDict("badge" => badge, "history" => history),
        "ttfx" => package_ttfx(db, name))
end

# --- agents ------------------------------------------------------------------

const AGENT_RETAIN_MONTHS = 12

# The clusters whose agents the Workers tab covers: Julia (the build, test and
# launch queues) and Secure (julia-publish and julia-promote). The others serve
# the GPU packages, Yggdrasil and the JuliaCI cluster's smoke tests, whose
# default queue would otherwise pass for Secure's.
const WORKER_CLUSTERS = ("ae7e6bd1-fde8-433d-bac7-9d2d01108ed6",  # Julia
                         "fd6c2af4-60c1-40ee-bdd5-88ecb6698fbc")  # Secure

# SQL condition on the agents row `a` for a worker agent. An agent not seen
# since its cluster was first recorded is kept, so an idle or dead host of
# the Julia cluster still shows until it runs a job again.
worker_agent(a) = "($a.cluster_id IS NULL OR $a.cluster_id IN ($(join(("'$c'" for c in WORKER_CLUSTERS), ", "))))"

# Fixed field order, as the fetcher wrote it, so the file diffs cleanly
job_record(j) = OrderedDict{String,Any}("name" => get(j, :name, ""), "pipeline" => get(j, :pipeline, ""),
                                        "build" => get(j, :build, nothing), "started_at" => get(j, :started_at, ""))

"Time of the latest snapshot (the agents' generated_at), or the source's last run."
function agents_generated_at(db)
    r = rows(db, "SELECT MAX(time) AS t FROM agent_snapshots")
    return isempty(r) || r[1].t === missing ? generated_at(db, "agents") : String(r[1].t)
end

# The fetcher used to delete agents and month files older than a year;
# now the window is applied here, relative to the latest snapshot.
agents_cutoff(gen) = Store.iso(DateTime(gen, Store.ISO_SECONDS) - Month(AGENT_RETAIN_MONTHS))

# The size an agent's job asked the scheduler for, from the agent's `sched_*` tags
# (JuliaCI/sandboxed-buildkite-agent starts each per-job agent with its job's): cpus,
# cpus_limit, mem_gib and mem_limit_gib as it set them, or nothing for an agent with
# none. On macOS a job without them has the whole host to itself. Tags are whatever
# an agent was started with, so anything unexpected in them counts as no size.
function agent_sched(meta_data)
    meta_data isa AbstractString || return nothing
    tags = try
        JSON3.read(meta_data)
    catch
        return nothing
    end
    tags isa AbstractVector || return nothing
    sched = OrderedDict{String,Any}()
    for tag in tags
        tag isa AbstractString || continue
        m = match(r"^sched_(\w+)=(\d+)$", tag)
        n = m === nothing ? nothing : tryparse(Int, m.captures[2])
        n === nothing || (sched[m.captures[1]] = n)
    end
    return isempty(sched) ? nothing : sched
end

"The latest details of the worker agents, or with `queue` of that queue's agents, whichever cluster they are in."
function agents_latest(db; queue="")
    gen = agents_generated_at(db)
    records = OrderedDict{String,Any}()
    cutoff = agents_cutoff(gen)
    which, params = isempty(queue) ? (worker_agent("a"), (cutoff,)) : ("a.queue = ?", (cutoff, queue))
    for a in rows(db, "SELECT * FROM agents a WHERE last_seen >= ? AND $which ORDER BY name", params)
        records[String(a.name)] = OrderedDict{String,Any}(
            "hostname" => String(a.hostname), "queue" => String(a.queue), "os" => String(a.os), "arch" => String(a.arch),
            "version" => String(a.version), "state" => String(a.state), "connected_at" => jstr(a.connected_at),
            "first_seen" => jstr(a.first_seen), "last_seen" => jstr(a.last_seen), "sched" => agent_sched(a.meta_data),
            "job" => a.job_json === missing ? nothing : job_record(JSON3.read(String(a.job_json))))
    end
    return OrderedDict{String,Any}("generated_at" => gen, "agents" => records)
end

"Snapshots from `since` on (all retained ones by default), oldest first."
function agent_snapshots(db; since="")
    since = isempty(since) ? agents_cutoff(agents_generated_at(db)) : since
    members = Dict{String,Vector{String}}()
    for r in rows(db, "SELECT m.time, m.agent_name FROM agent_snapshot_members m LEFT JOIN agents a ON a.name = m.agent_name " *
                      "WHERE m.time >= ? AND $(worker_agent("a")) ORDER BY m.time, m.agent_name", (since,))
        push!(get!(members, String(r.time), String[]), String(r.agent_name))
    end
    return [OrderedDict("time" => String(r.time), "connected" => get(members, String(r.time), String[]))
            for r in rows(db, "SELECT time FROM agent_snapshots WHERE time >= ? ORDER BY time", (since,))]
end

# Buildkite states of a job that is still waiting for an agent
const QUEUED_STATES = ("scheduled", "reserved", "assigned", "accepted", "limited", "limiting")

# The pipelines whose jobs pool_jobs records
const POOL_PIPELINES = ("julia-pr", "julia-ci")
# How long a snapshot's count of other pipelines' jobs stands; agents are fetched
# every 5 minutes, and this covers a full run that holds the others up
const SNAPSHOT_HOLD = Minute(45)

"""
    other_running(db, start, step, n)

Per pool (queue, os and arch of the agent), how many of its agents were running
a job of a pipeline that pool_jobs does not record, at each of the `n` samples
from `start`, `step` seconds apart. Those jobs hold the same agents as the
julia-pr and julia-ci ones. Each sample takes the latest snapshot before it,
and counts nothing when there is none in the last `SNAPSHOT_HOLD`.
"""
function other_running(db, start, step, n)
    lo = Store.iso(start - SNAPSHOT_HOLD)
    times = [DateTime(String(r.time), Store.ISO_SECONDS)
             for r in rows(db, "SELECT DISTINCT time FROM agent_snapshot_members WHERE time >= ? AND pipeline IS NOT NULL ORDER BY time", (lo,))]
    counts = Dict{Tuple{String,String,String},Dict{DateTime,Int}}()
    known = join(("'$p'" for p in POOL_PIPELINES), ", ")
    for r in rows(db, "SELECT m.time, a.queue, a.os, a.arch, COUNT(*) AS n FROM agent_snapshot_members m " *
                      "JOIN agents a ON a.name = m.agent_name WHERE m.time >= ? AND m.pipeline <> '' AND $(worker_agent("a")) " *
                      "AND m.pipeline NOT IN ($known) GROUP BY m.time, a.queue, a.os, a.arch", (lo,))
        get!(Dict{DateTime,Int}, counts, (String(r.queue), String(r.os), String(r.arch)))[DateTime(String(r.time), Store.ISO_SECONDS)] = Int(r.n)
    end
    out = Dict{Tuple{String,String,String},Vector{Int}}()
    for (pool, at) in counts
        v = zeros(Int, n)
        k = 0
        for i in 1:n
            t = start + Second((i - 1) * step)
            while k < length(times) && times[k+1] <= t
                k += 1
            end
            k > 0 && t - times[k] <= SNAPSHOT_HOLD && (v[i] = get(at, times[k], 0))
        end
        out[pool] = v
    end
    return out
end

"""
    pool_slots(db, cutoff)

Agent slots per pool (queue, os, arch) from the agents seen since `cutoff`,
the other pools each one shares its hosts with, each pool's hosts, and the most
jobs each host was seen running at once. Each host's scheduler
(JuliaCI/sandboxed-buildkite-agent) gives every agent group enough slots to
fill the host's CPUs alone, and all the groups draw on those same CPUs. A Mac,
for example, runs one build or one test at a time. So a pool gets at most as
many slots on a host as the host was ever seen running at once, and two pools
share a host when their slots there add up to more than that.
"""
function pool_slots(db, cutoff)
    names = Dict{Tuple{String,String,String},Dict{String,Int}}()
    for r in rows(db, "SELECT hostname, queue, os, arch, COUNT(*) AS n FROM agents a WHERE last_seen >= ? AND $(worker_agent("a")) " *
                      "GROUP BY hostname, queue, os, arch", (cutoff,))
        get!(Dict{String,Int}, names, (String(r.queue), String(r.os), String(r.arch)))[String(r.hostname)] = Int(r.n)
    end
    peak = Dict{String,Int}()
    for r in rows(db, "SELECT hostname, MAX(n) AS n FROM (SELECT m.time, a.hostname, COUNT(*) AS n " *
                      "FROM agent_snapshot_members m JOIN agents a ON a.name = m.agent_name " *
                      "WHERE m.time >= ? AND $(worker_agent("a")) GROUP BY m.time, a.hostname) GROUP BY hostname", (cutoff,))
        peak[String(r.hostname)] = Int(r.n)
    end
    # A host never seen mid-job has no known limit
    cap(h, n) = min(n, get(peak, h, n))
    slots = Dict(p => sum(cap(h, n) for (h, n) in hosts) for (p, hosts) in names)
    shared = Dict{Tuple{String,String,String},Set{Tuple{String,String,String}}}()
    for (p, hp) in names, (q, hq) in names
        p < q || continue
        if any(h -> haskey(hq, h) && cap(h, hp[h]) + cap(h, hq[h]) > get(peak, h, typemax(Int)), keys(hp))
            push!(get!(Set{Tuple{String,String,String}}, shared, p), q)
            push!(get!(Set{Tuple{String,String,String}}, shared, q), p)
        end
    end
    hosts = Dict(p => sort!(collect(keys(hs))) for (p, hs) in names)
    return slots, shared, hosts, peak
end

"""
    pool_backlog(db; since="")

For each agent pool (queue, os and arch) the julia-pr and julia-ci jobs asked
for, how many were waiting for an agent and how many were running, sampled
every `step_s` seconds from `since` (all retained jobs by default) to now, with the longest wait among the waiting jobs at each
sample, the agent slots seen for the pool in the last 30 days and the pools
sharing its hosts (see `pool_slots`). The same
series per pipeline are under `by_pipeline`, so master (julia-ci) and pull
request (julia-pr) jobs can be told apart. Its `other` entry counts the pool's
agents busy with jobs of any other pipeline, from the agent snapshots (see
`other_running`); their waiting jobs are not known, so it never has any.
The pool and each julia-pr and julia-ci entry split the same series again by
the jobs' Buildkite priority under `by_priority`, keyed by the number as a
string, highest first. `waiting_jobs` lists the pool's jobs waiting now in the
order an agent takes them (highest priority, then longest waiting), each with
its build, name, priority, and the build's pull request and branch. `now` has the
pool at the latest agents ingest, which the samples round down to 5 minutes, with
`blocked`, the jobs of unfinished builds still waiting for another job to finish,
and under `benchmarks` the same counts of the TTFX and Runtime benchmarks jobs.
"""
# The start of a window over pool_jobs from `since`: no earlier than the
# oldest job kept, on a 5-minute multiple, so the Workers charts share it
function pool_jobs_start(db, since, now_t)
    first_r = rows(db, "SELECT MIN(runnable_at) AS t FROM pool_jobs")[1].t
    start = isempty(since) ? DateTime(0) : DateTime(since[1:min(end, 19)], length(since) <= 10 ? dateformat"yyyy-mm-dd" : dateformat"yyyy-mm-ddTHH:MM:SS")
    start = max(start, first_r === missing ? now_t - Day(7) : floor(DateTime(String(first_r), Store.ISO_SECONDS), Minute(5)))
    return min(start, now_t)
end

function pool_backlog(db; since="")
    now_t = floor(now(UTC), Minute(5))
    start = pool_jobs_start(db, since, now_t)
    span = Dates.value(now_t - start) ÷ 1000
    # At most about 1000 samples, on 5-minute multiples
    step = max(300, cld(span, 1000 * 300) * 300)
    n = span ÷ step + 1
    t0 = datetime2unix(start)
    secs(x) = datetime2unix(DateTime(String(x), Store.ISO_SECONDS))
    now_s = datetime2unix(now(UTC))
    # Sample i (0-based) is at t0 + i*step; an interval [a, b) covers samples first_at(a) .. first_at(b)-1
    first_at(x) = clamp(ceil(Int, (x - t0) / step), 0, n)
    # Per pool, pipeline and priority: changes in waiting and running per sample, and the waits
    pools = OrderedDict{Tuple{String,String,String},Dict{Tuple{String,Int},Any}}()
    acc(q, o, a, pipeline, priority) = get!(get!(pools, (q, o, a), Dict{Tuple{String,Int},Any}()), (pipeline, priority)) do
        (waiting=zeros(Int, n + 1), running=zeros(Int, n + 1), waits=Tuple{Float64,Float64}[])
    end
    gen = agents_generated_at(db)
    gen_s = datetime2unix(DateTime(gen, Store.ISO_SECONDS))
    # The same split as of the latest ingest, and by benchmark
    current = Dict{Tuple{String,String,String},Dict{Tuple{String,Int,String},Dict{String,Int}}}()
    tally(q, o, a, pipeline, priority, benchmark) = get!(get!(current, (q, o, a), Dict{Tuple{String,Int,String},Dict{String,Int}}()), (pipeline, priority, benchmark)) do
        Dict("waiting" => 0, "running" => 0, "blocked" => 0, "oldest_wait_s" => 0)
    end
    for r in rows(db, "SELECT pipeline, name, queue, os, arch, priority, state, runnable_at, started_at, finished_at FROM pool_jobs " *
                      "WHERE runnable_at < ? AND (finished_at IS NULL OR finished_at >= ?)",
                  (Store.iso(now_t + Minute(5)), Store.iso(start)))
        p = acc(String(r.queue), String(r.os), String(r.arch), String(r.pipeline), Int(r.priority))
        a = secs(r.runnable_at)
        if r.finished_at === missing && (r.started_at !== missing || String(r.state) in QUEUED_STATES)
            c = tally(String(r.queue), String(r.os), String(r.arch), String(r.pipeline), Int(r.priority), Store.benchmark_job(String(r.name)))
            if r.started_at !== missing
                c["running"] += 1
            else
                c["waiting"] += 1
                c["oldest_wait_s"] = max(c["oldest_wait_s"], round(Int, gen_s - a))
            end
        end
        # Waiting ends when the job starts, or when it is canceled before starting.
        # A job skipped with its build has neither time and never waited for an agent.
        b = r.started_at !== missing ? secs(r.started_at) :
            r.finished_at !== missing ? secs(r.finished_at) :
            String(r.state) in QUEUED_STATES ? now_s : a
        if b > a
            p.waiting[first_at(a)+1] += 1
            p.waiting[first_at(b)+1] -= 1
            push!(p.waits, (a, b))
        end
        if r.started_at !== missing
            s0 = secs(r.started_at)
            s1 = r.finished_at === missing ? now_s : secs(r.finished_at)
            p.running[first_at(s0)+1] += 1
            p.running[first_at(s1)+1] -= 1
        end
    end
    # The jobs waiting now, per pool, in the order an agent takes them
    waiting_now = Dict{Tuple{String,String,String},Vector{Any}}()
    queued = join(("'$st'" for st in QUEUED_STATES), ", ")
    for r in rows(db, "SELECT job_uuid, pipeline, build, name, queue, os, arch, priority, runnable_at, pull_request, branch " *
                      "FROM pool_jobs WHERE started_at IS NULL AND finished_at IS NULL AND state IN ($queued) " *
                      "ORDER BY priority DESC, runnable_at, build, name")
        push!(get!(Vector{Any}, waiting_now, (String(r.queue), String(r.os), String(r.arch))),
              OrderedDict{String,Any}("job" => r.job_uuid, "pipeline" => r.pipeline, "build" => r.build, "name" => r.name,
                                      "benchmark" => Store.benchmark_job(String(r.name)),
                                      "priority" => r.priority, "runnable_at" => r.runnable_at,
                                      "pull_request" => coalesce(r.pull_request, nothing), "branch" => coalesce(r.branch, nothing)))
    end
    stored = rows(db, "SELECT value FROM meta WHERE key = 'pool_blocked'")
    blocked = isempty(stored) ? [] : JSON3.read(String(stored[1].value))
    for r in blocked
        # A pool with only blocked jobs still gets a row
        acc(String(r.queue), String(r.os), String(r.arch), String(r.pipeline), Int(r.priority))
        # Counts from before the fetcher split them have no benchmark
        tally(String(r.queue), String(r.os), String(r.arch), String(r.pipeline), Int(r.priority), String(get(r, :benchmark, "")))["blocked"] = Int(r.n)
    end
    others = other_running(db, start, step, n)
    others_now = other_running(db, DateTime(gen, Store.ISO_SECONDS), step, 1)
    slots, shared, hosts, peak = pool_slots(db, Store.iso(DateTime(gen, Store.ISO_SECONDS) - Day(30)))
    function series(p)
        # Longest wait at each sample: the earliest start among the jobs still waiting
        p = (waiting=p.waiting, running=p.running, waits=sort!(p.waits))
        heap = BinaryMinHeap{Tuple{Float64,Float64}}()
        oldest = zeros(Int, n)
        k = 1
        for i in 1:n
            t = t0 + (i - 1) * step
            while k <= length(p.waits) && p.waits[k][1] <= t
                push!(heap, p.waits[k])
                k += 1
            end
            while !isempty(heap) && first(heap)[2] <= t
                pop!(heap)
            end
            oldest[i] = isempty(heap) ? 0 : round(Int, t - first(heap)[1])
        end
        return OrderedDict{String,Any}("waiting" => cumsum(p.waiting)[1:n], "running" => cumsum(p.running)[1:n],
                                       "oldest_wait_s" => oldest)
    end
    # The series of several (pipeline, priority) accumulators together
    function merged(parts)
        length(parts) == 1 && return series(only(parts))
        return series((waiting=sum(x -> x.waiting, parts), running=sum(x -> x.running, parts),
                       waits=reduce(vcat, (x.waits for x in parts))))
    end
    function by_priority(per, keep)
        prios = sort!(unique(pr for (pl, pr) in keys(per) if keep(pl)); rev=true)
        return OrderedDict{String,Any}(string(pr) => merged([v for ((pl, x), v) in per if keep(pl) && x == pr]) for pr in prios)
    end
    now_counts(parts) = OrderedDict{String,Any}("waiting" => sum(x -> x["waiting"], parts; init=0),
                                                "running" => sum(x -> x["running"], parts; init=0),
                                                "blocked" => sum(x -> x["blocked"], parts; init=0),
                                                "oldest_wait_s" => maximum(x -> x["oldest_wait_s"], parts; init=0))
    function now_totals(per)
        counts = now_counts(values(per))
        benchmarks = sort!(unique(k[3] for k in keys(per) if !isempty(k[3])))
        isempty(benchmarks) || (counts["benchmarks"] = OrderedDict(b => now_counts([v for (k, v) in per if k[3] == b]) for b in benchmarks))
        return counts
    end
    # Agents busy with other pipelines' jobs count as running, with no priority
    function pool_now(per, other)
        totals = now_totals(per)
        totals["running"] += other
        totals["by_priority"] = OrderedDict(string(pr) => now_totals(filter(kv -> kv.first[2] == pr, per))
                                            for pr in sort!(unique(k[2] for k in keys(per)); rev=true))
        totals["by_pipeline"] = OrderedDict{String,Any}(pl => now_totals(filter(kv -> kv.first[1] == pl, per))
                                                        for pl in sort!(unique(k[1] for k in keys(per))))
        other > 0 && (totals["by_pipeline"]["other"] = OrderedDict{String,Any}("waiting" => 0, "running" => other, "blocked" => 0, "oldest_wait_s" => 0))
        return totals
    end
    out = Any[]
    for ((q, o, a), per) in pools
        by = OrderedDict{String,Any}()
        for pl in sort!(unique(first.(keys(per))))
            s = merged([v for ((x, _), v) in per if x == pl])
            s["by_priority"] = by_priority(per, ==(pl))
            by[pl] = s
        end
        if haskey(others, (q, o, a))
            by["other"] = OrderedDict{String,Any}("waiting" => zeros(Int, n), "running" => others[(q, o, a)],
                                                  "oldest_wait_s" => zeros(Int, n))
        end
        parts = collect(values(by))
        push!(out, OrderedDict{String,Any}("queue" => q, "os" => o, "arch" => a, "slots" => get(slots, (q, o, a), nothing),
                                           "hosts" => get(hosts, (q, o, a), String[]),
                                           "shared_with" => [OrderedDict("queue" => sq, "os" => so, "arch" => sa)
                                                             for (sq, so, sa) in sort!(collect(get(shared, (q, o, a), ())))],
                                           "waiting" => sum(x -> x["waiting"], parts), "running" => sum(x -> x["running"], parts),
                                           "oldest_wait_s" => reduce((x, y) -> max.(x, y), (x["oldest_wait_s"] for x in parts)),
                                           "by_pipeline" => by, "by_priority" => by_priority(per, Returns(true)),
                                           "now" => pool_now(get(current, (q, o, a), Dict{Tuple{String,Int,String},Dict{String,Int}}()),
                                                             only(get(others_now, (q, o, a), [0]))),
                                           "waiting_jobs" => get(waiting_now, (q, o, a), Any[])))
    end
    sort!(out; by=p -> -maximum(p["waiting"]; init=0))
    return OrderedDict{String,Any}("generated_at" => gen, "start" => Store.iso(start), "step_s" => step, "n" => n,
                                   "host_slots" => OrderedDict(h => peak[h] for h in sort!(unique(h for p in out for h in p["hosts"])) if haskey(peak, h)),
                                   "pipelines" => collect(POOL_PIPELINES), "pools" => out)
end

"""
    worker_time(db; days=7)

Agent time of the julia-pr and julia-ci jobs that finished in the `days`
before the latest agents snapshot, from start to finish, summed per pipeline,
job name, pool (queue, os and arch) and final state. Jobs still running are
left out, so every job counted ran to its end.
"""
function worker_time(db; days=7)
    gen = agents_generated_at(db)
    stop = DateTime(gen, Store.ISO_SECONDS)
    start = Store.iso(stop - Day(days))
    out = Any[]
    for r in rows(db, "SELECT pipeline, name, queue, os, arch, state, COUNT(*) AS n, " *
                      "SUM(strftime('%s', finished_at) - strftime('%s', started_at)) AS s FROM pool_jobs " *
                      "WHERE started_at IS NOT NULL AND finished_at >= ? AND finished_at < ? " *
                      "GROUP BY pipeline, name, queue, os, arch, state ORDER BY s DESC",
                  (start, gen))
        push!(out, OrderedDict{String,Any}("pipeline" => r.pipeline, "name" => r.name, "queue" => r.queue,
                                           "os" => r.os, "arch" => r.arch, "state" => r.state,
                                           "jobs" => r.n, "seconds" => max(0, r.s)))
    end
    return OrderedDict{String,Any}("generated_at" => gen, "start" => start, "end" => gen, "days" => days, "rows" => out)
end

# Agent time per julia-pr and julia-ci build whose first job became runnable
# from `since`, from start to finish of each of its jobs, with the build's
# job count and outcome: passed when every job passed or was skipped,
# canceled when any job was, failed otherwise. A build with a job still
# waiting or running is left out. Columns per pipeline, oldest build first.
function build_hours(db; since="")
    start_t = pool_jobs_start(db, since, floor(now(UTC), Minute(5)))
    start = Store.iso(start_t)
    # No build runs for two days, so its jobs are all after this
    early = Store.iso(start_t - Day(2))
    open = join(("'$st'" for st in (QUEUED_STATES..., "running", "canceling", "timing_out")), ", ")
    out = OrderedDict{String,Any}()
    for r in rows(db, "SELECT pipeline, build, MIN(runnable_at) AS created, COUNT(*) AS jobs, " *
                      "SUM(CASE WHEN started_at IS NOT NULL AND finished_at IS NOT NULL " *
                      "THEN MAX(0, strftime('%s', finished_at) - strftime('%s', started_at)) ELSE 0 END) AS s, " *
                      "SUM(state IN ($open)) AS open, SUM(state = 'canceled') AS canceled, " *
                      "SUM(state NOT IN ('passed', 'skipped')) AS bad FROM pool_jobs WHERE runnable_at >= ? " *
                      "GROUP BY pipeline, build HAVING created >= ? AND open = 0 ORDER BY created",
                  (early, start))
        c = get!(out, String(r.pipeline)) do
            OrderedDict{String,Any}("build" => Int[], "created" => String[], "seconds" => Int[], "jobs" => Int[], "outcome" => String[])
        end
        push!(c["build"], r.build)
        push!(c["created"], String(r.created))
        push!(c["seconds"], r.s)
        push!(c["jobs"], r.jobs)
        push!(c["outcome"], r.bad == 0 ? "passed" : r.canceled > 0 ? "canceled" : "failed")
    end
    return OrderedDict{String,Any}("generated_at" => agents_generated_at(db), "start" => start, "pipelines" => out)
end

# --- health --------------------------------------------------------------------

# Percent of the volume holding the database in use (df), or nothing
function disk_used_pct(db)
    try
        lines = split(read(`df -P $(dirname(abspath(db.file)))`, String), '\n'; keepempty=false)
        length(lines) >= 2 || return nothing
        return parse(Int, rstrip(split(lines[end])[5], '%'))
    catch
        return nothing
    end
end

# --- github ------------------------------------------------------------------

const GH_WINDOW_DAYS = 30

# Per day from the first issue: how many issues and pull requests were open at
# the end of it, how many were opened, closed and merged in it, how many master
# commits landed, and over the trailing GH_WINDOW_DAYS days the distinct commit
# authors and pull request openers and the median days a merged pull request was
# open. A reopened item counts as open from its creation to its latest close,
# which is all the listing keeps. `since` (a day or an instant) trims the arrays;
# the open counts and windows still count everything before it.
function github_activity(db; since="")
    first_at = rows(db, "SELECT MIN(created_at) AS t FROM gh_items")[1].t
    first_at === missing && return OrderedDict("generated_at" => generated_at(db, "github"), "start" => nothing, "series" => OrderedDict())
    day(s) = Date(SubString(s, 1, 10))
    first_created = day(String(first_at))
    last_day = Date(now(UTC))
    start = isempty(since) ? first_created : clamp(Date(since[1:10]), first_created, last_day)
    # The days counted start a window before `start`, for the trailing windows;
    # what came before them only adds to the open counts
    first_day = max(first_created, start - Day(GH_WINDOW_DAYS - 1))
    from = string(first_day)
    items = rows(db, "SELECT kind, author, created_at, closed_at, merged_at FROM gh_items WHERE created_at >= ? OR closed_at >= ? OR merged_at >= ?",
                 (from, from, from))
    whole = first_day == first_created
    # Read through the index only for a window: for all of it, a scan is faster
    commits = rows(db, "SELECT author, committed_at FROM commits WHERE " * (whole ? "+committed_at >= ?" : "committed_at >= ?"), (from,))
    open_before = whole ? (issues=0, prs=0) :
        rows(db, "SELECT COALESCE(SUM(kind = 'issue' AND created_at < ?), 0) - COALESCE(SUM(kind = 'issue' AND closed_at < ?), 0) AS issues, " *
                 "COALESCE(SUM(kind != 'issue' AND created_at < ?), 0) - COALESCE(SUM(kind != 'issue' AND COALESCE(merged_at, closed_at) < ?), 0) AS prs " *
                 "FROM gh_items", (from, from, from, from))[1]
    n = Dates.value(last_day - first_day) + 1
    ix(s) = Dates.value(day(String(s)) - first_day) + 1
    names = ["issues_opened", "issues_closed", "prs_opened", "prs_merged", "prs_closed", "commits"]
    counts = OrderedDict(k => zeros(Int, n) for k in names)
    bump!(k, s) = s === missing || !(1 <= ix(s) <= n) || (counts[k][ix(s)] += 1)
    pr_authors = [String[] for _ in 1:n]
    merge_days = [Float64[] for _ in 1:n]
    for r in items
        if r.kind == "issue"
            bump!("issues_opened", r.created_at)
            bump!("issues_closed", r.closed_at)
        else
            bump!("prs_opened", r.created_at)
            r.author === missing || ix(r.created_at) < 1 || push!(pr_authors[ix(r.created_at)], String(r.author))
            if r.merged_at !== missing
                bump!("prs_merged", r.merged_at)
                d = (Store.parse_upstream(String(r.merged_at)) - Store.parse_upstream(String(r.created_at))).value / 86_400_000
                1 <= ix(r.merged_at) <= n && push!(merge_days[ix(r.merged_at)], d)
            else
                bump!("prs_closed", r.closed_at)
            end
        end
    end
    commit_authors = [String[] for _ in 1:n]
    for c in commits
        1 <= ix(c.committed_at) <= n || continue
        counts["commits"][ix(c.committed_at)] += 1
        c.author === missing || push!(commit_authors[ix(c.committed_at)], String(c.author))
    end
    open_issues = Int(open_before.issues) .+ cumsum(counts["issues_opened"] .- counts["issues_closed"])
    open_prs = Int(open_before.prs) .+ cumsum(counts["prs_opened"] .- counts["prs_merged"] .- counts["prs_closed"])
    # Distinct names over the trailing window, by a sliding count per name
    function distinct_window(per_day)
        live = Dict{String,Int}()
        out = zeros(Int, n)
        for i in 1:n
            for a in per_day[i]
                live[a] = get(live, a, 0) + 1
            end
            if i > GH_WINDOW_DAYS
                for a in per_day[i-GH_WINDOW_DAYS]
                    (live[a] -= 1) == 0 && delete!(live, a)
                end
            end
            out[i] = length(live)
        end
        return out
    end
    merge_median = Vector{Union{Nothing,Float64}}(nothing, n)
    for i in 1:n
        v = reduce(vcat, merge_days[max(1, i - GH_WINDOW_DAYS + 1):i])
        isempty(v) || (merge_median[i] = round(median(v); digits=2))
    end
    series = OrderedDict{String,Any}("open_issues" => open_issues, "open_prs" => open_prs)
    merge!(series, counts)
    series["commit_authors"] = distinct_window(commit_authors)
    series["pr_authors"] = distinct_window(pr_authors)
    series["merge_days"] = merge_median
    lo = Dates.value(start - first_day) + 1
    return OrderedDict("generated_at" => generated_at(db, "github"), "start" => string(start),
                       "window_days" => GH_WINDOW_DAYS,
                       "series" => OrderedDict(k => v[lo:end] for (k, v) in series))
end

# The newest instant or day each source has data for: a run that succeeds
# without storing anything (an upstream returning nothing) shows here.
const LATEST_DATA = Dict(
    "timing" => "SELECT MAX(created_at) AS t FROM builds",
    "benchmarks" => "SELECT MAX(date) AS t FROM bench_reports",
    "pkgeval" => "SELECT MAX(date) AS t FROM pkgeval_reports",
    "ttfx" => "SELECT MAX(build_created_at) AS t FROM ttfx_jobs",
    "runtime" => "SELECT MAX(build_created_at) AS t FROM rtb_jobs",
    "sizes" => "SELECT MAX(merged_at) AS t FROM size_builds WHERE source IN ('ci', 'pr')",
    "docs" => "SELECT MAX(started_at) AS t FROM docs_jobs",
    "packages" => "SELECT MAX(date) AS t FROM dl_series",
    "agents" => "SELECT MAX(time) AS t FROM agent_snapshots",
    "github" => "SELECT MAX(gh_updated_at) AS t FROM gh_items")

# /healthz for monitoring: the latest run and latest success per source,
# the newest data each holds, and the disk.
function health(db)
    sources = OrderedDict{String,Any}()
    for r in rows(db, "SELECT source, MAX(CASE WHEN ok = 1 THEN finished_at END) AS last_ok_at, MAX(started_at) AS last_run_at " *
                      "FROM source_runs GROUP BY source ORDER BY source")
        source = String(r.source)
        last = rows(db, "SELECT ok, rows_written, error, finished_at FROM source_runs WHERE source = ? ORDER BY id DESC LIMIT 1", (source,))[1]
        latest = haskey(LATEST_DATA, source) ? js(rows(db, LATEST_DATA[source])[1].t) : nothing
        sources[source] = OrderedDict("last_ok_at" => js(r.last_ok_at), "last_run_at" => js(r.last_run_at),
                                      "last_ok" => last.ok === missing ? nothing : last.ok == 1,
                                      "last_rows" => js(last.rows_written), "last_error" => js(last.error),
                                      "latest_data" => latest)
    end
    return OrderedDict("generated_at" => Store.iso_now(), "change_seq" => Store.current_seq(db),
                       "disk_used_pct" => disk_used_pct(db), "sources" => sources)
end

end # module
