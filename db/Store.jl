"""
Store: the SQLite database behind the site.

    include("db/Store.jl"); using .Store
    db = Store.open_db("ci-timing.sqlite")

Applies `schema.sql` on open (every statement is `IF NOT EXISTS`), and
provides the pieces the importer, exporter and fetchers share: the
change-sequence counter, content-aware upserts, id lookups for the
dimension tables, per-source run records and the timestamp formats.
"""
module Store

using SQLite, DBInterface, Dates, JSON3, CodecZstd, Statistics

export open_db, db_path, transaction, query, next_seq!, current_seq, source_seq, upsert_stmt, upsert!, getid!,
       source_run, compress_zst, decompress_zst,
       iso_now, legacy_minute_to_iso, iso_to_legacy_minute, TIMING_SOURCE

const SCHEMA_FILE = joinpath(@__DIR__, "schema.sql")
const DEFAULT_PATH = joinpath(dirname(@__DIR__), "ci-timing.sqlite")

const TIMING_SOURCE = "timing"

"""
    open_db(path=DEFAULT_PATH; create=true)

Open (and create, unless `create=false`) the database, in WAL mode with the
schema applied. Fetchers pass `create=false`: a missing file means the
seeded history is absent and they must not start from nothing.
"""
function open_db(path::AbstractString=DEFAULT_PATH; create::Bool=true)
    if !create && !isfile(path)
        error("database $path does not exist; restore it from a backup (infra/terraform/README.md)")
    end
    db = SQLite.DB(path)
    # SQLite.execute (not DBInterface.execute) closes its statement at once.
    # A DBInterface query stays "in progress" until its rows are consumed,
    # and an unconsumed PRAGMA counts as an active write statement, which
    # makes the next SAVEPOINT fail.
    SQLite.execute(db, "PRAGMA journal_mode = WAL")
    SQLite.execute(db, "PRAGMA synchronous = NORMAL")
    SQLite.execute(db, "PRAGMA foreign_keys = ON")
    # Writers are serialized by the ingest lock; this covers a reader that
    # opens during WAL recovery or a schema migration
    SQLite.busy_timeout(db, 5000)
    apply_schema!(db)
    return db
end

"""
    query(db, sql, params=()) -> Vector{NamedTuple}

Run a SELECT and materialize every row, which also resets the statement.
Use this rather than `first`/`iterate` on a `DBInterface.execute` result.
"""
query(db::SQLite.DB, sql::AbstractString, params=()) = SQLite.Tables.rowtable(DBInterface.execute(db, sql, params))

"""
    db_path(args=ARGS) -> String

`--db PATH` from the arguments, else `CI_TIMING_DB` from the environment,
else `DEFAULT_PATH`. Every fetcher and CLI resolves the database this way.
"""
function db_path(args=ARGS)
    i = findfirst(==("--db"), args)
    i === nothing || return String(args[i+1])
    return get(ENV, "CI_TIMING_DB", DEFAULT_PATH)
end

