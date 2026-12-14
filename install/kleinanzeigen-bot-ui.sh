#!/usr/bin/env bash
# =============================================================================
#  📣 Kleinanzeigen-Bot-UI – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/KleinAnzeigenSellServer
#
#  Web-Oberfläche für den kleinanzeigen-bot (Second-Hand-Friends):
#  Anzeigen lokal speichern, bearbeiten und per Knopfdruck oder
#  Zeitplan neu einstellen / verlängern – Handy-friendly PWA, Bot-Läufe
#  mit Live-Logs, optionale KI-Texte aus Fotos.
#
#  Upstream (wird im Container installiert, nicht von uns gepflegt):
#    UI  : https://github.com/bkd3sign/kleinanzeigen-bot-ui  (Next.js, AGPL-3.0)
#    Bot : https://github.com/Second-Hand-Friends/kleinanzeigen-bot
#
#  Architektur im Container: natives Node.js (Next.js) + Chromium +
#  nginx/noVNC für den manuellen Login (CAPTCHA) + Bot-Binary, KEIN Docker.
#  Der offizielle LXC-Installer des Upstreams wird vom inneren Skript
#  geladen und nicht-interaktiv ausgeführt. Web-UI auf Port 3737.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KleinAnzeigenSellServer/main/install/kleinanzeigen-bot-ui.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 250 --memory 2048 --cores 2 --port 3737
#
#  --cores     1-32   (Standard: 2)
#  --memory    MB     (Standard: 2048 – der Next.js-Build braucht ~1,5 GB)
#  --swap      MB     (Standard: 1024)
#  --rootfs    GB     (Standard: 8)
#  --port      1024-65535 (Standard: 3737, Upstream-Default)
#  --hostname  Hostname (Standard: kleinanzeigen-bot-ui)
#  --storage   Storage-ID (Standard: automatisch, Thin-Pool bevorzugt)
#  --bridge    Bridge (Standard: vmbr0)
#  --ip        "dhcp" oder IP/CIDR fest (Standard: dhcp)
#  --privileged Container privilegiert statt unprivilegiert (Abweichung vom Standard)
#  --yes       Bestätigungsdialog überspringen
#  --src <dir> Inner-Skript aus lokalem Projektverzeichnis (Test/Offline)
#
#  Update / Status / Deinstall / Debug:
#    ... " --update | --status | --uninstall | --debug
#
#  Voraussetzungen & Hinweise:
#  · Debian-13-Template (wird bei Bedarf automatisch geladen) – die UI
#    unterstützt Debian 12 ausdrücklich nicht.
#  · Unprivilegierter Container (Standard): Das Skript trägt
#    `lxc.apparmor.profile: unconfined` in die CT-Konfig ein – ohne das
#    startet Chromium im unprivilegierten LXC nicht (Upstream-Empfehlung).
#  · Die Kleinanzeigen-Zugangsdaten gibst du erst NACH dem Install im
#    Browser unter http://<ip>:3737/setup ein. Sie liegen dann als
#    config.yaml (Mode 0600) nur im Container-Workspace.
#  · Nur im LAN betreiben. Hinter HTTPS-Reverse-Proxy zusätzlich
#    COOKIE_SECURE=true setzen (siehe README).
#  · Automatisierte Zugriffe können gegen die Nutzungsbedingungen von
#    kleinanzeigen.de verstoßen – Nutzung auf eigenes Risiko.
# =============================================================================

set -Eeuo pipefail

APP_NAME="kleinanzeigen-bot-ui"
CT_HOSTNAME="kleinanzeigen-bot-ui"
REPO_URL="https://github.com/HatchetMan111/KleinAnzeigenSellServer"
RAW_BASE="${KA_UI_RAW_BASE:-https://raw.githubusercontent.com/HatchetMan111/KleinAnzeigenSellServer/main}"
RAW_URL="${KA_UI_RAW_URL:-${RAW_BASE}/install/kleinanzeigen-bot-ui.sh}"
ONE_LINER="bash -c \"\$(wget -qLO - ${RAW_URL})\""
# Der innere Installer lädt den Upstream-Installer von bkd3sign – die
# Basis-URLs sind für Tests überschreibbar (Mock-Betrieb), Standard: GitHub.
# Upstream-Installer auf festen Commit gepinnt (Checksumme prüft das Inner-Skript).
# Zum Aktualisieren: SHA unten + Checksumme im Inner-Skript gemeinsam bumpen.
UPSTREAM_INSTALLER_URL="${KA_UI_UPSTREAM_URL:-https://raw.githubusercontent.com/bkd3sign/kleinanzeigen-bot-ui/070a59608b0e13fa42469a7feef641fe7424632e/install.sh}"
APP_PORT="${APP_PORT:-3737}"
SERVICE_NAME="kleinanzeigen-bot-ui"
DEFAULT_CORES=2
DEFAULT_RAM=2048
DEFAULT_SWAP=1024
DEFAULT_DISK=8

