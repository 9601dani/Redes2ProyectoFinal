
#!/bin/bash

INTERFACE=enx00e04c36008b
INTERFACE2=enx00e04c36037b

echo "Levantando la interfaz $INTERFACE"
sudo ip link set up $INTERFACE

echo "Habilitar IP Forwarding"
sudo sysctl -w net.ipv4.ip_forward=1

echo "Configurando interfaz $INTERFACE2"
sudo ip link set up $INTERFACE2
sudo ip addr add 10.1.1.1/30 dev $INTERFACE2

echo "Creando VLANs en la interfaz"
sudo ip link add link $INTERFACE name vlan10 type vlan id 10
sudo ip link add link $INTERFACE name vlan20 type vlan id 20
sudo ip link add link $INTERFACE name vlan30 type vlan id 30
sudo ip link add link $INTERFACE name vlan40 type vlan id 40

echo "Asignando direcciones ip a cada VLAN"
sudo ip addr add 192.168.10.1/29 dev vlan10
sudo ip addr add 192.168.20.1/24 dev vlan20
sudo ip addr add 192.168.30.1/30 dev vlan30
sudo ip addr add 192.168.40.1/30 dev vlan40

echo "Levantando las interfaces de las VLANs"
sudo ip link set up vlan10
sudo ip link set up vlan20
sudo ip link set up vlan30
sudo ip link set up vlan40

echo "Configurar default via"
sudo ip route del default
sudo ip route add default via 10.1.1.2 dev $INTERFACE2

echo "Configuracion completada"



