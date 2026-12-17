#!/usr/bin/env bash
# enable-website-caddy.sh - zet de website van de dashboardgroep achter de load balancer (caddy-01), in twee versies.
#
# Draaien op caddy-01:
#   sudo bash enable-website-caddy.sh                  vraagt de eerste keer een wachtwoord voor de rig-versie
#   sudo bash enable-website-caddy.sh --new-password   ander wachtwoord voor de rig-versie
#
# Vervangt in /etc/caddy/Caddyfile het blok "Website of the dashboard group" door:
#   - BEZOEKERS (https://145-220-72-237.sslip.io en alle andere adressen): alleen kijken. Elk verzoek dat iets
#     wijzigt (alles behalve GET/HEAD/OPTIONS) krijgt 403, en de knoppen "New session" / "Start your session" /
#     "Change driver" zijn verborgen (extra CSS-regel bovenop hun eigen style.css).
#   - RIG (zelfde adres): de volledige website, dus ook "Who's driving?". Open op de rig één keer
#     https://145-220-72-237.sslip.io/rig en log in als "rig". De browser krijgt dan een cookie met een
#     geheime code (een jaar geldig) en is vanaf dat moment de rig. --new-password maakt ook een nieuwe code,
#     zodat alle eerder ingelogde browsers weer gewone bezoekers zijn.
#   - /api/listener* beantwoordt Caddy zelf met "listener draait" (dat endpoint zou een UDP-listener op de
#     webserver starten; niet nodig, de data komt via f1-bridge uit onze database).
#   - round robin naar web-01 en web-02 poort 3000, health check op /api/health
# De code van de website zelf verandert niet. Het admin panel (/admin/) blijft zoals het is.
# Eerst een back-up, daarna caddy validate; klopt de nieuwe config niet, dan blijft de oude staan.
# Veilig om opnieuw te draaien. Let op: install-proxy.sh opnieuw draaien zet "coming soon" terug,
# draai daarna dit script dan nog een keer.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Draai dit script met sudo."; exit 1; }

CF=/etc/caddy/Caddyfile
RIG_USERS=/etc/caddy/rig-users.caddy
RIG_MATCH=/etc/caddy/rig-match.caddy      # wie is de rig: de cookie met de geheime code
RIG_COOKIE=/etc/caddy/rig-cookie.caddy    # die cookie zetten na het inloggen op /rig

