# Smart Streaming Architektur (Mac Remote v2.5.0)

## 1. Zuständigkeiten & Datenfluss

Smart Streaming arbeitet als geschlossener Regelkreis zwischen **Web-Client** und **macOS Host**, wobei der Host stets die endgültige Entscheidung über Encoder-, Capture- und Bitratenparameter behält:

1. **Client (`web/src/hooks/useRemoteSession.ts`, `web/src/utils/smartStreaming.ts`)**:
   - Meldet beim WebSocket-Handshake `protocolVersion: 2` und `features: ["smart-streaming-v1", ...]` sowie Client-Displaygrenzen.
   - Erfasst im bestehenden 1-Sekunden-`getStats()`-Zyklus Decoderzeit (`totalDecodeTime / framesDecoded`), gemessene Empfangs-FPS, `framesDropped`, Jitter-Buffer-Delay, RTT, Jitter, Paketverlust und empfangene Bitrate.
   - Bereinigt Werte über `sanitizeClientTelemetry()` und überträgt sie über den zuverlässigen WebRTC-Control-DataChannel (`type: "client_telemetry"`), sofern der Host `smart-streaming-v1` unterstützt.

2. **Host-Controller (`host/Sources/MacRemoteHost/SmartStreamingController.swift`, `SmartStreamingTypes.swift`)**:
   - Fusioniert Client-Telemetrie mit Host-RTCP-Statistiken (`availableOutgoingBitrate`, `packetsLost`, `rttMs`), `VideoToolbox`-Encode-Zeit (`EncoderTelemetry`), CPU-Auslastung (`SystemCapabilities`), Capture-Aktivität (`ScreenCapturer`) und Eingabeaktivität (`InputInjector`).
   - Schützt den Regelkreis gegen falsche Kongestionsalarme im **App-Limited-Bereich (`ALR`)** und während des 3-Sekunden-WebRTC-Slow-Starts, sodass ein ruhiger Desktop im lokalen Gigabit-LAN nicht durch niedrige Start-BWE fälschlich heruntergestuft wird.

3. **Ausführung (`ScreenCapturer.swift`, `VideoToolboxEncoder.swift`, `WebRTCManager.swift`)**:
   - Rekonfiguriert bei Stufenwechseln direkt `SCStream.updateConfiguration(...)` (Zero-Copy-Skalierung in `ScreenCaptureKit` ohne CPU-Kopien).
   - Synchronisiert `RTCRtpEncodingParameters` und `setBweMinBitrateBps` inkl. realem `targetBitrateBps` auf die VideoToolbox-Session.
   - Fällt bei Capture- oder Encoder-Fehlern automatisch auf die letzte stabile Konfiguration (`recordApplyFailure`) zurück.

---

## 2. Qualitätsstufen, Hysterese & Obergrenzen

| Netzwerkbewertung | Zielauflösung (16:9 / skaliert 16:10) | Ziel-FPS | Bitratenkorridor |
| --- | --- | --- | --- |
| **Sehr gut** (`tier4_1440p60`) | bis `2560 × 1440` (`2304 × 1440` auf 16:10) | `60` | `9.5 – 26.0 Mbps` |
| **Gut** (`tier3_1080p60`) | bis `1920 × 1080` (`1728 × 1080`) | `60` | `5.5 – 15.0 Mbps` |
| **Mittel** (`tier2_1080p30`) | bis `1920 × 1080` | `30` | `3.2 – 8.5 Mbps` |
| **Schwach** (`tier1_720p30`) | bis `1280 × 720` | `30` | `1.8 – 4.8 Mbps` |
| **Sehr schwach** (`tier0_540p24`) | bis `960 × 540` | `24` | `0.9 – 2.6 Mbps` |

- **Obergrenzen**: Vom Benutzer gesetzte Limits (`Maximale Auflösung`, `Maximale Bildrate`), Client-Displayfähigkeiten (`safeMaxTargetHeight`, `safeRefreshRateHz`) und die Host-Display-Geometrie werden strikt eingehalten.
- **EMA & Anti-Oszillation**: Geglättete gleitende Mittelwerte (`alpha = 0.25..0.38`), Mindesthaltezeiten (`1.5s` bei kritischen Engpässen, `2.5s` bei moderater Verschlechterung, `6.0s` für kontrollierte Upgrades, erweitert auf `10–22s` bei hoher WLAN-Volatilität) sowie 45-Sekunden-Deckelungen bei Encoder-/Decoder-Überlastung verhindern ständiges Hin- und Herspringen.
- **Sanfte Bitraten-Rampe**: Maximale Schrittweite pro Regelzyklus beträgt `+12 %` nach oben bzw. `-24 %` (`-35 %` bei Paketverlust-Notfall) nach unten.

---

## 3. Inhaltsabhängige Optimierung (ohne zusätzliche Capture-Kopien)

- **`Statisch`**: Aus `SCStreamFrameInfo.dirtyRects`, echter Capture-Update-Frequenz (`realActivityFps`) und letzter Eingabezeit (`secondsSinceLastInput`) wird nach >2,2s Inaktivität ein statischer Bildschirm erkannt. Der bestehende Keepalive-Mechanismus reduziert dann das Redundanz-Encoding auf `18 FPS`, kehrt aber bei jedem Dirty-Rect (≥ 2 % Fläche) oder jeder Maus-/Tastatureingabe verzögerungsfrei (0 ms) auf volle Ziel-FPS zurück.
- **`Desktop / Office`**: Nutzt `maintainResolution` für lesbaren Code und scharfe UI-Elemente.
- **`Gaming / Bewegung`**: Bei hoher Update-Rate und großer Änderungsfläche (`>= 36 FPS` + `>= 28 %` Dirty-Area oder hoher Byte-Komplexität) aktiviert Smart Streaming `maintainFramerate`, `queueDepth = 1` und priorisiert niedrige Latenz.

---

## 4. Sicherheit, Kompatibilität & Tests

- **Abwärtskompatibilität**: Clients ohne `protocolVersion >= 2` / `smart-streaming-v1` betreibt der Host automatisch im klassischen manuellen/statischen Modus; umgekehrt sendet der Web-Client einem älteren v2.4-Host ein sicheres `remote-work`-Fallback-Payload.
- **Eingangsvalidierung**: Unplausible Client-Telemetrie (`NaN`, negative Werte, `> 240 FPS`, `> 100 %` Verlust, `> 300 Mbps`) wird verworfen; Konfigurationsänderungen akzeptiert der Host ausschließlich über authentifizierte Sitzungen mit serverseitigem Clamping (`StreamConfigPayload.validated()`).
