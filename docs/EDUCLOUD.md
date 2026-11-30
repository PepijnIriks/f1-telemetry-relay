# The setup on Fontys Educloud

> **Project `S6-7 F1 Simulator` in Educloud (CloudStack).** Everything below is in that project.
> The addresses 10.x and 145.220.72.237 are the ones of our setup; change them here when the setup changes.

## Overview

```mermaid
flowchart TB
    rig[F1 rig / game PC<br/>collector] -- "L2TP/IPsec VPN<br/>145.220.72.237" --> lanvr
    admin[Infra team laptop] -- "same L2TP/IPsec VPN<br/>145.220.72.237" --> lanvr
    users[Visitors on the internet] -- "HTTPS 443 / 80<br/>145.220.72.237 port forward" --> lanvr
    subgraph LAN [LAN 10.1.1.0/24 - isolated network]
        lanvr[router 10.1.1.1<br/>VPN clients 10.1.2.x]
        pglan[pg-01 second NIC<br/>10.1.1.20]
        caddylan[caddy-01 second NIC<br/>10.1.1.10]
    end
    subgraph VPC [VPC F1-VPC 10.10.0.0/16]
        vpcvr[VPC router]
        subgraph DMZ [DMZ 10.10.1.0/24]
            caddy[caddy-01 10.10.1.10<br/>Caddy + Suricata]
        end
        subgraph APP [App 10.10.2.0/24]
            web1[web-01 10.10.2.10:3000]
            web2[web-02 10.10.2.11:3000]
            pg[pg-01 10.10.2.20:5432]
        end
        subgraph MGMT [Mgmt 10.10.3.0/24]
            mon[mon-01 10.10.3.20<br/>Prometheus / Loki / Grafana]
        end
    end
    lanvr --> pglan --- pg
    lanvr --> caddylan --- caddy
    caddy --> web1 & web2
    web1 & web2 --> pg
    mon -. scrapes / admin dashboard .-> pg
```

| What | Where | Notes |
|---|---|---|
| **pg-01** | 10.10.2.20 (App tier) and **10.1.1.20** (LAN) | PostgreSQL, database `f1`. The game PC uses 10.1.1.20 |
| web-01 / web-02 | 10.10.2.10 / 10.10.2.11, port 3000 (website), 3001 (admin panel) | The dashboard group's website (later) and the infra team's admin panel (`server/install-admin.sh`) |
| **caddy-01** | 10.10.1.10 (DMZ) and **10.1.1.10** (LAN) | HTTPS + load balancing to web-01/02, Suricata IDS (`server/install-proxy.sh`). The internet reaches it through 145.220.72.237 |
| mon-01 | 10.10.3.20 (Mgmt) | Monitoring and the admin dashboard ([ADMIN.md](ADMIN.md)) |
| **VPN for the game PC** | **145.220.72.237** (public IP of LAN) | Remote access VPN (L2TP/IPsec); clients get 10.1.2.2-10.1.2.8 |
| VPN for admins | the same VPN on 145.220.72.237 | Admins use the game PC's VPN too: pg-01 and caddy-01 directly, web-01/02 via caddy-01 (`ssh -J`). The VPC VPN on 10.53.15.64 is switched off |
| **Website** | **https://145-220-72-237.sslip.io** (public, no VPN) | Port forward 80/443 on 145.220.72.237 -> caddy-01 10.1.1.10; Let's Encrypt certificate. Also https://10.1.51.92 (Fontys-internal) |
| **Admin panel** | **https://10.1.1.10/admin/** (with the Educloud VPN) | Login `infra`; from the internet `/admin/` gives 404 ([ADMIN.md](ADMIN.md)) |

VPN users (Network > VPN Users in Educloud) count for both VPNs. Give every person and the game PC their own
user (the game PC: `f1rig`), so one can be removed without bothering the others.

## Who may talk to whom

**Network ACLs of the VPC** (Network > VPC > F1-VPC > Network ACLs). Everything not listed is blocked.

