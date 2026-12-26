# Ingest image for perf.julialang.org: the fetchers, the export and the site's
# static files. Built by .github/workflows/deploy.yml for linux/arm64 and run
# on the host by the ci-timing-ingest timer (infra/terraform/files).

# The site's scripts, minified for the browser with source maps beside them.
# Only whitespace and syntax: the pages' onclick attributes call the scripts'
# top-level functions by name, so no name is shortened. Run on the build
# machine's own platform, since the output is the same for every one.
FROM --platform=$BUILDPLATFORM node:26-slim AS scripts
RUN npm install --global esbuild@0.28.2
COPY assets/*.js /src/
RUN cd /src && for f in *.js; do \
      esbuild "$f" --minify-whitespace --minify-syntax --charset=utf8 --sourcemap --log-level=warning --outfile="/out/$f" || exit 1; \
    done

# Pinned to the patch Manifest.toml was resolved with. Dependabot proposes
# the bump; re-resolve the Manifest under the new version with it
FROM julia:1.13.5

RUN apt-get update \
 && apt-get install -y --no-install-recommends git ca-certificates python3 python3-venv \
 && rm -rf /var/lib/apt/lists/*

# Fixed unprivileged identity, matching the host's data directory ownership
ARG RUNTIME_UID=10001
ARG RUNTIME_GID=10001
RUN groupadd -g ${RUNTIME_GID} ci-timing && useradd -m -u ${RUNTIME_UID} -g ${RUNTIME_GID} ci-timing

# The trailing colon keeps the bundled depot (precompiled stdlibs) on the path.
# The package images are compiled here for the host's CPU (Graviton2 is
# neoverse-n1) with a generic fallback: the build runner is a newer Neoverse,
# and an image compiled for it is rejected on the host, which then
# recompiled every package on every run.
ENV JULIA_DEPOT_PATH=/depot: \
    JULIA_PROJECT=/app \
    JULIA_NUM_THREADS=2 \
    JULIA_CPU_TARGET="generic;neoverse-n1,clone_all"

WORKDIR /app
# Dependencies first, so source-only changes reuse the instantiated layer;
# the tracked Manifest pins every package version, so an image build never
# resolves anew
COPY Project.toml Manifest.toml ./
RUN julia -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()'
# Datasette serves the public read-only /db/ from this same image: the
# official datasette image has no arm64 build. After the Julia layers, so
# a Datasette bump does not rebuild them.
COPY infra/docker/requirements.txt /opt/datasette-requirements.txt
RUN python3 -m venv /opt/datasette && /opt/datasette/bin/pip install --no-cache-dir -r /opt/datasette-requirements.txt
# The package search's word embeddings, before the rest so that they are only
# downloaded again when their script changes
COPY tools/search_model.jl tools/
RUN julia tools/search_model.jl
COPY . .
COPY --from=scripts /out/ /app/assets/
# Precompile the API package (its workload renders every route over the
# fixture database, so a new server has nothing left to compile), then hand
# everything to the runtime user (Julia writes logs under the depot)
RUN julia -e 'using CITiming' && chown -R ci-timing:ci-timing /depot /app

USER ci-timing
ENTRYPOINT ["/app/infra/docker/entrypoint.sh"]
CMD ["ingest"]
