#!/bin/bash
set -euo pipefail

BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"

echo "[LB] Aplicando configuración base..."
sudo bash "$BASE/new-load-conf.sh"

echo "[LB] Iniciando demonio de balanceo..."
# Exportar variables necesarias para sudo
sudo bash -c "cd '$BASE' && exec bash -x ./load-balancer.sh >>'$LOG' 2>&1 &"

sleep 2
if pgrep -f load-balancer.sh >/dev/null; then
  echo "[LB] Balanceador corriendo correctamente. Log: $LOG"
else
  echo "[LB] ❌ Error: no se pudo iniciar el balanceador. Verifica $LOG"
fi