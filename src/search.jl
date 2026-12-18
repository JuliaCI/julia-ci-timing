# The package search: a keyword ranking (SQLite FTS5's BM25 over pkg_fts) and a concept
# ranking (cosine similarity of averaged word embeddings) of every registered package's name,
# description, topics and README, combined into one match score. fetch_readmes.jl keeps the
# tables current with index_package!, and the API answers api/search from them.
module Search

using SQLite, DBInterface, JSON3, Mmap, Statistics
using ..Store

# --- embeddings --------------------------------------------------------------

struct Model
    vocab::Dict{String,Int}
    scales::Vector{Float32}
    vectors::Matrix{Int8}      # dimension × word piece, mapped from the file
end

const MODEL_DIR = Ref(joinpath(dirname(@__DIR__), "data", "search-model"))
const MODEL = Ref{Union{Nothing,Model}}(nothing)
const MODEL_LOCK = ReentrantLock()

# The embeddings tools/search_model.jl wrote, or nothing where it has not run
function model()::Union{Nothing,Model}
    lock(MODEL_LOCK) do
        MODEL[] === nothing || return MODEL[]
        file = joinpath(MODEL_DIR[], "vectors.bin")
        isfile(file) || return nothing
        vocab = Dict(w => i for (i, w) in enumerate(eachline(joinpath(MODEL_DIR[], "vocab.txt"))))
        MODEL[] = open(file) do io
            dim, n = read(io, Int64), read(io, Int64)
            scales = read!(io, Vector{Float32}(undef, n))
            Model(vocab, scales, Mmap.mmap(io, Matrix{Int8}, (dim, n), position(io)))
        end
    end
end

# BERT's uncased WordPiece: the longest known piece first, "##" before all but the first
function pieces!(ids, m::Model, word::AbstractString)
    from = length(ids)
    i = firstindex(word)
    while i <= lastindex(word)
        j = lastindex(word)
        while true
            p = SubString(word, i, j)
            id = get(m.vocab, i == firstindex(word) ? p : "##" * p, 0)
            if id != 0
                push!(ids, id)
                i = nextind(word, j)
                break
            end
            if j == i
                resize!(ids, from)   # a word with an unknown piece is dropped
                return ids
            end
            j = prevind(word, j)
        end
    end
    return ids
end

# The unit mean of the text's word piece vectors, or zeros for a text without any
function embed(m::Model, text)
    ids = Int[]
    for w in eachmatch(r"[\p{L}\p{N}]+|[^\s\p{L}\p{N}]", Base.Unicode.normalize(text; casefold=true, stripmark=true))
        length(w.match) <= 100 && pieces!(ids, m, w.match)
    end
    out = zeros(Float32, size(m.vectors, 1))
    for id in ids
        scale = m.scales[id]
        @inbounds @simd for k in eachindex(out)
            out[k] += scale * m.vectors[k, id]
        end
    end
    return unit!(out)
end

# Scaled to length 1, zeros aside
unit!(v) = (n = sqrt(sum(abs2, v)); n > 0 ? v ./= n : v)

# Vectors are stored and held as bytes. Only their direction matters, so the scale is dropped.
to_bytes(v) = (top = maximum(abs, v; init=0f0); top > 0 ? round.(Int8, v .* (127 / top)) : zeros(Int8, length(v)))

# --- text --------------------------------------------------------------------

# "ProfileView" as "Profile View", so a name's words are found
split_name(s) = replace(s, r"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])" => " ", "_" => " ")

const BOILERPLATE = r"^\W*(install|licen[cs]e|citing|citation|how to cite|contribut|acknowledg|funding|table of contents|contents|badges|build status|changelog|sponsor|related packages|similar packages|alternatives|see also)"i

