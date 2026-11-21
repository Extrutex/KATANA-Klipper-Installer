# update-api – Update-Schnittstelle nach `fluxraker-update/1`

KATANA ist die Quelle der Wahrheit für Updates auf dem Druckerrechner. FLUXRAKER
(oder jedes andere Programm) ruft dafür `katanaos.sh update-api …` auf und reicht
die Antworten in Moonrakers Form (`machine.update.*`) weiter. Der Vertrag selbst
steht im FLUXRAKER-Repository unter `docs/update-contract.md`.

```toml
# fluxraker.toml
[update_manager]
command = "/home/pi/KATANA/katanaos.sh"
args = ["update-api"]
```

## Aufrufe

| Aufruf | stdout | Exit-Code |
|---|---|---|
| `update-api contract` | erste Zeile genau `fluxraker-update/1` | 0 |
| `update-api status` | JSON `{"version_info": {…}}`, ohne Netzabruf, nur lesend | 0 |
| `update-api refresh [-- NAME]` | wie `status`, nach `git fetch` bzw. Abfrage der neuesten Release | 0, 1 wenn ein Abgleich scheitert |
| `update-api upgrade [-- NAME]` | Fortschritt zeilenweise; ohne NAME alle gültigen Komponenten | 0 = ok |
| `update-api rollback -- NAME` | Fortschritt zeilenweise; Stand vor dem letzten `upgrade` | 0 = ok |

Exit-Codes: `0` ok · `1` Schritt fehlgeschlagen oder ein anderer Lauf ist aktiv ·
`2` Aufruf falsch (unbekannter Unterbefehl, Name ohne `--`, unzulässiger oder
unbekannter Name, `rollback` ohne Name). Ein Name besteht nur aus
`[A-Za-z0-9_.-]`, beginnt alphanumerisch und hat höchstens 64 Zeichen.
Meldungen für Menschen gehen nach stderr; `katanaos.sh update` ist ein Alias.

`refresh`, `upgrade` und `rollback` nehmen eine Sperre: den symbolischen Link
`~/.local/state/katana/update/lock`, dessen Ziel die PID ist (`ln -s` legt beides
atomar an). Eine Sperre, deren Prozess nicht mehr lebt (z. B. nach SIGKILL durch
ein Zeitlimit), wird beim nächsten Lauf unter einem zweiten Mutex `lock.reclaim`
entfernt – nur wenn sie noch dieselbe tote PID trägt. Ein toter Aufräum-Mutex
wird nach einer Minute entfernt. Aufgeräumt wird nur die eigene Sperre.

## Komponenten

Ohne Konfiguration meldet `status` jede dieser Komponenten, deren Verzeichnis existiert:

| Name | Typ | Ort | nach Wechsel |
|---|---|---|---|
| `klipper` | `git_repo` | `~/klipper` (auch Symlink auf `kalico_repo`/`ratos_repo`; Feld `engine`) | `pip install -r scripts/klippy-requirements.txt` in `~/klippy-env`, wenn die Datei sich geändert hat; Dienst `klipper` |
| `fluxraker` | `git_repo` | `~/FLUXRAKER` | Upgrade gesperrt, bis `build` gesetzt ist (siehe unten) |
| `horizon` | `web` | `~/horizon` (+ `~/horizon.old`) | – (nginx liefert das Verzeichnis direkt aus) |
| `katana` | `git_repo` | das Repository, aus dem `katanaos.sh` läuft | – |

`upgrade` ohne Namen arbeitet in dieser Reihenfolge, KATANA immer zuletzt.
Ungültige Komponenten (kein Repository, kein Upstream, kein Bauschritt) werden mit
Grund übersprungen; lokale Änderungen oder fehlender Fast-Forward sind dagegen ein
Fehler (Exit 1).

### git_repo

- **status** liest nur (`git --no-optional-locks`), funktioniert auch auf
  schreibgeschützten Repositories. Felder wie Moonraker: `version`,
  `remote_version`, `rollback_version`, `current_hash`, `remote_hash`,
  `commits_behind_count`, `commits_behind` (höchstens 30), `is_valid`, `is_dirty`,
  `corrupt`, `detached`, `branch`, `remote_alias`, `owner`, `repo_name`,
  `remote_url` (Zugangsdaten entfernt), `warnings`, `anomalies`.
