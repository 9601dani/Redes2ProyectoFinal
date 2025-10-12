#!/bin/bash

INTERFACE=enx00e04c36008b
INTERFACE2=enx00e04c36037b
VLAN_CONFIG=/etc/router-config/VLANs.conf

echo "Levantando la interfaz $INTERFACE"
sudo ip link set up $INTERFACE

echo "Habilitar IP Forwarding"
sudo sysctl -w net.ipv4.ip_forward=1

echo "Configurando interfaz $INTERFACE2"
sudo ip link set up $INTERFACE2
sudo ip addr add 10.1.1.1/30 dev $INTERFACE2

echo "Leyendo configuración de VLANs desde $VLAN_CONFIG"

# Verificar si el archivo existe
if [ ! -f "$VLAN_CONFIG" ]; then
    echo "ERROR: Archivo $VLAN_CONFIG no encontrado"
    exit 1
fi

echo "Configurando VLANs..."
counter=1
while IFS= read -r line; do
    # Ignorar líneas vacías y comentarios
    [[ -z $line || $line =~ ^[[:space:]]*# ]] && continue
    
    # Leer ID_VLAN, nombre de interfaz e IP
    read -r vlan_id vlan_name vlan_ip <<< "$line"
    
    # Validar que tenemos todos los valores
    if [[ -z $vlan_id || -z $vlan_name || -z $vlan_ip ]]; then
        continue
    fi
    
    echo ""
    echo "[$counter] Configurando VLAN $vlan_id:"
    echo "    - Nombre: $vlan_name"
    echo "    - IP: $vlan_ip"
    
    # Crear la VLAN
    sudo ip link add link $INTERFACE name $vlan_name type vlan id $vlan_id
    
    # Asignar IP
    sudo ip addr add $vlan_ip dev $vlan_name
    
    # Levantar interfaz
    sudo ip link set up $vlan_name
    
    echo "    ✓ Completado"
    counter=$((counter + 1))
    
done < "$VLAN_CONFIG"

echo ""
echo "Configurar default via"
sudo ip route del default 2>/dev/null
sudo ip route add default via 10.1.1.2 dev $INTERFACE2

echo ""
echo "==================================="
echo "Configuración completada exitosamente"
echo "==================================="