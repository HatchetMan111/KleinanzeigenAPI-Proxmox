# 🛒 Kleinanzeigen-API – Proxmox-Einzeiler-Installer

Self-Host der [Ebay-Kleinanzeigen-API von DanielWTE](https://github.com/DanielWTE/ebay-kleinanzeigen-api)
(FastAPI + Playwright/Chromium, MIT) als Docker-LXC auf Proxmox VE.

Die API liest öffentliche Inserate von kleinanzeigen.de aus und liefert sie als
JSON: Suche, Einzeldetails, Suche per Original-URL – inkl. OpenAPI-Beschreibung
und Swagger-UI unter `/docs`. **Es gibt keinen Login und keinen API-Key** –
die Schnittstelle ist fürs LAN gedacht.

## Installation

Auf dem **Proxmox-Host als root** ausführen (nicht im Container):

```sh
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KleinanzeigenAPI-Proxmox/main/install/kleinanzeigen-api.sh)"
```

> Voraussetzung: Dieses Repo muss als `HatchetMan111/KleinanzeigenAPI-Proxmox`
> auf GitHub liegen (siehe „Repo anlegen" unten), sonst läuft der Einzeiler
> nicht. Alternativ das Skript lokal ausführen: `bash install/kleinanzeigen-api.sh`
> nach einem Checkout.

Der Installer erstellt einen unprivilegierten Docker-LXC
(`nesting=1,keyctl=1`, Debian 13), klont das Upstream-Repo nach
`/opt/kleinanzeigen-api`, startet es per `docker compose` (Port 8000,
`shm_size: 1gb` für Chromium) und prüft am Ende, ob die API antwortet.

### Optionen

Hinter dem schließenden Anführungszeichen des Einzeilers anhängen:

| Option | Default | Beschreibung |
|---|---|---|
| `--id <n>` | nächste freie ID | CT-ID (≥ 100) |
| `--hostname <name>` | `kleinanzeigen-api` | Container-Hostname |
| `--storage <name>` | erster Thin-Pool, sonst `local` | Storage für Rootfs |
| `--cores <n>` | `2` | vCores |
| `--memory <MB>` | `4096` | RAM (Minimum 2048) |
| `--swap <MB>` | `512` | Swap |
| `--rootfs <GB>` | `12` | Rootfs-Größe (Minimum 8) |
| `--bridge <name>` | `vmbr0` | Netzwerk-Bridge |
| `--ip <cidr\|dhcp>` | `dhcp` | CT-IP |
| `--port <n>` | `8000` | Host-Port der API |
| `--update` | – | Upstream pullen + neu bauen |
| `--status` | – | Status + Agenten-Block erneut ausgeben |
| `--uninstall` | – | Container löschen (mit `--yes` ohne Rückfrage) |
| `--debug` | – | `bash -x`-Trace |

Existiert ein Container mit Hostname `kleinanzeigen-api` bereits, schaltet der
Installer automatisch in den Update-Modus.

## 🤖 Dem KI-Agenten geben

Am Ende der Installation (und bei jedem `--status`) gibt der Installer einen
abgegrenzten Block aus:

```
════════════════ AGENTEN-INFO – 1:1 kopierbar ════════════════
BASE_URL=http://<ct-ip>:8000
OPENAPI_URL=http://<ct-ip>:8000/openapi.json
... Endpunkte, Pflicht-Parameter, Rate-Regeln, curl-/Python-Beispiele ...
══════════════════════════════════════════════════════════════
```

Den kopierst du in deinen Agenten (Hermes, Paperclip, Claude Code, n8n …).
Er enthält u. a.:

- `BASE_URL`, OpenAPI-URL (immer aktuell – am besten direkt importieren) und `/docs`
- alle Endpunkte mit Parametern und Antwortfeldern
- die harten Regeln: **sequenziell, ≥ 5 s Pause, `page_count` klein,
  Timeout ≥ 120 s**, Dedupe per `adid` selbst machen
- ⚠️ `GET /inserat/{id}` verlangt zwingend `?batch_id=<session>` –
  das ist in der Upstream-README so nicht ersichtlich, steht aber im Code
  und ist im Block vermerkt
- fertige `curl`- und Python-Beispiele sowie ein Monitoring-Rezept für Cron

Eine statische Vorlage mit Platzhalter-IP liegt in [`AGENT.md`](AGENT.md).
Im Container liegt außerdem eine Kurzversion unter
`/opt/kleinanzeigen-api/AGENT-INFO.md`.

## Betrieb

```sh
# Logs
pct exec <ctid> -- docker logs -f kleinanzeigen-api

# Update (Upstream pullen, Image neu bauen)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KleinanzeigenAPI-Proxmox/main/install/kleinanzeigen-api.sh)" -- --update

# Deinstallieren
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KleinanzeigenAPI-Proxmox/main/install/kleinanzeigen-api.sh)" -- --uninstall
```

## Sicherheit

Die API hat **keine Authentifizierung** und bindet an `0.0.0.0`.
Nur im LAN/VPN betreiben, niemals Port-Forwarding ins Internet darauf zeigen.
Automatischer Abruf gegen die Kleinanzeigen-AGB – für privaten Gebrauch ist
das Risiko überschaubar; zurückhaltend pollen (die API ist ohnehin sequenziell
ausgelegt), sonst drosselt Kleinanzeigen die Heim-IP.

## Typische Probleme

- **Docker startet nicht / Chromium crasht:** LXC muss `nesting=1,keyctl=1`
  haben (setzt der Installer). Zusätzlich ist `shm_size: 1gb` im Compose nötig.
- **Container wird unter Last langsam / OOM:** RAM ≥ 4096 MB geben; die API
  hält bis zu 20 Browser-Kontexte (konfiguriert 10 parallel).
- **HTTP 429/500 von Kleinanzeigen:** Weniger pollen, `page_count` senken,
  Pausen einlegen. Nicht die Zahl der Suchen gleichzeitig hochdrehen.

## Repo anlegen (für den Einzeiler)

```sh
cd KleinanzeigenAPI-Proxmox
git init -b main
git add -A && git commit -m "🛒 Kleinanzeigen-API Proxmox-Installer"
# neues leeres Repo HatchetMan111/KleinanzeigenAPI-Proxmox auf GitHub anlegen, dann:
git remote add origin git@github.com:HatchetMan111/KleinanzeigenAPI-Proxmox.git
git push -u origin main
```

Danach funktioniert die Einzeiler-URL oben. Push nur per SSH (wie bei den
anderen Repos).

## Tests

```sh
bash harness/mock-run.sh   # Mock-Harness: pct/docker/git faken, keine echte Installation
```

## Upstream & Lizenz

- Upstream: [DanielWTE/ebay-kleinanzeigen-api](https://github.com/DanielWTE/ebay-kleinanzeigen-api) (MIT)
- Dieser Installer: MIT (siehe `LICENSE`)
- Fertig gehostete Version desselben Autors (Dashboard, Suchagenten, MCP,
  Credits): https://kleinanzeigen-agent.de – dieses Repo ist die
  kostenlose Self-Host-Alternative ohne UI/Key.
