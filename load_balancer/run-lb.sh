#!/bin/bash
set -euo pipefail

BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"
RUN_DIR="/run/lb"

echo "[LB] ===== run-lb.sh ====="
echo "[LB] Base: $BASE"
echo "[LB] Log : $LOG"

# runtime
[[ -d "$RUN_DIR" ]] || { sudo mkdir -p "$RUN_DIR"; sudo chmod 777 "$RUN_DIR"; }

# log
[[ -f "$LOG" ]] && : > "$LOG" || touch "$LOG"

echo "[LB] Aplicando configuración base..."
sudo bash "$BASE/new-load-conf.sh"

echo "[LB] Iniciando demonio..."
# ejecuta como root y deja el log en vivo
sudo bash -c "cd '$BASE' && exec bash ./load-balancer.sh >>'$LOG' 2>&1 &"

sleep 2
if pgrep -f load-balancer.sh >/dev/null; then
  echo "[LB] ✅ Balanceador corriendo. Log: $LOG"
else
  echo "[LB] ❌ No arrancó. Revisa: $LOG"
  exit 1
fi