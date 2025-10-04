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
# 1️⃣ Asegurar carpeta /run/lb
# ───────────────────────────────────────────────
if [[ ! -d "$RUN_DIR" ]]; then
  echo "[LB] Creando carpeta temporal $RUN_DIR..."
  sudo mkdir -p "$RUN_DIR"
fi
sudo chown root:root "$RUN_DIR"
sudo chmod 777 "$RUN_DIR"

# ───────────────────────────────────────────────
# 2️⃣ Limpiar log anterior
# ───────────────────────────────────────────────
echo "[LB] Preparando log..."
sudo touch "$LOG"
sudo chmod 666 "$LOG"
: > "$LOG"

# ───────────────────────────────────────────────
# 3️⃣ Aplicar configuración base
# ───────────────────────────────────────────────
echo "[LB] Aplicando configuración base..."
sudo bash "$BASE/new-load-conf.sh"

# ───────────────────────────────────────────────
# 4️⃣ Iniciar demonio correctamente (compatible con Debian 13)
# ───────────────────────────────────────────────
echo "[LB] Iniciando demonio de balanceo..."
cd "$BASE"

# ✅ En Debian 13 `nohup` + `bash` + `setsid` evita el cierre por systemd
sudo setsid nohup bash ./load-balancer.sh >>"$LOG" 2>&1 & disown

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