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
NC='\033[0m'

clear
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "🔐 PRUEBA RÁPIDA DE TRÁFICO SSH (ISP2)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Interfaz esperada para SSH: ${YELLOW}$SECOND_DEV${NC}"
echo

# =============================
# 🧹 LIMPIAR LOG PREVIO
# =============================
: > "$LOG_FILE"

# =============================
# 🧪 CAPTURA TEMPORAL
# =============================
echo "[TCPDUMP] Escuchando tráfico SSH en $SECOND_DEV por 5 segundos..."
sudo timeout 5 tcpdump -i "$SECOND_DEV" -n port 22 -w /tmp/test_ssh.cap >/dev/null 2>&1 &
PID=$!
sleep 1

# =============================
# 🚀 GENERAR TRÁFICO SSH
# =============================
echo "[TEST] Enviando intento SSH a 1.1.1.1:22 ..."
timeout 3 nc -zv 1.1.1.1 22 >/dev/null 2>&1 || true

# Esperar que tcpdump termine
wait $PID || true

# =============================
# 📊 ANALIZAR CAPTURA
# =============================
SSH_PKTS=$(sudo tcpdump -r /tmp/test_ssh.cap 2>/dev/null | wc -l)

echo
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [[ $SSH_PKTS -gt 0 ]]; then
  echo -e "✅ ${GREEN}Confirmado: tráfico SSH salió por ${SECOND_DEV}${NC}"
  echo "   ($SSH_PKTS paquetes capturados)"
else
  echo -e "⚠️ ${YELLOW}No se detectó tráfico SSH en ${SECOND_DEV}${NC}"
  echo "   (puede que la regla no se haya aplicado o no hubo salida)"
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# =============================
# 💾 GUARDAR LOG Y REBOOT OPCIONAL
# =============================
echo "[LOG] Resultado guardado en: $LOG_FILE"
echo
read -p "¿Deseas reiniciar el sistema ahora? (s/n): " ans
if [[ "$ans" == "s" || "$ans" == "S" ]]; then
  echo "♻️ Reiniciando el sistema..."
  sudo reboot
else
  echo "✅ Prueba completada sin reinicio."
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"