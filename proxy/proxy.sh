#!/bin/bash

ip route del default
ip route add default via 10.1.2.2
ip route add 192.168.40.0/30 via 10.1.1.1 dev enp55s0
ip route add 192.168.30.0/30 via 10.1.1.1 dev enp55s0

sysctl -w net.ipv4.ip_forward=1
