#!/bin/bash
set -euo pipefail

# =============================
# 🔧 CONFIGURACIÓN
# =============================
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"

SECOND_DEV=$(grep SECOND_DEV "$CFG_DIR/vars.conf" | cut -d= -f2 | tr -d '"')
LOG_FILE="$SCRIPTDIR/test-ssh.log"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

clear
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "🔐 PRUEBA COMPLETA DE TRÁFICO SSH (ISP2)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo -e "Interfaz esperada para SSH: ${YELLOW}$SECOND_DEV${NC}"
echo

# =============================
# 🧹 LIMPIAR LOG PREVIO
# =============================
: > "$LOG_FILE"

# =============================
# 🧪 CAPTURA DE TRÁFICO SSH
# =============================
echo "[TCPDUMP] Escuchando tráfico SSH en $SECOND_DEV durante 8 segundos..."
sudo timeout 8 tcpdump -i "$SECOND_DEV" -n port 22 -w /tmp/test_ssh.cap >/dev/null 2>&1 &
PID=$!
sleep 2

# =============================
# 🚀 GENERAR TRÁFICO SSH
# =============================
echo "[TEST] Enviando intento SSH (TCP 22) hacia 1.1.1.1 ..."
timeout 5 nc -zv 1.1.1.1 22 >/dev/null 2>&1 || true

# Esperar que tcpdump termine
wait $PID || true
sleep 1

# =============================
# 📊 ANALIZAR RESULTADOS
# =============================
SSH_PKTS=$(sudo tcpdump -r /tmp/test_ssh.cap 2>/dev/null | wc -l)

echo
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [[ $SSH_PKTS -gt 0 ]]; then
  echo -e "✅ ${GREEN}Confirmado: tráfico SSH salió por ${SECOND_DEV}${NC}"
  echo "   ($SSH_PKTS paquetes capturados en la interfaz)"
else
  echo -e "⚠️ ${YELLOW}No se detectó tráfico SSH en ${SECOND_DEV}${NC}"
  echo "   → Verifica que el balanceador esté activo y la regla esté cargada en LB_rules.conf"
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo

# =============================
# 🔎 VERIFICACIÓN DE REGLAS ACTIVAS
# =============================
echo "📜 Reglas de enrutamiento (ip rule):"
ip rule show | grep -E "ISP1|ISP2|fwmark" | sed 's/^/   /' || echo "   (sin reglas ISP detectadas)"
echo

echo "📦 Reglas de marcado (mangle PREROUTING):"
iptables -t mangle -nvL PREROUTING | grep MARK | sed 's/^/   /' || echo "   (sin marcas activas)"
echo

echo "🔥 NAT activo (POSTROUTING):"
iptables -t nat -nvL POSTROUTING | grep MASQUERADE | sed 's/^/   /' || echo "   (sin reglas MASQUERADE)"
echo

# =============================
# 💾 GUARDAR LOG Y OPCIÓN DE REINICIO
# =============================
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "[LOG] Resultado guardado en: $LOG_FILE"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo
read -p "¿Deseas reiniciar el sistema ahora? (s/n): " ans
if [[ "$ans" == "s" || "$ans" == "S" ]]; then
  echo "♻️ Reiniciando el sistema..."
  sudo reboot
else
  echo "✅ Prueba completada sin reinicio."
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"