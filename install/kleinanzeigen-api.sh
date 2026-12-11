#!/usr/bin/env bash
# =============================================================================
#  🛒 Kleinanzeigen-API – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/KleinanzeigenAPI-Proxmox
#
#  Self-Host der Ebay-Kleinanzeigen-API von DanielWTE (MIT):
#  https://github.com/DanielWTE/ebay-kleinanzeigen-api
#  FastAPI + Playwright/Chromium – aus einer Docker-LXC heraus betrieben.
#  Am Ende gibt der Installer einen fertigen Block aus, den du 1:1 deinem
#  KI-Agenten geben kannst (Base-URL, Endpunkte, Regeln, Beispiele).
#
#  Architektur im Container: Docker (nesting/keyctl) → Upstream-Image
#  (python:3.14-slim + Playwright-Chromium) auf Port 8000, Host-Port wählbar.
#  Kein Login nötig, keine Datenbank, keine Persistenz – reine Lese-API.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KleinanzeigenAPI-Proxmox/main/install/kleinanzeigen-api.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 250 --memory 4096 --cores 2 --port 8000
#
#  Update / Status / Deinstall / Debug:
#    ... " --update | --status | --uninstall | --debug
#
#  Hinweis: Die API hat KEINE Authentifizierung und bindet an 0.0.0.0.
#  Wer den Port aus dem LAN erreichbar macht, legt eine offene
#  Scraping-Schnittstelle frei. Niemals ins Internet forwarden!
# =============================================================================

set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
APP_NAME="kleinanzeigen-api"
CT_HOSTNAME="kleinanzeigen-api"
RAW_URL="https://raw.githubusercontent.com/HatchetMan111/KleinanzeigenAPI-Proxmox/main/install/kleinanzeigen-api.sh"
ONE_LINER="bash -c \"\$(wget -qLO - ${RAW_URL})\""
APP_PORT="8000"
DEFAULT_CORES=2
DEFAULT_RAM=4096
DEFAULT_SWAP=512
DEFAULT_DISK=12

CT_ID=""
CT_STORAGE=""
CT_BRIDGE="vmbr0"
CT_IP=""
CT_TEMPLATE=""
WEB_PORT="$APP_PORT"
MODE="install"
DEBUG=0
ASSUME_YES=0

CT_CORES="${CT_CORES:-$DEFAULT_CORES}"
CT_MEMORY="${CT_MEMORY:-$DEFAULT_RAM}"
CT_SWAP="${CT_SWAP:-$DEFAULT_SWAP}"
CT_ROOTFS="${CT_ROOTFS:-$DEFAULT_DISK}"
UNPRIVILEGED="${UNPRIVILEGED:-1}"
TZ_NAME="${TZ:-Europe/Berlin}"
LOG_FILE="/tmp/${APP_NAME}-install.log"
STAGE_DIR=""

if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_INFO=$'\033[34m'; C_OK=$'\033[32m'
  C_WARN=$'\033[33m'; C_ERR=$'\033[31m'; C_BOLD=$'\033[1m'
else
  C_RESET=""; C_INFO=""; C_OK=""; C_WARN=""; C_ERR=""; C_BOLD=""
fi

msg_info() { echo "${C_INFO}ℹ${C_RESET} $*"; }
msg_ok()   { echo "${C_OK}✓${C_RESET} $*"; }
msg_warn() { echo "${C_WARN}!${C_RESET} $*"; }
msg_error(){ echo "${C_ERR}✗${C_RESET} $*" >&2; }
die()      { msg_error "$*"; exit 1; }

header() {
  local line="────────────────────────────────────────────────────────────"
  echo "${C_BOLD}${C_INFO}╭${line:0:58}╮${C_RESET}"
  echo "${C_BOLD}${C_INFO}│ 🛒  kleinanzeigen-api – Proxmox VE Installer        │${C_RESET}"
  echo "${C_BOLD}${C_INFO}│     Ebay-Kleinanzeigen-API (FastAPI + Playwright)   │${C_RESET}"
  echo "${C_BOLD}${C_INFO}╰${line:0:58}╯${C_RESET}"
  echo
}

