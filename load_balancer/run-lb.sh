#!/bin/bash
set -euo pipefail

BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"
RUN_DIR="/run/lb"

echo "[LB] ==== run-lb.sh ===="
echo "[LB] Base: $BASE"
echo "[LB] Log : $LOG"

# /run/lb asegurado
if [[ ! -d "$RUN_DIR" ]]; then
  sudo mkdir -p "$RUN_DIR"
  sudo chown debian:debian "$RUN_DIR"
  sudo chmod 775 "$RUN_DIR"
fi

# Log limpio
: > "$LOG"

echo "[LB] Aplicando configuración base..."
sudo bash "$BASE/new-load-conf.sh"

echo "[LB] Iniciando demonio..."
# OJO: sin redirecciones aquí; el propio script hace tee.
sudo -E bash -c "cd '$BASE' && ./load-balancer.sh" &

sleep 2
if pgrep -f "[l]oad-balancer.sh" >/dev/null; then
  echo "[LB] ✅ Balanceador corriendo. Log: $LOG"
else
  echo "[LB] ❌ No inició. Revisa el log: $LOG"
  exit 1
fi