CT_ID=""
EXPLICIT_ID=0; EXPLICIT_PORT=0; EXPLICIT_CORES=0; EXPLICIT_MEMORY=0; EXPLICIT_SWAP=0; EXPLICIT_ROOTFS=0
UNPRIVILEGED=""
CT_STORAGE=""
CT_BRIDGE="vmbr0"
CT_IP=""
CT_TEMPLATE=""
SRC_DIR=""
INNER_MODE="install"
MODE="install"
DEBUG=0
ASSUME_YES=0
STAGE_DIR=""

CT_CORES="${CT_CORES:-$DEFAULT_CORES}"
CT_MEMORY="${CT_MEMORY:-$DEFAULT_RAM}"
CT_SWAP="${CT_SWAP:-$DEFAULT_SWAP}"
CT_ROOTFS="${CT_ROOTFS:-$DEFAULT_DISK}"
[ -n "$UNPRIVILEGED" ] || UNPRIVILEGED=1
TZ_NAME="${TZ:-Europe/Berlin}"

if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_INFO=$'\033[34m'; C_OK=$'\033[32m'
  C_WARN=$'\033[33m'; C_ERR=$'\033[31m'; C_BOLD=$'\033[1m'
else
  C_RESET=""; C_INFO=""; C_OK=""; C_WARN=""; C_ERR=""; C_BOLD=""
fi

msg_info()  { echo "${C_INFO}ℹ${C_RESET} $*"; }
msg_ok()    { echo "${C_OK}✓${C_RESET} $*"; }
msg_warn()  { echo "${C_WARN}!${C_RESET} $*"; }
msg_error() { echo "${C_ERR}✗${C_RESET} $*" >&2; }
die()       { msg_error "$*"; exit 1; }

header() {
  echo "${C_BOLD}${APP_NAME} – Proxmox-VE-Installer${C_RESET}"
  echo "Web-UI für den kleinanzeigen-bot: Anzeigen speichern, bearbeiten,"
  echo "per Zeitplan neu einstellen oder verlängern. Port ${APP_PORT}."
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
  if [ -n "${CT_ID:-}" ] && pct status "$CT_ID" &>/dev/null; then
    msg_info "Container-Logs (Setup + Service):"
    pct exec "$CT_ID" -- sh -c '
        tail -n 40 /var/log/kleinanzeigen-bot-ui-setup.log 2>/dev/null
        echo "--- systemctl status kleinanzeigen-bot-ui ---"
        systemctl status kleinanzeigen-bot-ui --no-pager 2>/dev/null | head -n 14
        echo "--- journalctl -u kleinanzeigen-bot-ui ---"
        journalctl -u kleinanzeigen-bot-ui --no-pager 2>/dev/null | tail -n 25
    ' 2>/dev/null | sed 's/^/    /' >&2 || true
    msg_info "Container ${CT_ID} wurde NICHT gelöscht – Inspektion: pct enter ${CT_ID}"
    msg_info "Aufräumen: pct stop ${CT_ID} && pct destroy ${CT_ID} --purge"
  fi
  msg_info "Installations-Log im Container: /var/log/kleinanzeigen-bot-ui-setup.log (wird oben angezeigt)"
  msg_info "Neu ausführen mit vollem bash -x-Trace:  ${ONE_LINER} --debug"
  exit "$ec"
}

usage() {
  cat <<'USAGE'
Kleinanzeigen-Bot-UI – Proxmox-VE-One-Click-Installer

Aufruf (auf dem Proxmox-Host als root):
  bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KleinAnzeigenSellServer/main/install/kleinanzeigen-bot-ui.sh)" [Optionen]

Optionen:
  --id <id>          CT-ID (100-999999999, Standard: nächste freie)
  --hostname <name>  Container-Hostname (Standard: kleinanzeigen-bot-ui)
  --storage <id>     Storage-ID (Standard: automatisch, Thin-Pool bevorzugt)
  --cores <n>        CPU-Kerne 1-32 (Standard: 2)
  --memory <MB>      RAM 512-65536 (Standard: 2048)
  --swap <MB>        Swap 0-65536 (Standard: 1024)
  --rootfs <GB>      Disk 4-1024 (Standard: 8)
  --bridge <name>    Bridge (Standard: vmbr0)
  --ip <ip>          dhcp oder IP/CIDR (Standard: dhcp)
  --port <port>      Web-UI-Port 1024-65535 (Standard: 3737)
  --privileged       Container privilegiert (Standard: unprivilegiert)
  --yes, -y          Bestätigungsdialog überspringen
  --src <verzeichnis> Inner-Skript aus lokalem Projektverzeichnis (Test/Offline)
  --update           Bestehende Installation aktualisieren
  --status           Status anzeigen
  --uninstall        Container löschen (mit Rückfrage, --yes überspringt)
  --privacy          Datenschutz-Prüfung der eigenen Download-Wege
  --debug            bash -x-Trace
  --help, -h         Diese Hilfe

Voraussetzung: Debian-13-Template wird bei Bedarf automatisch geladen.
Nach dem Install: http://<container-ip>:3737/setup öffnen und Zugangsdaten eintragen.
USAGE
  exit 0
}

