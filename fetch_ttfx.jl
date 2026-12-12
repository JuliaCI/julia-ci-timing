#!/usr/bin/env julia
# Fetch TTFX benchmark results from the julia-ci pipeline on Buildkite.
#
# The TTFX job (JuliaCI/julia-buildkite, utilities/ttfx/) measures every master build on
# the Julia-TTFX-Snippets tasks: per task, precompile time of its packages from a cleared
# cache, then cold load and run time of the task script, each measured in ABBA blocks.
# The job uploads ttfx/results.json (one record per task and block) and
# ttfx/results-meta.json (the build, machine and settings) as artifacts. This script pulls
# both for every finished TTFX job it has not seen and keeps one row per job in the
# database (ttfx_jobs and its children), with the minimum over blocks of each metric per
# task; db/export.jl renders data/ttfx_summary.json.gz from them. The
# job repeats each task script with the GC disabled as well; those give the load, run
# and warm metrics a `_gcoff` counterpart (nothing for jobs from before it did).
# `warm` is the best total (load and run) of the repeats after the cold one, each a
# fresh process that loads the packages again; `warm_run` is the best run alone of
# those repeats, which the load does not dilute.
# A weekly job measures the newest stable release on the same tasks and machines, as a
# reference; its rows have kind 'release' and the release's version and commit. A second
# weekly job does the same for the newest patch release of the LTS series (kind 'lts'),
# and a third for the nightly of the next release's branch (kind 'branch_nightly').
# The nightly schedule's optimized build (PGO and ThinLTO, JULIA_CI_BUILD_MODE=opt) is
# measured too; its rows have kind 'opt'. So is its from-source build (USE_BINARYBUILDER=0,
# for LLVM changes), with kind 'src'; both jobs also measure the regular build of the same
# commit, as arm `base`. Once a release branch has commits of its own,
# julia-ci measures each of its builds as it does master's; those rows have kind
# 'release_branch'.
# Jobs whose driver logs invalidations add, per task, how many MethodInstances the task
# script invalidated, and the top causes (ttfx_invalidation_causes). Separately, every
# job's ttfx/trace-compile.tar.gz is parsed for the methods compiled again because an
# invalidation dropped their code (ttfx_traces, ttfx_recompiles; see refresh_traces!),
# and its ttfx/manifests.tar.gz for the package versions each task resolved
# (ttfx_packages, ttfx_package_sets; see refresh_manifests!).
# Jobs from 2026-11-12 on (JuliaCI/julia-buildkite#777) also time julia's own startup
# before the tasks, uploaded as ttfx/startup.json: per arm and block, many runs of
# `julia -e ''` and of the REPL to its first prompt. ttfx_startup keeps each arm's
# minimum over blocks of the block medians. Their results.json records add
# `preload_times`, from spawning the task's process to its first marker, which with the
# load gives the `startup_load` metric.
# Jobs whose driver reads the hardware counters (JuliaCI/julia-buildkite#794) record
# retired instructions and CPU cycles too, which follow the work done rather than how
# long the machine took over it: `precompile_counters`, those of every process of the
# precompile together, and `load_counters` and `run_counters`, those of the task script's
# own thread over each phase of one more untimed run. They become the
# `*_instructions` and `*_cycles` metrics, the minimum over blocks like the times.
# startup.json has the whole process's counts of the startup runs, kept in ttfx_startup.
# It also keeps the latest comparison of each job variant of each open pull request in
# ttfx_prs (see below).

using HTTP
using JSON3
using Dates
using CodecZlib: GzipDecompressor
using Tar
using TOML
using DataStructures: OrderedDict

# The package has the store precompiled
using CITiming.Store
include(joinpath(@__DIR__, "db", "Fetch.jl"))
using SQLite, DBInterface

const CI_PIPELINE = "julia-ci"
# Job label is ":macos: TTFX <triplet>" (pipelines/main/misc/ttfx/ttfx_macos.yml),
# ":macos: TTFX release <triplet>", ":macos: TTFX lts <triplet>" and
# ":macos: TTFX branch nightly <triplet>" for the weekly references, or
# ":macos: TTFX opt <triplet>" for the nightly optimized build, or ":macos: TTFX src <triplet>"
# for the nightly from-source build; the triplet keeps the
# group's "Launch TTFX benchmark jobs" step from matching
const TTFX_JOB = r"\bTTFX\s+(?:(release|lts|opt|src|branch nightly)\s+)?([a-z0-9_]+-[a-z0-9_-]+)$"
const FINISHED_STATES = ("passed", "failed", "timed_out")
# Metric order in each task's array; the frontend indexes by this. A metric added
# later leaves earlier rows' arrays short: the newest REFETCH_BUILDS such rows are
# fetched again in case the job already recorded it, the rest are padded.
const METRICS = ("precompile", "load", "run", "warm", "load_gcoff", "run_gcoff", "warm_gcoff", "invalidated",
                 "load_stdlibs", "precompile_stdlibs", "run_stdlibs", "startup_load",
                 "precompile_instructions", "load_instructions", "run_instructions",
                 "precompile_cycles", "load_cycles", "run_cycles", "warm_run", "warm_run_gcoff")
const REFETCH_BUILDS = 30

# A record's `invalidations` (block 1, from the job's untimed invalidation run): the
# MethodInstances invalidated over the load and run phases, split by how, and the top
# causes of each kind as (phase, kind, rank, cause, n). Nothing for a record without it.
function record_invalidations(r)
    inv = get(r, :invalidations, nothing)
    inv === nothing && return nothing
    total = by_definition = rejected = 0
    causes = Any[]
    for phase in ("load", "run")
        p = get(inv, Symbol(phase), nothing)
        p === nothing && continue
        total += Int(p.invalidated)
        by_definition += Int(p.by_definition)
        rejected += Int(p.rejected_at_load)
        for (kind, key) in (("definition", :top_definitions), ("rejected", :top_rejected))
            for (rank, (cause, n)) in enumerate(get(p, key, []))
                push!(causes, (phase, kind, rank, String(cause), Int(n)))
            end
        end
    end
    return (; invalidated=total, by_definition, rejected, causes)
end