# Columns added after a table first shipped: CREATE TABLE IF NOT EXISTS
# leaves an existing table alone, so these are added when missing.
const COLUMN_MIGRATIONS = [
    ("bench_report_groups", "gctime_geomean_ns", "REAL"),
    ("bench_report_groups", "gctime_count", "INTEGER"),
    ("bench_report_groups", "memory_geomean_bytes", "REAL"),
    ("bench_report_groups", "memory_count", "INTEGER"),
    ("bench_report_groups", "allocs_geomean", "REAL"),
    ("bench_report_groups", "allocs_count", "INTEGER"),
    ("ttfx_prs", "ci_commit", "TEXT"),
    ("ttfx_prs", "ci_build", "INTEGER"),
    ("ttfx_prs", "ci_state", "TEXT"),
    ("ttfx_prs", "ci_url", "TEXT"),
    ("ttfx_prs", "head_ref", "TEXT NOT NULL DEFAULT ''"),
    ("ttfx_prs", "base_ref", "TEXT NOT NULL DEFAULT ''"),
    ("size_open_prs", "head_ref", "TEXT NOT NULL DEFAULT ''"),
    ("size_prs", "stack_base", "TEXT"),
    ("ttfx_jobs", "kind", "TEXT NOT NULL DEFAULT 'master'"),
    ("ttfx_jobs", "trace_state", "TEXT"),
    ("ttfx_results", "invalidated", "INTEGER"),
    ("ttfx_results", "invalidated_by_definition", "INTEGER"),
    ("ttfx_results", "invalidated_rejected", "INTEGER"),
    ("ttfx_results", "load_stdlibs", "REAL"),
    ("ttfx_results", "precompile_stdlibs", "REAL"),
    ("ttfx_samples", "error_stdlibs", "TEXT"),
    ("agent_snapshot_members", "pipeline", "TEXT"),
    ("ttfx_samples", "precompile_stdlibs_s", "REAL"),
    ("ttfx_samples", "load_stdlibs_s", "TEXT"),
    ("ttfx_samples", "run_stdlibs_s", "TEXT"),
    ("ttfx_results", "run_stdlibs", "REAL"),
    ("ttfx_results", "startup_load", "REAL"),
    ("ttfx_samples", "preload_s", "TEXT"),
    ("raw_ttfx", "startup_zst", "BLOB"),
    ("ttfx_prs", "counts", "TEXT"),
    ("ttfx_results", "precompile_instructions", "INTEGER"),
    ("ttfx_results", "load_instructions", "INTEGER"),
    ("ttfx_results", "run_instructions", "INTEGER"),
    ("ttfx_results", "precompile_cycles", "INTEGER"),
    ("ttfx_results", "load_cycles", "INTEGER"),
    ("ttfx_results", "run_cycles", "INTEGER"),
    ("ttfx_results", "warm_run", "REAL"),
    ("ttfx_results", "warm_run_gcoff", "REAL"),
    ("ttfx_samples", "precompile_instructions", "INTEGER"),
    ("ttfx_samples", "precompile_cycles", "INTEGER"),
    ("ttfx_samples", "load_instructions", "INTEGER"),
    ("ttfx_samples", "load_cycles", "INTEGER"),
    ("ttfx_samples", "run_instructions", "INTEGER"),
    ("ttfx_samples", "run_cycles", "INTEGER"),
    ("ttfx_samples", "error_counters", "TEXT"),
    ("ttfx_startup", "startup_instructions", "INTEGER"),
    ("ttfx_startup", "startup_repl_instructions", "INTEGER"),
    ("ttfx_startup", "startup_cycles", "INTEGER"),
    ("ttfx_startup", "startup_repl_cycles", "INTEGER"),
    ("pkgeval_reports", "signatures_hard", "INTEGER"),
    ("pkgeval_reports", "signatures_lines", "INTEGER"),
    ("pkgeval_results", "error", "TEXT"),
    ("pkgeval_reports", "logs_url", "TEXT"),
    ("pkgeval_results", "log", "TEXT"),
    ("agents", "cluster_id", "TEXT"),
    ("pool_jobs", "priority", "INTEGER NOT NULL DEFAULT 0"),
    ("pool_jobs", "pull_request", "INTEGER"),
    ("pool_jobs", "branch", "TEXT"),
    ("ttfx_jobs", "manifest_state", "TEXT"),
    ("pkg_info", "deprecated", "TEXT"),
]

# Tables whose primary key gained a column after they first shipped, by that column.
# ALTER TABLE cannot change a key, so such a table is rebuilt once under the new
# schema, its rows copied over with the column's default.
const KEY_MIGRATIONS = [
    ("ttfx_prs", "variant"),
    ("rtb_prs", "variant"),
]

has_column(db, table, column) = any(r -> String(r.name) == column, query(db, "PRAGMA table_info($table)"))

function create_tables!(db::SQLite.DB)
    sql = read(SCHEMA_FILE, String)
    # Strip comments (some hold semicolons), then split on statement
    # terminators. No string literal in the schema contains "--" or ";".
    body = replace(sql, r"--[^\n]*" => "")
    for stmt in split(body, ';')
        s = strip(stmt)
        isempty(s) && continue
        SQLite.execute(db, s)
    end
end

function apply_schema!(db::SQLite.DB)
    create_tables!(db)
    for (table, column, type) in COLUMN_MIGRATIONS
        has_column(db, table, column) && continue
        SQLite.execute(db, "ALTER TABLE $table ADD COLUMN $column $type")
    end
    for (table, column) in KEY_MIGRATIONS
        has_column(db, table, column) && continue
        transaction(db) do
            old = table * "_before_" * column
            SQLite.execute(db, "ALTER TABLE $table RENAME TO $old")
            create_tables!(db)
            cols = join([String(r.name) for r in query(db, "PRAGMA table_info($old)")], ", ")
            SQLite.execute(db, "INSERT INTO $table ($cols) SELECT $cols FROM $old")
            SQLite.execute(db, "DROP TABLE $old")
        end
    end