| Tier | In from | Ports |
|---|---|---|
| DMZ (`acl-dmz`) | everywhere | 443 (HTTPS to Caddy) |
| | Mgmt tier | all |
| | VPC VPN clients 10.20.0.0/24 | 22 (SSH) |
| App (`acl-app`) | DMZ | 3000 (Caddy to the websites), 3001 (Caddy to the admin panel) |
| | caddy-01 10.10.1.10 | 22 (SSH jump for admins) |
| | Mgmt tier | all |
| | VPC VPN clients | 5432, 22 |
| Mgmt (`acl-mgmt`) | VPC VPN clients | all |
| | the whole VPC | 3100 (logs to Loki) |
All tiers may send out (updates).

**Public IP 145.220.72.237** (LAN): the VPN ports UDP 500, 1701 and 4500, and TCP 80/443 (port forward to caddy-01 10.1.1.10, the website). Nothing else.

**Firewall on pg-01 (ufw)**, set by `server/install-educloud.sh`: PostgreSQL only from the game PC's VPN
(10.1.2.0/24), the App tier and the Mgmt tier; SSH only from the VPC VPN and the Mgmt tier.
**PostgreSQL itself** (pg_hba) also checks per account: `f1_relay` only from the VPN clients, `f1_reader` from
the VPN clients and the App tier, `f1_monitor` from the App tier (admin panel) and the Mgmt tier; always encrypted, always with a password.

## pg-01 (database server)

### 1. Second network card in LAN
In Educloud: Instances > pg-01 > NICs > **Add network to instance**: network `LAN`, IP address `10.1.1.20`,
not the default network. Then on **pg-01** (console in Educloud), one line at a time:
```
sudo tee /etc/netplan/60-lan.yaml > /dev/null <<'EOF'
network:
  version: 2
  ethernets:
    lan:
      match:
        macaddress: "<MAC address of the LAN NIC, see the NICs tab>"
      dhcp4: false
      addresses:
        - 10.1.1.20/24
      routes:
        - to: 10.1.2.0/24
          via: 10.1.1.1
EOF
sudo chmod 600 /etc/netplan/60-lan.yaml
sudo netplan apply
```
The route makes answers to the game PC (VPN clients 10.1.2.x) go back through LAN. Without it they leave
through the App tier and the connection hangs. Check with `ip route` (on **pg-01**): `10.1.2.0/24 via 10.1.1.1`.

### 2. The setup script
Copy `server/install-educloud.sh` to pg-01 and run it there. From **your own PC** with the VPC VPN on
(the repository is private, so `wget` from GitHub does not work):
```
scp server\install-educloud.sh ubuntu@10.10.2.20:
```
Then on **pg-01**:
```
sudo bash install-educloud.sh
```
It installs and sets up PostgreSQL (with TimescaleDB when it is available for this Ubuntu), the database `f1`,
the logins `f1_relay` (collector) and `f1_monitor` (admin dashboard), encrypted connections only, the firewall
and the nightly backup. At the end it shows the two logins. The collector's line looks like:
```
  postgresql://f1_relay:<long password>@10.1.1.20:5432/f1?sslmode=require
```
Keep it secret: not in GitHub, a chat or an e-mail. Running the script again is safe (nothing is removed,
the passwords stay the same):

| On **pg-01** | |
|---|---|
| `sudo bash install-educloud.sh --show` | Show the logins again |
| `sudo bash install-educloud.sh --new-password` | New passwords for `f1_relay` and `f1_monitor` (then enter the new one on the game PC: `tools.bat` > 6) |
| `sudo bash install-educloud.sh` | Repair / update the setup |

