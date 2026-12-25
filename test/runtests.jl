# Checks the CI workflow runs on every push and pull request, over the
# precompile fixture (db/precompile_fixture.sql), so no network or real
# database is needed:
#
#   julia --project test/runtests.jl
#
# Every API route renders without a server error, the export writes its
# files, every fetcher and script loads, and the Datasette metadata names
# only tables, columns and queries the schema has.

using Test
using CITiming, CITiming.Store, HTTP, JSON3, SQLite, CodecZlib, Tar

const ROOT = dirname(@__DIR__)

# The fixture's rows are a sample, so a row's parent may be absent
function fixture_db(path=":memory:")
    db = Store.open_db(path)
    SQLite.execute(db, "PRAGMA foreign_keys = OFF")
    for line in eachline(CITiming.FIXTURE)
        (isempty(line) || startswith(line, "--")) && continue
        SQLite.execute(db, line)
    end
    return db
end

body(r) = HTTP.header(r, "Content-Encoding") == "gzip" ? transcode(GzipDecompressor, r.body) : r.body

@testset "CITiming" begin

@testset "API routes" begin
    s = CITiming.fixture_server()
    notes = ["/api/notes/$n" for n in ("ttfx_annotations", "runtime_annotations", "sysimage_annotations", "methodology_changes")]
    targets = vcat(CITiming.landing_targets(), CITiming.withdb(CITiming.other_targets, s), notes, ["/api/status"])
    for target in vcat(targets, ["/api/", "/healthz"])
        r = CITiming.handle(s, HTTP.Request("GET", target, ["Accept-Encoding" => "gzip"]))
        @test r.status < 500 || error("$target: $(r.status)")
        r.status == 200 && @test JSON3.read(body(r)) !== nothing
    end
    @test CITiming.handle(s, HTTP.Request("GET", "/api/no/such/route")).status == 404
    # Not warmed up, so not ready
    @test CITiming.handle(s, HTTP.Request("GET", "/api/ready")).status == 503
    # A new route needs an example request among the server's own warm-up
    # targets. The run page's route reads Buildkite live, so it has none.
    seen = Set(CITiming.find_route(CITiming.split_target(t)[2])[1].path for t in targets)
    for route in CITiming.ROUTES
        route.path in ("ready", "runtime/run/<pipeline>/<build>/<job_id>") && continue
        @test route.path in seen || error("no example request of api/$(route.path)")
    end
end

@testset "ingest schedule matches the host's timers" begin
    files = joinpath(ROOT, "infra", "terraform", "files")
    for (kind, unit) in ("full" => "ci-timing-ingest", "fast" => "ci-timing-ingest-fast")
        timer = read(joinpath(files, "$unit.timer"), String)
        sched = CITiming.INGEST_SCHEDULE[kind]
        minutes = match(r"OnCalendar=\*-\*-\* \*:([\d,]+):00 UTC", timer)[1]
        @test parse.(Int, split(minutes, ",")) == sched["minutes"]
        delay = match(r"RandomizedDelaySec=(\d+)m", timer)[1]
        @test parse(Int, delay) * 60 == sched["delay_s"]
    end
    fast = match(r"ExecStart=\S+ (.*)", read(joinpath(files, "ci-timing-ingest-fast.service"), String))[1]
    @test [replace(f, r"^fetch_|\.jl$" => "") for f in split(fast)] == CITiming.INGEST_SCHEDULE["fast"]["sources"]
end

@testset "export" begin
    mktempdir() do dir
        dbfile = joinpath(dir, "fixture.sqlite")
        close(fixture_db(dbfile))
        out = joinpath(dir, "out")
        cmd = `$(Base.julia_cmd()) --project=$ROOT $(joinpath(ROOT, "db", "export.jl")) --db $dbfile --out $out --force`
        @test success(pipeline(cmd; stdout=stderr, stderr=stderr))
        @test isfile(joinpath(out, "ttfx_summary.json.gz"))
    end
