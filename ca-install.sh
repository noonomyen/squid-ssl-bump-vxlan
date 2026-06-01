#!/bin/sh
set -e

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: This script must be run as root or via sudo!"
    exit 1
fi

SERVER="__SQUID_CA_URL__"

if command -v curl >/dev/null 2>&1; then
    if ! curl -s --connect-timeout 5 --max-time 10 "$SERVER/health" | grep -q "OK"; then
        echo "Connectivity check failed. Cannot access $SERVER"
        exit 1
    fi
else
    echo "curl is not installed. Please install curl package."
    exit 1
fi

if [ -f /etc/os-release ]; then
    . /etc/os-release
    case "$ID" in
        alpine|debian|ubuntu)
            if command -v update-ca-certificates >/dev/null 2>&1; then
                mkdir -p /usr/local/share/ca-certificates
                curl -s --connect-timeout 5 --max-time 10 -o /usr/local/share/ca-certificates/squid-ca.crt "$SERVER/squid-ca.crt"
                # alpine '--fresh' option is not available.
                update-ca-certificates --fresh
            else
                echo "update-ca-certificates is not installed. Please install ca-certificates package."
                exit 1
            fi
            ;;
        *)
            echo "Unsupported OS: $ID"
            exit 1
            ;;
    esac
else
    echo "Cannot determine OS type. /etc/os-release not found."
    exit 1
fi
