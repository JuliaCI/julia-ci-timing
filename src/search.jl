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
    for (table, key) in (("pkg_answers", "package_id"), ("pkg_mentions", "rowid"), ("pkg_fts", "rowid"), ("pkg_vectors", "id"), ("pkg_readmes", "id"), ("pkg_info", "id"))
        DBInterface.execute(db, "DELETE FROM $table WHERE $key = ?", (id,))
    end
end

# --- what people say about packages -------------------------------------------

# A package rarely describes itself in the words of somebody looking for one ("find out why my
# code is slow"), but others do. Two kinds of text connect such words to a package: the
# sentences of other READMEs that name it, and the questions that an answer naming it solved.

owner(repo) = (m = match(r"^https?://[^/]+/([^/]+)/", repo); m === nothing ? "" : lowercase(m[1]))

"Collect into `pkg_mentions` what the READMEs of other owners' packages say about each package."
function index_mentions!(db)
    packages = Dict(String(r.name) => (id=Int(r.id), owner=owner(str(r.repo))) for r in Store.query(db, "SELECT id, name, repo FROM pkg_info"))
    said = Dict{Int,Vector{String}}()
    for r in DBInterface.execute(db, "SELECT i.name, f.readme FROM pkg_fts f JOIN pkg_info i ON i.id = f.rowid")
        by = packages[String(r.name)]
        for s in eachsplit(str(r.readme), r"(?<=[.!?:;])\s+|\s[-•]\s")
            named = unique(m[1] for m in eachmatch(r"\b([A-Za-z]\w*)\.jl\b", s))
            # A long list of packages says little about any of them
            (isempty(named) || length(named) > 4 || length(s) > 400) && continue
            for name in named
                p = get(packages, name, by)
                # A project's own packages name each other without saying what they are for
                p.id == by.id || p.owner == by.owner && !isempty(p.owner) || push!(get!(Vector{String}, said, p.id), replace(s, r"\b\w+\.jl\b" => " "))
            end
        end
    end
    DBInterface.execute(db, "DELETE FROM pkg_mentions")
    for (id, sentences) in said
        DBInterface.execute(db, "INSERT INTO pkg_mentions (rowid, text) VALUES (?, ?)", (id, join(sentences, " ")))
    end
    return length(said)
end

# The names an answer (HTML) gives packages by: "Plots.jl", or code that loads or adds one
function named_packages(answer)
    names = Set{String}(m[1] for m in eachmatch(r"\b([A-Za-z]\w*)\.jl\b", answer))
    union!(names, (m[1] for m in eachmatch(r"Pkg\.add\(\"(\w+)\"\)", answer)))
    for m in eachmatch(r"\b(?:using|import) +([A-Z][\w, ]*)", answer)
        union!(names, (n.match for n in eachmatch(r"[A-Z]\w+", m[1])))
    end
    return names
end

unescape_html(s) = replace(s, "&quot;" => "\"", "&#39;" => "'", "&lt;" => "<", "&gt;" => ">", "&amp;" => "&")

"Store a question with the packages its answers (`body`, `score` and `is_accepted`) name, if there are any. `ids` has the packages' ids by name."
function store_question!(db, ids, id, title, answers)
    weights = Dict{Int,Float64}()
    for a in answers, name in named_packages(unescape_html(a.body))
        haskey(ids, name) || continue
        weights[ids[name]] = get(weights, ids[name], 0.0) + 1 + sqrt(max(0, a.score)) + 2 * a.is_accepted
    end
    DBInterface.execute(db, "DELETE FROM pkg_questions WHERE rowid = ?", (id,))
    DBInterface.execute(db, "DELETE FROM pkg_answers WHERE question_id = ?", (id,))
    isempty(weights) && return false
    DBInterface.execute(db, "INSERT INTO pkg_questions (rowid, title) VALUES (?, ?)", (id, unescape_html(title)))
    for (package, weight) in weights
        DBInterface.execute(db, "INSERT INTO pkg_answers (question_id, package_id, weight) VALUES (?, ?, ?)", (id, package, weight))
    end
    return true
end

struct Questions
    key::Tuple{String,String}     # the database, and when its questions were last fetched
    ids::Vector{Int}
    titles::Vector{String}
    packages::Vector{Vector{Pair{Int,Float64}}}
    counts::Dict{Int,Int}         # how many questions each package is an answer to
    vectors::Matrix{Float32}      # of the titles, scaled to length 1
    center::Vector{Float32}
end

const QUESTIONS = Ref{Union{Nothing,Questions}}(nothing)

