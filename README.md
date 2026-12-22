# Mac Remote – High-Performance Remote Desktop

Mac Remote streamt deinen macOS-Bildschirm hardwarebeschleunigt über **ScreenCaptureKit + VideoToolbox + WebRTC** mit minimaler Latenz direkt in jeden modernen Browser (iPad, iPhone PWA, Windows, Mac).

---

## Schnellstart (in 3 Schritten)

### 1. Voraussetzungen prüfen
- macOS 14 Sonoma oder neuer (getestet auf macOS 15 Sequoia, Intel MacBook Pro 2018 & Apple Silicon)
- Xcode / Xcode Command Line Tools (`swift --version`)
- Node.js 20+ & npm (`node -v`)

### 2. Bauen & Starten (ein einziger Befehl)
```bash
./start.sh
```
Beim ersten Start baut `./start.sh`:
1. Den React + TypeScript + Vite PWA-Client (`web/dist`)
2. Den nativen Swift-Host (`host/`) inkl. `MacRemote.app`

Danach startet **Mac Remote Host** und zeigt sowohl im Terminal als auch im nativen macOS-Fenster:
- Die lokale Webadresse (z. B. `http://192.168.x.x:8080` und `https://192.168.x.x:8443`)
- Einen 6-stelligen **Pairing-PIN** und einen **QR-Code**

### 3. Mit dem iPad / Browser verbinden
1. Öffne die angezeigte Adresse im Safari (oder Chrome/Edge) auf deinem iPad, iPhone oder Laptop.
2. Gib den 6-stelligen PIN ein (oder scanne den QR-Code vom Mac-Fenster).
3. Erteile beim ersten Mal auf dem Mac die macOS-Berechtigungen:
   - **Systemeinstellungen → Datenschutz & Sicherheit → Bildschirmaufnahme** (`Mac Remote`)
   - **Systemeinstellungen → Datenschutz & Sicherheit → Bedienungshilfen** (`Mac Remote`)

---

## Als PWA auf iPad & iPhone installieren („Zum Home-Bildschirm“)

1. Öffne zunächst die HTTP-Adresse (`http://<mac-ip>:8080`) auf dem iPad/iPhone.
2. Tippe im blauen Hinweisbanner auf **„Zertifikat laden“** (`/api/ca.cer`).
3. Gehe auf dem iPad/iPhone zu **Einstellungen → Geladenes Profil → Mac Remote Local CA → Installieren**.
4. Aktiviere unter **Einstellungen → Allgemein → Info → Zertifikatsvertrauenseinstellungen** den Schalter für **Mac Remote Local CA**.
5. Öffne nun die HTTPS-Adresse (`https://<mac-ip>:8443`) in Safari → **Teilen → Zum Home-Bildschirm**.

Dadurch laufen Service Worker, Vollbildmodus ohne Safari-Leiste und sichere `wss://`-Signalisierung wie eine native App.

---

## Architektur & technische Entscheidungen

| Komponente | Umsetzung | Begründung |
|---|---|---|
| **Bildschirmaufnahme** | Apple `ScreenCaptureKit` (`SCStream`) | Direkte GPU-Skalierung (`scalesToFit`), NV12-Ausgabe (`kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`), `queueDepth = 3` ohne Zwischenpuffer |
| **Video-Encoding** | `VideoToolbox` (`VTCompressionSession`) | Hardwarebeschleunigtes H.264 über Intel Quick Sync (MacBook Pro 2018), `RealTime = true`, `AllowFrameReordering = false` (0 B-Frames = minimale Latenz), Burst-Begrenzung (`DataRateLimits`) |
| **Streaming-Transport** | WebRTC (`WebRTC.xcframework` M159) | Natives ICE/STUN/TURN, DTLS-SRTP-Verschlüsselung, GCC-Bandbreitenschätzung, `playoutDelayHint = 0` im Browser |
| **Eingabe-Transport** | Dual-DataChannel (`input` + `control`) | `input`: ungeordnet/unzuverlässig (`maxRetransmits: 0`) mit kompakten Binärpaketen (10 Bytes) für Maus/Scroll ohne Head-of-Line-Blocking; `control`: geordnet/zuverlässig für Tastatur, Unicode-Text & Host-Telemetrie |
| **Webserver & Signalisierung** | Apple `Network.framework` (`NWListener`) + Bonjour `_macremote._tcp` | HTTP/HTTPS + RFC-6455 WebSocket ohne externe Server-Laufzeit, automatische lokale CA- & SAN-Zertifikatserzeugung |

---

## Steuerung

