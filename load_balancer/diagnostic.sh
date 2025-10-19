#!/bin/bash
echo "=== DIAGNÓSTICO COMPLETO ==="

echo -e "\n1. IP Forwarding:"
cat /proc/sys/net/ipv4/ip_forward

echo -e "\n2. Rutas por defecto:"
ip route show | grep default

echo -e "\n3. NAT configurado:"
sudo iptables -t nat -L POSTROUTING -n -v | grep MASQUERADE

echo -e "\n4. Conectividad ISP1:"
ping -c 2 -I enx00e04c680013 8.8.8.8

echo -e "\n5. Conectividad ISP2:"
ping -c 2 -I eno2 8.8.8.8

echo -e "\n6. Reglas de mangle para clientes:"
sudo iptables -t mangle -L PREROUTING -n -v | grep "192.168"

echo -e "\n7. Reglas de ruteo por marca:"
ip rule show | grep -E "60|61"