function load_questions(db, key)
    answers = Dict{Int,Vector{Pair{Int,Float64}}}()
    counts = Dict{Int,Int}()
    for r in DBInterface.execute(db, "SELECT question_id, package_id, weight FROM pkg_answers")
        push!(get!(Vector{Pair{Int,Float64}}, answers, r.question_id), r.package_id => r.weight)
        counts[r.package_id] = get(counts, r.package_id, 0) + 1
    end
    rows = filter(r -> haskey(answers, r.id), Store.query(db, "SELECT rowid AS id, title FROM pkg_questions ORDER BY rowid"))
    m = model()
    vectors = m === nothing || isempty(rows) ? zeros(Float32, 0, length(rows)) : reduce(hcat, [embed(m, join(query_terms(r.title), " ")) for r in rows])
    center = vec(sum(vectors; dims=2)) ./ max(length(rows), 1)
    foreach(unit!, eachcol(vectors .-= center))
    return Questions(key, [r.id for r in rows], [String(r.title) for r in rows], [answers[r.id] for r in rows], counts, vectors, center)
end

has_table(db, name) = !isempty(Store.query(db, "SELECT 1 AS x FROM sqlite_master WHERE name = ?", (name,)))

# Nothing for a database from before there were any
function questions(db; reload=false)
    q = QUESTIONS[]
    q !== nothing && q.key[1] == String(db.file) && !reload && return q
    has_table(db, "pkg_answers") || return nothing
    key = (String(db.file), string((r.value for r in Store.query(db, "SELECT value FROM meta WHERE key = 'readmes_questions'"))...))
    return q !== nothing && q.key == key ? q : (QUESTIONS[] = load_questions(db, key))
end

# How many of the questions most like the query count
const NEAREST_QUESTIONS = 10