parse_args() {
  local -a args=("$@")
  if [[ "${0:0:1}" == "-" ]]; then args=("$0" "$@"); fi
  if [[ "${args[0]:-}" == "--" ]]; then args=("${args[@]:1}"); fi
  # Wert-Helfer: verhindert "unbound variable"-Crash bei fehlendem Argumentwert.
  take_val() { [ -n "${args[1]:-}" ] || die "Option ${args[0]} braucht einen Wert (--help für Hilfe)"; }
  while [[ ${#args[@]} -gt 0 ]]; do
    case "${args[0]}" in
      --id|-ctid)    take_val; CT_ID="${args[1]}"; EXPLICIT_ID=1; args=("${args[@]:2}") ;;
      --hostname)    take_val; CT_HOSTNAME="${args[1]}"; args=("${args[@]:2}") ;;
      --storage)     take_val; CT_STORAGE="${args[1]}"; args=("${args[@]:2}") ;;
      --cores)       take_val; CT_CORES="${args[1]}"; EXPLICIT_CORES=1; args=("${args[@]:2}") ;;
      --memory)      take_val; CT_MEMORY="${args[1]}"; EXPLICIT_MEMORY=1; args=("${args[@]:2}") ;;
      --swap)        take_val; CT_SWAP="${args[1]}"; EXPLICIT_SWAP=1; args=("${args[@]:2}") ;;
      --rootfs)      take_val; CT_ROOTFS="${args[1]}"; EXPLICIT_ROOTFS=1; args=("${args[@]:2}") ;;
      --bridge)      take_val; CT_BRIDGE="${args[1]}"; args=("${args[@]:2}") ;;
      --ip)          take_val; CT_IP="${args[1]}"; args=("${args[@]:2}") ;;
      --port)        take_val; APP_PORT="${args[1]}"; EXPLICIT_PORT=1; args=("${args[@]:2}") ;;
      --src)         take_val; SRC_DIR="${args[1]}"; args=("${args[@]:2}") ;;
      --privileged)  UNPRIVILEGED=0; args=("${args[@]:1}") ;;
      --update)      MODE="update"; INNER_MODE="update"; args=("${args[@]:1}") ;;
      --uninstall)   MODE="uninstall"; args=("${args[@]:1}") ;;
      --status)      MODE="status"; args=("${args[@]:1}") ;;
      --privacy)     MODE="privacy"; args=("${args[@]:1}") ;;
      --yes|-y)      ASSUME_YES=1; args=("${args[@]:1}") ;;
      --debug)       DEBUG=1; args=("${args[@]:1}") ;;
      --help|-h)     usage ;;
      *)             die "Unbekannte Option: ${args[0]} (--help für Hilfe)" ;;
    esac
  done
  if [ "$DEBUG" -eq 1 ]; then
    set -x
  fi
}