# The prose of a README: no badges, code, markup or boilerplate sections
function readme_prose(md)
    s = replace(md, "\r\n" => "\n")
    s = replace(s, r"<!--.*?-->"s => " ")
    s = replace(s, r"^[ \t]*(```+|~~~+).*?^[ \t]*\1[ \t]*$"ms => " ")
    s = replace(s, r"\[!\[[^\]]*\]\([^)]*\)\]\([^)]*\)" => " ", r"\[!\[[^\]]*\]\[[^\]]*\]\](\([^)]*\)|\[[^\]]*\])" => " ")
    s = replace(s, r"!\[[^\]]*\](\([^)]*\)|\[[^\]]*\])" => " ")
    s = replace(s, r"^[ \t]*\[[^\]]+\]:.*$"m => " ")
    s = replace(s, r"\[([^\]]*)\](\([^)]*\)|\[[^\]]*\])" => s"\1")
    s = replace(s, r"</?[a-zA-Z][^>]*>" => " ", r"https?://\S+" => " ", r"&[a-z]+;" => " ", r":?-{3,}:?" => " ")
    out = IOBuffer()
    skipping = 0
    lines = split(s, '\n')
    for (i, line) in enumerate(lines)
        h = match(r"^\s*(#{1,6})\s*(.*)$", line)
        level = h === nothing ? 0 : length(h[1])
        # The underlined heading style
        if level == 0 && i < length(lines) && !isempty(strip(line)) && occursin(r"^=+\s*$", lines[i+1])
            level = 1
        end
        if level > 0
            skipping > 0 && level <= skipping && (skipping = 0)
            skipping == 0 && occursin(BOILERPLATE, h === nothing ? line : h[2]) && (skipping = level)
        end
        skipping == 0 && println(out, replace(line, r"^[\s#>*=|+-]+" => "", r"[*`|]|\$\$?" => " "))
    end
    return String(strip(replace(String(take!(out)), r"\s+" => " ")))
end

str(x) = x === missing || x === nothing ? "" : String(x)

# --- indexing ----------------------------------------------------------------

# Raise this when the text preparation or the model changes: the next ingest then indexes
# every package again from its stored README
const INDEX_VERSION = 2

# How much of a README its embedding covers: later parts are details that dilute the mean
const README_EMBED_CHARS = 1500

# A text without the package's own name, so that the embedding says what the package does: a
# descriptive name must not make a better match than one that is not
without_name(s, name) = replace(s, Regex("\\b\\Q$name\\E(\\.jl)?\\b", "i") => " ")

"Put one package's text into `pkg_fts` and its embeddings into `pkg_vectors`, replacing what was there."
function index_package!(db, id, name, description, topics, readme)
    prose = readme_prose(readme)
    parts = split_name(name)
    DBInterface.execute(db, "DELETE FROM pkg_fts WHERE rowid = ?", (id,))
    DBInterface.execute(db, "INSERT INTO pkg_fts (rowid, name, description, topics, readme) VALUES (?, ?, ?, ?, ?)",
                        (id, parts == name ? name : "$name $parts", description, replace(topics, "-" => " "), prose))
    m = model()
    m === nothing && return
    about = embed(m, without_name(string(description, ". ", replace(topics, "julia" => "", "-" => " ")), name))
    # The name is all there is to go by
    iszero(about) && isempty(prose) && (about = embed(m, parts))
    opening = embed(m, without_name(first(prose, README_EMBED_CHARS), name))
    DBInterface.execute(db, "INSERT OR REPLACE INTO pkg_vectors (id, about, readme) VALUES (?, ?, ?)",
                        (id, reinterpret(UInt8, to_bytes(about)) |> collect, reinterpret(UInt8, to_bytes(opening)) |> collect))
    return
end

function remove_package!(db, id)
    for (table, key) in (("pkg_fts", "rowid"), ("pkg_vectors", "id"), ("pkg_readmes", "id"), ("pkg_info", "id"))
        DBInterface.execute(db, "DELETE FROM $table WHERE $key = ?", (id,))
    end
end

# --- what a query reads from memory ------------------------------------------

