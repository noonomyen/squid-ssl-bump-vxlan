#!/bin/sh
set -e

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: This script must be run as root or via sudo!"
    exit 1
fi

if [ -f /etc/os-release ]; then
    . /etc/os-release
    case "$ID" in
        alpine)
            if command -v update-ca-certificates >/dev/null 2>&1; then
                rm -rf /usr/local/share/ca-certificates/squid-ca.crt
                update-ca-certificates
            else
                echo "update-ca-certificates is not installed. Please install ca-certificates package."
                exit 1
            fi
            ;;
        debian|ubuntu)
            if command -v update-ca-certificates >/dev/null 2>&1; then
                rm -rf /usr/local/share/ca-certificates/squid-ca.crt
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
