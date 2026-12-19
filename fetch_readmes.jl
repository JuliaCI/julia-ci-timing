#!/usr/bin/env julia
# Keep the package search (src/search.jl) current: every package of the General registry
# that is not a JLL, with its README, description, topics and stars from GitHub.
#
# Each run
#   - reads the registry from the package server, when it has changed: names, repositories,
#     latest versions, deprecations, and how many packages depend on each directly. A new package or
#     version is dated by the run that finds it; the first run takes the dates of the rest
#     from JuliaRegistries/GeneralMetadata.jl
#   - takes each package's downloads over 30 days from dl_packages (fetch_packages.jl)
#   - asks GitHub about the packages that are new or have a new version, and about up to 50
#     of those it has not asked about for 30 days, whose README may have changed since
#   - indexes the text of the packages that changed
#   - once a day, collects what the READMEs say about each other's packages
#   - once a week, gets Stack Overflow's newest and highest voted Julia questions whose answers
#     name packages, 2,500 of each, the most its API lists without a key. Older ones are kept.
#
# GitHub is asked through its GraphQL API, 50 repositories a request, which needs
# GITHUB_TOKEN (one without any permission will do). Without it what is known of each
# package stays as it is, and a new one is found by its name alone, like one hosted
# elsewhere. A first run works through all 13,000 in a few runs, MAX_PER_RUN each.
#
#   julia --project fetch_readmes.jl [--db PATH]

using HTTP
using JSON3
using Dates
using Statistics: median
using TOML
using CodecZlib: GzipDecompressorStream

# The package has the store and the search's indexing precompiled
using CITiming.Store
using CITiming.Search: Search, index_package!, remove_package!
include(joinpath(@__DIR__, "db", "Fetch.jl"))
using DBInterface

const PKG_SERVER = "https://pkg.julialang.org"
const GENERAL_UUID = "23338594-aafe-5451-b93e-139f81909106"
const GENERAL_METADATA = "https://codeload.github.com/JuliaRegistries/GeneralMetadata.jl/tar.gz/refs/heads/main"
const BATCH = 50
const MAX_PER_RUN = 2500
const CONCURRENCY = 3
const REFRESH_DAYS = 30
const DOWNLOAD_DAYS = 30
const TREND_WEEKS = 14
# The others are asked for in a second pass, only of repositories without a README.md,
# since each name adds to what a request takes GitHub
const README = ["README.md"]
const OTHER_READMES = ["readme.md", "Readme.md", "README.rst", "README.org", "README", "README.adoc", "docs/README.md", ".github/README.md"]

meta(db, key) = (r = query(db, "SELECT value FROM meta WHERE key = ?", (key,)); isempty(r) ? "" : String(r[1].value))

# --- registry ----------------------------------------------------------------

const REGISTRY_FILES = ("Registry.toml", "Package.toml", "Versions.toml", "Deps.toml")

# The files of a tarball whose path is `wanted`, by path, read as it is decompressed: on disk
# the registry would be 60,000 small files. `keep` is what is kept of each file's text.
function read_tarball(wanted, io; keep=identity)
    files = Dict{String,Any}()
    field(h, r) = String(strip(String(h[r]), ['\0', ' ']))
    while !eof(io)
        h = read(io, 512)
        (length(h) < 512 || all(iszero, h)) && break
        size = parse(Int, field(h, 125:136); base=8)
        padded = cld(size, 512) * 512
        name, prefix = field(h, 1:100), field(h, 346:500)
        path = isempty(prefix) ? name : "$prefix/$name"
        if h[157] in (UInt8('0'), 0x00) && wanted(path)
            files[path] = keep(String(read(io, padded)[1:size]))
        else
            skip_bytes(io, padded)
        end
    end
    return files
end

skip_bytes(io, n) = while n > 0
    n -= length(read(io, min(n, 2^16)))
end

