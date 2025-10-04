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
# 1️⃣ Verificar carpeta /run/lb (crearla si no existe)
# ───────────────────────────────────────────────
if [[ ! -d "$RUN_DIR" ]]; then
  echo "[LB] Creando carpeta temporal $RUN_DIR..."
  sudo mkdir -p "$RUN_DIR"
  sudo chown root:root "$RUN_DIR"
  sudo chmod 777 "$RUN_DIR"
else
  echo "[LB] Carpeta $RUN_DIR ya existe, usando actual."
fi

# ───────────────────────────────────────────────
# 2️⃣ Limpiar log anterior (si existe)
# ───────────────────────────────────────────────
if [[ -f "$LOG" ]]; then
  echo "[LB] Limpiando log anterior..."
  : > "$LOG"
else
  echo "[LB] Creando nuevo log..."
  sudo touch "$LOG"
  sudo chmod 666 "$LOG"
fi

# ───────────────────────────────────────────────
# 3️⃣ Aplicar configuración inicial (tablas, reglas, etc.)
# ───────────────────────────────────────────────
echo "[LB] Aplicando configuración base..."
sudo bash "$BASE/new-load-conf.sh"

# ───────────────────────────────────────────────
# 4️⃣ Levantar demonio principal (failover + balanceo)
# ───────────────────────────────────────────────
echo "[LB] Iniciando demonio de balanceo..."
cd "$BASE"
nohup sudo "$BASE/load-balancer.sh" >>"$LOG" 2>&1 &
sleep 3

# ───────────────────────────────────────────────
# 5️⃣ Verificar que el demonio esté corriendo
# ───────────────────────────────────────────────
if pgrep -f load-balancer.sh >/dev/null; then
  echo "[LB] ✅ Balanceador corriendo correctamente."
  echo "[LB] Log activo en: $LOG"
else
  echo "[LB] ❌ Error: no se pudo iniciar el balanceador."
  echo "    Revisa el log en: $LOG"
  exit 1
fi

# ───────────────────────────────────────────────
# 6️⃣ Mostrar resumen inicial
# ───────────────────────────────────────────────
echo "[LB] ================================"
echo "[LB] run-lb.sh finalizado correctamente."
echo "[LB] Para monitorear en vivo:"
echo "     tail -f $LOG"
echo "[LB] ================================"