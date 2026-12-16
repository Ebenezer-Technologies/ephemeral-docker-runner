#!/bin/bash
set -euo pipefail

PAT_FILE="$HOME/.arknexus-runner-pat"
PAT=""

# 1. Determinar el PAT o Token pasado por parámetro o archivo
if [ -n "${1:-}" ]; then
  ARG_TOKEN="$1"
  if [[ "$ARG_TOKEN" =~ ^ghp_|^github_pat_ ]]; then
    PAT="$ARG_TOKEN"
  else
    REG_TOKEN="$ARG_TOKEN"
  fi
elif [ -f "$PAT_FILE" ]; then
  PAT="$(tr -d ' \r\n' < "$PAT_FILE")"
fi

# 2. Si tenemos PAT, solicitar automáticamente un Registration Token fresco a la API
if [ -n "$PAT" ]; then
  echo "==> Solicitando registration token efímero a GitHub API (repos/Logic-Driven/ArkNexus-Middleware)..."
  API_RESP=$(curl -s -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer $PAT" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    https://api.github.com/repos/Logic-Driven/ArkNexus-Middleware/actions/runners/registration-token)

  REG_TOKEN=$(echo "$API_RESP" | jq -r '.token // empty')
  EXPIRES=$(echo "$API_RESP" | jq -r '.expires_at // empty')

  if [ -z "$REG_TOKEN" ] || [ "$REG_TOKEN" = "null" ]; then
    echo "ERROR: Falló la obtención del registration token desde la API de GitHub:"
    echo "$API_RESP"
    exit 1
  fi
  echo "==> Token efímero obtenido con éxito. Vence en: $EXPIRES"
elif [ -z "${REG_TOKEN:-}" ]; then
  echo "ERROR: No se encontró ningún token."
  echo "Guardá el PAT en $PAT_FILE o pasalo como argumento: $0 <TOKEN>"
  exit 1
fi

# 3. Lanzar el contenedor Docker aislado
DOCKER_GID="$(getent group docker | cut -d: -f3)"
WORKER_ID="$(head -c 4 /dev/urandom | xxd -p)"
CONTAINER_PREFIX="${CONTAINER_PREFIX:-arknexus-worker-}"
CONTAINER_NAME="${CONTAINER_PREFIX}${WORKER_ID}"
WORKER_CPUS="${WORKER_CPUS:-6.0}"
WORKER_MEM="${WORKER_MEM:-8g}"

# A job's own `docker run --mount src=...` calls are resolved by the daemon the
# job talks to, so the work tree path must be stable per worker.
SCRIPT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# Stable per-slot identity: the private Docker storage and the work tree must not
# change between respawns of the same slot, or cached tools stop resolving.
RUNNER_KEY="${CONTAINER_NAME}"
case "$CONTAINER_PREFIX" in
  arknexus-pool-*-) RUNNER_KEY="slot-${CONTAINER_PREFIX#arknexus-pool-}"; RUNNER_KEY="${RUNNER_KEY%-}" ;;
esac

# Two isolation modes:
#
#   dind (default)  each worker owns a private Docker daemon. Host ports live in
#                   that worker's own network namespace, so N workers can bind
#                   127.0.0.1:1433 at the same time. Bind-mount paths handed to
#                   that daemon resolve inside the worker's own filesystem, so the
#                   work root can simply be /actions-runner everywhere -- which is
#                   also the path compiled into the test assemblies.
#   host-socket     legacy: shares the host daemon, requires a host path identical
#                   to the container path, and cannot run concurrently.
WORKER_DOCKER_MODE="${WORKER_DOCKER_MODE:-dind}"

