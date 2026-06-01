#!/bin/sh
set -e

if [ -z "$REMOTE_IP" ] || [ -z "$REMOTE_PORT" ] || [ -z "$SOURCE_PORT" ]; then
    echo "Error: REMOTE_IP, REMOTE_PORT, and SOURCE_PORT environment variables must be set."
    exit 1
fi

BIND_IP=${BIND:-0.0.0.0}

echo "Waiting for /relay directory to become writable..."
while [ ! -w /relay ]; do
    sleep 1
done

echo "Cleaning up old sockets..."
rm -f /relay/vxlan-out.sock

echo "Starting outgoing UNIX socket listener..."
# Receives packets from Squid via UDS and sends to OPNsense via UDP
socat -d0 -u UNIX-RECV:/relay/vxlan-out.sock,mode=0666,unlink-early UDP-SENDTO:$REMOTE_IP:$REMOTE_PORT &
PID_OUT=$!

echo "Waiting for Squid to create vxlan-in.sock..."
while [ ! -S /relay/vxlan-in.sock ]; do
    sleep 1
done

echo "Starting incoming UDP receiver..."
# Receives packets from OPNsense via UDP and sends to Squid via UDS
socat -d0 -u UDP-RECV:$SOURCE_PORT,bind=$BIND_IP,reuseaddr UNIX-SENDTO:/relay/vxlan-in.sock &
PID_IN=$!

graceful=false

cleanup() {
    echo "Stopping socat processes..."
    kill $PID_IN $PID_OUT 2>/dev/null
    wait $PID_IN $PID_OUT 2>/dev/null || true
    rm -f /relay/vxlan-out.sock
    if [ "$graceful" = "true" ]; then
        echo "Relay stopped successfully."
        exit 0
    else
        echo "Error: Relay stopped unexpectedly!"
        exit 1
    fi
}

trap 'graceful=true; cleanup' INT TERM

echo "VXLAN relay setup complete. Monitoring..."

# Monitor processes
while kill -0 $PID_IN 2>/dev/null && kill -0 $PID_OUT 2>/dev/null; do
    sleep 1
done

cleanup