# Registry version ranges: "1", "0.3", "1.2 - 1.4", a bound covering all it is a prefix of
function in_range(v::VersionNumber, range)
    strip(range) == "*" && return true
    bounds = [Tuple(parse(Int, x) for x in split(strip(b), '.')) for b in split(range, '-')]
    prefix(n) = (v.major, v.minor, v.patch)[1:n]
    return first(bounds) <= prefix(length(first(bounds))) && prefix(length(last(bounds))) <= last(bounds)
end

# What a Package.toml says of a deprecated package, as JSON
function deprecation(info)
    d = get(get(info, "metadata", Dict()), "deprecated", nothing)
    # Given alone, it may be only `true`
    d isa AbstractDict || return d === true ? JSON3.write((; reason=nothing, alternative=nothing)) : missing
    return JSON3.write((; reason=get(d, "reason", nothing), alternative=get(d, "alternative", nothing)))
end

function parse_registry(files)
    packages, dependents = NamedTuple[], Dict{String,Int}()
    for (uuid, p) in TOML.parse(files["Registry.toml"])["packages"]
        endswith(p["name"], "_jll") && continue
        toml(f) = TOML.parse(get(files, "$(p["path"])/$f", ""))
        versions = [VersionNumber(v) for (v, d) in toml("Versions.toml") if !get(d, "yanked", false)]
        isempty(versions) && continue
        version = maximum(versions)
        info = toml("Package.toml")
        push!(packages, (; uuid, name=p["name"], version=string(version), repo=get(info, "repo", ""), subdir=get(info, "subdir", ""), deprecated=deprecation(info)))
        deps = Set{String}()
        for (range, ds) in toml("Deps.toml")
            in_range(version, range) && union!(deps, values(ds))
        end
        foreach(d -> dependents[d] = get(dependents, d, 0) + 1, deps)
    end
    length(packages) > 5000 || error("the registry parsed to only $(length(packages)) packages")
    return packages, dependents
end

function store_registry!(db, packages, dependents)
    before = Dict(String(r.uuid) => (Int(r.id), String(r.name), String(r.version)) for r in query(db, "SELECT uuid, id, name, version FROM pkg_info"))
    stmt = upsert_stmt(db, "pkg_info", ["uuid"], ["name", "version", "repo", "subdir", "dependents", "deprecated"]; seq=false)
    foreach(p -> upsert!(stmt, (p.uuid, p.name, p.version, p.repo, p.subdir, get(dependents, p.uuid, 0), p.deprecated)), packages)
    today = first(iso_now(), 10)
    for p in packages
        known = haskey(before, p.uuid)
        known && before[p.uuid][3] == p.version && continue
        # An empty table says nothing about what is new
        isempty(before) || DBInterface.execute(db, "UPDATE pkg_info SET released_at = ?1, registered_at = iif(?2, registered_at, ?1) WHERE uuid = ?3", (today, known, p.uuid))
        # Found by its name until GitHub has been asked
        known || reindex!(db, query(db, "SELECT id FROM pkg_info WHERE uuid = ?", (p.uuid,))[1].id)
    end
    registered = Set(p.uuid for p in packages)
    for (uuid, (id, name, _)) in before
        uuid in registered && continue
        @info "No longer registered" name
        remove_package!(db, id)
    end
end

function update_registry!(db)
    resp = http_get_retry("$PKG_SERVER/registries")
    resp.status == 200 || error("listing the registries failed: HTTP $(resp.status)")
    paths = filter(startswith("/registry/$GENERAL_UUID/"), split(String(resp.body)))
    isempty(paths) && error("the package server lists no General registry")
    path = paths[1]
    path == meta(db, "readmes_registry") && return
    resp = http_get_retry(PKG_SERVER * path)
    resp.status == 200 || error("downloading the registry failed: HTTP $(resp.status)")
    packages, dependents = parse_registry(read_tarball(p -> basename(p) in REGISTRY_FILES, GzipDecompressorStream(IOBuffer(resp.body))))
    transaction(() -> store_registry!(db, packages, dependents), db)
    Store.setmeta!(db, "readmes_registry", path)
    @info "Read the registry" packages=length(packages)
