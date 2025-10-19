#!/bin/bash

INTERFACE=$1
VLAN_ID=$2
IP=$3
GATEWAY=$4
VLAN_NAME="vlan${VLAN_ID}"

#Levantar interfaz
sudo ip link set up "$INTERFACE"

#VLANS
sudo ip link add link "$INTERFACE" name "$VLAN_NAME" type vlan id "$VLAN_ID"

#IP (6 host)
sudo ip addr add "${IP}/29" dev "$VLAN_NAME"

sudo ip link set up "$VLAN_NAME"

#GATEWAY
sudo ip route add default via "$GATEWAY" dev "$VLAN_NAME"

echo "Configuracion hecha"

# EJECUCION
## Admin -> ./config_a.sh enp2s0 10 192.168.10.2 192.168.10.1