validate_numeric_args() {
  if ! [[ "$CT_CORES" =~ ^[0-9]+$ ]] || [ "$CT_CORES" -lt 1 ] || [ "$CT_CORES" -gt 32 ]; then
    die "Ungültige CPU-Kerne: $CT_CORES (erlaubt: 1-32)"
  fi
  if ! [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] || [ "$CT_MEMORY" -lt 512 ] || [ "$CT_MEMORY" -gt 65536 ]; then
    die "Ungültiger RAM: $CT_MEMORY MB (erlaubt: 512-65536)"
  fi
  if ! [[ "$CT_SWAP" =~ ^[0-9]+$ ]] || [ "$CT_SWAP" -lt 0 ] || [ "$CT_SWAP" -gt 65536 ]; then
    die "Ungültiger Swap: $CT_SWAP MB (erlaubt: 0-65536)"
  fi
  if ! [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] || [ "$CT_ROOTFS" -lt 4 ] || [ "$CT_ROOTFS" -gt 1024 ]; then
    die "Ungültige Disk: $CT_ROOTFS GB (erlaubt: 4-1024)"
  fi
  if ! [[ "$APP_PORT" =~ ^[0-9]+$ ]] || [ "$APP_PORT" -lt 1024 ] || [ "$APP_PORT" -gt 65535 ]; then
    die "Ungültiger Port: $APP_PORT (erlaubt: 1024-65535)"
  fi
  if [ -n "$CT_ID" ]; then
    [[ "$CT_ID" =~ ^[0-9]+$ ]] && [ "$CT_ID" -ge 100 ] && [ "$CT_ID" -le 999999999 ] \
      || die "Ungültige CT-ID: $CT_ID (erlaubt: 100-999999999)"
  fi
  [[ "$CT_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] \
    || die "Ungültiger Hostname: $CT_HOSTNAME"
  if [ -n "$CT_IP" ] && [ "$CT_IP" != "dhcp" ]; then
    [[ "$CT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]] || [[ "$CT_IP" =~ ^[0-9A-Fa-f:]+(/[0-9]{1,3})?$ ]] \
      || die "Ungültige IP: $CT_IP (erlaubt: dhcp oder IP[/Prefix])"
  fi
  case "$UNPRIVILEGED" in 0|1) ;; *) die "UNPRIVILEGED muss 0 oder 1 sein (aktuell: $UNPRIVILEGED)";; esac
  [[ "$TZ_NAME" =~ ^[A-Za-z0-9_/+\-]+$ ]] || die "Ungültige Zeitzone: $TZ_NAME"
  if [ -n "$CT_STORAGE" ]; then
    pvesm status 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CT_STORAGE" \
      || die "Storage '$CT_STORAGE' nicht gefunden (pvesm status prüfen)"
  fi
  ip link show "$CT_BRIDGE" >/dev/null 2>&1 || die "Bridge '$CT_BRIDGE' existiert auf diesem Host nicht"
}

trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR
trap 'msg_error "Abbruch durch Nutzer (SIGINT/SIGTERM) – Container ${CT_ID:-?} bleibt zur Inspektion bestehen: pct enter ${CT_ID:-<id>}"; exit 130' INT TERM

acquire_lock() {
  local lockf="/tmp/${APP_NAME}-install.lock"
  exec 9>"$lockf"
  flock -n 9 || die "Ein weiterer Installer-Lauf ist aktiv (Lock: $lockf) – oder manuell prüfen: fuser $lockf 2>/dev/null; ls -l /proc/*/fd/9 2>/dev/null | head"
}

require_host_prereqs() {
  local missing=()
  for tool in pct pveam pvesm pvesh wget flock; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  (( ${#missing[@]} == 0 )) || die "Fehlende Werkzeuge auf dem Proxmox-Host: ${missing[*]}"
  # KA_UI_ASSUME_ROOT=1 erlaubt den Mock-Test ohne echten Proxmox-Host.
  [ "$EUID" -eq 0 ] || [ "${KA_UI_ASSUME_ROOT:-0}" = "1" ] || die "Bitte als root ausführen."
}

find_ct_by_hostname() {
  local id
  for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}'); do
    if pct config "$id" 2>/dev/null | awk -F': ' '/^hostname:/{print $2}' | grep -qx "$CT_HOSTNAME"; then
      echo "$id"; return
    fi
  done
}

next_free_ctid() {
  if [ -n "$CT_ID" ]; then echo "$CT_ID"; return; fi
  pvesh get /cluster/nextid 2>/dev/null || {
    local max
    max=$(pct list 2>/dev/null | awk 'NR>1 {print $1}' | sort -n | tail -1)
    echo $(( ${max:-100} + 1 ))
  }
}

# Bevorzugt Thin-Pools (lvmthin) statt dir-Storages: neue Container landen
# automatisch auf dem großen Pool, nie auf der Host-Root-Platte.
pick_storage() {
  if [ -n "$CT_STORAGE" ]; then echo "$CT_STORAGE"; return; fi
  local name
  name="$(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 && $3=="active" && $2 ~ /thin/ {print $1; exit}')"
  [ -n "$name" ] || name="$(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 && $3=="active" && $2=="dir" {print $1; exit}')"
  if [ -z "$name" ]; then
    msg_error "Kein aktiver Storage (Typ thin/dir) gefunden. Verfügbare Storages:"
    pvesm status 2>/dev/null | sed 's/^/    /' >&2 || true
    die "Bitte Storage explizit angeben: --storage <name>"
  fi
  echo "$name"
}

# Die UI braucht Debian 13 (Trixie) – Debian 12 wird vom Upstream nicht
# unterstützt. Deshalb gezielt nur das 13er-Template suchen und bei
# Bedarf herunterladen, statt "irgendein" Debian zu nehmen.
pick_template() {
  local arch ref tstorage file
  arch="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
  # Storage für Templates anhand der Content-Eignung finden statt "local" hart zu codieren.
  tstorage="$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active" {print $1; exit}')"
  [ -n "$tstorage" ] || tstorage="local"
  ref="$(pveam list "$tstorage" 2>/dev/null \
        | grep -oE "vztmpl/debian-13-standard[^ ]*_${arch}\.tar\.(zst|xz)" \
        | sort -rV | head -1 || true)"
  if [ -z "$ref" ]; then
    msg_info "Kein Debian-13-Template auf Storage '$tstorage' – lade herunter"
    # Ältere/einzelne PVE-Versionen führen .zst- bzw. .xz-Templates; beide probieren,
    # Ausgabe sichtbar lassen (Fortschritt + echte Fehlerursache).
    for file in "debian-13-standard_${arch}.tar.zst" "debian-13-standard_${arch}.tar.xz"; do
      if pveam download "$tstorage" "$file"; then break; fi
      msg_warn "Download von $file auf '$tstorage' fehlgeschlagen – versuche nächste Variante"
    done
    ref="$(pveam list "$tstorage" 2>/dev/null \
          | grep -oE "vztmpl/debian-13-standard[^ ]*_${arch}\.tar\.(zst|xz)" \
          | sort -rV | head -1 || true)"
  fi
  [ -n "$ref" ] || die "Kein Debian-13-Template gefunden (Debian 12 reicht nicht – manuell: pveam download $tstorage debian-13-standard_${arch}.tar.zst)"
  echo "$tstorage:$ref"
}

do_status() {
  local id ip _svc _aux
  id="$(find_ct_by_hostname)"
  if [ -z "$id" ]; then msg_warn "Kein Container '$CT_HOSTNAME' vorhanden"; exit 0; fi
  echo "Container: $id"
  pct status "$id" || true
  ip="$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}')"
  echo "IP:       ${ip:-unbekannt}"
  echo "Web-UI:   http://${ip:-<ip>}:${APP_PORT}"
  echo "Setup:    http://${ip:-<ip>}:${APP_PORT}/setup"
  _svc="$(pct exec "$id" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
  echo "App-Service:  ${_svc:-unbekannt}"
  _aux="$(pct exec "$id" -- systemctl is-active nginx kleinanzeigen-bot-vnc 2>/dev/null || true)"
  echo "nginx/VNC:    $(printf '%s' "$_aux" | tr '\n' ' ')"
  pct exec "$id" -- journalctl -u "$SERVICE_NAME" -n 8 --no-pager 2>/dev/null || true
}

do_uninstall() {
  local id
  id="$(find_ct_by_hostname)"
  [ -n "$id" ] || die "Kein Container '$CT_HOSTNAME' vorhanden"
  if [ "$ASSUME_YES" -ne 1 ]; then
    read -r -p "Container $id ($CT_HOSTNAME) inkl. Workspace (Anzeigen, config.yaml) wirklich löschen? [j/N] " reply
    case "$reply" in j|ja|J|Ja|YES|yes|y) ;; *) echo "Abbruch."; exit 0 ;; esac
  fi
  pct stop "$id" >/dev/null 2>&1 || true
  if ! pct destroy "$id" --purge >/dev/null 2>&1; then
    # Ältere PVE-Versionen ohne --purge oder Restverknüpfungen: Standard-Destroy als Fallback.
    pct destroy "$id" || die "Container $id konnte nicht gelöscht werden (ggf. Lock prüfen: pct status $id)"
  fi
  msg_ok "Container $id gelöscht"
}

# Nur im Update-Modus: explizit gewünschte Parameter auf den Bestand anwenden
# (statt sie still zu ignorieren). Port-Wechsel wird nicht automatisch angewendet.
reconcile_existing_params() {
  local id=$1 cur="" inst_port=""
  if [ "$EXPLICIT_MEMORY" = "1" ]; then
    cur="$(pct config "$id" 2>/dev/null | awk -F': ' '/^memory:/{print $2}')"
    if [ "$cur" != "$CT_MEMORY" ]; then
      msg_info "RAM wird angepasst: ${cur:-?} -> ${CT_MEMORY} MB"
      pct set "$id" --memory "$CT_MEMORY" >/dev/null 2>&1 || msg_warn "pct set --memory fehlgeschlagen – ggf. manuell setzen (Neustart kann nötig sein)"
    fi
  fi
  if [ "$EXPLICIT_CORES" = "1" ]; then
    cur="$(pct config "$id" 2>/dev/null | awk -F': ' '/^cores:/{print $2}')"
    if [ "$cur" != "$CT_CORES" ]; then
      msg_info "CPU-Kerne werden angepasst: ${cur:-?} -> ${CT_CORES}"
      pct set "$id" --cores "$CT_CORES" >/dev/null 2>&1 || msg_warn "pct set --cores fehlgeschlagen – ggf. manuell setzen"
    fi
  fi
  if [ "$EXPLICIT_SWAP" = "1" ]; then
    cur="$(pct config "$id" 2>/dev/null | awk -F': ' '/^swap:/{print $2}')"
    if [ "$cur" != "$CT_SWAP" ]; then
      msg_info "Swap wird angepasst: ${cur:-?} -> ${CT_SWAP} MB"
      pct set "$id" --swap "$CT_SWAP" >/dev/null 2>&1 || msg_warn "pct set --swap fehlgeschlagen – ggf. manuell setzen"
    fi
  fi
  if [ "$EXPLICIT_ROOTFS" = "1" ]; then
    cur="$(pct config "$id" 2>/dev/null | grep -oE 'size=[0-9]+G' | grep -oE '[0-9]+' || true)"
    if [ -n "$cur" ] && [ "$cur" != "$CT_ROOTFS" ]; then
      msg_warn "Rootfs-Wunsch ${CT_ROOTFS} GB != Bestand ${cur} GB – wird nicht automatisch geändert (manuell: pct resize $id <storage>:<groesse>)"
    fi
  fi
  if [ "$EXPLICIT_PORT" = "1" ]; then
    inst_port="$(pct exec "$id" -- systemctl show "$SERVICE_NAME" -p Environment --value 2>/dev/null | grep -oE 'PUBLIC_PORT=[0-9]+' | head -1 | cut -d= -f2 || true)"
    if [ -z "$inst_port" ]; then
      inst_port="$(pct exec "$id" -- systemctl show "$SERVICE_NAME" -p Environment --value 2>/dev/null | grep -oE '(^| )PORT=[0-9]+' | head -1 | grep -oE '[0-9]+' || true)"
    fi
    if [ -n "$inst_port" ] && [ "$inst_port" != "$APP_PORT" ]; then
      msg_warn "Port-Wechsel nicht angewendet: installiert ist $inst_port, gewünscht $APP_PORT – fahre mit $inst_port fort (Portwechsel im Container: Service-Env anpassen)"
      APP_PORT="$inst_port"
    elif [ -z "$inst_port" ]; then
      msg_warn "Installierter Port konnte nicht ermittelt werden – Verifikation nutzt gewünschten Port $APP_PORT"
    fi
  fi
}

do_install() {
  local existing ctid storage template
  existing="$(find_ct_by_hostname)"
  if [ -n "$existing" ]; then
    if [ "$EXPLICIT_ID" = "1" ] && [ "$CT_ID" != "$existing" ]; then
      die "--id $CT_ID widerspricht bestehendem Container '$CT_HOSTNAME' ($existing) – ohne --id für Update-Modus ausführen oder Container umbenennen/löschen"
    fi
    msg_info "Container '$CT_HOSTNAME' existiert bereits ($existing) – Update-Modus"
    MODE="update"; INNER_MODE="update"; CT_ID="$existing"
  fi

  ctid="${CT_ID:-$(next_free_ctid)}"
  CT_ID="$ctid"
  # Storage/Template werden nur bei der Erstinstallation gebraucht; im
  # Update-Modus dürfen sie weder Zeit kosten noch das Update blockieren.
  if [ "$MODE" != "update" ]; then
    storage="$(pick_storage)"
    [ -n "$storage" ] || die "Storage-Erkennung lieferte leeren Namen – bitte --storage <name> setzen"
    template="${CT_TEMPLATE:-$(pick_template)}"
  fi

  if [ "$MODE" = "update" ]; then
    msg_info "Aktualisiere Container $ctid"
  else
    msg_info "Erstelle Container $ctid (Storage: $storage, Template: $template)"
    msg_info "Geplant: $CT_CORES Kerne, ${CT_MEMORY} MB RAM, ${CT_SWAP} MB Swap, ${CT_ROOTFS} GB Disk, Port $APP_PORT, Bridge $CT_BRIDGE, unprivilegiert=$UNPRIVILEGED, TZ $TZ_NAME"
    if [ "$ASSUME_YES" -ne 1 ] && [ -t 0 ]; then
      read -r -p "Container jetzt erstellen? [j/N] " _reply
      case "$_reply" in j|ja|J|Ja|JA|YES|yes|y) ;; *) echo "Abbruch – kein Container erstellt."; exit 0 ;; esac
    fi
    # Bewusst --start 0: Bei unprivilegierten Containern muss erst die
    # AppArmor-Zeile in die CT-Konfig, bevor Chromium startet.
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
      --start 0 \
      --timezone "$TZ_NAME" \
      --description "Kleinanzeigen-Bot-UI - Web-UI fuer den kleinanzeigen-bot (Port ${APP_PORT})" \
      --tags "kleinanzeigen-bot-ui" || die "pct create fehlgeschlagen"
    msg_ok "Container $ctid erstellt"

    if [ "$UNPRIVILEGED" = "1" ]; then
      local conf="/etc/pve/lxc/${ctid}.conf"
      if [ -f "$conf" ] && ! grep -qx "lxc.apparmor.profile: unconfined" "$conf"; then
        echo "lxc.apparmor.profile: unconfined" >> "$conf"
        msg_ok "AppArmor-Profil 'unconfined' eingetragen (nötig für Chromium im unprivilegierten LXC)"
      fi
      if [ -f "$conf" ]; then
        pct config "$ctid" 2>/dev/null | grep -qi "apparmor" \
          || msg_warn "AppArmor-Zeile wurde von PVE nicht übernommen – Chromium-Start im unprivilegierten LXC kann scheitern (pct config $ctid prüfen)"
      fi
    fi
  fi

  local status="" start_out=""
  status="$(pct status "$ctid" 2>/dev/null | awk '{print $2}')"
  if [ "$status" != "running" ]; then
    msg_info "Starte Container $ctid"
    start_out="$(pct start "$ctid" 2>&1 || true)"
  fi
  for _ in $(seq 1 30); do
    status="$(pct status "$ctid" 2>/dev/null | awk '{print $2}')"
    [ "$status" = "running" ] && break
    sleep 2
  done
  [ "$status" = "running" ] || die "Container $ctid läuft nicht (Status: ${status:-unbekannt}). Start-Ausgabe: ${start_out:-keine}"
  msg_ok "Container $ctid läuft"

  if [ "$MODE" = "update" ]; then
    reconcile_existing_params "$ctid"
  fi

  local net_ok=0
  for _ in $(seq 1 30); do
    if pct exec "$ctid" -- getent hosts deb.debian.org >/dev/null 2>&1; then net_ok=1; break; fi
    sleep 2
  done
  [ "$net_ok" = "1" ] || die "Container $ctid hat auch nach 60 s kein DNS/Netz – Bridge '$CT_BRIDGE'/DHCP im Container prüfen (pct enter $ctid)"

  msg_info "Lade inneres Skript"
  STAGE_DIR="$(mktemp -d)"
  trap 'rm -rf "${STAGE_DIR:-}"' EXIT
  local stage="$STAGE_DIR" ok=0 base

  if [ -n "$SRC_DIR" ]; then
    # Offline-/Testbetrieb: inneres Skript liegt schon auf dem Host.
    [ -f "$SRC_DIR/install/kleinanzeigen-bot-ui-inner.sh" ] \
      || die "--src: $SRC_DIR/install/kleinanzeigen-bot-ui-inner.sh fehlt"
    msg_info "Nutze lokales inneres Skript aus $SRC_DIR"
    cp "$SRC_DIR/install/kleinanzeigen-bot-ui-inner.sh" "$stage/inner.sh"
    ok=1
  else
    # jsDelivr zuerst: raw.githubusercontent.com hängt bei neuen Commits
    # minutenlang am CDN-Cache und liefert dann ein veraltetes inner.sh.
    # Cache-Buster (?cb=…) gegen den jsDelivr-Cache.
    # Mindestversion numerisch prüfen: jsDelivr kann minutenlang eine alte
    # inner.sh cachen (der Query-Cache-Buster wird ignoriert) – eine zu alte
    # Version würde sonst still als "ok" durchrutschen. Bei jedem Bump der
    # Inner-Version auch diese Mindestversion mitziehen.
    local cb; cb="cb=$(date +%s)"; local found_ver=0
    for base in "https://cdn.jsdelivr.net/gh/HatchetMan111/KleinAnzeigenSellServer@main" \
                "https://raw.githubusercontent.com/HatchetMan111/KleinAnzeigenSellServer/main"; do
      if wget -qLO "$stage/inner.sh.tmp" "$base/install/kleinanzeigen-bot-ui-inner.sh?${cb}" 2>/dev/null; then
        found_ver="$(grep -oE 'KA-BOT-UI-INNER-VERSION [0-9]+' "$stage/inner.sh.tmp" 2>/dev/null | head -1 | awk '{print $NF}' || true)"
        if [ "${found_ver:-0}" -ge 4 ] 2>/dev/null; then
          mv "$stage/inner.sh.tmp" "$stage/inner.sh"; ok=1; break
        fi
        msg_warn "Inner-Version ${found_ver:-unbekannt} ist zu alt (erwartet >= 4) – nächste Quelle (CDN-Lag möglich)"
      fi
    done
    [ "$ok" -eq 1 ] || die "Konnte kleinanzeigen-bot-ui-inner.sh (Version >= 4) nicht laden – zuletzt gefunden: ${found_ver:-keine}. Evtl. CDN-Lag: in wenigen Minuten erneut versuchen"
  fi

  msg_info "Übertrage inneres Skript in Container $ctid"
  local push_out=""
  push_out="$(pct push "$ctid" "$stage/inner.sh" /root/kleinanzeigen-bot-ui-inner.sh --perms 0700 2>&1)" \
    || die "pct push des inneren Skripts fehlgeschlagen: $push_out"

  msg_info "Führe Installation im Container aus (Upstream-Installer, kann 5–15 Minuten dauern)"
  if ! pct exec "$ctid" -- env \
      MODE="$INNER_MODE" \
      APP_PORT="$APP_PORT" \
      UPSTREAM_INSTALLER_URL="$UPSTREAM_INSTALLER_URL" \
      TZ="$TZ_NAME" \
      bash -c "set -o pipefail; bash /root/kleinanzeigen-bot-ui-inner.sh 2>&1 | tee /var/log/kleinanzeigen-bot-ui-setup.log"
  then
    msg_error "Inneres Skript fehlgeschlagen – Details siehe oben"
    [ "$DEBUG" -eq 1 ] || msg_error "Erneut mit --debug starten für bash -x"
    exit 1
  fi

  verify_installation "$ctid"

  local ip
  ip="$(pct exec "$ctid" -- hostname -I 2>/dev/null | awk '{print $1}')"
  echo
  msg_ok "Fertig."
  echo
  echo "  Projekt:    $REPO_URL"
  echo "  Web-UI:     http://${ip:-<container-ip>}:${APP_PORT}"
  echo "  Ersteinrichtung: http://${ip:-<container-ip>}:${APP_PORT}/setup"
  echo "  Container:  $ctid  (Hostname: $CT_HOSTNAME)"
  echo "  Logs:       pct exec $ctid -- journalctl -u ${SERVICE_NAME} -n 30"
  echo "  Update:     ${ONE_LINER} --update"
  echo "  Status:     ${ONE_LINER} --status"
  echo
  msg_info "Nächste Schritte:"
  echo "    1) Browser öffnen:  http://${ip:-<container-ip>}:${APP_PORT}/setup"
  echo "    2) Kleinanzeigen-Zugangsdaten + Kontakt eintragen, speichern"
  echo "    3) Im Dashboard 'Von Kleinanzeigen holen' laufen lassen –"
  echo "       falls ein CAPTCHA kommt, führt dich die UI durch den Login-Browser (noVNC)"
  echo
  msg_warn "Zugangsdaten liegen als config.yaml (0600) nur im Container-Workspace (${WORKSPACE_DIR:-/opt/workspace})."
  msg_warn "Nur im LAN betreiben – für externe Zugriffe HTTPS-Reverse-Proxy + COOKIE_SECURE=true (siehe README)."
  echo
}