end

# Loading a script catches syntax errors and names undefined at top level;
# their entry points only run when started as a program
@testset "scripts load" begin
    scripts = vcat(filter(f -> startswith(f, "fetch_") && endswith(f, ".jl"), readdir(ROOT)),
                   joinpath.("analysis", filter(endswith(".jl"), readdir(joinpath(ROOT, "analysis")))),
                   joinpath.("tools", filter(endswith(".jl"), readdir(joinpath(ROOT, "tools")))),
                   joinpath.("db", filter(endswith(".jl"), readdir(joinpath(ROOT, "db")))))
    for f in scripts
        path = joinpath(ROOT, f)
        ex = Meta.parseall(read(path, String); filename=path)
        bad = findfirst(e -> e isa Expr && e.head in (:error, :incomplete), ex.args)
        @test bad === nothing || error("$f does not parse: $(ex.args[bad])")
    end
    for f in filter(f -> startswith(f, "fetch_") && endswith(f, ".jl"), readdir(ROOT))
        m = Module(Symbol(f))
        Core.eval(m, :(include(x) = Base.include($m, x)))
        @test (Base.include(m, joinpath(ROOT, f)); true)
    end
end

@testset "TTFX manifests" begin
    m = Module(:fetch_ttfx)
    Core.eval(m, :(include(x) = Base.include($m, x)))
    Base.include(m, joinpath(ROOT, "fetch_ttfx.jl"))
    tarball = mktempdir() do dir
        manifest(deps) = "julia_version = \"1.14.0\"\nmanifest_format = \"2.0\"\n\n[deps]\n" * deps
        pkg(name, extra) = "[[deps.$name]]\nuuid = \"00000000-0000-0000-0000-000000000000\"\n$extra\n"
        for (arm, task, file, version) in (("head", "Example/Hello", "Manifest-v1.14.toml", "0.5.5"),
                                           ("head", "Example/Hello", "Manifest.toml", "0.5.4"),
                                           ("base", "Example/Hello", "Manifest.toml", "0.5.3"),
                                           ("head", "Other/Task", "Manifest.toml", "1.0.0"))
            d = mkpath(joinpath(dir, "tasks", arm, split(task, '/')...))
            write(joinpath(d, file), manifest(pkg(split(task, '/')[1], "version = \"$version\"\ngit-tree-sha1 = \"ab\"") *
                                              pkg("Dates", "") * pkg("SHA", "version = \"0.7.0\"")))
        end
        mkpath(joinpath(dir, "tasks-stdlibs", "head", "Example", "Hello"))
        transcode(GzipCompressor, read(Tar.create(dir)))
    end
    tasks = m.parse_manifest_tarball(tarball, "head")
    @test tasks == Dict("Example/Hello" => Dict("Example" => "0.5.5"), "Other/Task" => Dict("Other" => "1.0.0"))
    @test m.parse_manifest_tarball(tarball, "base")["Example/Hello"] == Dict("Example" => "0.5.3")

    db = fixture_db()
    @test m.package_set!(db, Dict("b" => "1", "a" => "2")) == m.package_set!(db, Dict("a" => "2", "b" => "1"))
    close(db)

    s = CITiming.fixture_server()
    fetch_json(target) = JSON3.read(body(CITiming.handle(s, HTTP.Request("GET", target, ["Accept-Encoding" => "gzip"]))))
    job = fetch_json("/api/ttfx/job/01a16b52-92ef-4b19-b3e3-ae13930be430")
    @test job.manifests == "ok" && job.packages_against == "01a16b0f-d64f-4f15-bbc9-c3b6c534b0b7"
    @test job.tasks["StaticArrays/Matrix-Multiplication"].packages.changed[1].to == "1.9.8"
    zygote = job.tasks["Zygote/Gradient-Of-Square-Norm"].packages
    @test [c.name for c in zygote.changed] == ["ChainRulesCore"] && zygote.added[1].name == "IRTools" && zygote.removed[1].name == "MacroTools"
    @test !haskey(job.tasks, "SparseMatrixColorings/Basic-Coloring") || job.tasks["SparseMatrixColorings/Basic-Coloring"].packages === nothing
    builds = Dict(b.build => b for b in fetch_json("/api/ttfx/summary").builds)
    @test sort(collect(builds[1107].packages_changed)) == ["StaticArrays/Matrix-Multiplication", "Zygote/Gradient-Of-Square-Norm"]
    @test !haskey(builds[1106], :packages_changed)
