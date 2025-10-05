#!/bin/bash
set -euo pipefail

BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"

echo "[LB] Iniciando script run-lb.sh..."
echo "[LB] Base: $BASE"
echo "[LB] Log:  $LOG"

# Verificar dependencias mínimas
for cmd in ip iptables conntrack ping; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "[LB] ⚠️  Advertencia: comando '$cmd' no encontrado. Instálalo con: sudo apt install $cmd -y"
  fi
done

# Limpiar log anterior
echo "[LB] Limpiando log anterior..."
: > "$LOG"

# Aplicar configuración base
echo "[LB] Aplicando configuración base..."
bash "$BASE/new-load-conf.sh" || {
  echo "[LB] ❌ Error: fallo al aplicar configuración base (new-load-conf.sh)."
  exit 1
}

# Detener instancias previas si existen
if pgrep -f "load-balancer.sh" >/dev/null 2>&1; then
  echo "[LB] Deteniendo instancia anterior..."
  pkill -f "load-balancer.sh" || true
  sleep 1
fi

# Iniciar demonio del balanceador SIN sudo
echo "[LB] Iniciando demonio del balanceador..."
nohup bash "$BASE/load-balancer.sh" >>"$LOG" 2>&1 &

sleep 2

# Comprobar si arrancó correctamente
if pgrep -f "load-balancer.sh" >/dev/null; then
  echo "[LB] ✅ Balanceador iniciado correctamente."
  echo "[LB] Ver logs en tiempo real con:"
  echo "     tail -f $LOG"
else
  echo "[LB] ❌ Error: el balanceador no se inició."
  echo "Revisa el log con: cat $LOG"
fi