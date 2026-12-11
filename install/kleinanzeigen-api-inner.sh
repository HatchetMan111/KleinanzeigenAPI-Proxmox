#!/usr/bin/env bash
# Kleinanzeigen-API – inneres Installationsskript, läuft im LXC.
# Installer für das Upstream-Projekt von DanielWTE (MIT):
# https://github.com/DanielWTE/ebay-kleinanzeigen-api
# (FastAPI + Playwright/Chromium, wird hier per Docker betrieben.)
# Versions-Marker: KLEINANZEIGEN-API-INNER-VERSION 1
set -Eeuo pipefail

APP_DIR="${APP_DIR:-/opt/kleinanzeigen-api}"
APP_PORT="${APP_PORT:-8000}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/DanielWTE/ebay-kleinanzeigen-api.git}"
CONTAINER_NAME="kleinanzeigen-api"

msg_info()  { echo -e " \033[34mℹ\033[0m $*"; }
msg_ok()    { echo -e " \033[32m✓\033[0m $*"; }
msg_error() { echo -e " \033[31m✗\033[0m $*" >&2; }

on_error() {
  local rc=$1 line=$2
  msg_error "Fehler im Inner-Skript (Exit $rc, Zeile $line): $BASH_COMMAND"
  if command -v docker >/dev/null 2>&1; then
    msg_error "Letzte Container-Logs:"
    docker logs --tail 40 "$CONTAINER_NAME" 2>/dev/null | sed 's/^/    /' >&2 || true
  fi
  exit "$rc"
}
trap 'on_error $? $LINENO' ERR

msg_info "Stelle sicher, dass DNS funktioniert"
for _ in 1 2 3; do
  if getent hosts deb.debian.org >/dev/null 2>&1 || getent hosts github.com >/dev/null 2>&1; then break; fi
  sleep 2
done

msg_info "Installiere Basis-Pakete (curl, git, ca-certificates)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  ca-certificates curl git >/dev/null

# Docker: offizielles Install-Skript, nur wenn noch nicht vorhanden.
# (Im LXC läuft das nur mit nesting=1,keyctl=1 – setzt der Outer-Installer.)
if ! command -v docker >/dev/null 2>&1; then
  msg_info "Installiere Docker"
  curl -fsSL https://get.docker.com | sh >/dev/null
fi
command -v docker >/dev/null 2>&1 || { msg_error "Docker fehlt nach Installation"; exit 1; }
msg_ok "Docker vorhanden: $(docker --version 2>/dev/null | head -1)"

msg_info "Docker-Dienst aktivieren (Autostart)"
if command -v systemctl >/dev/null 2>&1; then
  systemctl enable docker >/dev/null 2>&1 || true
fi

# Upstream holen oder aktualisieren. Die docker-compose.yml unten ist eine
# eigene, ungetrackte Datei im Repo-Verzeichnis – git pull fasst sie nicht an.
msg_info "Upstream-API holen ($UPSTREAM_URL)"
if [ -d "$APP_DIR/.git" ]; then
  msg_info "Aktualisiere bestehenden Checkout"
  git -C "$APP_DIR" pull --ff-only
elif [ -d "$APP_DIR" ] && [ -n "$(ls -A "$APP_DIR" 2>/dev/null)" ] && [ ! -f "$APP_DIR/Dockerfile" ]; then
  msg_error "$APP_DIR existiert, ist aber kein Checkout der Upstream-API – Abbruch."
  exit 1
else
  rm -rf "${APP_DIR:?}"
  git clone --depth 1 "$UPSTREAM_URL" "$APP_DIR"
fi
[ -f "$APP_DIR/Dockerfile" ] || { msg_error "Kein Dockerfile im Checkout – falsches Repo?"; exit 1; }
[ -f "$APP_DIR/main.py" ]    || { msg_error "Kein main.py im Checkout – falsches Repo?"; exit 1; }

msg_info "docker-compose.yml schreiben (Host-Port $APP_PORT → Container 8000, shm 1gb)"
cat > "$APP_DIR/docker-compose.yml" <<EOF
services:
  kleinanzeigen-api:
    build: .
    container_name: $CONTAINER_NAME
    restart: unless-stopped
    ports:
      - "${APP_PORT}:8000"
    # Chromium braucht ein großes /dev/shm, sonst crasht er unter Last.
    shm_size: "1gb"
    environment:
      # 0 = Bilder/Fonts/Ad-Scripts blocken (spart 35–50 % Transfer, Standard des Upstreams)
      BROWSER_DISABLE_RESOURCE_BLOCKING: "0"
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://localhost:8000/docs')"]
      interval: 15s
      timeout: 5s
      start_period: 30s
      retries: 3
EOF

msg_info "Baue Image und starte Container (erster Build dauert einige Minuten)"
docker compose -f "$APP_DIR/docker-compose.yml" up -d --build

msg_info "Warte auf API (http://127.0.0.1:$APP_PORT/)"
ok=0
for _ in $(seq 1 60); do
  if curl -fs -m 3 "http://127.0.0.1:$APP_PORT/" >/dev/null 2>&1; then
    ok=1; break
  fi
  sleep 2
done
if [ "$ok" -ne 1 ]; then
  msg_error "API antwortet nicht auf Port $APP_PORT"
  docker logs --tail 40 "$CONTAINER_NAME" >&2 2>/dev/null || true
  exit 1
fi
msg_ok "API antwortet auf Port $APP_PORT"

# Kurzinfo für den Agenten direkt im Container ablegen. Den vollständigen,
# zum Druck optimierten Block gibt der Outer-Installer am Ende aus
# (gleicher Inhalt auch per --status jederzeit wiederholbar).
CT_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
BASE_URL="http://${CT_IP:-<container-ip>}:$APP_PORT"
cat > "$APP_DIR/AGENT-INFO.md" <<EOF
# Kleinanzeigen-API – Agenten-Kurzinfo
BASE_URL=$BASE_URL
OPENAPI_URL=$BASE_URL/openapi.json
DOCS_URL=$BASE_URL/docs
AUTH=none (nur LAN/VPN, niemals ins Internet forwarden)
VOLLSTÄNDIGER AGENTEN-PROMPT: Einzeiler-Installer erneut mit --status ausführen
oder AGENT.md im Installer-Repo lesen. Timeout >=120s (Browser-Scraping),
sequenziell mit >=5s Pause, page_count klein halten, per adid deduplizieren.
EOF

msg_ok "Installation abgeschlossen"