verify_installation() {
  local id=$1
  msg_info "Verifiziere Installation"

  if ! pct exec "$id" -- systemctl is-active --quiet "$SERVICE_NAME"; then
    msg_error "Service $SERVICE_NAME läuft nicht"
    pct exec "$id" -- journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 || true
    die "Verifikation fehlgeschlagen"
  fi
  msg_ok "Service $SERVICE_NAME ist aktiv"

  local code=""
  for _ in $(seq 1 60); do
    code="$(pct exec "$id" -- curl -s -o /dev/null -w '%{http_code}' -m 4 "http://127.0.0.1:${APP_PORT}/" 2>/dev/null || true)"
    case "$code" in 200|301|302|303|307|308) break ;; esac
    sleep 2
  done

  if [ -n "$code" ] && [ "$code" != "000" ]; then
    case "$code" in
      200|301|302|303|307|308) msg_ok "Web-UI antwortet (HTTP $code auf Port $APP_PORT)" ;;
      *) msg_error "Web-UI antwortet mit unerwartetem HTTP-Code $code (läuft nginx?)"; die "Verifikation fehlgeschlagen" ;;
    esac
  else
    msg_error "Web-UI antwortet nicht (HTTP ${code:-keine Antwort})"
    pct exec "$id" -- journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 || true
    pct exec "$id" -- systemctl status nginx --no-pager >&2 || true
    die "Verifikation fehlgeschlagen"
  fi

  if pct exec "$id" -- systemctl is-active --quiet kleinanzeigen-bot-vnc 2>/dev/null; then
    msg_ok "VNC-Login-Service aktiv (manueller Login/CAPTCHA möglich)"
  else
    msg_warn "kleinanzeigen-bot-vnc nicht aktiv – manueller Login im Browser ggf. nicht möglich (systemctl status kleinanzeigen-bot-vnc im Container prüfen)"
  fi

  if pct exec "$id" -- systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null; then
    msg_ok "Service ist für Autostart aktiviert (reboot-sicher)"
  else
    msg_warn "Service ist NICHT für Autostart aktiviert"
  fi
}

