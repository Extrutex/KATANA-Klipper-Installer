# update-service – Update-Läufe als eigener systemd-Dienst

FLUXRAKER läuft gehärtet (`ProtectHome=read-only`, `ProtectSystem=strict`,
`NoNewPrivileges=true`) und bleibt so. Als Kindprozess von FLUXRAKER kann
`update-api` deshalb nur lesen (`contract`, `status`). Die schreibenden Aktionen
`refresh`, `upgrade` und `rollback` laufen in der Unit-Vorlage
`katana-update@.service`; FLUXRAKER startet sie über eine enge polkit-Regel und liest
Fortschritt und Ergebnis aus einem Statusverzeichnis. Vertrag auf FLUXRAKER-Seite:
`docs/update-contract.md` im FLUXRAKER-Repository.

## Einrichten

```bash
./katanaos.sh update-service install --dry-run     # zeigt Unit und Regel, ändert nichts
./katanaos.sh update-service install --yes         # schreibt beides (sudo), daemon-reload
./katanaos.sh update-service check                 # Exit 0 = eingerichtet
./katanaos.sh update-service uninstall --yes       # entfernt beides wieder
```

`--user NAME` (nur `install`): Benutzer, unter dem FLUXRAKER **und** der Update-Dienst
laufen (Vorgabe: der aufrufende Benutzer, unter sudo `SUDO_USER`). Nicht `root`.

| Datei | Inhalt |
|---|---|
| `/etc/systemd/system/katana-update@.service` | aus `configs/templates/services/katana-update@.service.template` |
| `/etc/polkit-1/rules.d/50-katana-update.rules` | aus `configs/templates/polkit/katana-update.rules.template` |

`install` verweigert (Exit 1/2/3):
- ohne `--yes` (Exit 3) – erst `--dry-run` ansehen;
- `root`, unbekannte oder ungültige Benutzer- oder Gruppennamen (Exit 2);
- systemd älter als 236 (`CollectMode`, polkit-Details `unit`/`verb`);
- polkit fehlt oder ist älter als 0.106 (kennt keine JavaScript-Regeln; die alten
  `.pkla`-Dateien können nicht nach Unit-Namen unterscheiden – lieber keine Regel als eine
  zu weite). Raspberry Pi OS bookworm hat polkit 122;
- ein KATANA-Pfad mit Zeichen, die in einer Unit nicht sicher sind (nur `[A-Za-z0-9_./-]`);
- ein KATANA-Verzeichnis oder Skript, das für Gruppe/andere beschreibbar ist (die Unit
  führt es aus);
- eine vorhandene Datei gleichen Namens, die nicht von KATANA stammt (Kennzeile
  `katana-update-service/1 – installed by`). Fremde Dateien werden nie ersetzt oder
  entfernt.

`uninstall` verweigert, solange ein Lauf aktiv ist, und entfernt erst die Regel (dann
kann niemand mehr starten), dann die Unit. Das Menü „Uninstaller“ ruft es beim
vollständigen Entfernen und vor dem Löschen der KATANA-Dateien auf.

## Instanzen

Instanz = Aktion, mit Komponente durch `-` getrennt:

| Instanz | Aufruf |
|---|---|
| `refresh` / `refresh-NAME` | `update-api refresh [-- NAME]` |
| `upgrade` / `upgrade-NAME` | `update-api upgrade [-- NAME]` |
| `rollback-NAME` | `update-api rollback -- NAME` |

NAME wie im Vertrag: `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`. Dreifach geprüft, mit demselben
Muster: von FLUXRAKER beim Bilden, von der polkit-Regel beim Start, vom Läufer
(`update_service.sh run`) vor jedem Schritt. Alles andere – auch systemd-Escapes wie
`\x2d`, Schrägstriche, `status`, `rollback` ohne Namen – ergibt Exit 2 bzw. wird von
polkit nicht erlaubt. Die Unit nutzt `%i` (roh), nie `%I`.

## polkit-Regel

Erlaubt (`YES`) nur, wenn **alles** zutrifft, sonst `NOT_HANDLED` (die übrigen Regeln
entscheiden, Standard: Passwort nötig, also für FLUXRAKER nein):
- Aktion `org.freedesktop.systemd1.manage-units`,
- `subject.user` = der eingerichtete Benutzer,
- Verb `start` oder `stop` (kein `restart`, `enable`, `kill` …),
- Unit-Name nach dem Muster oben, höchstens 128 Zeichen.