# One vector per package, scaled to length 1 and stored as bytes; zeros where it has none
struct Embeddings
    vectors::Matrix{Int8}
    scales::Vector{Float32}
end

Embeddings(dim::Int, n::Int) = Embeddings(zeros(Int8, dim, n), zeros(Float32, n))

struct Vectors
    key::Tuple{String,Int}        # the database and its change sequence
    ids::Vector{Int}
    about::Embeddings             # of the description and topics
    readme::Embeddings
    center::Vector{Float32}
end

const VECTORS = Ref{Union{Nothing,Vectors}}(nothing)
const VECTORS_LOCK = ReentrantLock()

# What every package's text shares ("a Julia package for") says nothing about any of them,
# so the mean is taken out of each vector
function load_vectors(db, key)
    blob(x) = unit!(Float32.(reinterpret(Int8, x)))
    n = Store.query(db, "SELECT COUNT(*) AS n FROM pkg_vectors")[1].n
    n == 0 && return Vectors(key, Int[], Embeddings(0, 0), Embeddings(0, 0), Float32[])
    center, described = nothing, 0
    for r in DBInterface.execute(db, "SELECT about FROM pkg_vectors")
        v = blob(r.about)
        iszero(v) && continue
        described += 1
        center === nothing ? (center = v) : (center .+= v)
    end
    center === nothing && return Vectors(key, Int[], Embeddings(0, 0), Embeddings(0, 0), Float32[])
    center ./= described
    ids, about, readme = zeros(Int, n), Embeddings(length(center), n), Embeddings(length(center), n)
    for (i, r) in enumerate(DBInterface.execute(db, "SELECT id, about, readme FROM pkg_vectors ORDER BY id"))
        ids[i] = r.id
        for (to, v) in ((about, blob(r.about)), (readme, blob(r.readme)))
            iszero(v) && continue
            unit!(v .-= center)
            to.scales[i] = maximum(abs, v) / 127
            to.scales[i] > 0 && (to.vectors[:, i] .= round.(Int8, v ./ to.scales[i]))
        end
    end
    return Vectors(key, ids, about, readme, center)
end

current_vectors(key) = (v = VECTORS[]; v !== nothing && v.key == key ? v : nothing)

# Loading takes seconds while an ingest runs, so a search uses what is loaded, and the
# server's refresh loads the latest
function loaded_vectors(db)
    v = VECTORS[]
    return v !== nothing && v.key[1] == String(db.file) && !isempty(v.ids) ? v : vectors(db)
end

function vectors(db)::Vectors
    key = (String(db.file), Store.source_seq(db, "readmes"))
    v = current_vectors(key)
    v === nothing || return v
    return @lock VECTORS_LOCK @something(current_vectors(key), VECTORS[] = load_vectors(db, key))
end

# A search reads small pieces from all over these tables, which takes seconds from disk. The
# ingest pushes them out of memory, so the server keeps reading them through to have them there.
function keep_in_memory(db)
    vectors(db)
    # They hardly change, so once is enough
    words = WORDS[]
    (words === nothing || words.file != String(db.file) || isempty(words.packages)) && (WORDS[] = load_words(db))
    for sql in ("SELECT instr(block, x'00') FROM pkg_fts_data", "SELECT instr(c3, char(1)) FROM pkg_fts_content", "SELECT length(sz) FROM pkg_fts_docsize",
                "SELECT instr(description, char(1)) FROM pkg_info")
        # A row at a time, as the garbage collector waits for each call into SQLite
        foreach(Returns(nothing), DBInterface.execute(db, sql))
    end
end

# The similarity of every package's vector to `q`
function similarities(vs::Embeddings, q::Vector{Float32})
    scores = Vector{Float32}(undef, length(vs.scales))
    @inbounds for i in eachindex(scores)
        s = 0f0
        @simd for k in eachindex(q)
            s += q[k] * vs.vectors[k, i]
        end
        scores[i] = s * vs.scales[i]
    end
    return scores