# results.json records for one arm, reduced to the minimum over blocks of each metric.
# Cold numbers are the first repeat; "warm" is the best of the later repeats' totals,
# matching ttfx_compare.jl in julia-buildkite, and "warm_run" the best of their runs. A task that never produced a sample is
# listed under `failed` with its first error instead. `invalidations` holds, per task,
# record_invalidations of the record that has them.
function summarize_records(records, arm)
    bytask = Dict{String,Vector{Any}}()
    for r in records
        String(get(r, :arm, "")) == arm || continue
        name = String(r.package) * "/" * String(r.task)
        push!(get!(bytask, name, Any[]), r)
    end
    tasks = Dict{String,Any}()
    failed = Dict{String,String}()
    invalidations = Dict{String,Any}()
    nanmin(v) = isempty(v) ? nothing : minimum(v)
    for (name, recs) in bytask
        ok = filter(r -> get(r, :status, "") == "ok", recs)
        if isempty(ok)
            err = something(get(recs[1], :error, nothing), "unknown error")
            failed[name] = first(String(err), 200)
            continue
        end
        precompile = nanmin([Float64(r.precompile_time) for r in ok if get(r, :precompile_time, nothing) !== nothing])
        load = nanmin([Float64(r.load_times[1]) for r in ok if !isempty(r.load_times)])
        run = nanmin([Float64(r.run_times[1]) for r in ok if !isempty(r.run_times)])
        warm = nanmin([minimum(Float64.(r.total_times[2:end])) for r in ok if length(r.total_times) >= 2])
        warm_run = nanmin([minimum(Float64.(r.run_times[2:end])) for r in ok if length(r.run_times) >= 2])
        # The GC-off repeats are optional per record: absent before the driver made
        # them, empty when they failed (`error_gcoff`), which leaves `status` alone
        gcoff(r, key) = get(r, key, Any[])
        load_gcoff = nanmin([Float64(gcoff(r, :load_times_gcoff)[1]) for r in ok if !isempty(gcoff(r, :load_times_gcoff))])
        run_gcoff = nanmin([Float64(gcoff(r, :run_times_gcoff)[1]) for r in ok if !isempty(gcoff(r, :run_times_gcoff))])
        warm_gcoff = nanmin([minimum(Float64.(gcoff(r, :total_times_gcoff)[2:end])) for r in ok if length(gcoff(r, :total_times_gcoff)) >= 2])
        warm_run_gcoff = nanmin([minimum(Float64.(gcoff(r, :run_times_gcoff)[2:end])) for r in ok if length(gcoff(r, :run_times_gcoff)) >= 2])
        # So is the run in a copy of the project with every stdlib added and loaded
        # first (`error_stdlibs`), and the precompile of that copy after the task's own
        load_stdlibs = nanmin([Float64(gcoff(r, :load_times_stdlibs)[1]) for r in ok if !isempty(gcoff(r, :load_times_stdlibs))])
        precompile_stdlibs = nanmin([Float64(r.precompile_time_stdlibs) for r in ok if get(r, :precompile_time_stdlibs, nothing) !== nothing])
        run_stdlibs = nanmin([Float64(gcoff(r, :run_times_stdlibs)[1]) for r in ok if !isempty(gcoff(r, :run_times_stdlibs))])
        # From spawning the process to the end of its cold load, as the job judges it
        startup_load = nanmin([Float64(gcoff(r, :preload_times)[1]) + Float64(r.load_times[1]) for r in ok
                               if !isempty(gcoff(r, :preload_times)) && !isempty(r.load_times)])
        # Retired instructions and CPU cycles, from the jobs whose driver reads them: of
        # every process of the precompile, and of the script's own thread over each
        # phase of the untimed counter run (`error_counters` when that failed)
        counter(key, field) = nanmin([Int(c[field]) for c in (get(r, key, nothing) for r in ok)
                                      if c !== nothing && get(c, field, nothing) !== nothing])
        round3(x) = x === nothing ? nothing : round(x; digits=3)
        k = findfirst(r -> get(r, :invalidations, nothing) !== nothing, ok)
        inv = k === nothing ? nothing : record_invalidations(ok[k])
        inv === nothing || (invalidations[name] = inv)
        tasks[name] = Any[round3(precompile), round3(load), round3(run), round3(warm),
                          round3(load_gcoff), round3(run_gcoff), round3(warm_gcoff),
                          inv === nothing ? nothing : inv.invalidated,
                          round3(load_stdlibs), round3(precompile_stdlibs), round3(run_stdlibs), round3(startup_load),
                          counter(:precompile_counters, :instructions), counter(:load_counters, :instructions),
                          counter(:run_counters, :instructions), counter(:precompile_counters, :cycles),
                          counter(:load_counters, :cycles), counter(:run_counters, :cycles),
                          round3(warm_run), round3(warm_run_gcoff)]
    end
    return tasks, failed, invalidations
end

# startup.json records, per arm: the minimum over blocks of each block's median of the
# `julia -e ''` runs and of the REPL runs, and the first error. A metric no block measured
# is nothing; a REPL that never prompted leaves `error_repl` but not `status`. The same
# for the whole process's instructions and cycles, of the jobs that read them: of one
# more `julia -e ''` per timed run, and of each REPL run up to its prompt.
function summarize_startup(records)
    out = Dict{String,Any}()
    median(x) = (s = sort(x); n = length(s); isodd(n) ? s[(n + 1) ÷ 2] : (s[n ÷ 2] + s[n ÷ 2 + 1]) / 2)
    for arm in unique(String(get(r, :arm, "")) for r in records)
        recs = [r for r in records if String(get(r, :arm, "")) == arm]
        ok = [r for r in recs if get(r, :status, "") == "ok"]
        block_medians(key) = [median(Float64.(r[key])) for r in ok if !isempty(get(r, key, []))]
        best(key) = (v = block_medians(key); isempty(v) ? nothing : round(minimum(v); digits=4))
        count(key) = (v = block_medians(key); isempty(v) ? nothing : round(Int, minimum(v)))
        errs = [get(r, key, nothing) for key in (:error, :error_repl) for r in recs]
        k = findfirst(!isnothing, errs)
        out[arm] = (; startup=best(:startup_times), startup_repl=best(:startup_repl_times),
                    startup_instructions=count(:startup_instructions), startup_repl_instructions=count(:startup_repl_instructions),
                    startup_cycles=count(:startup_cycles), startup_repl_cycles=count(:startup_repl_cycles),
                    runs=sum(length(get(r, :startup_times, [])) for r in ok; init=0),
                    error=k === nothing ? nothing : first(String(errs[k]), 300))
    end
    return out
end

function build_row(build, job, results, meta, startup=nothing)
    arms = meta === nothing ? nothing : get(meta, :arms, nothing)
    order = meta === nothing ? [] : get(meta, :arm_order, [])
    arm = "head" in String.(order) || (arms !== nothing && haskey(arms, :head)) ? "head" :
          isempty(order) ? "head" : String(order[end])
    head = arms === nothing ? nothing : get(arms, Symbol(arm), nothing)
    tasks, failed, invalidations = results === nothing ? (Dict{String,Any}(), Dict{String,String}(), Dict{String,Any}()) :
                                   summarize_records(results, arm)

    name = String(job.name)
    m = match(TTFX_JOB, name)
    triplet = m === nothing ? "" : String(m.captures[2])
    # An optimized build's triplet ends in `opt` (aarch64-apple-darwinopt), whatever the label says
    kind = m === nothing ? "master" : m.captures[1] !== nothing ? replace(String(m.captures[1]), ' ' => '_') :
           endswith(triplet, "opt") ? "opt" : "master"
    # The regular TTFX job of a release branch's own build
    kind == "master" && String(something(get(build, :branch, "master"), "master")) != "master" && (kind = "release_branch")
    raw_message = something(get(build, :message, ""), "")
    message = first(split(String(raw_message), '\n'))
    message = length(message) > 80 ? first(message, 77) * "..." : message
    commit = head !== nothing && haskey(head, :commit) ? String(head.commit) : String(build.commit)
    agent = get(job, :agent, nothing)
    settings = meta === nothing ? nothing : get(meta, :settings, nothing)
    system = meta === nothing ? nothing : get(meta, :system, nothing)
    snippets = meta === nothing ? nothing : get(meta, :snippets, nothing)

    return Dict{String,Any}(
        "build" => build.number,
        "job_id" => String(job.id),
        "triplet" => triplet,
        "kind" => kind,
        "state" => String(get(job, :state, "unknown")),
        "created_at" => Store.iso(Store.parse_upstream(String(build.created_at))),
        "commit" => commit,
        "version" => head !== nothing ? String(get(head, :version, "")) : "",
        "message" => message,
        "agent" => agent === nothing ? "" : String(get(agent, :hostname, "")),
        "cpu" => system === nothing ? "" : String(get(system, :cpu, "")),
        "snippets" => snippets === nothing ? "" : String(get(snippets, :commit, "")),
        "blocks" => settings === nothing ? nothing : get(settings, :blocks, nothing),
        "n_tasks" => settings === nothing ? length(tasks) + length(failed) : get(settings, :n_tasks, nothing),
        "tasks" => tasks,
        "failed" => failed,
        # Database-only extras, not part of the exported row
        "_arm" => arm,
        "_arms" => arms,
        "_job" => job,
        "_results" => results,
        "_meta" => meta,
        "_invalidations" => invalidations,
        "_startup" => startup,
    )
end

# The parsed artifacts at `paths` for a job (by default results and meta), each nothing
# when the job uploaded no such artifact; nothing altogether when the listing or a
# download failed, so the caller leaves the job for the next run instead of recording
# an empty row.
function fetch_job_artifacts(build, job; pipeline=CI_PIPELINE, paths=("ttfx/results.json", "ttfx/results-meta.json", "ttfx/startup.json"))
    artifacts = buildkite_get("organizations/$BUILDKITE_ORG/pipelines/$pipeline/builds/$(build.number)/jobs/$(job.id)/artifacts")
    artifacts === nothing && return nothing
    function get_json(path)
        i = findfirst(a -> String(get(a, :path, "")) == path && String(get(a, :state, "")) == "finished", artifacts)
        i === nothing && return missing
        body = download_artifact(String(artifacts[i].download_url))
        body === nothing && return nothing
        return JSON3.read(body)
    end
    out = Any[]
    for path in paths
        v = get_json(path)
        v === nothing && return nothing
        push!(out, v === missing ? nothing : v)
    end
    return Tuple(out)
end

