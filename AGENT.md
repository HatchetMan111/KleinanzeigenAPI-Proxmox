# Agenten-Vorlage (Platzhalter-IP ersetzen, dann 1:1 an deinen Agenten geben)

Der Installer gibt diesen Block am Ende mit der echten Container-IP aus.
Falls du ihn vor der Installation vorbereiten willst: `<container-ip>` und
Port ersetzen.

---

Du hast Zugriff auf eine selbst-gehostete Ebay-Kleinanzeigen-API (nur Lesen).

BASE_URL=http://<container-ip>:8000
OPENAPI_URL=http://<container-ip>:8000/openapi.json
DOCS_URL=http://<container-ip>:8000/docs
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
  curl -s "http://<container-ip>:8000/inserate?query=fahrrad&max_price=500&page_count=2"
Detail (batch_id nicht vergessen!):
  curl -s "http://<container-ip>:8000/inserat/3399373623-220-16792?batch_id=meine-session-1"
Suche per URL:
  curl -s -X POST "http://<container-ip>:8000/inserate-by-url" -H 'Content-Type: application/json' \
    -d '{"url":"https://www.kleinanzeigen.de/s-autos/volkswagen/k0c216","max_pages":1}'

PYTHON (falls du kein HTTP-Tool hast, nutze requests mit langem Timeout):
  import requests
  BASE = "http://<container-ip>:8000"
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
