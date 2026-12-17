#!/usr/bin/env julia
# Prepare the word embeddings of the package search (src/search.jl) in data/search-model/:
#
#   julia --project tools/search_model.jl
#
# They are model2vec's potion-retrieval-32M (MIT licence): one vector per word piece, so a
# text is embedded by averaging, without an ML runtime. The vectors are stored as bytes, a
# quarter of the size. The image is built with them (Dockerfile); run this once for a
# checkout. Without them the search only matches words.

using Downloads, JSON3, SHA

const BASE = "https://huggingface.co/minishlab/potion-retrieval-32M/resolve/6fc8051fab2a1e0ee76689cf08c853792ac285e7"
const SHA256 = Dict(
    "model.safetensors" => "07609e5bd33aad37900b3fd62f4ec96f6daec88ca4d46b9d8b928bfababf6ea0",
    "vocab.txt" => "4b3452e69455f96c6cfc1cdb212d3b7b1a3e9d2505ab6f61a50022f61467a6a3")
const OUT = joinpath(dirname(@__DIR__), "data", "search-model")

function fetch_file(name, dir)
    path = joinpath(dir, name)
    Downloads.download("$BASE/$name", path)
    got = bytes2hex(open(sha256, path))
    got == SHA256[name] || error("$name has SHA-256 $got, expected $(SHA256[name])")
    return path
end

# The file src/search.jl maps: the dimension and the number of pieces as Int64, a Float32
# scale per piece, then the Int8 vectors one after another
function write_vectors(out, safetensors)
    open(safetensors) do io
        n = read(io, UInt64)
        t = JSON3.read(read(io, n)).embeddings
        t.dtype == "F32" || error("expected F32 embeddings, got $(t.dtype)")
        seek(io, 8 + n + t.data_offsets[1])
        vectors = read!(io, Matrix{Float32}(undef, t.shape[2], t.shape[1]))
        scales = Float32[max(maximum(abs, v), eps(Float32)) / 127 for v in eachcol(vectors)]
        open(out, "w") do o
            write(o, Int64(size(vectors, 1)), Int64(size(vectors, 2)), scales, round.(Int8, vectors ./ scales'))
        end
    end
end

function main()
    mkpath(OUT)
    mktempdir() do dir
        model, vocab = fetch_file("model.safetensors", dir), fetch_file("vocab.txt", dir)
        write_vectors(joinpath(OUT, "vectors.bin"), model)
        cp(vocab, joinpath(OUT, "vocab.txt"); force=true)
    end
    println("wrote $OUT ($(filesize(joinpath(OUT, "vectors.bin")) ÷ 2^20) MiB)")
end

abspath(PROGRAM_FILE) == (@__FILE__) && main()