# New rows for finished TTFX jobs not in `known`. Builds are listed newest first; stop
# once a page reaches the builds counted as captured, or, before
# any row exists, once a page has no TTFX job at all (the job only exists from a point on).
# `refetch` names the known jobs being fetched again for the metrics their row lacks;
# one whose artifacts have expired keeps its row (returned in `expired`, so the caller
# pads it) instead of being rewritten empty. A failed listing throws: the run is then
# recorded as failed rather than as one that found nothing.
function fetch_new_rows(known::Set{String}; refetch::Set{String}=Set{String}(), max_pages=30)
    rows = Dict{String,Any}[]
    expired = String[]
    # Everything older than the 50 newest known builds counts as captured, so
    # the pages walked per run do not grow with the history
    known_builds = sort!(unique(parse(Int, first(split(k, ':'))) for k in known); rev=true)
    min_known = isempty(known_builds) ? typemax(Int) : known_builds[min(50, end)]
    seen_any = false
    # Every branch: master, and the release branches once they have commits of their own
    buildkite_pages("organizations/$BUILDKITE_ORG/pipelines/$CI_PIPELINE/builds"; max_pages) do builds, page
        new_in_page = 0
        ttfx_in_page = 0
        oldest = typemax(Int)
        for build in builds
            oldest = min(oldest, build.number)
            branch = String(something(get(build, :branch, "master"), "master"))
            (branch == "master" || startswith(branch, "release-")) || continue
            for job in get(build, :jobs, [])
                get(job, :type, nothing) == "script" || continue
                name = get(job, :name, nothing)
                (name === nothing || match(TTFX_JOB, String(name)) === nothing) && continue
                ttfx_in_page += 1
                key = "$(build.number):$(job.id)"
                key in known && continue
                String(get(job, :state, "")) in FINISHED_STATES || continue
                @info "Fetching TTFX results" build=build.number job=String(name) state=String(job.state)
                fetched = fetch_job_artifacts(build, job)
                if fetched === nothing
                    @warn "Could not fetch the artifacts; the job is retried next run" build=build.number
                    continue
                end
                results, meta, startup = fetched
                if results === nothing && key in refetch
                    @warn "The artifacts are gone; the row keeps what it has" build=build.number
                    push!(expired, String(job.id))
                    push!(known, key)
                    continue
                end
                if results === nothing
                    @info "No results artifact" build=build.number
                end
                push!(rows, build_row(build, job, results, meta, startup))
                push!(known, key)
                new_in_page += 1
            end
        end
        @info "Fetched page $page" new=new_in_page ttfx_jobs=ttfx_in_page oldest
        seen_any |= ttfx_in_page > 0
        if oldest < min_known
            @info "Reached fully captured region, stopping early"
            return :stop
        end
        if min_known == typemax(Int) && seen_any && ttfx_in_page == 0
            @info "No TTFX jobs on this page, stopping"
            return :stop
        end
    end
    return rows, expired
end

row_key(r) = "$(r["build"]):$(r["job_id"])"

at(x) = x === nothing ? missing : Store.iso(Store.parse_upstream(String(x)))
str_or_missing(x) = x === nothing ? missing : String(x)
jsonstr(x) = x === nothing ? missing : JSON3.write(x)

# One count of a record's `precompile_counters`, `load_counters` or `run_counters`
function record_counter(rec, key, field)
    c = get(rec, key, nothing)
    c === nothing && return missing
    v = get(c, field, nothing)
    return v === nothing ? missing : Int(v)
end

const JOB_COLS = ["pipeline", "build", "triplet", "kind", "state", "build_created_at", "commit_sha", "version", "message", "agent", "cpu",
                  "snippets", "blocks", "n_tasks", "n_metrics", "selected_arm", "started_at", "finished_at", "web_url", "has_samples"]

# Store one row and its children, replacing whatever the job had before.
function write_row!(db, r, seq, stmts)
    uuid = r["job_id"]
    job = r["_job"]
    upsert!(stmts.job, (uuid, CI_PIPELINE, r["build"], r["triplet"], r["kind"], r["state"], r["created_at"], r["commit"],
                        r["version"], r["message"], r["agent"], r["cpu"], r["snippets"], something(r["blocks"], missing),
                        something(r["n_tasks"], missing), length(METRICS), r["_arm"], at(get(job, :started_at, nothing)),
                        at(get(job, :finished_at, nothing)), str_or_missing(get(job, :web_url, nothing)),
                        r["_results"] === nothing ? 0 : 1, seq))
    for t in ("ttfx_results", "ttfx_failures", "ttfx_arms", "ttfx_samples", "ttfx_invalidation_causes", "ttfx_startup")
        DBInterface.execute(db, "DELETE FROM $t WHERE job_uuid = ?", (uuid,))
    end
    for (task, vals) in r["tasks"]
        inv = get(r["_invalidations"], task, nothing)
        DBInterface.execute(stmts.result, (uuid, task, (something(v, missing) for v in vals)...,
                                           inv === nothing ? missing : inv.by_definition, inv === nothing ? missing : inv.rejected))
        inv === nothing && continue
        for (phase, kind, rank, cause, n) in inv.causes
            DBInterface.execute(stmts.cause, (uuid, task, phase, kind, rank, cause, n))
        end
    end
    for (task, err) in r["failed"]
        DBInterface.execute(stmts.failure, (uuid, task, err))
    end
    if r["_arms"] !== nothing
        for (arm, info) in pairs(r["_arms"])
            DBInterface.execute(stmts.arm, (uuid, String(arm), str_or_missing(get(info, :commit, nothing)), str_or_missing(get(info, :version, nothing))))
        end
    end
    if r["_results"] !== nothing
        for (i, rec) in enumerate(r["_results"])
            DBInterface.execute(stmts.sample, (uuid, i, String(get(rec, :package, "")) * "/" * String(get(rec, :task, "")),
                String(get(rec, :arm, "")), get(rec, :block, nothing) === nothing ? missing : Int(rec.block),
                str_or_missing(get(rec, :status, nothing)), str_or_missing(get(rec, :error, nothing)), str_or_missing(get(rec, :error_gcoff, nothing)),
                get(rec, :precompile_time, nothing) === nothing ? missing : Float64(rec.precompile_time),
                jsonstr(get(rec, :load_times, nothing)), jsonstr(get(rec, :run_times, nothing)), jsonstr(get(rec, :total_times, nothing)),
                jsonstr(get(rec, :load_times_gcoff, nothing)), jsonstr(get(rec, :run_times_gcoff, nothing)), jsonstr(get(rec, :total_times_gcoff, nothing)),
                str_or_missing(get(rec, :error_stdlibs, nothing)),
                get(rec, :precompile_time_stdlibs, nothing) === nothing ? missing : Float64(rec.precompile_time_stdlibs),
                jsonstr(get(rec, :load_times_stdlibs, nothing)), jsonstr(get(rec, :run_times_stdlibs, nothing)),
                jsonstr(get(rec, :preload_times, nothing)),
                (record_counter(rec, key, field) for key in (:precompile_counters, :load_counters, :run_counters)
                                                 for field in (:instructions, :cycles))...,
                str_or_missing(get(rec, :error_counters, nothing))))
        end
    end
    if r["_startup"] !== nothing
        for (arm, s) in summarize_startup(r["_startup"])
            DBInterface.execute(stmts.startup, (uuid, arm, something(s.startup, missing), something(s.startup_repl, missing), s.runs,
                                                something(s.error, missing), something(s.startup_instructions, missing),
                                                something(s.startup_repl_instructions, missing), something(s.startup_cycles, missing),
                                                something(s.startup_repl_cycles, missing)))
        end
    end
    # The artifacts expire on Buildkite; keep what was parsed
    zst(x) = x === nothing ? missing : compress_zst(JSON3.write(x))
    DBInterface.execute(stmts.raw, (uuid, iso_now(), zst(r["_results"]), zst(r["_meta"]), zst(r["_startup"])))
end

