#!/usr/bin/env bash
# =====================================================================================================
#  F1 reverse proxy / load balancer - caddy-01 (Ubuntu 24.04 / 26.04)
#
#  caddy-01 sits in two networks (docs/EDUCLOUD.md):
#    - DMZ tier of the VPC F1-VPC   10.10.1.10   (to web-01 / web-02)
#    - LAN                          10.1.1.10    (the internet: 145.220.72.237 port 80/443 is forwarded here;
#                                                 admins through the Educloud VPN, clients 10.1.2.x)
#
#  Sets up, safe to run again:
#    - second network card (LAN) with its own routing table, so answers to the internet and the VPN go back
#      the way they came in (not through the VPC)
#    - Caddy, load balancing over web-01 and web-02 with health checks:
#        https://145-220-72-237.sslip.io/   PUBLIC, without VPN, real certificate (Let's Encrypt).
#                                           "coming soon" until the website of the dashboard group runs on
#                                           port 3000 of web-01/02 (see SITE_READY below)
#        https://10.1.1.10/admin/           admin panel of the infra team: only from VPN / internal addresses
#                                           (from the internet: 404) and behind a login (user "infra")
#        https://10.1.1.10/admin/node/1/    web-01 directly, /admin/node/2/ web-02 (same login), so the panel
#                                           can show live which server the load balancer sends whom to
#      plus security headers, no server banner, access log in /var/log/caddy/access.log
#    - Suricata IDS on the network cards (rules via suricata-update, daily), alerts in /var/log/suricata/fast.log
#    - firewall (ufw): 80/443 open, SSH only from the VPN, the VPC VPN and the Mgmt tier; fail2ban
#
#  Run it from the repository folder on caddy-01:
#      sudo bash server/install-proxy.sh                     asks the password for the admin panel login once
#      sudo bash server/install-proxy.sh --new-password      other password for the admin panel
#  When the website of the dashboard group runs on web-01/02:3000:   sudo SITE_READY=1 bash server/install-proxy.sh
#  Own domain name later (DNS A record to 145.220.72.237):   sudo SITE_NAME=f1.example.nl bash server/install-proxy.sh
# =====================================================================================================
set -euo pipefail

PUBLIC_IP="${PUBLIC_IP:-145.220.72.237}"
SITE_NAME="${SITE_NAME:-${PUBLIC_IP//./-}.sslip.io}"          # public name (sslip.io: always points to the IP)
INTERNAL_ADDRESSES="${INTERNAL_ADDRESSES:-$PUBLIC_IP, 10.1.1.10, 10.10.1.10, 10.1.51.92, localhost}"
LAN_IP="${LAN_IP:-10.1.1.10}"
LAN_GW="${LAN_GW:-10.1.1.1}"
LAN_MAC="${LAN_MAC:-02:01:08:59:00:0d}"                       # MAC of the LAN card (Educloud > caddy-01 > NICs)
WEBS="${WEBS:-10.10.2.10 10.10.2.11}"                          # web-01 web-02
ADMIN_PORT="${ADMIN_PORT:-3001}"
SITE_PORT="${SITE_PORT:-3000}"
SITE_READY="${SITE_READY:-0}"
ADMIN_USER="${ADMIN_USER:-infra}"
VPN_NET="${VPN_NET:-10.1.2.0/24}"           # Educloud VPN clients (VPN on 145.220.72.237): admins
MGMT_NET="${MGMT_NET:-10.10.3.0/24}"
ADMIN_NET="${ADMIN_NET:-10.20.0.0/24}"      # VPC VPN clients (not used now, kept for later)
HOME_NET="${HOME_NET:-[10.10.0.0/16,10.1.1.0/24,10.1.2.0/24]}"  # for Suricata
USERS_FILE=/etc/caddy/admin-users.caddy
INTERNAL_CIDRS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 127.0.0.0/8 ::1/128"   # who may open /admin/

say() { printf '\n== %s\n' "$*"; }
[ "$(id -u)" = 0 ] || { echo "Run with sudo:  sudo bash $0"; exit 1; }

