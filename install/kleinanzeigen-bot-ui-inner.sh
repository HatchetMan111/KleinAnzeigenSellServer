#!/usr/bin/env bash
# =============================================================================
#  Kleinanzeigen-Bot-UI – inneres Installationsskript, läuft im LXC.
#  Versions-Marker: KA-BOT-UI-INNER-VERSION 3
#
#  Was es tut: Es lädt den offiziellen Installer der Web-UI
#  (bkd3sign/kleinanzeigen-bot-ui, Option C "Linux / LXC without Docker")
#  und führt ihn nicht-interaktiv aus. Der Upstream-Installer selbst
#  installiert Node.js, Chromium, nginx + noVNC und den kleinanzeigen-bot,
#  legt die systemd-Services an und baut die Next.js-App.
#
#  Dieses Skript ist bewusst dünn: Die eigentliche Logik (Updates, VNC-
#  Stack, Rollback) pflegt der Upstream. Wir pinnen hier nur die Defaults
#  für den LXC-Betrieb (Port 3737, Workspace /opt/workspace) und prüfen
#  danach, dass die UI auch wirklich antwortet.
#
#  Voraussetzung: Debian 13 (Trixie) oder neuer im Container – der
#  Upstream-Installer unterstützt Debian 12 ausdrücklich nicht (glibc).
# =============================================================================

set -Eeuo pipefail

APP_PORT="${APP_PORT:-3737}"
INSTALL_DIR="${INSTALL_DIR:-/opt/kleinanzeigen-bot-ui}"
WORKSPACE_DIR="${WORKSPACE_DIR:-/opt/workspace}"
SERVICE_USER="${SERVICE_USER:-botuser}"
BOT_RELEASE="${BOT_RELEASE:-latest}"
MODE="${MODE:-install}"   # install | update
UPSTREAM_INSTALLER_URL="${UPSTREAM_INSTALLER_URL:-https://raw.githubusercontent.com/bkd3sign/kleinanzeigen-bot-ui/main/install.sh}"
SERVICE_NAME="kleinanzeigen-bot-ui"

msg_info()  { echo -e " \033[34mℹ\033[0m $*"; }
msg_ok()    { echo -e " \033[32m✓\033[0m $*"; }
msg_warn()  { echo -e " \033[33m!\033[0m $*"; }
msg_error() { echo -e " \033[31m✗\033[0m $*" >&2; }

trap 'msg_error "Fehler (Exit $?) in Zeile $LINENO: $BASH_COMMAND"; exit 1' ERR

# ── Betriebssystem prüfen ───────────────────────────────────────────────────
# Der Upstream-Installer braucht Debian 13+ oder Ubuntu 24.04+. Im LXC
# kommt das Template von unserem Host-Skript (Debian 13) – trotzdem hart
# prüfen, damit ein falsches Template mit klarer Meldung scheitert statt
# mit einem kryptischen glibc-Fehler mitten im Build.
check_os() {
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    debian)
      if [ "${VERSION_ID:-0}" -lt 13 ] 2>/dev/null; then
        msg_error "Debian ${VERSION_ID:-?} ist zu alt – die Kleinanzeigen-Bot-UI braucht Debian 13 (Trixie) oder neuer."
        msg_error "Bitte Container mit dem debian-13-Template neu erstellen (macht unser Host-Skript automatisch)."
        exit 1
      fi
      ;;
    ubuntu)
      local major="${VERSION_ID%%.*}"
      if [ "${major:-0}" -lt 24 ] 2>/dev/null; then
        msg_error "Ubuntu ${VERSION_ID:-?} ist zu alt – gebraucht wird Ubuntu 24.04 LTS oder neuer."
        exit 1
      fi
      ;;
    arch)
      msg_warn "Arch Linux wird vom Upstream nur best-effort unterstützt (nginx lädt conf.d/ nicht automatisch)."
      ;;
    *)
      msg_warn "Unbekannte Distribution '${ID:-?}' – der Upstream-Installer unterstützt Debian 13+, Ubuntu 24.04+ und Arch."
      ;;
  esac
  msg_ok "Betriebssystem: ${PRETTY_NAME:-$ID}"
}

# ── Werkzeuge sicherstellen ─────────────────────────────────────────────────
# Das frische Debian-13-LXC-Template enthält kein curl (nur wget).
# Wir brauchen curl aber für den Download hier und für die Verifikation
# am Ende – also bei Bedarf per apt nachinstallieren.
ensure_network_tools() {
  if command -v curl >/dev/null 2>&1; then
    return 0
  fi
  msg_info "curl fehlt im Container – installiere es per apt nach"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends curl ca-certificates >/dev/null \
    || { msg_error "curl konnte nicht installiert werden (apt); wget-Fallback wird versucht"; return 1; }
}

