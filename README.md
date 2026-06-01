# squid-ssl-bump-vxlan

**Squid caching proxy with SSL bump, bridged into isolated networks via VXLAN tunnel.**

## The Backstory & The Problem

This project was originally born out of a need to optimize a small server cluster operating on a slow internet connection. When multiple nodes in the cluster requested the exact same external assets (like OS updates, packages, or common scripts), it wasted valuable bandwidth.

The most basic and transparent solution was to implement a **caching proxy with transparent SSL bumping**, pushing the CA certificate to all nodes for a seamless experience.

While routers like OPNsense and pfSense already have built-in plugins for Squid caching, my specific requirement was to **run the proxy on a completely separate host**. I wanted to keep the router's primary responsibilities clean and avoid modifying or heavily loading the router's core system.

However, a critical technical hurdle arises when setting up a transparent proxy on a separate machine from the router: **The `SO_ORIGINAL_DST` limitation.**

When Squid operates in intercept mode (Transparent SSL Bump), it relies on a kernel-level socket option called `SO_ORIGINAL_DST` to determine the true, original destination IP address of the client's request before any NAT occurred. 
If you simply DNAT (Port Forward) traffic from your edge router directly to the Squid server's IP, the `SO_ORIGINAL_DST` becomes the Squid server itself. Squid loses the original destination, causing a routing loop where it tries to connect to itself, eventually resulting in an error.

## The Solution: VXLAN Tunneling

To preserve the `SO_ORIGINAL_DST`, the traffic must arrive at the Squid server's kernel natively, as if Squid were the router itself. 

While there are many tunneling protocols, **VXLAN** was chosen for its simplicity. Because it operates over Layer 4 (UDP), it is relatively easy to manipulate and pass through a userland proxy if needed. By extending a VXLAN tunnel from the router directly into the Squid environment, the proxy receives the raw packets, allowing the local iptables rules to correctly capture the `SO_ORIGINAL_DST`.

## Architecture: Why the separated `relay` container?

To make this work, Squid requires complex `iptables` rules for VXLAN termination and traffic redirection (`REDIRECT` targets). 

While it is entirely possible to run Squid with `network_mode: host` and manage these rules directly on the host's network namespace (or create custom network namespaces manually), doing so risks creating a messy and potentially destructive situation for the host's primary networking rules.

To keep things clean, safe, and easily manageable by Docker, we decided to **isolate Squid within its own container network namespace**. 
Because Docker's standard bridge networks drop external VXLAN traffic, we introduced a **userland proxy (the `relay` container)**. 

```mermaid
graph TD
    Client -->|HTTP/HTTPS| Router[Edge Router / OPNsense]
    Router -->|VXLAN UDP 14789| Host_Port[Docker Host]
    
    subgraph Docker Stack
        Host_Port -->|UDP| Relay[Relay Container<br/>network_mode: host]
        Relay -->|socat UDP to UDS| Sock_IN[/relay/vxlan-in.sock/]
        
        Sock_IN -->|socat UDS to UDP| Kernel[Squid Container<br/>Isolated Namespace]
        Kernel -->|Linux VXLAN| IF[Interface: vxlan-opn]
        IF -->|iptables REDIRECT| Squid[Squid Process<br/>Ports 3126/3127]
    end
    
    Squid -->|Fetch & Cache| Internet((Internet))
```

The `relay` container runs in the host network, catches the UDP VXLAN packets, and shunts them through a UNIX socket into the isolated Squid container. Inside the Squid container, the traffic is reconstituted, sent to the VXLAN interface, and correctly processed by isolated `iptables` rules. When the container stops, the rules disappear cleanly.

**Why use UNIX Domain Sockets?**
Because the `relay` container operates in `network_mode: host` to capture external UDP traffic, it loses access to Docker's internal DNS and cannot communicate with the `squid` container via standard hostnames. UNIX Domain Sockets solve this elegantly by providing Inter-Process Communication (IPC) via a shared filesystem volume (`/relay`), eliminating the need to manage or hardcode internal IP addresses between the isolated network namespaces.

> **Disclaimer:** If you truly want to run this in `network_mode: host` for maximum performance, writing the iptables rules yourself directly on your host is the best answer. Avoid running this script's specific setup directly on your host machine to prevent iptables rule conflicts.

## Client CA Installation

To allow SSL Bumping, client nodes must install the generated Certificate Authority (CA). An Nginx container is provided to easily distribute the installer.

From your client nodes, simply fetch and run the installation script via the VXLAN gateway:
```bash
curl -s http://<GATEWAY_IP>:3129/install.sh | sudo sh
```

## Router Setup

To route traffic to the proxy, configure your edge router (e.g., OPNsense, pfSense, Linux Router) to establish a VXLAN interface pointing to the Host.

Once the VXLAN interface is up and has an IP address (e.g., `10.0.99.2/30` pointing to Squid's `10.0.99.1`), create a **Policy-Based Routing (PBR)** rule or Gateway routing rule on your router:

Route the following **TCP Destination Ports** directly into the VXLAN Gateway:
*   `80` (HTTP)
*   `443` (HTTPS)
*   `3128` (Standard Proxy)
*   `3129` (Nginx to serve CA and install scripts)