# Julia Performance Tracking

Dashboard for Julia language performance: daily Nanosoldier benchmark reports,
[CI build/test timing](https://buildkite.com/julialang/julia-ci), TTFX, runtime benchmarks, distribution size,
sysimage build time, the manual's build, PkgEval and package-server downloads. The Overview tab sums up every source, the Commit tab gathers
everything recorded for one commit or PR (`/commit?c=<sha or PR number>`), the Package tab the same for one package
(`/package/<Name>`), and the other tabs go deep.

**Live:** <https://perf.julialang.org/>

Short paths open a tab directly and forward any other query parameters:
[/overview](https://perf.julialang.org/overview),
[/commit](https://perf.julialang.org/commit), [/package](https://perf.julialang.org/package),
[/diff](https://perf.julialang.org/diff), [/history](https://perf.julialang.org/history),
[/timing](https://perf.julialang.org/timing),
[/workers](https://perf.julialang.org/workers), [/ttfx](https://perf.julialang.org/ttfx),
[/runtime](https://perf.julialang.org/runtime),
[/sizes](https://perf.julialang.org/sizes), [/build-stages](https://perf.julialang.org/build-stages),
[/coverage](https://perf.julialang.org/coverage),
[/downloads](https://perf.julialang.org/downloads), [/pkgeval](https://perf.julialang.org/pkgeval),
[/activity](https://perf.julialang.org/activity).
Each is a small redirect page under a directory of that name; the `?tab=` URLs
they resolve to keep working as before. A few also take what they show in the path:
`/commit/<SHA or PR number>`, and `/package/<Name>`, `/pkgeval/<Name>` and
`/downloads/<Name>` for one package.

Packages can show their PkgEval state on Julia master (passing, failing, flaky or skipped)
with a README badge. A package's page on the PkgEval tab shows it, with its markdown to copy:

```markdown
[![PkgEval](https://perf.julialang.org/badges/pkgeval/Example.svg)](https://perf.julialang.org/?tab=eco-pkgeval&pkg=Example)
```

A second badge gives a package's user downloads over the last 30 days (package server
requests from users, not CI). The Package page shows both, each with its markdown:

```markdown
[![Downloads](https://perf.julialang.org/badges/downloads/Example.svg)](https://perf.julialang.org/?tab=package&p=Example)
```

## How it works

One EC2 host (`infra/terraform/`, see its README) runs everything from one
container image (`Dockerfile`):

- Eleven fetchers write a SQLite database every half hour, and the CI timing,
  agent and GitHub ones every 5 minutes (`db/schema.sql`):
  - `fetch_timing.jl`: Buildkite job timings (`julia-ci`, plus the legacy
    `julia-master` and `julia-master-scheduled` pipelines, which stopped
    receiving builds in July 2026)
  - `fetch_benchmarks.jl`: Nanosoldier benchmark history, every estimate of
    every benchmark and Nanosoldier's own verdicts
  - `fetch_pkgeval.jl`: PkgEval reports, with every package's outcome
  - `fetch_ttfx.jl`: TTFX results (package precompile, load and run times of the
    [Julia-TTFX-Snippets](https://github.com/tecosaur/Julia-TTFX-Snippets) tasks,
    the load and run times also from repeats with the GC disabled, the
    invalidations of each task script, and from the job's trace logs the methods
    compiled again after an invalidation)
    from the `TTFX` job on every `julia-ci` master build, and from the weekly
    `TTFX release` job that measures the newest stable release as a reference, see
    [julia-buildkite/utilities/ttfx](https://github.com/JuliaCI/julia-buildkite/tree/main/utilities/ttfx)
  - `fetch_runtime.jl`: the runtime benchmarks
    ([julia-ci-benchmarks](https://github.com/JuliaCI/julia-ci-benchmarks): cycles, wall time
    and instructions of about 110 benchmarks of codegen, the runtime, the GC and the
    compiler) from the `Runtime benchmarks` job on every `julia-ci` master build, and the
    latest comparison of each open pull request from its `julia-pr` job
    (the run page, `/runtime-run?pipeline=...&build=...&job=...`, which the job links at its
    end, reads any one job's artifacts from Buildkite when first opened instead:
    `src/runtime_run.jl`, through the API, which needs the token for that)
  - `fetch_sizes.jl`: the size of the binary distribution (`tools/measure_sizes.jl`)
    of every `julia-ci` master build, from the tarball in the nightlies bucket, and of
    the latest `julia-pr` build of every open pull request, from its build job's
    artifact (the token needs `read_artifacts`). `db/import_sizes.jl` imported the
    history before that from manyjulias builds
  - `fetch_sysimage.jl`: how long the build job of every `julia-ci` master build
    spends making the system image, stage by stage (compiling the compiler, Base, the
    stdlibs, the precompile statements, emitting each image), parsed from the job's
    log; the jobs come from `fetch_timing.jl`'s rows and the logs need no token
  - `fetch_docs.jl`: what the `doctest` and `pdf_docs_build` jobs of every `julia-ci`
    master build print about the manual: the public docstrings missing from it, the
    time of each Documenter stage, and the sizes of the search index, the largest pages
    and the uploaded HTML and PDF, from their logs like `fetch_sysimage.jl`
  - `fetch_readmes.jl`: the registered packages and their READMEs, indexed for the
    package search; READMEs need `GITHUB_TOKEN`
  - `fetch_packages.jl`: package-server download rollups, per package too,
    with names from the General registry
  - `fetch_agents.jl`: a snapshot of the connected Buildkite agents on every
    run, and the queue and run times of every julia-pr and julia-ci job for the
    queue backlog (the token needs the `read_agents` and `read_builds` scopes)
  - `fetch_github.jl`: every issue, pull request and master commit of
    JuliaLang/julia, for the Activity tab. The first run imports the history from
    the assets of the `github-seed-v2` release and catches up from there, so no token
    is needed
- `db/serve.jl` runs the site's API (`/api/`, the `CITiming` package in
  `src/`): the shapes in `db/Render.jl`, served with a time window so the
  browser loads what it shows. The package is precompiled with every route
  rendered over `db/precompile_fixture.sql`, a sample of a real database
  that `db/make_fixture.jl` regenerates when the schema changes.
- `db/export.jl` renders the same shapes to files after every run, published
  at `/data/` for scripts; `analysis/fetch_data.jl` downloads them.
- Datasette serves the database read-only at `/db/`, and `/data/ci-timing.sqlite.gz`
  is a snapshot of the whole thing.

To use the data yourself, [`docs/querying.md`](docs/querying.md) covers the API
(`/api/` lists its routes), SQL, the snapshot and the extracts, with example queries;
[`/llms.txt`](https://perf.julialang.org/llms.txt) is the short version for agents.

Pushing to `main` builds the image and deploys it (`.github/workflows/deploy.yml`);
`health.yml` checks the host once a day. The plan and its history:
`docs/database-migration.md`.

To run the site locally, download the snapshot and serve it:

```sh
curl -O https://perf.julialang.org/data/ci-timing.sqlite.gz && gunzip ci-timing.sqlite.gz
julia --project db/serve.jl --db ci-timing.sqlite --site .
```

## Related

The "Benchmarks" tab embeds [julia-perf](https://github.com/JuliaCI/julia-perf),
a fork of [rust-lang/rustc-perf](https://github.com/rust-lang/rustc-perf)
adapted for Julia. Thanks to the Rust team for their work on that project.

## Analytics

The site counts visits with Google Analytics, one page view per tab shown
(`/overview`, `/timing`, ...). Filters and selections, which live in the query
string, are never sent. Nothing is loaded when the browser sends Do Not Track
or Global Privacy Control, or on a local checkout.

## License

MIT, see [LICENSE](LICENSE).
