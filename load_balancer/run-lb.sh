#!/bin/bash
set -euo pipefail

BASE="/home/debian/Redes2ProyectoFinal/load_balancer"
LOG="$BASE/load-balancer.log"

echo "[LB] Iniciando script run-lb.sh..."
echo "[LB] Base: $BASE"
echo "[LB] Log:  $LOG"

# ==========================
# 🧹 LIMPIAR LOG ANTERIOR
# ==========================
: > "$LOG"

# ==========================
# 🧱 APLICAR CONFIGURACIÓN BASE
# ==========================
echo "[LB] Aplicando configuración base..."
# Ejecutar configuración inicial y monitor de ancho de banda en segundo plano
nohup bash "$BASE/new-load-conf.sh" >>"$LOG" 2>&1 &

# ==========================
# 🔓 ABRIR PUERTOS FIREWALL
# ==========================
if [[ -f "$BASE/open-ports.sh" ]]; then
  echo "[LB] Habilitando puertos 22 (SSH) y 10050 (Zabbix)..."
  bash "$BASE/open-ports.sh" >>"$LOG" 2>&1
else
  echo "[LB][WARN] No se encontró open-ports.sh, omitiendo apertura de puertos." >>"$LOG"
fi

# ==========================
# 🧹 DETENER INSTANCIAS PREVIAS
# ==========================
if pgrep -f "load-balancer.sh" >/dev/null 2>&1; then
  echo "[LB] Deteniendo instancia anterior..."
  pkill -f "load-balancer.sh" || true
  sleep 1
fi

# ==========================
# 🚀 INICIAR DEMONIO DE BALANCEADOR
# ==========================
echo "[LB] Iniciando demonio..."
nohup bash "$BASE/load-balancer.sh" >>"$LOG" 2>&1 &

sleep 2

# ==========================
# 🔎 COMPROBAR SI ARRANCÓ CORRECTAMENTE
# ==========================
if pgrep -f "load-balancer.sh" >/dev/null; then
  echo "[LB] ✅ Balanceador iniciado correctamente."
  echo "[LB] Ver logs con: tail -f $LOG"
else
  echo "[LB] ❌ Error: el balanceador no se inició."
  echo "[LB] Revisa el log con: cat $LOG"
fi

# ==========================
# 🧩 VERIFICAR PROCESOS ACTIVOS
# ==========================
echo
echo "[LB] Procesos activos:"
ps -eo pid,cmd | grep -E "new-load-conf|load-balancer.sh|open-ports.sh" | grep -v grep || echo "Ninguno"

echo
echo "[LB] ✅ Sistema de balanceo, failover y firewall ejecutándose en segundo plano."
echo "[LB] Puedes seguir usando la terminal con normalidad."