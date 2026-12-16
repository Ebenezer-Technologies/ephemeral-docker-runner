#!/bin/bash
# Pool supervisor for the ArkNexus ephemeral GitHub Actions runners.
#
# Each slot owns one ephemeral Docker worker. When the worker finishes its single
# job the container dies; this supervisor immediately starts a fresh one so the
# repository always has a runner listening.
set -uo pipefail

SCRIPT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

POOL_SIZE="${POOL_SIZE:-2}"
POOL_LOG_DIR="${POOL_LOG_DIR:-$HOME/.arknexus-worker-logs}"
RESPAWN_DELAY="${RESPAWN_DELAY:-3}"
MAX_RESPAWN_DELAY="${MAX_RESPAWN_DELAY:-60}"
export WORKER_CPUS="${WORKER_CPUS:-6.0}"
export WORKER_MEM="${WORKER_MEM:-9g}"

mkdir -p "$POOL_LOG_DIR"

log() { printf '[%s] [pool] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

children=()
stopping=0

slot_loop() {
  local slot="$1"
  local delay="$RESPAWN_DELAY"
  local log_file="$POOL_LOG_DIR/worker-$slot.log"
  export CONTAINER_PREFIX="arknexus-pool-${slot}-"

  while [ "$stopping" -eq 0 ]; do
    log "slot $slot: starting worker (log: $log_file)"
    "$SCRIPT_DIR/run-worker.sh" >>"$log_file" 2>&1
    local rc=$?

    if [ "$stopping" -ne 0 ]; then
      break
    fi

    if [ "$rc" -eq 0 ]; then
      delay="$RESPAWN_DELAY"
      log "slot $slot: worker completed its job cleanly, respawning in ${delay}s"
    else
      log "slot $slot: worker exited rc=$rc, respawning in ${delay}s"
      delay=$(( delay * 2 ))
      [ "$delay" -gt "$MAX_RESPAWN_DELAY" ] && delay="$MAX_RESPAWN_DELAY"
    fi
    sleep "$delay"
  done
  log "slot $slot: loop stopped"
}

cleanup() {
  stopping=1
  log "shutdown requested: stopping ${#children[@]} worker slot(s)"
  for pid in "${children[@]}"; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  # run-worker.sh runs `docker run` in the foreground, so killing it removes the
  # container; this sweep only catches anything that survived that.
  docker ps -q --filter "name=arknexus-pool-" 2>/dev/null | xargs -r docker stop >/dev/null 2>&1 || true
  wait 2>/dev/null || true
  log "stopped"
  exit 0
}

trap cleanup TERM INT

if [ ! -f "$HOME/.arknexus-runner-pat" ]; then
  log "ERROR: missing PAT file $HOME/.arknexus-runner-pat"
  exit 1
fi

log "starting pool: ${POOL_SIZE} slot(s), ${WORKER_CPUS} CPUs / ${WORKER_MEM} RAM per worker"
for slot in $(seq 1 "$POOL_SIZE"); do
  slot_loop "$slot" &
  children+=($!)
done

wait
