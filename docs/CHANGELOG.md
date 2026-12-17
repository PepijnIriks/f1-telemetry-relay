# Changelog

What changed in each version, in plain words. The details of every change are in the commits on GitHub.

## v2.2 - December 2026

### Website in two versions: visitors look, only the rig picks the driver
- **Visitors** (https://145-220-72-237.sslip.io): the buttons for a new session are hidden and caddy-01 refuses every
  request that changes something (403), so nobody can pick or create a driver from outside.
- **Rig** (same address): open https://145-220-72-237.sslip.io/rig once and log in as `rig`. That browser keeps a secret
  cookie and gets the full website with "Who's driving?".
- **`server/enable-website-caddy.sh`** (caddy-01) sets this up and asks the password of the rig version once
  (`--new-password` for another one, which also logs out every browser). The code of the dashboard group's website is not changed.

### Archive after 30 days on a new backup server bk-01
- **Retention:** every packet stays 30 days in the database. Then `f1-archive` on pg-01 (`server/f1_archive.py`,
  every night at 03:30) writes the packets of that run to a compressed file (zstd, with sha256). The new backup
  server **bk-01** (Mgmt tier, 10.10.3.30) fetches it, checks it and confirms; only then pg-01 removes the packets
  from the database. Sessions, laps, corners and lap traces stay forever. Late data becomes a new part.
- **Website can bring a race back:** `f1_restore_requests` (the read-only account may insert a run_id); bk-01
  puts the packets in `f1_telemetry_restored` within a minute, for 7 days. New views `f1_telemetry_all` and
  `f1_run_storage` (docs/DATA.md).
- **`server/install-backup.sh`** (bk-01): data disk on `/srv/f1-archive`, timers (fetch 05:00, restore every
  minute), firewall. Race files are made unchangeable (`chattr +i`); database dumps: 14 daily + 8 weekly.
- **bk-01 pulls, pg-01 can never reach bk-01:** SSH account `f1archive` on pg-01 can only read the outbox
  (`rrsync -ro`, only from bk-01); database account `f1_archiver` can only confirm files and restore packets.
- **`install-educloud.sh`:** new step 7 (archive), `--archive-key`, `KEEP_DAYS` can be set; the nightly dump
  also goes to bk-01.
- **Admin panel: "Backups & archive"** - the three nightly jobs (archive 03:30, backup 04:15, copy to bk-01 05:00,
  server time UTC) with last and next run, a grid of the last 14 nights (done / failed / did not run, time of each
  run), the size of every backup, the disk of bk-01, the dumps kept there, archived runs and restore requests. The
  jobs write what they did into the new table `f1_backup_log`.
- **Admin panel fix:** the table list only looks at the `public` schema; with TimescaleDB active it tried to count
  `bgw_job` and the whole panel showed an error.

## v2.1 - November 2026

### Game PC set up in one go
- **`setup-rig.bat`** (with `setup-rig.ps1`): registry keys for L2TP/IPsec, the VPN `F1-EduCloud-LAN` for all
  users of the PC with its route, first login, a test of pg-01:5432, removal of the old Azure task, then a test
  run or the real collector (started as the normal user). Asks the pre-shared key; stores nothing in the folder.

### Admin panel on the web servers, behind the load balancer
- **Admin panel** (`admin/`): a read-only page for the infra team at https://10.1.1.10/admin/ - is the collector
  running, which driver/track, packets per minute, packet types, every table with rows and size, connections and
  the latest runs. Runs on web-01 and web-02 (port 3001) as account `f1_monitor`.
- **`server/install-admin.sh`** (web-01/02): service `f1-admin` with its own user and systemd hardening, password
  in `/etc/f1-admin/admin.env` (only root can read), firewall: only caddy-01 may reach the panel.
- **`server/install-proxy.sh`** (caddy-01): Caddy with HTTPS, load balancing with health checks over both web
  servers, a login on `/admin/`, security headers; "coming soon" on `/` until the website exists; Suricata IDS
  with daily rule updates; firewall.
- **pg-01:** `f1_monitor` may now also log in from the App tier (run `install-educloud.sh` again).
- **Website public, without VPN:** caddy-01 got a second card in the LAN (10.1.1.10); 145.220.72.237 forwards
  TCP 80/443 to it. Public address https://145-220-72-237.sslip.io with a Let's Encrypt certificate. The
  admin panel stays internal: https://10.1.1.10/admin/ with the VPN, 404 from the internet.
- **One VPN for everyone:** admins use the Educloud VPN on 145.220.72.237 too: pg-01 and caddy-01 directly,
  web-01/02 via caddy-01 (`ssh -J`). The VPC VPN (10.53.15.64, needed the OpenVPN first) is no longer needed.
- **Educloud:** ACL `acl-app` rule 11 (3001 from the DMZ) and 12 (SSH from caddy-01); firewall + port forward
  80/443 on 145.220.72.237.

## v2.0 - November 2026

### The relay becomes a collector; new Educloud setup
The race dashboard / website is now built by another group on the stored data. This project does one job:
get **all** game data from the simulator into the database, safely and without losing anything.

- **Collector instead of relay:** `src/collector.py` (started by `start.bat`) receives every F1 22 packet and
  stores it, plus runs, lap and sector times, corners and lap traces. The own website (Live / Raw / Races /
  Leaderboard), the live forwarding to a demo website, demo mode (`demo.bat`) and the demo website VM
  (`server/install-web.sh`) are gone.
- **Still there:** data waits on the PC when the database can't be reached (`data\spool`), one run per driver,
  the "F1 driver" window and the number menu in the black window, the login in the Windows Credential Manager,
  `tools.bat` (database info, CSV export, compression, read-only account, tests, GitHub).
- **Heartbeat** (`f1_status`, every 30 s): driver, track, packets per second, stored, waiting on the PC, database
  size. Used by the infra team's admin dashboard in Grafana: [ADMIN.md](ADMIN.md).
- **Status in the black window:** one `[STATUS]` line per minute and a `[LAP]` line per completed lap;
  http://127.0.0.1:8000/api/status on the game PC.
- **VPN:** `start.bat` connects the Educloud VPN (`VPN_NAME=F1-EduCloud-LAN`) before the collector starts; if
  that fails the collector starts anyway and the data waits on the PC.
- **`start.bat test`:** a fake game whose data is stored with driver `TEST`, to test the whole chain without
  the game.
- **New Educloud setup** ([EDUCLOUD.md](EDUCLOUD.md)): VPC with DMZ / App / Mgmt tiers, the database on pg-01,
  the game PC through the Educloud remote access VPN (145.220.72.237). `server/install-educloud.sh` is rewritten
  for it: every account only from its own network, a new read-only account `f1_monitor` for the admin
  dashboard, the PostgreSQL version of Ubuntu itself, safe to run again on a server that was set up by hand.
- Fixed along the way: `f1_sessions` (the run overview) was written by the website; the collector now writes it
  itself every 2 seconds and once more when it stops.

## v1.3 - November 2026

### The database moves from Azure to Fontys Educloud
- **New: `server/install-educloud.sh`** sets up an Ubuntu VM in Educloud in one go: PostgreSQL 16 with
  TimescaleDB, database `f1` with the login `f1_relay`, encrypted connections only (TLS), only the F1 accounts
  from outside, a firewall (ufw, only SSH and 5432) with fail2ban, and a backup every night. Running it again is
  safe. Step by step: [EDUCLOUD.md](EDUCLOUD.md).
- **Database login in the Windows Credential Manager** instead of Azure Key Vault: `start.bat` asks for it the
  first time (the line the VM shows), `tools.bat` > 6 changes it. It is tested before it is stored. Still no
  password in the code or on GitHub.
- **Azure removed:** no Azure CLI or `az login` needed anymore. Gone: the automatic database on/off
  (`azure_power.py`), the firewall rule per computer (`azure_firewall.py`, also the scheduled task, which
  `start.bat` removes), the Key Vault setup (`setup_keyvault.py`) and their settings in `config/config.env`.
  The VM is always on, and every PC with the login can reach it from anywhere.
- Still there: data that can't reach the database waits on the PC (`data\spool`), also when the window is
  closed (now in `src/db_server.py`).
- Read-only account for the dashboard group (`tools.bat` > 7): the login is shown once and kept in the
  Windows Credential Manager; no firewall rule needed for them.
- `tools.bat` is shorter: 8 = tests, 9 = GitHub (were 10 and 11). New setting `DB_STORAGE_GB` (size of the
  VM's disk) for the compression's safety stop; `DB_WARN_GB` is now 45.
- The relay can see whether TimescaleDB is there without superuser rights (needed on the VM).

## v1.2.1 - October 2026

### Fix: firewall rule failed with a newer Azure CLI
- Newer Azure CLI versions renamed the options of `az postgres flexible-server firewall-rule`
  (`--server-name <server> --name <rule>` instead of `--name <server> --rule-name <rule>`). On the game PC
  this gave `unrecognized arguments: --rule-name`. The relay and `tools.bat` > 8 now try the new names first
  and fall back to the old ones, so both old and new CLI versions work. Test: `tests/test_firewall.py`.

## v1.2 - October 2026

### Tidier folder, easy to put on another computer
- **Three things to double-click** instead of twelve: `start.bat` (relay), `demo.bat` (demo without the game)
  and `tools.bat`, one menu for everything else (database info, CSV export, compression, Key Vault setup,
  read-only account, firewall check, tests, GitHub sync). The separate `.bat` files are gone.
- **New computer = unzip and double-click `start.bat`:** it offers to install Python and the Azure CLI when
  they are missing, makes the Python environment again when it is missing or was copied from another
  computer, and installs new packages after an update by itself. No code has to be changed for the game PC.
- **Everything a computer makes itself goes into `data/`** (data waiting for Azure, exports, download zips,
  caches, `firewall.log`; also the old `zips` folder). `start.bat` moves these from the places older versions
  used, the data waiting for Azure included.
- Documentation in `docs/`: a short README, the [guide](GUIDE.md) with all details, [DATA.md](DATA.md),
  this changelog and the screenshots.
- `export_csv.py` moved into `src/`. All modules read `config/config.env` through one helper (`src/paths.py`).
- Removed: `start.sh` (Linux/Mac; the project runs on Windows) and `src/driver_select.py` (driver choice with
  buttons on the steering wheel; never used, the website and the driver window do this).
- GitHub sync (`tools.bat` > 11) no longer puts changes on GitHub without a description.

## v1.1 - October 2026

### Database: less space, lower costs, nothing deleted
- **Compressed storage:** `upgrade-db.bat` stores the raw packets compressed per week (TimescaleDB). All data
  is kept and readable with normal SQL. The copy is checked before anything is swapped, the old table is
  only removed when you type `YES`, and the upgrade can be stopped and continued.
- **Duplicate index removed:** the big index on `session_uid` is no longer needed (packets are found by
  `run_id`). New databases do not get it; `upgrade-db.bat` removes it from existing ones.
- **Change driver is instant:** renaming the driver of a run only changes `f1_sessions`. Before, every
  packet of the run was rewritten, which made the table grow by the size of the run.
- **Database off sooner:** after 10 minutes without racing instead of 15 (`AZURE_STOP_AFTER_MIN`).
- The storage line in the black window shows how much the compression saves.

### Code
- `relay.py` (about 1700 lines) is split into modules with one job each: `telemetry.py`, `driver_runs.py`,
  `db.py`, `website.py`, `run_tools.py`, `legacy.py`, `shared.py`. Nothing changed in what the relay does:
  checked by sending the same recorded race through the old and the new version (identical database and
  identical website answers).
- **Automated tests:** `test.bat` (about 20 tests, a few seconds, no game or Azure needed). GitHub runs them
  for every push and pull request.

### Working together
- **`github-sync.bat`:** gets the newest version from GitHub and puts your own changes on GitHub with a
  short description.
- **`DATA.md`:** guide to the database for the dashboard group: every table and column, how to read values
  out of the raw packets, and example queries.
- `CHANGELOG.md` (this file).

## v1.0 - October 2026
The relay as it was before v1.1 (kept on the branch `v1.0-start`): live dashboard, leaderboard, live delta,
corner comparison, one run per driver, Key Vault login, automatic database on/off and firewall, nothing lost
when Azure is unreachable, read-only account for the other group, export to CSV.
