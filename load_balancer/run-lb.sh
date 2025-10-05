#!/bin/bash
set -euo pipefail

BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"

echo "[LB] Iniciando script run-lb.sh..."
echo "[LB] Base: $BASE"
echo "[LB] Log:  $LOG"

# Limpiar logs anteriores
: > "$LOG"

# Verificar existencia de archivos esenciales
for f in "$BASE/new-load-conf.sh" "$BASE/load-balancer.sh" "$BASE/config/vars.conf"; do
  if [[ ! -f "$f" ]]; then
    echo "[LB] ❌ ERROR: Falta el archivo requerido: $f"
    exit 1
  fi
done

# Aplicar configuración base
echo "[LB] Aplicando configuración base..."
sudo bash "$BASE/new-load-conf.sh"

# Detener instancias previas
if pgrep -f "load-balancer.sh" >/dev/null 2>&1; then
  echo "[LB] Deteniendo instancia previa..."
  sudo pkill -f "load-balancer.sh" || true
  sleep 1
fi

# Iniciar balanceador en segundo plano
echo "[LB] Iniciando demonio del balanceador..."
sudo bash -c "cd '$BASE' && nohup ./load-balancer.sh >>'$LOG' 2>&1 &" 

sleep 3

# Comprobar si se inició correctamente
if pgrep -f "load-balancer.sh" >/dev/null 2>&1; then
  echo "[LB] ✅ Balanceador iniciado correctamente"
  echo "[LB] Puedes monitorear el log con:"
  echo "     tail -f $LOG"
else
  echo "[LB] ❌ ERROR: El balanceador no se inició"
  echo "     Revisa el log con:"
  echo "     cat $LOG"
fi