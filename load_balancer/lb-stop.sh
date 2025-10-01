#!/bin/bash
set -euo pipefail
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTDIR/config/vars.conf"

echo "[LB] Deteniendo demonio..."
sudo pkill -f load-balancer.sh 2>/dev/null || true

echo "[LB] Limpiando reglas iptables..."
# Flush reglas de mangle y nat
sudo iptables -t mangle -F PREROUTING || true
sudo iptables -t nat -F POSTROUTING || true

# Opcional: también limpiaremos cadenas creadas automáticamente (por si acaso)
sudo iptables -t mangle -X || true
sudo iptables -t nat -X || true

echo "[LB] Limpiando ip rules personalizadas..."
for p in {50..250}; do sudo ip rule del priority "$p" 2>/dev/null || true; done

echo "[LB] Restaurando ruta por defecto (sin balanceo)..."
# Elimina multipath y deja default vacío (tú defines luego si quieres un gateway único)
sudo ip route del default 2>/dev/null || true

echo "[LB] Estado tras limpieza:"
ip rule show | head -n 20
ip route show
sudo iptables -t mangle -nvL PREROUTING

echo "[LB] Balanceador detenido y limpio."
