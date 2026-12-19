# Issue #24 - Windows-Quelle schaltet sich nach 30 Tagen ohne Zugriff ab

Stand: 2026-12-18, Basis main 0.4.3. Umgesetzt auf feat/auto-abschalten; Abweichungen
bei der Umsetzung stehen in Abschnitt 11.

## 1. Problem

Wer STOP-RSYNC-SERVER.cmd vergisst, laesst einen offenen, lesenden rsync-Daemon
samt Firewall-Loch stehen. Fire-and-forget auch auf der Windows-Seite: der
Server raeumt sich selbst ab, aber erst nach einer Frist, damit man nachziehen
kann.

## 2. Vom User entschieden (nicht neu verhandeln)

1. Ausloeser: 30 Tage ohne Zugriff von aussen. Jede Verbindung von einer
   anderen Adresse als Loopback (Listing, Transfer, Probe von Linux) setzt die
   Frist zurueck. Die eigenen 127.0.0.1-Proben des Waechters zaehlen NICHT.
   Die Frist ueberlebt einen Neustart. Variable `_IdleDays=30` am Skriptanfang.
2. Umfang: alles, was STOP-RSYNC-SERVER.cmd tut (Aufgabe beenden + loeschen,
   rsync.exe beenden) PLUS Firewall-Regel entfernen PLUS den win2unix-Ordner
   loeschen. Ein Vermerk ausserhalb des Ordners haelt fest, warum der Server weg ist.
3. Linux zeigt das Abschaltdatum in `w2u list` und im Abschlussbericht. Ohne
   Angabe (alte Windows-Version) wird nichts angezeigt, kein Fehler.

## 3. Entwurf in Kuerze