end

# When every version was registered, once, from JuliaRegistries/GeneralMetadata.jl, which
# records what General itself does not. It is updated a few times a day, so the packages
# registered since are dated by the run that finds them.
function update_dates!(db)
    isempty(meta(db, "readmes_dates")) || return
    resp = http_get_retry(GENERAL_METADATA)
    resp.status == 200 || error("downloading GeneralMetadata.jl failed: HTTP $(resp.status)")
    files = read_tarball(contains(r"^[^/]+/metadata/[^/]+/[^/]+\.toml$"), GzipDecompressorStream(IOBuffer(resp.body));
                         keep=text -> extrema(String(m[1]) for m in eachmatch(r"^registered = (\d{4}-\d\d-\d\d)"m, text); init=("9999", "")))
    length(files) > 5000 || error("GeneralMetadata.jl has only $(length(files)) packages")
    transaction(db) do
        for (path, (registered, released)) in files
            isempty(released) && continue
            DBInterface.execute(db, "UPDATE pkg_info SET registered_at = ?, released_at = max(ifnull(released_at, ''), ?) WHERE name = ?",
                                (registered, released, chopsuffix(basename(path), ".toml")))
        end
        # Registered since it was last updated
        today = first(iso_now(), 10)
        DBInterface.execute(db, "UPDATE pkg_info SET registered_at = ?1, released_at = ?1 WHERE registered_at IS NULL", (today,))
    end
    Store.setmeta!(db, "readmes_dates", "1")
    @info "Dated the packages" packages=length(files)
end

# --- downloads ---------------------------------------------------------------

# Addresses a day, summed over the statuses of a day's requests and averaged over the window
function update_downloads!(db)
    last = query(db, "SELECT MAX(date) AS d FROM dl_packages")[1].d
    (last === missing || last == meta(db, "readmes_downloads")) && return
    since = string(Date(last) - Day(DOWNLOAD_DAYS - 1))
    transaction(db) do
        DBInterface.execute(db, """
            WITH recent AS (
                SELECT u.uuid, ROUND(SUM(d.request_addrs) * 1.0 / $DOWNLOAD_DAYS, 2) AS n
                FROM dl_packages d JOIN dl_package_uuids u ON u.id = d.package_id
                WHERE d.date >= ? AND d.client_type = 'user' GROUP BY u.uuid)
            UPDATE pkg_info SET downloads = (SELECT n FROM recent WHERE recent.uuid = pkg_info.uuid)
            WHERE downloads IS NOT (SELECT n FROM recent WHERE recent.uuid = pkg_info.uuid)""", (since,))
        rises = rising(weekly_downloads(db, Date(last))...)
        DBInterface.execute(db, "UPDATE pkg_info SET rising = NULL WHERE rising IS NOT NULL")
        for (uuid, rise) in rises
            DBInterface.execute(db, "UPDATE pkg_info SET rising = ? WHERE uuid = ?", (JSON3.write(rise), uuid))
        end
    end
    Store.setmeta!(db, "readmes_downloads", last)
end

# Package UUID => its downloads in each of the last TREND_WEEKS weeks, newest first, and the
# days each week has data for
function weekly_downloads(db, last)
    since = string(last - Day(7TREND_WEEKS - 1))
    week = "CAST((julianday('$last') - julianday(d.date)) / 7 AS INTEGER)"
    weeks = Dict{String,Vector{Float64}}()
    for r in DBInterface.execute(db, """
            SELECT u.uuid, $week AS week, SUM(d.request_addrs) AS n
            FROM dl_packages d JOIN dl_package_uuids u ON u.id = d.package_id
            WHERE d.date >= ? AND d.client_type = 'user' GROUP BY 1, 2""", (since,))
        get!(() -> zeros(TREND_WEEKS), weeks, String(r.uuid))[r.week+1] = coalesce(r.n, 0)
    end
    days = zeros(Int, TREND_WEEKS)
    for r in query(db, "SELECT $week AS week, COUNT(DISTINCT d.date) AS n FROM dl_packages d WHERE d.date >= ? GROUP BY 1", (since,))
        days[r.week+1] = r.n
    end
    return weeks, days
