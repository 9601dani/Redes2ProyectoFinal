#!/bin/bash
set -euo pipefail
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTDIR/config/vars.conf"

echo "[LB] Deteniendo demonio..."
sudo pkill -f load-balancer.sh 2>/dev/null || true

echo "[LB] Limpiando iptables..."
sudo iptables -t mangle -F PREROUTING || true
sudo iptables -t nat -F POSTROUTING || true
sudo iptables -t mangle -X || true
sudo iptables -t nat -X || true

echo "[LB] Eliminando ip rules..."
for p in {50..300}; do sudo ip rule del priority "$p" 2>/dev/null || true; done

echo "[LB] Quitando default..."
sudo ip route del default 2>/dev/null || true

echo "[LB] Limpiando runtime..."
sudo rm -rf /run/lb 2>/dev/null || true
sudo mkdir -p /run/lb && sudo chmod 777 /run/lb

echo "[LB] Estado:"
ip rule show | head -n 15
ip route show
sudo iptables -t mangle -nvL PREROUTING
echo "[LB] Detenido con exito."