# Mac Remote – Architektur-, Performance- & Sicherheitsplan

## 1. Analyse der bestehenden Architektur

Das Projekt besteht aus zwei nativen/modernen Komponenten:
- **macOS Host (`host/Sources/MacRemoteHost/`)**:
  - `ScreenCapturer.swift`: `ScreenCaptureKit` (`SCStream`) mit NV12-Ausgabe und GPU-Skalierung.
  - `VideoToolboxEncoder.swift`: `InstrumentedVideoToolboxH264Encoder` auf Basis von `RTCVideoEncoderH264` (Apple VideoToolbox / Intel Quick Sync) + Software-Fallback.
  - `WebRTCManager.swift`: `RTCPeerConnectionFactory` (`stasel/WebRTC` M159), `RTCPeerConnection`, Dual-DataChannel (`input` ungeordnet/unzuverlässig, `control` geordnet/zuverlässig), ABR-Logik.
  - `InputInjector.swift`: `CGEvent`-Injection für Maus, Scroll, Tastatur (`kVK_*`) und Unicode-Text.
  - `HttpWebSocketServer.swift`: Nativer `Network.framework` (`NWListener`) HTTP/HTTPS + RFC-6455 WebSocket-Server + Bonjour.
  - `AuthManager.swift`: Aktuell nur 6-stelliger LAN-PIN + HMAC-SHA256-Token.
- **Web Client (`web/src/`)**:
  - React + TypeScript + Vite PWA (`HomeView`, `RemoteStage`, `SettingsModal`, `PerformanceOverlay`, `useRemoteSession`).
  - Aktuelle Lücken für „Anywhere Access“: Tokens liegen im `localStorage`, keine Passwort-/Argon2id-Anmeldung, keine WebAuthn/Passkey-2FA, kein Session-/Geräte-Management, keine Profile (`Remote Work`, `Gaming`, `High Quality`), kein Benchmark-Vergleichsmodus.

---

## 2. Recherche: Wie AnyDesk & TeamViewer niedrige Latenz erreichen

### Dokumentierte Verfahren (aus technischen Publikationen & Dokumentationen)
1. **UDP-First & Vermeidung von TCP Head-of-Line Blocking** (TeamViewer Port 5938 UDP, AnyDesk optimiertes Framing): Verloren gegangene Pakete dürfen nachfolgende Eingabe- oder Videodaten nicht blockieren.
2. **Direkte P2P-Verbindung vor Relay** (ICE/STUN-Hole-Punching; Relay nur als Fallback bei symmetrischem NAT / strikten Firewalls).
3. **Dirty-Region / Ereignisgesteuerte Bildschirmaufnahme** (TeamViewer OS-Level Hooks & Dirty Rectangles; AnyDesk ROI/semantische Trennung statischer UI vs. bewegter Bereiche): Keine unnötige Vollbild-Neuübertragung bei statischem Desktop.
4. **Adaptive Bitrate (ABR), Pacing & Congestion Control** (RTT-, Jitter- und Paketverlust-Monitoring): Verhindert Bufferbloat in WLAN/Mobilfunk-Warteschlangen; bei Engpässen wird Qualität statt Eingabe-Reaktivität geopfert.
5. **Minimale Pufferung & Hardware-Encoding ohne Reordering (0 B-Frames)**: Jedes gepufferte Frame kostet bei 60 FPS sofort +16,7 ms Latenz.
6. **Asymmetrische Dekodier-Leichtgewichtigkeit**: Der Client (z. B. älterer Schul-Laptop oder iPad) muss Frames mit minimalem Aufwand dekodieren können.

### Abgrenzung zu proprietären Details
Die genauen internen Quantisierungsmatrizen des proprietären AnyDesk-Codecs **DeskRT** sowie TeamViewers interne Router-Heuristiken sind nicht öffentlich dokumentiert. Übernommen werden ausschließlich die **offen dokumentierten Architekturprinzipien** auf Basis standardisierter WebRTC-, VideoToolbox- und ScreenCaptureKit-APIs.

### Codec-Entscheidung für MacBook Pro 2018 (Coffee Lake i7-8850H) + gemischte Browser
- **Hardware H.264 (VideoToolbox Quick Sync)** liefert auf dem 2018er Intel-Mac ~167 FPS Durchsatz bei ~19–22 ms Pipeline-Latenz und wird von **100 % der Zielbrowser** (Chrome/Edge auf Schul-Laptops, Safari auf iPhone/iPad) hardwarebeschleunigt dekodiert.
- **HEVC (H.265)**: Zwar unterstützt die 2018er Hardware HEVC-Encoding, jedoch verhandelt `WebRTC.xcframework` M159 kein H.265 im SDP und Chrome/Edge auf älteren Schul-Laptops dekodieren HEVC oft gar nicht oder nur in Software.
- **VP9 / AV1**: Auf Intel Coffee Lake (Gen 9.5) existiert kein Hardware-VP9/AV1-Encoder (nur CPU-Software-Encoding -> hohe CPU-Last und Latenz).
- **Fazit**: **Hardware-H.264 (Constrained High / Baseline)** ist objektiv der beste Codec für minimale Latenz und maximale Kompatibilität.

---

## 3. Vergleich der Fernzugriffs-Architekturen