# ── Upstream-Installer laden ────────────────────────────────────────────────
fetch_upstream_installer() {
  local dest="/tmp/kleinanzeigen-bot-ui-install.sh"
  # Wichtig: Statusmeldungen in dieser Funktion auf stderr – der Aufrufer
  # fängt den Rückgabepfad per $(...) von stdout ab. Eine Meldung auf
  # stdout würde den Pfad verfälschen (CT-119-Laufberichtigt).
  msg_info "Lade offiziellen UI-Installer von bkd3sign/kleinanzeigen-bot-ui" >&2
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 --retry-delay 3 -o "$dest" "$UPSTREAM_INSTALLER_URL" \
      || { msg_error "Upstream-Installer konnte nicht geladen werden: $UPSTREAM_INSTALLER_URL"; exit 1; }
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$dest" "$UPSTREAM_INSTALLER_URL" \
      || { msg_error "Upstream-Installer konnte nicht geladen werden (wget): $UPSTREAM_INSTALLER_URL"; exit 1; }
  else
    msg_error "Weder curl noch wget vorhanden – kann den Upstream-Installer nicht laden."
    exit 1
  fi
  # Plausibilität: Muss unser Service-Name drin stehen, sonst ist es
  # eine Fehlerseite / falsche Datei und kein Installer.
  grep -q "kleinanzeigen-bot-ui.service" "$dest" \
    || { msg_error "Geladene Datei ist kein kleinanzeigen-bot-ui-Installer (Marker fehlt) – Abbruch."; exit 1; }
  echo "$dest"
}

# ── Installation / Update ausführen ─────────────────────────────────────────
run_upstream() {
  local installer="$1" mode_flag=""
  [ -f "$installer" ] || { msg_error "Installer-Datei fehlt: '$installer'"; exit 1; }
  [ "$MODE" = "update" ] && mode_flag="--update"
  msg_info "Führe Upstream-Installer aus (${mode_flag:-Erstinstallation}, Port $APP_PORT) – das kann 5–15 Minuten dauern"
  env INSTALL_DIR="$INSTALL_DIR" \
      WORKSPACE_DIR="$WORKSPACE_DIR" \
      PORT="$APP_PORT" \
      SERVICE_USER="$SERVICE_USER" \
      BOT_RELEASE="$BOT_RELEASE" \
      bash "$installer" --yes $mode_flag
}

# ── Verifikation ────────────────────────────────────────────────────────────
verify() {
  msg_info "Verifiziere Installation"
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    msg_ok "systemd-Service $SERVICE_NAME ist aktiv"
  else
    msg_error "Service $SERVICE_NAME läuft nicht"
    journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 || true
    exit 1
  fi

  # nginx (Port $APP_PORT) → App (loopback). Am Anfang darf es ein
  # Redirect auf /setup oder /login sein – alles außer 000/5xx ist ok.
  local code=""
  for _ in $(seq 1 60); do
    code="$(curl -s -o /dev/null -w '%{http_code}' -m 4 "http://127.0.0.1:${APP_PORT}/" 2>/dev/null || true)"
    case "$code" in 200|301|302|303|307|308) break ;; esac
    sleep 2
  done
  case "$code" in
    200|301|302|303|307|308)
      msg_ok "Web-UI antwortet (HTTP $code auf Port $APP_PORT)"
      ;;
    *)
      msg_error "Web-UI antwortet nicht (HTTP ${code:-keine Antwort})"
      journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 || true
      systemctl status nginx --no-pager >&2 || true
      exit 1
      ;;
  esac

  if systemctl is-enabled --quiet "$SERVICE_NAME"; then
    msg_ok "Service ist für Autostart aktiviert (reboot-sicher)"
  else
    msg_warn "Service ist NICHT für Autostart aktiviert – systemctl enable $SERVICE_NAME"
  fi
}

main() {
  case "${1:-}" in
    --help|-h)
      echo "Kleinanzeigen-Bot-UI – inneres Installationsskript (läuft nur im LXC)."
      echo "Aufruf erfolgt durch den Host-Einzeiler; Env: MODE, APP_PORT, INSTALL_DIR,"
      echo "WORKSPACE_DIR, SERVICE_USER, BOT_RELEASE, UPSTREAM_INSTALLER_URL."
      exit 0
      ;;
  esac
  msg_info "Stelle sicher, dass DNS funktioniert"
  for _ in 1 2 3; do
    getent hosts deb.debian.org >/dev/null 2>&1 && break
    sleep 2
  done

  check_os
  ensure_network_tools || true

  if [ "$MODE" = "update" ] && [ -f "$INSTALL_DIR/install.sh" ]; then
    # Update über die bereits installierte Kopie – die kennt den
    # bestehenden Zustand (Port, Workspace, Nutzer) und provisioniert
    # ggf. den VNC-Stack nach.
    run_upstream "$INSTALL_DIR/install.sh"
  else
    # Kein installierter Upstream vorhanden (z. B. abgebrochene
    # Erstinstallation): als Erstinstallation fahren, nicht als Update –
    # sonst hängt der Upstream-Installer an fehlendem Altzustand.
    if [ "$MODE" = "update" ]; then
      msg_warn "Keine bestehende Installation in $INSTALL_DIR gefunden – fahre als Erstinstallation fort"
      MODE="install"
    fi
    local installer
    installer="$(fetch_upstream_installer)"
    run_upstream "$installer"
  fi

  verify

  echo
  msg_ok "Installation fertig"
  echo "    UI           : http://<container-ip>:${APP_PORT}/setup   (Ersteinrichtung)"
  echo "    App          : $INSTALL_DIR"
  echo "    Workspace    : $WORKSPACE_DIR  (config.yaml, Anzeigen als YAML, Bot-Binary)"
  echo "    Service      : systemctl status $SERVICE_NAME"
  echo "    VNC-Service  : systemctl status kleinanzeigen-bot-vnc"
  echo "    Logs         : journalctl -u $SERVICE_NAME -f"
  echo "    Update       : neu vom Proxmox-Host per Einzeiler mit --update"
}

main "$@"
