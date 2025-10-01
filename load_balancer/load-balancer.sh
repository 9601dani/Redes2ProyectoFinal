#!/bin/bash
set -euo pipefail
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTDIR/config/vars.conf"

get_weights() {
  UP1=$(grep -E '^ISP1' "$SCRIPTDIR/config/bandwidth.conf" | awk -F',' '{gsub(/ /,"",$2); print $2}')
  UP2=$(grep -E '^ISP2' "$SCRIPTDIR/config/bandwidth.conf" | awk -F',' '{gsub(/ /,"",$2); print $2}')
  [[ -z "$UP1" || -z "$UP2" ]] && { echo "Error leyendo bandwidth.conf"; exit 1; }
  TOTAL=$((UP1 + UP2))
  FIRST_W=$(( (UP1 * 100) / TOTAL ))
  SECOND_W=$(( (UP2 * 100) / TOTAL ))
  [[ "$FIRST_W" -lt 1 ]]  && FIRST_W=1
  [[ "$SECOND_W" -lt 1 ]] && SECOND_W=1
}

test_path(){ ping -c1 -W1 "$1" > /dev/null 2>&1; }

update_table_default(){ ip route replace default via "$2" dev "$3" table "$1"; }

apply_multipath(){
  ip route replace default \
    nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight "$1" \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight "$2"
}

FIRST_TABLE=1
SECOND_TABLE=2

while true; do
  get_weights
  FIRST_UP=0; SECOND_UP=0
  test_path "$FIRST_GATEWAY"  && FIRST_UP=1
  test_path "$SECOND_GATEWAY" && SECOND_UP=1

  if [[ $FIRST_UP -eq 1 && $SECOND_UP -eq 1 ]]; then
    update_table_default $FIRST_TABLE  "$FIRST_GATEWAY"  "$FIRST_DEV"
    update_table_default $SECOND_TABLE "$SECOND_GATEWAY" "$SECOND_DEV"
    apply_multipath "$FIRST_W" "$SECOND_W"
    logger -t load-balancer "ISPs UP. ECMP: $FIRST_DEV($FIRST_W) / $SECOND_DEV($SECOND_W)"
  elif [[ $FIRST_UP -eq 1 ]]; then
    update_table_default $FIRST_TABLE  "$FIRST_GATEWAY"  "$FIRST_DEV"
    update_table_default $SECOND_TABLE "$FIRST_GATEWAY"  "$FIRST_DEV"
    ip route replace default via "$FIRST_GATEWAY" dev "$FIRST_DEV"
    logger -t load-balancer "Solo ISP1 UP → todo por $FIRST_DEV"
  elif [[ $SECOND_UP -eq 1 ]]; then
    update_table_default $FIRST_TABLE  "$SECOND_GATEWAY" "$SECOND_DEV"
    update_table_default $SECOND_TABLE "$SECOND_GATEWAY" "$SECOND_DEV"
    ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV"
    logger -t load-balancer "Solo ISP2 UP → todo por $SECOND_DEV"
  else
    logger -t load-balancer "Ambos ISPs caídos. Revisar."
  fi

  sleep 5
done