on_error() {
  local ec=$1 line=$2 cmd=$3 f=1
  msg_error "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
  msg_error "Fehlgeschlagener Befehl: ${cmd}"
  while (( f < ${#FUNCNAME[@]} )); do
    msg_error "  ↳ ${FUNCNAME[$f]}() @ ${BASH_SOURCE[$((f-1))]:-?}:${BASH_LINENO[$((f-1))]:-?}"
    f=$((f+1))
  done
  if [ -f "$LOG_FILE" ]; then
    msg_info "Letzte Logzeilen (${LOG_FILE}):"
    tail -n 15 "$LOG_FILE" | sed 's/^/    /' >&2 || true
  fi
  if [ -n "${CT_ID:-}" ] && pct status "$CT_ID" &>/dev/null; then
    msg_info "Container-Logs (Setup + Docker):"
    pct exec "$CT_ID" -- sh -c '
        tail -n 30 /var/log/kleinanzeigen-api-setup.log 2>/dev/null
        echo "--- docker ps ---"
        docker ps 2>/dev/null
        echo "--- docker logs kleinanzeigen-api ---"
        docker logs --tail 30 kleinanzeigen-api 2>/dev/null
    ' 2>/dev/null | sed 's/^/    /' >&2 || true
    msg_info "Container ${CT_ID} wurde NICHT gelöscht – Inspektion: pct enter ${CT_ID}"
    msg_info "Aufräumen: pct stop ${CT_ID} && pct destroy ${CT_ID} --purge"
  fi
  msg_info "Vollständiges Log: ${LOG_FILE}"
  msg_info "Neu ausführen mit vollem bash -x-Trace:  ${ONE_LINER} --debug"
  exit "$ec"
}

usage() {
  awk 'NR==1{next} /^# =/{if(sep++) exit; next} /^#/{sub(/^# ?/,""); print}' "$0"
  exit 0
}

parse_args() {
  local -a args=("$@")
  if [[ "${0:0:1}" == "-" ]]; then
    args=("$0" "$@")
  fi
  if [[ "${args[0]:-}" == "--" ]]; then
    args=("${args[@]:1}")
  fi

  while [[ ${#args[@]} -gt 0 ]]; do
    case "${args[0]}" in
      --id|-ctid)   CT_ID="${args[1]}"; args=("${args[@]:2}") ;;
      --hostname)   CT_HOSTNAME="${args[1]}"; args=("${args[@]:2}") ;;
      --storage)    CT_STORAGE="${args[1]}"; args=("${args[@]:2}") ;;
      --cores)      CT_CORES="${args[1]}"; args=("${args[@]:2}") ;;
      --memory)     CT_MEMORY="${args[1]}"; args=("${args[@]:2}") ;;
      --swap)       CT_SWAP="${args[1]}"; args=("${args[@]:2}") ;;
      --rootfs)     CT_ROOTFS="${args[1]}"; args=("${args[@]:2}") ;;
      --bridge)     CT_BRIDGE="${args[1]}"; args=("${args[@]:2}") ;;
      --ip)         CT_IP="${args[1]}"; args=("${args[@]:2}") ;;
      --port)       WEB_PORT="${args[1]}"; args=("${args[@]:2}") ;;
      --update)     MODE="update"; args=("${args[@]:1}") ;;
      --uninstall)  MODE="uninstall"; args=("${args[@]:1}") ;;
      --status)     MODE="status"; args=("${args[@]:1}") ;;
      --yes|-y)     ASSUME_YES=1; args=("${args[@]:1}") ;;
      --debug)      DEBUG=1; args=("${args[@]:1}") ;;
      --help|-h)    usage ;;
      *)            die "Unbekannte Option: ${args[0]} (--help für Hilfe)" ;;
    esac
  done

  if [ "$DEBUG" -eq 1 ]; then
    set -x
  fi
}

