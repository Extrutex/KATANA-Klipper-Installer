# KATANAOS vs. KIAUH — geprüft, nicht behauptet

> Stand: 2026-08-29. Alle Aussagen unten sind an KIAUHs `master` verifiziert
> (Quelldateien und offene Issues sind je Zeile genannt). Die vorherige Fassung
> dieses Dokuments behauptete „Kein Firmware-Flash. Kein MCU-Handling." — das
> ist **falsch** und hätte im ersten Fachgespräch die gesamte Positionierung
> gekippt. Wer hier etwas ergänzt: erst nachsehen, dann schreiben.

## Die Ausgangslage ehrlich

| | KIAUH | KATANAOS |
|---|---|---|
| Sterne | 4.508 | 78 (~58×) |
| Contributor | 71 | im Wesentlichen einer |
| Sprache | **Python, seit v6** (~28k Zeilen) | Bash (~8,1k) + Python-Kern (~1,6k) |
| Letzter Commit | 2026-08-03 | laufend |
| Erweiterungen | 20 Extensions | Module im Repo |

**Wichtig:** KIAUH ist seit v6 kein Bash-Projekt mehr. Die Positionierung
„gegen das alte, unwartbare Bash-Monster" ist sachlich falsch — und ausgerechnet
KATANA ist heute der Bash-lastigere von beiden. Reichweitenparität ist kein
erreichbares Ziel; Vorsprung entsteht nur in einzelnen, benennbaren Punkten.

## Was KIAUH kann — inklusive dem, was oft übersehen wird

Install / Update / Remove für Klipper, Moonraker, Mainsail, Fluidd,
KlipperScreen, Crowsnest sowie 20 Extensions (Obico, OctoEverywhere,
Mobileraker, Spoolman, klipper-backup, TMC Autotune, gcode_shell_cmd …).

Dazu, entgegen der alten Fassung dieses Dokuments, **sehr wohl**:

- **Firmware bauen und flashen** — `Advanced → [1] Build`, `[2] Flash`,
  `[3] Build + Flash` (`kiauh/core/menus/advanced_menu.py`)
- **MCU-ID auslesen** — `Advanced → [4] Get MCU ID`
- **DFU-Flash über USB** — `ConnectionType.USB_DFU`
  (`kiauh/components/klipper_firmware/flash_options.py`)
- **RP2040-USB und UART** — `USB_RP2040`, `UART`, ebenda
- **SD-Card-Flash** — `FlashMethod.SD_CARD`
- **Repository-Rollback** für Klipper und Moonraker
- **Input Shaper Dependencies**, Hostname ändern

## Die belegten Lücken — hier und nur hier ist KATANA vorn

| Punkt | KIAUH | KATANAOS | Prüfstand KATANA | Beleg (KIAUH-Seite) |
|---|:---:|:---:|---|---|
| **Katapult-Bootloader** | ❌ | Build + Flash | gebaut, Stub-getestet, **Hardware-Abnahme ausstehend** | Issues #439, #480, #757 — alle **offen** |
| **CAN-Bus** | ❌ | Wizard + can0-Setup | gebaut, Stub-getestet, **Hardware-Abnahme ausstehend** | `FlashMethod` kennt nur Regular/SD-Card, `ConnectionType` kein CAN |
| **Unbeaufsichtigte Installation** | ❌ | `katanaos.sh install --yes` | echter Lauf mit geschlossenem stdin in einem Temp-Prefix (sudo/systemd/apt gestubbt), CI | KIAUH Issue #594 „Make a headless mode" — **offen** |
| **Engine-Switch Klipper ↔ Kalico ↔ RatOS** | ❌ | vorhanden | Stub-getestet (`tests/test_engine_and_probes.sh`), auf einem echten Host nicht abgenommen | KIAUH bricht auf RatOS aktiv ab (`check_if_ratos`) |
| **Linux Host MCU** | ❌ | auto-configure + Service | nur Lade-/Syntaxprüfung (`tests/test_modules.sh`), kein Verhaltenstest | keine Entsprechung in `components/` |
| **Diagnose-Ebene** (Service-Status, dmesg, Repair) | ❌ | vorhanden | nur Lade-/Syntaxprüfung, Repair-Pfad gegen Rückfrage abgesichert (Sweep) | keine Entsprechung in `components/` |