say "1/6  Second network card in LAN ($LAN_IP)"
NETPLAN=/etc/netplan/60-lan.yaml
WANT="network:
  version: 2
  ethernets:
    lan0:
      match:
        macaddress: $LAN_MAC
      set-name: lan0
      addresses: [$LAN_IP/24]
      routes:
        - to: default
          via: $LAN_GW
          on-link: true
          table: 101
        - to: ${LAN_IP%.*}.0/24
          scope: link
          table: 101
      routing-policy:
        - from: $LAN_IP
          table: 101"
if [ "$(cat "$NETPLAN" 2>/dev/null)" != "$(printf '%b' "$WANT")" ]; then
    printf '%b\n' "$WANT" > "$NETPLAN"
    chmod 600 "$NETPLAN"
    netplan apply
fi
ip -4 -o addr show lan0 >/dev/null 2>&1 && echo "lan0: $LAN_IP" || echo "WARNING: lan0 not found - check LAN_MAC ($LAN_MAC) in Educloud > caddy-01 > NICs"

say "2/6  Packages (Caddy, Suricata, firewall)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q caddy suricata ufw fail2ban curl

say "3/6  Login for the admin panel (user '$ADMIN_USER')"
if [ ! -s "$USERS_FILE" ] || [ "${1:-}" = "--new-password" ]; then
    echo "Choose a password for the admin panel (at least 12 characters). It is not shown while typing."
    read -r -s -p "Password: " PW; echo
    read -r -s -p "Again:    " PW2; echo
    [ "$PW" = "$PW2" ] || { echo "Not the same."; exit 1; }
    [ "${#PW}" -ge 12 ] || { echo "Too short (at least 12)."; exit 1; }
    HASH="$(caddy hash-password --plaintext "$PW")"
    unset PW PW2
    umask 027
    printf '%s %s\n' "$ADMIN_USER" "$HASH" > "$USERS_FILE"
fi
chown root:caddy "$USERS_FILE"
chmod 640 "$USERS_FILE"