end

# --- spelling ----------------------------------------------------------------

# The words of every package's text, with the number of packages that have each
struct Words
    file::String
    packages::Dict{String,Int}
    names::Set{String}            # those in a package's name
    by_length::Vector{Vector{String}}   # the ones a misspelt word can be corrected to
end

const WORDS = Ref{Union{Nothing,Words}}(nothing)
# Shorter words have too many others close to them to guess which was meant
const MIN_WORD = 4
const WORD = r"[\p{L}\p{N}]+"
const MAX_WORD = 30
# A word is worth correcting to when it is in this many packages, or in a name
const COMMON_WORD = 5
# A word that some package has may be a rare but right one ("posynomial"), so it is
# not corrected by itself. When a close one is this many times as common, that is suggested.
# Short words are often near an unrelated one.
const MISSPELT_RATIO = 60
const MISSPELT_LENGTH = 7

isword(c::UInt8) = UInt8('a') <= c <= UInt8('z') || UInt8('0') <= c <= UInt8('9') || c >= 0x80

# Calls f with each word of a lower case text that is made of the letters a to z
function each_word(f, text::String)
    b = codeunits(text)
    i, n = 1, length(b)
    @inbounds while i <= n
        isword(b[i]) || (i += 1; continue)
        j, plain = i, true
        while j <= n && isword(b[j])
            plain &= UInt8('a') <= b[j] <= UInt8('z')
            j += 1
        end
        plain && MIN_WORD <= j - i <= MAX_WORD && f(SubString(text, i, j - 1))
        i = j
    end
end

function load_words(db)
    seen = Dict{String,Tuple{Int,Int}}()    # the count, and the last package counted
    names = Set{String}()
    for r in DBInterface.execute(db, "SELECT id, c0, c1 || ' ' || c2 || ' ' || c3 AS text FROM pkg_fts_content")
        id = r.id::Int
        count(w) = ((n, last) = get(seen, w, (0, 0)); last == id || (seen[w] = (n + 1, id)))
        each_word(w -> (push!(names, w); count(w)), lowercase(str(r.c0)))
        each_word(count, lowercase(str(r.text)))
    end
    by_length = [String[] for _ in 1:MAX_WORD]
    for (w, (n, _)) in seen
        (n >= COMMON_WORD || w in names) && push!(by_length[length(w)], w)
    end
    return Words(String(db.file), Dict(w => n for (w, (n, _)) in seen), names, by_length)
end

# How many letters were left out, added, changed or swapped with the next one between two
# words, or more than `most`
function typos(a::AbstractString, b::AbstractString, most)
    x, y = codeunits(a), codeunits(b)
    abs(length(x) - length(y)) > most && return most + 1
    before, last, row = zeros(Int, length(y) + 1), collect(0:length(y)), zeros(Int, length(y) + 1)
    for i in eachindex(x)
        row[1] = i
        for j in eachindex(y)
            d = min(last[j] + (x[i] != y[j]), last[j+1] + 1, row[j] + 1)
            i > 1 && j > 1 && x[i] == y[j-1] && x[i-1] == y[j] && (d = min(d, before[j-1] + 1))
            row[j+1] = d
        end
        minimum(row) > most && return most + 1
        before, last, row = last, row, before
    end
    return last[end]
end

# How alike two words are in the ways people slip: a doubled letter or two swapped
squeezed(w) = replace(w, r"(.)\1" => s"\1")
same_letters(a, b) = squeezed(a) == squeezed(b) || (length(a) == length(b) && sort!(collect(a)) == sort!(collect(b)))

