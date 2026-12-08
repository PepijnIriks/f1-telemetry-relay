# F1 22 Telemetry Collector

![Python](https://img.shields.io/badge/Python-3.10%2B-3776AB?logo=python&logoColor=white)
![PostgreSQL](https://img.shields.io/badge/PostgreSQL-16%20%2F%2018-4169E1?logo=postgresql&logoColor=white)
![Fontys Educloud](https://img.shields.io/badge/Hosted%20on-Fontys%20Educloud-663399?logo=ubuntu&logoColor=white)
![Windows](https://img.shields.io/badge/Platform-Windows-0078D6?logo=windows&logoColor=white)
![Tests](https://github.com/PepijnIriks/f1-telemetry-relay/actions/workflows/tests.yml/badge.svg)

Gets **all telemetry of the F1 22 game** from the simulator PC into a **PostgreSQL** database on
**Fontys Educloud**, without losing anything. Another group builds the race dashboard / website on the stored
data ([DATA.md](docs/DATA.md)); the infra team watches what comes in on an admin dashboard ([ADMIN.md](docs/ADMIN.md)).

Built for a Fontys school project: drivers take turns on one simulator PC.

## Features
- **Every packet stored** - all F1 22 UDP packets, unchanged, plus ready-made tables for the dashboard group:
  runs per driver, lap and sector times, corner times and speed traces per lap
- **Nothing gets lost** - when the database can't be reached (VPN down, no internet) the data waits on the
  game PC and is sent later, also after a restart; the database server makes a backup every night
- **One run per driver** - switch drivers with one click in a small always-on-top window
- **Safe by design** - the database is only reachable through the Educloud VPN, every account only from its
  own network, encrypted connections only, no passwords in the code (Windows Credential Manager)
- **Heartbeat for the infra team** - every 30 seconds the collector writes what it is doing to `f1_status`

![Driver window](docs/images/driver-window.png)

## How it works
```mermaid
flowchart LR
    G[F1 22 game] -- UDP 20777 --> C[collector<br/>start.bat]
    D[F1 driver window] -- who drives --> C
    C -. database unreachable? .-> S[data/spool<br/>on the game PC] -. later .-> DB
    C -- "VPN 145.220.72.237 (L2TP/IPsec)<br/>PostgreSQL 5432, TLS" --> DB[(pg-01<br/>PostgreSQL<br/>database f1)]
    DB -- every night --> B[backup on pg-01]
    DB -- f1_reader, read only --> W[Dashboard group<br/>website on web-01 / web-02]
    DB -- f1_monitor, read only --> M[Admin dashboard<br/>Grafana on mon-01]
```
The whole Educloud setup (VPC with DMZ / App / Mgmt tiers, VPNs, firewalls) is in [EDUCLOUD.md](docs/EDUCLOUD.md).

## Put it on the game PC
**Easiest:** download [`F1-Collector-Setup.exe`](https://github.com/PepijnIriks/f1-telemetry-relay/releases/download/latest/F1-Collector-Setup.exe) (GitHub: *Releases > Latest installer*) and
double-click it as the normal Windows user. It puts the collector in `%USERPROFILE%\F1-telemetry-relay`,
installs Python and the packages, makes desktop shortcuts (**F1 Collector**, **F1 Collector TEST**, **F1 Tools**,
**F1 Rig setup**) and runs `setup-rig.bat` (VPN + database test). Safe to run again; after the one restart the
VPN needs, the rig setup continues by itself. Windows SmartScreen may warn (the .exe is not signed):
*More info > Run anyway*. Build it yourself with `installer/build.sh`.

By hand:
1. On GitHub: **Code > Download ZIP**, and unzip it where you like (for example on the desktop).
   Or, with Git: `git clone https://github.com/PepijnIriks/f1-telemetry-relay.git`
2. Set up the Educloud VPN once: [EDUCLOUD.md > Game PC](docs/EDUCLOUD.md#game-pc-vpn-to-the-database).
3. Double-click **`start.bat`**. The first time it:
   - offers to install **Python** when it is missing (then close the window and start it again),
   - makes the Python environment and installs the packages,
   - asks once for the database login (the line `server/install-educloud.sh` shows on pg-01) and keeps it in
     the Windows Credential Manager.
4. In F1 22: *Settings > Telemetry Settings*: UDP Telemetry **On**, Broadcast Mode **Off**, IP **127.0.0.1**,
   port **20777**, send rate **20 Hz** or higher, format **2022**. Allow Python in the Windows firewall if asked.

Nothing in the code has to be changed for another computer: the settings in `config/config.env` are the same
everywhere; each computer only needs the VPN and the database login once.

## Every day
| | |
|---|---|
| **`start.bat`** | Connects the VPN and starts the collector plus the small "F1 driver" window. The black window shows one status line per minute |
| **`start.bat test`** | Test the whole chain without the game: a fake game drives laps, stored with driver **TEST** |
| **`tools.bat`** | Everything else, in one menu: what is in the database, export to CSV, compress the database, database login, read-only account for the dashboard group, tests, GitHub sync |

## What is in this folder
| | |
|---|---|
| `start.bat`, `tools.bat` | The two things you double-click |
| `setup-rig.bat` | Once on a new game PC: Educloud VPN + database test (`setup-rig.ps1` does the work) |
| `server/` | `install-educloud.sh` (database server pg-01), `install-admin.sh` (admin panel on web-01/02), `install-proxy.sh` (load balancer caddy-01) |
| `admin/` | The infra team's admin panel (https://10.1.1.10/admin/, with the VPN): what comes in and where it is stored |
| `config/` | Settings (`config.env`, no passwords) and the official F1 corner list |
| `src/` | The collector (Python): start file `collector.py`, one module per job |
| `docs/` | [Guide](docs/GUIDE.md), [Educloud setup](docs/EDUCLOUD.md), [database guide for the dashboard group](docs/DATA.md), [admin panel](docs/ADMIN.md), [changelog](docs/CHANGELOG.md) |
| `tests/` | Automated tests (`tools.bat` > 8; GitHub runs them for every change) |
| `data/` | Made by this computer itself: data waiting for the database, exports, logs. Not on GitHub |
| `.venv/` | The Python environment, made by `start.bat`. Not on GitHub; never copy it to another computer |

## GitHub and versions
Every change gets its own commit with an explanation of what changed and why: see **Commits** on GitHub
(click one to see the changed lines). Bigger changes come as a **pull request** with a summary;
[docs/CHANGELOG.md](docs/CHANGELOG.md) says per version what changed. `tools.bat` > 9 gets the newest
version onto this computer, and puts changes made on this computer on GitHub (with a short description).
The branch `v1.0-start` keeps the version from before v1.1.