## Game PC: VPN to the database
**Quickest: double-click `setup-rig.bat`** in the collector folder on the game PC. It does everything below in
one go (registry keys, one restart, the VPN for all users of the PC, route, first login, database test) and then
offers to start the collector. Safe to run again. By hand, once per computer, on **the game PC**, PowerShell
**as administrator**:
```
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\PolicyAgent" -Name AssumeUDPEncapsulationContextOnSendRule -Value 2 -Type DWord
New-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\RasMan\Parameters" -Name NegotiateDH2048_AES256 -Value 1 -PropertyType DWord -Force
Restart-Computer
```
(The first lets L2TP/IPsec work behind a router (NAT), the second lets Windows offer the stronger encryption
the Educloud VPN router asks for. Without them you get error 809 or 789.)

After the restart, PowerShell (normal), with the pre-shared key from Educloud (Network > Public IP addresses >
145.220.72.237 > VPN) between **single quotes**:
```
Add-VpnConnection -Name "F1-EduCloud-LAN" -ServerAddress 145.220.72.237 -TunnelType L2tp -L2tpPsk '<pre-shared key>' -AuthenticationMethod MSChapv2 -EncryptionLevel Required -SplitTunneling -RememberCredential -Force
Add-VpnConnectionRoute -ConnectionName "F1-EduCloud-LAN" -DestinationPrefix 10.1.1.0/24
```
Connect once by hand (Windows Settings > Network & Internet > VPN > F1-EduCloud-LAN > Connect) with the VPN user
of the game PC (`f1rig`), so Windows remembers it. From then on `start.bat` connects it by itself
(`VPN_NAME=F1-EduCloud-LAN` in `config/config.env`). Check (PowerShell):
```
Test-NetConnection 10.1.1.20 -Port 5432
```
`TcpTestSucceeded : True` = the database can be reached. Split tunneling keeps the rest of the internet on
the normal connection.

| Problem | Cause / what to do |
|---|---|
| Stays on "Connecting", then **809** | No answer from 145.220.72.237: the network blocks IPsec (UDP 500/4500), or the first registry key is missing (restart after setting it). Try a phone hotspot to see whether it is the network |
| **789** ("security layer ... initial negotiations") | Pre-shared key wrong (copy it again, single quotes), or the second registry key is missing |
| **691** | VPN username or password wrong (Network > VPN Users in Educloud) |
| Connected, but no internet | Split tunneling off: `Set-VpnConnection -Name "F1-EduCloud-LAN" -SplitTunneling $true` |
| Connected, but `Test-NetConnection 10.1.1.20 -Port 5432` fails | Route missing: the `Add-VpnConnectionRoute` line above; on pg-01 check `ip route` and `sudo ufw status` |
| Collector says `Server unreachable (time-out)` | The VPN is not connected. Nothing is lost: the data waits in `data\spool` |

## Every day: nothing to do
pg-01 is always on and the collector connects by itself. Useful commands, all on **pg-01**:

| | |
|---|---|
| `sudo f1-backup` | Make a backup now (also happens every night at 04:15) |
| `sudo ls -lh /var/backups/f1` | List the backups (the last 14 days are kept) |
| `df -h /var/lib/postgresql` | Free disk space |
| `sudo systemctl status postgresql` | Is PostgreSQL running? |
| `sudo -u postgres psql -d f1 -c "SELECT updated_at, info FROM f1_status"` | Heartbeat of the collector: is data coming in? |
| `sudo ufw status` | Firewall rules |
| `sudo apt update` then `sudo apt upgrade -y` | Updates (Ubuntu also installs security updates by itself) |

## A backup on another computer
The nightly backups are on pg-01 itself. To keep a copy somewhere else, on **your own PC** (PowerShell, VPC VPN on):
```
scp ubuntu@10.10.2.20:/var/backups/f1/<file name>.dump .
```
(First, on **pg-01**, `sudo ls /var/backups/f1` shows the file names. If `scp` says "Permission denied",
run `sudo chmod 755 /var/backups/f1` and `sudo chmod 644 /var/backups/f1/*.dump` on pg-01 first.)

To put a backup back (on **pg-01**; this adds the tables to the empty database `f1`):
```
sudo -u postgres pg_restore --dbname=f1 --no-owner --role=f1_relay /var/backups/f1/<file name>.dump
```

