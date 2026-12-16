#!/bin/bash
set -e

if [ -z "${RUNNER_TOKEN:-}" ]; then
    echo "ERROR: RUNNER_TOKEN no está definido. Pasá el registration token."
    exit 1
fi

# The registration token is only needed by config.sh. Drop it from the exported
# environment before anything else starts: every process launched from here on
# (dockerd, containerd, the runner and therefore every job step) inherits the
# environment. A registration token stays valid for an hour and can register more
# runners, so a job must never see it. The e2e guard also refuses to start when
# any *TOKEN* variable is inherited.
reg_token="$RUNNER_TOKEN"
unset RUNNER_TOKEN

GITHUB_URL="${GITHUB_URL:-https://github.com/Logic-Driven/ArkNexus-Middleware}"
RUNNER_NAME="${RUNNER_NAME:-ephemeral-docker-$(cat /proc/sys/kernel/random/uuid | cut -c1-8)}"
RUNNER_LABELS="${RUNNER_LABELS:-self-hosted,Linux,X64,server-ebenezer-linux,docker}"
RUNNER_ROOT="${RUNNER_ROOT:-/actions-runner}"
WORKER_DOCKER_MODE="${WORKER_DOCKER_MODE:-host-socket}"

# dockerd needs root, so in dind mode the container runs as root and the GitHub
# runner would otherwise refuse with "Must not run with sudo". The worker is an
# ephemeral, single-job container, so running the runner as root is acceptable
# here -- and it is the standard arrangement for docker-in-docker runners.
export RUNNER_ALLOW_RUNASROOT=1

# ---------------------------------------------------------------------------
# Docker daemon
# ---------------------------------------------------------------------------
# dind: the worker owns a private daemon. Host ports (1433 and friends) live in
#       this container's own network namespace, so any number of workers can run
#       the same service port simultaneously. Bind-mount paths handed to that
#       daemon also resolve inside this filesystem, so host/container path
#       identity stops mattering.
# host-socket: legacy single-worker mode using the host daemon.
if [ "$WORKER_DOCKER_MODE" = "dind" ]; then
    echo "==> Iniciando daemon Docker privado (dind)"
    mkdir -p /var/lib/docker /var/run
    dockerd \
        --host=unix:///var/run/docker.sock \
        --data-root=/var/lib/docker \
        --iptables=true \
        --log-level=warn \
        >/var/log/dockerd.log 2>&1 &
    dockerd_pid=$!

    ready=0
    for _ in $(seq 1 60); do
        if docker info >/dev/null 2>&1; then ready=1; break; fi
        if ! kill -0 "$dockerd_pid" 2>/dev/null; then break; fi
        sleep 1
    done
    if [ "$ready" -ne 1 ]; then
        echo "ERROR: el daemon Docker interno no arrancó." >&2
        tail -n 40 /var/log/dockerd.log >&2 || true
        exit 1
    fi
    echo "==> dockerd listo (storage: $(docker info --format '{{.Driver}}'))"

    # The daemon storage persists per slot so image caches survive between jobs.
    # Anything else from a previous job also survives -- including containers that
    # still reference e2e images, which makes the job's own `docker image rm` fail
    # with "image is being used by stopped container" and marks the gate failed.
    # Nothing can be running yet, so dropping stopped containers is safe.
    docker container prune -f >/dev/null 2>&1 || true
fi

# ---------------------------------------------------------------------------
# Runner tree
# ---------------------------------------------------------------------------
mkdir -p "$RUNNER_ROOT"
if [ ! -x "$RUNNER_ROOT/bin/Runner.Listener" ]; then
    cp -a /opt/actions-runner/. "$RUNNER_ROOT"/
fi

# The tree is reused across workers so the tool cache stays warm, which means the
# previous worker's registration survives too. Every worker is a new ephemeral
# registration, so the stale config must go or config.sh refuses with
# "Cannot configure the runner because it is already configured".
rm -f "$RUNNER_ROOT/.runner" \
      "$RUNNER_ROOT/.runner_migrated" \
      "$RUNNER_ROOT/.credentials" \
      "$RUNNER_ROOT/.credentials_rsaparams" \
      "$RUNNER_ROOT/.credentials_migrated" \
      "$RUNNER_ROOT/.service" \
      "$RUNNER_ROOT/.path" 2>/dev/null || true

# Keep the tool cache warm across jobs (GitHub's cache restore records absolute
# paths under _tool, so wiping it makes every cached tool unresolvable). Clear
# everything else so each job still starts from a clean checkout and /tmp.
clear_work() {
    if [ -d "$RUNNER_ROOT/_work" ]; then
        find "$RUNNER_ROOT/_work" -mindepth 1 -maxdepth 1 ! -name _tool -exec rm -rf {} + 2>/dev/null || true
    fi
}
clear_work

cleanup() {
    clear_work
    if [ "$WORKER_DOCKER_MODE" = "dind" ] && [ -n "${dockerd_pid:-}" ]; then
        kill "$dockerd_pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT

cd "$RUNNER_ROOT"

echo "==> Registrando runner efímero '$RUNNER_NAME' en $GITHUB_URL..."
echo "==> Runner root: $RUNNER_ROOT"
echo "==> Modo Docker: $WORKER_DOCKER_MODE"

./config.sh \
    --url "$GITHUB_URL" \
    --token "$reg_token" \
    --name "$RUNNER_NAME" \
    --labels "$RUNNER_LABELS" \
    --work "_work" \
    --ephemeral \
    --unattended \
    --replace

unset reg_token

echo "==> Runner configurado con éxito. Esperando job..."
# Note: exec replaces this shell, so the EXIT trap above does not fire after the
# job; the next worker's clear_work and `docker run --rm` cover that cleanup.
exec ./run.sh
