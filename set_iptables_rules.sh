#!/bin/bash
set -euo pipefail

# Usage: set_ipv4_firewall.sh <trusted-ssh-ip>
# Hardens iptables/ip6tables on an Ubuntu 24.04 VM.
#   - SSH (22/tcp) is reachable only from the trusted IPv4 address.
#   - IPv6 is blocked entirely.
#   - HTTP/HTTPS are not opened here: Docker publishes them and manages its own rules.
# Must be run as root. Existing filter rules are flushed and replaced.

if [[ $EUID -ne 0 ]]; then
    echo "Error: this script must be run as root." >&2
    exit 1
fi

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <trusted-ssh-ip>" >&2
    exit 1
fi

TRUSTED_IP="$1"

# Validate the IP address format
OCTET='(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
if ! [[ "$TRUSTED_IP" =~ ^($OCTET\.){3}$OCTET$ ]]; then
    echo "Error: '$TRUSTED_IP' is not a valid single IPv4 address." >&2
    exit 1
fi

# Check prerequisites before touching any rules
if ! command -v ip6tables &>/dev/null; then
    echo "Error: ip6tables not found; IPv6 cannot be blocked. Install the iptables package." >&2
    exit 1
fi

# Open policies before flushing so a re-run cannot lock out SSH while rules are rebuilt
iptables -P INPUT ACCEPT
iptables -P FORWARD ACCEPT
iptables -P OUTPUT ACCEPT
iptables -F
iptables -X

# Allow loopback interface
iptables -A INPUT -i lo -j ACCEPT

# Allow established and related sessions (stateful tracking)
iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# Drop invalid packets
iptables -A INPUT -m conntrack --ctstate INVALID -j DROP

# Drop NEW TCP packets that do not start with SYN (spoofed or out-of-state traffic)
iptables -A INPUT -p tcp ! --syn -m conntrack --ctstate NEW -j DROP

# Drop malformed TCP packets (commonly used in port scans and exploits)
iptables -A INPUT -p tcp --tcp-flags ALL NONE -j DROP        # Null packet
iptables -A INPUT -p tcp --tcp-flags ALL ALL -j DROP         # XMAS packet
iptables -A INPUT -p tcp --tcp-flags SYN,FIN SYN,FIN -j DROP
iptables -A INPUT -p tcp --tcp-flags SYN,RST SYN,RST -j DROP

# OCI: allow the instance metadata service (169.254.169.254) used by oracle-cloud-agent
iptables -A INPUT -s 169.254.169.254/32 -j ACCEPT

# Allow ICMP echo-request (ping), rate-limited to mitigate flood attempts
iptables -A INPUT -p icmp --icmp-type echo-request -m limit --limit 1/s --limit-burst 5 -j ACCEPT

# SSH: allow only from trusted IP, block all others
iptables -A INPUT -p tcp --dport 22 -s "$TRUSTED_IP" -j ACCEPT
iptables -A INPUT -p tcp --dport 22 -j DROP

# Log dropped INPUT packets (rate-limited); LOG is non-terminating, so the policy still drops them
iptables -A INPUT -m limit --limit 5/min --limit-burst 10 -j LOG --log-prefix "IPT-INPUT-DROP: " --log-level 4

# Set default policies last (after all ACCEPT rules) to avoid lockout on error
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT ACCEPT

# IPv6: block entirely, since no service uses it. Outbound traffic is REJECTed
# rather than silently dropped so clients fail fast instead of hanging.
ip6tables -F
ip6tables -X
ip6tables -A INPUT -i lo -j ACCEPT
ip6tables -A OUTPUT -o lo -j ACCEPT
ip6tables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
ip6tables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
ip6tables -A INPUT -j DROP
ip6tables -A FORWARD -j DROP
ip6tables -A OUTPUT -j REJECT
ip6tables -P INPUT DROP
ip6tables -P FORWARD DROP
ip6tables -P OUTPUT DROP

# Persist rules across reboots
mkdir -p /etc/iptables
if command -v netfilter-persistent &>/dev/null; then
    netfilter-persistent save
else
    iptables-save > /etc/iptables/rules.v4
    ip6tables-save > /etc/iptables/rules.v6
fi

# Docker's iptables chains were removed by the flush above; restart it so published ports work
if systemctl is-active --quiet docker 2>/dev/null; then
    echo "Warning: Docker is running. Run 'systemctl restart docker' to restore its firewall rules." >&2
fi
