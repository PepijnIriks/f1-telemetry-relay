# F1 telemetry collector - guide

Everything about using the collector, in detail. The short version is in the [README](../README.md); the
Educloud setup in [EDUCLOUD.md](EDUCLOUD.md); the database for the dashboard group in [DATA.md](DATA.md); the
admin dashboard for the infra team in [ADMIN.md](ADMIN.md).

## Contents
- [In the game](#in-the-game)
- [Starting](#starting)
- [Choosing the driver](#choosing-the-driver)
- [What happens when you change drivers](#what-happens-when-you-change-drivers)
- [Is data coming in?](#is-data-coming-in)
- [Testing without the game](#testing-without-the-game)
- [What is stored](#what-is-stored)
- [Nothing gets lost](#nothing-gets-lost)
- [Database login: Windows Credential Manager](#database-login-windows-credential-manager)
- [Compressed storage](#compressed-storage)
- [Disk space and backups](#disk-space-and-backups)
- [Read-only account for the dashboard group](#read-only-account-for-the-dashboard-group)
- [Only on this PC](#only-on-this-pc)
- [Tests](#tests)

## In the game
UDP Telemetry on, format 2022, IP 127.0.0.1 (the collector runs on the game PC itself), port 20777, send rate
20 Hz or higher. Allow Python in the Windows firewall if asked.

## Starting
Double-click `start.bat`. It:
1. checks Python and the Python packages (installs what is missing),
2. checks the database login in the Windows Credential Manager (asks for it the first time),
3. connects the Educloud VPN (`VPN_NAME` in `config/config.env`, set it up once: [EDUCLOUD.md](EDUCLOUD.md#game-pc-vpn-to-the-database)).
   When that fails it says so and starts anyway: the data then waits on this PC,
4. opens the small "F1 driver" window and starts the collector in the black window.

Stop with Ctrl+C or by closing the black window: what did not reach the database yet is saved on this PC first.

## Choosing the driver
Two ways, both doing the same thing (the current run is closed and a new run starts for the new driver):

| Where | How |
|---|---|
| **"F1 driver" window** | Opens by itself next to the collector. Click a name (or press 1-9). Type a new name + Enter to add, right-click a name to remove it. "Always on top" keeps it above the game (game in windowed / borderless mode) |
| **Black window** | Type the number of a name (or a new name) and press Enter. Enter on an empty line shows the list |

The names come from `DRIVERS=` in `config/config.env`; names added later are remembered in `config/drivers.json`.
When `start.bat` starts you can also pick the first driver by number. Turn the window off with `DRIVER_MENU=0`.

## What happens when you change drivers
When you pick another name, the collector:
- closes the run of the previous driver (it stays in the database with that driver's name),
- starts a new run for the new driver with the next game data, even if the game session just continues
  (you don't have to restart the session).

The lap that is in progress at the moment of the switch is driven by two people, so it is marked invalid.
Tip: switch in the garage or at the start of an out lap. If the current run has no name yet, setting a name
just gives that run the name (no new run). In the black window you see lines starting with `[DRIVER]`.

## Is data coming in?
- **Black window:** `[DB] Connected to 10.1.1.20 - tables ready, data is being stored`, a `[LAP]` line per
  completed lap, and every minute a `[STATUS]` line: packets in the last minute, stored in total, and whether the
  database can be reached.
- **On this PC:** http://127.0.0.1:8000/api/status shows the same as JSON.
- **For the infra team, anywhere:** the heartbeat in the table `f1_status` (every 30 seconds) and the admin
  dashboard in Grafana ([ADMIN.md](ADMIN.md)).

## Testing without the game
`start.bat test` starts a fake game that drives laps in Barcelona (4x faster than real time) and stores its
data like a real race, with driver **TEST**. That tests the whole chain: VPN, database login, firewalls and
tables. The dashboard group leaves `TEST` out ([DATA.md](DATA.md)). Close both windows when you are done.

## What is stored
The tables are created right after connecting (even without data) and start with `f1_`,
so they never clash with other tables in the same database:
- `f1_telemetry_raw`: every packet with timestamp, driver, session, run, type, frame, session time and the raw bytes
- `f1_sessions`: one row per **run** (`run_id`; one driver each) with the game session, driver, track, track length, session type, start, end
- `f1_laps`: lap time and sector times per lap per run, with a flag for invalid laps
- `f1_corners`: per run, lap and official corner: corner time, entry/minimum/exit speed, braking point and full-throttle point
- `f1_lap_traces`: per run and lap: speed, throttle, brake and lap time every 2 metres of the lap (arrays), for speed graphs

Runs stored before the driver-switch feature keep `run_id` = their `session_uid`; the collector adds the new
columns itself on start (nothing to do by hand).

Every table and column is explained in [DATA.md](DATA.md) (written for the group that builds the dashboard).
- `f1_status`: the heartbeat of the collector (one row, every 30 seconds)

## Nothing gets lost
Everything that is not in the database yet (VPN down, pg-01 being updated, no internet, collector closed) is
written to the folder `data\spool` on this PC. As soon as the database can be reached again, the collector sends
those files (oldest first, new data waits until they are in) and only removes a file after the database
confirmed it. This also works after a restart, a closed window or a PC shutdown. In the black window you see
`[DB] Sent ... saved packets from this PC to the database`. Don't delete `data\spool` while it has files.

## Database login: Windows Credential Manager
No username or password is stored in the code, in `config/config.env` or on GitHub. The full login line
(`postgresql://f1_relay:<password>@10.1.1.20:5432/f1?sslmode=require`) is kept in the
**Windows Credential Manager** of each PC (Control Panel > Credential Manager > Windows Credentials >
`f1-telemetry-relay`).

`start.bat` asks for it the first time on a computer (later again: `tools.bat` > 6 Database login). On pg-01,
show the line with `sudo bash install-educloud.sh --show` and paste it (you don't see it while pasting). Or press
Enter and type the address and password separately. The login is tested before it is stored (the VPN must be
connected for that test). Note: everyone who uses the same Windows account on the game PC can use the stored
login. For a quick local test you can pass a connection string in the environment variable `DATABASE_URL`.

## Compressed storage
The raw packets are by far the biggest part of the database. Run **`tools.bat` > 3 Compress the database** once
(collector closed) to store them compressed. **All data is kept** and stays readable with normal SQL, for the
CSV export and the dashboard group alike.

How it works:
1. The packets are copied in steps into a TimescaleDB table that is split per week. Weeks that are over and
   7 days old are compressed; from then on that happens automatically.
2. The copy is checked before anything is swapped: same number of packets, same number of bytes, same ids.
3. Only then the tables are swapped (in one go). The old uncompressed table stays as `f1_telemetry_raw_old`
   until you type `YES`, or later with `tools.bat` > 4 (which checks again first).

Safe to stop: close the window at any moment and start it again, it continues where it was. It pauses on its
own before the database gets within 3 GB of its storage limit (`DB_STORAGE_GB` in `config/config.env`). `tools.bat` > 5 removes only a
half-made copy, never your data.

TimescaleDB must be installed on the server; `install-educloud.sh` does that. If it is not, the script says
so (run `install-educloud.sh` on pg-01 again) and meanwhile offers a smaller clean-up: the big
index on `session_uid` is replaced by a small one for only the old rows that have no `run_id`.
It can also compress the `f22_` tables of the earlier collector.

How much space it saves depends on the data: in a test with simulated races the raw packets became
about 19x smaller; real game data varies more, so expect less. After the upgrade the black window shows the
real number every 10 minutes (`[DB] Storage: ... compressed 6.2x (saves ... GB)`).

## Disk space and backups
- **Nothing is ever thrown away:** every packet is stored, so all data can be found later.
- **Compressed:** after the compression (`tools.bat` > 3) the packets take far less space on pg-01's disk.
- **Warning before it is full:** a full disk stops PostgreSQL. When the database passes `DB_WARN_GB`
  (default 35), the black window shows a warning, so pg-01's disk can be made bigger in Educloud in time.
  Set `DB_STORAGE_GB` to the size of pg-01's disk.
- The size is printed every 10 minutes in the black window (`[DB] Storage: ...`) and is in the heartbeat.
- **Backups:** every night at 04:15 pg-01 writes a full backup to `/var/backups/f1` (the last 14 days are kept).
  Make one by hand with `sudo f1-backup`. These backups are on pg-01 itself: for a copy elsewhere, use
  `tools.bat` > 2 (CSV export) or download a `.dump` file with `scp` (see [EDUCLOUD.md](EDUCLOUD.md)).

## Read-only account for the dashboard group
Run `tools.bat` > 7 (VPN connected). It makes the account `f1_reader` that can read every table, also tables made
later, but can never change or delete anything. The window shows its login once (it is also kept in the Windows
Credential Manager of this PC); send it to the dashboard group privately. Running it again gives a new password
(the old one stops working). pg-01 lets `f1_reader` in from the App tier (their website) and through the VPN.

## Only on this PC
The telemetry port and the small API only accept connections from this PC (`UDP_HOST=127.0.0.1`, the API always
on 127.0.0.1), so nobody else on the (school) wifi can send fake game data or change the driver.
If the game runs on another computer, set `UDP_HOST=0.0.0.0` and allow UDP 20777 in the Windows firewall.

## Tests
`tools.bat` > 8: the automated tests run in a few seconds, without the game and without the real database. They
send a recorded (simulated) race through the collector and check that every packet is passed on unchanged, that
laps, sectors, corners and lap traces come out right, that a driver switch starts a new run, that the run
overview and the heartbeat are filled, and the safety net on disk. Database tests (including the whole
compression upgrade) run when `TEST_DATABASE_URL` points to a local, empty test database; on GitHub they always
run, against a throw-away database.