- **upgrade**: verweigert bei lokalen Änderungen an versionierten Dateien und bei
  lokalen Commits ohne Fast-Forward. Sichert vor jeder Änderung den Rückweg
  (`~/.local/state/katana/update/<name>.rollback` und `refs/katana/rollback` im
  Repository), dann `git fetch` und `git merge --ff-only`. Scheitert danach ein
  Folgeschritt (pip, `build`), wird der vorherige Commit automatisch wiederhergestellt
  und neu gebaut; Exit 1.
- **rollback**: `git reset --keep` auf den gesicherten Commit, danach dieselben
  Folgeschritte (gerechnet gegen den Stand des letzten Upgrades), danach Phase
  `rolled_back`. „Bereits erledigt“ gilt nur bei dieser Phase und sauberem
  Arbeitsbaum, nicht schon, wenn HEAD stimmt.
- **abgebrochener Lauf** (Phase `started` oder `rolling_back`, z. B. Zeitlimit von
  FLUXRAKER) und automatischer Rückweg nach gescheitertem Folgeschritt: vor jedem
  harten Zurücksetzen wird gesichert, was es überschreiben würde, in
  `~/.local/state/katana/update/<name>.offen-<zeit>/` (`staged.patch`,
  `worktree.patch`, `untracked/` für unversionierte Dateien an Pfaden, die der
  Zielstand versioniert). Danach laufen alle Folgeschritte erneut. Eine
  zurückgebliebene `index.lock` wird nur beiseitegelegt (nie gelöscht) und nur,
  wenn sie älter als zwei Minuten ist und kein git-Prozess läuft (`pgrep`; ohne
  `pgrep` wird verweigert).
- Ein erneuter `rollback` auf einem bereits erledigten Rückweg stößt den
  Dienst-Neustart noch einmal an (holt einen abgebrochenen Neustart nach).

### web (HORIZON-Bündel)

Gleiches Layout wie `scripts/install.sh` von HORIZON: aktives Bündel in `DIR`,
vorheriges in `DIR.old`, Version in `DIR/.version`.

- **refresh** ermittelt die neueste Release über die Weiterleitung von
  `<releases>/latest` (nur https). Für einen lokalen Spiegel ist `releases =
  file:///pfad` erlaubt; dann steht der Tag in `<pfad>/LATEST`.
- **upgrade** lädt `<releases>/download/<tag>/<asset>` und `<asset>.sha256`, prüft
  SHA-256, `unzip -t` und die Einträge (keine absoluten Pfade, kein `..`, nur
  reguläre Dateien und Verzeichnisse – keine symbolischen Links), entpackt neben
  `DIR`, prüft den entpackten Baum erneut und tauscht mit zwei Umbenennungen.
  Ohne passende Prüfsumme wird nichts installiert.
- **rollback** tauscht `DIR` und `DIR.old` über ein exklusives Temp-Verzeichnis
  und ein Journal (`<name>.webswap`); ein abgebrochener Tausch wird beim nächsten
  `rollback`/`upgrade` vollendet oder zurückgenommen; ein vollendeter Rückweg gilt
  als erledigt (kein zweiter Tausch). Nach einem zwischen den
  Umbenennungen abgebrochenen Upgrade stellt er `DIR` aus `DIR.old` her. Ersetzt oder entfernt
  wird nur ein Verzeichnis, das als Bündel erkennbar ist (`.horizon-install` oder
  `index.html` + `.version`), nie ein Symlink.

## Konfiguration `~/.config/katana/update.conf`

INI-artig, wird nur gelesen, nie ausgeführt. Ein Abschnitt ergänzt oder
überschreibt die Standardwerte gleichnamiger Komponenten; neue Abschnitte fügen
Komponenten hinzu (sie werden immer gemeldet, auch wenn das Verzeichnis fehlt).