if [ "$WORKER_DOCKER_MODE" = "dind" ]; then
  RUNNER_ROOT="/actions-runner"
  DIND_ROOT="${DIND_ROOT:-$HOME/.arknexus-dind}/${RUNNER_KEY}"
  mkdir -p "$DIND_ROOT"
  echo "=========================================================="
  echo "Iniciando worker efímero: ${CONTAINER_NAME}"
  echo "Modo Docker: dind (daemon privado por worker)"
  echo "Recursos: ${WORKER_CPUS} CPUs, ${WORKER_MEM} RAM"
  echo "Runner root: ${RUNNER_ROOT} (efímero, privado)"
  echo "Storage Docker: ${DIND_ROOT}"
  echo "=========================================================="

  exec docker run --rm \
    --privileged \
    --name "${CONTAINER_NAME}" \
    --cpus="${WORKER_CPUS}" \
    --memory="${WORKER_MEM}" \
    -v "${DIND_ROOT}:/var/lib/docker" \
    -v "${SCRIPT_DIR}/entrypoint.sh:/entrypoint.sh:ro" \
    -e WORKER_DOCKER_MODE=dind \
    -e RUNNER_ROOT="${RUNNER_ROOT}" \
    -e GITHUB_URL="https://github.com/Logic-Driven/ArkNexus-Middleware" \
    -e RUNNER_NAME="docker-ephemeral-${WORKER_ID}" \
    -e RUNNER_LABELS="${RUNNER_LABELS:-self-hosted,Linux,X64,server-ebenezer-linux,docker}" \
    -e RUNNER_TOKEN="${REG_TOKEN}" \
    arknexus-ephemeral-runner:latest
fi

# --- host-socket mode (single worker, legacy) ---
HOST_RUNNER_ROOT="${HOST_RUNNER_ROOT:-/actions-runner}"
RUNNER_ROOT="$HOST_RUNNER_ROOT"
if [ ! -d "$HOST_RUNNER_ROOT" ] || [ ! -w "$HOST_RUNNER_ROOT" ]; then
  echo "ERROR: $HOST_RUNNER_ROOT no existe o no es escribible." >&2
  echo "Creálo con:  sudo mkdir -p $HOST_RUNNER_ROOT && sudo chown $(id -u):$(id -g) $HOST_RUNNER_ROOT" >&2
  exit 1
fi
echo "=========================================================="
echo "Iniciando worker efímero en Docker: ${CONTAINER_NAME}"
echo "Modo Docker: host-socket (sin concurrencia)"
echo "Recursos asignados: ${WORKER_CPUS} CPUs, ${WORKER_MEM} RAM (aislado)"
echo "Work tree (identico host/contenedor): ${RUNNER_ROOT}"
echo "=========================================================="

# A cancelled or killed job never gets to run its own `always()` cleanup, so the
# service containers it created keep holding host ports (notably 1433).
if [ "${SWEEP_STALE_TEST_CONTAINERS:-1}" = "1" ]; then
  stale=$(docker ps -q --filter "label=arknexus.test.owner" 2>/dev/null || true)
  if [ -n "$stale" ]; then
    echo "==> Limpiando contenedores de tests huérfanos de corridas anteriores..."
    # shellcheck disable=SC2086
    docker rm -f $stale >/dev/null 2>&1 || true
  fi
fi

docker run --rm \
  --net=host \
  --name "${CONTAINER_NAME}" \
  --cpus="${WORKER_CPUS}" \
  --memory="${WORKER_MEM}" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "${HOST_RUNNER_ROOT}:${HOST_RUNNER_ROOT}" \
  -v "${SCRIPT_DIR}/entrypoint.sh:/entrypoint.sh:ro" \
  --group-add "${DOCKER_GID}" \
  -e WORKER_DOCKER_MODE=host-socket \
  -e RUNNER_ROOT="${RUNNER_ROOT}" \
  -e GITHUB_URL="https://github.com/Logic-Driven/ArkNexus-Middleware" \
  -e RUNNER_NAME="docker-ephemeral-${WORKER_ID}" \
  -e RUNNER_LABELS="${RUNNER_LABELS:-self-hosted,Linux,X64,server-ebenezer-linux,docker}" \
  -e RUNNER_TOKEN="${REG_TOKEN}" \
  arknexus-ephemeral-runner:latest

docker_rc=$?
exit "$docker_rc"
