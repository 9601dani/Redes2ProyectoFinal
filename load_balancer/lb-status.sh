#!/bin/bash
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
LOG_FILE="$SCRIPTDIR/load-balancer.log"
CFG_DIR="$SCRIPTDIR/config"
RULES_FILE="$CFG_DIR/LB_rules.conf"

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "🔍 VERIFICADOR DE ESTADO DEL BALANCEADOR"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# ==============================
# 1️⃣ Verificar lectura de LB_rules.conf
# ==============================
if grep -q "LB rule" "$LOG_FILE" 2>/dev/null; then
  echo "✅ Archivo LB_rules.conf fue leído y aplicado:"
  grep "LB rule" "$LOG_FILE" | tail -n 5
else
  echo "⚠️ No se encontraron reglas cargadas en el log."
  echo "   → Revisa si new-load-conf.sh está en ejecución."
fi
echo

# ==============================
# 2️⃣ Revisar marcas activas en iptables
# ==============================
echo "📦 Reglas de marcado (fwmark) activas:"
iptables -t mangle -nvL PREROUTING --line-numbers 2>/dev/null | grep MARK || echo "⚠️ No hay marcas activas en mangle/PREROUTING"
echo

# ==============================
# 3️⃣ Revisar ip rule asignadas a tablas ISP1/ISP2
# ==============================
echo "📜 Reglas de enrutamiento (ip rule):"
ip rule show | grep -E "ISP1|ISP2|fwmark" || echo "⚠️ No se encontraron reglas de ruteo por marca"
echo

# ==============================
# 4️⃣ Mostrar rutas por tabla
# ==============================
echo "🌐 Rutas en tabla ISP1:"
ip route show table ISP1 || echo "⚠️ No existe tabla ISP1"
echo

echo "🌐 Rutas en tabla ISP2:"
ip route show table ISP2 || echo "⚠️ No existe tabla ISP2"
echo

# ==============================
# 5️⃣ Mostrar NAT y estado general
# ==============================
echo "🔥 NAT activo (POSTROUTING):"
iptables -t nat -nvL POSTROUTING --line-numbers | grep MASQUERADE || echo "⚠️ No hay reglas MASQUERADE activas"
echo

# ==============================
# 6️⃣ Mostrar estado general de enlaces
# ==============================
FIRST_DEV="$(grep FIRST_DEV "$CFG_DIR/vars.conf" | cut -d= -f2 | tr -d '"')"
SECOND_DEV="$(grep SECOND_DEV "$CFG_DIR/vars.conf" | cut -d= -f2 | tr -d '"')"

echo "📡 Estado de interfaces:"
for dev in "$FIRST_DEV" "$SECOND_DEV"; do
  state=$(cat /sys/class/net/$dev/operstate 2>/dev/null || echo "desconocido")
  echo "   - $dev → $state"
done
echo

# ==============================
# 7️⃣ Resumen final
# ==============================
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "📊 RESUMEN FINAL"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

grep -q "LB rule" "$LOG_FILE" && rules_ok="✅" || rules_ok="❌"
ip rule show | grep -q "ISP1" && isp1_ok="✅" || isp1_ok="❌"
ip rule show | grep -q "ISP2" && isp2_ok="✅" || isp2_ok="❌"
iptables -t nat -nvL POSTROUTING | grep -q MASQUERADE && nat_ok="✅" || nat_ok="❌"

printf "LB_rules.conf aplicado: %s\n" "$rules_ok"
printf "Reglas ISP1 activas:   %s\n" "$isp1_ok"
printf "Reglas ISP2 activas:   %s\n" "$isp2_ok"
printf "NAT operativo:          %s\n" "$nat_ok"

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "✅ Verificación completada."
echo "Si alguno de los indicadores está en ❌, revisa el log o ejecuta:"
echo "   tail -f $LOG_FILE"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"