# The word that a misspelt one was probably meant to be and the number of packages with the
# misspelt one (20 for more), or nothing
function respell(db, words::Words, word; unfinished=false)
    (MIN_WORD <= length(word) <= MAX_WORD && all(in('a':'z'), word)) || return nothing
    (word in STOPWORDS || word in words.names) && return nothing
    m = model()
    m !== nothing && haskey(m.vocab, word) && return nothing
    # Another form of a known word is known, and so is a package added since the words were read
    known = get(words.packages, word, 0)
    known < 20 && (known = max(known, length(Store.query(db, "SELECT rowid FROM pkg_fts WHERE pkg_fts MATCH ? LIMIT 20", (fts_query((word,)),)))))
    known >= (length(word) < MISSPELT_LENGTH ? 1 : 20) && return nothing
    unfinished && any(ws -> any(startswith(word), ws), @view words.by_length[length(word)+1:end]) && return nothing
    most = length(word) < 8 || known > 0 ? 1 : 2
    best, best_score = nothing, -Inf
    for len in max(MIN_WORD, length(word) - most):min(MAX_WORD, length(word) + most), w in words.by_length[len]
        n = words.packages[w]
        n >= MISSPELT_RATIO * known || continue
        d = typos(word, w, most)
        d <= most || continue
        # People rarely get the first letter wrong, and one slip is far likelier than two
        score = log(n) - 5d - 3 * (first(w) != first(word)) + 2 * same_letters(w, word)
        score > best_score && ((best, best_score) = (w, score))
    end
    return best === nothing ? nothing : (; word=best, known)
end

# The query with its misspelt words corrected. It is to be searched for when one of them is in
# no package, as the others are then likely misspelt too, and only suggested otherwise.
function respelt(db, q)
    none = (; corrected=nothing, suggested=nothing)
    words = WORDS[]
    (words === nothing || words.file != String(db.file)) && return none
    fixes = Dict{String,@NamedTuple{word::String, known::Int}}()
    for m in eachmatch(WORD, q)
        # The last word may still be being typed
        fix = respell(db, words, lowercase(m.match); unfinished=m.offset + ncodeunits(m.match) > ncodeunits(q))
        fix === nothing || (fixes[m.match] = fix)
    end
    isempty(fixes) && return none
    fixed = replace(q, WORD => w -> haskey(fixes, w) ? fixes[w].word : w)
    return any(f -> f.known == 0, values(fixes)) ? (; corrected=fixed, suggested=nothing) : (; corrected=nothing, suggested=fixed)
end

# --- query -------------------------------------------------------------------

const MAX_QUERY = 200
const STOPWORDS = Set(split("a an and are as at be by can do does for from how i in into is it my of on or that the this to use using want what when which why with without find need make julia package packages library jl"))
# The weights of the name, description, topics and README. A word in the name says no more
# than one in the description.
const BM25 = "bm25(pkg_fts, 5.0, 5.0, 4.0, 1.0)"
# What the best match of each ranking scores. Either can make a good match alone, and both
# together a better one: score = 1 - (1 - keyword) * (1 - concept).
const KEYWORD_WEIGHT = 0.8
const CONCEPT_WEIGHT = 0.8
# What a README's similarity counts beside the description's
const README_CONCEPT = 0.8f0
# What the most downloaded packages gain over those nobody downloads in the default order, as
# a share of the best match. tools/eval_search.jl compares values.
const POPULARITY_WEIGHT = 0.4
# Results matching less than this share of the best one's score are left out, however popular
const MIN_MATCH = 0.4

function query_terms(q)
    words = [lowercase(m.match) for m in eachmatch(WORD, replace(q, r"\.jl\b" => ""))]
    kept = filter(w -> !(w in STOPWORDS), words)
    return isempty(kept) ? words : kept
end

# Terms are letters and digits only, so quoting them is enough
fts_query(terms) = join(("\"$t\"" for t in terms), " OR ")

# Package id => BM25 relevance, higher is better
function keyword_scores(db, terms)
    isempty(terms) && return Dict{Int,Float64}()
    rows = DBInterface.execute(db, "SELECT rowid AS id, -$BM25 AS s FROM pkg_fts WHERE pkg_fts MATCH ?", (fts_query(terms),))
    return Dict{Int,Float64}(r.id => r.s for r in rows)