### iPad & iPhone
- **1 Finger tippen**: Linksklick (Doppeltippen = Doppelklick)
- **1 Finger gedrückt halten (480 ms)**: Rechtsklick
- **1 Finger ziehen**: Linksklick halten & ziehen (Fenster verschieben, markieren)
- **2 Finger wischen**: Scrollen
- **2 Finger tippen**: Rechtsklick
- **Externe Maus / Trackpad / Tastatur**: Werden unter iPadOS nativ unterstützt
- **Tastatur-Button**: Öffnet die iOS/iPadOS-Bildschirmtastatur

### Desktop (Mac / Windows)
- **Maus & Mausrad**: Pixelgenaue Koordinatenumrechnung unabhängig von Retina/Seitenverhältnis; optional **Pointer Lock** in den Einstellungen
- **Tastatur & Shortcuts**: Physische Keycodes + optionaler Windows-Modus (`Ctrl` → `Cmd`) sowie Layout-unabhängige Unicode-Eingabe (z. B. für `AltGr`-Zeichen wie `@`, `{`, `[`, `€`)

---

## Sicherheit & Internet-Zugriff

- **Keine anonymen Verbindungen**: Jede WebSocket-Signalisierung erfordert den 6-stelligen Pairing-PIN oder ein gültiges HMAC-SHA256-Sitzungstoken.
- **Sichtbare Kontrolle auf dem Mac**: Aktive Sitzungen werden im `Mac Remote`-Fenster und der Menüleiste angezeigt; optional kann **„Manuelle Bestätigung am Mac vor jeder Sitzung“** aktiviert werden.
- **Not-Aus**: Über **„Alle sofort trennen“** (Fenster oder Menüleiste) werden sofort alle WebRTC-Verbindungen beendet und sämtliche Sitzungstokens widerrufen.
- **Zugriff über das Internet (ohne unsichere Portfreigabe)**:
  1. **Empfohlen**: Privates WireGuard-VPN / **Tailscale** auf Mac und iPad installieren (verschlüsselte P2P-Verbindung ohne offene Router-Ports) oder **Cloudflare Tunnel** (`cloudflared`) für HTTPS/WSS.
  2. **TURN-Server für restriktive NAT/Mobilfunknetze**: Im Mac-Host-Fenster unter **„Internet / TURN-Server (optional)“** (oder in `~/.macremote/config.json`) eigene `turn:`/`turns:`-Zugangsdaten (z. B. `coturn`) hinterlegen.

---

## Automatischer Start bei macOS-Anmeldung

Im **Mac Remote Host**-Fenster den Schalter **„Automatisch beim macOS-Start ausführen“** aktivieren. Dadurch wird ein LaunchAgent unter `~/Library/LaunchAgents/com.macremote.host.plist` angelegt (`--headless`).

---

## Ehrliche technische Einschränkungen (insbesondere MacBook Pro 2018)

1. **90 / 120 FPS auf dem MacBook Pro 2018**: Das interne Retina-Display läuft mit maximal **60 Hz**. Deshalb deaktiviert die UI automatisch 90/120 FPS, solange kein externer Monitor mit >60 Hz angeschlossen ist (es werden niemals künstlich leere Frames verdoppelt).
2. **HEVC (H.265) in WebRTC**: Obwohl die Hardware des MacBook Pro 2018 HEVC über VideoToolbox encodieren kann, unterstützt das eingesetzte WebRTC-Binary (`stasel/WebRTC` M159) keine verlässliche H.265-SDP-Aushandlung/RTP-Paketierung für gemischte Browser. Deshalb ist **Hardware-H.264** der aktive primäre Codec und die HEVC-Option in der UI deaktiviert.
3. **4K-Streaming auf Coffee Lake (2018)**: Wenn ein 4K-Monitor angeschlossen ist, kann Intel Quick Sync 4K encodieren; bei hoher Bewegung oder thermischer Drosselung reduziert der adaptive Regler (ABR) bei Encode-Zeiten >14,5 ms automatisch Bitrate bzw. Skalierung zugunsten flüssiger 60 FPS.
4. **Audio-Streaming**: Der Fokus liegt aktuell auf extrem latenzarmer Bildschirmübertragung und Eingabesteuerung; Systemaudio-Capture (`SCStreamConfiguration.capturesAudio`) ist noch nicht integriert.
5. **macOS-Berechtigungen**: Ohne erteilte *Bildschirmaufnahme*- und *Bedienungshilfen*-Freigabe kann macOS aus Sicherheitsgründen weder Frames aufnehmen noch Maus-/Tastatureingaben injizieren.
