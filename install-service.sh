#!/bin/bash
# Instala (o desinstala) el pool de workers efímeros de ArkNexus como servicio systemd.
#
# Uso:
#   sudo ./install-service.sh              # instalar y arrancar
#   sudo ./install-service.sh --uninstall  # desinstalar
#   sudo ./install-service.sh --status     # solo consultar estado
set -euo pipefail

SCRIPT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
UNIT_SRC="$SCRIPT_DIR/arknexus-worker-pool.service"
UNIT_DST="/etc/systemd/system/arknexus-worker-pool.service"
SERVICE="arknexus-worker-pool.service"
RUNNER_USER="dev"
PAT_FILE="/home/$RUNNER_USER/.arknexus-runner-pat"
REPO="Logic-Driven/ArkNexus-Middleware"

ACTION="install"
case "${1:-}" in
  --uninstall) ACTION="uninstall" ;;
  --status)    ACTION="status" ;;
  "")          ACTION="install" ;;
  *)           echo "Opción desconocida: $1" >&2; exit 64 ;;
esac

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: este script necesita root." >&2
  echo "Ejecutá:  sudo $0 ${1:-}" >&2
  exit 1
fi

show_runners() {
  if [ ! -r "$PAT_FILE" ]; then
    echo "  (no puedo leer $PAT_FILE como root para consultar la API)"
    return 0
  fi
  local pat json
  pat="$(tr -d ' \r\n' < "$PAT_FILE")"
  json="$(curl -s -H "Authorization: Bearer $pat" \
       -H "Accept: application/vnd.github+json" \
       "https://api.github.com/repos/$REPO/actions/runners")"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$json" \
      | jq -r '.runners[] | "  \(.name)\t\(.status)\tbusy=\(.busy)"' 2>/dev/null \
      || echo "  (respuesta inesperada de la API)"
  else
    printf '%s' "$json" | tr ',' '\n' | grep -E '"name"|"status"|"busy"' | head -n 30
  fi
}

case "$ACTION" in
  status)
    echo "== Estado de $SERVICE =="
    systemctl status "$SERVICE" --no-pager || true
    echo
    echo "== Workers en GitHub =="
    show_runners
    ;;

  uninstall)
    echo "1/3 Deteniendo y deshabilitando $SERVICE..."
    systemctl disable --now "$SERVICE" 2>/dev/null || true
    echo "2/3 Eliminando el unit..."
    rm -f "$UNIT_DST"
    systemctl daemon-reload
    echo "3/3 Verificando..."
    if [ -f "$UNIT_DST" ]; then
      echo "ERROR: el unit sigue presente." >&2
      exit 1
    fi
    echo "OK: servicio desinstalado. La imagen y los scripts quedan en $SCRIPT_DIR"
    ;;

  install)
    echo "0/5 Verificando archivos..."
    for f in "$UNIT_SRC" "$SCRIPT_DIR/run-pool.sh" "$SCRIPT_DIR/run-worker.sh" "$SCRIPT_DIR/entrypoint.sh"; do
      [ -e "$f" ] || { echo "ERROR: falta $f" >&2; exit 1; }
    done
    [ -x "$SCRIPT_DIR/run-pool.sh" ] || chmod +x "$SCRIPT_DIR/run-pool.sh"
    [ -x "$SCRIPT_DIR/run-worker.sh" ] || chmod +x "$SCRIPT_DIR/run-worker.sh"

    # The worker's work root must be a real host path used verbatim, both for the
    # bind mounts a job hands to the host docker daemon and because the compiled
    # test assemblies embed the build-time absolute path.
    WORK_ROOT="/actions-runner"
    if [ ! -d "$WORK_ROOT" ]; then
      echo "    creando $WORK_ROOT"
      mkdir -p "$WORK_ROOT"
    fi
    # A pre-existing root-owned tree would leave the runner unable to write, so
    # take ownership recursively.
    chown -R "$RUNNER_USER:$RUNNER_USER" "$WORK_ROOT"
    echo "    $WORK_ROOT listo (dueño: $RUNNER_USER)"

    if [ ! -f "$PAT_FILE" ]; then
      echo "ERROR: falta el PAT en $PAT_FILE" >&2
      echo "Creálo con:  echo 'ghp_...' > $PAT_FILE && chmod 600 $PAT_FILE" >&2
      exit 1
    fi
    if ! docker image inspect arknexus-ephemeral-runner:latest >/dev/null 2>&1; then
      echo "ERROR: falta la imagen arknexus-ephemeral-runner:latest" >&2
      echo "Construila con:  docker build -t arknexus-ephemeral-runner:latest $SCRIPT_DIR" >&2
      exit 1
    fi

    echo "1/5 Deteniendo cualquier pool manual previo..."
    if pgrep -f "$SCRIPT_DIR/run-pool.sh" >/dev/null 2>&1; then
      pkill -f "$SCRIPT_DIR/run-pool.sh" || true
      sleep 2
    fi
    docker ps -q --filter "name=arknexus-pool-" 2>/dev/null | xargs -r docker stop >/dev/null 2>&1 || true

    echo "2/5 Instalando el unit en $UNIT_DST..."
    install -m 0644 -o root -g root "$UNIT_SRC" "$UNIT_DST"

    echo "3/5 Recargando systemd..."
    systemctl daemon-reload

    echo "4/5 Habilitando y arrancando $SERVICE..."
    systemctl enable "$SERVICE" >/dev/null
    systemctl restart "$SERVICE"

    echo "5/5 Esperando a que los workers se registren..."
    sleep 12
    systemctl is-active "$SERVICE" >/dev/null || {
      echo "ERROR: el servicio no quedó activo." >&2
      journalctl -u "$SERVICE" -n 30 --no-pager >&2 || true
      exit 1
    }

    echo
    echo "== Servicio =="
    systemctl status "$SERVICE" --no-pager | head -n 6
    echo
    echo "== Workers efímeros locales =="
    docker ps --filter "name=arknexus-pool-" --format "  {{.Names}}  {{.Status}}" || true
    echo
    echo "== Workers en GitHub =="
    show_runners
    echo
    echo "Listo. Logs:  journalctl -u $SERVICE -f"
    echo "       Slots: ~/.arknexus-worker-logs/worker-<n>.log"
    ;;
esac