function write_rows!(db, rows)
    seq = next_seq!(db)
    stmts = (
        job = upsert_stmt(db, "ttfx_jobs", ["job_uuid"], JOB_COLS),
        result = DBInterface.prepare(db, "INSERT INTO ttfx_results (job_uuid, task, $(join(METRICS, ", ")), invalidated_by_definition, invalidated_rejected) " *
                                         "VALUES (?, ?, $(join(fill("?", length(METRICS) + 2), ", ")))"),
        cause = DBInterface.prepare(db, "INSERT INTO ttfx_invalidation_causes (job_uuid, task, phase, kind, rank, cause, n) VALUES (?, ?, ?, ?, ?, ?, ?)"),
        failure = DBInterface.prepare(db, "INSERT INTO ttfx_failures (job_uuid, task, error) VALUES (?, ?, ?)"),
        arm = DBInterface.prepare(db, "INSERT INTO ttfx_arms (job_uuid, arm, commit_sha, version) VALUES (?, ?, ?, ?)"),
        sample = DBInterface.prepare(db, "INSERT INTO ttfx_samples (job_uuid, seq, task, arm, block, status, error, error_gcoff, precompile_s, " *
                                         "load_s, run_s, total_s, load_gcoff_s, run_gcoff_s, total_gcoff_s, error_stdlibs, precompile_stdlibs_s, " *
                                         "load_stdlibs_s, run_stdlibs_s, preload_s, precompile_instructions, precompile_cycles, " *
                                         "load_instructions, load_cycles, run_instructions, run_cycles, error_counters) " *
                                         "VALUES ($(join(fill("?", 27), ", ")))"),
        startup = DBInterface.prepare(db, "INSERT INTO ttfx_startup (job_uuid, arm, startup, startup_repl, runs, error, startup_instructions, " *
                                          "startup_repl_instructions, startup_cycles, startup_repl_cycles) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"),
        raw = DBInterface.prepare(db, "INSERT OR REPLACE INTO raw_ttfx (job_uuid, fetched_at, results_zst, meta_zst, startup_zst) VALUES (?, ?, ?, ?, ?)"))
    for r in rows
        write_row!(db, r, seq, stmts)
    end
    return length(rows)
end

# --- traces ------------------------------------------------------------------
#
# The job runs each task script once more per arm with --trace-compile
# --trace-compile-timing and uploads the logs as ttfx/trace-compile.tar.gz
# (trace/<Package>-<Task>-<arm>.log). A statement the log marks "# recompile" is a
# method compiled again because an invalidation had dropped its earlier code. Every
# job is looked at once, newest first and TRACE_JOBS_PER_RUN per run, so the history
# whose artifacts have not expired is filled in over a few runs.

const TRACE_ARTIFACT = "ttfx/trace-compile.tar.gz"
const TRACE_JOBS_PER_RUN = 60
const TRACE_STATEMENT_MAX = 2000

# One trace log: its precompile statements, and the recompiled ones as (ms, statement)
# with the timing comment and the marker stripped
function parse_trace(text::AbstractString)
    statements = 0
    recompiles = Tuple{Union{Float64,Missing},String}[]
    for line in eachline(IOBuffer(text))
        occursin("precompile(", line) || continue
        statements += 1
        endswith(rstrip(line), "# recompile") || continue
        m = match(r"^#=\s*([\d.]+)\s*ms\s*=#\s*", line)
        ms = m === nothing ? missing : parse(Float64, m.captures[1])
        stmt = strip(replace(m === nothing ? line : line[length(m.match)+1:end], r"\s*# recompile\s*$" => ""))
        push!(recompiles, (ms, first(stmt, TRACE_STATEMENT_MAX)))
    end
    return (; statements, recompiles)
end

# The logs of one arm in a trace tarball, by task ("Package/Task"). A package name
# has no '-', so the first one ends it.
function parse_trace_tarball(bytes, arm)
    dir = mktempdir()
    try
        Tar.extract(IOBuffer(transcode(GzipDecompressor, bytes)), dir)
        out = Dict{String,Any}()
        tracedir = joinpath(dir, "trace")
        isdir(tracedir) || return out
        suffix = "-$arm.log"
        for f in readdir(tracedir)
            endswith(f, suffix) || continue
            stem = f[1:end-length(suffix)]
            i = findfirst('-', stem)
            i === nothing && continue
            out[stem[1:i-1] * "/" * stem[i+1:end]] = parse_trace(read(joinpath(tracedir, f), String))
        end
        return out
    finally
        rm(dir; recursive=true, force=true)
    end
end

# Parse the traces of jobs not looked at yet. A job without the artifact (it predates
# the trace runs, or Buildkite has expired it) is marked 'none'; one whose listing or
# download fails is left for the next run.
function refresh_traces!(db; limit=TRACE_JOBS_PER_RUN)
    jobs = query(db, "SELECT job_uuid, pipeline, build, selected_arm FROM ttfx_jobs WHERE trace_state IS NULL " *
                     "ORDER BY build_created_at DESC LIMIT ?", (limit,))
    isempty(jobs) && return 0
    @info "Looking at TTFX traces" jobs=length(jobs)
    parsed = Any[]
    for j in jobs
        uuid = String(j.job_uuid)
        artifacts = buildkite_get("organizations/$BUILDKITE_ORG/pipelines/$(j.pipeline)/builds/$(j.build)/jobs/$uuid/artifacts")
        artifacts === nothing && continue
        i = findfirst(a -> String(get(a, :path, "")) == TRACE_ARTIFACT && String(get(a, :state, "")) == "finished", artifacts)
        if i === nothing
            push!(parsed, (uuid, nothing))
            continue
        end
        body = download_artifact(String(artifacts[i].download_url))
        body === nothing && continue
        tasks = try
            parse_trace_tarball(body, String(coalesce(j.selected_arm, "head")))
        catch e
            @warn "Unreadable trace tarball; marked as none" build=j.build exception=e
            nothing
        end
        push!(parsed, (uuid, tasks))
    end
    transaction(db) do
        seq = next_seq!(db)
        trace = DBInterface.prepare(db, "INSERT INTO ttfx_traces (job_uuid, task, statements, recompiled, recompile_s) VALUES (?, ?, ?, ?, ?)")
        recompile = DBInterface.prepare(db, "INSERT INTO ttfx_recompiles (job_uuid, task, seq, ms, statement) VALUES (?, ?, ?, ?, ?)")
        for (uuid, tasks) in parsed
            for t in ("ttfx_traces", "ttfx_recompiles")
                DBInterface.execute(db, "DELETE FROM $t WHERE job_uuid = ?", (uuid,))
            end
            for (task, tr) in something(tasks, Dict())
                secs = sum((coalesce(ms, 0.0) for (ms, _) in tr.recompiles); init=0.0) / 1000
                DBInterface.execute(trace, (uuid, task, tr.statements, length(tr.recompiles), round(secs; digits=4)))
                for (k, (ms, stmt)) in enumerate(tr.recompiles)
                    DBInterface.execute(recompile, (uuid, task, k, ms, stmt))
                end
            end
            DBInterface.execute(db, "UPDATE ttfx_jobs SET trace_state = ?, change_seq = ? WHERE job_uuid = ?",
                                (tasks === nothing ? "none" : "ok", seq, uuid))
        end
    end
    return length(parsed)
end

# --- manifests ---------------------------------------------------------------
#
# The job resolves each task's packages from the registry when it starts, so on master a
# package release shows in a task's series like a Julia change. Jobs from the driver that
# uploads ttfx/manifests.tar.gz (tasks/<arm>/<Package>/<Task>/Manifest*.toml, and the
# same under tasks-stdlibs/ for the stdlibs-first copy) record what each task resolved.
# Only the reported arm's own tasks/ are kept, each task's registered packages as one row
# of ttfx_package_sets. Jobs are looked at once, newest first, like the traces.

const MANIFEST_ARTIFACT = "ttfx/manifests.tar.gz"
const MANIFEST_JOBS_PER_RUN = 60

# The registered packages of one manifest, name => version. A stdlib has no version or
# no tree hash, unless the registry upgraded it.
function manifest_packages(text::AbstractString)
    d = TOML.parse(text)
    deps = haskey(d, "manifest_format") ? get(d, "deps", Dict{String,Any}()) : d
    out = Dict{String,String}()
    for (name, entries) in deps
        entries isa AbstractVector || continue
        for e in entries
            e isa AbstractDict && haskey(e, "version") && haskey(e, "git-tree-sha1") || continue
            out[name] = string(e["version"])
        end
    end
    return out
end

# The packages of each task ("Package/Task") of one arm in a manifests tarball. Pkg
# prefers a versioned Manifest-v1.x.toml to Manifest.toml, so that is read when present.
function parse_manifest_tarball(bytes, arm)
    dir = mktempdir()
    try
        Tar.extract(IOBuffer(transcode(GzipDecompressor, bytes)), dir)
        out = Dict{String,Dict{String,String}}()
        root = joinpath(dir, "tasks", arm)
        isdir(root) || return out
        for pkg in readdir(root), task in readdir(joinpath(root, pkg))
            taskdir = joinpath(root, pkg, task)
            isdir(taskdir) || continue
            files = filter(f -> occursin(r"^Manifest(-v[\d.]+)?\.toml$", f), readdir(taskdir))
            isempty(files) && continue
            file = something(findfirst(!=("Manifest.toml"), files), 1)
            out["$pkg/$task"] = manifest_packages(read(joinpath(taskdir, files[file]), String))
        end
        return out
    finally
        rm(dir; recursive=true, force=true)
    end