validate_args() {
  case "$WEB_PORT" in
    ''|*[!0-9]*) die "Ungültiger Port: $WEB_PORT" ;;
  esac
  if [ "$WEB_PORT" -lt 1 ] || [ "$WEB_PORT" -gt 65535 ]; then
    die "Ungültiger Port: $WEB_PORT (1–65535)"
  fi
  case "$CT_MEMORY" in
    ''|*[!0-9]*) die "Ungültiges RAM-Limit: $CT_MEMORY" ;;
  esac
  if [ "$CT_MEMORY" -lt 2048 ]; then
    die "RAM mindestens 2048 MB (Chromium frisst sonst den Container – 4096 empfohlen)"
  fi
  case "$CT_ROOTFS" in
    ''|*[!0-9]*) die "Ungültige Rootfs-Größe: $CT_ROOTFS" ;;
  esac
  if [ "$CT_ROOTFS" -lt 8 ]; then
    die "Rootfs mindestens 8 GB (Docker-Image + Chromium-Buildschicht)"
  fi
  case "$CT_CORES" in
    ''|*[!0-9]*) die "Ungültige Core-Anzahl: $CT_CORES" ;;
  esac
  if [ "$CT_CORES" -lt 1 ]; then die "Mindestens 1 Core"; fi
  if [[ ! "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || [ ${#CT_HOSTNAME} -gt 63 ]; then
    die "Ungültiger Hostname: $CT_HOSTNAME"
  fi
  if [ -n "$CT_ID" ]; then
    case "$CT_ID" in
      ''|*[!0-9]*) die "Ungültige CT-ID: $CT_ID" ;;
    esac
    if [ "$CT_ID" -lt 100 ]; then die "Ungültige CT-ID: $CT_ID (mindestens 100)"; fi
  fi
}

trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

