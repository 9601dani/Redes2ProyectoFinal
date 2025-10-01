#!/bin/bash
set -e

BASE="/home/debian/Redes2ProyectoFinal/load_balancer"

echo "[LB] Aplicando configuración base..."
sudo "$BASE/new-load-conf.sh"

echo "[LB] Iniciando demonio de balanceo..."
nohup sudo "$BASE/load-balancer.sh" >"$BASE/load-balancer.log" 2>&1 &

echo "[LB] Balanceador corriendo en background. Log: $BASE/load-balancer.log"
