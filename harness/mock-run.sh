#!/usr/bin/env bash
# =============================================================================
#  🧪 KleinanzeigenAPI-Proxmox – Mock-Harness
#  Testet install/kleinanzeigen-api.sh gegen eine gemockte Proxmox-Umgebung
#  (pct/pvesh/pveam/pvesm/dpkg/wget als Mocks, Outer läuft per
#   `unshare -rm` als Fake-Root) und das Inner-Skript echt gegen
#   gemocktes apt-get/git/docker/curl.
#  Geprüft werden u. a.: CT-Create-Argumente (nesting/keyctl/onboot),
#  Storage-Wahl, Agenten-Block am Ende (BASE_URL, batch_id-Pflicht,
#  Endpunkte, Beispiele), Update/Status/Uninstall und das generierte
#  docker-compose.yml des Inner-Skripts.
#  Usage: bash harness/mock-run.sh   (Exit 0 = alle Assertions grün)
# =============================================================================
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/kleinanzeigen-api.sh"
INNER="$ROOT/install/kleinanzeigen-api-inner.sh"
[[ -f "$SCRIPT" && -f "$INNER" ]] || { echo "✘ Installer nicht gefunden"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt"; exit 1; }

WORK=$(mktemp -d /tmp/ka-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
cleanup() { [[ "$KEEP" == "1" ]] && echo "(Behalten: $WORK)" || rm -rf "$WORK"; }
trap cleanup EXIT

STATE="$WORK/state"
MOCKBIN="$WORK/bin"
INNERBIN="$WORK/bin-inner"
mkdir -p "$STATE" "$MOCKBIN" "$INNERBIN" "$WORK/home" "$WORK/pushed"
FAKE_IP="10.120.5.42"
echo "$FAKE_IP" > "$STATE/ct_ip"
# Exportieren, damit der Runner ($WORK/run-outer.sh, Kindprozess) sie erbt.
export WORK STATE MOCKBIN ROOT SCRIPT

PASSED=0; FAILED=0; CUR=""
pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t()    { CUR="$1"; echo "▶ $1"; }
assert_exit() {
  if [[ "$RC" == "$1" ]]; then pass "exit=$RC (erwartet $1)"
  else fail "exit=$RC (erwartet $1)"; fi
}
assert_out() {
  if grep -qF -- "$1" "$WORK/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
  else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
  if grep -qF -- "$1" "$WORK/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
  else pass "Ausgabe enthält nicht: $1"; fi
}
assert_calls() { # calls.log muss needle enthalten
  if grep -qF -- "$1" "$STATE/calls.log" 2>/dev/null; then pass "Calls enthalten: $1"
  else fail "Calls enthalten NICHT: $1"; fi
}
assert_no_calls() {
  if grep -qF -- "$1" "$STATE/calls.log" 2>/dev/null; then fail "Calls enthalten (sollten nicht): $1"
  else pass "Calls enthalten nicht: $1"; fi
}
assert_file_contains() {
  if [[ -f "$1" ]] && grep -qF -- "$2" "$1"; then pass "Datei ${1#$WORK/} enthält: $2"
  else fail "Datei ${1#$WORK/} enthält NICHT: $2"; fi
}

reset_state() {
  : > "$STATE/calls.log"; : > "$STATE/ct_list"
  rm -f "$STATE"/ct_* "$STATE"/nextid "$STATE"/*_fail "$STATE"/health_down \
        "$STATE"/inner_status "$STATE"/docker_down "$STATE"/no_thin "$STATE"/stack_up
  echo "$FAKE_IP" > "$STATE/ct_ip"
  rm -rf "$WORK/pushed" "$WORK/inner-test"
  mkdir -p "$WORK/pushed"
}
reset_calls() { : > "$STATE/calls.log"; }
setup_existing_ct() {
  echo "214 running kleinanzeigen-api" > "$STATE/ct_list"
  echo "running" > "$STATE/ct_214.status"
  echo "kleinanzeigen-api" > "$STATE/ct_214.hostname"
}

# ── Mocks: Proxmox-Host ─────────────────────────────────────────────────────
cat > "$MOCKBIN/pct" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${STATE:?}"; WORK="${WORK:?}"
echo "pct $*" >> "$STATE/calls.log"
cmd="${1:-}"; id="${2:-}"
case "$cmd" in
  list)
    printf 'VMID       Status     Lock Name\n'
    [[ -s "$STATE/ct_list" ]] && cat "$STATE/ct_list"
    exit 0 ;;
  status)
    [[ -f "$STATE/ct_${id}.status" ]] || exit 2
    echo "status: $(cat "$STATE/ct_${id}.status")"; exit 0 ;;
  config)
    [[ -f "$STATE/ct_${id}.status" ]] || exit 2
    echo "hostname: $(cat "$STATE/ct_${id}.hostname" 2>/dev/null || echo ct-$id)"
    exit 0 ;;
  create)
    echo "$*" > "$STATE/ct_${id}.create.args"
    hostname="ct-$id"; prev=""
    for a in "$@"; do [[ "$prev" == "--hostname" ]] && hostname="$a"; prev="$a"; done
    echo "$hostname" > "$STATE/ct_${id}.hostname"
    echo "running" > "$STATE/ct_${id}.status"
    echo "$id running $hostname" >> "$STATE/ct_list"
    exit 0 ;;
  start) echo "running" > "$STATE/ct_${id}.status"; exit 0 ;;
  stop)  echo "stopped" > "$STATE/ct_${id}.status"; exit 0 ;;
  destroy)
    sed -i "/^$id /d" "$STATE/ct_list"
    rm -f "$STATE/ct_${id}".status "$STATE/ct_${id}".hostname "$STATE/ct_${id}.create.args"
    exit 0 ;;
  push)
    src="$3"; dst="$4"
    mkdir -p "$WORK/pushed$(dirname "$dst")"
    cp "$src" "$WORK/pushed$dst"
    exit 0 ;;
  exec)
    shift 2
    [[ "${1:-}" == "--" ]] && shift
    S="$*"
    if [[ "$S" == *"hostname -I"* ]]; then
      cat "$STATE/ct_ip" 2>/dev/null || echo "10.120.5.42"; echo " "
      exit 0
    fi
    if [[ "$S" == *"kleinanzeigen-api-inner.sh"* ]]; then
      f="$WORK/pushed/root/kleinanzeigen-api-inner.sh"
      if [[ -f "$STATE/inner_fail" ]]; then echo "mock: inner fehlgeschlagen" >&2; exit 1; fi
      if [[ -f "$f" ]] && bash -n "$f" 2>/dev/null; then echo "INNER_OK" >> "$STATE/inner_status";
      else echo "INNER_FAIL" >> "$STATE/inner_status"; fi
      echo "mock: inner gelaufen"
      exit 0
    fi
    if [[ "$S" == *"docker ps"* ]]; then
      [[ -f "$STATE/docker_down" ]] && exit 0
      if [[ "$S" == *"--format"* ]]; then echo "kleinanzeigen-api";
      else printf 'CONTAINER ID   NAMES               STATUS\nabc123         kleinanzeigen-api   Up 2 minutes\n'; fi
      exit 0
    fi
    if [[ "$S" == *"docker logs"* ]]; then echo "mock docker log"; exit 0; fi
    if [[ "$S" == *"getent hosts"* ]]; then exit 0; fi
    if [[ "$S" == *"curl"* ]]; then
      if [[ -f "$STATE/health_down" ]]; then echo "000"; exit 7; fi
      if [[ "$S" == *"http_code"* ]]; then echo "200"; else echo '{"status":"ok"}'; fi
      exit 0
    fi
    exit 0 ;;
  *) echo "mock-pct: unbekannt $cmd" >&2; exit 1 ;;
esac
MOCK

cat > "$MOCKBIN/pvesh" <<'MOCK'
#!/usr/bin/env bash
set -u
echo "pvesh $*" >> "${STATE:?}/calls.log"
if [[ -s "$STATE/nextid" ]]; then cat "$STATE/nextid"; else echo 214; fi
exit 0
MOCK

cat > "$MOCKBIN/pveam" <<'MOCK'
#!/usr/bin/env bash
set -u
echo "pveam $*" >> "${STATE:?}/calls.log"
case "${1:-}" in
  list) echo "vztmpl/debian-13-standard_13.6-1_amd64.tar.zst  123456789"; exit 0 ;;
  download) exit 0 ;;
esac
exit 0
MOCK

cat > "$MOCKBIN/pvesm" <<'MOCK'
#!/usr/bin/env bash
set -u
echo "pvesm $*" >> "${STATE:?}/calls.log"
# Echtes pvesm-Format: Name Type Status Total Used Available %
printf 'Name            Type     Status     Total           Used       Available     Capacity\n'
printf 'local           dir      active     20.00G          3.00G      17.00G            15%%\n'
[[ -f "$STATE/no_thin" ]] || printf 'local-lvm       lvmthin  active     157.00G         10.00G     147.00G             6%%\n'
exit 0
MOCK

cat > "$MOCKBIN/dpkg" <<'MOCK'
#!/usr/bin/env bash
[[ "${1:-}" == "--print-architecture" ]] && echo amd64
exit 0
MOCK

cat > "$MOCKBIN/wget" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${STATE:?}"; REPO_ROOT="${REPO_ROOT:?}"
echo "wget $*" >> "$STATE/calls.log"
[[ -f "$STATE/wget_fail" ]] && exit 4
outfile=""; url=""; prev=""
for a in "$@"; do
  case "$prev" in -O|-qLO|-LO|-qO) outfile="$a" ;; esac
  case "$a" in http://*|https://*) url="$a" ;; esac
  prev="$a"
done
case "$url" in
  *kleinanzeigen-api-inner.sh*)
    [[ -n "$outfile" ]] || { echo "mock wget: kein -O-Ziel" >&2; exit 1; }
    cp "$REPO_ROOT/install/kleinanzeigen-api-inner.sh" "$outfile"
    exit 0 ;;
esac
echo "mock wget: unbekannte URL $url" >&2; exit 1
MOCK

cat > "$MOCKBIN/sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

# ── Mocks: Inner-Skript (im LXC) ────────────────────────────────────────────
cat > "$INNERBIN/apt-get" <<'MOCK'
#!/usr/bin/env bash
echo "apt-get $*" >> "${STATE:?}/calls.log"
exit 0
MOCK

cat > "$INNERBIN/git" <<'MOCK'
#!/usr/bin/env bash
set -u
echo "git $*" >> "${STATE:?}/calls.log"
case "${1:-}" in
  clone)
    target="${!#}"
    mkdir -p "$target/.git"
    echo "FROM python:3.14-slim-bookworm" > "$target/Dockerfile"
    echo "# upstream mock" > "$target/main.py"
    exit 0 ;;
  -C) exit 0 ;;   # pull --ff-only
esac
exit 0
MOCK

cat > "$INNERBIN/docker" <<'MOCK'
#!/usr/bin/env bash
set -u
echo "docker $*" >> "${STATE:?}/docker.log"
case "${1:-}" in
  --version) echo "Docker version 27.5.1, build mock" ;;
  compose)
    case " $* " in *" up "*) touch "$STATE/stack_up" ;; esac
    exit 0 ;;
  logs) echo "mock docker log" ;;
esac
exit 0
MOCK

cat > "$INNERBIN/curl" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${STATE:-}"
url=""
for a in "$@"; do case "$a" in http://*|https://*) url="$a" ;; esac; done
case "$url" in
  *get.docker.com*)
    printf '#!/usr/bin/env bash\necho "mock docker installiert"\n'; exit 0 ;;
esac
[[ -n "$STATE" && -f "$STATE/health_down" ]] && exit 7
echo '{"message":"Welcome","status":"operational"}'
exit 0
MOCK

cat > "$INNERBIN/systemctl" <<'MOCK'
#!/usr/bin/env bash
echo "systemctl $*" >> "${STATE:?}/calls.log"
exit 0
MOCK

cat > "$INNERBIN/getent" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

cat > "$INNERBIN/hostname" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "-I" ]]; then echo "${FAKE_IP:-10.120.5.42}"; else echo "kleinanzeigen-api"; fi
exit 0
MOCK

cat > "$INNERBIN/sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

chmod +x "$MOCKBIN"/* "$INNERBIN"/*

# ── Runner (Outer als Fake-Root) ────────────────────────────────────────────
cat > "$WORK/run-outer.sh" <<'RUNNER'
#!/usr/bin/env bash
# Im User-Namespace (Fake-Root): Container-Marker ausblenden, falls vorhanden.
mount -t tmpfs tmpfs /run/systemd 2>/dev/null || true
rm -f /run/systemd/container 2>/dev/null || true
exec env -i \
  PATH="$MOCKBIN:/usr/bin:/bin" HOME="$WORK/home" \
  STATE="$STATE" WORK="$WORK" REPO_ROOT="$ROOT" TERM=dumb \
  bash "$SCRIPT" "$@"
RUNNER
chmod +x "$WORK/run-outer.sh"

RC=0
run_outer() {
  : > "$WORK/out.log"
  unshare -rm bash "$WORK/run-outer.sh" "$@" >> "$WORK/out.log" 2>&1
  RC=$?
}
run_inner() { # $1 = APP_DIR, $2 = APP_PORT
  : > "$WORK/out.log"; : > "$STATE/docker.log"
  env -i PATH="$INNERBIN:/usr/bin:/bin" HOME="$WORK/home" TERM=dumb \
    STATE="$STATE" FAKE_IP="$FAKE_IP" APP_DIR="$1" APP_PORT="$2" \
    bash "$INNER" >> "$WORK/out.log" 2>&1
  RC=$?
}

# ══════════════════════════════ Cases ══════════════════════════════════════

t "Syntax & Shellcheck"
bash -n "$SCRIPT" && pass "outer bash -n" || fail "outer bash -n"
bash -n "$INNER" && pass "inner bash -n" || fail "inner bash -n"
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -S warning "$SCRIPT" "$INNER" >/dev/null 2>&1 \
    && pass "shellcheck -S warning sauber" || fail "shellcheck meldet"
fi

t "Hilfe & unbekannte Option"
reset_state
run_outer --help
assert_exit 0
assert_out "One-Click-Installer"
assert_out "--status"
run_outer --bogus
assert_exit 1
assert_out "Unbekannte Option: --bogus"

t "Ungültige Argumente"
reset_state
run_outer --memory 1024
assert_exit 1; assert_out "mindestens 2048 MB"
run_outer --port 99999
assert_exit 1; assert_out "Ungültiger Port"
run_outer --rootfs 4
assert_exit 1; assert_out "mindestens 8 GB"
run_outer --id 42
assert_exit 1; assert_out "Ungültige CT-ID"
run_outer --hostname "schlecht name"
assert_exit 1; assert_out "Ungültiger Hostname"

t "Installation (Happy Path)"
reset_state
run_outer
assert_exit 0
assert_out "Erstelle Container 214 (Storage: local-lvm)"
assert_out "Container 214 erstellt"
assert_out "API antwortet (HTTP 200 auf Port 8000)"
assert_out "INSTALLATION ERFOLGREICH"
# Agenten-Block ist das Herzstück:
assert_out "AGENTEN-INFO"
assert_out "BASE_URL=http://10.120.5.42:8000"
assert_out "OPENAPI_URL=http://10.120.5.42:8000/openapi.json"
assert_out "batch_id ist PFLICHT"
assert_out "/inserate/batch"
assert_out "/inserate-by-url"
assert_out "/convert-url"
assert_out "query=fahrrad"
assert_out "Timeout"
assert_calls "pct create 214"
assert_calls "nesting=1,keyctl=1"
assert_calls "--onboot 1"
assert_calls "--memory 4096"
assert_file_contains "$STATE/ct_214.create.args" "--unprivileged 1"
assert_file_contains "$WORK/pushed/root/kleinanzeigen-api-inner.sh" "KLEINANZEIGEN-API-INNER-VERSION"
grep -qx "INNER_OK" "$STATE/inner_status" 2>/dev/null \
  && pass "inner bash -n ok (INNER_OK)" || fail "inner bash -n" "$(cat "$STATE/inner_status" 2>/dev/null)"

t "Agenten-Block enthält keine ungefüllten Platzhalter"
reset_state
run_outer >/dev/null 2>&1
# (run_outer oben lief ins selbe out.log; Block dort prüfen)
if grep -qF -- "BASE_URL=http://<container-ip>" "$WORK/out.log"; then
  fail "BASE_URL enthält Platzhalter"
else
  pass "BASE_URL mit echter IP gefüllt"
fi
if grep -qF -- '${ip}' "$WORK/out.log"; then fail "ungefüllte Variable im Block"
else pass "keine ungefüllten Variablen im Block"; fi

t "Eigene Werte (--id/--port/--memory/--cores)"
reset_state
run_outer --id 230 --port 18000 --memory 6144 --cores 4
assert_exit 0
assert_no_out "Nächste freie CT-ID"
assert_file_contains "$STATE/ct_230.create.args" "--memory 6144"
assert_file_contains "$STATE/ct_230.create.args" "--cores 4"
assert_out "BASE_URL=http://10.120.5.42:18000"

t "Nur dir-Storage (kein Thin-Pool)"
reset_state
touch "$STATE/no_thin"
run_outer
assert_exit 0
assert_out "(Storage: local)"

t "Vorhandener Container → automatisches Update"
reset_state
setup_existing_ct
run_outer
assert_exit 0
assert_out 'existiert bereits (214) – Update-Modus'
assert_out "Aktualisiere Container 214"
assert_no_calls "pct create"

t "Update findet gestoppten CT und startet ihn"
reset_state
setup_existing_ct
echo "stopped" > "$STATE/ct_214.status"
run_outer --update
assert_exit 0
assert_calls "pct start 214"

t "Status (mit Agenten-Block)"
reset_state
setup_existing_ct
run_outer --status
assert_exit 0
assert_out "Container: 214"
assert_out "AGENTEN-INFO"
assert_out "BASE_URL=http://10.120.5.42:8000"

t "Status ohne Container"
reset_state
run_outer --status
assert_exit 0
# Die Status-Meldung ohne CT lautet "Kein Container ... vorhanden":
grep -qF "Kein Container 'kleinanzeigen-api' vorhanden" "$WORK/out.log" \
  && pass "Status meldet fehlenden Container" || fail "Status-Meldung fehlt"

t "Uninstall (mit --yes)"
reset_state
setup_existing_ct
run_outer --uninstall --yes
assert_exit 0
assert_out "Container 214 entfernt"
assert_calls "pct destroy 214 --purge"

t "Uninstall ohne Container"
reset_state
run_outer --uninstall --yes
assert_exit 0
assert_out "nichts zu tun"

t "Inner-Skript echt (Mock-Docker/Git)"
reset_state
run_inner "$WORK/inner-test/opt/kleinanzeigen-api" 8000
assert_exit 0
assert_file_contains "$WORK/inner-test/opt/kleinanzeigen-api/docker-compose.yml" '"8000:8000"'
assert_file_contains "$WORK/inner-test/opt/kleinanzeigen-api/docker-compose.yml" 'shm_size: "1gb"'
assert_file_contains "$WORK/inner-test/opt/kleinanzeigen-api/AGENT-INFO.md" "BASE_URL=http://10.120.5.42:8000"
assert_out "Installation abgeschlossen"

t "Inner-Skript mit eigenem Port"
run_inner "$WORK/inner-test2/opt/kleinanzeigen-api" 18000
assert_exit 0
assert_file_contains "$WORK/inner-test2/opt/kleinanzeigen-api/docker-compose.yml" '"18000:8000"'

t "Inner-Skript Update (zweiter Lauf, git pull)"
run_inner "$WORK/inner-test/opt/kleinanzeigen-api" 8000
assert_exit 0
assert_out "Aktualisiere bestehenden Checkout"

t "Inner-Skript Health kommt nicht hoch"
reset_state
touch "$STATE/health_down"
run_inner "$WORK/inner-test3/opt/kleinanzeigen-api" 8000
if [[ "$RC" != "0" ]]; then pass "exit=$RC (erwartet != 0)"; else fail "exit=0 (erwartet != 0)"; fi
assert_out "API antwortet nicht auf Port 8000"

echo ""
if [[ $FAILED -eq 0 ]]; then
  echo "✅ Alle $PASSED Assertions grün."
else
  echo "❌ $FAILED von $((PASSED+FAILED)) Assertions rot."
fi
exit $(( FAILED > 0 ? 1 : 0 ))