end

@testset "package search" begin
    s = CITiming.fixture_server()
    get_json(target) = (r = CITiming.handle(s, HTTP.Request("GET", target, ["Accept-Encoding" => "gzip"])); (r.status, JSON3.read(body(r))))
    names(q) = [String(r.name) for r in get_json("/api/search?q=$(HTTP.escapeuri(q))")[2].results]
    @test first(names("flame graph of a profile")) == "FlameGraphs"
    @test first(names("ticktock.jl")) == "TickTock"
    # Its name in another form of the words, which is then the best match
    @test get_json("/api/search?q=flame%20graphing")[2].results[1].match == 1
    @test first(names("flame graphing")) == "FlameGraphs"
    @test isempty(names(""))
    @test length(names("julia")) > 1 && length(get_json("/api/search?q=julia&limit=1")[2].results) == 1
    # Nothing typed reaches the full-text query as syntax
    for q in ("\"", "a AND", "name:x*", "(", "'; DROP TABLE pkg_info", "日本語", "-")
        @test get_json("/api/search?q=$(HTTP.escapeuri(q))")[1] == 200
    end
    @test get_json("/api/search/readme/example")[2].name == "Example"
    @test get_json("/api/search/readme/NoSuchPackage")[1] == 404
    @test CITiming.withdb(CITiming.Search.keep_in_memory, s) === nothing
    # A misspelt word is corrected, unless that is turned down
    misspelt = get_json("/api/search?q=flame%20grpahs")[2]
    @test misspelt.query == "flame grpahs" && misspelt.corrected == "flame graphs" && misspelt.results[1].name == "FlameGraphs"
    @test get_json("/api/search?q=flame%20grpahs&literal=1")[2].corrected === nothing
    @test get_json("/api/search?q=flame%20graphs")[2].corrected === nothing
    @test get_json("/api/search?q=FlameGrpahs.jl")[2].corrected == "flamegraphs.jl"
    # What is in quotes is matched as it is spelt, and not corrected
    @test "PlotThemes" in names("plotted") && isempty(names("\"plotted\""))
    @test names("\"Plotting\"") == names("“plotting”") == ["PlotThemes"]
    @test names("\"flame graphs\" profile") == ["FlameGraphs"] && isempty(names("\"graphs flame\""))
    @test names("\"FlameGraphs.jl\"") == ["FlameGraphs"]
    @test get_json("/api/search?q=$(HTTP.escapeuri("\"flame grpahs\" "))")[2].corrected === nothing
    @test CITiming.Search.exact_snippet("Plots, and a plotting recipe", [["plotting"]]) == "Plots, and a \x02plotting\x03 recipe"
    # The last word may be one that is still being typed
    @test get_json("/api/search?q=flame%20grap")[2].corrected === nothing
    @test [CITiming.Search.typos("graph", w, 2) for w in ("graph", "grpah", "grap", "graaph", "grave", "plots")] == [0, 1, 1, 1, 2, 3]
    # A search does not wait for the pages being rendered
    foreach(_ -> Base.acquire(CITiming.RENDERS), 1:2)
    search_task = @async names("flame graph")
    @test timedwait(() -> istaskdone(search_task), 10) === :ok
    foreach(_ -> Base.release(CITiming.RENDERS), 1:2)

    # What others say: an answered question, and another README
    Search = CITiming.Search
    @test Search.named_packages("<code>using Plots, TickTock</code> or Example.jl, Pkg.add(\"CSV\")") == Set(["Plots", "TickTock", "Example", "CSV"])
    db = fixture_db()
    ids = Dict(String(r.name) => Int(r.id) for r in Store.query(db, "SELECT id, name FROM pkg_info"))
    answer(body; score=3, is_accepted=true) = (; body, score, is_accepted)
    @test Search.store_question!(db, ids, 1, "Why is &quot;my&quot; code so slow?", [answer("Look at it with FlameGraphs.jl")])
    @test !Search.store_question!(db, ids, 2, "What is a type?", [answer("No package needed")])
    DBInterface.execute(db, "UPDATE pkg_fts SET readme = 'Stop the race car with TickTock.jl. Capibara.jl is mine.' WHERE rowid = ?", (ids["Capibara"],))
    @test Search.index_mentions!(db) == 1
    Search.QUESTIONS[] = nothing
    asked = "find out why my code is slow"
    r = only(filter(r -> r.name == "FlameGraphs", Search.search(db, asked).results))
    @test r.question == (; title="Why is \"my\" code so slow?", url="https://stackoverflow.com/q/1")
    score(q, name; kw...) = sum((s for (id, s, _) in Search.ranked(db, q; kw...) if id == ids[name]); init=0.0)
    @test score(asked, "FlameGraphs") > score(asked, "FlameGraphs"; answer_weight=0)
    @test score("race car", "TickTock") > score("race car", "TickTock"; mention_weight=0)
    # A deprecated package comes just after its alternative, unless asked for by name
    order(q) = [r.name for r in Search.search(db, q).results]
    old, new = order("race car")
    DBInterface.execute(db, "UPDATE pkg_info SET deprecated = ? WHERE name = ?", (JSON3.write((; reason="Moved", alternative=new)), old))
    @test first(order("race car"), 2) == [new, old]
    @test first(order(old)) == old
    @test Search.readme(db, old).deprecated.alternative == new && Search.readme(db, new).deprecated === nothing
    DBInterface.execute(db, "ALTER TABLE pkg_info DROP COLUMN deprecated")
    @test !isempty(order("race car")) && Search.readme(db, old).deprecated === nothing
    # A database from before these tables
    foreach(t -> DBInterface.execute(db, "DROP TABLE $t"), ("pkg_answers", "pkg_mentions", "pkg_questions"))
    Search.QUESTIONS[] = nothing
    @test first(Search.search(db, "flame graph").results).name == "FlameGraphs"
    Search.QUESTIONS[] = nothing
    close(db)

    @test allequal(CITiming.Search.root.(["detection", "detector", "detecting", "detect"]))
    @test allequal(CITiming.Search.root.(["plots", "plotting", "plotter"]))
    @test allequal(CITiming.Search.root.(["optimization", "optimizer", "optimizing"]))
    @test CITiming.Search.root("test") != CITiming.Search.root("text")
    @test CITiming.Search.repo_url("https://github.com/MakieOrg/Makie.jl.git") == "https://github.com/MakieOrg/Makie.jl"
    @test CITiming.Search.repo_url("git@example.com:a/b.git") == ""
    prose = CITiming.Search.readme_prose("""
        # Example.jl
        [![CI](https://x.org/ci.svg)](https://x.org)
        Draws *things*, see [the docs](https://x.org).
        ## Installation
        add Example
        ## Usage
        ```julia
        draw()
        ```
        Call it.
        """)
    @test prose == "Example.jl Draws things , see the docs. Usage Call it."

    m = Module(:fetch_readmes)
    Core.eval(m, :(include(x) = Base.include($m, x)))
    Base.include(m, joinpath(ROOT, "fetch_readmes.jl"))
    @test m.in_range(v"1.4.2", "1.2 - 1") && m.in_range(v"0.3.9", "0.3") && !m.in_range(v"2.0.0", "1.2 - 1") && !m.in_range(v"1.1.0", "1.2 - 1")
    @test m.deprecation(Dict("metadata" => Dict("deprecated" => Dict("alternative" => "JSON")))) == """{"reason":null,"alternative":"JSON"}"""
    @test m.deprecation(Dict("name" => "JSON")) === missing
    files = mktempdir() do dir
        mkpath(joinpath(dir, "E", "Example"))
        write(joinpath(dir, "Registry.toml"), "x = 1\n")
        write(joinpath(dir, "E", "Example", "Versions.toml"), "y"^1500)
        write(joinpath(dir, "E", "Example", "Compat.toml"), "z")
        m.read_tarball(p -> basename(p) in m.REGISTRY_FILES, Tar.create(dir, IOBuffer()) |> seekstart)
    end
    @test files == Dict("Registry.toml" => "x = 1\n", "E/Example/Versions.toml" => "y"^1500)
    # 14 weeks of downloads, newest first, beside a package that makes up most of the traffic
    weeks = Dict("all" => fill(70000.0, 14), "up" => [fill(700.0, 4); fill(500.0, 4); fill(210.0, 6)],
                 "release" => [700.0; fill(210.0, 13)], "from nothing" => [fill(700.0, 4); zeros(10)], "flat" => fill(700.0, 14))
    rises = m.rising(weeks, fill(7, 14))
    @test collect(keys(rises)) == ["up"] && 3 < rises["up"].times < 3.5 && length(rises["up"].weeks) == 14 && isapprox(rises["up"].weeks[end], 100; atol=1)
    # A rise of everything is not one of any package
    @test isempty(m.rising(Dict(k => v .* [fill(4, 4); ones(10)] for (k, v) in weeks if k in ("all", "flat")), fill(7, 14)))
    @test isempty(m.rising(weeks, [fill(7, 8); zeros(Int, 6)]))
    # Makie has no README of its own, and is what its repository is named after
    makie = (; name="Makie", repo="https://github.com/MakieOrg/Makie.jl.git", subdir="Makie")
    @test m.readme_paths(makie, m.README) == ["Makie/README.md"]
    @test last(m.readme_paths(makie, m.OTHER_READMES)) == "README.md"
    @test all(startswith("GLMakie/"), m.readme_paths((; makie..., name="GLMakie", subdir="GLMakie"), m.OTHER_READMES))
