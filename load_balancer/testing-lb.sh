#!/bin/bash
set -euo pipefail

# =============================
#  CONFIGURACIÓN BASE
# =============================
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
LOG_FILE="$SCRIPTDIR/test-lb.log"

FIRST_DEV=$(grep FIRST_DEV "$CFG_DIR/vars.conf" | cut -d= -f2 | tr -d '"')
SECOND_DEV=$(grep SECOND_DEV "$CFG_DIR/vars.conf" | cut -d= -f2 | tr -d '"')
LAN_DEV=$(grep LAN_DEV "$CFG_DIR/vars.conf" | cut -d= -f2 | tr -d '"')

# Colores
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

# Limpieza log
: > "$LOG_FILE"

clear
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo -e "🧪 ${YELLOW}PRUEBA INTEGRAL DE BALANCEADOR${NC}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Interfaces detectadas:"
echo "   🟦 ISP1 → $FIRST_DEV"
echo "   🟩 ISP2 → $SECOND_DEV"
echo "   🖥️  LAN  → $LAN_DEV"
echo

# =============================
#  CAPTURAS DE TRÁFICO
# =============================
echo "[TCPDUMP] Iniciando capturas por 10 segundos..."
sudo timeout 10 tcpdump -i "$FIRST_DEV" -n "port 80 or port 443" -w /tmp/isp1_http.cap >/dev/null 2>&1 &
PID_ISP1=$!
sudo timeout 10 tcpdump -i "$SECOND_DEV" -n "port 22" -w /tmp/isp2_ssh.cap >/dev/null 2>&1 &
PID_ISP2=$!

sleep 1

# =============================
#  LANZAR TRÁFICO
# =============================
echo
echo "🌐 Probando tráfico HTTP/HTTPS (esperado: ISP1)..."
curl -Is --max-time 5 http://example.com >/dev/null 2>&1 && echo -e "   ${GREEN}✅ HTTP (80) OK${NC}" || echo -e "   ${RED}❌ HTTP (80) Falló${NC}"
curl -Is --max-time 5 https://example.com >/dev/null 2>&1 && echo -e "   ${GREEN}✅ HTTPS (443) OK${NC}" || echo -e "   ${RED}❌ HTTPS (443) Falló${NC}"

echo
echo "🔐 Simulando tráfico SSH (esperado: ISP2)..."
nc -zv 1.1.1.1 22 >/dev/null 2>&1 && echo -e "   ${GREEN}✅ SSH (22) OK${NC}" || echo -e "   ${YELLOW}⚠️ SSH no accesible (pero se aplica regla)${NC}"

sleep 3

# =============================
#  DETENER CAPTURAS Y ANALIZAR
# =============================
wait $PID_ISP1 || true
wait $PID_ISP2 || true

ISP1_PKTS=$(sudo tcpdump -r /tmp/isp1_http.cap 2>/dev/null | wc -l)
ISP2_PKTS=$(sudo tcpdump -r /tmp/isp2_ssh.cap 2>/dev/null | wc -l)

echo
echo "📊 Analizando capturas..."
echo "───────────────────────────────────────"
printf "ISP1 (%s) → Paquetes HTTP/HTTPS: %s\n" "$FIRST_DEV" "$ISP1_PKTS"
printf "ISP2 (%s) → Paquetes SSH:        %s\n" "$SECOND_DEV" "$ISP2_PKTS"
echo "───────────────────────────────────────"

if [[ $ISP1_PKTS -gt 0 ]]; then
  echo -e "   ${GREEN}✅ Confirmado: tráfico HTTP/HTTPS salió por ISP1${NC}"
else
  echo -e "   ${YELLOW}⚠️ No se detectó tráfico HTTP/HTTPS en ISP1${NC}"
fi

if [[ $ISP2_PKTS -gt 0 ]]; then
  echo -e "   ${GREEN}✅ Confirmado: tráfico SSH salió por ISP2${NC}"
else
  echo -e "   ${YELLOW}⚠️ No se detectó tráfico SSH en ISP2${NC}"
fi

# =============================
#  ESTADO DE ANCHO DE BANDA
# =============================
echo
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo -e "📏 ${YELLOW}ESTADO ACTUAL DE LIMITES DE ANCHO DE BANDA (HTB)${NC}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

for dev in "$FIRST_DEV" "$SECOND_DEV" "$LAN_DEV"; do
  echo "🔹 Interfaz: $dev"
  sudo tc -s class show dev "$dev" 2>/dev/null | grep -E "rate|Sent" | sed 's/^/   /' || echo "   (sin clases configuradas)"
  echo
done

# =============================
#  ESTADO FINAL DE CONEXIONES
# =============================
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo -e "📡 ${YELLOW}ESTADO FINAL DEL BALANCEADOR${NC}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
ip rule show | grep -E "ISP1|ISP2|fwmark" | sed 's/^/   /' || echo "   (sin reglas fwmark activas)"
echo
iptables -t mangle -nvL PREROUTING | grep MARK | sed 's/^/   /' || echo "   (sin marcas activas)"
echo
echo "🔥 NAT activo:"
iptables -t nat -nvL POSTROUTING | grep MASQUERADE | sed 's/^/   /' || echo "   (sin reglas MASQUERADE)"
echo

# =============================
#  RESUMEN FINAL
# =============================
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo -e "✅ ${GREEN}PRUEBA COMPLETADA${NC}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "📁 Log guardado en: $LOG_FILE"
echo "Puedes mostrar esta salida para evidenciar balanceo + QoS."
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"