require_host_prereqs() {
  # ⚠️ Muss AUF DEM PROXMOX-HOST laufen, nicht im Container!
  if [ -f /run/systemd/container ] || [ -f /.dockerenv ] || grep -q "container=lxc" /proc/1/environ 2>/dev/null; then
    echo "✗ FEHLER: Dieser Installer muss AUF DEM PROXMOX-HOST laufen, NICHT im Container!" >&2
    echo "  Du bist gerade in einem Container (LXC/Docker)." >&2
    echo "  Führe den Installer auf dem Proxmox-Host aus:" >&2
    echo "    ${ONE_LINER}" >&2
    exit 1
  fi
  local missing=()
  for tool in pct pveam pvesm pvesh; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  if (( ${#missing[@]} > 0 )); then
    msg_error "Fehlende Proxmox-Werkzeuge: ${missing[*]}"
    msg_error "Dieser Installer muss AUF DEM PROXMOX-HOST als root ausgeführt werden."
    die "Installiere auf dem Proxmox-Host: ${ONE_LINER}"
  fi
  [ "$EUID" -eq 0 ] || die "Bitte als root auf dem Proxmox-Host ausführen."
}

find_ct_by_hostname() {
  # `pct list` enthält KEINEN Hostnamen (Spalte 2 = Status) – deshalb über
  # `pct config` pro Container den Hostnamen prüfen.
  # Bei mehreren Treffern (Altlasten aus Fehlversuchen) den NEUESTEN (höchste ID)
  # zurückgeben – sonst aktualisiert man einen alten Container, während der
  # Nutzer den neuen ansieht.
  # Wichtig: kein `grep ... && echo` in Schleifen/Pipelines – mit
  # `set -Eeuo pipefail` würde ein No-Match (Exit 1) das Skript abbrechen.
  local id found="" count=0
  for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}' | sort -n); do
    if pct config "$id" 2>/dev/null | awk -F': ' '/^hostname:/{print $2}' | grep -qx "$CT_HOSTNAME"; then
      found="$id"          # letzter = höchste ID (aufsteigend sortiert)
      count=$((count + 1))
    fi
  done
  if [ "$count" -gt 1 ]; then
    msg_warn "Mehrere Container mit Hostname '$CT_HOSTNAME' gefunden – nutze den neuesten (CT $found)."
    msg_warn "Tipp: alte aufräumen: pct list | grep $CT_HOSTNAME"
  fi
  echo "$found"
}

next_free_ctid() {
  if [ -n "$CT_ID" ]; then echo "$CT_ID"; return; fi
  pvesh get /cluster/nextid 2>/dev/null || {
    local max
    max=$(pct list 2>/dev/null | awk 'NR>1 {print $1}' | sort -n | tail -1)
    echo $(( ${max:-100} + 1 ))
  }
}

# Bevorzugt Thin-Pools (local-lvm) statt dir-Storages: neue Container landen
# automatisch auf dem großen Pool, nie auf der Host-Root-Platte.
pick_storage() {
  if [ -n "$CT_STORAGE" ]; then echo "$CT_STORAGE"; return; fi
  # Wichtig: KEIN -F'[[:space:]]+' – pvesm status rückt mit führenden Leerzeichen
  # ein, wodurch ein explizites -F ein leeres erstes Feld erzeugt und alle
  # Spalten verschiebt. Der Default-Modus von awk trimmt führenden Whitespace:
  # $1=Name  $2=Typ (thin|dir|…)  $3=Status (active|…).
  local name
  # Echte pvesm-Status-Spalten: Name Type Status Total Used Available %
  # (Thin-Pools heißen hier "lvmthin", nicht "thin"!)
  name="$(pvesm status 2>/dev/null | awk 'NR>1 && $3=="active" && ($2=="lvmthin" || $2=="thin") {print $1; exit}')"
  [ -n "$name" ] || name="$(pvesm status 2>/dev/null | awk 'NR>1 && $3=="active" && $2=="dir" {print $1; exit}')"
  if [ -z "$name" ]; then
    msg_error "Kein aktiver Storage (Typ lvmthin/thin/dir) gefunden. Verfügbare Storages:"
    pvesm status 2>/dev/null | sed 's/^/    /' >&2 || true
    die "Bitte Storage explizit angeben: --storage <name>"
  fi
  echo "$name"
}

pick_template() {
  local arch ref
  arch="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
  ref="$(pveam list local 2>/dev/null \
        | grep -oE "vztmpl/debian-1[23]-standard[^ ]*_${arch}\.tar\.zst" \
        | sort -rV | head -1 || true)"
  if [ -z "$ref" ]; then
    msg_info "Kein passendes Debian-Template vorhanden – lade herunter"
    pveam download local "debian-13-standard_${arch}.tar.zst" >/dev/null 2>&1 || true
    ref="$(pveam list local 2>/dev/null \
          | grep -oE "vztmpl/debian-1[23]-standard[^ ]*_${arch}\.tar\.zst" \
          | sort -rV | head -1 || true)"
  fi
  [ -n "$ref" ] || die "Kein Debian-Template gefunden (pveam download local …)"
  echo "local:$ref"
}

verify_ct_started() {
  local id=$1 status
  status="$(pct status "$id" 2>/dev/null | awk '{print $2}')"
  [ "$status" = "running" ] || die "Container $id läuft nicht (Status: ${status:-unbekannt})"
  msg_ok "Container $id läuft"
}

wait_ct_network() {
  local id=$1
  for _ in $(seq 1 30); do
    if pct exec "$id" -- getent hosts deb.debian.org >/dev/null 2>&1; then
      msg_ok "Netz im Container erreichbar"
      return 0
    fi
    sleep 2
  done
  die "Container $id bekommt keinen Netzwerkzugang (DNS/DHCP prüfen)"
}

# ── Der Agenten-Block: alles, was ein KI-Agent braucht, um den Endpunkt zu
#    nutzen. Wird am Ende von Install/Update UND bei --status ausgegeben. ────
print_agent_info() {
  local ip="$1" base
  base="http://${ip}:$WEB_PORT"
  echo
  echo "══════════════════════════════════════════════════════════════════"
  echo "${C_BOLD}🤖 AGENTEN-INFO – DAS KANNST DU 1:1 DEINEM KI-AGENTEN GEBEN:${C_RESET}"
  echo "══════════════════════════════════════════════════════════════════"
  cat <<EOF
Du hast Zugriff auf eine selbst-gehostete Ebay-Kleinanzeigen-API (nur Lesen).

BASE_URL=$base
OPENAPI_URL=$base/openapi.json
DOCS_URL=$base/docs
AUTH: keine. Kein Key, kein Login. Die API ist nur im LAN/VPN erreichbar –
wenn du sie nicht erreichst, liegt es am Netz, nicht an Credentials.

WICHTIG FÜR DICH:
- Die API scrapet live im Browser. Antworten dauern Sekunden:
  Suche 5–30s, Detail ~4s. Setze Timeout immer auf >=120s.
- Rufe sequenziell auf, nie parallel. Mindestens 5s Pause zwischen
  zwei Aufrufen (Kleinanzeigen drosselt sonst deine IP).
- page_count klein halten (Standard 1, normal max. 3, hartes Limit 20).
- Dubletten selbst entfernen (per adid/id in SQLite merken).
- Bei 429/500: 30–60s warten, max. 2x wiederholen, dann Fehler melden.

ENDPUNKTE
1) Suche (Listenansicht):
   GET /inserate?query=fahrrad&location=10178&radius=5&min_price=100&max_price=500
       &page=1&page_count=1&min_publish_date=2026-05-04T08:00:00
   Parameter alle optional. min_publish_date: nur Inserate ab diesem
   Zeitpunkt (Format YYYY-MM-DDTHH:MM:SS), ideal für Monitoring/Cron.
   Antwort: {success, results:[{adid, url, title, price (String ohne
   €/VB), location, description, published_at, is_top_ad, distance_km}],
   unique_results, time_taken, performance_metrics}

2) Einzeldetail:
   GET /inserat/{id}?batch_id=<deine-session-id>   <-- batch_id ist PFLICHT
   {id} = entweder reine adid (z. B. 3399373623) oder besser das volle
   URL-Segment aus dem url-Feld einer Suche (z. B. 3399373623-220-16792,
   letztes Segment der Inserat-URL).
   Antwort data: {id, title, status: active|sold|reserved|deleted,
   price:{amount, currency, negotiable}, delivery: pickup|shipping|null,
   location:{zip, city, state}, media:{images:{count,urls}, videos, audios},
   categories[], details{key:value}, features[], description,
   seller:{name, type: private|business}, extra_info:{created_at, views}}
   HTTP 404 = Inserat gelöscht/nicht gefunden.

3) Suche + Details in einem Rutsch:
   GET /inserate-detailed?query=laptop&page_count=1&max_concurrent_details=5
   (max_concurrent_details: Default 5, hartes Limit 10)