# Package id => how well it answers questions like the query, from 0 to 1 for the best, and the
# question that says so
function answer_scores(db, terms)
    scores, because = Dict{Int,Float64}(), Dict{Int,Int}()
    qs = questions(db)
    (qs === nothing || isempty(qs.ids) || isempty(terms)) && return scores, because
    words = scaled!(Dict{Int,Float64}(r.id => r.s for r in DBInterface.execute(db, "SELECT rowid AS id, -bm25(pkg_questions) AS s FROM pkg_questions WHERE pkg_questions MATCH ?", (fts_query(terms),))))
    like = [get(words, id, 0.0) for id in qs.ids]
    m = model()
    if m !== nothing && size(qs.vectors, 1) > 0
        v = embed(m, join(terms, " "))
        iszero(v) || (like .+= max.(qs.vectors' * unit!(v .-= qs.center), 0))
    end
    strongest = Dict{Int,Float64}()
    for i in partialsortperm(like, 1:min(NEAREST_QUESTIONS, length(like)); rev=true)
        total = sum(last, qs.packages[i])
        for (package, weight) in qs.packages[i]
            # One that is in the answers to everything says less about this question
            s = (like[i] / 2)^2 * sqrt(weight / total) / qs.counts[package]^0.3
            scores[package] = get(scores, package, 0.0) + s
            s > get(strongest, package, 0.0) && ((strongest[package], because[package]) = (s, i))
        end
    end
    return scaled!(scores), because
end

# Package id => how well what others say of it matches, from 0 to 1. One said to do only a part of
# what is asked for scores less, and rare words are more of it: "sparsity detection" is no match
# for "object detection".
function mention_scores(db, terms)
    scores, share = Dict{Int,Float64}(), Dict{Int,Float64}()
    (isempty(terms) || questions(db) === nothing) && return scores
    n = Store.query(db, "SELECT COUNT(*) AS n FROM pkg_mentions")[1].n
    whole = 0.0
    for t in unique(terms)
        rows = Store.query(db, "SELECT rowid AS id, -bm25(pkg_mentions) AS s FROM pkg_mentions WHERE pkg_mentions MATCH ?", (fts_query((t,)),))
        rarity = log(1 + (n - length(rows) + 0.5) / (length(rows) + 0.5))
        whole += rarity
        for r in rows
            scores[r.id] = get(scores, r.id, 0.0) + max(r.s, 0.0)
            share[r.id] = get(share, r.id, 0.0) + rarity
        end
    end
    scaled!(scores)
    return Dict{Int,Float64}(id => s * share[id] / whole for (id, s) in scores)
end

scaled!(scores) = (top = maximum(values(scores); init=0.0); top > 0 && map!(s -> s / top, values(scores)); scores)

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
    questions(db; reload=true)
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
    quoted = Set(Iterators.flatten(quoted_phrases(q)))
    for m in eachmatch(WORD, q)
        lowercase(m.match) in quoted && continue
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
# What others say about a package adds to its score in the same way
const ANSWER_WEIGHT = 0.5
const MENTION_WEIGHT = 0.5
# What a README's similarity counts beside the description's
const README_CONCEPT = 0.8f0
# What the most downloaded packages gain over those nobody downloads in the default order, as
# a share of the best match. tools/eval_search.jl compares values.
const POPULARITY_WEIGHT = 0.4
# Results matching less than this share of the best one's score are left out, however popular
const MIN_MATCH = 0.4

query_words(q) = [lowercase(m.match) for m in eachmatch(WORD, replace(q, r"\.jl\b" => ""))]

function query_terms(q)
    words = query_words(q)
    kept = filter(w -> !(w in STOPWORDS), words)
    return isempty(kept) ? words : kept
end

# The words of each part of the query in quotes, which phones type as curly ones. A quote that
# is not closed yet does not count.
quoted_phrases(q) = filter!(!isempty, [query_words(m[1]) for m in eachmatch(r"[\"“”„]([^\"“”„]+)[\"“”„]", q)])

# Finds the words next to each other as they are spelt, in any case
exactly(words) = Regex("(?<![\\p{L}\\p{N}])" * join(words, "[^\\p{L}\\p{N}]+") * "(?![\\p{L}\\p{N}])", "i")

# The packages whose own text has every phrase. The full text index takes "plots" for
# "plotting", so it only narrows down which texts to read.
function having_exactly(db, phrases)
    rows = DBInterface.execute(db, "SELECT rowid AS id, name, description, topics, readme FROM pkg_fts WHERE pkg_fts MATCH ?",
                               (join(("\"$(join(p, " "))\"" for p in phrases), " AND "),))
    res = exactly.(phrases)
    return Set{Int}(r.id for r in rows if all(re -> any(occursin(re, str(t)) for t in (r.name, r.description, r.topics, r.readme)), res))
end

# The README around the first of the phrases found in it, marked as FTS5's snippet() is here
function exact_snippet(text, phrases; around=90)
    for re in exactly.(phrases)
        m = match(re, text)
        m === nothing && continue
        before = SubString(text, 1, prevind(text, m.offset))
        after = SubString(text, m.offset + ncodeunits(m.match))
        cut_before, cut_after = length(before) > around, length(after) > around
        cut_before && (before = replace(last(before, around), r"^\S*\s" => "…"))
        cut_after && (after = replace(first(after, around), r"\s\S*$" => "…"))
        return string(before, '\x02', m.match, '\x03', after)
    end
    return ""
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
    append!(exact, r.id for r in Store.query(db, "SELECT id FROM pkg_info WHERE name = ? COLLATE NOCASE", (replace(q, r"[\s\"“”„]+" => "", r"\.jl[\s\"“”„]*$"i => ""),)))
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

# A deprecated package comes just after the one to use instead, which takes its place when that
# is the better one, unless it was asked for by its exact name
function alternatives_first!(rows, db, exact)
    Store.has_column(db, "pkg_info", "deprecated") || return
    at = Dict(row[1] => i for (i, row) in enumerate(rows))
    for r in Store.query(db, """SELECT i.id, a.id AS alternative FROM pkg_info i JOIN pkg_info a ON a.name = json_extract(i.deprecated, '\$.alternative')
                                WHERE i.deprecated IS NOT NULL""")
        (haskey(at, r.id) && haskey(at, r.alternative) && r.id ∉ exact) || continue
        (id, match, rank), (better, better_match, better_rank) = rows[at[r.id]], rows[at[r.alternative]]
        better_rank > rank && continue
        rows[at[better]] = (better, better_match, rank)
        rows[at[id]] = (id, match, rank - 0.001)
    end
end

# (id, match, rank) of the packages worth showing, in the default order. Each ranking is
# scaled to its own best result, so a match is relative to the query.
function ranked(db, q; limit=60, keyword_weight=KEYWORD_WEIGHT, concept_weight=CONCEPT_WEIGHT, popularity_weight=POPULARITY_WEIGHT, answer_weight=ANSWER_WEIGHT, mention_weight=MENTION_WEIGHT,
                answers=first(answer_scores(db, query_terms(q))))
    terms = query_terms(q)
    keyword, concept = keyword_scores(db, terms), concept_scores(db, terms)
    top = max(maximum(values(keyword); init=0.0), eps())
    score = Dict{Int,Float64}()
    for (id, s) in keyword
        score[id] = keyword_weight * max(s, 0.0) / top
    end
    for (more, weight) in ((concept, concept_weight), (answers, answer_weight), (mention_scores(db, terms), mention_weight)), (id, s) in more
        score[id] = 1 - (1 - get(score, id, 0.0)) * (1 - weight * s)
    end
    # A package named by the query matches as well as the best of the others, whatever its
    # text says, and no better
    exact, forms = named(db, q, terms)
    phrases = quoted_phrases(q)
    if !isempty(phrases)
        having = having_exactly(db, phrases)
        score = Dict{Int,Float64}(id => max(get(score, id, 0.0), eps()) for id in having)
        filter!(in(having), exact)
        empty!(forms)
    end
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
    alternatives_first!(rows, db, exact)
    return first(sort!(rows; by=x -> (-x[3], x[1])), limit)
end

# The repository's page at its host, or "" when it is not on the web
repo_url(repo) = startswith(repo, "https://") ? replace(repo, r"\.git$" => "") : ""

js(x) = x === missing ? nothing : x
package_row(r) = (; r.name, r.version, url=repo_url(r.repo), r.subdir, description=str(r.description), topics=split(str(r.topics)), stars=js(r.stars), rising=r.rising === missing ? nothing : JSON3.read(r.rising),
                  archived=r.archived === 1, deprecated=r.deprecated === missing ? nothing : JSON3.read(r.deprecated), downloads=js(r.downloads), r.dependents, pushed_at=js(r.pushed_at),
                  registered_at=js(r.registered_at), released_at=js(r.released_at))

# The column is missing until the first ingest after the update that brought it
info_columns(db) = "$INFO, $(Store.has_column(db, "pkg_info", "deprecated") ? "i.deprecated" : "NULL AS deprecated")"
const INFO = "i.name, i.version, i.repo, i.subdir, i.description, i.topics, i.stars, i.archived, i.downloads, i.rising, i.dependents, i.pushed_at, i.registered_at, i.released_at"

# A result says which question it answers when that counted for at least this much
const SHOWN_ANSWER = 0.4

# With `literal`, the query is searched for as it is spelt
function search(db, q; limit=60, literal=false)
    asked = String(first(strip(q), MAX_QUERY))
    spelling = literal ? (; corrected=nothing, suggested=nothing) : respelt(db, asked)
    q = something(spelling.corrected, asked)
    answers, because = answer_scores(db, query_terms(q))
    top = isempty(q) ? Tuple{Int,Float64,Float64}[] : ranked(db, q; limit, answers)
    isempty(top) && return (; query=asked, spelling..., results=[])
    ids = join(first.(top), ',')
    info = Dict(r.id => r for r in Store.query(db, "SELECT i.id, $(info_columns(db)), substr(f.readme, 1, 200) AS intro FROM pkg_info i JOIN pkg_fts f ON f.rowid = i.id WHERE i.id IN ($ids)"))
    # The README passage that matched, with \x02 and \x03 around the words
    terms = query_terms(q)
    phrases = quoted_phrases(q)
    passages = !isempty(phrases) ?
        Dict{Int,String}(r.id => exact_snippet(str(r.readme), phrases) for r in DBInterface.execute(db, "SELECT rowid AS id, readme FROM pkg_fts WHERE rowid IN ($ids)")) :
        isempty(terms) ? Dict{Int,String}() :
        Dict{Int,String}(r.id => str(r.s) for r in DBInterface.execute(db, "SELECT rowid AS id, snippet(pkg_fts, 3, char(2), char(3), '…', 24) AS s FROM pkg_fts WHERE pkg_fts MATCH ? AND rowid IN ($ids)", (fts_query(terms),)))
    results = map(top) do (id, match, rank)
        r = info[id]
        passage = get(passages, id, "")
        question = nothing
        if get(answers, id, 0.0) >= SHOWN_ANSWER
            i = because[id]
            question = (; title=QUESTIONS[].titles[i], url="https://stackoverflow.com/q/$(QUESTIONS[].ids[i])")
        end
        (; package_row(r)..., match=round(match; digits=4), rank=round(rank; digits=4), snippet=occursin('\x02', passage) ? passage : "", question,
           intro=isempty(str(r.description)) ? str(r.intro) : "")
    end
    return (; query=asked, spelling..., results)
end

# The most fetch_readmes.jl keeps of a README, in characters
const README_MAX = 60_000

"One package with its README, or nothing for a name that is not registered."
function readme(db, name)
    rows = Store.query(db, "SELECT $(info_columns(db)), r.readme_zst FROM pkg_info i LEFT JOIN pkg_readmes r ON r.id = i.id WHERE i.name = ? COLLATE NOCASE", (name,))
    isempty(rows) && return nothing
    text = rows[1].readme_zst === missing ? "" : Store.decompress_zst(rows[1].readme_zst)
    # The few in reStructuredText or Org are shown as they are
    return (; package_row(rows[1])..., readme=text, markdown=!occursin(r"^(\.\. [\w-]+::|#\+\w+:)"m, text), cut=length(text) >= README_MAX)
end

end # module