end

# The id of a set of packages, kept once however many jobs and tasks resolved it
function package_set!(db, packages)
    text = JSON3.write(OrderedDict(sort!(collect(packages); by=first)))
    DBInterface.execute(db, "INSERT OR IGNORE INTO ttfx_package_sets (packages) VALUES (?)", (text,))
    return Int(query(db, "SELECT id FROM ttfx_package_sets WHERE packages = ?", (text,))[1].id)
end

# Record the manifests of jobs not looked at yet; marked as the traces are
function refresh_manifests!(db; limit=MANIFEST_JOBS_PER_RUN)
    jobs = query(db, "SELECT job_uuid, pipeline, build, selected_arm FROM ttfx_jobs WHERE manifest_state IS NULL " *
                     "ORDER BY build_created_at DESC LIMIT ?", (limit,))
    isempty(jobs) && return 0
    @info "Looking at TTFX manifests" jobs=length(jobs)
    parsed = Any[]
    for j in jobs
        uuid = String(j.job_uuid)
        artifacts = buildkite_get("organizations/$BUILDKITE_ORG/pipelines/$(j.pipeline)/builds/$(j.build)/jobs/$uuid/artifacts")
        artifacts === nothing && continue
        i = findfirst(a -> String(get(a, :path, "")) == MANIFEST_ARTIFACT && String(get(a, :state, "")) == "finished", artifacts)
        if i === nothing
            push!(parsed, (uuid, nothing))
            continue
        end
        body = download_artifact(String(artifacts[i].download_url))
        body === nothing && continue
        tasks = try
            parse_manifest_tarball(body, String(coalesce(j.selected_arm, "head")))
        catch e
            @warn "Unreadable manifests tarball; marked as none" build=j.build exception=e
            nothing
        end
        push!(parsed, (uuid, tasks))
    end
    transaction(db) do
        seq = next_seq!(db)
        stmt = DBInterface.prepare(db, "INSERT INTO ttfx_packages (job_uuid, task, set_id) VALUES (?, ?, ?)")
        for (uuid, tasks) in parsed
            DBInterface.execute(db, "DELETE FROM ttfx_packages WHERE job_uuid = ?", (uuid,))
            for (task, packages) in something(tasks, Dict())
                DBInterface.execute(stmt, (uuid, task, package_set!(db, packages)))
            end
            DBInterface.execute(db, "UPDATE ttfx_jobs SET manifest_state = ?, change_seq = ? WHERE job_uuid = ?",
                                (tasks === nothing ? "none" : "ok", seq, uuid))
        end
    end
    return length(parsed)
end

# --- pull requests -----------------------------------------------------------
#
# On julia-pr the TTFX job runs when a pull request touches the paths it watches (or has
# its label), measuring the head against the master build of the merge-base, and uploads
# its verdict as ttfx/compare.json. A pull request with the `needs source build` or
# `needs extended CI` label also runs `TTFX src`, which builds both arms from source
# (USE_BINARYBUILDER=0) and uploads the same artifacts. ttfx_prs keeps the latest one of
# each variant (the label's qualifier, '' for the regular job) of each open pull request,
# for ranking them; nothing older is kept.

const PR_PIPELINE = "julia-pr"
# The task name compare.json gives the startup records
const STARTUP_TASK = "julia/startup"
# Builds listed per run: the first fill reaches back a month, later runs only need the
# builds since the last one, with a margin. A TTFX job can finish more than a day after
# its build was created, behind the macOS queue, so they also reach back to the oldest
# build whose TTFX job was runnable but unfinished at the last run. Once a day the whole
# lookback is listed again, for a job the agents ingest had not seen yet.
const PR_BACKFILL_DAYS = 30
const PR_LOOKBACK_DAYS = 3
const PR_MARGIN = Day(1)
const PR_FULL_KEY = "ttfx:pr_full_listed_at"
const PR_COLS = ["title", "author", "draft", "pr_head_sha", "build", "job_uuid", "job_state", "build_created_at", "finished_at",
                 "web_url", "head_commit", "head_version", "base_commit", "base_version", "blocks", "n_tasks", "verdict",
                 "n_improvements", "n_regressions", "suite", "tasks", "counts"]

# The open pull request list costs about a dozen requests of the 60 an hour GitHub allows
# an anonymous address, so it is fetched at most this often and kept in meta between
const PULLS_REFRESH = Hour(2)

# The fields of a pull request used here, to keep the copy in meta small
function pull_summary(p)
    user = get(p, :user, nothing)
    repo = get(p.head, :repo, nothing)
    return Dict("number" => Int(p.number), "state" => String(p.state), "title" => String(something(get(p, :title, ""), "")),
                "user" => user === nothing ? nothing : Dict("login" => String(user.login)), "draft" => get(p, :draft, false) === true,
                "head" => Dict("sha" => String(p.head.sha), "ref" => String(p.head.ref),
                               "repo" => repo === nothing ? nothing : Dict("full_name" => String(get(repo, :full_name, "")))),
                "base" => Dict("ref" => String(p.base.ref)))
end

# The open pull requests by number, when that list was taken, and whether it was taken
# just now (else it is the copy kept in meta, younger than PULLS_REFRESH)
function open_pulls(db)
    at = query(db, "SELECT value FROM meta WHERE key = 'ttfx:open_prs_at'")
    if !isempty(at)
        listed_at = Store.parse_upstream(String(at[1].value))
        list = query(db, "SELECT value FROM meta WHERE key = 'ttfx:open_prs'")
        if now(UTC) - listed_at < PULLS_REFRESH && !isempty(list)
            return Dict{Int,Any}(Int(p.number) => p for p in JSON3.read(String(list[1].value))), listed_at, false
        end
    end
    listed_at = now(UTC)
    return github_open_pulls(), listed_at, true
end

# The list is paged, and a pull request closed meanwhile moves the later
# pages up by one, so an open one can be missing from it. Those of `numbers`
# the list left out are asked about one at a time; the open ones are added.
function confirm_missing!(pulls, numbers)
    for n in numbers
        haskey(pulls, n) && continue
        p = github_pull(n)
        p === nothing && error("looking up pull request $n failed")
        String(p.state) == "open" && (pulls[n] = p)
    end
    return pulls
end

# A job's variant from its TTFX_JOB match: its label's qualifier ("src", "branch_nightly"),
# or "opt" for an optimized build's triplet; "" for the regular job
function job_variant(m)
    m.captures[1] === nothing || return replace(String(m.captures[1]), ' ' => '_')
    return endswith(String(m.captures[2]), "opt") ? "opt" : ""
end

# Finished TTFX jobs of julia-pr builds created since `since`, by pull request number and
# variant, newest first, and the newest of those builds of each commit as (number, state, web_url).
function pr_ttfx_jobs(since::DateTime)
    jobs = Dict{Tuple{Int,String},Vector{Any}}()
    ci = Dict{String,Any}()
    buildkite_pages("organizations/$BUILDKITE_ORG/pipelines/$PR_PIPELINE/builds", ["created_from" => Store.iso(since)]; max_pages=50) do builds, _
        for build in builds
            sha = String(something(get(build, :commit, ""), ""))
            if !isempty(sha) && (!haskey(ci, sha) || ci[sha][1] < build.number)
                ci[sha] = (Int(build.number), String(build.state), str_or_missing(get(build, :web_url, nothing)))
            end
            pr = get(build, :pull_request, nothing)
            n = pr === nothing ? nothing : tryparse(Int, string(get(pr, :id, "")))
            n === nothing && continue
            for job in get(build, :jobs, [])
                get(job, :type, nothing) == "script" || continue
                name = get(job, :name, nothing)
                m = name === nothing ? nothing : match(TTFX_JOB, String(name))
                # A variant without a comparison (a release run) is passed over when its compare.json is missing
                m === nothing && continue
                String(get(job, :state, "")) in FINISHED_STATES || continue
                push!(get!(jobs, (n, job_variant(m)), Any[]), (build, job))
            end
        end
    end
    return jobs, ci
end