end

# Package id => similarity of meaning, from 0 for the median package to 1 for the closest
function concept_scores(db, terms)
    m = model()
    vs = loaded_vectors(db)
    (m === nothing || isempty(vs.ids)) && return Dict{Int,Float64}()
    q = embed(m, join(terms, " "))
    iszero(q) && return Dict{Int,Float64}()
    q .-= vs.center
    # The better of the two, so that a long README does not count against a package whose
    # description says what was asked for
    scores = max.(similarities(vs.about, q), README_CONCEPT .* similarities(vs.readme, q))
    lo, hi = median(scores), maximum(scores)
    hi > lo || return Dict{Int,Float64}()
    return Dict{Int,Float64}(vs.ids[i] => (scores[i] - lo) / (hi - lo) for i in eachindex(scores) if scores[i] > lo)
end

# 0 for one download in 30 days, 1 for 100,000, on a log scale
popularity(downloads) = clamp(log10(max(coalesce(downloads, 0.0) * 30, 1.0)) / 5, 0, 1)

# What a word shares with its other forms, for comparing names: "detect" for detection,
# detector and detecting. The full text index's stemmer keeps "detector" as it is.
function root(word)
    r = replace(word, r"(at(ion|or|e)s?|ings?|ions?|[eo]rs?|ed|es?|s)$" => "")
    r = replace(r, r"([^aeiou])\1$" => s"\1")
    return length(r) < 4 ? word : r
end

# The packages whose whole name is the query, in any form of its words: "plotting" names
# Plots, and "object detection" ObjectDetector. Those with exactly that name, spaces aside,
# come apart.
function named(db, q, terms)
    exact, forms = Int[], Int[]
    append!(exact, r.id for r in Store.query(db, "SELECT id FROM pkg_info WHERE name = ? COLLATE NOCASE", (replace(q, r"\s+" => "", r"\.jl\s*$"i => ""),)))
    isempty(terms) && return exact, forms
    names(match) = Store.query(db, "SELECT f.rowid AS id, i.name FROM pkg_fts f JOIN pkg_info i ON i.id = f.rowid WHERE pkg_fts MATCH ?", (match,))
    for r in names(string("name : \"", join(terms, " "), "\""))
        length(split(split_name(r.name))) == length(terms) && push!(forms, r.id)
    end
    roots = root.(terms)
    for r in names(string("name : (", join(("\"$(first(t, 3))\"*" for t in terms), " AND "), ")"))
        root.(split(lowercase(split_name(r.name)))) == roots && push!(forms, r.id)
    end
    return exact, forms
end

# (id, match, rank) of the packages worth showing, in the default order. Each ranking is
# scaled to its own best result, so a match is relative to the query.
function ranked(db, q; limit=60, keyword_weight=KEYWORD_WEIGHT, concept_weight=CONCEPT_WEIGHT, popularity_weight=POPULARITY_WEIGHT)
    terms = query_terms(q)
    keyword, concept = keyword_scores(db, terms), concept_scores(db, terms)
    top = max(maximum(values(keyword); init=0.0), eps())
    score = Dict{Int,Float64}()
    for (id, s) in keyword
        score[id] = keyword_weight * max(s, 0.0) / top
    end
    for (id, s) in concept
        score[id] = 1 - (1 - get(score, id, 0.0)) * (1 - concept_weight * s)
    end
    # A package named by the query matches as well as the best of the others, whatever its
    # text says, and no better
    exact, forms = named(db, q, terms)
    best = maximum(values(score); init=0.0)
    best > 0 || (best = isempty(exact) ? 0.0 : 1.0)
    best > 0 || return Tuple{Int,Float64,Float64}[]
    for id in union(exact, forms)
        score[id] = best
    end
    kept = [(id, s / best) for (id, s) in score if s >= MIN_MATCH * best]
    downloads = Dict{Int,Any}(r.id => r.downloads for r in DBInterface.execute(db, "SELECT id, downloads FROM pkg_info WHERE id IN ($(join(first.(kept), ',')))"))
    # The loaded vectors may still have a package that has since been removed
    filter!(x -> haskey(downloads, x[1]), kept)
    # One asked for by its exact name comes first
    lift(id) = id in exact ? 1.0 : popularity(downloads[id])
    rows = [(id, s, s + popularity_weight * lift(id)) for (id, s) in kept]
    return first(sort!(rows; by=x -> (-x[3], x[1])), limit)
