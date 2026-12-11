# 📣 KleinAnzeigenSellServer – Kleinanzeigen-Bot-UI als Proxmox-LXC-Einzeiler

> Repository: [github.com/HatchetMan111/KleinAnzeigenSellServer](https://github.com/HatchetMan111/KleinAnzeigenSellServer)

Web-Oberfläche für den [kleinanzeigen-bot](https://github.com/Second-Hand-Friends/kleinanzeigen-bot):
Anzeigen lokal speichern, im Browser bearbeiten und per Knopfdruck oder Zeitplan
automatisch neu einstellen / verlängern – inklusive Handy-PWA, Live-Logs der
Bot-Läufe und optionaler KI-Texterstellung aus Fotos.

Dieses Repo enthält **nur den Proxmox-Installer** (CT-Erstellung + Start des
Upstream-Installers). Die Anwendung selbst wird im Container vom offiziellen
Installer des Upstreams installiert und gepflegt:

- UI: [bkd3sign/kleinanzeigen-bot-ui](https://github.com/bkd3sign/kleinanzeigen-bot-ui) (Next.js, AGPL-3.0, Option C „Linux / LXC without Docker“)
- Bot: [Second-Hand-Friends/kleinanzeigen-bot](https://github.com/Second-Hand-Friends/kleinanzeigen-bot) (AGPL-3.0)

## Installation (Einzeiler)

Auf dem **Proxmox-Host als root** ausführen:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KleinAnzeigenSellServer/main/install/kleinanzeigen-bot-ui.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen):

```bash
... " --id 250 --memory 2048 --cores 2 --port 3737
```

| Option | Standard | Bedeutung |
|---|---|---|
| `--cores` | `2` | CPU-Kerne (1–32) |
| `--memory` | `2048` | RAM in MB (der Next.js-Build braucht ~1,5 GB) |
| `--swap` | `1024` | Swap in MB |
| `--rootfs` | `8` | Disk in GB |
| `--port` | `3737` | Port der Web-UI (Upstream-Default) |
| `--storage`, `--bridge`, `--ip`, `--hostname` | automatisch / `vmbr0` / DHCP | wie bei den anderen LichtValley-Installern |

Danach die Ersteinrichtung im Browser abschließen:

```
http://<container-ip>:3737/setup
```

Dort Kleinanzeigen-Zugangsdaten und Kontakt eintragen (optional: OpenRouter-Key
für KI-Texte). Die Zugangsdaten liegen danach als `config.yaml` (Mode 0600)
nur im Workspace des Containers. Anschließend im Dashboard „Von Kleinanzeigen
holen“ laufen lassen – bei einem CAPTCHA führt dich die UI durch den
eingebetteten Login-Browser (noVNC), ein zweiter Rechner ist nicht nötig.

## Was installiert wird

| Baustein | Wo |
|---|---|
| LXC-Container (Debian 13, unprivilegiert, nesting+keyctl) | Proxmox-Host |
| `lxc.apparmor.profile: unconfined` in der CT-Konfig | nötig, damit Chromium im unprivilegierten LXC startet |
| Node.js + Next.js-App (`kleinanzeigen-bot-ui.service`) | `/opt/kleinanzeigen-bot-ui` im Container |
| Chromium, nginx, TigerVNC/noVNC (`kleinanzeigen-bot-vnc.service`) | vom Upstream-Installer |
| kleinanzeigen-bot-Binary | `/opt/workspace/bot/` |
| Anzeigen (YAML + Bilder), `config.yaml`, Logs, Zeitpläne | `/opt/workspace/` |

Kein Docker nötig. Updates laufen über den Upstream-Installer
(`install.sh --update`, mit Paket-Backup/Rollback) – einfach den Einzeiler
mit `--update` erneut ausführen oder im Container
`bash /opt/kleinanzeigen-bot-ui/install.sh --update`.

## Betrieb

```bash
# Status (vom Host, per Einzeiler mit --status)
... " --status

# Direkt im Container
pct enter <ctid>
systemctl status kleinanzeigen-bot-ui
journalctl -u kleinanzeigen-bot-ui -f
systemctl restart kleinanzeigen-bot-ui
```

Deinstallieren: Einzeiler mit `--uninstall` (löscht den Container inkl.
Workspace nach Rückfrage).

## Hinweise & Sicherheit

- **Nur im LAN.** Die UI ist für vertraute Umgebungen gedacht (JWT-Login,
  Rate-Limits sind eingebaut). Für Zugriffe von außen: hinter einen
  HTTPS-Reverse-Proxy stellen und `COOKIE_SECURE=true` setzen (Details im
  Upstream-README). Der noVNC-Login-Browser ist eine volle Fernsteuerung
  der eingeloggten Kleinanzeigen-Session.
- **Zugangsdaten:** Kleinanzeigen-Passwort steht in `/opt/workspace/config.yaml`
  (0600). Wird vom Setup-Wizard geschrieben – unser Installer sieht es nie.
- **Debian 13 Pflicht:** Die UI unterstützt Debian 12 ausdrücklich nicht.
  Das Skript lädt bei Bedarf automatisch das `debian-13-standard`-Template.
- **AGB-Risiko:** Automatisierte Zugriffe und häufiges Neu-Einstellen können
  gegen die Nutzungsbedingungen von kleinanzeigen.de verstoßen (bis zur
  Konto-Einschränkung). Der Bot verlängert lieber per `extend` (erhält
  Merker, verbraucht kein Anzeigen-Kontingent) – die Zeitplan-Intervalle
  in der UI trotzdem vernünftig (Tage, nicht Stunden) wählen.
- **Datenschutz-Check:** `... " --privacy` listet, welche Endpunkte das
  Skript berührt. Grundsätzlich gilt: nur GETs auf GitHub/jsDelivr und
  Debian-Repos, kein Upload, keine Telemetrie durch unsere Skripte.

## Offline-/Testbetrieb mit `--src`

Der Einzeiler lädt das innere Skript normalerweise aus diesem Repo
(GitHub, Fallback jsDelivr). Für Tests ohne Netz oder mit lokal
angepasstem Skript geht es auch mit der lokalen Quelle:

```bash
bash install/kleinanzeigen-bot-ui.sh --src /home/phil/KleinAnzeigenSellServer
```

(ausgeführt auf dem Proxmox-Host; `--src` zeigt auf das Projektverzeichnis
mit `install/kleinanzeigen-bot-ui-inner.sh`. Der Upstream-Installer und
die Debian-Pakete werden im Container trotzdem aus dem Netz geladen.)

## Dateien

```
install/
  kleinanzeigen-bot-ui.sh         Host-Seite: CT erstellen/prüfen (Einzeiler)
  kleinanzeigen-bot-ui-inner.sh   Container-Seite: Upstream-Installer laden + ausführen + verifizieren
```
