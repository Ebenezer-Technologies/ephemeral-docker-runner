# ArkNexus ephemeral GitHub Actions workers

Self-hosted runners that live exactly as long as one CI job. Each worker is a
disposable Docker container, so `/tmp`, build caches, and stray processes die
with it. This removes the overlap lock fights (`/tmp/arknexus-middleware-tests.lock`)
and the orphaned `dotnet` trees the persistent runner used to accumulate.

## Components

| File | Purpose |
| --- | --- |
| `Dockerfile` | Ubuntu 26.04 (same release as the host runner) + .NET 8 SDK + Node.js 22 + Docker CLI with buildx and compose + the GitHub runner. |
| `entrypoint.sh` | Registers the runner with `--ephemeral`, drops the registration token from the environment, and starts it. |
| `run-worker.sh` | Fetches a one-hour registration token from the GitHub API, then runs one worker container. |
| `run-pool.sh` | Supervisor: keeps N slots alive, respawning a fresh worker as each one finishes its job. |
| `arknexus-worker-pool.service` | systemd unit that runs the pool. |

## Credential

The long-lived credential lives at `~/.arknexus-runner-pat` (mode `600`). It is a
PAT with permission to mint registration tokens. It never enters a container:
only the registration token does.

A registration token is **not** single-use: it stays valid for one hour and can
register any number of runners on the repository during that time. So a job must
never be able to read it. `entrypoint.sh` copies `RUNNER_TOKEN` into a shell
variable and unsets it on its first lines, before `dockerd`, `config.sh` or the
runner start, so none of those processes (and therefore no job step) inherits it.
This also keeps the e2e lifecycle guard (`tools/test/lib/e2e_lifecycle.sh`) from
refusing to start with `inherited override refused: RUNNER_TOKEN`.

The token is still visible in `docker inspect` on the host, which only users
with Docker access (root-equivalent) can run.

## Install as a systemd service

The system service (not the per-user one) is used because `systemd --user` is
unstable on this host. Everything is wrapped in one script:

```bash
sudo /home/dev/work/ebenezer/Arnexus/ephemeral-docker-runner/install-service.sh
```

The script stops any manually launched pool first, verifies the unit, the scripts,
the PAT and the image, installs the unit, enables and restarts it, then prints the
local containers and the GitHub runner inventory.

Other modes:

```bash
sudo ./install-service.sh --status      # estado del servicio + runners
sudo ./install-service.sh --uninstall   # desinstalar
```

Manual equivalent, if you ever need it:

```bash
sudo cp arknexus-worker-pool.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now arknexus-worker-pool.service
```

## Operate

```bash
systemctl status arknexus-worker-pool.service
journalctl -u arknexus-worker-pool.service -f
```

Per-slot worker output is appended to `~/.arknexus-worker-logs/worker-<slot>.log`.

Live runner inventory:

```bash
PAT=$(tr -d ' \r\n' < ~/.arknexus-runner-pat)
curl -s -H "Authorization: Bearer $PAT" \
  https://api.github.com/repos/Logic-Driven/ArkNexus-Middleware/actions/runners \
  | jq -r '.runners[] | "\(.name)\t\(.status)\tbusy=\(.busy)"'
```

## Tuning

Override with `Environment=` lines in the unit, or inline:

| Variable | Default | Meaning |
| --- | --- | --- |
| `POOL_SIZE` | `2` | Concurrent workers. Safe in `dind` mode. |
| `WORKER_DOCKER_MODE` | `dind` | `dind` (private daemon) or `host-socket` (legacy, no concurrency). |
| `WORKER_CPUS` | `6.0` | CPU cap per worker. |
| `WORKER_MEM` | `9g` | Memory cap per worker. |
| `RUNNER_LABELS` | `self-hosted,Linux,X64,server-ebenezer-linux,docker` | Must include every label the workflows request. |
| `RESPAWN_DELAY` | `3` | Base backoff after a worker exits non-zero. |

## Stale test-container sweep

A cancelled or killed job never runs its own `always()` cleanup, so the service
containers it created survive and keep holding host ports. One leftover alone is
enough to break the next run:

```
Bind for 127.0.0.1:1433 failed: port is already allocated
```