4) Viele Details auf einmal (Standard: sequenziell = sicher):
   POST /inserate/batch    {"ids": ["3379172637", "3379172638"], "max_concurrent": 1}

5) Mit einer echten Kleinanzeigen-URL suchen (alle Filter der URL zählen):
   POST /inserate-by-url   {"url": "https://www.kleinanzeigen.de/s-autos/...",
                            "max_pages": 1,
                            "min_publish_date": "2026-05-04T08:00:00"}

6) Kleinanzeigen-URL in API-Parameter umwandeln:
   POST /convert-url       {"url": "https://www.kleinanzeigen.de/s-..."}

7) GET /  = Root/Health, listet alle Endpunkte auf.

BEISPIELE
Suche:
  curl -s "$base/inserate?query=fahrrad&max_price=500&page_count=2"
Detail (batch_id nicht vergessen!):
  curl -s "$base/inserat/3399373623-220-16792?batch_id=meine-session-1"
Suche per URL:
  curl -s -X POST "$base/inserate-by-url" -H 'Content-Type: application/json' \\
    -d '{"url":"https://www.kleinanzeigen.de/s-autos/volkswagen/k0c216","max_pages":1}'

PYTHON (falls du kein HTTP-Tool hast, nutze requests mit langem Timeout):
  import requests
  BASE = "$base"
  r = requests.get(BASE + "/inserate",
                   params={"query": "e-bike", "max_price": 1500, "page_count": 1},
                   timeout=180)
  for item in r.json()["results"]:
      print(item["adid"], item["title"], item["price"], item["url"])

MONITORING-REZEPT (Cron/Agent):
  Alle 15 Minuten /inserate mit min_publish_date = Fensteranfang aufrufen,
  adids in SQLite merken, nur NEUE Treffer melden (z. B. Telegram).
  Ohne Dedupe bekommst du sonst jeden alten Treffer erneut.

Falls du OpenAPI importieren kannst: Nimm OPENAPI_URL (immer aktuell)
zusammen mit den Regeln oben. Die OpenAPI-Beschreibung ist die Wahrheit,
falls hier etwas von der Live-API abweicht.

WARTUNG (nur für den Betreiber, nicht für dich):
  Update:  $ONE_LINER --update
  Status + diesen Block erneut: $ONE_LINER --status
  Logs:    pct exec ${CT_ID} -- docker logs -f kleinanzeigen-api
══════════════════════════════════════════════════════════════════
EOF
}

do_status() {
  local id ip
  id="$(find_ct_by_hostname)"
  if [ -z "$id" ]; then msg_warn "Kein Container '$CT_HOSTNAME' vorhanden"; exit 0; fi
  CT_ID="$id"
  echo "Container: $id"
  pct status "$id" || true
  ip="$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}')"
  echo "IP: ${ip:-unbekannt}"
  echo "API: http://${ip:-<ip>}:$WEB_PORT"
  pct exec "$id" -- docker ps --filter name=kleinanzeigen-api 2>/dev/null || true
  if [ -n "$ip" ]; then
    print_agent_info "$ip"
  fi
}