```ini
[fluxraker]
path = ~/FLUXRAKER
# läuft im Repository nach jedem Wechsel (auch beim Rückweg), über bash -c
build = cargo build --release --locked && sudo -n install -m 0755 target/release/fluxraker /usr/local/bin/fluxraker
service = fluxraker@pi

[horizon]
releases = https://github.com/Extrutex/HORIZON/releases

[crowsnest]
type = git_repo
path = ~/crowsnest
service = crowsnest

[katana]
enabled = no
```

Schlüssel: `type` (`git_repo` | `web`), `path`, `service` (Dienste, durch
Leerzeichen getrennt), `venv` und `requirements` (git_repo), `build`,
`needs_build` (`yes` sperrt das Upgrade ohne `build`), `releases` und `asset`
(web), `enabled` (`no` blendet aus). Für Tests: `KATANA_UPDATE_CONF`,
`KATANA_UPDATE_STATE_DIR`.

## Dienste neu starten

Nach allen Komponenten, als letzter Schritt, alle Dienste in **einem** Aufruf und
ohne Warten: `systemctl --no-ask-password --no-block restart <dienste…>` (polkit),
sonst `sudo -n systemctl --no-block restart <dienste…>`. `klipper` und
`fluxraker*` stehen am Ende der Liste, weil systemctl die Aufträge nacheinander
einreiht. Klappt beides nicht: Exit 1 mit
dem Befehl für die Hand. Ohne `systemctl` (kein systemd) nur ein Hinweis.

Warum ohne Warten: `fluxraker@.service` hat `PartOf=klipper.service`. Ein Neustart
von Klipper startet FLUXRAKER neu und beendet damit auch diesen Prozess, der in
FLUXRAKERs Dienstgruppe läuft. Alles andere ist deshalb vorher erledigt.

## Grenzen (Stand dieses Branches)

- **FLUXRAKERs Dienst-Härtung verhindert Schreibzugriffe.** `fluxraker@.service`
  setzt `ProtectHome=read-only`, `ProtectSystem=strict` und `NoNewPrivileges=true`.
  Als Kindprozess von FLUXRAKER kann update-api dann nur `status` – `refresh`,
  `upgrade` und `rollback` scheitern mit „nicht beschreibbar“, `sudo` ist gesperrt.
  Das muss auf FLUXRAKER-Seite gelöst werden (z. B. `ReadWritePaths` für die
  Komponenten und `~/.local/state/katana` plus polkit-Regel für die Neustarts,
  oder ein eigener Update-Dienst). Von Hand im Terminal funktioniert alles.
- **MCU-Firmware** wird nach einem Klipper-Update nicht gebaut oder geflasht
  (destruktiv, bleibt im Menü „Forge“). Meldet Klipper danach eine
  Versionsabweichung, muss die Firmware dort neu gebaut werden.
- **FLUXRAKER** wird als Binary installiert (`/usr/local/bin/fluxraker`, cross-gebaut).
  Ohne `build` meldet update-api den Quelltextstand, aktualisiert ihn aber nicht.
- `pip install -r` braucht Netz; ein Fehler dort führt zum automatischen Rückweg.
- `status` bleibt unter 1 MiB: Betreff höchstens 200, Autor 100 Zeichen, höchstens
  30 Commits je Komponente; wäre es trotzdem größer, entfallen die Commit-Listen
  (die Anzahl bleibt); bleibt sie zu groß, Exit 1. Ungültiges UTF-8 aus Commit-Texten wird durchgereicht;
  FLUXRAKER liest es verlustbehaftet (`from_utf8_lossy`); streng genommen ist die
  Ausgabe dann kein gültiges UTF-8-JSON.
- Die Neustarts sind nicht atomar eingereiht: endet FLUXRAKER mitten im
  systemctl-Aufruf, fehlen spätere Neustarts; ein erneuter `rollback` bzw. ein
  Neustart von Hand holt sie nach. Ein unabhängiger Auftrag (`systemd-run`)
  bräuchte Rechte, die der Aufrufer nicht hat.