end

# The source whose run is in progress (set by source_run), so a committing
# transaction can record the change sequence per source as well as globally
const CURRENT_SOURCE = Ref{Union{Nothing,String}}(nothing)

"""
    transaction(f, db)

Run `f` in one write transaction: BEGIN IMMEDIATE, COMMIT when it returns,
ROLLBACK when it throws; inside an open transaction it just runs `f`. Not
`SQLite.transaction`, which sets `PRAGMA synchronous = OFF` for the duration
and so drops the WAL sync a crash-safe commit needs. If any row changed,
the commit advances `meta.change_seq` (and the running source's own
`change_seq:<source>`) to the value `next_seq!` handed out, so a run that
changed nothing leaves every cursor and ETag alone.
"""
function transaction(f, db::SQLite.DB)
    SQLite.intransaction(db) && return f()
    SQLite.execute(db, "BEGIN IMMEDIATE")
    try
        before = total_changes(db)
        result = f()
        if total_changes(db) > before
            seq = current_seq(db) + 1
            setmeta!(db, "change_seq", seq)
            CURRENT_SOURCE[] === nothing || setmeta!(db, "change_seq:" * CURRENT_SOURCE[], seq)
        end
        SQLite.execute(db, "COMMIT")
        return result
    catch
        # An error SQLite already rolled back for (disk full, I/O) leaves no
        # transaction; a ROLLBACK then would throw over the real error
        SQLite.intransaction(db) && SQLite.execute(db, "ROLLBACK")
        rethrow()
    end
end

total_changes(db::SQLite.DB) = Int(query(db, "SELECT total_changes() AS n")[1].n)

meta(db, key) = query(db, "SELECT value FROM meta WHERE key = ?", (key,))[1].value
setmeta!(db, key, value) = DBInterface.execute(db, "INSERT OR REPLACE INTO meta VALUES (?, ?)", (key, string(value)))

# The benchmark a CI job runs, "" for any other job. The jobs that launch them
# also name them, but take seconds and are not counted.
function benchmark_job(name::AbstractString)
    startswith(name, "Launch") && return ""
    occursin(r"\bTTFX\b", name) && return "TTFX"
    occursin(r"\bRuntime benchmarks\b", name) && return "Runtime benchmarks"
    return ""
end

"""
    next_seq!(db) -> Int

The change sequence to stamp the current transaction's rows with: one past
the committed value. The counter itself moves when the transaction commits
with at least one changed row (see `transaction`).
"""
next_seq!(db::SQLite.DB) = current_seq(db) + 1

current_seq(db::SQLite.DB) = parse(Int, meta(db, "change_seq"))

"""
    source_seq(db, source) -> Int

The change sequence of the last commit that changed `source`'s rows: the
ETag of that source's API routes. A source that has not changed a row since
the per-source counters were added has no entry and gets 0: any fixed value
serves, while the global sequence would outdate its responses on every other
source's ingest. Its first change records a real sequence, never 0.
"""
function source_seq(db::SQLite.DB, source::AbstractString)
    r = query(db, "SELECT value FROM meta WHERE key = ?", ("change_seq:" * source,))
    return isempty(r) ? 0 : parse(Int, r[1].value)
end

"""
    upsert_stmt(db, table, keys, cols; seq=true)

Prepared INSERT ... ON CONFLICT DO UPDATE for `table`, keyed on `keys`.
Bind values in the order `keys..., cols...` (and `change_seq` last when
`seq=true`). The update only fires when a value column differs, so an
unchanged row is neither rewritten nor given a new change_seq.
"""
function upsert_stmt(db::SQLite.DB, table::AbstractString, keys, cols; seq::Bool=true)
    allcols = seq ? [keys..., cols..., "change_seq"] : [keys..., cols...]
    placeholders = join(fill("?", length(allcols)), ", ")
    sets = ["$c = excluded.$c" for c in cols]
    seq && push!(sets, "change_seq = excluded.change_seq")
    changed = join(["$table.$c IS NOT excluded.$c" for c in cols], " OR ")
    sql = "INSERT INTO $table ($(join(allcols, ", "))) VALUES ($placeholders) " *
          "ON CONFLICT ($(join(keys, ", "))) DO UPDATE SET $(join(sets, ", "))"
    isempty(cols) || (sql *= " WHERE $changed")
    return DBInterface.prepare(db, sql)