function pr_row(pull, variant, build, job, compare, meta)
    arms = meta === nothing ? nothing : get(meta, :arms, nothing)
    arm(label) = arms === nothing ? nothing : get(arms, Symbol(String(get(compare, label, String(label)))), nothing)
    field(a, key) = a === nothing ? "" : String(something(get(a, key, ""), ""))
    head, base = arm(:head), arm(:base)
    # Only what the verdict rests on; the notes quote whole error messages
    flagged = Any[]
    suite = Dict{String,Any}(String(k) => v for (k, v) in pairs(something(get(compare, :suite, nothing), Dict())))
    for (name, t) in pairs(something(get(compare, :tasks, nothing), Dict()))
        # Startup is measured once per build, so it joins the suite results rather than the tasks
        if String(name) == STARTUP_TASK
            for (m, v) in pairs(get(t, :metrics, Dict()))
                haskey(v, :ratios) || continue
                suite[String(m)] = Dict("geomeans" => v.ratios, "verdict" => get(v, :verdict, "same"), "n_tasks" => 1,
                                        "base" => get(v, :base, nothing), "head" => get(v, :head, nothing))
            end
            continue
        end
        imps, regs = get(t, :improvements, []), get(t, :regressions, [])
        isempty(imps) && isempty(regs) && continue
        metrics = Dict(String(m) => Dict(k => v[k] for k in (:ratios, :gcoff_ratios) if haskey(v, k))
                       for (m, v) in pairs(get(t, :metrics, Dict())) if String(m) in String.(vcat(imps, regs)))
        note = get(t, :note, nothing)
        push!(flagged, Dict("name" => String(name), "improvements" => imps, "regressions" => regs, "metrics" => metrics,
                            "note" => note === nothing ? nothing : first(String(note), 300)))
    end
    sort!(flagged; by=t -> t["name"])
    settings = meta === nothing ? nothing : get(meta, :settings, nothing)
    user = get(pull, :user, nothing)
    return (Int(pull.number), variant, String(something(get(pull, :title, ""), "")), user === nothing ? "" : String(user.login),
            get(pull, :draft, false) === true ? 1 : 0, String(pull.head.sha),
            Int(build.number), String(job.id), String(job.state), Store.iso(Store.parse_upstream(String(build.created_at))),
            at(get(job, :finished_at, nothing)), str_or_missing(get(job, :web_url, nothing)),
            isempty(field(head, :commit)) ? String(build.commit) : field(head, :commit), field(head, :version),
            field(base, :commit), field(base, :version),
            something(get(compare, :blocks, nothing), missing),
            settings === nothing ? missing : something(get(settings, :n_tasks, nothing), missing),
            String(compare.verdict), Int(compare.n_improvements), Int(compare.n_regressions),
            JSON3.write(suite), JSON3.write(flagged),
            # A new job's counts are fetched by refresh_pr_counts!
            missing)
end

# Bring ttfx_prs up to date: a row for every variant of every open pull request whose
# latest finished TTFX job of that variant produced a comparison, none for closed ones.
# Closed ones are only dropped when the list of open ones is fetched again, so they can
# linger for PULLS_REFRESH.
function refresh_prs!(db)
    existing = Dict((Int(r.pr_number), String(r.variant)) => r for r in query(db, "SELECT pr_number, variant, build, job_uuid FROM ttfx_prs"))
    pulls, listed_at, fresh = open_pulls(db)
    fresh && confirm_missing!(pulls, unique(first.(keys(existing))))
    now_time = now(Dates.UTC)
    since = now_time - Day(isempty(existing) ? PR_BACKFILL_DAYS : PR_LOOKBACK_DAYS)
    f = query(db, "SELECT value FROM meta WHERE key = ?", (PR_FULL_KEY,))
    full = isempty(existing) || isempty(f) || now_time - Store.parse_upstream(String(f[1].value)) >= Day(1)
    r = query(db, "SELECT started_at FROM source_runs WHERE source = 'ttfx' AND ok = 1 ORDER BY id DESC LIMIT 1")
    if !full && !isempty(r)
        last_run = Store.parse_upstream(String(r[1].started_at))
        # A build's first job is runnable when it is created, give or take the queue rules
        w = query(db, "SELECT min(runnable_at) AS t FROM pool_jobs WHERE pipeline = ?1 AND build IN " *
                      "(SELECT build FROM pool_jobs WHERE pipeline = ?1 AND name LIKE '%TTFX%' AND (finished_at IS NULL OR finished_at >= ?2))",
                  (PR_PIPELINE, Store.iso(last_run - PR_MARGIN)))
        oldest = w[1].t === missing ? last_run : Store.parse_upstream(String(w[1].t)) - Hour(1)
        since = max(since, min(last_run - PR_MARGIN, oldest))
    end
    jobs, ci = pr_ttfx_jobs(since)
    full && Store.setmeta!(db, PR_FULL_KEY, Store.iso(now_time))
    rows = Any[]
    for ((n, variant), list) in jobs
        known = get(existing, (n, variant), nothing)
        isknown(build, job) = known !== nothing && (String(job.id) == known.job_uuid || build.number < known.build)
        isknown(list[1]...) && continue
        pull = get(pulls, n, nothing)
        # Opened since the kept list was taken; asked about now rather than at the next refresh
        if pull === nothing && !fresh && Store.parse_upstream(String(list[1][1].created_at)) > listed_at
            p = github_pull(n)
            pull = p !== nothing && String(p.state) == "open" ? p : nothing
            pull === nothing || (pulls[n] = pull)
        end
        pull === nothing && continue
        for (build, job) in list
            isknown(build, job) && break
            fetched = fetch_job_artifacts(build, job; pipeline=PR_PIPELINE, paths=("ttfx/compare.json", "ttfx/results-meta.json"))
            if fetched === nothing
                @warn "Could not fetch the artifacts; the job is retried next run" pr=n build=build.number
                break
            end
            compare, meta = fetched
            # The job stopped before comparing; an older one may have
            compare === nothing && continue
            push!(rows, pr_row(pull, variant, build, job, compare, meta))
            break
        end
    end
    transaction(db) do
        seq = next_seq!(db)
        stmt = upsert_stmt(db, "ttfx_prs", ["pr_number", "variant"], PR_COLS)
        for r in rows
            upsert!(stmt, (r..., seq))
        end
        if fresh
            DBInterface.execute(db, "DELETE FROM ttfx_prs WHERE pr_number NOT IN (SELECT value FROM json_each(?))", (JSON3.write(collect(keys(pulls))),))
            # Only a changed list is written, so that an unchanged one leaves the sequence alone
            DBInterface.execute(db, "INSERT INTO meta VALUES ('ttfx:open_prs', ?1) ON CONFLICT (key) DO UPDATE SET value = ?1 WHERE value IS NOT ?1",
                                (JSON3.write([pull_summary(pulls[n]) for n in sort!(collect(keys(pulls)))]),))
        end
        meta = DBInterface.prepare(db, "UPDATE ttfx_prs SET title = ?1, author = ?2, draft = ?3, pr_head_sha = ?4, head_ref = ?5, base_ref = ?6, change_seq = ?7 " *
                                       "WHERE pr_number = ?8 AND (title IS NOT ?1 OR author IS NOT ?2 OR draft IS NOT ?3 OR pr_head_sha IS NOT ?4 " *
                                       "OR head_ref IS NOT ?5 OR base_ref IS NOT ?6)")
        for r in query(db, "SELECT DISTINCT pr_number FROM ttfx_prs")
            # Between refreshes a row can be for a pull request opened after the kept list was taken
            p = get(pulls, Int(r.pr_number), nothing)
            p === nothing && continue
            user = get(p, :user, nothing)
            DBInterface.execute(meta, (String(something(get(p, :title, ""), "")), user === nothing ? "" : String(user.login),
                                       get(p, :draft, false) === true ? 1 : 0, String(p.head.sha), pr_head_ref(p), String(p.base.ref),
                                       seq, Int(r.pr_number)))
        end
    end
    fresh && DBInterface.execute(db, "INSERT OR REPLACE INTO meta VALUES ('ttfx:open_prs_at', ?)", (Store.iso(listed_at),))
    refresh_ci!(db, ci)
    @info "Open pull requests with a TTFX comparison" updated=length(rows) total=query(db, "SELECT count(*) AS n FROM ttfx_prs")[1].n
    return length(rows)
end

# The invalidations and recompiled methods of each pull request's job, which
# compare.json leaves out: the job's untimed trace run logs both for each arm, in
# results.json and the trace logs. A row's counts are NULL until looked at, and {}
# when the job has neither artifact (it expired, or the job predates them).
const PR_COUNTS_PER_RUN = 40
# The tasks kept per pull request, those whose counts differ most between the arms
const PR_COUNT_TASKS = 10

