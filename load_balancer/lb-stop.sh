#!/bin/bash
set -euo pipefail
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTDIR/config/vars.conf"

LOCK_FILE="/run/lb/failover.lock"
RUN_DIR="/run/lb"

echo "[LB] Deteniendo demonio..."
sudo pkill -f load-balancer.sh 2>/dev/null || true

echo "[LB] Limpiando reglas iptables..."
sudo iptables -t mangle -F PREROUTING || true
sudo iptables -t nat -F POSTROUTING || true
sudo iptables -t mangle -X || true
sudo iptables -t nat -X || true

echo "[LB] Eliminando ip rules personalizadas..."
for p in {50..300}; do sudo ip rule del priority "$p" 2>/dev/null || true; done

echo "[LB] Restaurando ruta por defecto..."
sudo ip route del default 2>/dev/null || true

# 🔒 Limpieza de lock y runtime
if [[ -f "$LOCK_FILE" ]]; then
  echo "[LB] Eliminando lock antiguo..."
  sudo rm -f "$LOCK_FILE"
fi

if [[ -d "$RUN_DIR" ]]; then
  echo "[LB] Limpieza de directorio runtime..."
  sudo rm -rf "$RUN_DIR"
fi

echo "[LB] Estado tras limpieza:"
ip rule show | head -n 15
ip route show
sudo iptables -t mangle -nvL PREROUTING

echo "[LB] ✅ Balanceador detenido y entorno limpio."