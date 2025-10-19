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

#IP (254 host)
sudo ip addr add "${IP}/24" dev "$VLAN_NAME"

sudo ip link set up "$VLAN_NAME"

#GATEWAY
sudo ip route add default via "$GATEWAY" dev "$VLAN_NAME"

echo "Configuracion hecha"

# Ejecuciones
## Client1 -> ./config_c.sh enp2s0 20 192.168.20.2 192.168.20.1
## Client2 -> ./config_c.sh enp2s0 20 192.168.20.3 192.168.20.1
## Client3 -> ./config_c.sh enp2s0 20 192.168.20.4 192.168.20.1