# Per metric, the head and base totals over the tasks both arms have a count for,
# and the tasks whose counts differ most
function pr_counts(results, traces)
    per = Dict{String,Dict{String,Vector{Any}}}()
    put!(task, metric, i, n) = (get!(get!(per, task, Dict{String,Vector{Any}}()), metric, Any[nothing, nothing])[i] = n)
    for (i, arm) in enumerate(("head", "base"))
        if results !== nothing
            _, _, inv = summarize_records(results, arm)
            for (task, v) in inv
                put!(task, "invalidated", i, v.invalidated)
            end
        end
        if traces !== nothing
            for (task, tr) in parse_trace_tarball(traces, arm)
                put!(task, "recompiled", i, length(tr.recompiles))
            end
        end
    end
    both(v) = v[1] !== nothing && v[2] !== nothing
    out = Dict{String,Any}()
    for metric in ("invalidated", "recompiled")
        vs = [m[metric] for m in values(per) if haskey(m, metric) && both(m[metric])]
        isempty(vs) && continue
        out[metric] = Dict("head" => sum(v[1] for v in vs), "base" => sum(v[2] for v in vs), "n_tasks" => length(vs))
    end
    diff(m) = maximum((abs(v[1] - v[2]) for v in values(m) if both(v)); init=0)
    changed = sort!([(task, m) for (task, m) in per if diff(m) > 0]; by=x -> (-diff(x[2]), x[1]))
    out["tasks"] = [Dict("name" => task, (k => v for (k, v) in m if both(v))...) for (task, m) in first(changed, PR_COUNT_TASKS)]
    return out
end

# A job whose driver predates the warm run (`warm_run` in julia-buildkite's
# ttfx_metrics.jl) compares the warm load+run only. Its results.json has the run of
# every repeat, so the suite's `warm_run` and `warm_run_gcoff` are computed from that
# as ttfx_compare.jl does: a task counts when both arms measured it in every block,
# each block's geomean over those tasks is the block's change, and the verdict is the
# suite threshold's. `derived` marks them; the tasks get no warm run verdicts.
const PR_WARM_RUN_SUITE_THRESHOLD = 0.03
function pr_warm_run_suite(results, nblocks)
    later(t) = length(t) >= 2 ? minimum(Float64.(t[2:end])) : nothing
    byarm = Dict{Tuple{String,String},Vector{Any}}()
    for r in results
        arm = String(get(r, :arm, ""))
        arm in ("head", "base") || continue
        push!(get!(byarm, (String(r.package) * "/" * String(r.task), arm), Any[]), r)
    end
    tasks = unique(first(k) for k in keys(byarm))
    out = Dict{String,Any}()
    for (key, field) in (("warm_run", :run_times), ("warm_run_gcoff", :run_times_gcoff))
        ratios = Vector{Float64}[]
        for task in tasks
            b = sort(get(byarm, (task, "base"), Any[]); by=r -> r.block)
            h = sort(get(byarm, (task, "head"), Any[]); by=r -> r.block)
            (length(b) == nblocks && length(h) == nblocks) || continue
            all(r -> get(r, :status, "") == "ok", vcat(b, h)) || continue
            bv = [later(get(r, field, Any[])) for r in b]; hv = [later(get(r, field, Any[])) for r in h]
            any(isnothing, bv) || any(isnothing, hv) || push!(ratios, Float64.(hv) ./ Float64.(bv))
        end
        isempty(ratios) && continue
        gs = [exp(sum(log(r[k]) for r in ratios) / length(ratios)) for k in 1:nblocks]
        t = PR_WARM_RUN_SUITE_THRESHOLD
        verdict = all(>(1 + t), gs) ? "regression" : all(<(1 - t), gs) ? "improvement" : "same"
        out[key] = Dict("geomeans" => gs, "verdict" => verdict, "n_tasks" => length(ratios), "derived" => true)
    end
    return out
end

# `suite` with the warm run computed from the job's results.json when its comparison
# lacks it; as it was when the results are unreadable
function with_warm_run(suite, results, blocks)
    (results === nothing || haskey(suite, "warm_run")) && return suite
    try
        nblocks = blocks === missing ? maximum(Int(x.block) for x in results; init=1) : Int(blocks)
        return merge(suite, pr_warm_run_suite(results, nblocks))
    catch e
        @warn "Could not compute the warm run from results.json" exception=e
        return suite
    end
end
pr_suite(r) = Dict{String,Any}(String(k) => v for (k, v) in pairs(JSON3.read(String(r.suite))))

# A finished artifact of a julia-pr job, downloaded: nothing when the job has none,
# missing when the download failed; the function itself is nothing when the listing failed
function pr_job_artifacts(build, uuid)
    artifacts = buildkite_get("organizations/$BUILDKITE_ORG/pipelines/$PR_PIPELINE/builds/$build/jobs/$uuid/artifacts")
    artifacts === nothing && return nothing
    return function (path)
        i = findfirst(a -> String(get(a, :path, "")) == path && String(get(a, :state, "")) == "finished", artifacts)
        i === nothing && return nothing
        body = download_artifact(String(artifacts[i].download_url))
        return body === nothing ? missing : body
    end
end

# The rows whose counts were fetched before the warm run existed get it from their
# results.json, once each: the jobs looked at are kept in meta, so one whose artifacts
# expired is not asked for again
const PR_WARM_RUN_TRIED_KEY = "ttfx:pr_warm_run_tried"

function backfill_pr_warm_run!(db; limit=PR_COUNTS_PER_RUN)
    t = query(db, "SELECT value FROM meta WHERE key = ?", (PR_WARM_RUN_TRIED_KEY,))
    tried = Set{String}(isempty(t) ? String[] : String.(JSON3.read(String(t[1].value))))
    todo = [r for r in query(db, "SELECT pr_number, build, job_uuid, blocks, suite FROM ttfx_prs WHERE counts IS NOT NULL AND " *
                                 "NOT EXISTS (SELECT 1 FROM json_each(suite) WHERE key = 'warm_run') ORDER BY build DESC")
            if !(String(r.job_uuid) in tried)]
    done = Any[]
    for r in first(todo, limit)
        uuid = String(r.job_uuid)
        artifact = pr_job_artifacts(r.build, uuid)
        artifact === nothing && continue
        results = artifact("ttfx/results.json")
        results === missing && continue
        suite = with_warm_run(pr_suite(r), results === nothing ? nothing : JSON3.read(results), r.blocks)
        push!(done, (JSON3.write(suite), Int(r.pr_number), uuid))
        push!(tried, uuid)
    end
    isempty(done) && return 0
    # Only the jobs still listed, so the list does not grow with closed pull requests
    current = Set(String(r.job_uuid) for r in query(db, "SELECT job_uuid FROM ttfx_prs"))
    transaction(db) do
        seq = next_seq!(db)
        stmt = DBInterface.prepare(db, "UPDATE ttfx_prs SET suite = ?, change_seq = ? WHERE pr_number = ? AND job_uuid = ?")
        for (suite, pr, uuid) in done
            DBInterface.execute(stmt, (suite, seq, pr, uuid))
        end
        Store.setmeta!(db, PR_WARM_RUN_TRIED_KEY, JSON3.write(sort!(collect(intersect(tried, current)))))
    end
    @info "Pull request warm run from results.json" rows=length(done) left=length(todo) - length(done)
    return length(done)
end

# Fill in the counts of the rows not looked at yet, newest job first, and the warm run
# of a job whose comparison lacks it. A row whose artifact listing or download fails is
# left for the next run.
function refresh_pr_counts!(db; limit=PR_COUNTS_PER_RUN)
    todo = query(db, "SELECT pr_number, build, job_uuid, blocks, suite FROM ttfx_prs WHERE counts IS NULL ORDER BY build DESC LIMIT ?", (limit,))
    isempty(todo) && return 0
    done = Any[]
    for r in todo
        uuid = String(r.job_uuid)
        artifact = pr_job_artifacts(r.build, uuid)
        artifact === nothing && continue
        results = artifact("ttfx/results.json")
        traces = artifact(TRACE_ARTIFACT)
        (results === missing || traces === missing) && continue
        suite = pr_suite(r)
        counts = try
            parsed = results === nothing ? nothing : JSON3.read(results)
            suite = with_warm_run(suite, parsed, r.blocks)
            pr_counts(parsed, traces)
        catch e
            @warn "Unreadable artifacts; the counts are left empty" pr=r.pr_number build=r.build exception=e
            Dict{String,Any}()
        end
        push!(done, (JSON3.write(counts), JSON3.write(suite), Int(r.pr_number), uuid))
    end
    isempty(done) && return 0
    transaction(db) do
        seq = next_seq!(db)
        stmt = DBInterface.prepare(db, "UPDATE ttfx_prs SET counts = ?, suite = ?, change_seq = ? WHERE pr_number = ? AND job_uuid = ?")
        for (counts, suite, pr, uuid) in done
            DBInterface.execute(stmt, (counts, suite, seq, pr, uuid))
        end
    end
    @info "Pull request invalidation and recompile counts" rows=length(done)
    return length(done)
