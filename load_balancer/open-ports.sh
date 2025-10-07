#!/bin/bash
set -euo pipefail

echo "[FIREWALL] 🔓 Habilitando puertos 22 (SSH) y 10050 (Zabbix Agent) para cualquier origen..."

# Aceptar tráfico ya establecido (respuestas)
iptables -C INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# Aceptar todo el tráfico entrante a SSH (22)
iptables -C INPUT -p tcp --dport 22 -j ACCEPT 2>/dev/null || \
iptables -A INPUT -p tcp --dport 22 -j ACCEPT

# Aceptar todo el tráfico entrante a Zabbix Agent (10050)
iptables -C INPUT -p tcp --dport 10050 -j ACCEPT 2>/dev/null || \
iptables -A INPUT -p tcp --dport 10050 -j ACCEPT

# Aceptar todo el tráfico de salida
iptables -C OUTPUT -j ACCEPT 2>/dev/null || \
iptables -A OUTPUT -j ACCEPT

echo "[FIREWALL] ✅ Puertos 22 y 10050 abiertos sin restricción."