Die Unit läuft als **derselbe** Benutzer. Die Regel verschafft also keine Rechte, die er
im Terminal nicht schon hat; sie hebt nur FLUXRAKERs Sandbox für genau diesen Zweck auf.

## Unit

- `Type=exec`, `User=`/`Group=` fest eingetragen, `UMask=0077`, `StandardInput=null`,
  `KillMode=control-group`, `TimeoutStopSec=60`, `RuntimeMaxSec=4h`,
  `CollectMode=inactive-or-failed` (keine liegengebliebenen „failed“-Instanzen).
- **Kein** `PartOf`/`BindsTo`: der Lauf startet am Ende klipper/FLUXRAKER neu und muss
  das überleben, um sein Ergebnis zu schreiben.
- Härtung, die update-api nicht bricht: `PrivateTmp`, `ProtectKernelTunables`,
  `ProtectKernelModules`, `ProtectControlGroups`, `LockPersonality`, `RestrictRealtime`.
  Bewusst **nicht** `NoNewPrivileges`/`ProtectSystem`/`ProtectHome`: update-api braucht
  `sudo -n systemctl restart …` (falls keine eigene polkit-Regel für die Neustarts
  besteht) und konfigurierte Bauschritte wie `sudo -n install … /usr/local/bin/fluxraker`
  – wie im Terminal desselben Benutzers.

## Statusverzeichnis (`katana-update-service/1`)

`~/.local/state/katana/update/service/` (bzw. `$KATANA_UPDATE_STATE_DIR/service`), 0700,
eigener Besitz, kein Symlink – sonst bricht `run` ab.

- `<instanz>.json`, atomar ersetzt (mktemp + rename; ein dort liegender Symlink wird
  ersetzt, nie verfolgt), 0600:
  `schema`, `instance`, `action`, `name` (oder `null`), `invocation` (32 Hex,
  systemds `INVOCATION_ID`, sonst selbst erzeugt), `state` (`running` | `done` | `failed`),
  `exit_code` (`null` während des Laufs), `cancelled`, `started`, `finished` (Unix-Sekunden),
  `log`, `pid`.
- `run.<invocation>.<zufall>` (mktemp, 0600): stdout+stderr von `upgrade`/`rollback`,
  bei `refresh` nur stderr. Einmal geöffnet (fd), nie erneut über den Pfad; ein Begrenzer
  lässt höchstens 8 MiB je Lauf durch („Protokoll gekürzt“) und liest weiter, damit
  update-api nie an einer vollen Pipe hängt. Die neuesten 20 bleiben.

Die ganze Pfadkette bis HOME (bzw. /) wird geprüft: kein Symlink (außer root-eigenen
Systemlinks wie macOS `/var`), Besitz dieser Benutzer oder root, nicht für Gruppe/andere
beschreibbar (außer root-eigen mit Sticky-Bit wie `/tmp`).

`systemctl stop` (Frist in FLUXRAKER): der Läufer gibt SIGTERM an update-api weiter
und schreibt `state: failed`, `cancelled: true`. Endet `run` unerwartet, nachdem
`running` geschrieben ist, schreibt eine EXIT-Falle `failed`. Nur nach SIGKILL bleibt
`running` stehen; FLUXRAKER erkennt das über `systemctl show -p ActiveState`.

Umgebung für update-api wie im Vertrag: nur `PATH`, `HOME`, `LANG=C.UTF-8`,
`FLUXRAKER_UPDATE_CONTRACT`, kein stdin.

## Grenzen

- `run` ist für systemd gedacht (eine Instanz läuft dort nie doppelt). Zwei Läufe
  derselben Instanz von Hand gleichzeitig überschreiben sich die Statusdatei; update-api
  selbst lässt trotzdem nur einen arbeiten (Sperre).

- Ungetestet auf echtem systemd/polkit: die Tests (`tests/test_update_service.sh`)
  benutzen Attrappen für `systemctl`, `sudo`, `pkaction` und schreiben `/etc` unter ein
  Temp-Verzeichnis; die Regel wird mit node gegen eine nachgebaute polkit-API geprüft.
- Bei mehreren Benutzern (FLUXRAKER als anderer Benutzer als KATANA) liest FLUXRAKER das
  0700-Verzeichnis nicht; vorgesehen ist ein Benutzer für beides (`fluxraker@pi`, KATANA
  unter `/home/pi`).
- Dienst-Neustarts am Ende von update-api brauchen weiter `sudo -n` ohne Passwort oder
  eine eigene polkit-Regel für diese Dienste (unverändert, siehe `UPDATE_API.md`).
