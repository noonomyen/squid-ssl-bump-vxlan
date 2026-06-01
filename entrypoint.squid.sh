#!/bin/sh
set -e


if [ ! -d /cert ]; then
    echo "Error: /cert not found. Please map a volume to share CA cert with Nginx."
    exit 1
fi

chown -R squid:squid /var/lib/squid /var/log/squid /var/cache/squid

if [ -z "$(ls -A /etc/squid/ssl 2>/dev/null)" ]; then
    echo "Generating CA certificate and key for Squid..."

    mkdir -p /etc/squid/ssl

    openssl req -x509 -new -nodes -newkey rsa:4096 \
        -keyout /etc/squid/ssl/squid-ca.key \
        -out /etc/squid/ssl/squid-ca.crt \
        -days 3650 \
        -subj "/CN=Squid Proxy CA" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -addext "subjectKeyIdentifier=hash"

    cat /etc/squid/ssl/squid-ca.crt /etc/squid/ssl/squid-ca.key > /etc/squid/ssl/squid.pem

    chmod 644 /etc/squid/ssl/squid-ca.crt
    cp /etc/squid/ssl/squid-ca.crt /cert/squid-ca.crt
    chown squid:squid /etc/squid/ssl/*
    chmod 600 /etc/squid/ssl/squid-ca.key /etc/squid/ssl/squid.pem

    mkdir -p /var/lib/squid
    rm -rf /var/lib/squid/ssl_db
    /usr/lib/squid/security_file_certgen -c -s /var/lib/squid/ssl_db -M 8MB
    chown -R squid:squid /var/lib/squid/ssl_db
else
    echo "CA certificate and key already exist. Skipping generation."
fi

rm -rf /var/run/squid.pid

if [ -z "$VXLAN_VNI" ] || [ -z "$TUNNEL_SUBNET" ] || [ -z "$SQUID_TUNNEL_IP" ] || [ -z "$REMOTE_TUNNEL_IP" ] || [ -z "$REMOTE_NETWORK" ]; then
    echo "Error: VXLAN_VNI, TUNNEL_SUBNET, SQUID_TUNNEL_IP, REMOTE_TUNNEL_IP, and REMOTE_NETWORK environment variables must be set for VXLAN configuration."
    exit 1
fi

echo "Setting up UNIX socket permissions and cleanup..."
mkdir -p /relay
chmod 777 /relay
rm -f /relay/vxlan-in.sock

echo "Assigning VTEP IP addresses and routing..."
ip addr add 127.0.0.2/32 dev lo || true

graceful=false

cleanup() {
    graceful=true
    echo "Stopping services..."
    kill $SQUID_PID $PID_IN $PID_OUT $PID_NGINX_RELAY 2>/dev/null || true
    killall socat 2>/dev/null || true
    wait $SQUID_PID $PID_IN $PID_OUT $PID_NGINX_RELAY 2>/dev/null || true
    rm -f /relay/vxlan-in.sock
    exit 0
}

cleanup_crash() {
    echo "Stopping helper services due to Squid crash..."
    kill $PID_IN $PID_OUT $PID_NGINX_RELAY 2>/dev/null || true
    killall socat 2>/dev/null || true
    rm -f /relay/vxlan-in.sock
    exit 1
}

trap 'graceful=true; cleanup' INT TERM

run_in() {
    while [ "$graceful" = "false" ]; do
        socat -d0 -u UNIX-RECV:/relay/vxlan-in.sock,mode=0666,unlink-early UDP-SENDTO:127.0.0.1:10000,bind=127.0.0.2 || true
        sleep 1
    done
}

run_out() {
    while [ "$graceful" = "false" ]; do
        socat -d0 -u UDP-RECV:10002,bind=127.0.0.2,reuseaddr UNIX-SENDTO:/relay/vxlan-out.sock || true
        sleep 1
    done
}

run_nginx() {
    while [ "$graceful" = "false" ]; do
        socat -d0 TCP-LISTEN:3129,fork,reuseaddr TCP:nginx:80 || true
        sleep 1
    done
}

echo "Starting incoming socket forwarder loop..."
run_in &
PID_IN=$!

echo "Waiting for Relay to create vxlan-out.sock..."
while [ ! -S /relay/vxlan-out.sock ] && [ "$graceful" = "false" ]; do
    sleep 1
done

echo "Starting outgoing socket forwarder loop..."
run_out &
PID_OUT=$!

echo "Setting up VXLAN interface..."
ip link add vxlan-opn type vxlan id $VXLAN_VNI local 127.0.0.1 remote 127.0.0.2 dstport 10000 nolocalbypass
ip link set dev vxlan-opn address 02:00:10:00:99:01
ip link set vxlan-opn up

echo "Configuring tc to redirect outgoing VXLAN packets on lo egress to avoid driver conflict..."
tc qdisc add dev lo root handle 1: prio || true
tc filter add dev lo parent 1: protocol ip prio 1 u32 \
    match ip protocol 17 0xff \
    match ip dst 127.0.0.2/32 \
    match ip dport 10000 0xffff \
    action pedit ex munge udp dport set 10002 pipe \
    action csum udp

echo "Disabling Tx/Rx checksum offloading to prevent packet drops..."
ethtool -K vxlan-opn tx off rx off || true
ethtool -K eth0 tx off rx off || true

ip addr add $SQUID_TUNNEL_IP/$TUNNEL_SUBNET dev vxlan-opn
ip route add $REMOTE_NETWORK via $REMOTE_TUNNEL_IP dev vxlan-opn

iptables -t nat -A PREROUTING -i vxlan-opn -p tcp --dport 80 -j REDIRECT --to-ports 3126
iptables -t nat -A PREROUTING -i vxlan-opn -p tcp --dport 443 -j REDIRECT --to-ports 3127
iptables -t nat -A PREROUTING -i vxlan-opn -p tcp --dport 3128 -j REDIRECT --to-ports 3128
iptables -t nat -A PREROUTING -i vxlan-opn -p tcp --dport 3129 -j REDIRECT --to-ports 3129

echo "Applying TCP MSS clamping to prevent VXLAN MTU blackholes..."
iptables -t mangle -A POSTROUTING -o vxlan-opn -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

echo "Starting Nginx port 3129 forwarder loop..."
run_nginx &
PID_NGINX_RELAY=$!

if [ ! -d /var/cache/squid/00 ]; then
    echo "Initializing Squid cache directories..."
    squid -z -N -f /etc/squid/squid.conf
fi

echo "VXLAN interface setup complete. Starting Squid..."
"$@" &
SQUID_PID=$!

while kill -0 $SQUID_PID 2>/dev/null; do
    sleep 1
done

if [ "$graceful" = "false" ]; then
    echo "Error: Squid stopped unexpectedly!"
    cleanup_crash
else
    cleanup
fi
