#!/bin/bash
# Policy-Based Routing para Firewall Emilio

echo "Configurando Policy-Based Routing..."

# Esperar a que las interfaces WiFi obtengan IP por DHCP
sleep 5

# Obtener las IPs y gateways de las interfaces WiFi dinámicamente
GW_WLP1S0=$(ip route | grep "default.*wlp1s0" | awk '{print $3}')
GW_WLXDC=$(ip route | grep "default.*wlxdc6279d10eb2" | awk '{print $3}')

if [ -z "$GW_WLP1S0" ]; then
    echo "[ERROR] No se pudo obtener gateway de wlp1s0"
else
    echo "[OK] Gateway wlp1s0: $GW_WLP1S0"
fi

if [ -z "$GW_WLXDC" ]; then
    echo "[ERROR] No se pudo obtener gateway de wlxdc6279d10eb2"
else
    echo "[OK] Gateway wlxdc6279d10eb2: $GW_WLXDC"
fi

# Limpiar reglas y rutas anteriores
ip rule del from 10.1.3.0/30 table rt_wlp1s0 2>/dev/null
ip rule del from 10.1.4.0/30 table rt_wlxdc 2>/dev/null
ip route flush table rt_wlp1s0 2>/dev/null
ip route flush table rt_wlxdc 2>/dev/null

# Configurar tabla de rutas para wlp1s0 (tráfico desde 10.1.3.2)
if [ -n "$GW_WLP1S0" ]; then
    ip route add default via $GW_WLP1S0 dev wlp1s0 table rt_wlp1s0
    ip route add 10.1.3.0/30 dev enp2s0 table rt_wlp1s0
    ip rule add from 10.1.3.0/30 table rt_wlp1s0 priority 100
    echo "[OK] Tabla rt_wlp1s0 configurada"
fi

# Configurar tabla de rutas para wlxdc (tráfico desde 10.1.4.2)
if [ -n "$GW_WLXDC" ]; then
    ip route add default via $GW_WLXDC dev wlxdc6279d10eb2 table rt_wlxdc
    ip route add 10.1.4.0/30 dev enx00e04c360188 table rt_wlxdc
    ip rule add from 10.1.4.0/30 table rt_wlxdc priority 101
    echo "[OK] Tabla rt_wlxdc configurada"
fi

# Flush route cache
ip route flush cache

echo "=========================================="
echo "Policy Routing configurado"
echo "=========================================="
echo ""
echo "Reglas de enrutamiento:"
ip rule show
echo ""
echo "Tabla rt_wlp1s0:"
ip route show table rt_wlp1s0
echo ""
echo "Tabla rt_wlxdc:"
ip route show table rt_wlxdc