end

upsert!(stmt, values) = DBInterface.execute(stmt, values)

"""
    getid!(cache, db, table, keycols => keyvals) -> Int

Id of the dimension row (`bench_names`, `packages`, `dl_package_uuids`,
`job_kinds`), inserting it if new. `cache` is a Dict the caller keeps for the
duration of a run.
"""
function getid!(cache::Dict, db::SQLite.DB, table::AbstractString, keycols, keyvals)
    k = Tuple(keyvals)
    id = get(cache, k, nothing)
    id === nothing || return id
    where = join(["$c = ?" for c in keycols], " AND ")
    r = query(db, "SELECT id FROM $table WHERE $where", k)
    if isempty(r)
        DBInterface.execute(db, "INSERT INTO $table ($(join(keycols, ", "))) VALUES ($(join(fill("?", length(keycols)), ", ")))", k)
        id = Int(SQLite.last_insert_rowid(db))
    else
        id = Int(r[1].id)
    end
    cache[k] = id
    return id
end

"""
    source_run(f, db, source) -> f's return value

Record a fetcher run in `source_runs`: start, then success with
`rows_written` (what `f` returns as an Int, or 0) or failure with the error
message. The error is rethrown after recording.
"""
function source_run(f, db::SQLite.DB, source::AbstractString)
    DBInterface.execute(db, "INSERT INTO source_runs (source, started_at) VALUES (?, ?)", (source, iso_now()))
    id = SQLite.last_insert_rowid(db)
    CURRENT_SOURCE[] = String(source)
    try
        n = f()
        rows = n isa Integer ? Int(n) : 0
        DBInterface.execute(db, "UPDATE source_runs SET finished_at = ?, ok = 1, rows_written = ? WHERE id = ?",
                            (iso_now(), rows, id))
        return n
    catch err
        msg = sprint(showerror, err)
        DBInterface.execute(db, "UPDATE source_runs SET finished_at = ?, ok = 0, error = ? WHERE id = ?",
                            (iso_now(), first(msg, 2000), id))
        rethrow()
    finally
        CURRENT_SOURCE[] = nothing
    end
end

# Transcoding with a codec instance leaves its native buffers to a finalizer,
# and the GC does not see that memory, so free them as soon as the call ends
function transcode_with(codec, bytes)
    CodecZstd.TranscodingStreams.initialize(codec)
    try
        return transcode(codec, bytes)
    finally
        CodecZstd.TranscodingStreams.finalize(codec)
    end
end

compress_zst(bytes::AbstractVector{UInt8}; level=nothing) =
    level === nothing ? transcode(ZstdCompressor, Vector{UInt8}(bytes)) : transcode_with(ZstdCompressor(; level), Vector{UInt8}(bytes))
compress_zst(s::AbstractString; kw...) = compress_zst(codeunits(s); kw...)
decompress_zst(bytes) = String(transcode(ZstdDecompressor, Vector{UInt8}(bytes)))

# --- timestamps -----------------------------------------------------------

const ISO_SECONDS = dateformat"yyyy-mm-ddTHH:MM:SSZ"
const LEGACY_MINUTE = dateformat"yyyy-mm-dd HH:MM"

iso_now() = Dates.format(now(UTC), ISO_SECONDS)
iso(dt::DateTime) = Dates.format(dt, ISO_SECONDS)

"Legacy `yyyy-mm-dd HH:MM` (UTC) to `yyyy-mm-ddTHH:MM:00Z`."
legacy_minute_to_iso(s::AbstractString) = iso(DateTime(s, LEGACY_MINUTE))

"`yyyy-mm-ddTHH:MM:SSZ` back to the legacy `yyyy-mm-dd HH:MM`."
iso_to_legacy_minute(s::AbstractString) = Dates.format(DateTime(s, ISO_SECONDS), LEGACY_MINUTE)

"""
    parse_upstream(s) -> DateTime

Parse the timestamp forms the upstream APIs use (`2026-09-20T13:51:01Z`,
`2026-09-20T13:51:01.123Z`, `2026-09-20T13:51:01+00:00`) as UTC.
"""
function parse_upstream(s::AbstractString)
    t = String(s)
    t = replace(t, r"\.\d+" => "")          # fractional seconds
    t = replace(t, r"(Z|[+-]00:?00)$" => "")
    return DateTime(t, dateformat"yyyy-mm-ddTHH:MM:SS")
end

end # module