do_uninstall() {
  local id
  id="$(find_ct_by_hostname)"
  if [ -z "$id" ]; then
    msg_warn "Kein Container '$CT_HOSTNAME' vorhanden – nichts zu tun"
    exit 0
  fi
  if [ "$ASSUME_YES" -ne 1 ]; then
    read -r -p "Container $id ($APP_NAME) wirklich löschen? [j/N] " reply
    case "$reply" in j|ja|J|Ja|YES|yes|y) ;; *) echo "Abbruch."; exit 0 ;; esac
  fi
  pct stop "$id" >/dev/null 2>&1 || true
  pct destroy "$id" --purge || die "Container $id konnte nicht gelöscht werden"
  msg_ok "Container $id entfernt"
}

do_install() {
  local existing ctid storage template
  existing="$(find_ct_by_hostname)"
  if [ -n "$existing" ]; then
    msg_info "Container '$CT_HOSTNAME' existiert bereits ($existing) – Update-Modus"
    MODE="update"
    CT_ID="$existing"
  fi

  ctid="${CT_ID:-$(next_free_ctid)}"
  CT_ID="$ctid"
  storage="$(pick_storage)"
  [ -n "$storage" ] || die "Storage-Erkennung lieferte leeren Namen – bitte --storage <name> setzen"
  template="${CT_TEMPLATE:-$(pick_template)}"

  if [ "$MODE" = "update" ]; then
    msg_info "Aktualisiere Container $ctid"
    if [ "$(pct status "$ctid" 2>/dev/null | awk '{print $2}')" != "running" ]; then
      msg_info "Container $ctid läuft nicht – starte ihn"
      pct start "$ctid" >/dev/null 2>&1 || die "Container $ctid konnte nicht gestartet werden"
    fi
  else
    msg_info "Erstelle Container $ctid (Storage: $storage)"
    # Docker im unprivilegierten LXC braucht nesting=1 + keyctl=1.
    pct create "$ctid" "$template" \
      --hostname "$CT_HOSTNAME" \
      --cores "$CT_CORES" \
      --memory "$CT_MEMORY" \
      --swap "$CT_SWAP" \
      --rootfs "${storage}:${CT_ROOTFS}" \
      --net0 "name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP:-dhcp},firewall=0" \
      --features "nesting=1,keyctl=1" \
      --unprivileged "$UNPRIVILEGED" \
      --onboot 1 \
      --start 1 \
      --description "kleinanzeigen-api – Ebay-Kleinanzeigen-API (FastAPI/Playwright, Port ${WEB_PORT})" \
      --tags "kleinanzeigen-api" || die "pct create fehlgeschlagen"
    msg_ok "Container $ctid erstellt"
  fi

  verify_ct_started "$ctid"
  wait_ct_network "$ctid"

  msg_info "Lade Skripte"
  STAGE_DIR="$(mktemp -d)"
  local stage="$STAGE_DIR"
  trap 'rm -rf "${STAGE_DIR:-}"' EXIT

  local ok=0
  for base in "https://raw.githubusercontent.com/HatchetMan111/KleinanzeigenAPI-Proxmox/main" \
              "https://cdn.jsdelivr.net/gh/HatchetMan111/KleinanzeigenAPI-Proxmox@main"; do
    if wget -qLO "$stage/inner.sh" "$base/install/kleinanzeigen-api-inner.sh" 2>/dev/null; then
      ok=1; break
    fi
  done
  [ "$ok" -eq 1 ] || die "Konnte kleinanzeigen-api-inner.sh nicht von GitHub laden"
  grep -q "KLEINANZEIGEN-API-INNER-VERSION" "$stage/inner.sh" \
    || die "Inner-Skript ohne Versions-Marker – CDN-Lag? Bitte erneut versuchen."

  msg_info "Übertrage Inner-Skript in Container $ctid"
  pct push "$ctid" "$stage/inner.sh" /root/kleinanzeigen-api-inner.sh --perms 0700 >/dev/null

  msg_info "Führe Installation im Container aus (Docker-Build kann Minuten dauern)"
  LOG_FILE="${LOG_FILE:-/tmp/kleinanzeigen-api-install.log}"
  if ! pct exec "$ctid" -- env \
      APP_PORT="$WEB_PORT" \
      TZ="$TZ_NAME" \
      bash -c "set -o pipefail; bash /root/kleinanzeigen-api-inner.sh 2>&1 | tee /var/log/kleinanzeigen-api-setup.log"
  then
    msg_error "Inneres Skript fehlgeschlagen – Details siehe oben"
    [ "$DEBUG" -eq 1 ] || msg_error "Erneut mit --debug starten für bash -x"
    exit 1
  fi

  verify_installation "$ctid"

  local ip
  ip="$(pct exec "$ctid" -- hostname -I 2>/dev/null | awk '{print $1}')"
  local url="http://${ip:-<container-ip>}:$WEB_PORT"
  echo
  local bar="──────────────────────────────────────────────────────────────"
  echo "${C_OK}${C_BOLD}╭${bar:0:62}╮${C_RESET}"
  echo "${C_OK}${C_BOLD}│ ✅  INSTALLATION ERFOLGREICH                            │${C_RESET}"
  echo "${C_OK}├${bar:0:62}┤${C_RESET}"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}API:${C_RESET}       %-44s ${C_OK}│${C_RESET}\n" "$url"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}OpenAPI:${C_RESET}   %-44s ${C_OK}│${C_RESET}\n" "${url}/openapi.json"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}Swagger:${C_RESET}   %-44s ${C_OK}│${C_RESET}\n" "${url}/docs"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}Container:${C_RESET} %-44s ${C_OK}│${C_RESET}\n" "$ctid ($CT_HOSTNAME)"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}Upstream:${C_RESET}  %-44s ${C_OK}│${C_RESET}\n" "github.com/DanielWTE/ebay-kleinanzeigen-api"
  echo "${C_OK}├${bar:0:62}┤${C_RESET}"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}Logs:${C_RESET}      %-44s ${C_OK}│${C_RESET}\n" "pct exec $ctid -- docker logs -f kleinanzeigen-api"
  echo "${C_OK}${C_BOLD}╰${bar:0:62}╯${C_RESET}"
  echo
  msg_warn "Die API hat KEINE Authentifizierung. Nur im LAN/VPN nutzen,"
  msg_warn "niemals einen Port-Forward ins Internet darauf zeigen."
  echo
  echo "  ${C_BOLD}Nächster Schritt: Block unten kopieren und deinem KI-Agenten geben.${C_RESET}"
  print_agent_info "${ip:-<container-ip>}"
  echo
  msg_ok "Fertig. Der Agenten-Block steht auch im Container: /opt/kleinanzeigen-api/AGENT-INFO.md (Kurzversion)"
}

