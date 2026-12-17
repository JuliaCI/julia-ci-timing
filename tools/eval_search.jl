#!/usr/bin/env julia
# How well the package search (src/search.jl) does on queries whose good answers are known,
# for comparing weights and text preparation: the mean reciprocal rank of the first good
# answer, and how often one is in the first 10. Add a query here when one comes out wrong.
#
#   julia --project tools/eval_search.jl [--db PATH] [-v]
#
# The database needs the search's tables filled (fetch_readmes.jl). -v lists the results.

using CITiming
using CITiming: Search, Store

const CASES = [
    # Good answers whose names do not have the word
    "plotting" => ["Makie", "CairoMakie", "GLMakie"],
    "object detection" => ["ObjectDetector"],
    "visualization" => ["Makie", "CairoMakie", "Plots"],
    "optimization" => ["JuMP", "Optim", "Optimization"],
    "machine learning" => ["Flux", "MLJ", "Lux"],
    "automatic differentiation" => ["ForwardDiff", "Zygote", "Enzyme"],
    "benchmarking" => ["BenchmarkTools", "Chairmarks"],
    "statistics" => ["StatsBase", "Statistics"],
    "database" => ["SQLite", "DBInterface", "LibPQ", "DuckDB"],
    "gpu" => ["CUDA", "KernelAbstractions", "AMDGPU"],
    "profiling" => ["ProfileView", "PProf", "StatProfilerHTML", "ProfileCanvas", "ProfileSVG"],
    "find out why my code is slow" => ["ProfileView", "PProf", "BenchmarkTools", "Cthulhu", "JET", "TimerOutputs", "StatProfilerHTML"],
    "measure how long a function takes" => ["BenchmarkTools", "TimerOutputs", "Chairmarks", "TickTock"],
    "flame graph" => ["ProfileView", "FlameGraphs", "ProfileSVG", "ProfileCanvas"],
    "solve differential equations" => ["DifferentialEquations", "OrdinaryDiffEq"],
    "read a spreadsheet" => ["XLSX", "ExcelReaders", "ExcelFiles", "OdsIO", "ReadStatTables"],
    "load comma separated values" => ["CSV", "DelimitedFiles", "CSVFiles", "TextParse"],
    "make an interactive dashboard" => ["Dash", "Genie", "Stipple", "Bonito", "Pluto", "StippleUI"],
    "automatic differentiation" => ["ForwardDiff", "Zygote", "Enzyme", "ReverseDiff", "Mooncake", "DifferentiationInterface"],
    "compute gradients of my function" => ["ForwardDiff", "Zygote", "Enzyme", "ReverseDiff", "FiniteDiff", "Mooncake", "DifferentiationInterface"],
    "train a neural network" => ["Flux", "Lux", "SimpleChains", "MLJFlux"],
    "run code on an nvidia graphics card" => ["CUDA", "KernelAbstractions", "ArrayFire"],
    "bayesian inference mcmc" => ["Turing", "AdvancedHMC", "AdvancedMH", "Gen", "Mamba", "DynamicHMC"],
    "linear programming" => ["JuMP", "HiGHS", "GLPK", "Clp", "Tulip"],
    "shortest path in a network" => ["Graphs", "LightGraphs", "MetaGraphs", "OpenStreetMapX", "SimpleWeightedGraphs"],
    "draw maps with coastlines" => ["GeoMakie", "GMT", "NaturalEarth", "Cartopy", "GeoDatasets"],
    "parse json" => ["JSON", "JSON3", "LazyJSON", "SimdJSON"],
    "web server" => ["HTTP", "Genie", "Oxygen", "Mux"],
    "scrape a web page" => ["Gumbo", "Cascadia", "HTTP", "EzXML", "WebDriver"],
    "call python from julia" => ["PythonCall", "PyCall"],
    "units of measurement" => ["Unitful", "DynamicQuantities", "UnitfulAstro"],
    "type instability checker" => ["JET", "Cthulhu", "DispatchDoctor", "TypeStability"],
    "unit tests for package quality" => ["Aqua", "JET", "ExplicitImports", "ReTest", "ReTestItems", "TestItemRunner"],
    "webcam video capture" => ["VideoIO", "OpenCV"],
    "cluster data points into groups" => ["Clustering", "ParallelKMeans", "DBSCAN", "QuickShiftClustering", "GaussianMixtures"],
    "fast fourier transform" => ["FFTW", "AbstractFFTs", "NFFT", "FastTransforms", "FourierTools", "RustFFT"],
    "progress bar" => ["ProgressMeter", "Term", "ProgressLogging", "ProgressBars", "TerminalLoggers"],
    "command line argument parsing" => ["ArgParse", "Comonicon", "DocOpt", "Fire", "ArgMacros"],
    "protein structure" => ["BioStructures", "MIToS", "ProteinChains", "PDBTools", "BioStructures"],
    "medical imaging files" => ["DICOM", "NIfTI", "MedImages", "MedImage"],
    "save variables to disk" => ["JLD2", "JLD", "BSON", "HDF5", "Serialization"],
    "brain recordings eeg" => ["NeuroAnalyzer", "EDF", "EDFPlus", "PyMNE", "Unfold", "Neuroimaging"],
    "symbolic algebra" => ["Symbolics", "SymPy", "SymbolicUtils", "SymEngine", "Nemo", "AbstractAlgebra"],
    "generate documentation website" => ["Documenter", "Franklin", "DocumenterVitepress", "Publish"],
    "kalman filter" => ["LowLevelParticleFilters", "KalmanFilters", "Kalman", "StateSpaceModels", "GaussianFilters"],
    "ggplot" => ["AlgebraOfGraphics", "Gadfly", "TidierPlots"],
]

function evaluate(db; show=false, kw...)
    reciprocal, found = 0.0, 0
    for (q, good) in CASES
        ids = first.(Search.ranked(db, q; limit=10, kw...))
        names = [Store.query(db, "SELECT name FROM pkg_info WHERE id = ?", (id,))[1].name for id in ids]
        r = findfirst(in(good), names)
        reciprocal += r === nothing ? 0 : 1 / r
        found += r !== nothing
        show && println(rpad(q, 36), r === nothing ? " - " : lpad(r, 2) * " ", join(first(names, 7), " "))
    end
    return "mean reciprocal rank $(round(reciprocal / length(CASES); digits=3)), in the first 10 $(found)/$(length(CASES))"
end

function main(args)
    db = CITiming.open_readonly(Store.db_path(args))
    println("as configured: ", evaluate(db; show="-v" in args))
    for (keyword_weight, concept_weight) in ((0.8, 0.0), (0.8, 0.8), (0.9, 0.6), (0.0, 0.8)), popularity_weight in (0.0, 0.2, 0.4, 0.6)
        println("keyword $keyword_weight, concept $concept_weight, popularity $popularity_weight: ", evaluate(db; keyword_weight, concept_weight, popularity_weight))
    end
end

abspath(PROGRAM_FILE) == (@__FILE__) && main(ARGS)