if [[ ! -s $RIG_USERS || "${1:-}" == "--new-password" ]]; then
  echo "Kies een wachtwoord voor de rig-versie van de website (gebruiker: rig, minstens 12 tekens)."
  read -rsp "Wachtwoord (wordt niet getoond): " PW; echo
  read -rsp "Nog een keer: " PW2; echo
  [[ "$PW" == "$PW2" ]] || { echo "Niet hetzelfde. Er is niets veranderd."; exit 1; }
  [[ ${#PW} -ge 12 ]] || { echo "Te kort (minstens 12 tekens). Er is niets veranderd."; exit 1; }
  HASH=$(caddy hash-password --plaintext "$PW")
  unset PW PW2
  ( umask 027; printf 'rig %s\n' "$HASH" > $RIG_USERS )
  rm -f $RIG_MATCH $RIG_COOKIE
fi
if [[ ! -s $RIG_MATCH || ! -s $RIG_COOKIE ]]; then
  CODE=$(openssl rand -hex 32)
  ( umask 027
    printf '@website_rig header Cookie *f1rig=%s*\n' "$CODE" > $RIG_MATCH
    printf 'header Set-Cookie "f1rig=%s; Path=/; Max-Age=31536000; HttpOnly; Secure; SameSite=Lax"\n' "$CODE" > $RIG_COOKIE )
  unset CODE
fi
chown root:caddy $RIG_USERS $RIG_MATCH $RIG_COOKIE
chmod 640 $RIG_USERS $RIG_MATCH $RIG_COOKIE

BACKUP=$CF.bak-$(date +%Y%m%d-%H%M%S)
cp -a $CF $BACKUP
echo "Back-up: $BACKUP"

python3 - "$CF" "$RIG_USERS" "$RIG_MATCH" "$RIG_COOKIE" <<'PY'
import re, sys
path, rig_users, rig_match, rig_cookie = sys.argv[1:5]
text = open(path, encoding="utf-8").read()
END = "# END website (enable-website-caddy.sh)"
patterns = [
    # versie 2 en later: tussen de markeringen
    r"(?m)^([ \t]*)# Website of the dashboard group[^\n]*\n.*?\n\1" + re.escape(END),
    # versie 1: listener-blok (404) + reverse_proxy-blok
    r"(?m)^([ \t]*)# Website of the dashboard group[^\n]*\n.*?\n\1handle /api/listener\* \{\n.*?\n\1\}\n\1handle \{\n.*?\n\1\}",
    # origineel van install-proxy.sh: "coming soon"
    r"(?m)^([ \t]*)# Website of the dashboard group[^\n]*\n\1handle \{\n.*?\n\1\}",
]
for pat in patterns:
    m = re.search(pat, text, re.S)
    if m:
        break
else:
    sys.exit("Blok '# Website of the dashboard group' niet gevonden in " + path)

PROXY = """reverse_proxy 10.10.2.10:3000 10.10.2.11:3000 {
	lb_policy round_robin
	health_uri /api/health
	health_interval 10s
	health_timeout 3s
	fail_duration 30s
}"""
LISTENER = """handle /api/listener* {
	header Content-Type application/json
	respond `{"running": true, "own": false, "port": 20777}` 200
}"""


def indent(s, n):
    return "\n".join("\t" * n + line for line in s.split("\n"))


block = f"""# Website of the dashboard group (web-01 + web-02, port 3000), in two versions.
# /api/listener would start a UDP listener on the web server. Not needed: the data comes from
# database f1 via f1-bridge. Caddy answers it itself, so the 'Who's driving?' dialog still works.
import {rig_match}
@website_change not method GET HEAD OPTIONS
@website_css {{
	path /css/style.css
	not query full=1
}}
handle {{
	route {{
		# Log in once on the rig: the browser gets the rig cookie and goes to the website
		handle /rig {{
			route {{
				basicauth bcrypt rig {{
					import {rig_users}
				}}
				import {rig_cookie}
				redir * / 303
			}}
		}}
		# RIG (browser with the rig cookie): the full website
		handle @website_rig {{
{indent(LISTENER, 3)}
			handle {{
{indent(PROXY, 4)}
			}}
		}}
		# VISITORS: look only. Nothing can be changed, and the buttons for a new session are hidden
		handle @website_change {{
			header Content-Type application/json
			respond `{{"detail": "Alleen op de F1-rig kun je een nieuwe sessie starten."}}` 403
		}}
		handle @website_css {{
			header Content-Type "text/css; charset=utf-8"
			header Cache-Control no-cache
			respond * `@import url("/css/style.css?full=1"); [data-action="new"] {{ display: none !important; }}` 200
		}}
{indent(LISTENER, 2)}
		handle {{
{indent(PROXY, 3)}
		}}
	}}
}}
{END}"""
i = m.group(1)
block = "\n".join(i + line for line in block.split("\n"))
new = text[:m.start()] + block + text[m.end():]
if new == text:
    print("Website-blok was al up-to-date; niets veranderd.")
else:
    open(path, "w", encoding="utf-8").write(new)
    print("Website-blok bijgewerkt: bezoekers alleen kijken, rig na inloggen op /rig")
PY

if ! caddy validate --config $CF --adapter caddyfile >/tmp/caddy-validate.log 2>&1; then
  cp -a $BACKUP $CF
  echo "Nieuwe configuratie klopt niet; oude teruggezet. Uitvoer van caddy validate:"
  cat /tmp/caddy-validate.log
  exit 1
fi
systemctl reload caddy
sleep 3

echo
echo "Test van de bezoekersversie (via de load balancer):"
check() {  # omschrijving, verwacht, curl-argumenten
  local code; code=$(curl -sk -o /dev/null -w '%{http_code}' "${@:3}" || true)
  [[ "$code" == "$2" ]] && echo "  OK    $1 ($code)" || echo "  FOUT  $1: $code, verwacht $2"
}
check "website opent" 200 https://localhost/
check "health" 200 https://localhost/api/health
check "coureur kiezen geweigerd" 403 -X PUT https://localhost/api/active-driver
check "rig-login vraagt wachtwoord" 401 https://localhost/rig
check "coureur aanmaken geweigerd" 403 -X POST https://localhost/api/drivers
if curl -sk https://localhost/css/style.css | grep -q 'data-action="new"'; then
  echo "  OK    knoppen voor een nieuwe sessie verborgen"
else
  echo "  FOUT  knoppen voor een nieuwe sessie niet verborgen"
fi
echo
echo "Bezoekers:  https://145-220-72-237.sslip.io"
echo "Rig:        open één keer https://145-220-72-237.sslip.io/rig en log in als rig"
