#!/bin/bash
set -euo pipefail

BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"
RUN_DIR="/run/lb"

echo "[LB] ================================"
echo "[LB] Iniciando script run-lb.sh..."
echo "[LB] Base: $BASE"
echo "[LB] Log:  $LOG"
echo "[LB] ================================"

# ───────────────────────────────────────────────
# 1️⃣ Crear carpeta /run/lb
# ───────────────────────────────────────────────
if [[ ! -d "$RUN_DIR" ]]; then
  echo "[LB] Creando carpeta temporal $RUN_DIR..."
  sudo mkdir -p "$RUN_DIR"
  sudo chown debian:debian "$RUN_DIR"
  sudo chmod 775 "$RUN_DIR"
else
  echo "[LB] Carpeta $RUN_DIR ya existe."
fi

# ───────────────────────────────────────────────
# 2️⃣ Limpiar log anterior
# ───────────────────────────────────────────────
echo "[LB] Limpiando log anterior..."
sudo touch "$LOG"
sudo chmod 666 "$LOG"
: > "$LOG"

# ───────────────────────────────────────────────
# 3️⃣ Aplicar configuración inicial
# ───────────────────────────────────────────────
echo "[LB] Aplicando configuración base..."
sudo bash "$BASE/new-load-conf.sh"

# ───────────────────────────────────────────────
# 4️⃣ Levantar demonio principal correctamente
# ───────────────────────────────────────────────
echo "[LB] Iniciando demonio de balanceo..."

# 🟢 ESTE BLOQUE ES LA CLAVE: mantiene permisos y background reales
cd "$BASE"
sudo nohup bash ./load-balancer.sh >>"$LOG" 2>&1 &

# Esperar un momento para que levante
sleep 3

# ───────────────────────────────────────────────
# 5️⃣ Verificar estado
# ───────────────────────────────────────────────
if pgrep -f load-balancer.sh >/dev/null; then
  echo "[LB] ✅ Balanceador corriendo correctamente."
  echo "[LB] Log activo en: $LOG"
else
  echo "[LB] ❌ Error: no se pudo iniciar el balanceador."
  echo "[LB] Revisa el log en: $LOG"
  exit 1
fi

echo "[LB] ================================"
echo "[LB] run-lb.sh finalizado correctamente."
echo "[LB] ================================"