`run-worker.sh` therefore removes any container carrying a CI ownership label
(`arknexus.test.owner`) before starting a new worker. That is safe because the
pool runs one worker at a time, so such a container can only be a leftover.
Disable with `SWEEP_STALE_TEST_CONTAINERS=0`.

## Why POOL_SIZE can be 2 (Docker-in-Docker)

The workflows publish a fixed host port for their service containers:

```yaml
services:
  mssql:
    ports: ["127.0.0.1:1433:1433"]
```

With the workers sharing one Docker daemon, that binding is global: the second
job dies in ~20s with

```
Bind for 127.0.0.1:1433 failed: port is already allocated
```

So each worker now runs **its own Docker daemon** (`WORKER_DOCKER_MODE=dind`).
Host ports live in the worker's own network namespace, so N workers can bind
`127.0.0.1:1433` at the same time. Verified: two workers published
`0.0.0.0:1433->1433/tcp` simultaneously while the host itself stayed free.

Side benefits of the same change:

- Bind-mount paths a job passes to its daemon resolve inside the worker's own
  filesystem, so the host/container path had to be identical before and no longer does.
- Every worker's work root is simply `/actions-runner`, which is the path compiled
  into the test assemblies (`DirectoryNotFoundException` failures otherwise).
- Nothing a job creates survives on the host: it dies with the container.

Costs:

- The worker container needs `--privileged` to run dockerd.
- Each slot has its own image store under `~/.arknexus-dind/slot-<n>`, so the first
  job on a slot re-pulls images (mssql, Playwright, ...). Later jobs reuse them.

## Modes

| `WORKER_DOCKER_MODE` | Behaviour |
| --- | --- |
| `dind` (default) | Private daemon per worker. Concurrent workers are safe. |
| `host-socket` | Shared host daemon. Requires an identical host/container work path and **cannot** run concurrently. |

## Why the work root is `/actions-runner`

Compiled test assemblies embed the build-time absolute path
(`/actions-runner/_work/ArkNexus-Middleware/...`). Running from a different path
produced 1266 `DirectoryNotFoundException` failures in `backend-integration`.
With `dind` the path is private per worker, so every worker can use it.

## Rebuild the image

`entrypoint.sh` is bind-mounted into each worker, so changes to it apply on the
next respawn without a rebuild. Changes to the `Dockerfile` need one.

The build copies the runner release tarball from this directory. It is not
versioned (see `.gitignore`); download it first if it is missing:

```bash
curl -fsSLO https://github.com/actions/runner/releases/download/v2.338.0/actions-runner-linux-x64-2.338.0.tar.gz
```

Then:

```bash
docker tag arknexus-ephemeral-runner:latest arknexus-ephemeral-runner:previous
docker build -t arknexus-ephemeral-runner:latest .
```

Roll back with `docker tag arknexus-ephemeral-runner:previous arknexus-ephemeral-runner:latest`.

Before promoting a new image or entrypoint, run:

```bash
IMG=arknexus-ephemeral-runner:latest tests/entrypoint-token.sh
```

It checks, against a stub runner tree, that the registration token reaches
`config.sh` and no other process (in both Docker modes), the missing-token error,
and that the image has Ubuntu 26.04, node, dotnet, buildx and compose.

## Uninstall

```bash
sudo systemctl disable --now arknexus-worker-pool.service
sudo rm /etc/systemd/system/arknexus-worker-pool.service
sudo systemctl daemon-reload
```

## Known constraint

In `dind` mode the worker runs `--privileged` because it hosts its own Docker
daemon. Treat workers as trusted CI infrastructure and keep the registration
token PAT scoped to runners only.

## Legacy: identical host/container paths (`host-socket` mode only)

Only relevant when `WORKER_DOCKER_MODE=host-socket`. In that mode the worker mounts
`/var/run/docker.sock`, so every `docker run --mount src=...` a job issues is
resolved by the **host** daemon and the path must exist identically on both sides.
Running the runner at a container-only path produced:

```
invalid mount config for type "bind": bind source path does not exist:
  /actions-runner/_work/_temp/...
```

which surfaced as a zero-byte `logs/sql.log` plus
`{"outcome":"failed","service":"sql"}` in `stages.jsonl`.

`dind` removes the requirement entirely, because the daemon the job talks to lives
inside the same filesystem.
