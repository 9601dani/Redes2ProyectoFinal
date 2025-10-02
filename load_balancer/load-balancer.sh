#!/bin/bash
set -euo pipefail
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTDIR/config/vars.conf"

# ───────────────────────────────
# Función: calcular pesos (bandwidth.conf)
# ───────────────────────────────
get_weights() {
  UP1=$(grep -E '^ISP1' "$SCRIPTDIR/config/bandwidth.conf" | awk -F',' '{gsub(/ /,"",$2); print $2}')
  UP2=$(grep -E '^ISP2' "$SCRIPTDIR/config/bandwidth.conf" | awk -F',' '{gsub(/ /,"",$2); print $2}')
  if [[ -z "$UP1" || -z "$UP2" ]]; then
    echo "Error leyendo bandwidth.conf" >&2
    exit 1
  fi
  TOTAL=$((UP1 + UP2))
  FIRST_W=$(( (UP1 * 100) / TOTAL ))
  SECOND_W=$(( (UP2 * 100) / TOTAL ))
  [[ "$FIRST_W" -lt 1 ]] && FIRST_W=1
  [[ "$SECOND_W" -lt 1 ]] && SECOND_W=1
}

# ───────────────────────────────
# Función: test de conectividad
# ───────────────────────────────
test_path() {
    local GW=$1
    local DEV=$2
    local TEST_IPS=("8.8.8.8" "1.1.1.1" "9.9.9.9")  # varios para redundancia

    # 1) Probar el gateway
    if ! ping -I "$DEV" -c1 -W1 "$GW" > /dev/null 2>&1; then
        echo 1    # gateway caído
        return
    fi

    # 2) Probar salida a Internet (si al menos uno responde => OK)
    for IP in "${TEST_IPS[@]}"; do
        if ping -I "$DEV" -c1 -W1 "$IP" > /dev/null 2>&1; then
            echo 0    # Internet OK
            return
        fi
    done

    echo 1   # Gateway bien, pero sin Internet
}

# ───────────────────────────────
# Función: actualizar tabla de rutas
# ───────────────────────────────
update_table_default() {
  table=$1; gw=$2; dev=$3
  ip route replace default via "$gw" dev "$dev" table "$table"
}

# ───────────────────────────────
# Función: aplicar multipath (balanceo)
# ───────────────────────────────
apply_multipath_main() {
  w1=$1; w2=$2
  ip route replace default \
    nexthop via "$FIRST_GATEWAY" dev "$FIRST_DEV" weight "$w1" \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight "$w2"
}

# ───────────────────────────────
# LOOP PRINCIPAL
# ───────────────────────────────
while true; do
  get_weights

  FIRST_UP=1; SECOND_UP=1
  test_path "$FIRST_GATEWAY" "$FIRST_DEV" || FIRST_UP=0
  test_path "$SECOND_GATEWAY" "$SECOND_DEV" || SECOND_UP=0

  if [[ $FIRST_UP -eq 1 && $SECOND_UP -eq 1 ]]; then
    # Ambos ISPs activos → multipath balanceado
    update_table_default 1 "$FIRST_GATEWAY" "$FIRST_DEV"
    update_table_default 2 "$SECOND_GATEWAY" "$SECOND_DEV"
    apply_multipath_main "$FIRST_W" "$SECOND_W"
    logger -t load-balancer "✅ Ambos ISPs activos. Multipath aplicado: $FIRST_DEV($FIRST_W) / $SECOND_DEV($SECOND_W)"

  elif [[ $FIRST_UP -eq 1 && $SECOND_UP -eq 0 ]]; then
    # Solo ISP1 disponible
    update_table_default 1 "$FIRST_GATEWAY" "$FIRST_DEV"
    update_table_default 2 "$FIRST_GATEWAY" "$FIRST_DEV"
    ip route replace default via "$FIRST_GATEWAY" dev "$FIRST_DEV"
    logger -t load-balancer "⚠️ Solo ISP1 disponible. Todo el tráfico por $FIRST_DEV"

  elif [[ $FIRST_UP -eq 0 && $SECOND_UP -eq 1 ]]; then
    # Solo ISP2 disponible
    update_table_default 1 "$SECOND_GATEWAY" "$SECOND_DEV"
    update_table_default 2 "$SECOND_GATEWAY" "$SECOND_DEV"
    ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV"
    logger -t load-balancer "⚠️ Solo ISP2 disponible. Todo el tráfico por $SECOND_DEV"

  else
    logger -t load-balancer "🚨 Ningún ISP disponible (ni gateway ni Internet). Revisar enlaces."
  fi

  sleep 5
done