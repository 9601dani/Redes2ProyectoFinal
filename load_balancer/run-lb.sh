#!/bin/bash
set -u

BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"

echo "[LB] Iniciando script run-lb.sh..."
echo "[LB] Base: $BASE"
echo "[LB] Log:  $LOG"

# Limpiar log anterior
: > "$LOG"

# Aplicar configuración base
echo "[LB] Aplicando configuración base..."
bash "$BASE/new-load-conf.sh" || { echo "[LB] ❌ Error al aplicar configuración base"; exit 1; }

# Detener instancias previas si existen
if pgrep -f "load-balancer.sh" >/dev/null 2>&1; then
  echo "[LB] Deteniendo instancia anterior..."
  pkill -f "load-balancer.sh" || true
  sleep 1
fi

# Iniciar demonio con salida de error visible
echo "[LB] Iniciando demonio..."
nohup bash -x "$BASE/load-balancer.sh" >>"$LOG" 2>&1 &

sleep 3

# Comprobar si arrancó correctamente
if pgrep -f "load-balancer.sh" >/dev/null; then
  echo "[LB] ✅ Balanceador iniciado correctamente."
  echo "[LB] Ver logs en tiempo real con:"
  echo "     tail -f $LOG"
else
  echo "[LB] ❌ Error: el balanceador no se inició."
  echo "     Revisa el log con: cat $LOG"
fi