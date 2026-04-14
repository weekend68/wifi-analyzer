# WiFi Analyzer

Verktyg för att diagnostisera **sticky client**-problem i kontorsnätverk — när en Mac sitter kvar på en fjärran accesspunkt trots att en närmre finns tillgänglig, vilket ger 0–6 Mbit/s istället för normala 100–200 Mbit/s.

Består av två delar:
- **WiFiAnalyzer.app** — Mac-app som mäter och loggar WiFi-tillståndet var 15:e sekund och skickar en push-notis om sticky client-läge detekteras
- **analyzer.html** — webbsida som läser in CSV-loggarna och visar grafer, AP-byten och sticky client-analys

---

## Ladda ner färdigbyggd app

Ladda ner senaste versionen från [Releases](../../releases/latest) — packa upp zipfilen och flytta `WiFiAnalyzer.app` till valfri mapp.

Första gången kan macOS blockera den. Lös det med:
> **Systeminställningar → Integritet och säkerhet → Öppna ändå**

---

## Använd analysen

Öppna **[analyzer.html](https://weekend68.github.io/wifi-analyzer/analyzer.html)** i din webbläsare och dra in en eller flera CSV-filer från Skrivbordet. All analys sker lokalt i webbläsaren — inga filer laddas upp.

---

## Instruktioner för kollegor

### Samla in data

1. Ladda ner och starta `WiFiAnalyzer.app`
2. Godkänn de tillståndsdialoger som dyker upp (plats, lokalt nätverk, Skrivbordet)
3. Lämna appen öppen och jobba som vanligt
4. Loggfilen `wifi_log_DATORNAMN.csv` skapas automatiskt på Skrivbordet
5. Skicka CSV-filen i Slack när som helst — appen behöver inte stängas

### Analysera data

1. Öppna `analyzer.html` i Safari eller Chrome
2. Dra in en eller flera CSV-filer
3. Titta på SNR-grafen och tabellerna för sticky client-perioder

---

## Vad mäts

| Kolumn | Beskrivning |
|--------|-------------|
| `rssi_dbm` | Signalstyrka i dBm |
| `noise_dbm` | Brusgolv i dBm |
| `snr` | Signal-to-Noise Ratio (rssi − noise) — primärt kvalitetsmått |
| `phy_mode` | WiFi-standard: 802.11ax (Wi-Fi 6), 802.11ac (Wi-Fi 5), 802.11n... |
| `width_mhz` | Kanalbredd: 20 / 40 / 80 / 160 MHz |
| `channel` | WiFi-kanal |
| `tx_rate_mbit` | Sändningshastighet Mbit/s |
| `gateway_ping_ms` | Ping mot defaultgatewayen |
| `packet_loss_pct` | Paketförlust % |
| `neighbors` | Top-3 synliga grannar: `bssid@rssi\|bssid@rssi\|...` |
| `event` | `ROAM` = AP-byte, `SVAG` = SNR < 20 dB, `LÅGT` = Tx < 50 Mbit/s |

### Trösklar
- **SNR < 20 dB** → dålig länkkvalitet (SVAG)
- **SNR > 25 dB** → bra länkkvalitet
- **Tx < 50 Mbit/s** → låg sändningshastighet (LÅGT)
- **Sticky client** → SNR < 20 dB i mer än 2 minuter utan AP-byte

---

## Bygg från källkod

Kräver macOS 13+ och Xcode Command Line Tools:

```bash
xcode-select --install   # om inte redan installerat
bash build.sh
open WiFiAnalyzer.app
```

---

## Krav

- macOS 13 Ventura eller senare
- Platstjänster aktiverat för WiFiAnalyzer i Systeminställningar (krävs för att läsa BSSID/SSID)