verify_installation() {
  local id=$1
  msg_info "Verifiziere Installation"

  if pct exec "$id" -- docker ps --filter name=kleinanzeigen-api --format '{{.Names}}' 2>/dev/null | grep -qx "kleinanzeigen-api"; then
    msg_ok "Docker-Container kleinanzeigen-api läuft"
  else
    msg_error "Docker-Container kleinanzeigen-api läuft nicht"
    pct exec "$id" -- docker logs --tail 30 kleinanzeigen-api >&2 2>/dev/null || true
    die "Verifikation fehlgeschlagen"
  fi

  local code="" _
  for _ in $(seq 1 30); do
    code="$(pct exec "$id" -- curl -s -o /dev/null -w '%{http_code}' -m 4 "http://127.0.0.1:$WEB_PORT/" 2>/dev/null || true)"
    [ "$code" = "200" ] && break
    sleep 2
  done

  if [ "$code" = "200" ]; then
    msg_ok "API antwortet (HTTP 200 auf Port $WEB_PORT)"
  else
    msg_error "API antwortet nicht (HTTP ${code:-keine Antwort})"
    pct exec "$id" -- docker logs --tail 30 kleinanzeigen-api >&2 2>/dev/null || true
    die "Verifikation fehlgeschlagen"
  fi
}

main() {
  header
  parse_args "$@"
  validate_args
  require_host_prereqs

  case "$MODE" in
    status)    do_status; exit 0 ;;
    uninstall) do_uninstall; exit 0 ;;
  esac

  do_install
}

main "$@"
