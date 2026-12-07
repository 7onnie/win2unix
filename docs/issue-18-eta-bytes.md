# Issue #18 - Restzeit nach Bytes, Messchunks <= 1 GB

Stand: 2026-12-07, Basis main 0.4.0. Spec, noch nicht umgesetzt.

## 1. Problem (aus dem Issue)

Byte-Zerlegung (#17) ergab 95 Chunks zu ~18,5 GB. Ein Chunk brauchte ~21 min.
- REST zeigte lange "stockt", FORTSCHRITT 0/95: die Restzeit zaehlt fertige
  Chunks, und im 10-min-Fenster wurde keiner fertig.
- Auto-Messung (P=2/4/8 auf je 2P Chunks) lief auf 18-GB-Chunks stundenlang;
  der ganze Lauf blieb bei P=2 (16 h 14 min, ~40 MB/s).

## 2. Vom User entschieden (nicht neu verhandeln)

1. Restzeit nach BYTES: Rest = offene Bytes / gemessener Zuwachs. "stockt" nur,
   wenn ueber das Kurzfenster keine Bytes ankommen.
2. Zuwachs aus `du` auf das Ziel DIESES Auftrags (kb_dst / w2u_dst_kb), nicht df.
3. Messchunks der Auto-Messung auf ca. 1 GB begrenzen (Variable am Anfang),
   Rest wie bisher nach Bytes.
4. Gilt fuer `parallel` UND `neu-zuerst`. Ohne Groessen (kein Listing,
   Zeilen-Zerlegung) bleibt die heutige Chunk-Schaetzung als Rueckfall.

## 3. Entwurf in Kuerze

| Groesse | Quelle |
|---|---|
| Gesamtbytes `bytes_total` | Summe der Chunk-Bytetabelle der Phase (aus dem Vorlauf-Listing) |
| Offene Bytes `bytes_open` | Summe der Bytes aller Chunks OHNE Ergebniszeile (Tabelle gegen Ergebnisdatei) |
| Rate | Zuwachs der `du`-Samples (scheinbare Groesse) am Ziel, eigener Hintergrund-Takt |
| Restzeit `eta` | `bytes_open_kb / rate`, langsamere aus 60-min- und 10-min-Fenster |

### 3.1 Warum "Summe offener Chunks" und nicht "Gesamt minus du"

| | Summe offener Chunks | Gesamt minus du(Ziel) |
|---|---|---|
| Neustart (Bestand schon da) | richtig: uebersprungene Chunks werden fertig, Rest faellt | richtig |
| Fremddaten / ausgeschlossene Dateien am Ziel | unberuehrt | Rest zu klein, kann 0 werden |
| Blockgroesse / Verschnitt | unberuehrt (Bytes aus Listing) | verfaelscht ohne --apparent-size |
| Vorlauf neu-zuerst | eigene Tabelle, sauber | unbrauchbar (du enthaelt alles) |
| Fehler | ueberschaetzt um laufende Chunks, hoechstens P x groesster Chunk | - |

Entscheidung: Summe offener Chunks. Die Ueberschaetzung (bei P=2 und 18 GB
hoechstens 37 GB = ~15 min bei 40 MB/s, auf 16 h) wird hingenommen; sie zeigt
nach oben, nicht nach unten. Eine Feinkorrektur
`min(O, max(O - P*MaxChunk, Gesamt - du))` wurde erwogen und VERWORFEN
(Gemini-Konsens: Ueberkonstruktion, fragil bei Neustart, haengt wieder an du).

`du` liefert also nur die RATE, nie den Stand. Damit sind Neustart,
Fremddaten und Ausschluesse fuer den Stand irrelevant.

## 4. Konfiguration (neu, Kopf von pull.sh)

```bash
_ProbeChunkMax=1073741824  # Issue #18: Messchunks der Auto-Messung hoechstens 1 GiB
_EtaDuPause=300            # Sekunden Pause zwischen zwei du-Messungen (mindestens;
                           # dauert ein du laenger, wird die Pause so lang wie das du)
_EtaFlatKb=1024            # Zuwachs darunter gilt als "keine Bytes" (Stillstand)
```
`_EtaWindow=3600` und `_EtaWarmup=600` bleiben und gelten auch fuer Bytes.
Testhaken: `W2U_DU_PAUSE` ueberschreibt `_EtaDuPause` (wie `W2U_HEARTBEAT_SECS`).

## 5. Bytetabellen je Phase

Format: eine Zeile je Chunk, `<basename>\t<bytes>` (basename wie Spalte 1 der
Ergebnisdatei, z.B. `chunk.b000001` bzw. `chunk.aaaa`). Bytes mit `%.0f`
schreiben (mawk kappt `%d` bei 2^31).

| Phase | Tabelle | Ergebnisdatei |
|---|---|---|
| parallel | `$_TmpDir/chunks.bytes` | `$_TmpDir/results` |
| neu-zuerst | `$_TmpDir/newchunks.bytes` | `$_TmpDir/results.newfirst` |

Fehlt die Tabelle (Zeilen-Zerlegung, Listing gescheitert), gibt es keine
Byte-Schaetzung -> Rueckfall Chunk-ETA. Vor jeder Zerlegung die Tabelle mit
`rm -f` entfernen, und `w2u_chunk_bytes` loescht sie auch auf JEDEM rc-1-Pfad
(sonst fuehrte eine halb geschriebene Tabelle die Zeilen-Zerlegung in die Irre).

### 5.1 parallel: `w2u_chunk_bytes`
Das Pack-awk kennt `bytes[nC]` schon; im END zusaetzlich je geschriebenem Chunk
`printf "%s\t%.0f\n", basename, bytes[ord[j]]` nach `$_ChunkDir/../chunks.bytes`
(Pfad als `-v _BytesOut="$_TmpDir/chunks.bytes"`). Pakete ohne Listing-Eintrag
haben 0 Bytes - richtig so (unbekannt, der Sweep holt sie).

### 5.2 neu-zuerst: Groessen durchreichen
- `w2u_parse_newfiles STICHTAG [GROESSENDATEI]`: optionales 2. Argument. Ist es
  gesetzt, schreibt dasselbe awk zu JEDER ausgegebenen Zeile die Groesse
  (Spalte 2, Tausenderpunkte entfernt, `%.0f`) in GROESSENDATEI - gleiche
  Reihenfolge, ein Filter, keine zweite Kopie der Bedingung. Ohne 2. Argument
  Verhalten wie heute (bestehender Test bleibt).
- `w2u_chunk_sizes LISTE GROESSEN AUSGABE` (neu): w2u_chunk zerlegt per
  `split -l` in zusammenhaengende Scheiben, in Listenreihenfolge. Fuer jede
  Chunkdatei der Liste: Zeilen zaehlen (n), die naechsten n Groessen summieren,
  `basename\tsumme` schreiben. Stimmt die Gesamtzeilenzahl nicht mit der Zahl
  der Groessen ueberein -> AUSGABE loeschen, rc 1 (Rueckfall Chunk-ETA, Warnung
  ins Log). Kein Assoziativ-Array ueber alle Namen (Millionen Dateien = RAM).
- `w2u_newfirst`: nach `w2u_chunk` -> `w2u_chunk_sizes`; Status
  `bytes_total=<summe>` (oder leer bei rc 1).

### 5.3 Statusfeld bytes_total je Phasenwechsel
Ausdruecklich bei JEDEM Phasenwechsel setzen, sonst sickert der Wert des
Vorlaufs in eine parallele Phase mit Zeilen-Zerlegung:
- `phase=neu-zuerst` -> `bytes_total=` (leer), nach Zerlegung Summe.
- `phase=parallel` -> `bytes_total=<Summe chunks.bytes oder leer>`.
- Initialisierung (preflight): `bytes_total= bytes_open= rate_kbs= eta_basis=` dazu.

## 6. Messchunks <= 1 GiB (`w2u_chunk_bytes`, 2. awk)

- `_Probe` nicht mehr Literal 28: in bash berechnen,
  `Summe 2*P fuer P in 2 4 8 mit P <= _PMax` (PMax 8 -> 28, 4 -> 12, 1 -> 0),
  per `-v` uebergeben, ebenso `-v _Cap=$_ProbeChunkMax`.
- Das awk liest alle Pakete (sortiert absteigend) erst in Arrays (sz[i], nm[i]).
- **Fall T <= _Cap oder _Probe = 0:** Verhalten exakt wie heute (Messrunden aus
  der Mitte, wenn nC > 2*_Probe). Die bestehenden Ordnungs-Assertions in
  test_chunk_bytes.sh bleiben gueltig.
- **Fall T > _Cap:**
  1. Pool = Pakete mit 0 < sz <= _Cap (wegen der Sortierung ein Endstueck der
     Liste; 0-Byte-Pakete - leere Ordner, Symlinks, unbekannte - gehoeren nicht
     hinein, sonst entstehen beim Umlauf leere Messchunks ohne Messwert).
  2. Start = Byte-Median des Pools (erste Position, an der die kumulierte
     Poolsumme, von gross nach klein, die Haelfte erreicht). Begruendung: nach
     Bytegewicht mittelgross - nicht nur grosse Dateien (Gemini: Messung muss
     auch Dateizahl-Last sehen), nicht nur Kleinstdateien.
  3. Ab Start nach hinten, dann vom Poolanfang bis Start, packen: Chunk
     schliessen bei `cb + sz > _Cap` (vorher!) oder `cn >= _ByteChunkLines`.
     Ein Messchunk ist also nie > _Cap. Bis _Probe Messchunks oder Pool leer.
  4. Benutzte Pakete markieren; den Rest wie heute nach Bytes packen (bis T,
     groesste zuerst).
  5. Reihenfolge der Ausgabe: Messchunks zuerst (j = 1..K), dann Rest
     absteigend. w2u_autotune nimmt `head -n 2P` - also genau diese.
  6. K < _Probe (zu wenig kleine Pakete): Log
     `"nur K Messchunks <= 1024 MB - spaetere Messrunden laufen auf normalen Chunks"`.
     Einzelne Dateien > _Cap bleiben ganze Pakete im Rest (Datei ist unteilbar).
- Log-Zeile ergaenzen: `..., davon K Messchunks zu hoechstens 1024 MB`.
- Invarianten (Tests): jede Datei unter genau einem Paket; Messchunks + Rest =
  alle Pakete genau einmal; Summe chunks.bytes = Gesamt aus dem Listing.

## 7. du-Takt (neuer Hintergrundprozess)

### 7.1 `w2u_dst_kb_app` (neu)
Wie w2u_dst_kb (gleiches Ziel, `-H`, leer statt 0 bei Fehler, rc immer 0), aber
scheinbare Groesse. Schreibweise einmal je Prozess erkennen und in `_DuApp`
merken:
1. `du -skH --apparent-size DIR` (GNU, Debian 12) - Zahl? -> `_DuApp=--apparent-size`
2. sonst `du -skHA DIR` (BSD/macOS) - Zahl? -> `_DuApp=-A`
3. sonst `du -skH DIR`, `_DuApp=none` -> Basis "bloecke".
Setzt `_DuBasis=app|bloecke`. Ein `if` je Versuch, keine `cmd | grep -q`
(SIGPIPE unter pipefail, #20).
`_DuApp` nur bei ERFOLG merken (Zahl erhalten): der Takt startet vor dem
Preflight, beim ersten Lauf (`--anlegen`) gibt es das Ziel evtl. noch nicht -
beide Schreibweisen scheiterten dann, und `none` duerfte nicht fuer den ganzen
Lauf haengen bleiben. Ist das Ziel nicht da: leere Ausgabe, naechster Versuch
im naechsten Takt erkennt neu.
`nice -n 19` und (falls `command -v ionice`) `ionice -c3` stehen IN der
Funktion direkt vor dem `du`-Kommando (eine Shell-Funktion laesst sich nicht
mit nice umhuellen); auf macOS gibt es kein ionice -> nur nice.

`w2u_dst_kb` (Bloecke) bleibt unveraendert fuer w2u_autotune und die
Widerspruchspruefung im Bericht (dort zaehlen nur Differenzen).

### 7.2 `w2u_du_start` (neu, Aufruf direkt nach w2u_heartbeat_start)
```
( set +e
  while kill -0 $$ 2>/dev/null; do
      _T0=$(date +%s)
      w2u_dst_kb_app > "$_TmpDir/du.out" &      # Funktion im Hintergrund,
      echo $! > "$_TmpDir/du.pid"; wait $!       # damit cleanup sie beenden kann
      _Kb aus du.out lesen (erste Zeile, numerisch pruefen)
      _T1=$(date +%s)
      wenn _Kb Zahl und _T1 >= _T0:
          printf '%s %s %s\n' $(( (_T0+_T1)/2 )) "$_Kb" "$_DuBasis" >> "$_TmpDir/du.samples"
      _Pause = max(${W2U_DU_PAUSE:-$_EtaDuPause}, _T1-_T0)
      sleep _Pause
  done ) &
_DuPid=$!
```
- Zeitstempel = MITTE der Messung (du laeuft Minuten ueber einen wachsenden Baum).
- Eine Zeile je Messung, ein `printf >>` (kurze Zeile, atomar angehaengt).
- Pause adaptiv: dauert du 7 min, ruht der Takt 7 min -> hoechstens ~50 % Zeit
  mit du; dazu nice/ionice gegen I/O-Konkurrenz (Gemini-Konsens: du-Last ist
  das Hauptrisiko).
- Erste Messung sofort (heute erst nach 5 min).
- Der du-Takt schreibt NICHT in die Statusdatei; der Herzschlag bleibt
  einziger Hintergrund-Schreiber.
- `w2u_cleanup`: `_DuPid` und den Prozess aus `du.pid` beenden (kill, wait),
  VOR dem Herzschlag. Keine du-Waise (vgl. Memory "Waisen nach kill -9").
- Der Herzschlag verliert sein `_Tick % 10`-du: er blockiert nie mehr.

## 8. Herzschlag: Byte-Restzeit

### 8.1 `w2u_open_bytes TABELLE ERGEBNIS` (neu, rein)
awk: Ergebnisdatei Spalte 1 als Menge (doppelte Zeilen egal), dann Tabelle:
Summe ueber alle Chunks, Summe ueber Chunks ohne Ergebniszeile. Ausgabe
`"<gesamt> <offen>"` mit `%.0f`. Fehlende Ergebnisdatei = alles offen.
Fehlende/leere Tabelle -> leere Ausgabe.

### 8.2 `w2u_byte_eta SAMPLES JETZT OFFEN_KB` (neu, rein, ein awk)
Ausgabe eine Zeile `"<zustand> <eta> <rate_kbs> <basis>"`, Zustand ZUERST;
fehlende Werte als `-` (nie leeres Feld - sonst verschiebt `read` alle Felder).
Beispiel: `ok 1200 1000 bytes`, `warm - - bytes`, `none - - -`.
Ablauf:
1. Zeilen mit nicht-numerischem Zeitstempel/KB verwerfen.
2. Zuruecksetzen: faellt KB gegenueber dem Vorgaenger ODER faellt der
   Zeitstempel (Uhr springt) -> alles davor verwerfen (Stage-out benennt um,
   rsync raeumt Tempdateien ab, Neustart).
3. Samples aelter als `JETZT - _EtaWindow` verwerfen. Keins uebrig -> `none`.
4. `OFFEN_KB <= 0` -> `0 ok`.
5. Kurzfenster: j = juengstes Sample mit `t_last - t_j >= _EtaWarmup`. Gibt es
   keins -> `warm`. Ist `kb_last - kb_j < _EtaFlatKb` -> `flat`.
6. Stillstands-Schnitt: das Langfenster beginnt beim spaetesten Sample i, fuer
   das `kb_i - kb_(i-1) < _EtaFlatKb` gilt (sonst beim aeltesten). Grund: nach
   einem Neustart zieht die flache Ueberspring-Phase sonst eine Stunde lang die
   Rate nach unten. Spannt das Langfenster danach < _EtaWarmup -> `warm`.
7. `rate_lang = dKB/dt` (Langfenster), `rate_kurz = dKB/dt` (j..last);
   Rate = kleinere (= groessere Restzeit). `eta = OFFEN_KB / rate` als `%.0f`.
   `basis` = Basis des letzten Samples (`app` -> `bytes`, `bloecke` -> `bytes-bloecke`).

### 8.3 Entscheidung je Takt: `w2u_eta_pick PHASE JETZT DONE TABELLE ERGEBNIS SAMPLES`
Eigene, aufrufbare Funktion (die Herzschlag-Schleife ruft sie nur auf), damit
S4/S6/S9/S10 sie direkt pruefen koennen. Ergebnis in Variablen:
`_Eta`, `_EtaBasis`, `_BytesOpen`, `_RateKbs` (wie w2u_eta_sample: Rueckgabe
ueber Variablen, kein stdout).
Weiterhin jedes Mal `w2u_eta_sample` aufrufen (haelt _EtaT/_EtaD und liefert
den Chunk-Rueckfall; Funktionen w2u_eta/w2u_eta_sample bleiben UNVERAENDERT).

| Lage | eta | eta_basis |
|---|---|---|
| keine Tabelle / bytes_total leer oder 0 | Chunk-ETA wie heute | `chunks` |
| offen = 0 | 0 | `bytes` |
| `w2u_byte_eta` = ok | Wert | `bytes` / `bytes-bloecke` |
| `warm` | leer | `bytes` |
| `flat` und Chunks bewegen sich (s.u.) | leer | `prueft` |
| `flat` und Chunks stehen | `stockt` | `bytes` |
| `none` (kein frisches du-Sample) | Chunk-ETA | `chunks` |

"Chunks bewegen sich": `w2u_chunks_moved JETZT` - juengster Eintrag j in _EtaT
mit `JETZT - _EtaT[j] >= _EtaWarmup`; bewegt, wenn `Done > _EtaD[j]` oder kein
solcher Eintrag existiert (unbekannt -> nicht "stockt" behaupten).

Damit: Neustart -> vorhandene Chunks rauschen durch, Bytes flach, Zaehler
steigt -> "prueft"; danach wachsen Bytes -> 10 min `warm`, dann echte Zahl. Nie
dauerhaft "stockt", nie faelschlich 0 (0 nur bei offen = 0).

Herzschlag schreibt je Takt:
`chunks_done new_done eta eta_at eta_basis bytes_open rate_kbs`, und - wenn
das neueste Sample einen neuen Zeitstempel hat - `kb_dst=<kb> kb_dst_at=<t>`.
`kb_dst` ist damit scheinbare Groesse (Rueckfall Bloecke). Der Schreiber
`phase=done ... kb_dst=` in main nimmt ebenfalls `w2u_dst_kb_app`. Am Ende der
parallelen Phase faellt `kb_dst=$_ParKbAfter` aus dem w2u_status-Aufruf WEG
(`_ParKbAfter` sind Bloecke fuer den Bericht; ein zweites, scheinbares du im
Hauptablauf kostete auf Millionen Dateien Minuten - der du-Takt liefert den
Wert ohnehin).

Phase -> Tabelle/Ergebnis: `parallel` -> chunks.bytes/results,
`neu-zuerst` -> newchunks.bytes/results.newfirst; andere Phasen: eta leer,
eta_basis leer (wie heute).

## 9. TUI (linux/w2u)

- `job_state`: liest `eta_basis`, `bytes_total`, `bytes_open`.
- REST-Spalte (13 Zeichen):
  - `bytes`/`bytes-bloecke`/leer (alter pull.sh): `fmt_eta(eta)` wie heute
  - `chunks`: `"~" + fmt_eta(eta)` (grob, Chunks ungleich gross)
  - `prueft`: `"prüft"`
  - `stockt` unveraendert; Praefix `"neu "` im Vorlauf bleibt
    (`"neu ~00:02:00"` = 13 Zeichen, passt).
- FORTSCHRITT: wenn bytes_total > 0 und bytes_open Zahl:
  `f"{done}/{total} {pct}%"`, pct = `int((total-open)*100/total)`; im Vorlauf
  `"neu 4/10 (250k) 37%"`. Sonst wie heute.
- Docstring von fmt_eta bereinigen (heute zwei Docstrings hintereinander).

## 10. Tests (TDD: erst rot, dann gruen)

### tests/test_status.sh (Einheit, W2U_LIB_ONLY)
`_EtaWindow=3600 _EtaWarmup=600 _EtaFlatKb=1024`. Samples als Datei "t kb app".

| # | Eingabe | Erwartet |
|---|---|---|
| S1 | 0:0, 300:300000, 600:600000; JETZT 600; offen 1200000 KB | `ok 1200 1000 bytes` |
| S2 | 0:0, 300:300000; JETZT 300 | Zustand `warm`, eta leer |
| S3 | 0:0, 300:0, 600:0; JETZT 600 | `flat` |
| S4 (Abnahme #18) | Tabelle 3 x 1073741824, Ergebnis leer; Samples 0:0, 300:153600, 600:307200; `w2u_eta_pick parallel 600 0 ...` | open_bytes `3221225472 3221225472`; `_Eta=6144`, `_EtaBasis=bytes` (0 fertige Chunks, Bytes wachsen) |
| S5 langsamere gilt | 0:0, 300:600000, 600:1200000, 900:1260000, 1200:1320000; JETZT 1200; offen 120000 | Rate 200 (lang 1100, kurz 200), eta `600` |
| S6 Neustart | 0..900 je 300 s kb konstant 5000000; Chunk-Zaehler 0 -> 50 | eta leer, eta_basis `prueft` |
| S7 nach Neustart | wie S6, dann 1200:5300000 | `warm` (Schnitt bei 900, Spanne 300); bei 1500:5600000 -> Rate 1000, eta = offen/1000, nicht stockt, nicht 0 |
| S8 KB faellt | 0:1000000, 300:1300000, 600:900000; JETZT 600 | Fenster ab 600 -> `warm` |
| S9 veraltet | letztes Sample t=0, JETZT 4000 | `none` -> eta_basis `chunks` |
| S10 alles fertig | Tabelle a:100; Ergebnis a; Samples flach | eta `0`, basis `bytes` |
| S11 grosse Zahlen | Tabelle 3 x 1000000000000, Ergebnis enthaelt 1 | `3000000000000 2000000000000` |
| S12 Ergebnis doppelt/fremd | Tabelle a:100 b:200 c:300; Ergebnis b, b, x | `600 400` |
| S13 Basis Bloecke | wie S1, Spalte 3 `bloecke` | basis `bytes-bloecke` |
| S14 du scheinbar | 100 Dateien a 10 Byte | `w2u_dst_kb_app` < `w2u_dst_kb`; `_DuBasis=app` (macOS: `-A`, Debian: `--apparent-size`) |
| S15 Bestand | alle bisherigen w2u_eta/w2u_eta_sample-Assertions | unveraendert gruen |

Integration (Daemon, `--neu-zuerst 3650 --status-file`, `W2U_HEARTBEAT_SECS=1`,
`W2U_DU_PAUSE=1`, Quelle gross genug fuer einige Sekunden Laufzeit, z.B.
Bandbreite mit `--bwlimit` im Test-Daemon begrenzen oder genug Daten):
nach PASS `bytes_total` > 0; `kb_dst_at` ist ein Zeitstempel (schreibt NUR der
Herzschlag aus dem du-Takt - `kb_dst` allein beweist nichts, main setzt es am
Ende ohnehin); `eta_basis` hat waehrend des Laufs einen Wert aus
{bytes, bytes-bloecke, prueft, chunks} (W2U_STATUS_TRACE um eta_basis
erweitern oder Status mitten im Lauf lesen). Keine Waise: nach Exit kein
Prozess, dessen argv das ZIELverzeichnis des Tests enthaelt (du traegt das
Ziel im argv, nicht den TMP-Pfad) - per `ps -A -o args=` in eine Datei, dann
`grep -c` auf die Datei, kein `| grep -q`.

### tests/test_chunk_bytes.sh
| # | Eingabe | Erwartet |
|---|---|---|
| C1 | bestehender Fall (T <= 1 GiB) | alle heutigen Assertions gruen; `chunks.bytes` hat eine Zeile je Chunk, Summe = Listing-Gesamt |
| C2 | Listing: 100 Dateien a 4 GiB in `Gross/gNNN`, 600 Ordner `klein/kNNN` mit je einer 64-MiB-Datei; _PMax=8 | T = Gesamt/128 > 1 GiB; erste 28 Chunks je <= 1073741824 Bytes und > 0; ab Chunk 29 Rest; jedes Paket genau einmal; Summe chunks.bytes = 437,5 GiB = 469762048000; jeder Messchunk genau 16 Pakete = 1073741824 Bytes |
| C3 | wie C2, nur 100 kleine Ordner | K = 7 Messchunks (6 x 16 Pakete = 1 GiB, 1 x 4 Pakete = 256 MiB), Log "nur 7 Messchunks" |
| C4 | wie C2, _PMax=4 | 12 Messchunks |
| C5 | 4-GiB-Datei | bleibt ganzes Paket, landet nie in einem Messchunk |
| C6 Mutation | `_Cap` im awk ignorieren | C2 rot |

### tests/test_newfirst.sh
| # | Eingabe | Erwartet |
|---|---|---|
| N1 | `w2u_parse_newfiles CUT sizes` auf Listing mit 1.234.567 / 10 / 2.048 | Namen wie heute, sizes = `1234567 10 2048` |
| N2 | bestehender Aufruf ohne 2. Argument | unveraendert |
| N3 | `w2u_chunk_sizes` Liste aus 2 Chunks (2 und 1 Zeilen) | `chunk.aaaa 1234577`, `chunk.aaab 2048` |
| N4 | Groessendatei eine Zeile zu kurz | rc 1, keine Ausgabedatei |
| N5 | Lauf mit --neu-zuerst | Status-Trace: bytes_total im Vorlauf gesetzt und bei phase=parallel neu gesetzt |

### tests/test_w2u.py
| # | Status | Erwartet |
|---|---|---|
| W1 | parallel, eta 7200, eta_basis bytes | REST `00:02:00` |
| W2 | eta_basis chunks | `~00:02:00` |
| W3 | eta_basis prueft, eta leer | `prüft` |
| W4 | neu-zuerst, chunks | `neu ~00:02:00` |
| W5 | kein eta_basis (alter pull.sh) | wie heute `00:02:00` |
| W6 | chunks_total 95, done 0, bytes_total 100, bytes_open 63 | progress `0/95 37%` |
| W7 | bytes_total leer | progress `0/95` |
| W8 | render_rows | REST-Zelle `neu ~00:02:00` passt in 13 Zeichen |

## 11. Statusfelder (neu/geaendert)

| Feld | Schreiber | Inhalt |
|---|---|---|
| `bytes_total` | main bei Phasenwechsel | Bytes der Phase aus Listing, leer = unbekannt |
| `bytes_open` | Herzschlag | Bytes der Chunks ohne Ergebniszeile |
| `rate_kbs` | Herzschlag | gemessene Rate (KB/s, langsamere Fensterrate) |
| `eta_basis` | Herzschlag | `bytes`, `bytes-bloecke`, `chunks`, `prueft`, leer |
| `kb_dst` | Herzschlag (aus du-Takt), main am Ende | jetzt scheinbare Groesse (Rueckfall Bloecke) |
| `kb_dst_at` | Herzschlag | Mitte der du-Messung |
| `eta`, `eta_at` | wie heute | |

## 12. Bekannte Grenzen / offene Punkte (nicht Teil dieser Umsetzung)

1. **Messrunden nach Neustart:** die Messchunks liegen dann schon am Ziel, jede
   Runde ist "nicht verwertbar" (<1 MB), P faellt auf den Vorgabewert 2. Vorher
   schon so, mit 1-GB-Chunks nur schneller erkannt. Issue-Kandidat: Messchunks
   aus Paketen waehlen, die am Ziel fehlen, oder gemessenes P im Jobordner
   merken.
2. Mit `--checksum` vergleicht rsync vorhandene Dateien lange ohne Byte-Zuwachs
   -> bis zu einer Chunkdauer `prueft`/`stockt`, je nachdem ob Chunks fertig werden.
3. Die Restzeit ueberschaetzt um die laufenden Chunks (<= P x groesster Chunk).
4. Rate in Bloecken (wenn du keine scheinbare Groesse kann) ist bei winzigen
   Dateien zu optimistisch -> eta_basis `bytes-bloecke` macht es sichtbar.
5. Pessimistischer Start der parallelen Phase: Byte-Zerlegung gibt es nur nach
   dem Vorlauf neu-zuerst; dessen Dateien stecken auch in den Chunks der
   Hauptphase und zaehlen dort erst als offen, bis ihr Chunk fertig ist. Der
   Fehler schrumpft mit jedem fertigen Chunk.
6. Sehr langsames du: dauert ein du-Durchgang laenger als ~_EtaWindow/2, liegen
   kaum zwei Samples im Fenster - Zustand bleibt `warm` bzw. `none`; bei `none`
   greift die Chunk-ETA (`eta_basis=chunks`). Last ist nie hoeher als heute:
   der heutige Takt ist schon 300 s plus du-Dauer.

## 13. Gemini-Review (gemini_consensus, 2 Aufrufe, je 2 von 3 Varianten - Variante 1 jeweils HTTP 503)

Konsens (in allen gueltigen Varianten):
- Offene Bytes = Summe offener Chunks, NICHT Gesamt minus du -> uebernommen.
- Feinkorrektur weglassen (Ueberkonstruktion, fragil) -> verworfen.
- du ist das I/O-Risiko (Metadaten-Walk, Cache-Verdraengung) -> nice/ionice,
  adaptive Pause >= du-Dauer, erste Messung sofort, sonst selten.
- Messchunks: Durchsatz grosser Dateien allein ist nicht repraesentativ
  (Dateizahl/IOPS) -> Auswahl ab Byte-Median des Pools statt "groesste <= 1 GiB".

Nicht uebernommen (gegen User-Entscheidung oder Ausreisser):
- "du ganz streichen, Rate aus fertigen Chunk-Bytes": genau das ist das
  Ausgangsproblem (18-GB-Chunks, 21 min ohne Messpunkt); User hat du entschieden.
- "Chunks generell auf 1-2 GB": aendert #17 und die Zielgroesse; nicht Auftrag.
- "Messchunks 128 MiB": User-Vorgabe ~1 GB (Variable, anpassbar).
- "Messung zeitlich begrenzen / bei Neustart ueberspringen": als offener Punkt 1.
- "TZ-Differenzen", "Incremental Recursion": betrifft diese Aenderung nicht.
- Uhrsprung (NTP) -> als Reset-Regel in 8.2 Schritt 2 aufgenommen.
