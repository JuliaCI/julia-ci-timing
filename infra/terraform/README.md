# AWS deployment

One EC2 host for perf.julialang.org, in the shape of
[JuliaCI/julia-perf's](https://github.com/JuliaCI/julia-perf/tree/master/infra/terraform)
deployment. Background and the staged plan: [docs/database-migration.md](../../docs/database-migration.md).

What the stack creates: a dedicated VPC with one public subnet, a `t4g.medium`
(Graviton) instance with an Elastic IP and a security group exposing only 80
and 443, a separate encrypted gp3 data volume mounted at `/var/lib/ci-timing`
that outlives the instance (`prevent_destroy`), an IAM instance role (Session
Manager, ECR pull, S3 backups, the token parameter), an ECR repository for the
ingest image, a private encrypted S3 bucket for backups (versioned, archives
expire after 30 days), and GitHub's OIDC provider plus a role that lets
`.github/workflows/deploy.yml` push images and run the deploy on the host.
The Buildkite token's SSM SecureString parameter is created outside Terraform
so its value never reaches the state file.

On the host (all from cloud-init, files under `files/`):

- `ci-timing-caddy`: Caddy serving the static site from `/var/lib/ci-timing/site`,
  the rendered data files from `/var/lib/ci-timing/export` at `/data/`,
  `/healthz`, and proxying `/db/` to Datasette. HTTPS is automatic once
  `site_hostname` is set and pointed at the Elastic IP. The host builds its
  own Caddy image with the rate limit plugin (`ci-timing-build-caddy`), once
  per version of `caddy.Dockerfile`; it limits `/db/` and `/api/` per client.
- `ci-timing-datasette`: public read-only SQL over the database, run from the
  ingest image. Its `ExecStartPre` restores the database, export and Caddy's
  certificates from the latest S3 backup on a fresh host.
- `ci-timing-api@<port>`: the site's API (`db/serve.jl`) from the same image,
  proxied at `/api/`; the browser reads the database through it with a time
  window. The `/data/` files are for scripts. One instance runs at a time, on
  one of the two ports Caddy lists; a deploy starts the new image's server on
  the other port and switches once it answers `/api/ready`.
- `ci-timing-ingest.timer`: every half hour, runs the image (`fetch_*.jl`,
  then `db/export.jl`) against `/var/lib/ci-timing/ci-timing.sqlite`.
  `ci-timing-ingest-fast.timer` runs `fetch_timing.jl`, `fetch_agents.jl` and
  `fetch_github.jl` in between, so those change every 5 minutes. Both take the
  same lock, so runs never overlap. The
  "Ingest now" workflow (`.github/workflows/ingest.yml`) starts one by hand
  over SSM and waits for it (`gh workflow run ingest.yml`).
- `ci-timing-backup.timer`: weekly, `ci-timing-backup` uploads
  `runtime/latest.tar.gz` and publishes `/data/ci-timing.sqlite.gz`. A fresh
  data volume restores from it, so run it by hand before replacing the host.
- `ci-timing-archive.timer`: weekly dated copy of the latest backup.
- `ci-timing-memlog.timer`: every minute, logs available memory and each
  container's process memory to the journal (`journalctl -u ci-timing-memlog`,
  `-b -1` for the boot before a lock-up).
- `ci-timing-deploy <image@sha256:...>`: what the workflow runs over SSM: pull,
  refresh the site directory, restart Datasette, start the new API beside the
  old one and stop the old one once the new one is warm, start one ingest.

## Operating

Everything here runs as the `ci-timing` AWS profile (the `ci-timing-deployer`
role, which carries an explicit Deny on every julia-perf resource); log in
first with `aws sso login --sso-session julialang`.

```sh
export AWS_PROFILE=ci-timing
terraform init
terraform plan
terraform apply
```

First bring-up, in order: apply, upload a seed backup (a tar.gz holding
`ci-timing.sqlite` and an `export/` directory; the bucket's `runtime/` and
weekly archives are what a new data volume restores) to
`s3://<backup bucket>/runtime/latest.tar.gz`, create the Buildkite token
parameter
(`aws ssm put-parameter --name /ci-timing/buildkite-api-token --type SecureString --overwrite --value ...`),
and the same for `/ci-timing/github-token`, a GitHub token without any permission
(optional: without it the package search keeps the READMEs it has),
set the repository variable `CI_TIMING_DEPLOY_ROLE_ARN` to the
`github_deploy_role_arn` output, and run the deploy workflow.

A change to anything cloud-init places on the host replaces the instance
(`user_data_replace_on_change`). A script or unit under `files/` can also be
put in place by hand over SSM to avoid that (write the file, `systemctl
daemon-reload`, restart what reads it; the Caddyfile is bind-mounted into the
Caddy container, so overwrite it in place rather than replacing the file, then
`docker exec ci-timing-caddy caddy reload --config /etc/caddy/Caddyfile
--adapter caddyfile`); the next `terraform apply` then replaces the instance
with the same files. The data volume is stopped, detached and
attached to the new host, which pulls the recorded image and carries on with
the same database; a backup first (`aws ssm send-command ...
--parameters 'commands=["/usr/local/bin/ci-timing-backup"]'`) is still cheap
insurance. Only a brand-new volume restores from S3.

A one-off fetcher run (a backfill) runs the image the way the ingest does,
under the ingest lock so the timer waits for it, in the background:

```sh
aws ssm send-command --instance-ids <instance_id> --document-name AWS-RunShellScript \
  --parameters 'commands=["set -a; . /etc/ci-timing.host.env; set +a; nohup flock /var/lock/ci-timing-ingest.lock docker run --rm --user $CI_TIMING_RUNTIME_UID:$CI_TIMING_RUNTIME_GID --env CI_TIMING_DB=/data/$CI_TIMING_DB_FILENAME --mount type=bind,src=$CI_TIMING_DATA_DIR,dst=/data $CI_TIMING_IMAGE_REF julia /app/fetch_pkgeval.jl --backfill-packages 365 > /var/log/ci-timing-backfill.log 2>&1 &"]'
```

(`fetch_benchmarks.jl --backfill-stats` re-parses every report's tarball;
both were run once on 2026-09-21.)

Shell on the host: `aws ssm start-session --target <instance_id>`. Logs:
`journalctl -u ci-timing-ingest`, `-u ci-timing-datasette`, `-u ci-timing-api`,
`-u ci-timing-caddy`. Caddy's access log is `/var/lib/caddy/data/access.log`.

State is local (`terraform.tfstate`, ignored by git). Losing it means
re-importing the resources; the data lives in the backup bucket.

## History

The data volume and the `removed` block for the Buildkite token parameter
came in one apply (2026-09). It replaced the instance, and the new, empty
volume restored from the latest backup. Terraform now forgets the token
parameter without deleting it, but `terraform.tfstate.backup` and any
`terraform.tfstate.*.backup` from before that apply still hold the decrypted
token: delete them.