end

@testset "Datasette metadata" begin
    db = fixture_db()
    meta = JSON3.read(read(joinpath(ROOT, "db", "datasette-metadata.json"), String))
    dbmeta = first(values(meta.databases))
    for (table, t) in pairs(dbmeta.tables)
        cols = Set(String(r.name) for r in Store.query(db, "SELECT name FROM pragma_table_info(?)", (String(table),)))
        @test !isempty(cols) || error("metadata describes table $table, which the schema lacks")
        for c in keys(get(t, :columns, Dict()))
            @test String(c) in cols || error("metadata describes $table.$c, which the schema lacks")
        end
    end
    for (name, q) in pairs(dbmeta.queries)
        # Named parameters bind to NULL, which is enough to plan the query
        sql = replace(String(q.sql), r":\w+" => "NULL")
        @test (Store.query(db, "EXPLAIN " * sql); true)
    end
    close(db)
end

@testset "hand-written notes" begin
    for f in ("ttfx_annotations", "sysimage_annotations", "runtime_annotations")
        notes = JSON3.read(read(joinpath(ROOT, "data", "$f.json"), String))
        @test notes.schema_version == 1
        for a in notes.annotations
            @test haskey(a, :label) && haskey(a, :description)
        end
    end
    @test JSON3.read(read(joinpath(ROOT, "data", "methodology_changes.json"), String)) !== nothing
    @test JSON3.read(read(joinpath(ROOT, "site.webmanifest"), String)) !== nothing
end

end