## Security in short
- **Only through a VPN:** the database has no address on the internet. The game PC reaches it through the
  Educloud VPN (L2TP/IPsec: encrypted, pre-shared key + its own VPN user); admins through the Educloud OpenVPN
  plus the VPC VPN.
- **Layers of firewalls:** Educloud firewall on the public IP (only the VPN ports), network ACLs between the VPC
  tiers, ufw on pg-01, and PostgreSQL's own access rules per account and network.
- **Least privilege:** `f1_relay` can make and fill tables but not change server settings; `f1_reader` and
  `f1_monitor` can only read. The superuser `postgres` only works on pg-01 itself.
- **Encrypted connections only** (TLS 1.2+) for PostgreSQL, passwords stored as scram-sha-256.
- **No passwords in the code or on GitHub:** on pg-01 in `/root/f1-*-login.txt` (only root can read them), on
  the game PC in the Windows Credential Manager.
- **Nothing gets lost:** data waits on the game PC when the database can't be reached; nightly backups on pg-01.
- Default passwords of new VMs (`ubuntu/ubuntu`) must be changed right away (`passwd`).

## web-01 / web-02 (admin panel) and caddy-01 (load balancer)

No website runs yet; only the admin panel of the infra team. Everything goes through the Educloud VPN on
145.220.72.237 (connection `F1-EduCloud-LAN`, the same as the game PC).

**caddy-01, once, in the Educloud console** (the LAN card needs an address before SSH works; one line):
```
sudo sh -c 'printf "network:\n  version: 2\n  ethernets:\n    lan0:\n      match:\n        macaddress: 02:01:08:59:00:0d\n      set-name: lan0\n      addresses: [10.1.1.10/24]\n      routes:\n        - to: default\n          via: 10.1.1.1\n          on-link: true\n          table: 101\n        - to: 10.1.1.0/24\n          scope: link\n          table: 101\n      routing-policy:\n        - from: 10.1.1.10\n          table: 101\n" > /etc/netplan/60-lan.yaml && chmod 600 /etc/netplan/60-lan.yaml && netplan apply'
```
Table 101 sends every answer from 10.1.1.10 back through the LAN router, so visitors from the internet and
the VPN get their answers the way they came in (otherwise they would leave through the VPC and get lost).

Then from your laptop (VPN on), in the repository folder:
```
scp server/install-educloud.sh ubuntu@10.1.1.20:
scp -r server ubuntu@10.1.1.10:
scp -J ubuntu@10.1.1.10 -r admin server src ubuntu@10.10.2.10:
scp -J ubuntu@10.1.1.10 -r admin server src ubuntu@10.10.2.11:
```
1. **pg-01** (`ssh ubuntu@10.1.1.20`): `sudo bash install-educloud.sh` (lets `f1_monitor` in from the App
   tier, SSH from the VPN), then `sudo bash install-educloud.sh --show` for the `f1_monitor` password.
2. **web-01** (`ssh -J ubuntu@10.1.1.10 ubuntu@10.10.2.10`) and **web-02** (`... ubuntu@10.10.2.11`):
   `sudo bash server/install-admin.sh` (asks the `f1_monitor` password). Ends with "Database: reachable".
3. **caddy-01** (`ssh ubuntu@10.1.1.10`): `sudo bash server/install-proxy.sh` (asks a new password for the login
   `infra`). Ends with both web servers "reachable".
4. Website: https://145-220-72-237.sslip.io (from anywhere, also without VPN; the certificate comes in the first
   minute). Admin panel: https://10.1.1.10/admin/ with the VPN (accept the certificate warning once). The footer
   says which web server answered; refresh a few times to see the load balancer switch.

When the dashboard group's website runs on port 3000 of both web servers:
`sudo SITE_READY=1 bash server/install-proxy.sh` on **caddy-01**. With an own domain name (DNS A record to
145.220.72.237): `sudo SITE_NAME=f1.example.nl bash server/install-proxy.sh`.