say "4/6  Caddyfile (load balancer over: $WEBS)"
ADMIN_UPSTREAMS=""; SITE_UPSTREAMS=""; NODE_ROUTES=""; N=0
for w in $WEBS; do
    ADMIN_UPSTREAMS="$ADMIN_UPSTREAMS $w:$ADMIN_PORT"
    SITE_UPSTREAMS="$SITE_UPSTREAMS $w:$SITE_PORT"
    N=$((N + 1))
    # /admin/node/1/ = web-01 directly (no load balancing): the "Load balancer" card of the panel reads each server
    NODE_ROUTES="$NODE_ROUTES
			handle_path /node/$N/* {
				reverse_proxy $w:$ADMIN_PORT
			}"
done
if [ "$SITE_READY" = 1 ]; then
    SITE_BLOCK="reverse_proxy$SITE_UPSTREAMS {
			lb_policy round_robin
			health_uri /
			health_interval 10s
			fail_duration 30s
		}"
else
    SITE_BLOCK='header Content-Type "text/plain; charset=utf-8"
		respond "F1 simulator - the website is coming soon." 200'
fi
[ -f /etc/caddy/Caddyfile ] && [ ! -f /etc/caddy/Caddyfile.orig ] && cp /etc/caddy/Caddyfile /etc/caddy/Caddyfile.orig
cat > /etc/caddy/Caddyfile <<EOF
# F1 simulator - made by server/install-proxy.sh (written again every run: change the script, not this file)
{
	admin localhost:2019
}

(f1_site) {
	encode gzip
	header {
		Strict-Transport-Security "max-age=31536000"
		X-Content-Type-Options nosniff
		Referrer-Policy no-referrer
		-Server
	}
	log {
		output file /var/log/caddy/access.log {
			roll_size 20MiB
			roll_keep 10
		}
		format json
	}

	# Admin panel of the infra team (read-only), web-01 + web-02: only from VPN/internal addresses, with a login
	@outside not remote_ip $INTERNAL_CIDRS
	redir /admin /admin/ 308
	handle_path /admin/* {
		route {
			respond @outside "Not found" 404
			basicauth {
				import $USERS_FILE
			}$NODE_ROUTES
			handle {
				reverse_proxy$ADMIN_UPSTREAMS {
					lb_policy round_robin
					health_uri /health
					health_interval 10s
					health_timeout 3s
					fail_duration 30s
				}
			}
		}
	}

	# Website of the dashboard group
	handle {
		$SITE_BLOCK
	}
}

# Public: real certificate (Let's Encrypt, via port 80/443 on $PUBLIC_IP)
$SITE_NAME {
	import f1_site
}

# By IP address (VPN, Fontys-internal): own certificate
$INTERNAL_ADDRESSES {
	tls internal
	import f1_site
}
EOF
install -d -o caddy -g caddy -m 750 /var/log/caddy
caddy fmt --overwrite /etc/caddy/Caddyfile >/dev/null 2>&1 || true
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
systemctl enable caddy >/dev/null 2>&1
systemctl restart caddy

say "5/6  Suricata IDS"
IFACE="$(ip -o route show default 2>/dev/null | awk '{print $5; exit}')"
IFACE="${IFACE:-ens3}"
LAN_IFACE=lan0
YAML=/etc/suricata/suricata.yaml
if [ -f "$YAML" ]; then
    sed -i -E "s|^(\s*HOME_NET:).*|\1 \"$HOME_NET\"|" "$YAML"
    grep -q "interface: $IFACE\s*$" "$YAML" || sed -i -E "0,/^(\s*-\s*interface:)\s*eth0\s*$/s//\1 $IFACE/" "$YAML"   # af-packet card
    if ip link show "$LAN_IFACE" >/dev/null 2>&1 && ! grep -q "interface: $LAN_IFACE" "$YAML"; then
        # extra af-packet entry for the LAN card (the internet side), as the first item of the list
        sed -i -E "0,/^af-packet:\s*$/s//af-packet:\n  - interface: $LAN_IFACE\n    cluster-id: 98\n    cluster-type: cluster_flow\n    defrag: yes/" "$YAML"
    fi
    sed -i -E "s|^(\s*community-id:)\s*false|\1 true|" "$YAML"
fi
[ -f /etc/default/suricata ] && sed -i -E "s|^IFACE=.*|IFACE=$IFACE|" /etc/default/suricata
suricata-update -q >/dev/null 2>&1 || suricata-update || echo "suricata-update failed (no internet?) - Suricata runs with the rules it has"
systemctl enable suricata >/dev/null 2>&1
systemctl restart suricata
cat > /etc/cron.daily/f1-suricata-update <<'EOF'
#!/bin/sh
suricata-update -q && systemctl reload suricata
EOF
chmod 755 /etc/cron.daily/f1-suricata-update

say "6/6  Firewall"
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow 443/tcp comment 'HTTPS' >/dev/null
ufw allow 80/tcp comment 'HTTP -> HTTPS' >/dev/null
ufw allow from "$VPN_NET" to any port 22 proto tcp comment 'Admins via Educloud VPN' >/dev/null
ufw allow from "$ADMIN_NET" to any port 22 proto tcp comment 'Admins via VPC VPN' >/dev/null
ufw allow from "$MGMT_NET" comment 'Mgmt tier (monitoring)' >/dev/null
ufw --force enable >/dev/null
systemctl enable --now fail2ban >/dev/null 2>&1 || true

say "Check"
sleep 3
for w in $WEBS; do
    if curl -fsS -m 3 "http://$w:$ADMIN_PORT/health" >/dev/null 2>&1; then
        echo "$w:$ADMIN_PORT   admin panel reachable ($(curl -fsS -m 3 "http://$w:$ADMIN_PORT/health"))"
    else
        echo "$w:$ADMIN_PORT   NOT reachable - install-admin.sh on that server? ACL acl-app allows $ADMIN_PORT from the DMZ?"
    fi
done
echo "Caddy:        $(systemctl is-active caddy)"
echo "Suricata:     $(systemctl is-active suricata)  (interfaces $IFACE + lan0, alerts: /var/log/suricata/fast.log)"
echo "Firewall:     $(ufw status 2>/dev/null | head -n 1)"
echo "Certificate:  Caddy gets it from Let's Encrypt in the first minute; see  sudo journalctl -u caddy -n 50"
echo "Website:      https://$SITE_NAME/   (from anywhere, no VPN)"
echo "Admin panel:  https://$LAN_IP/admin/   (with the Educloud VPN; accept the certificate warning once; login '$ADMIN_USER')"