end

# Package UUID => its downloads a day before and now, how many times as many that is, and those
# of each week (oldest first, nothing for one without data), for the packages clearly rising. Everyone downloads a package again when it has a release, and all downloads follow
# holidays and terms, so a package's share of them is compared, and every recent week must
# beat every earlier one.
function rising(weeks, days)
    total = sum(values(weeks); init=zeros(TREND_WEEKS))
    recent, earlier = [w for w in 1:4 if days[w] >= 4], [w for w in 9:TREND_WEEKS if days[w] >= 4]
    rises = Dict{String,Any}()
    length(recent) == 4 && length(earlier) >= 4 || return rises
    # The downloads a day each week would have had with the recent weeks' traffic
    scale = sum(total[recent]) / sum(days[recent]) ./ total
    for (uuid, n) in weeks
        now, before = n[recent] .* scale[recent], n[earlier] .* scale[earlier]
        times = median(now) / median(before)
        median(now) >= 3 && median(before) >= 1 && times >= 1.5 && minimum(now) > maximum(before) || continue
        rises[uuid] = (; times=round(times; digits=2), before=round(median(before); digits=1), now=round(median(now); digits=1),
                       weeks=[days[w] >= 4 ? round(n[w] * scale[w]; digits=1) : nothing for w in TREND_WEEKS:-1:1])
    end
    return rises
end

# --- github ------------------------------------------------------------------

function github_repo(url)
    m = match(r"github\.com[/:]([^/]+)/([^/]+?)(?:\.git)?/?$", url)
    return m === nothing ? nothing : (m[1], m[2])
end

# Where to look for a package's README. One in a subdirectory without its own has the
# repository's when it is what the repository is named after, as Makie is.
function readme_paths(p, names)
    paths = isempty(p.subdir) ? names : ["$(p.subdir)/$n" for n in names]
    namesake = lowercase(chopsuffix(github_repo(p.repo)[2], ".jl")) == lowercase(p.name)
    return names == README || isempty(p.subdir) || !namesake ? paths : [paths; README]
end

function batch_query(batch, names)
    io = IOBuffer()
    print(io, "{")
    for (i, p) in enumerate(batch)
        owner, name = github_repo(p.repo)
        print(io, "r$i: repository(owner: ", JSON3.write(owner), ", name: ", JSON3.write(name), ") { description isArchived stargazerCount pushedAt ",
              "repositoryTopics(first: 20) { nodes { topic { name } } } ")
        for (j, path) in enumerate(readme_paths(p, names))
            print(io, "f$j: object(expression: ", JSON3.write("HEAD:$path"), ") { ... on Blob { text } } ")
        end
        print(io, "} ")
    end
    print(io, "}")
    return String(take!(io))
end

# The answer's data, or nothing when GitHub gave none. A repository that is gone comes back
# null beside an error, with the others intact.
function graphql(q, token)
    for attempt in 1:4
        resp = try
            HTTP.post("https://api.github.com/graphql", ["Authorization" => "Bearer $token", "User-Agent" => "julia-ci-timing-fetcher"],
                      JSON3.write((; query=q)); status_exception=false, retry=false, connect_timeout=30, read_idle_timeout=120)
        catch e
            @warn "GitHub request failed" attempt error=e
            sleep(2.0^attempt)
            continue
        end
        if resp.status == 200
            answer = JSON3.read(resp.body)
            get(answer, :data, nothing) === nothing || return answer.data
        end
        resp.status == 401 && error("GitHub does not accept GITHUB_TOKEN")
        @warn "GitHub gave no data" resp.status attempt
        sleep(retry_wait(resp, attempt))
    end
    return nothing
