#!/bin/bash

source scripts/vars.conf
source scripts/bandwidth.conf

# Función para calcular pesos desde bandwidth.conf
get_weights() {
    UP1=$(grep ISP1 scripts/bandwidth.conf | cut -d',' -f2 | tr -d ' ')
    UP2=$(grep ISP2 scripts/bandwidth.conf | cut -d',' -f2 | tr -d ' ')
    TOTAL=$((UP1 + UP2))
    FIRST_W=$(( (UP1 * 10) / TOTAL ))
    SECOND_W=$(( (UP2 * 10) / TOTAL ))
}

# Test de conectividad
test_path() {
    if ping -c 1 -W 1 $1 > /dev/null 2>&1; then
        echo 0
    else
        echo 1
    fi
}

set_path() {
    ip route replace default via $1 dev $2
}

while true; do
    get_weights
    FIRST_PATH_STATUS=$(test_path $FIRST_GATEWAY)
    SECOND_PATH_STATUS=$(test_path $SECOND_GATEWAY)

    if [[ $FIRST_PATH_STATUS -eq 0 && $SECOND_PATH_STATUS -eq 0 ]]; then
        ip route replace default \
          nexthop via $FIRST_GATEWAY dev $FIRST_DEV weight $FIRST_W \
          nexthop via $SECOND_GATEWAY dev $SECOND_DEV weight $SECOND_W
    elif [[ $FIRST_PATH_STATUS -eq 0 ]]; then
        set_path $FIRST_GATEWAY $FIRST_DEV
    elif [[ $SECOND_PATH_STATUS -eq 0 ]]; then
        set_path $SECOND_GATEWAY $SECOND_DEV
    else
        echo "Error: Ninguna ruta disponible" | logger
    fi

    sleep 5
done