end

# The repository's page at its host, or "" when it is not on the web
repo_url(repo) = startswith(repo, "https://") ? replace(repo, r"\.git$" => "") : ""

js(x) = x === missing ? nothing : x
package_row(r) = (; r.name, r.version, url=repo_url(r.repo), r.subdir, description=str(r.description), topics=split(str(r.topics)), stars=js(r.stars), rising=r.rising === missing ? nothing : JSON3.read(r.rising),
                  archived=r.archived === 1, downloads=js(r.downloads), r.dependents, pushed_at=js(r.pushed_at),
                  registered_at=js(r.registered_at), released_at=js(r.released_at))

const INFO = "i.name, i.version, i.repo, i.subdir, i.description, i.topics, i.stars, i.archived, i.downloads, i.rising, i.dependents, i.pushed_at, i.registered_at, i.released_at"

# With `literal`, the query is searched for as it is spelt
function search(db, q; limit=60, literal=false)
    asked = String(first(strip(q), MAX_QUERY))
    spelling = literal ? (; corrected=nothing, suggested=nothing) : respelt(db, asked)
    q = something(spelling.corrected, asked)
    top = isempty(q) ? Tuple{Int,Float64,Float64}[] : ranked(db, q; limit)
    isempty(top) && return (; query=asked, spelling..., results=[])
    ids = join(first.(top), ',')
    info = Dict(r.id => r for r in Store.query(db, "SELECT i.id, $INFO, substr(f.readme, 1, 200) AS intro FROM pkg_info i JOIN pkg_fts f ON f.rowid = i.id WHERE i.id IN ($ids)"))
    # The README passage that matched, with \x02 and \x03 around the words
    terms = query_terms(q)
    passages = isempty(terms) ? Dict{Int,String}() :
        Dict{Int,String}(r.id => str(r.s) for r in DBInterface.execute(db, "SELECT rowid AS id, snippet(pkg_fts, 3, char(2), char(3), '…', 24) AS s FROM pkg_fts WHERE pkg_fts MATCH ? AND rowid IN ($ids)", (fts_query(terms),)))
    results = map(top) do (id, match, rank)
        r = info[id]
        passage = get(passages, id, "")
        (; package_row(r)..., match=round(match; digits=4), rank=round(rank; digits=4), snippet=occursin('\x02', passage) ? passage : "",
           intro=isempty(str(r.description)) ? str(r.intro) : "")
    end
    return (; query=asked, spelling..., results)
end

# The most fetch_readmes.jl keeps of a README, in characters
const README_MAX = 60_000

"One package with its README, or nothing for a name that is not registered."
function readme(db, name)
    rows = Store.query(db, "SELECT $INFO, r.readme_zst FROM pkg_info i LEFT JOIN pkg_readmes r ON r.id = i.id WHERE i.name = ? COLLATE NOCASE", (name,))
    isempty(rows) && return nothing
    text = rows[1].readme_zst === missing ? "" : Store.decompress_zst(rows[1].readme_zst)
    # The few in reStructuredText or Org are shown as they are
    return (; package_row(rows[1])..., readme=text, markdown=!occursin(r"^(\.\. [\w-]+::|#\+\w+:)"m, text), cut=length(text) >= README_MAX)
end

end # module