do_privacy() {
  echo "${C_BOLD}Datenschutz-Prüfung${C_RESET}"
  echo
  echo "Dieses Skript (Host-Seite) lädt ausschließlich:"
  echo "  · das eigene innere Skript von GitHub / jsDelivr (nur GET)"
  echo
  echo "Das innere Skript lädt zusätzlich im Container:"
  echo "  · den offiziellen Installer von bkd3sign/kleinanzeigen-bot-ui (nur GET)"
  echo "  · Pakete aus den Debian-Repos und das kleinanzeigen-bot-Binary von GitHub"
  echo
  local bad="" _line
  if [ -f "$0" ]; then
    bad="$(grep -nE 'curl[^|]*(-d |--data|-X[ ]*POST|-T )|wget[^|]*--post-(file|data)|(^[[:space:]|;&])nc[[:space:]]+[0-9]' "$0" || true)"
  else
    msg_warn "Selbstprüfung im Einzeiler-Modus (bash -c) nicht möglich – '$0' ist kein Dateipfad. Die Datei vor dem Produkteinsatz aus dem Repo prüfen."
  fi
  if [ -n "$bad" ]; then
    msg_error "Achtung – Upload-/POST-Stelle gefunden:"
    while IFS= read -r _line; do echo "    $_line"; done <<< "$bad"
    exit 1
  fi
  msg_ok "Kein Upload, kein POST, keine Telemetrie in diesem Skript."
  echo
  echo "Was im Container entsteht und dort bleibt:"
  echo "  · /opt/workspace/config.yaml   (Kleinanzeigen-Zugang, Mode 0600 – erst im /setup-Wizard eintragen)"
  echo "  · /opt/workspace/ads/          (deine Anzeigen als YAML + Bilder)"
  echo "  · /opt/kleinanzeigen-bot-ui/   (App-Code)"
  echo
  echo "Nichts davon wird von diesem Skript an GitHub oder einen anderen Dienst geschickt."
  echo "Hinweis: Die Web-UI selbst prüft optional auf Updates und kann – wenn du"
  echo "einen OpenRouter-Key einträgst – KI-Texte über OpenRouter erzeugen. Beides"
  echo "ist in der UI abschaltbar/optional und nicht Teil dieses Installers."
}

main() {
  parse_args "$@"
  header

  case "$MODE" in
    privacy) do_privacy; exit 0 ;;
  esac

  require_host_prereqs
  validate_numeric_args

  case "$MODE" in
    status)    do_status ;;
    uninstall) acquire_lock; do_uninstall ;;
    *)         acquire_lock; do_install ;;
  esac
}

main "$@"
