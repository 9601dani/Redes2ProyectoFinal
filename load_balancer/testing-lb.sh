#!/bin/bash
set -euo pipefail

echo "========================================="
echo " VERIFICADOR SIMPLE DE BALANCEADOR DE CARGA "
echo "========================================="

CFG_DIR="$(cd "$(dirname "$0")" && pwd)/config"
FIRST_DEV=$(grep FIRST_DEV "$CFG_DIR/vars.conf" | cut -d= -f2 | tr -d '"')
SECOND_DEV=$(grep SECOND_DEV "$CFG_DIR/vars.conf" | cut -d= -f2 | tr -d '"')
LAN_DEV=$(grep LAN_DEV "$CFG_DIR/vars.conf" | cut -d= -f2 | tr -d '"')

echo
echo "[INTERFACES DETECTADAS]"
echo "  ISP1: $FIRST_DEV"
echo "  ISP2: $SECOND_DEV"
echo "  LAN : $LAN_DEV"

echo
echo "-----------------------------------------"
echo "[REGLAS DE MARCADO (MANGLE)]"
iptables -t mangle -nvL PREROUTING | grep MARK || echo "  ❌ No se encontraron reglas MARK"

echo
echo "-----------------------------------------"
echo "[REGLAS DE RUTEO (ip rule)]"
ip rule show | grep ISP || echo "  ❌ No se encontraron reglas ISP"

echo
echo "-----------------------------------------"
echo "[TABLAS DE RUTAS ISP1 / ISP2]"
echo "Tabla ISP1:"
ip route show table ISP1 || echo "  ❌ No existe tabla ISP1"
echo
echo "Tabla ISP2:"
ip route show table ISP2 || echo "  ❌ No existe tabla ISP2"

echo
echo "-----------------------------------------"
echo "[REGLAS NAT (POSTROUTING)]"
iptables -t nat -nvL POSTROUTING | grep MASQUERADE || echo "  ❌ No hay reglas MASQUERADE"

echo
echo "-----------------------------------------"
echo "[LIMITES DE ANCHO DE BANDA (HTB)]"
echo "ISP1:"
tc class show dev "$FIRST_DEV" 2>/dev/null | grep htb || echo "  ❌ No hay límites aplicados"
echo
echo "ISP2:"
tc class show dev "$SECOND_DEV" 2>/dev/null | grep htb || echo "  ❌ No hay límites aplicados"

echo
echo "========================================="
echo "✅ VERIFICACIÓN FINALIZADA"
echo "Si ves las tablas, reglas y límites arriba, todo está funcionando."
echo "========================================="