end

function readme_text(r, paths)
    for j in eachindex(paths)
        f = get(r, Symbol("f", j), nothing)
        t = f === nothing ? nothing : get(f, :text, nothing)
        t === nothing || isempty(strip(t)) || return String(first(t, Search.README_MAX))
    end
    return ""
end

stored_readme(db, id) = (r = query(db, "SELECT readme_zst FROM pkg_readmes WHERE id = ?", (id,)); isempty(r) ? "" : decompress_zst(r[1].readme_zst))

# Index a package again from what is stored
function reindex!(db, id)
    r = query(db, "SELECT name, description, topics FROM pkg_info WHERE id = ?", (id,))[1]
    index_package!(db, id, String(r.name), Search.str(r.description), Search.str(r.topics), stored_readme(db, id))
end

# One repository's answer; `names` are the READMEs asked for. Whether it has none of them.
function store_repo!(db, p, r, names)
    now = iso_now()
    if r === nothing
        # Deleted or private: what was known of it stays
        DBInterface.execute(db, "UPDATE pkg_info SET fetched_version = ?, fetched_at = ? WHERE id = ?", (p.version, now, p.id))
        return false
    end
    text = readme_text(r, readme_paths(p, names))
    was = query(db, "SELECT description, topics FROM pkg_info WHERE id = ?", (p.id,))[1]
    description = something(r.description, "")
    topics = join((n.topic.name for n in r.repositoryTopics.nodes), " ")
    DBInterface.execute(db, "UPDATE pkg_info SET fetched_version = ?, fetched_at = ?, description = ?, topics = ?, stars = ?, archived = ?, pushed_at = ? WHERE id = ?",
                        (p.version, now, description, topics, r.stargazerCount, Int(r.isArchived), something(r.pushedAt, missing), p.id))
    old = stored_readme(db, p.id)
    # Without a README.md, the one under another name is looked for next and compared then
    missed = isempty(text) && names == README
    if !missed && text != old
        isempty(text) ? DBInterface.execute(db, "DELETE FROM pkg_readmes WHERE id = ?", (p.id,)) :
            DBInterface.execute(db, "INSERT OR REPLACE INTO pkg_readmes (id, readme_zst) VALUES (?, ?)", (p.id, compress_zst(text; level=9)))
    end
    if (!missed && text != old) || description != Search.str(was.description) || topics != Search.str(was.topics)
        reindex!(db, p.id)
    end
    return missed
end

# Ask for the packages in batches, a few at a time, and store each answer as it comes.
# Returns the packages without any of the READMEs in `names`.
function ask!(db, packages, names, token)
    batches = collect(Iterators.partition(packages, BATCH))
    missed, failed = eltype(packages)[], 0
    answers = Channel{Any}(CONCURRENCY) do ch
        asyncmap(b -> put!(ch, (b, graphql(batch_query(b, names), token))), batches; ntasks=CONCURRENCY)
    end
    for (batch, data) in answers
        if data === nothing
            failed += 1
            continue
        end
        transaction(db) do
            for (i, p) in enumerate(batch)
                store_repo!(db, p, data[Symbol("r", i)], names) && push!(missed, p)
            end
        end
    end
    # Those packages are asked for again on the next run
    failed == 0 || error("$failed of $(length(batches)) GitHub requests failed")
    return missed
end

function update_github!(db)
    cols = "id, name, repo, subdir, version"
    # What changed, and a few of those not looked at for a while
    changed = query(db, "SELECT $cols FROM pkg_info WHERE fetched_version IS NOT version AND repo LIKE '%github.com%' ORDER BY downloads DESC LIMIT $MAX_PER_RUN")
    before = Store.iso(now(UTC) - Day(REFRESH_DAYS))
    old = query(db, "SELECT $cols FROM pkg_info WHERE fetched_version IS version AND fetched_at < ? AND repo LIKE '%github.com%' ORDER BY fetched_at LIMIT $BATCH", (before,))
    todo = filter(p -> github_repo(p.repo) !== nothing, vcat(changed, old))
    isempty(todo) && return 0
    token = get(ENV, "GITHUB_TOKEN", "")
    if isempty(token)
        @info "No GITHUB_TOKEN, so nothing is looked up on GitHub" new_versions=length(changed)
        return 0
    end
    missed = ask!(db, todo, README, token)
    isempty(missed) || ask!(db, missed, OTHER_READMES, token)
    @info "Looked packages up on GitHub" new_versions=length(changed) refreshed=length(old)
    return length(todo)
