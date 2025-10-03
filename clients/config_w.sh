#!/bin/bash

INTERFACE=$1
VLAN_ID=$2
IP=$3
GATEWAY=$4
VLAN_NAME="vlan{$VLAN_ID}"

sudo ip link set up "$INTERFACE"

sudo ip link add link "$INTERFACE" name "$VLAN_NAME" type vlan id "$VLAN_ID"
# IP (2 host) punto a punto
sudo ip addr add "${IP}/30" dev "$VLAN_NAME"

sudo ip link set up "$VLAN_NAME"

sudo ip route add default via "$GATEWAY" dev "$VLAN_NAME"

echo "Configuración hecha"

# EJECUCION
## ./config_w.sh enp1s0 40 192.168.40.2 192.168.40.1 