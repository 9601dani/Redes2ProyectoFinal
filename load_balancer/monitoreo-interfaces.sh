#!/bin/bash
# Monitorea varias interfaces en modo texto, ideal para TTY sin entorno gráfico

# Interfaces a monitorear
IFACES=("eno2" "enx00e04c360c65")
INTERVAL=2  # segundos

declare -A RX_OLD TX_OLD

# Inicializa valores
for IFACE in "${IFACES[@]}"; do
  RX_OLD[$IFACE]=$(cat /sys/class/net/$IFACE/statistics/rx_bytes)
  TX_OLD[$IFACE]=$(cat /sys/class/net/$IFACE/statistics/tx_bytes)
done

clear
echo "[MONITOREO INICIADO] Ctrl+C para salir"
echo

while true; do
  echo "---------------------- $(date +'%H:%M:%S') ----------------------"
  for IFACE in "${IFACES[@]}"; do
    RX_NEW=$(cat /sys/class/net/$IFACE/statistics/rx_bytes)
    TX_NEW=$(cat /sys/class/net/$IFACE/statistics/tx_bytes)
    RX_RATE=$(( (RX_NEW - RX_OLD[$IFACE]) * 8 / INTERVAL / 1024 / 1024 ))
    TX_RATE=$(( (TX_NEW - TX_OLD[$IFACE]) * 8 / INTERVAL / 1024 / 1024 ))
    RX_OLD[$IFACE]=$RX_NEW
    TX_OLD[$IFACE]=$TX_NEW
    printf "%-15s ↓ %4d Mbps | ↑ %4d Mbps\n" "$IFACE" "$RX_RATE" "$TX_RATE"
  done
  sleep $INTERVAL
done