end

# --- what people say about packages ------------------------------------------

const STACK_OVERFLOW = "https://api.stackexchange.com/2.3/questions"
# Names the fields asked for: each question's id and title, and its answers' text, score and
# whether they were accepted (made with the API's /filters/create)
const QUESTION_FILTER = "!6VClR6PdKFh(h6DrywEQM0xOD"
const QUESTION_PAGES = 25
const QUESTION_DAYS = 7

# Whether something done every `days` days is due, noting that it now is done
function due!(db, key, days)
    last = meta(db, key)
    isempty(last) || Date(last) <= Date(now(UTC)) - Day(days) || return false
    Store.setmeta!(db, key, string(Date(now(UTC))))
    return true
end

function fetch_questions(sort)
    questions = []
    for page in 1:QUESTION_PAGES
        resp = http_get_retry("$STACK_OVERFLOW?site=stackoverflow&tagged=julia&order=desc&sort=$sort&pagesize=100&page=$page&filter=$(HTTP.escapeuri(QUESTION_FILTER))")
        resp.status == 200 || error("Stack Overflow answered HTTP $(resp.status)")
        answer = JSON3.read(resp.body)
        append!(questions, answer.items)
        answer.has_more || break
        sleep(get(answer, :backoff, 0) + 0.2)
    end
    return questions
end

function update_questions!(db)
    due!(db, "readmes_questions_tried", 1) || return
    last = meta(db, "readmes_questions")
    isempty(last) || Date(last) <= Date(now(UTC)) - Day(QUESTION_DAYS) || return
    questions = try
        [fetch_questions("votes"); fetch_questions("creation")]
    catch e
        # The search does without the latest, and tomorrow is soon enough to try again
        @warn "Could not get Stack Overflow's questions" error=e
        return
    end
    ids = Dict(String(r.name) => Int(r.id) for r in query(db, "SELECT id, name FROM pkg_info"))
    stored = transaction(db) do
        count(q -> Search.store_question!(db, ids, q.question_id, q.title, get(q, :answers, ())), questions)
    end
    Store.setmeta!(db, "readmes_questions", string(Date(now(UTC))))
    @info "Read Stack Overflow's questions" questions=length(questions) naming_packages=stored
end

# --- run ---------------------------------------------------------------------

function ingest!(db)
    Search.model() === nothing && @warn "No word embeddings (tools/search_model.jl): packages are indexed for matching words only"
    update_registry!(db)
    update_dates!(db)
    update_downloads!(db)
    version = "$(Search.INDEX_VERSION)$(Search.model() === nothing ? "-words" : "")"
    if meta(db, "readmes_index_version") != version
        ids = [r.id for r in query(db, "SELECT id FROM pkg_info")]
        @info "Indexing every package again" packages=length(ids)
        transaction(() -> foreach(id -> reindex!(db, id), ids), db)
        Store.setmeta!(db, "readmes_index_version", version)
    end
    looked_up = update_github!(db)
    due!(db, "readmes_mentions", 1) && transaction(() -> Search.index_mentions!(db), db)
    update_questions!(db)
    return looked_up
end

function main(args=ARGS)
    db = open_db(Store.db_path(args); create=false)
    try
        source_run(() -> ingest!(db), db, "readmes")
    finally
        close(db)
    end
    return 0
end

if abspath(PROGRAM_FILE) == (@__FILE__)
    exit(main())
end