| Frage | Antwort |
|---|---|
| Zeitmessung | (ab #25) Kalendertage ueber das Aenderungsdatum von `w2u-idle.stamp` (`forfiles /D -N`), dazu der Zaehler "Leerlauf-Sekunden" als Untergrenze (7 Tage). Urspruenglich nur der Zaehler |
| Zugriff erkennen | Neue Zeilen `] connect from ` in rsyncd.log, deren Adresse kein Loopback ist |
| Neustart | Zaehler steht in `w2u-idle.txt`, wird jeden Zyklus neu gelesen; Ausschaltzeit zaehlt nicht mit (Frist verlaengert sich nur) |
| Abschalten | Waechter: Vermerk, Flag, Aufgabe weg, Firewall weg, rsync.exe beenden. Dann Helfer als eigene Einmal-Aufgabe: Ordner loeschen (Whitelist) |
| Datum nach Linux | Statischer Marker `[w2u-idle=30d]` im Modul-Kommentar. Linux rechnet `letzter Kontakt + 30 Tage` und zeigt "fruehestens am" |

Grundsatz fuer alle Zweifelsfaelle: **im Zweifel weiterlaufen, nie im Zweifel
loeschen.** Ein unlesbarer, leerer, nicht-numerischer oder unplausibler
Zaehlerstand gilt als 0. Der Fehler in Richtung "zu spaet abgeschaltet" kostet
nichts, der in Richtung "zu frueh" kostet einen laufenden Transfer.

## 4. Windows: Leerlauf messen (rsyncd-watch.cmd)

### 4.1 Warum ein Zaehler und kein Datum

- `%date%`/`%time%`: Format haengt von Gebietsschema und Benutzerprofil ab
  (SYSTEM hat ein eigenes), Rechnen damit in cmd ist fehleranfaellig.
- `wmic os get LocalDateTime`: locale-frei, aber wmic ist ab Windows 11 24H2
  standardmaessig entfernt. Verworfen.
- PowerShell im Waechter: verboten (Statik-Regel "kein PowerShell im Waechter":
  Windows 7, Startzeit je Zyklus). Verworfen.
- Zaehler: `set /a` reicht, 30 * 86400 = 2 592 000 passt in 32 bit. Uhrumstellung,
  Sommerzeit, falsche RTC: wirkungslos. Ausschaltzeit (Rechner aus, Ruhezustand)
  zaehlt nicht - die Frist verlaengert sich dann, sie verkuerzt sich nie.

### 4.2 Variablen (Kopf des Waechters)

```
set "_IdleDays=30"
set "_IdleFile=w2u-idle.txt"
set "_StopFlag=w2u-abschalten.flag"
set /a _IdleMax=_IdleDays*86400
```

`w2u-idle.txt`, zwei Zeilen: (1) Leerlauf-Sekunden, (2) zuletzt gesehene Zahl
externer connect-Zeilen.

### 4.3 Je Zyklus (nach der bestehenden Probe, vor `:Wait`)

1. Zaehlerdatei NEU lesen (`set /p` bzw. `for /f`), nicht im Speicher fuehren:
   START setzt die Frist zurueck, indem es die Datei loescht - ein Waechter
   mit Wert im Speicher schriebe sonst den alten Stand zurueck.
   Fehlt die Datei, ist sie leer oder nicht numerisch: `_Idle=0`, Basis = aktuelle Zahl.
2. Externe Verbindungen zaehlen:
   ```
   findstr /C:"] connect from " "rsyncd.log" | findstr /V /C:"(127.0.0.1)" /C:"(::1)" /C:"(::ffff:127.0.0.1)" | find /c /v ""
   ```
   (per `for /f` in `_Conn`; fehlt das Log -> 0). `findstr /V` mit mehreren
   `/C:` schliesst Zeilen aus, die IRGENDEINES der Muster enthalten.
3. Entscheidung (flach, `if`/`goto`, keine Bloecke):
   - `_Conn` > Basis -> Zugriff: `_Idle=0`.
   - `_Conn` < Basis -> Log wurde gekuerzt/ersetzt: neue Basis, UND als
     Zugriff werten (`_Idle=0`). Bewusst gegen 3/3 Gemini-Varianten (die das
     als falsches Zuruecksetzen sahen): das Log kuerzt nur ein Mensch, und eine
     verlaengerte Frist ist der harmlose Fehler.
   - gleich -> `_Idle += _Every + _Waited` (tatsaechliche Pruefdauer, Ping-Drift
     macht die Frist nur laenger).
   - Plausibilitaet: `_Idle` > `_IdleMax + 2*_Every` (Datei manipuliert/kaputt,
     ein Zyklus kann nicht mehr hinzufuegen) -> `_Idle=0`.
4. Datei schreiben: erst `w2u-idle.tmp`, dann `move /y` (kein halber Stand nach
   Stromausfall; ein halber Stand fiele ohnehin unter "unlesbar -> 0").
5. `_Idle` >= `_IdleMax` -> `:Shutdown`. Unmittelbar davor noch einmal Schritt 2:
   ist seither eine externe Verbindung dazugekommen, Abbruch und `_Idle=0`
   (Rennen "Transfer startet in der letzten Minute").

Der Waechter-eigene Log-Text darf die Zeichenfolge `connect from` nie enthalten
(statisch geprueft), sonst zaehlte er sich selbst.

### 4.4 Verworfen fuer die Zugriffserkennung

- Anzahl `rsync.exe` per tasklist (> 1 = Transfer laeuft): von 3/3 Gemini-
  Varianten und dem Review verworfen - haengende Proben und Cygwin-Zombies
  hielten den Zaehler dauerhaft auf 0, der Server schaltete NIE ab. Nach 30
  Tagen Leerlauf lebt keine Verbindung mehr, die nicht auch eine connect-Zeile
  geschrieben haette.
- `netstat` auf ESTABLISHED an :873: Zustandsnamen sind lokalisiert
  ("HERGESTELLT"). Verworfen.
- `post-xfer exec`: greift nicht bei Listings. Verworfen.
- Byte-Offset statt Volllesen des Logs: mehr Logik in cmd fuer wenig Gewinn.
  rsyncd.log waechst ohne "transfer logging" nur um ein paar Zeilen je
  Verbindung (Probe: ~2 Zeilen alle 5 min, ~1-2 MB in 30 Tagen). Verworfen.

### 4.5 Annahme zum Logformat

Gemessen mit rsync 3.5.2 auf macOS: `2026/12/18 14:19:36 [43661] connect from
localhost (127.0.0.1)`, ueber IPv6 `(::1)`. Die Zeile stammt aus demselben
Quelltext (clientserver.c, "connect from %s (%s)"), auf Cygwin steht als Name
meist `UNKNOWN`. Eine echte Cygwin-Zeile liegt NICHT vor (weder Memory noch
docs/) - Annahme, im Bericht benannt. Gefiltert wird deshalb nur auf die
Adresse in Klammern, nie auf den Namen.

## 5. Windows: Abschalten

### 5.1 Reihenfolge - Sicherheitsrelevantes zuerst, im Waechter selbst

`:Shutdown` im Waechter (alles mit `>nul 2>&1`, jeder Schritt mit Ergebnis ins
Vermerk-Log):

1. Vermerk ausserhalb des Ordners: `%ProgramData%\win2unix-abgeschaltet.log`
   (Anhaengen: `%date% %time%`, Ordner, Grund "N Tage ohne Zugriff von aussen",
   letzter Zaehlerstand). Zusaetzlich `eventcreate /L APPLICATION /T INFORMATION
   /SO win2unix /ID 24 /D "..."` (Fehler egal).
2. `_StopFlag` anlegen. rsyncd-loop.cmd prueft nach jedem Ende von rsync.exe:
   `if exist "w2u-abschalten.flag" exit /b 0` statt Neustart.
3. `schtasks /Delete /TN "win2unix-rsyncd" /F` (ohne /End: das traefe den
   eigenen Prozessbaum, bevor der Rest getan ist).
4. `netsh advfirewall firewall delete rule name="win2unix rsync"` - exakt der
   Name aus START (statischer Abgleich).
5. `taskkill /IM rsync.exe /F` -> der Daemon endet, die Schleife sieht das Flag
   und endet.
6. Helfer starten (5.2), dann `exit /b 0`.

Ab Schritt 5 ist der Server aus und das Firewall-Loch zu, auch wenn das
Loeschen des Ordners scheitert. Das Loeschen ist best effort.

START-RSYNC-SERVER.cmd loescht ein liegengebliebenes `_StopFlag` (sonst endete
ein neuer Server sofort nach dem ersten Absturz).

### 5.2 Helfer windows/w2u-abschalten.cmd (wird mit ausgeliefert)

Start - NICHT per `start /b`: 3/3 Gemini-Varianten warnen, dass die
Aufgabenplanung Kindprozesse einer Aufgabe ueber ein Job-Objekt mitbeendet.
Stattdessen eine eigene Einmal-Aufgabe unter SYSTEM:

```
copy /y "w2u-abschalten.cmd" "%ProgramData%\w2u-abschalten.cmd"
>"%ProgramData%\w2u-abschalten.dir" echo %CD%
schtasks /Create /TN "win2unix-abschalten" /SC ONCE /ST 00:00 /RU SYSTEM /RL HIGHEST /TR "%ProgramData%\w2u-abschalten.cmd" /F
schtasks /Run /TN "win2unix-abschalten"
```

- Ordnerpfad ueber die Beidatei `w2u-abschalten.dir`, nicht ueber /TR-Quoting.
- Helfer und Beidatei in `%ProgramData%` statt `%TEMP%` (bei SYSTEM ohnehin
  C:\Windows\Temp; ProgramData ist fuer alle Konten gleich und ohne Leerzeichen
  auf Win7+).
- `/ST 00:00` liegt meist in der Vergangenheit: schtasks warnt, legt aber an;
  ausgeloest wird per `/Run`. Kein `/SD` (Datumsformat locale-abhaengig).
- Rueckfall, wenn `schtasks /Create` scheitert: `start "" cmd /c "%ProgramData%\w2u-abschalten.cmd"`
  (ohne /b) und Vermerk "Helfer ohne eigene Aufgabe gestartet".

Ablauf des Helfers (flach, ASCII, CRLF, kein PowerShell):

1. `cd /d "%ProgramData%"`, Ordner aus der Beidatei lesen.
2. Schutzgitter - Abbruch mit Vermerk, nichts geloescht, wenn: Pfad leer,
   Laenge <= 3 (Laufwerkswurzel), gleich `%SystemRoot%`, `%ProgramFiles%`,
   `%USERPROFILE%`, oder es fehlen `bin\rsync.exe` UND `rsyncd-loop.cmd` darin.
3. Warten, bis keine `rsync.exe` mehr laeuft (tasklist), hoechstens 2 min;
   danach noch einmal `taskkill /IM rsync.exe /F`. Zusaetzlich 15 s Pause,
   damit Schleife und Waechter ihr cmd.exe beendet haben (deren Arbeitsordner
   sperrt sonst das `rd` des Ordners).
4. Loeschen NUR nach Whitelist (Abweichung vom naheliegenden `rd /s /q`, bewusst:
   wer die Dateien direkt auf den Desktop oder nach C:\ entpackt hat, verliert
   sonst fremde Daten): `bin\`, `etc\`, alle ausgelieferten Dateien aus
   `windows/` (Liste im Helfer), Laufzeitdateien `rsyncd.conf rsyncd.lock
   rsyncd.pid rsyncd.log rsyncd-watch.ok w2u-*`. Danach `rd` OHNE /s auf den
   Ordner: bleibt Fremdes, bleibt der Ordner, Vermerk nennt das.
5. Wiederholen bei Sperren (Cygwin-DLL, Virenscanner): bis 5 Versuche je 10 s.
6. Ergebnis ins Vermerk-Log ("Ordner entfernt" / "Ordner bleibt: ..."),
   `schtasks /Delete /TN "win2unix-abschalten" /F`, Beidatei loeschen, sich
   selbst loeschen (`del "%~f0"` als letzte Zeile; die Meldung "Batchdatei
   nicht gefunden" danach ist harmlos).

### 5.3 STOP-RSYNC-SERVER.cmd

Bleibt wie heute (Firewall bleibt dort stehen, nicht Teil von #24). Zusaetzlich:
`w2u-abschalten.flag` und `w2u-idle.txt` loeschen, damit ein spaeteres START
sauber beginnt.

## 6. Windows: Frist zuruecksetzen und Marker

- START-RSYNC-SERVER.cmd ist "neue Aktion": loescht `w2u-idle.txt` und
  `w2u-abschalten.flag` in JEDEM Zweig, auch im fruehen Zweig "rsync-Server
  laeuft bereits - es wird NICHTS veraendert" (ca. Zeile 200). Dateien loeschen
  aendert nichts am laufenden Daemon, der Waechter liest den Zaehler ja neu.
- Marker: `rsyncd.module.template` bekommt `comment = @LABEL@ [w2u-idle=@IDLEDAYS@d]`.
  START liest `_IdleDays` aus rsyncd-watch.cmd (`for /f` auf die Zeile
  `set "_IdleDays=`) und setzt ihn ein; eine Quelle fuer die Zahl. Fehlt der
  Wert, schreibt START den Marker nicht (kein Platzhalter-Rest in der Config).
  Die Kommentarzeile wird nur beim Erzeugen der Config geschrieben, nie zur
  Laufzeit - der Daemon liest die Config je Verbindung neu, ein halb
  geschriebener Stand braeche Verbindungen.
- Eckige Klammern im Kommentar: eine Gemini-Variante befuerchtete eine
  Verwechslung mit einem Abschnittskopf. Gemessen (rsync 3.5.2): `[` gilt nur
  am Zeilenanfang als Abschnitt, der Kommentar wird vollstaendig gelistet.
  Bleibt, abgesichert durch test_rsyncd_conf.sh gegen einen echten Daemon.

Warum Modul-Kommentar und nicht motd: der motd geht bei JEDER Verbindung auf
stdout des Clients und landete in allen `--list-only`-Ausgaben, die pull.sh
parst. Der Kommentar steht nur in der Modulliste (`rsync rsync://host/`) -
gemessen: weder `--list-only rsync://host/c/` noch `-r --list-only` zeigen ihn.

## 7. Linux

### 7.1 pull.sh

- `w2u_parse_idle` (rein, stdin = Ausgabe von `rsync rsync://host/`): erste
  Zeile mit `\[w2u-idle=([1-9][0-9]{0,3})d\]` -> Zahl, sonst leer. 0, fuehrende
  Null, mehr als 4 Stellen: leer.
- `w2u_src_idle_probe`: einmal `"$_RsyncBin" ${_XProto:+"$_XProto"}
  --contimeout=15 --timeout=30 "$_SrcHost/"` (Host-Teil von `_SrcRoot`).
  Erfolg -> `w2u_status src_idle_days=<N oder leer> src_seen=<epoch>`.
  Fehlschlag -> nichts schreiben. Wirkung auf Exit-Code, PASS und Bericht:
  keine; jeder Fehler wird geschluckt (am Berichtszeitpunkt kann die Quelle
  schon weg sein).
- Aufruf: am Laufbeginn nach der Argumentpruefung und unmittelbar vor
  `w2u_report`.
- Datum: `w2u_close_date <epoch> <tage>` -> `TT.MM.JJJJ`, GNU `date -d @s` mit
  BSD-Rueckfall `date -r s`, Muster wie `w2u_cutoff_date`.
- Bericht, nur wenn Wert da: `printf ' Quelle aus     : fruehestens %s (Windows schaltet sich nach %s Tagen ohne Zugriff selbst ab und loescht win2unix)\n'`,
  Zeile nach "Verify". Ohne Wert: Bericht byte-gleich wie heute.

Warum `src_seen + N` "fruehestens" ist: jede Abfrage ist selbst ein Zugriff und
setzt den Zaehler auf Windows zurueck. Spaetere Zugriffe (anderer Auftrag,
Nachziehen) und Ausschaltzeit verschieben nur nach hinten.

### 7.2 linux/w2u

- `job_state` liefert `src_close` (`TT.MM.JJJJ`) aus `src_seen` + `src_idle_days`
  des Statusfiles, leer wenn eins fehlt oder nicht numerisch ist.
- `cmd_list`: unter der Tabellenzeile eines Auftrags, der NICHT laeuft (Label
  != "läuft"/"startet neu") und `src_close` hat, eine eingerueckte Zeile
  `  └ Quelle schliesst fruehestens am 17.01.2027`. Ohne Wert: Ausgabe
  byte-gleich wie heute (render_rows unveraendert, test_w2u.py-Faelle bleiben).
- TUI: dieselbe Angabe in der Detail-/Fusszeile des gewaehlten Auftrags.
- `_probe_source` (TUI-Formular) liest die Modulliste nur auf rc - der
  Kommentar stoert dort nicht, keine Aenderung.

## 8. Tests (TDD: rot -> gruen, danach Mutationsprobe)

Es gibt KEIN Windows und kein wine auf dem Mac. Der cmd-Kontrollfluss wird nur
statisch geprueft; ausfuehrbar geprueft wird alles, was sich als Text aus den
ausgelieferten Dateien ziehen und gegen echte Daten laufen laesst.

### 8.1 Statisch (tests/test_waechter_static.sh, test_cmd_static.sh, neu test_abschalten_static.sh)

| # | Sollwert |
|---|---|
| S1 | Waechter: `set "_IdleDays=30"` genau einmal, nicht eingerueckt |
| S2 | Waechter liest `w2u-idle.txt` INNERHALB von `:Check`..`goto Check` (nicht nur vor `:Check`) |
| S3 | Filterzeile enthaelt `/C:"] connect from "` und die drei Loopback-Muster `(127.0.0.1)`, `(::1)`, `(::ffff:127.0.0.1)` |
| S4 | Kein `[win2unix]`-Logtext in Waechter/Schleife/Helfer enthaelt `connect from` |
| S5 | Plausibilitaetsgrenze vorhanden (`_IdleMax` plus Zyklus -> `_Idle=0`) |
| S6 | Zweite Zaehlung unmittelbar vor `:Shutdown`-Ausfuehrung (Rennen) |
| S7 | `:Shutdown`-Reihenfolge: Vermerk < Flag < `schtasks /Delete` < `netsh ... delete rule` < `taskkill` < Helferstart (Zeilennummern) |
| S8 | Kein `schtasks /End` im Waechter |
| S9 | Firewall-Regelname in Waechter == Name in START (`win2unix rsync`) |
| S10 | Schleife: `if exist "w2u-abschalten.flag" exit /b` nach der rsync.exe-Zeile, vor `goto Loop` |
| S11 | Helferstart ueber `schtasks /Create /TN "win2unix-abschalten" ... /RU SYSTEM`, kein `start "" /b` fuer den Helfer, kein `/SD` |
| S12 | Helfer: Schutzgitter (Laenge, %SystemRoot%, Markerdateien) steht vor jedem `del`/`rd`; kein `rd /s` auf den Installationsordner |
| S13 | Helfer: Retry-Schleife (Zaehler bis 5) um das Loeschen; `cd /d "%ProgramData%"` vor dem Loeschen |
| S14 | Helfer loescht seine Aufgabe und am Ende sich selbst |
| S15 | START: `del` von `w2u-idle.txt` und `w2u-abschalten.flag` steht VOR dem fruehen `exit /b 0` des "laeuft bereits"-Zweigs |
| S16 | START liest `_IdleDays` aus rsyncd-watch.cmd und ersetzt `@IDLEDAYS@` |
| S17 | Alle neuen/geaenderten .cmd: CRLF, reines ASCII, kein PowerShell in Waechter und Helfer, Waechter und Helfer ohne `(...)`-Bloecke |

### 8.2 Simulation / ausfuehrbar auf dem Mac

| # | Sollwert |
|---|---|
| M1 | **Filter gegen echtes Log:** Test startet den Daemon (tests/lib/daemon.sh), verbindet ueber 127.0.0.1, ::1 und die LAN-IP des Mac; zieht die `/C:"..."`-Muster aus der ausgelieferten Waechter-Zeile und wendet sie per `grep -F`/`grep -vF` an -> genau die LAN-Verbindungen zaehlen (3 LAN-Verbindungen -> 3), Loopback 0. Ohne LAN-IP: t_skip fuer den LAN-Teil |
| M2 | Synthetische Logzeilen: `UNKNOWN (192.168.2.104)` zaehlt, `UNKNOWN (::ffff:127.0.0.1)` nicht, `[win2unix]`-Zeilen nicht |
| M3 | **Whitelist vollstaendig:** jede Datei unter `windows/` (ausser Tests) plus die Laufzeitdateien aus 5.2 Schritt 4 wird von einem Muster der Helfer-Liste getroffen; fehlt eine -> rot (sonst bliebe der Ordner im Normalfall stehen) |
| M4 | test_rsyncd_conf.sh: Config aus den Templates mit `@IDLEDAYS@=30` -> `rsync rsync://127.0.0.1:P/` listet `[w2u-idle=30d]`; `--list-only` und `-r --list-only` auf Modulpfade enthalten den Marker NICHT; Transfer rc 0 |
| M5 | `w2u_parse_idle`: `c   \tSystem (100 GB) [w2u-idle=30d]` -> 30; ohne Marker -> leer; `[w2u-idle=0d]`, `[w2u-idle=030d]`, `[w2u-idle=99999d]` -> leer; zwei Module -> erste Zahl; CRLF-Zeilen -> 30 |
| M6 | `w2u_close_date 1766059200 30` (18.12.2025 12:00 UTC) -> `17.01.2026` (GNU und BSD date, TZ=UTC und TZ=Europe/Berlin) |
| M7 | pull.sh-Lauf gegen Daemon mit Marker: Status hat `src_idle_days=30` und `src_seen`; Bericht hat Zeile "Quelle aus" |
| M8 | Lauf gegen Daemon OHNE Marker: kein Statusschluessel-Wert, Bericht ohne "Quelle aus", Exit/PASS unveraendert |
| M9 | Root-Abfrage scheitert (Daemon vor dem Bericht beendet): PASS bleibt PASS, Exit 0 |
| M10 | test_w2u.py: `src_seen`+`src_idle_days` -> `src_close` korrekt; fehlend/kaputt -> leer; `cmd_list` zeigt Zusatzzeile nur bei nicht laufendem Auftrag mit Wert; ohne Wert Ausgabe identisch zu heute |
| M11 | Entscheidungslogik als Tabelle (Basis, `_Conn`, `_Idle`) -> erwartetes Ergebnis, gegen eine bash-Nachbildung; der Test prueft zusaetzlich statisch, dass die Vergleichsoperatoren der .cmd (`GTR`/`LSS`/`GEQ`) denen der Nachbildung entsprechen. Sollwerte: gleich -> +Zyklus; groesser -> 0; kleiner -> 0 und neue Basis; Datei leer/`abc` -> 0; `_Idle` 9 999 999 -> 0; `_Idle` 2 591 700 + 300 -> Abschalten |

### 8.3 Mutationsprobe (jede muss mindestens einen Test rot machen)

1. Loopback-Muster `(::ffff:127.0.0.1)` aus dem Filter entfernen -> S3/M2
2. `del w2u-idle.txt` aus dem "laeuft bereits"-Zweig von START entfernen -> S15
3. Zaehler-Lesen vor `:Check` verschieben -> S2
4. `rd /s /q` statt Whitelist im Helfer -> S12
5. Datei aus windows/ nicht in der Whitelist -> M3
6. Marker-Zeile im Template entfernen -> M4/M7
7. Root-Abfrage-Fehler propagiert (`|| w2u_die`) -> M9
8. `start "" /b` fuer den Helfer -> S11
9. Flag-Pruefung in der Schleife entfernen -> S10
10. Plausibilitaetsgrenze entfernen -> S5/M11

## 9. Nicht pruefbar ohne Windows (im Bericht benennen)

- Ob die Einmal-Aufgabe den Helfer wirklich ausserhalb des Job-Objekts der
  Hauptaufgabe startet, und ob `schtasks /Create /SC ONCE /ST 00:00` auf Win7
  ohne /SD anlegt (Warnung erwartet).
- Echtes Cygwin-Logformat der connect-Zeile (Annahme 4.5).
- `findstr` auf ein von Cygwin offen gehaltenes rsyncd.log (Teilen-Modus;
  Lesen ging bisher per `type`/Get-Content im START-Fehlerpfad).
- Loeschen gesperrter Cygwin-Dateien nach `taskkill` (Retry-Zeitraum).
- `eventcreate` unter SYSTEM mit neuer Quelle "win2unix".

Abnahme auf echtem Windows, sobald eines da ist: Zaehlerstand `2591900` in
`w2u-idle.txt` schreiben (kein Eingriff in `_IdleDays`), und zwar GENAU so in
einem Administrator-cmd im Ordner: `>w2u-idle.txt echo 2591900`. Nicht
`echo 2591900 > w2u-idle.txt` (Leerzeichen am Ende) und nicht per PowerShell
`>` (UTF-16) - beides ist "nicht nur Ziffern", der Waechter beginnt die Frist
dann neu und vermerkt das im rsyncd.log -> naechster Zyklus
schaltet ab; Vermerk, Event, Ordner weg, Firewall-Regel weg, beide Aufgaben weg.
Gegenprobe: dasselbe, aber vorher `rsync rsync://<ip>/` von Linux -> bleibt an.

## 10. Nicht Teil von #24

- STOP-RSYNC-SERVER.cmd entfernt die Firewall-Regel weiterhin nicht.
- Kein Gegenstueck "Frist verlaengern" ausser: irgendein Zugriff von Linux
  (`w2u list` reicht nicht, es verbindet nicht; ein `rsync rsync://host/` reicht).
- Log-Rotation von rsyncd.log.

## 11. Abweichungen bei der Umsetzung

- **Reihenfolge im Waechter (5.1), nach dem Review:** Vermerk < Flag < Firewall-
  Regel weg < Helfer kopieren < Helfer-Aufgabe anlegen < Helfer starten < Aufgabe
  win2unix-rsyncd loeschen < taskkill. Grund: ob `schtasks /Delete` auf die
  LAUFENDE Aufgabe ihren Prozessbaum mitbeendet, ist ohne Windows nicht pruefbar.
  Endete der Waechter dort, ist alles andere schon getan. Der Helfer wartet
  selbst, bis rsync.exe weg ist (und beendet es nach 2 min). Ebenso loescht der
  Helfer seine Beidatei VOR der eigenen Aufgabe.
- **Helfer-Aufgabe aus XML (Review):** ein schlichtes `schtasks /Create /SC ONCE`
  erbt "nur mit Netzteil starten / bei Akku beenden". START legt deshalb aus
  `w2u-abschalten.task.template` (Akku-Bedingungen aus, kein Ausloeser, SYSTEM,
  Pfad des Helfers XML-escaped eingesetzt) die Datei `w2u-abschalten.xml` (UTF-16)
  an und laesst sie liegen; der Waechter registriert sie per `/XML`. Scheitert
  das (aelteres START, PowerShell-Fehler), folgt das schlichte `/Create`, danach
  `start "" cmd /c`.
- **Ruecknahme (Review):** der Helfer prueft `w2u-abschalten.flag` im Ordner in
  jeder Warterunde, vor `taskkill` und unmittelbar vor dem ersten Loeschen. Fehlt
  es (START lief erneut), beendet er nichts und loescht nichts. Nach dem ersten
  Loeschen nicht mehr (die Runden loeschen das Flag selbst): Restfenster ~1 min.
- **Frist = Kalendertage (Issue #25, loest die Laufzeit-Variante ab):** Beginn der
  Frist ist das Aenderungsdatum von `w2u-idle.stamp` (START und jeder Zugriff von
  aussen schreiben sie neu), geprueft per `forfiles /D -N`. Der Laufzeitzaehler
  bleibt als Untergrenze (`_IdleMinDays`=7: nur mit Stempel >= N Tage UND >= 7 Tage
  Laufzeit seit dem letzten Zugriff wird abgeschaltet - verstellte Uhr schaltet
  nicht sofort ab). Fail-closed: fehlender Stempel / unbenutzbares forfiles gilt als
  abgelaufen (dann greift die Untergrenze). Frueher: ein nachts ausgeschalteter PC
  schaltete erst nach ~72 Kalendertagen ab.
- **Linux-Anzeige (Review):** kein Datum, solange der Auftrag laeuft ("läuft",
  "startet neu", "keine Antwort") - in list UND TUI (`src_note`). Ist die Frist
  vorbei: "Frist lief am TT.MM.JJJJ ab, vermutlich abgeschaltet".
- **Filter (4.3 Schritt 2):** je Loopback-Muster ein eigenes `findstr /V /L /I`
  statt mehrerer `/C:` in einem findstr (vorsorglich: mehrere Literale
  unterschiedlicher Laenge sollen Treffer verfehlen koennen - hier nicht gemessen). Gezaehlt wird per `find /c` in eine
  Datei `w2u-conn.tmp`, gelesen mit `set /p` - keine `^|`-Maskierung in `for /f`.
- **Zaehlerdatei pruefen:** nicht-numerischer Inhalt wird per
  `findstr /R /V /X /C:"[0123456789]*"` an der DATEI erkannt (nicht an der
  Variablen - fremder Inhalt wird nie als Befehlszeile ausgewertet). Mehr als 9
  Stellen oder fuehrende Null: 0. Fehlt Zeile 2 (Abnahme schreibt nur
  `2591900`), ist die Basis die aktuelle Zahl und der Zaehler bleibt.
- **Ordnerpfad fuer den Helfer:** `>"%_Pd%\w2u-abschalten.dir" cd` statt
  `echo %CD%` (ein `&` im Pfad schnitte die echo-Zeile ab).
- **Unlesbarer Zaehler** wird im rsyncd.log vermerkt (Sprungmarke `:IdleBad`).
- **TUI:** das Datum steht VOR der Quell-URL (`Quelle (schließt frühestens am
  TT.MM.JJJJ): rsync://...`), sonst schnitte eine lange URL es ab.
- **Schleife:** prueft das Flag zusaetzlich vor jedem (Neu-)Start von rsync.exe.
- **START** loescht neben `w2u-idle.txt` und dem Flag auch `w2u-idle.tmp`; die
  Frist wird per PowerShell (in START erlaubt) aus der Zeile `set "_IdleDays=N"`
  des Waechters gelesen, ohne Wert entfernt START den ganzen Marker
  (`-replace ' \[w2u-idle=d\]', ''`). Das START-Fenster nennt die Frist.
- **Helfer:** Schutzgitter verlangt `bin\rsync.exe` UND `rsyncd-loop.cmd`
  (fehlt eines: nichts loeschen); zusaetzlich `%SystemDrive%\Users` und
  `%SystemDrive%\Windows` gesperrt. Bleibt der Ordner, listet der Vermerk den
  Rest (`dir /b /a`).
- **Tests:** S1-S17, M2, M3, M11 in `tests/test_abschalten_static.sh`; M1 in
  `tests/test_abschalten_log.sh` (Filter aus dem Waechter ueber
  `tests/lib/waechter_filter.sh`); M4 in `tests/test_rsyncd_conf.sh`; M5-M9 in
  `tests/test_quelle_aus.sh` (M9 per rsync-Vorschalter, der nur die Modulliste
  scheitern laesst, in zwei Varianten); M10 in `tests/test_w2u.py`.