„Stub-getestet" heißt: Die Abläufe laufen mit ersetzten Werkzeugen
(`dfu-util`, `flashtool.py`, `make flash`, `ip`, `systemctl` zeichnen nur auf).
Belegt ist damit, dass ohne Freigabe nichts geflasht wird und Fehler nicht als
Erfolg gemeldet werden — **nicht**, dass Firmware auf einem echten Board
ankommt oder ein CAN-Bus tatsächlich hochkommt. Das braucht eine Abnahme an
echter Hardware und ist noch nicht erfolgt.

Das sind **sechs** Punkte, nicht vierzehn. Sie tragen trotzdem, weil sie genau
die Fälle abdecken, die einen Werkstattbetrieb Zeit kosten: ein neues Board mit
Katapult über CAN in Betrieb nehmen, und eine Maschine ohne Menü provisionieren.

## Wo KIAUH vorn ist

- **Reichweite und Vertrauen.** 58× mehr Sterne, 71 Contributor. Das ist keine
  Funktion, aber es entscheidet, was ein Fremder installiert.
- **Extension-Ökosystem.** 20 Erweiterungen inklusive Spoolman, klipper-backup,
  TMC Autotune. KATANA hat kein Fremd-Erweiterungsmodell.
- **Cloud- und Bot-Anbindungen** (Obico, OctoEverywhere, Mobileraker, Telegram).
  Bewusst nicht geplant — aber es als Schwäche von KIAUH zu führen wäre unehrlich.
- **Wartbarkeit.** Getippter Python-Code mit Klassenstruktur gegen 8k Zeilen
  Bash. Das ist der Grund für die Strangler-Strategie
  (`docs/PYTHON_CORE_STRATEGY.md`) — nicht ein Detail.

## Der eine Satz, der stimmt

> KIAUH installiert den Stack und kann Firmware bauen und flashen. KATANAOS
> deckt zusätzlich die Fälle ab, an denen KIAUH heute aussteigt: Katapult, CAN,
> RatOS/Kalico und die unbeaufsichtigte Installation ganzer Flotten — Katapult
> und CAN bislang ohne Abnahme an echter Hardware.

Alles darüber hinaus — „ersetzt KIAUH vollständig", „KIAUH kann keine Firmware" —
ist nicht haltbar und schadet mehr, als es nützt.

## Unbeaufsichtigte Installation (der neue Punkt)

```bash
# Plan ansehen, ohne irgendetwas zu verändern
./katanaos.sh install --profile standard --dry-run

# Wirklich installieren, ohne Rückfrage
./katanaos.sh install --profile standard --ui mainsail --yes

# Nur der Kern, keine Weboberfläche
./katanaos.sh install --profile minimal --ui none --yes
```

Profile: `minimal` (Klipper + Moonraker) und `standard` (+ Weboberfläche).
Das frühere Profil `power` war identisch mit `standard` und ist entfernt; ein
Aufruf damit endet mit Exit-Code `2` und dem Hinweis auf `standard`.

Weboberflächen (`--ui mainsail|fluidd|horizon|none`) werden in einer festen
Version installiert und vor dem Entpacken gegen eine SHA-256 geprüft
(`configs/ui_versions.conf`). Für HORIZON ist noch kein Release
veröffentlicht; `--ui horizon` bricht deshalb mit Exit-Code `1` und diesem
Grund ab, bevor etwas geladen wird.

Exit-Codes, weil ein Skript nur darauf reagieren kann:
`0` erfolgreich · `1` ein Schritt fehlgeschlagen (Name auf stderr) ·
`2` Aufruf falsch (unbekannte Option, fehlender Wert) · `3` `--yes` fehlt.

Ein unbekanntes Flag bricht ab, statt ignoriert zu werden — für ein Werkzeug,
das unbeaufsichtigt läuft, ist stillschweigendes Ignorieren der schlimmste
Fehlerfall: es meldet Erfolg für etwas, das es nie getan hat.
