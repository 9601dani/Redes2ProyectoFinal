#!/bin/bash
set -euo pipefail

echo "[LB] Iniciando script run-lb.sh..."
BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"

echo "[LB] Base: $BASE"
echo "[LB] Log: $LOG"

# Crear carpeta runtime si no existe
if [ ! -d /run/lb ]; then
  echo "[LB] Creando carpeta temporal /run/lb..."
  sudo mkdir -p /run/lb
  sudo chmod 777 /run/lb
fi

# Limpiar log anterior
echo "[LB] Limpiando log anterior..."
: > "$LOG"

# Aplicar configuración base
echo "[LB] Aplicando configuración base..."
sudo bash "$BASE/new-load-conf.sh"

# Iniciar balanceador
echo "[LB] Iniciando demonio de balanceo..."
sudo bash -c "cd '$BASE' && exec bash ./load-balancer.sh >>'$LOG' 2>&1 &"

sleep 2
# Comprobar si está corriendo
if pgrep -f "load-balancer.sh" >/dev/null; then
  echo "[LB] ✅ Balanceador corriendo correctamente. Log: $LOG"
else
  echo "[LB] ❌ Error: No se pudo iniciar el balanceador."
  echo "Revisa el log en: $LOG"
fi