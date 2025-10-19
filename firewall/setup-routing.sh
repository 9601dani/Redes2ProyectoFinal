#!/bin/bash
# Policy-Based Routing - Firewall Emilio

echo "Configurando Policy-Based Routing..."
sleep 5

# Obtener gateways
GW_WLP1S0=$(ip route | grep "default.*wlp1s0" | awk '{print $3}')
GW_WLXDC=$(ip route | grep "default.*wlxdc6279d10eb2" | awk '{print $3}')

if [ -z "$GW_WLP1S0" ]; then
    echo "[ERROR] No gateway en wlp1s0"
else
    echo "[OK] Gateway wlp1s0: $GW_WLP1S0"
fi

if [ -z "$GW_WLXDC" ]; then
    echo "[WARNING] No gateway en wlxdc6279d10eb2"
else
    echo "[OK] Gateway wlxdc6279d10eb2: $GW_WLXDC"
fi

# Limpiar reglas anteriores
ip rule del from 10.1.3.0/30 table rt_wlp1s0 2>/dev/null
ip rule del from 10.1.4.0/30 table rt_wlxdc 2>/dev/null
ip route flush table rt_wlp1s0 2>/dev/null
ip route flush table rt_wlxdc 2>/dev/null

# Tabla rt_wlp1s0
if [ -n "$GW_WLP1S0" ]; then
    ip route add default via $GW_WLP1S0 dev wlp1s0 table rt_wlp1s0
    ip route add 10.1.3.0/30 dev enp2s0 table rt_wlp1s0
    ip route add 10.1.4.0/30 dev enx00e04c360188 table rt_wlp1s0
    ip rule add from 10.1.3.0/30 table rt_wlp1s0 priority 100
    echo "[OK] Tabla rt_wlp1s0 configurada"
fi

# Tabla rt_wlxdc
if [ -n "$GW_WLXDC" ]; then
    ip route add default via $GW_WLXDC dev wlxdc6279d10eb2 table rt_wlxdc
    ip route add 10.1.4.0/30 dev enx00e04c360188 table rt_wlxdc
    ip route add 10.1.3.0/30 dev enp2s0 table rt_wlxdc
    ip rule add from 10.1.4.0/30 table rt_wlxdc priority 101
    echo "[OK] Tabla rt_wlxdc configurada"
fi

ip route flush cache
echo "[OK] Policy Routing completado"