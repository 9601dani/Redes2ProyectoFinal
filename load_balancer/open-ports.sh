#!/bin/bash
set -euo pipefail

echo "[FIREWALL] 🔓 Habilitando puertos 22 (SSH), 10050 y 10051 (Zabbix Agent/Server) para cualquier origen..."

# Establecer políticas predeterminadas en ACCEPT
iptables -P INPUT ACCEPT
iptables -P OUTPUT ACCEPT
iptables -P FORWARD ACCEPT

# Limpiar reglas duplicadas para evitar conflictos
iptables -D INPUT -p tcp --dport 22 -j ACCEPT 2>/dev/null || true
iptables -D INPUT -p tcp --dport 10050 -j ACCEPT 2>/dev/null || true
iptables -D INPUT -p tcp --dport 10051 -j ACCEPT 2>/dev/null || true

# Aceptar tráfico ya establecido (respuestas)
iptables -C INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
iptables -I INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# Aceptar todo el tráfico entrante a SSH (22)
iptables -I INPUT -p tcp --dport 22 -j ACCEPT

# Aceptar todo el tráfico entrante a Zabbix Agent (10050)
iptables -I INPUT -p tcp --dport 10050 -j ACCEPT

# Aceptar todo el tráfico entrante a Zabbix Server (10051)
iptables -I INPUT -p tcp --dport 10051 -j ACCEPT

echo "[FIREWALL] ✅ Puertos 22, 10050 y 10051 abiertos sin restricción ni filtrado."