#!/bin/bash
set -euo pipefail

echo "[LB] Iniciando script run-lb.sh..."

# ───────────────────────────────
#  Variables principales
# ───────────────────────────────
BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"
RUNDIR="/run/lb"
PID_FILE="$RUNDIR/load-balancer.pid"

echo "[LB] Base: $BASE"
echo "[LB] Log: $LOG"

# ───────────────────────────────
#  Crear carpeta temporal /run/lb
# ───────────────────────────────
if [ ! -d "$RUNDIR" ]; then
  echo "[LB] Creando carpeta temporal $RUNDIR..."
  sudo mkdir -p "$RUNDIR"
  sudo chmod 777 "$RUNDIR"
fi

# ───────────────────────────────
#  Evitar instancias duplicadas
# ───────────────────────────────
if pgrep -f "load-balancer.sh" >/dev/null; then
  echo "[LB] ⚠️ Ya existe una instancia de load-balancer.sh corriendo."
  echo "[LB] Si deseas reiniciarlo, ejecuta: sudo bash lb-stop.sh"
  exit 0
fi

# ───────────────────────────────
#  Limpiar log anterior
# ───────────────────────────────
echo "[LB] Limpiando log anterior..."
: > "$LOG"

# ───────────────────────────────
#  Aplicar configuración base
# ───────────────────────────────
echo "[LB] Aplicando configuración base..."
sudo bash "$BASE/new-load-conf.sh"

# ───────────────────────────────
#  Eliminar procesos viejos
# ───────────────────────────────
if [ -f "$PID_FILE" ]; then
  OLD_PID=$(cat "$PID_FILE" || true)
  if [ -n "$OLD_PID" ] && ps -p "$OLD_PID" -o comm= 2>/dev/null | grep -q "bash"; then
    echo "[LB] Terminando proceso viejo PID=$OLD_PID..."
    sudo kill "$OLD_PID" 2>/dev/null || true
  fi
  sudo rm -f "$PID_FILE"
fi

# ───────────────────────────────
#  Iniciar balanceador
# ───────────────────────────────
echo "[LB] Iniciando demonio de balanceo..."
sudo bash -c "
  cd '$BASE'
  nohup bash ./load-balancer.sh >>'$LOG' 2>&1 &
  echo \$! > '$PID_FILE'
"

sleep 2

# ───────────────────────────────
#  Verificar si inició correctamente
# ───────────────────────────────
if pgrep -f "load-balancer.sh" >/dev/null; then
  PID=$(cat "$PID_FILE" || pgrep -f "load-balancer.sh" | head -n1)
  echo "[LB] ✅ Balanceador corriendo correctamente (PID=$PID)"
  echo "[LB] Log activo en: $LOG"
else
  echo "[LB] ❌ Error: No se pudo iniciar el balanceador."
  echo "[LB] Revisa el log en: $LOG"
  exit 1
fi