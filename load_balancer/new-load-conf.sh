#!/bin/bash
source scripts/vars.conf

# Limpiar rutas previas
ip route flush table 1
ip route flush table 2

# Cargar tabla de rutas por ISP
ip route add default via $FIRST_GATEWAY dev $FIRST_DEV table 1
ip route add default via $SECOND_GATEWAY dev $SECOND_DEV table 2

# Reglas de enrutamiento por IP origen
ip rule add from $SUBRED_I table 1 priority 100
ip rule add from $SUBRED_I table 2 priority 200

# Ruta interna
ip route add $SUBRED_I via $IF_FIREWALL
