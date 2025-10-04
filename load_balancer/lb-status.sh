#!/bin/bash
echo "=== Estado del Balanceador ==="
pgrep -a load-balancer.sh || echo "❌ Demonio no corriendo"
echo
echo "IP rules activas:"
ip rule show | grep -E 'fwmark|ISP'
echo
echo "Rutas por defecto:"
ip route show table main | grep default
echo
echo "Tablas ISP:"
ip route show table ISP1
ip route show table ISP2
echo
echo "Estado interfaces:"
ip -br a show | grep -E 'enx|eno'
echo
echo "iptables mangle PREROUTING:"
sudo iptables -t mangle -L PREROUTING -v -n --line-numbers | head -n 10