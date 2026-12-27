# Mac Remote – Projektzusammenfassung

**Mac Remote** (aktuell **v2.5.0**) ist eine selbst gehostete, auf niedrige Latenz ausgelegte Remote-Desktop-Lösung für macOS. Ein Mac übernimmt als nativer Host Bildschirmaufnahme, Hardware-Videokodierung, geschlossene Smart-Streaming-Steuerung und Eingabeinjektion, während beliebige Endgeräte (iPad, iPhone, Windows, Linux, Mac) ohne zusätzliche Client-Software direkt über eine moderne Progressive Web App (PWA) im Browser zugreifen.

---

## 1. Kernfunktionen

- **Hardware-Streaming mit niedriger Latenz**: Bildschirmaufnahme über Apples **ScreenCaptureKit** (`ScreenCapturer.swift`), hardwarebeschleunigtes **H.264-Encoding über VideoToolbox** (`VideoToolboxEncoder.swift`, optional VP9/AV1/VP8-Aushandlung) und Übertragung via **WebRTC** (DTLS-SRTP).
- **Smart Streaming (`SmartStreamingController.swift`, `SmartStreamingTypes.swift`, `smartStreaming.ts`)**: Geschlossene Echtzeit-Qualitätssteuerung basierend auf Host-RTCP/BWE, Client-`getStats()`-Telemetrie, VideoToolbox-Encoderzeit, Client-Decoderlast sowie inhaltsabhängiger Erkennung (*Statisch*, *Desktop / Office*, *Gaming / Bewegung*) mit EMA-Glättung, Hysterese, Anti-Oszillation und Protokoll-Negotiation v2 (`smart-streaming-v1`).
- **Optimiert für MacBook & iPad/Desktop**: Drei manuelle Profile (*Remote Work*, *Gaming*, *High Quality*) sowie *Smart Streaming (Auto)*, Spar-Keepalive bei statischem Desktop, Live-Telemetrie-HUD und ein 4-Modi-Benchmark mit FPS-Stabilitätswertung.
- **Geräteabhängiges WebGL2-GPU-Upscaling (`gpuUpscaler.ts`)**: Single-Pass-Shader mit **16-Tap Catmull-Rom Bicubic + Anti-Ringing** und **Contrast-Adaptive Sharpening (`CAS`)** für scharfen Text auf Retina-/HiDPI-Displays – inklusive automatischer Software-GPU-Erkennung und Fallback auf natives `<video>`.
- **Angepasste Steuerung**: Binärer WebRTC-DataChannel für präzise Maus-, Trackpad-, Scroll- und Tastatureingaben (`CGEvent` in `InputInjector.swift`), Touch-Gesten auf iPadOS/iOS, optionales Ausblenden des Mac-Mauszeigers bei iPad-Trackpad-Nutzung und Ctrl→Cmd-Mapping.
- **Sicherer Fernzugriff & Authentifizierung**:
  - **Argon2id**-Passwort-Hashing (`Argon2Hasher.swift`, `AuthManager.swift`), Brute-Force-Rate-Limiting, `HttpOnly`/`SameSite=Strict`-Cookies, CSRF-/Origin- & WebSocket-CSWSH-Schutz.
  - **WebAuthn / Apple Passkey (`WebAuthnService.swift`)** inkl. Cross-Device-QR-Anmeldung über das iPhone (z. B. von fremden Laptops ohne Installation).
  - **Fremdgeräte-Schutz & Sitzungsverwaltung**: Begrenzte Sitzungen für nicht vertrauenswürdige Geräte, Live-Übersicht und sofortiges Beenden einzelner oder aller Verbindungen.
  - **Tailscale / Funnel-Erkennung (`TunnelDetector.swift`)**: Optionaler HTTPS-Zugriff von unterwegs ohne manuelle Router-Portfreigabe sowie optionale TURN-Unterstützung.
- **macOS Host-App & In-App-Updater (`HostApp.swift`, `AppUpdater.swift`)**:
  - Eigenständige Universal-App (`arm64` + `x86_64` für macOS 13+) mit Menüleiste, Statusfenster, QR-Pairing, Kontoverwaltung, Ein-Klick-TCC-Berechtigungsreparatur und direktem **GitHub-Update-Button** (*„Update suchen & installieren“* inkl. SHA-256- und `codesign`-Prüfung).

---

## 2. Repository-Struktur