end

# Build states that no longer change; any other state is looked up again next run
const CI_FINAL_STATES = ("passed", "failed", "canceled", "skipped", "not_run")

# The newest julia-pr build of a commit as (number, state, web_url), nothing when the
# commit has none, missing when the request failed.
function pr_ci_build(sha::String)
    builds = buildkite_get("organizations/$BUILDKITE_ORG/pipelines/$PR_PIPELINE/builds"; params=Dict("commit" => sha, "per_page" => 1))
    builds === nothing && return missing
    isempty(builds) && return nothing
    b = builds[1]
    return (Int(b.number), String(b.state), str_or_missing(get(b, :web_url, nothing)))
end

# Whether CI passes on each pull request's current head: the state of the newest
# julia-pr build of that commit. `listed` has the builds of the commits built recently;
# the others cost a request each, for a pull request whose head moved or whose build
# had not finished at the last look.
function refresh_ci!(db, listed=Dict{String,Any}())
    stale = query(db, "SELECT DISTINCT pr_number, pr_head_sha FROM ttfx_prs WHERE ci_commit IS NOT pr_head_sha " *
                      "OR ci_state IS NULL OR ci_state NOT IN (SELECT value FROM json_each(?))", (JSON3.write(collect(CI_FINAL_STATES)),))
    updates = Any[]
    for r in stale
        sha = String(r.pr_head_sha)
        b = haskey(listed, sha) ? listed[sha] : pr_ci_build(sha)
        b === missing && continue
        number, state, url = b === nothing ? (missing, "none", missing) : b
        push!(updates, (number, state, url, sha, Int(r.pr_number)))
    end
    isempty(updates) && return
    transaction(db) do
        seq = next_seq!(db)
        stmt = DBInterface.prepare(db, "UPDATE ttfx_prs SET ci_build = ?1, ci_state = ?2, ci_url = ?3, ci_commit = ?4, change_seq = ?5 " *
                                       "WHERE pr_number = ?6 AND (ci_build IS NOT ?1 OR ci_state IS NOT ?2 OR ci_url IS NOT ?3 OR ci_commit IS NOT ?4)")
        for (number, state, url, sha, pr) in updates
            DBInterface.execute(stmt, (number, state, url, sha, seq, pr))
        end
    end
end

function main(args=ARGS)
    db = open_db(Store.db_path(args); create=false)
    source_run(db, "ttfx") do
        run!(db)
    end
    close(db)
    return 0
end

function run!(db)
    existing = query(db, "SELECT build, job_uuid, n_metrics FROM ttfx_jobs")
    # Rows short of a metric: the recent ones are fetched again, the rest
    # padded (their metric arrays already read as nulls; only the length
    # marker changes)
    builds_desc = sort!(unique(Int(r.build) for r in existing); rev=true)
    refetch_from = isempty(builds_desc) ? 0 : builds_desc[min(REFETCH_BUILDS, end)]
    refetch = Set("$(r.build):$(r.job_uuid)" for r in existing if r.n_metrics < length(METRICS) && r.build >= refetch_from)
    isempty(refetch) || @info "Rows fetched again for the metrics they lack" count=length(refetch)
    known = Set("$(r.build):$(r.job_uuid)" for r in existing if !("$(r.build):$(r.job_uuid)" in refetch))

    new_rows, expired = fetch_new_rows(known; refetch)
    @info "New TTFX rows" count=length(new_rows)
    if isempty(new_rows) && isempty(existing)
        error("No TTFX results found and no existing data - check the token and that julia-ci runs the TTFX job")
    end

    transaction(db) do
        seq = next_seq!(db)
        DBInterface.execute(db, "UPDATE ttfx_jobs SET n_metrics = ?, change_seq = ? WHERE n_metrics < ? AND build < ?",
                            (length(METRICS), seq, length(METRICS), refetch_from))
        # Padded like the old rows: nothing more will ever be fetched for them
        isempty(expired) || DBInterface.execute(db, "UPDATE ttfx_jobs SET n_metrics = ?, change_seq = ? " *
                                                    "WHERE job_uuid IN (SELECT value FROM json_each(?))",
                                                (length(METRICS), seq, JSON3.write(expired)))
        write_rows!(db, new_rows)
        backfill_warm_run!(db, seq)
    end
    # A trace that cannot be fetched is looked at again next run
    try
        refresh_traces!(db)
    catch e
        @error "Updating the TTFX traces failed" exception=(e, catch_backtrace())
    end
    try
        refresh_manifests!(db)
    catch e
        @error "Updating the TTFX manifests failed" exception=(e, catch_backtrace())
    end
    # GitHub's anonymous quota or a julia-pr listing failing leaves the rows as they
    # were rather than failing the master results with it
    try
        refresh_prs!(db)
    catch e
        @error "Updating the pull request comparisons failed" exception=(e, catch_backtrace())
    end
    try
        refresh_pr_counts!(db)
    catch e
        @error "Updating the pull request counts failed" exception=(e, catch_backtrace())
    end
    try
        backfill_pr_warm_run!(db)
    catch e
        @error "Filling in the pull requests' warm run failed" exception=(e, catch_backtrace())
    end
    return length(new_rows)
end

# `warm_run` and `warm_run_gcoff` came after most jobs were recorded. Their samples
# (ttfx_samples, the arm the job reports) have the run of every repeat, so the rows
# that lack them are computed from those, once, as summarize_records does.
const WARM_RUN_BACKFILL_KEY = "ttfx_warm_run_backfilled"

function backfill_warm_run!(db, seq)
    isempty(query(db, "SELECT 1 FROM meta WHERE key = ?", (WARM_RUN_BACKFILL_KEY,))) || return 0
    best = Dict{Tuple{String,String},Vector{Union{Nothing,Float64}}}()
    later(x) = (a = x === missing ? Float64[] : Float64.(JSON3.read(String(x))); length(a) >= 2 ? minimum(a[2:end]) : nothing)
    lower(a, b) = a === nothing ? b : b === nothing ? a : min(a, b)
    for r in query(db, "SELECT s.job_uuid, s.task, s.run_s, s.run_gcoff_s FROM ttfx_samples s JOIN ttfx_jobs j ON j.job_uuid = s.job_uuid " *
                       "WHERE s.status = 'ok' AND s.arm = coalesce(j.selected_arm, 'head')")
        v = get!(best, (String(r.job_uuid), String(r.task)), Union{Nothing,Float64}[nothing, nothing])
        v[1] = lower(v[1], later(r.run_s))
        v[2] = lower(v[2], later(r.run_gcoff_s))
    end
    stmt = DBInterface.prepare(db, "UPDATE ttfx_results SET warm_run = ?, warm_run_gcoff = ? " *
                                   "WHERE job_uuid = ? AND task = ? AND warm_run IS NULL AND warm_run_gcoff IS NULL")
    jobs = Set{String}()
    for ((uuid, task), (w, g)) in best
        w === nothing && g === nothing && continue
        DBInterface.execute(stmt, (something(round3(w), missing), something(round3(g), missing), uuid, task))
        push!(jobs, uuid)
    end
    isempty(jobs) || DBInterface.execute(db, "UPDATE ttfx_jobs SET change_seq = ? WHERE job_uuid IN (SELECT value FROM json_each(?))",
                                         (seq, JSON3.write(collect(jobs))))
    Store.setmeta!(db, WARM_RUN_BACKFILL_KEY, Store.iso_now())
    @info "Backfilled the warm run from the samples" jobs=length(jobs)
    return length(jobs)
end
round3(x) = x === nothing ? nothing : round(x; digits=3)

if abspath(PROGRAM_FILE) == (@__FILE__)
    exit(main())
end
