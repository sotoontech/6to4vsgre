# 6to4vsgre

6to4 + IPIP6 / GRE6 Tunnel Setup Script

This script provides an interactive way to configure a 6to4 (SIT) tunnel between an Iran server and a Kharej (foreign) server, and then build a second tunnel (IPIP6 or GRE6) over IPv6 to forward IPv4 traffic.

The script is designed to avoid hard-coding, reduce mistakes, and support persistence after reboot.

FEATURES

Interactive configuration (Iran or Kharej)

6to4 (SIT) tunnel over IPv4

IPIP6 or GRE6 tunnel over IPv6

Private IPv4 tunnel network

Port-based traffic forwarding

Default forwarding for all other traffic

Automatic MTU handling

Safe iptables rules using a dedicated NAT chain

Optional persistence using systemd

NETWORK FLOW

Iran Server (Public IPv4)
|
| 6to4 (SIT)
|
IPv6 Tunnel (fc00::/64)
|
| IPIP6 or GRE6
|
Private IPv4 (e.g. 192.168.13.0/30)
|
Kharej Server (Public IPv4)

REQUIREMENTS

Linux server (Ubuntu / Debian recommended)

Root access

iproute2

iptables

Optional: iptables-persistent (for reboot persistence)

IPv4 connectivity between Iran and Kharej servers

INSTALLATION

Copy the script to BOTH servers:

nano tunnel6to4_setup.sh
chmod +x tunnel6to4_setup.sh

USAGE

Run the script as root:

sudo ./tunnel6to4_setup.sh

The script will ask step by step:

Which server to configure:

iran

kharej

Public IPv4 addresses:

Iran public IPv4

Kharej public IPv4

IPv6 tunnel configuration:

IPv6 address for Iran (example: fc00::1)

IPv6 address for Kharej (example: fc00::2)

IPv6 prefix length (default: 64)

Tunnel type:

ipip6

gre6

Private IPv4 tunnel addresses:

Iran side (example: 192.168.13.1/30)

Kharej side (example: 192.168.13.2/30)

Iran server only:

TCP port to forward (example: 47442)

Destination for that port

Destination for all other traffic

Persistence after reboot:

No

Yes (recommended)

TRAFFIC FORWARDING LOGIC (IRAN SERVER)

Example behavior:

TCP port 47442 is forwarded to Kharej private IP

All other traffic is forwarded to Iran private IP

NAT rules are placed in a dedicated chain (TUN_FWD)

PERSISTENCE

If persistence is enabled:

A script is created in:
/usr/local/sbin/tunnel6to4_apply.sh

A systemd service is created:
tunnel6to4.service

The service is enabled at boot

iptables rules are saved automatically

Useful commands:

systemctl status tunnel6to4.service
systemctl restart tunnel6to4.service

VERIFICATION

IPv6 test:

From Iran server:
ping6 fc00::2

From Kharej server:
ping6 fc00::1

IPv4 tunnel test:

From Iran:
ping 192.168.13.2

From Kharej:
ping 192.168.13.1

DEFAULT MTU VALUES

6to4 (SIT): 1480
IPIP6: 1440
GRE6: 1436

You can change these values during setup.

NOTES

IPIP6 has less overhead and is recommended in most cases

Both servers MUST use the same tunnel type

GRE6 and IPIP6 cannot be mixed

UDP forwarding is not enabled by default

Make sure protocol 41 (SIT) and IPv6 traffic are allowed by firewalls

TROUBLESHOOTING

Check tunnel interfaces:
ip -br link
ip -br addr

Check NAT rules:
iptables -t nat -L -n -v

Check service logs:
journalctl -u tunnel6to4.service -f

LICENSE

MIT License – free to use and modify.

AUTHOR

Designed for advanced Iran ↔ Kharej tunneling and traffic redirection scenarios.