```text
mac-remote/
├── VERSION                          # Zentrale App-Version (2.5.0)
├── README.md                        # Installations-, Setup- und Bedienungsanleitung
├── PROJEKT_ZUSAMMENFASSUNG.md       # Diese kompakte Projektübersicht
├── start.sh                         # Direktstart / Build-Wrapper für den macOS Host
├── docs/
│   ├── ARCHITECTURE_PLAN.md         # Architekturentwurf & Entwicklungsnotizen
│   └── SMART_STREAMING.md           # Architektur & Regelungstechnik von Smart Streaming
├── scripts/
│   ├── build-app.sh                 # Baut Web-Client, Universal-Binary (.app) & DMG
│   ├── security_audit.mjs           # Automatisierter Sicherheitstest (CSP, CSRF, Lockout, 0600)
│   ├── test_smart_streaming.swift   # 12 deterministische Smart-Streaming-Simulationstests
│   └── e2e_verify.mjs               # Headless-Chrome WebRTC End-to-End-Verifikation
├── host/                            # Swift Package: macOS Host-Applikation
│   ├── Package.swift                # Swift 5.10, CArgon2 + WebRTC.xcframework
│   └── Sources/MacRemoteHost/
│       ├── main.swift               # CLI-/App-Einstiegspunkt & Serverstart
│       ├── HostApp.swift            # SwiftUI Statusfenster & macOS Menüleisten-App
│       ├── AppUpdater.swift         # GitHub Releases Updater (HTTPS, SHA-256, codesign, Swap)
│       ├── SmartStreamingTypes.swift# Protokoll v2, Qualitätsstufen, Telemetrie-Sanitizer
│       ├── SmartStreamingController.swift # EMA-, Hysterese-, Szenen- & Bitraten-Controller
│       ├── ScreenCapturer.swift     # ScreenCaptureKit Capture, Dirty-Rects & Spar-Keepalive
│       ├── VideoToolboxEncoder.swift# VideoToolbox H.264 HW-Encoder & Codec-Telemetrie
│       ├── WebRTCManager.swift      # WebRTC Peer-Verbindungen, SDP, Bitrate & DataChannels
│       ├── InputInjector.swift      # CGEvent Maus-, Scroll- & Tastaturinjektion
│       ├── HttpWebSocketServer.swift# Eingebetteter HTTP/HTTPS- & WebSocket-Server
│       ├── AuthManager.swift        # Benutzer, Argon2id-Verifikation, Sessions & Pre-Auth
│       ├── Argon2Hasher.swift       # Swift-Wrapper um CArgon2
│       ├── WebAuthnService.swift    # FIDO2/WebAuthn-Passkey-Registrierung & -Login
│       ├── CertificateManager.swift # Lokale Root-CA & TLS-Zertifikate unter ~/.macremote/
│       ├── TunnelDetector.swift     # Tailscale / Tailscale Funnel Status & Steuerung
│       ├── SystemCapabilities.swift # Display-/Hardware-Abfrage & TCC-Hilfsfunktionen
│       └── Config.swift             # Persistente Host-Konfiguration (~/.macremote/)
└── web/                             # React + TypeScript + Vite PWA-Client
    ├── public/
    │   ├── manifest.webmanifest     # PWA-Metadaten für „Zum Home-Bildschirm“
    │   └── sw.js                    # Service Worker (mac-remote-v250)
    └── src/
        ├── App.tsx                  # Routing zwischen Login, Startseite & Remote-Stage
        ├── hooks/useRemoteSession.ts# WebRTC-/WebSocket-Client, Stats & client_telemetry
        ├── types/protocol.ts        # Gemeinsame Protokoll- & Smart-Streaming-Typen
        ├── styles/app.css           # Monochrome Schwarz/Weiß-Oberfläche
        ├── components/
        │   ├── LoginView.tsx        # Ersteinrichtung, Passwort- & Passkey-Login
        │   ├── HomeView.tsx         # Host-Status, Profile inkl. Smart Streaming & Start
        │   ├── RemoteStage.tsx      # Vollbild-Stream, WebGL2-Canvas & Eingabe-Handler
        │   ├── SettingsModal.tsx    # Automatik-/Manuell-Modus, Smart-Schalter & Limits
        │   ├── PerformanceOverlay.tsx# Live-Telemetrie-HUD inkl. Smart Streaming Status
        │   ├── BenchmarkModal.tsx   # 4-Modi-Benchmark inkl. FPS-Stabilität & Anpassungen
        │   └── SessionManagerModal.tsx # Passkeys & aktive Geräte verwalten
        └── utils/
            ├── smartStreaming.ts    # Client-Config-Normalisierung, Telemetrie-Sanitizer & Stabilität
            ├── gpuUpscaler.ts       # WebGL2-Fähigkeitserkennung & Bicubic+CAS Shader
            ├── binaryInput.ts       # Kompaktes Binärprotokoll für Maus & Scroll
            ├── keyMap.ts            # Browser- zu macOS-KeyCode-Mapping
            ├── webauthn.ts          # Client-seitige WebAuthn-Helper
            └── *.test.ts            # Vitest Unit-Tests
```

---

## 3. Qualitätssicherung & Auslieferung

- **Sauberer Auslieferungszustand**: Keine hartcodierten Zugangsdaten, Tokens oder privaten Zertifikate im Repository; Konfiguration, Auth-Datenbank (`0600`) und TLS-Zertifikate werden erst beim ersten Start lokal unter `~/.macremote/` angelegt.
- **Automatisierte Prüfungen**:
  - `web && npm test`: 18 Vitest-Unit-Tests (Binary Input, KeyMap, WebAuthn, GPU-Upscaler, Smart Streaming)
  - `scripts/test_smart_streaming.swift`: 12 deterministische Simulationstests für Smart Streaming (Bandbreitenschwankung, Paketverlust, Jitter, RTT, Encoder-/Decoder-Last, statischer Screen, Gaming, Pfadwechsel, Reconnect, Legacy-Fallback)
  - `node scripts/security_audit.mjs`: Prüfung auf Security-Header/CSP, Route-Schutz (`401`), CSRF/CSWSH, unauthentifizierte WS-Config-Blockierung, Path-Traversal, Payload-Limit (`413`), Brute-Force-Lockout (`429`) und Dateirechte (`0600`)
  - `node scripts/e2e_verify.mjs`: End-to-End-Prüfung mit Headless Chrome, Argon2id-Login, Smart Streaming & manuellem Switch, H.264-WebRTC-Stream und Live-Telemetrie
- **Release**: Vorgefertigte Universal-Builds (`MacRemote-macOS-Universal.dmg` und `MacRemote-macOS-Universal.zip`) stehen unter [GitHub Releases](https://github.com/leonx1002/mac-remote/releases/latest) bereit.
