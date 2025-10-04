#!/bin/bash
set -euo pipefail

BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"
RUN_DIR="/run/lb"
PID_FILE="$RUN_DIR/lb.pid"

echo "[LB] ================================"
echo "[LB] Iniciando script run-lb.sh..."
echo "[LB] Base: $BASE"
echo "[LB] Log:  $LOG"
echo "[LB] ================================"

# 1) Asegurar /run/lb
if [[ ! -d "$RUN_DIR" ]]; then
  echo "[LB] Creando carpeta temporal $RUN_DIR..."
  sudo mkdir -p "$RUN_DIR"
fi
sudo chown root:root "$RUN_DIR"
sudo chmod 777 "$RUN_DIR"

# 2) Preparar log
sudo touch "$LOG"
sudo chmod 666 "$LOG"
: > "$LOG"

# 3) Config base (tablas, NAT, reglas)
echo "[LB] Aplicando configuración base..."
sudo bash "$BASE/new-load-conf.sh"

# 4) Parar un demonio anterior si hubiera PID colgado
if [[ -f "$PID_FILE" ]]; then
  OLDPID="$(cat "$PID_FILE" || true)"
  if [[ -n "${OLDPID:-}" ]] && ps -p "$OLDPID" >/dev/null 2>&1; then
    echo "[LB] Matando instancia anterior pid=$OLDPID ..."
    sudo kill "$OLDPID" || true
    sleep 1
  fi
  rm -f "$PID_FILE"
fi

# 5) Lanzar demonio con PID file (simple y robusto)
echo "[LB] Iniciando demonio de balanceo..."
cd "$BASE"
# OJO: lo arrancamos con /bin/bash explícito y guardamos el PID
sudo bash -c "/bin/bash '$BASE/load-balancer.sh' >>'$LOG' 2>&1 & echo \$! > '$PID_FILE'"

sleep 2

# 6) Verificación por PID
if [[ -f "$PID_FILE" ]]; then
  PID="$(cat "$PID_FILE")"
  if ps -p "$PID" >/dev/null 2>&1; then
    echo "[LB] ✅ Balanceador corriendo (pid=$PID). Log: $LOG"
    exit 0
  fi
fi

echo "[LB] ❌ Error: no se pudo iniciar el balanceador. Revisa $LOG"
exit 1