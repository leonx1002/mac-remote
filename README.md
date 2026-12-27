# Mac Remote – High-Performance Remote Desktop für macOS

Steuere deinen Mac von überall mit extrem niedriger Latenz, Hardware-Video-Encoding (**ScreenCaptureKit + VideoToolbox + WebRTC**) und modernem Browser-Client (iPad, iPhone, Windows, Linux, Mac) — **ohne Client-Software auf fremden Geräten**.

---

## 1. Download (Einzelne Mac-App, Universal für Apple Silicon & Intel)

> **[MacRemote.dmg herunterladen (Universal-Installer für Apple Silicon & Intel, macOS 13+)](https://github.com/leonx1002/mac-remote/releases/latest/download/MacRemote-macOS-Universal.dmg)**

*(Alternativ als ZIP: [MacRemote-macOS-Universal.zip](https://github.com/leonx1002/mac-remote/releases/latest/download/MacRemote-macOS-Universal.zip) · Alle Versionen unter [GitHub Releases](https://github.com/leonx1002/mac-remote/releases).)*

### Systemvoraussetzungen
- **Host-Mac**: Jeder Mac mit **macOS 13 Ventura, 14 Sonoma, 15 Sequoia oder neuer** (Universal Binary: läuft nativ auf **Apple Silicon** und **Intel**-Macs).
- **Client-Gerät**: Jeder moderne Browser (Safari auf iPadOS/iOS, Chrome, Edge, Firefox) — **keine Installation nötig**.
- **Sauberer Auslieferungszustand**: Die App enthält **keinerlei vorinstallierte Zugangsdaten, Zertifikate oder Einstellungen**. Alle Daten werden erst beim ersten Start lokal auf deinem eigenen Mac unter `~/.macremote/` erstellt.

---

## 2. Installation & erster Start (Schritt für Schritt)

### Schritt 1: App installieren
1. Lade [`MacRemote-macOS-Universal.dmg`](https://github.com/leonx1002/mac-remote/releases/latest/download/MacRemote-macOS-Universal.dmg) herunter und öffne die Datei per Doppelklick.
2. Ziehe **`MacRemote.app`** im geöffneten Fenster einfach auf das **`Applications` / `Programme`**-Symbol. Danach ist **Mac Remote** ganz normal über den Programme-Ordner, Spotlight (`⌘ + Leertaste`) und das Launchpad verfügbar.

### Schritt 2: Beim ersten Öffnen (Gatekeeper-Hinweis)
Da die kostenlose Open-Source-App nicht über den kostenpflichtigen Mac App Store notarisiert ist, zeigt macOS beim allerersten Start eventuell eine Sicherheitsmeldung an:
1. Klicke mit der **rechten Maustaste** (oder `Ctrl` + Klick) auf `MacRemote.app` → **„Öffnen“** → erneut **„Öffnen“**.
2. Falls macOS das Öffnen trotzdem blockiert: Öffne **Systemeinstellungen → Datenschutz & Sicherheit**, scrolle ganz nach unten und klicke bei *„MacRemote wurde blockiert“* auf **„Dennoch öffnen“**.
   *(Alternativ im Terminal: `xattr -cr /Applications/MacRemote.app`)*

### Schritt 3: macOS-Berechtigungen erteilen
Damit Mac Remote deinen Bildschirm streamen und Maus/Tastatur steuern darf, fragt macOS nach zwei Berechtigungen:
1. **Systemeinstellungen → Datenschutz & Sicherheit → Bildschirmaufnahme** → **`Mac Remote`** aktivieren.
2. **Systemeinstellungen → Datenschutz & Sicherheit → Bedienungshilfen** → **`Mac Remote`** aktivieren.

Danach siehst du im **Mac Remote**-Fenster:
- den Status deiner Berechtigungen,
- die lokalen Webadressen (z. B. `http://192.168.x.x:8080` und `https://192.168.x.x:8443`),
- den Status von **Tailscale / Fernzugriff** (optional für Zugriff außerhalb des WLANs).

---

## 3. Ersteinrichtung im Browser (Account & Apple Passkey)

1. Öffne die im Mac-Fenster angezeigte Adresse (z. B. `http://localhost:8080` oder `https://<mac-ip>:8443`) im Browser.
2. **Konto anlegen**: Beim allerersten Aufruf erscheint der Einrichtungsbildschirm. Vergib dort deinen **Benutzernamen / E-Mail** und ein starkes **Passwort** (wird serverseitig mit **Argon2id** gehasht gespeichert).
3. **Optional – Apple Passkey (2-Faktor-Anmeldung per iPhone QR-Code)**:
   - Melde dich über eine HTTPS-Domain (z. B. über Tailscale Funnel) an.
   - Öffne in der App **„Konto & Passkeys“ → „Passkey hinzufügen“**.
   - Scanne den QR-Code auf dem Bildschirm mit deinem **iPhone** und bestätige mit **Face ID**.
   - Ab sofort kannst du dich von **jedem fremden Laptop** (z. B. in der Schule/Uni) mit Passwort + iPhone-QR-Code anmelden — **ohne dass auf deinem Mac zu Hause etwas bestätigt werden muss**!

---

## 4. Zugriff im WLAN vs. Zugriff von überall

### A) Im lokalen WLAN (Zuhause)
- Öffne einfach die im Mac-Fenster angezeigte lokale Adresse auf deinem iPad, iPhone oder Laptop.
- **Tipp für iPad & iPhone (Als App installieren / PWA)**:
  1. Öffne `http://<mac-ip>:8080` in Safari und tippe im Banner auf **„Zertifikat laden“** (`/api/ca.cer`).
  2. Installiere das Profil unter **Einstellungen → Geladenes Profil** und aktiviere es unter **Einstellungen → Allgemein → Info → Zertifikatsvertrauenseinstellungen**.
  3. Öffne `https://<mac-ip>:8443` in Safari → **Teilen → Zum Home-Bildschirm**.

### B) Zugriff von überall (Schule, Uni, Hotel – ohne offene Router-Ports)
Für wechselnde fremde Laptops empfehlen wir **Tailscale Funnel**. Auf dem fremden Laptop muss **nichts** installiert werden:
1. Installiere [Tailscale](https://tailscale.com/download/mac) einmalig auf deinem Mac zu Hause und melde dich an.
2. Aktiviere im Tailscale-Admin-Panel unter **DNS** sowohl **MagicDNS** als auch **HTTPS Certificates**.
3. Führe auf deinem Mac einmalig im Terminal aus (oder klicke in der App unter *Konto & Fernzugriff* auf **„Funnel starten“**):
   ```bash
   /Applications/Tailscale.app/Contents/MacOS/Tailscale funnel --bg 8080
   ```
   *(Falls `tailscale` per Homebrew installiert ist, reicht auch `tailscale funnel --bg 8080`. Beim allerersten Mal gibt Tailscale eventuell einen Link aus, um Funnel einmalig im Tailscale-Admin-Panel freizuschalten.)*
4. Tailscale gibt dir eine persönliche HTTPS-Adresse wie `https://dein-mac.tailnet.ts.net`.
5. Diese Adresse kannst du auf **jedem beliebigen Browser weltweit** öffnen — geschützt durch **HTTPS + Argon2id-Passwort + Apple Passkey (Face ID)**.

*(WebRTC versucht dabei automatisch zuerst eine direkte P2P-Verbindung über STUN. Falls ein Schul-/Firmen-WLAN UDP komplett blockiert, kannst du in den Host-Einstellungen optional einen eigenen `turn:`/`turns:`-Server hinterlegen.)*

---

## 5. Smart Streaming, Profile & Performance-Dashboard

### Smart Streaming (Standardmäßig aktiv) & Manuelle Profile
- **Smart Streaming (Automatisch)**: Geschlossene Echtzeit-Steuerung über Host- & Client-Telemetrie (Bandbreite, RTT, Jitter, Paketverlust, VideoToolbox-Encoderlast, Client-Decoderzeit & Inhaltsaktivität). Wählt dynamisch Qualitätsstufen von `960×540 @ 24 FPS` bis `2560×1440 @ 60 FPS` (mit Hysterese, EMA-Glättung, Anti-Oszillation & sofortiger Rückkehr aus dem statischen Energiespar-Keepalive), ohne vom Nutzer gesetzte Maximalwerte oder Client-/Display-Limits zu überschreiten.
- **Remote Work (Manuell)**: Scharfer Text für Code & Office, geordnete Eingabe, **Zwischenablage-Synchronisation**, `maintainResolution`.
- **Gaming (Manuell)**: Maximale Priorität auf **niedrigste Eingabelatenz** (`queueDepth = 1`, `0` B-Frames, direktes Senden jeder Mausbewegung, `maintainFramerate`).
- **High Quality (Manuell)**: 1440p-Auflösung und hohe Bitrate für Medien und detaillierte Grafiken.

In den **Einstellungen** lässt sich jederzeit zwischen **Automatisch (Smart Streaming)** (mit den Einzelschaltern *Automatische Auflösungsanpassung*, *Automatische FPS-Anpassung*, *Adaptive Bitrate*, *Inhaltsabhängige Optimierung* sowie *Maximaler Auflösung/FPS*) und dem klassischen **Manuellen Modus** umschalten.

### Live Performance-Dashboard & 4-Modi-Benchmark
Im Stream kannst du oben rechts das erweiterte **Performance-Dashboard** einblenden:
- **Smart Streaming** (`Aktiv`/`Inaktiv`), **Qualitätsstufe** & erkannte Szene, **Zielbitrate** & **gemessene Netzwerkbandbreite**
- **FPS** (Browser & Host), **Auflösung**, **Bitrate**, **letzte automatische Anpassung & Grund**
- **Ping & Jitter**, **Paketverlust & Drops**, **Encode- & Decode-Zeit**, **Decoder-Typ**, **CPU-Last**, **GPU-Upscaling** und **Verbindungspfad** (`LAN Direkt`, `P2P Direkt (STUN)`, `TURN Relay`)
- **4-Modi-Benchmark**: Vergleicht *Remote Work (Manuell)*, *Gaming (Manuell)*, *High Quality (Manuell)* und *Smart Streaming (Auto)* direkt nebeneinander inkl. FPS-Stabilität, RTT/Jitter, Paketverlust, Enc/Dec-Zeit und Anpassungszähler.

### Touch-Steuerung (iPad & iPhone)
- **1 Finger tippen**: Linksklick (Doppeltippen = Doppelklick)
- **1 Finger gedrückt halten**: Rechtsklick
- **1 Finger ziehen**: Klicken & Ziehen (Fenster verschieben, Text markieren)
- **2 Finger wischen**: Scrollen
- **2 Finger tippen**: Rechtsklick
- **Externe Maus / Trackpad / Tastatur**: Werden unter iPadOS nativ unterstützt.

### Sicherheit auf fremden Geräten
- **Standardmäßig nicht vertrauen**: Sitzungen laufen auf fremden Geräten automatisch aus; Passwörter werden niemals im Browser gespeichert.
- **Sitzungsverwaltung**: In der Web-App (oder direkt im Mac-Fenster) siehst du alle aktiven Geräte inkl. IP und Anmeldezeit und kannst einzelne Sitzungen oder **alle Verbindungen sofort beenden**.

---

## 6. Häufige Fragen (FAQ)

- **Nach einer Neuinstallation / einem Update funktionieren die Berechtigungen trotz gesetztem Haken nicht?**
  macOS merkt sich Berechtigungen anhand der App-Signatur; bei einem Update kann der alte Eintrag hängen bleiben. Klicke im **Mac Remote**-Fenster unter *macOS Berechtigungen* einfach auf **„Berechtigungen reparieren“**, aktiviere die beiden Schalter erneut und klicke auf **„App neu starten“**.
- **Ich sehe nur einen schwarzen Bildschirm?**
  Prüfe unter **Systemeinstellungen → Datenschutz & Sicherheit → Bildschirmaufnahme**, ob `Mac Remote` aktiviert ist, und starte die App einmal neu.
- **Maus oder Tastatur reagieren nicht?**
  Prüfe unter **Systemeinstellungen → Datenschutz & Sicherheit → Bedienungshilfen**, ob `Mac Remote` aktiviert ist.
- **Der „Mit Passkey anmelden“-Button geht über `http://` nicht?**
  Der WebAuthn-Standard erlaubt Passkeys aus Sicherheitsgründen nur über **`https://`** (z. B. `https://<mac-ip>:8443` mit installiertem CA-Zertifikat oder über **Tailscale Funnel**).
- **Kann ich die App automatisch beim Mac-Start ausführen lassen?**
  Ja! Im **Mac Remote**-Fenster gibt es den Schalter **„Automatisch beim macOS-Start ausführen“**.
- **Wie aktualisiere ich Mac Remote auf neue Versionen?**
  Klicke im **Mac Remote**-Fenster (oder im Menüleisten-Symbol) auf **„Update suchen & installieren“**. Die App prüft das neueste GitHub-Release, lädt das signierte Universal-Paket direkt herunter, prüft SHA-256-Prüfsumme und Code-Signatur und startet danach automatisch die neue Version. (Deine gespeicherten Konten, Passkeys und Zertifikate in `~/.macremote/` bleiben erhalten.)

---

## 7. Für Entwickler: Selbst aus dem Quellcode bauen

Voraussetzungen: macOS mit Xcode Command Line Tools (`swift --version`) und Node.js 20+.

```bash
git clone https://github.com/leonx1002/mac-remote.git
cd mac-remote
./scripts/build-app.sh
open dist/MacRemote.app
```

Für ein neutrales Universal-Release-ZIP (ad-hoc signiert, ohne lokales Entwickler-Zertifikat):
```bash
MAC_REMOTE_ADHOC=1 ./scripts/build-app.sh
ditto -c -k --sequesterRsrc --keepParent dist/MacRemote.app dist/MacRemote-macOS-Universal.zip
```