| Methode | Keine Client-Software auf Schul-Laptop? | Keine offenen Router-Ports? | WebAuthn / Passkey-kompatibel? | Medienpfad | Bewertung |
|---|---|---|---|---|---|
| **Tailscale Serve** | Nein (Client nötig) | Ja | Ja (`*.ts.net` HTTPS) | Direkt über Tailscale WireGuard | Ideal für eigene Geräte (iPhone/iPad/Privat-Laptop) |
| **Tailscale Funnel** | **Ja (nur Browser)** | **Ja** | **Ja (`*.ts.net` gültiges TLS)** | **WebRTC P2P UDP direkt**, TURN-Fallback bei strikter Schul-Firewall | **Beste Lösung für wechselnde Schul-Laptops** |
| **Cloudflare Tunnel** | **Ja (nur Browser)** | **Ja** | **Ja (HTTPS-Domain)** | WebRTC P2P UDP / TURN-Fallback | Gleichwertige Alternative zu Tailscale Funnel |
| **Tailscale SSH / SSH-Tunnel** | Nein (SSH + Tunnel nötig) | Ja | Umständlich (`localhost`) | TCP-getunnelt (Head-of-Line Blocking!) | Ungeeignet für Schul-Laptops & Low-Latency-Video |
| **Eigener öffentlicher Relay-Server** | Ja | Nur wenn ausgehend | Domain + TLS nötig | Alles über Server oder Signaling | Nur als TURN-Relay bei UDP-Sperre nötig |

**Gewählte Architektur**:
1. **Signalisierung & Web-App**: Mac Host läuft lokal auf HTTP/HTTPS und wird wahlweise über **Tailscale Serve** (eigenes Tailnet), **Tailscale Funnel** (`https://<node>.<tailnet>.ts.net`) oder **Cloudflare Tunnel** bereitgestellt — **keine offenen Router-Ports**, **keine Zertifikatsinstallation auf Schul-Laptops**, **echtes öffentliches HTTPS für WebAuthn**.
2. **Videostream & Eingabe**: WebRTC P2P direkt (STUN), sodass der Videostream **nicht** über den Funnel-Proxy läuft; nur bei blockiertem UDP (z. B. strikte Schul-Firewall) automatischer Fallback auf konfigurierten **TURN/TURNS-443**-Server (DTLS-SRTP Ende-zu-Ende verschlüsselt).

---

## 4. Konkreter Umsetzungsplan

1. **Argon2id + WebAuthn-Passkey-Backend (`host/`)**:
   - Eigenes C-Target `CArgon2` (RFC 9106 Argon2id + BLAKE2b, verifiziert gegen Testvektoren) ohne externe Dylib-Abhängigkeiten.
   - `CredentialStore` (`~/.macremote/auth.json`) für Benutzername, Argon2id-Hash, registrierte Passkeys (P-256 Public Keys + `signCount`), aktive Sessions und Rate-Limiting/Lockout.
   - `WebAuthnService`: CBOR/COSE-Parser, dynamische `rpId`/`origin`-Prüfung (unterstützt `Host`/`X-Forwarded-Host` für `*.ts.net` / Tunnel-Domains), 120s-Single-Use-Challenges (Replay-Schutz), `CryptoKit.P256` Signaturprüfung mit `UP`+`UV` Flag-Pflicht.
   - `HttpOnly; Secure; SameSite=Strict` Session-Cookies, Pre-Auth-Cookie zwischen Schritt 1 (Passwort) und Schritt 2 (Passkey), CSRF-Schutz, keine Passwörter/Tokens in URLs oder `localStorage`.
2. **Session- & Geräteverwaltung (`host/` + `web/`)**:
   - API + UI zum Anzeigen aller aktiven Sitzungen (Gerät, IP, Anmeldezeit, Dauer, aktuelle Sitzung), Einzel-Abmeldung, „Alle Sitzungen beenden“, sowie Passkey-Verwaltung (hinzufügen / widerrufen).
   - Untrusted-Device-Modus („Fremdes Gerät“) standardmäßig aktiv mit verkürzter Session-Laufzeit und vollständiger Client-Bereinigung beim Logout.
   - Einrichtung der Zugangsdaten direkt im Mac-Host-Fenster (oder lokal über `127.0.0.1`) — niemals ungeschützt über das Internet.
3. **WebRTC Low-Latency, 3 Profile & Input-Optimierung**:
   - Profile: `Remote Work`, `Gaming`, `High Quality` (unterschiedliche Framerate-Priorität, Puffer-Targets, Bitrate-Kurven, Maus-Coalescing).
   - Gaming/Low-Latency: `queueDepth = 1`, `playoutDelayHint = 0`, `jitterBufferTarget = 0`, sub-frame Maus-Event-Versand ohne `rAF`-Wartezeit.
4. **Erweitertes Performance-Dashboard & Benchmark-Modus (`web/`)**:
   - Live-Anzeige aller Metriken inkl. Jitter, Paketverlust, Decoder-Implementierung (`VideoToolbox` etc.), Encoder-Latenz/Auslastung, Netzwerktyp und Direkt/Relay-Status.
   - Automatisierter 10-Sekunden-Benchmark-Testmodus zum objektiven Vergleich der Profile.
5. **Verifikation & Dokumentation**:
   - Swift-Unit-Tests (Argon2id RFC-Testvektoren, WebAuthn-Signatur/Replay-Schutz, Session-Invalidierung).
   - Web-Unit-Tests + End-to-End-Verifikation in Chrome inkl. dokumentierter Messwerte.
