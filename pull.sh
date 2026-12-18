#!/usr/bin/env bash
#
# win2unix / pull.sh - holt EINEN Ordner von einem Windows-rsync-Daemon.
#
# Aufruf:
#   curl -fsSL -o /tmp/pull.sh https://raw.githubusercontent.com/7onnie/win2unix/main/pull.sh
#   bash /tmp/pull.sh rsync://<WIN-IP>/e/Archiv /opt/data/files/
#
# NICHT "curl | bash" verwenden: dabei ist stdin der Skript-Stream, und die
# Datei-Listen wuerden den restlichen Skriptcode lesen. Auch NICHT
# 'bash -c "$(curl ...)"': diese Datei ist groesser als die 128 KB, die Linux
# einem einzelnen Argument erlaubt (MAX_ARG_STRLEN) - "Argumentliste zu lang".
#
# ---------------------------------------------------------------------------
# WAS WO STEHT. Eine Datei ohne "source"-Abhaengigkeiten (sie wird per curl
# geholt und muss allein lauffaehig sein), deshalb hier der Wegweiser. Die
# Reihenfolge ist die des Ablaufs, nicht die Wichtigkeit.
#
#   Melden       w2u_log / w2u_warn / w2u_die   alles nach stderr, die
#                                               Berichtsausgabe bleibt stdout
#                w2u_usage                      Aufrufhilfe
#   Lesen        w2u_parse_listing              rsync-Listing -> "TYP<TAB>NAME"
#                w2u_find_rsync                 brauchbares rsync suchen
#                w2u_remote_list                GENAU eine Ebene auflisten
#   Zerlegen     w2u_decompose                  Quellbaum -> Arbeitspakete
#                w2u_chunk                      Arbeitspakete -> Chunkdateien
#   Uebertragen  w2u_run_chunk                  EIN Chunk, mit Retry (Worker)
#                w2u_run_list                   Chunkliste parallel via xargs
#                w2u_dst_kb                     belegte KB am Ziel (Messwert)
#                w2u_result_lines               Zeilenmarke der Ergebnisdatei
#                w2u_autotune                   Parallelitaet MESSEN (Spec 5.4)
#                w2u_run_all                    Messung plus Restliste
#   Beweisen     w2u_sweep                      ein einstroemiger Vollpass
#                w2u_verify                     Trockenlauf, Erwartung: leer
#                w2u_count_remote               Dateizahl in der Quelle
#                w2u_count_local                Dateizahl am Ziel
#                w2u_name_diff                  Namensvergleich bei Differenz
#                w2u_report                     PASS/FAIL - das ganze Urteil
#   Quelle aus   w2u_parse_idle / w2u_close_date  Selbstabschaltung der Windows-
#                w2u_src_idle_probe               Quelle (Issue #24), nur Anzeige
#   Steuern      w2u_take_arg                   Optionswert sicher holen
#                w2u_einstroemig                Umschalten auf EINEN Strom
#                w2u_parse_args                 CLI, Zielpfad-Semantik, Verbote
#                w2u_abs_path                   Pfad aufloesen, ohne anzulegen
#                w2u_preflight                  alles, was den Lauf unmoeglich
#                                               macht, VOR der ersten Stunde
#                w2u_verify_step                Verify fahren, Ausgang merken
#                w2u_report_step                Bericht drucken UND ablegen
#                w2u_cleanup / w2u_on_signal    EXIT- und Signal-Behandlung
#                main                           der Ablauf, und nur er
# ---------------------------------------------------------------------------

W2U_VERSION="0.4.4"

# ---------- Konfiguration (Zero-Touch: alles hier, keine Rueckfragen) ----------
_JobCnt=0              # 0 = Auto-Messung (Spec 5.4)
_PMax=8                # hoechste Parallelitaet, die die Messung probiert - und
                       # der Massstab fuer Zerlegungsschwelle und Chunkgroesse
                       # (Spec 5.3). "--jobs N" hebt diesen Wert an, wenn N
                       # groesser ist; siehe w2u_parse_args.
_JobsMax=64            # Obergrenze fuer --jobs. Ohne sie waere "--jobs 10000"
                       # gueltig und startete 10000 rsync-Prozesse gegen EINE
                       # alte Windows-Kiste - das ist kein Tuning mehr, das ist
                       # ein Tippfehler mit Folgen. 64 liegt weit oberhalb
                       # jedes gemessenen Optimums (die Messung eskaliert bis 8)
                       # und weit unterhalb dessen, was eine Quelle mit
                       # drehender Platte noch bedienen kann.
_MaxRetry=3
_RetryPause=5          # Sekunden, waechst linear mit dem Versuch
_RsyncTimeout=300      # Sekunden ohne I/O, ab da bricht rsync selbst ab statt zu
                       # haengen (Review Task 6) - sonst wird aus einem Retry ein
                       # Haenger, der die Schleife nie zum naechsten Versuch kommen laesst
_ChunkMax=100          # Obergrenze Eintraege je Chunk (Spec 5.5)
_ProbeMinSecs=5        # Probe-Runden unter dieser Dauer sind KEIN Messwert (Task 7).
                       # "date +%s" hat Sekundenaufloesung: bei einer 2-s-Runde
                       # sind das bis zu 50 Prozent Fehler, die 15-Prozent-Schwelle
                       # unten waere damit nicht aufloesbar. Bei 5 s bleiben ~20
                       # Prozent - immer noch grob, deshalb gilt: lieber gar keine
                       # Aussage als eine falsche.
_ProbeMinKb=1024       # ... ebenso Runden, die weniger als so viel ans Ziel bringen.
                       # Eine Runde ueber bereits vorhandene Daten uebertraegt null
                       # Bytes; ein Durchsatz daraus waere reines Rauschen.
_ThresholdFactor=4     # SCHWELLE = _ThresholdFactor * _PMax (Spec 5.3)
_ByteChunkFactor=16    # Byte-Zerlegung (#17): Zielgroesse = Gesamt / (Faktor * _PMax)
_ByteChunkMin=104857600  # ... aber mindestens 100 MB je Chunk
_ByteChunkLines=5000   # ... und hoechstens so viele Eintraege je Chunk
_ProbeChunkMax=1073741824  # Issue #18: Messchunks der Auto-Messung hoechstens 1 GiB -
                       # auf 18-GB-Chunks dauerte die Messung Stunden
_EtaDuPause=300        # Issue #18: Sekunden Pause zwischen zwei du-Messungen fuer die
                       # Restzeit (mindestens; dauert ein du laenger, ruht der Takt
                       # so lange wie das du). Test: W2U_DU_PAUSE
_EtaFlatKb=1024        # Zuwachs darunter gilt als "keine Bytes" (Stillstand)
_EtaCutPct=5           # Langfenster: ein du-Schritt unter so viel Prozent der
                       # Kurzfenster-Rate gilt als Stillstand und schneidet (ein
                       # Rinnsal nach einem Neustart ist kein Transfer)
_EtaSkipDiv=10         # Neustart erkennen: waechst das Ziel um weniger als 1/n der
                       # Bytes der im Kurzfenster fertigen Chunks, ueberspringt
                       # rsync Vorhandenes ("prueft"), statt zu kopieren
_MaxItems=200000       # Notbremse gegen explodierende Ebenen
_RsyncBin=""           # leer = automatisch suchen
_LogDir=""             # leer = unter dem Zielverzeichnis anlegen
_ExcludeFrom=""
_DoVerify=1
_VerifyOnly=0
_DryRun=0
_DoChecksum=0
# Issue #22: Klemmgrenzen von Linux-Dateisystemen (Sekunden seit 1970). Ein
# Quelldatum ausserhalb des Ziel-Bereichs (1899, 7600) landet am Ziel GENAU auf
# einer dieser Zahlen - der Verify meldet dann bei jedem Lauf ">f..t".
#   -2147483648  Untergrenze ext4/ext3/XFS (1901-12-13 20:45:52 UTC), gemessen .104
#   15032385535  Obergrenze ext4 mit 256-Byte-Inodes (2446-05-10 22:38:55 UTC), gemessen .104
#    2147483647  Obergrenze ext4 mit 128-Byte-Inodes und XFS ohne bigtime (2038)
# Belegt im Kernel (torvalds/linux, 2026-12): fs/ext4/ext4.h
# EXT4_EXTRA_TIMESTAMP_MAX = (1<<34)-1+S32_MIN = 15032385535,
# EXT4_NON_EXTRA_TIMESTAMP_MAX = S32_MAX, EXT4_TIMESTAMP_MIN = S32_MIN (gesetzt
# als s_time_max/s_time_min in fs/ext4/super.c); fs/xfs/libxfs/xfs_format.h
# XFS_LEGACY_TIME_MIN/MAX = S32_MIN/S32_MAX (fs/xfs/xfs_super.c ohne bigtime).
# Bewusst NICHT: 0 (klemmt kein ext4/xfs/btrfs) und die bigtime-Obergrenze von
# XFS (Angaben widerspruechlich). Ein fehlender Wert kostet ein falsches FAIL,
# ein falscher nichts ohne die Pruefsumme - aber nur geprueftes steht hier.
_KlemmGrenzen="-2147483648 15032385535 2147483647"
_KlemmMax=1000         # mehr Kandidaten als das: kein Pruefsummenlauf, FAIL

# ---------- Laufzeit-Zustand ----------
_SrcUrl=""
_DstDir=""
_DstRoot=""
_TgtName=""           # --name: Zielname statt des Quellnamens (<ziel>/NAME)
_MkDst=0              # --anlegen: fehlendes Zielverzeichnis samt Eltern anlegen
# ---- Modulwurzel, Praefix und die Pfade der PARALLELEN Phase ----------------
# GEMESSEN (Controller-Nachmessung, Task 9): "--files-from" funktioniert gegen
# einen rsync-Daemon AUSSCHLIESSLICH, wenn die Quelle die MODULWURZEL ist. Mit
# einem Unterpfad - also dem dokumentierten Hauptfall rsync://IP/e/Archiv -
# meldet der Sender "file has vanished" und uebertraegt NICHTS; openrsync
# liefert dabei rc 0, der Ausfall waere also lautlos gewesen (rsync 3.5.0 als
# Client: rc 24). Ein Elternpfad genuegt nicht, nur die Wurzel selbst.
# Deshalb laeuft die parallele Phase ueber eigene Pfade:
#   _ParSrc = Modulwurzel, Chunk-Eintraege tragen _SrcPrefix davor,
#   _ParDst  so, dass "_ParDst/<_SrcPrefix>" wieder _DstRoot ergibt.
# Sweep und Verify benutzen weiter _SrcUrl/_DstRoot - sie kommen ohne
# --files-from aus und sind von der Falle nicht betroffen (nachgemessen).
_SrcRoot=""           # rsync://host[:port]/modul  (ohne Schraegstrich am Ende)
_SrcPrefix=""         # modul-relativer Pfad, leer wenn die Quelle die Wurzel ist
_ParSrc=""            # Quelle der Worker = _SrcRoot
_ParDst=""            # Ziel der Worker; leer, wenn nicht parallel uebertragen wird
# Zwischenordner (Issue #7). Endet das Ziel NICHT auf dem modul-relativen
# Praefix, wird <ziel>/NAME nur fuer die parallele Phase nach
# _StageLeaf = _StageDir/<praefix> umbenannt; die Worker schreiben dann mit
# _ParDst = _StageDir, und "_ParDst/<praefix>" ist wieder genau der Bestand.
# Danach wird zurueckbenannt - Sweep, Verify und Bericht sehen nur <ziel>/NAME.
# _StageDir liegt NEBEN <ziel>/NAME, also im selben Verzeichnis und damit auf
# derselben Platte: das Umbenennen ist ein rename(2), kein Kopieren.
_Stage=0              # 1 = Zwischenordner wird benutzt
_StageDir=""          # <ziel>/.w2u-stage-NAME
_StageLeaf=""         # _StageDir/<praefix> - hier liegt der Bestand waehrend der Phase
_StageLock=""         # _StageDir.lock - Sperre gegen zwei Laeufe auf dasselbe Ziel
_StageLockOwned=0     # 1 = dieser Lauf haelt die Sperre (nur dann wird sie freigegeben)
_StageLink=""         # relativer Linkinhalt <ziel>/NAME -> .w2u-stage-NAME/<praefix>
_WorkRoot=""          # wo der Bestand GERADE liegt, wenn nicht unter _DstRoot
# Zusatz-Argumente aus dem ersten Ernstfall (w2u_rsync_extra). Skalare statt
# Array, weil die Worker sie per export ueber xargs erben.
_XChmod=""            # --chmod=Du+rwx,Dg+rx,Fu+rw,Fg+r an Worker und Sweep
_XProto=""            # --protocol=30 an JEDEN Aufruf gegen den Daemon (GNU >= 31)
_RsyncExtra=( )       # beides zusammen, fuer Tests und Logzeile
# Statusdatei (Issue #9): key=value, atomar ersetzt; die TUI liest sie.
_StatusFile=""        # leer = keine Statusdatei
_StatusReady=0        # 1, sobald sie angelegt ist (w2u_die schreibt erst dann)
_Parsing=0            # 1 waehrend w2u_parse_args -> w2u_die endet mit Exit 3
_HbPid=""             # Hintergrund-Herzschlag, der Fortschritt nachtraegt
_DuPid=""             # Hintergrund-du-Takt fuer die Byte-Restzeit (Issue #18)
_SrcIdleDays=""       # Issue #24: Frist der Windows-Quelle in Tagen ([w2u-idle=Nd])
_SrcSeen=""           # Issue #24: Epoch der letzten erfolgreichen Modulliste
_DuApp=""             # du-Schreibweise fuer scheinbare Groesse: --apparent-size,
                      # -A oder none; leer = noch nicht erkannt
_DuBasis=""           # app (scheinbare Groesse) oder bloecke (Rueckfall)
# --chown U:G (Issue #12): Besitzer schon beim Schreiben, nach PASS chown -R.
_Chown=""             # wie angegeben, z.B. tomedo:tomedo
_ChownIds=""          # numerisch aufgeloest, uid:gid (pull.sh nutzt --numeric-ids)
_XChown=""            # --chown=uid:gid an Worker und Sweep
_NewDays=0            # --neu-zuerst TAGE; 0 = aus
_ParMode="parallel"   # Vorgabe bewusst "parallel": w2u_report wertet eine
                      # FEHLENDE Chunkliste nur im einstroemigen Lauf als
                      # zulaessig. Die strenge Vorgabe heisst also, dass ein
                      # Aufrufer, der w2u_parse_args nie durchlaufen hat
                      # (gesourcte Tests, kuenftige Aufrufer), eine verlorene
                      # Chunkliste weiterhin als FAIL sieht. Die umgekehrte
                      # Vorgabe wuerde jeden verlorenen Massstab entschuldigen.
                      # "parallel" oder "einstroemig". Einstroemig heisst: die
                      # Kuerzung _DstRoot minus Praefix geht nicht auf, es gibt
                      # also kein Ziel, in das die modul-relativen Eintraege
                      # passen. Dann uebertraegt der Sweep allein - korrekt und
                      # verifiziert, nur langsamer. Der Anwender MUSS das
                      # erfahren: Geschwindigkeit ist der Grund fuer dieses
                      # Werkzeug, und ein stiller Rueckfall waere derselbe
                      # Fehler wie der lautlose Ausfall oben.
_TmpDir=""
_ResultFile=""
_ChunkListFile=""     # von w2u_chunk gesetzt; der Abschlussbericht gleicht die
                      # Ergebniszeilen gegen GENAU diese Liste ab. Leer heisst
                      # "es wurde nie zerlegt" (Verify-Only) - und NICHT
                      # "null Chunks erwartet": mit Ergebniszeilen aber ohne
                      # Liste meldet w2u_report FAIL, weil dann unbekannt ist,
                      # wieviele es haetten sein muessen.
_StartTs=0
# Belegte KB am Ziel unmittelbar VOR und NACH der parallelen Phase. Leer heisst
# "nicht gemessen" (kein paralleler Lauf) oder "nicht ermittelbar" (du lieferte
# keine Zahl) - beides ist KEIN Messwert und fuehrt zu keinem Urteil. Wozu:
# siehe die Widerspruchspruefung in w2u_report.
_ParKbBefore=""
_ParKbAfter=""
_LogDirOwned=0        # 1 = das Logverzeichnis stammt aus unserem mktemp und
                      # darf am Ende geloescht werden. Ein per --log-dir
                      # angegebenes Verzeichnis gehoert dem Anwender und wird
                      # NIE angefasst - "rm -rf" auf einen fremden Pfad waere
                      # der einzige Weg, wie dieses Werkzeug Daten zerstoert.
_VerifyExcN=0         # Issue #22: gepruefte Ausnahmen des letzten Verify
_VerifyExcD=0         # Issue #23: davon Verzeichnisse (in _VerifyExcN NICHT enthalten)
_VerifyState=""       # "", "sauber" oder "befunde". Von main() nach dem
                      # Vergleichslauf gesetzt, vom Abschlussbericht gelesen
                      # Befunde im Verify muessen im BERICHT landen, nicht
                      # nur im Exit-Code.
_AbsPath=""           # Rueckgabekanal von w2u_abs_path, siehe dort
_ArgVal=""            # Rueckgabekanal von w2u_take_arg - eine Variable statt
                      # einer Kommandosubstitution, siehe dort.

w2u_log()  { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
w2u_warn() { printf '[%s] WARNUNG: %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
# Exit 3 = Einrichtungsfehler (Abbruch waehrend w2u_parse_args): ein Neuversuch
# aendert daran nichts, der Dienst (w2u run / systemd) startet dann NICHT neu.
# Alles andere ist Exit 1 - voruebergehend, ein Neuversuch setzt fort.
w2u_die()  {
    printf '[%s] ABBRUCH: %s\n' "$(date '+%H:%M:%S')" "$*" >&2
    if [ -n "${_StatusFile:-}" ] && [ "${_StatusReady:-0}" -eq 1 ]; then
        w2u_status "message=ABBRUCH: $*"
    fi
    if [ "${_Parsing:-0}" -eq 1 ]; then
        exit 3
    fi
    exit 1
}

# Fehler, die ein Mensch beheben muss: Exit 3, damit systemd nicht alle zwei
# Minuten neu startet (RestartPreventExitStatus=3, w2u zeigt "Einrichtungsfehler").
w2u_die_setup() {
    _Parsing=1
    w2u_die "$@"
}

w2u_usage() {
    cat >&2 <<'EOF'
Aufruf: pull.sh [Optionen] rsync://<WIN-IP>/<modul>/<pfad> <zielverzeichnis>

  Quelle OHNE abschliessenden Slash  -> legt <zielverzeichnis>/<ordnername> an,
                                        parallel, egal wie tief die Quelle liegt
  Quelle MIT abschliessendem Slash   -> schreibt den Inhalt direkt ins Ziel
                                        (einstroemig)

Optionen:
  --jobs N            feste Parallelitaet (1-64), ueberspringt die Auto-Messung
  --exclude-from DATEI Ausschlussmuster; bei Quellen mit Unterpfad OHNE
                      fuehrenden Schraegstrich (sonst Abbruch, siehe Meldung)
  --log-dir PFAD      Logverzeichnis; darf NICHT unter dem Ziel liegen
  --rsync PFAD        bestimmtes rsync benutzen statt selbst zu suchen
  --verify-only       nur pruefen, nichts uebertragen
  --no-verify         Verifikation ueberspringen (nicht empfohlen)
  --checksum          Verifikation zusaetzlich mit Pruefsummen (langsam)
  --dry-run           nur zeigen, was passieren wuerde
  --chown U:G         Besitzer beim Schreiben, nach PASS chown -R (nur root, GNU rsync)
  --neu-zuerst TAGE   Dateien der letzten TAGE Tage zuerst (0 = aus)
  --name NAME         Ziel <zielverzeichnis>/NAME statt <ordnername> (Inhalt der
                      Quelle in einen anders benannten Ordner, weiter parallel)
  --anlegen           fehlendes Zielverzeichnis samt Eltern anlegen
  --status-file PFAD  Phase/Fortschritt/Urteil als key=value
  Exit: 0 PASS, 1 FAIL oder Abbruch (erneut versuchen), 3 Einrichtungsfehler
  --version
EOF
}

# Liest ein rsync-Listing von stdin, schreibt "TYP<TAB>NAME".
# Format ist immer: perms size YYYY/MM/DD HH:MM:SS name
# --out-format wird von openrsync im Listing-Modus ignoriert (Spec 2.2), deshalb
# wird geparst statt formatiert. Der Name ist ALLES nach dem Zeitstempel, sonst
# gehen Leerzeichen verloren. Keine Intervall-Quantoren: BSD-awk kann sie nicht.
#
# ANNAHME, an der dieser Parser haengt: das Listing enthaelt KEINE Pfeilform
# "link -> ziel". Nachgemessen an openrsync UND GNU rsync 3.5.0 gegen einen
# echten Daemon: "--list-only" (mit -d wie in w2u_remote_list, mit -r wie in
# w2u_count_remote) gibt Symlinks als gewoehnliche Zeile mit Typ "l" aus, ohne
# Pfeil. WAS SIE BRICHT: ein "-l" in der Listing-Kommandozeile - DANN erscheint
# die Pfeilform, und "alles nach dem Zeitstempel" waere der Name PLUS " -> "
# PLUS Ziel. Aus einem Symlink wuerde ein Arbeitspaket mit einem Pfad, den es
# nicht gibt. Die Listing-Aufrufe bekommen deshalb nie ein "-l"; wer eines
# ergaenzt, muss hier die Pfeilform abschneiden.
w2u_parse_listing() {
    awk '
    {
        sub(/\r$/, "")
        if (match($0, / [0-9][0-9][0-9][0-9]\/[0-9][0-9]\/[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9] /) == 0) next
        _Name = substr($0, RSTART + RLENGTH)
        if (_Name == "." || _Name == "") next
        if (substr($0, 1, 1) == "d") {
            printf "d\t%s\n", _Name
        } else {
            printf "f\t%s\n", _Name
        }
    }'
}

# Sucht ein brauchbares rsync. Auf den Ziel-Macs ist das Apple-openrsync
# (Protokoll 29) - das reicht als CLIENT vollstaendig aus (Spec 2.2).
# Schreibt key=value-Paare in die Statusdatei. Vorhandene Schluessel werden
# ersetzt, "updated" immer neu gesetzt. Atomar: erst eine Zwischendatei im
# selben Verzeichnis, dann mv - die TUI liest nie eine halbe Datei.
# Zeilenumbrueche in Werten werden zu Leerzeichen (eine Zeile = ein Schluessel).
# Testhaken: W2U_STATUS_TRACE bekommt jeden Phasenwechsel angehaengt, die
# Datei "$W2U_STATUS_TRACE.kv" zusaetzlich phase, bytes_total, bytes_open,
# eta_basis und kb_dst_at als key=value (Issue #18) - in der Reihenfolge des Schreibens.
w2u_status() {
    [ -n "$_StatusFile" ] || return 0
    local _Tmp _Pair _Keys="|" _Line _Key _Lk="${_StatusFile}.lk" _Try=0 _Locked=0
    # Herzschlag und Hauptprozess schreiben gleichzeitig. Ohne Sperre verliert
    # das Lesen-Aendern-Schreiben Schluessel; ohne eigene Zwischendatei (bash
    # 3.2 kennt kein BASHPID, beide hiessen ".tmp.$$.0") vermischen sich die
    # Zeilen ("parallelphase=parallel"). mkdir ist die atomare Sperre, die bash
    # 3.2 auf BSD und GNU hat. Eine Sperre aelter als 1 min gilt als verwaist
    # (Schreiber per kill -9 gestorben); nach 5 s ohne Sperre wird trotzdem
    # geschrieben - die Statusdatei ist Anzeige, kein Beweis.
    while ! mkdir "$_Lk" 2>/dev/null; do
        _Try=$((_Try + 1))
        if [ "$_Try" -ge 100 ]; then
            break
        fi
        if [ "$_Try" -eq 50 ] && [ -n "$(find "$_Lk" -maxdepth 0 -mmin +0 2>/dev/null)" ]; then
            rmdir "$_Lk" 2>/dev/null || true
        fi
        sleep 0.05 2>/dev/null || sleep 1
    done
    [ "$_Try" -ge 100 ] || _Locked=1
    # Phasen-Sperre (Herzschlag): steht in der Datei eine andere Phase als
    # _StatusOnlyPhase, nichts schreiben, rc 1.
    if [ -n "${_StatusOnlyPhase:-}" ] && [ -f "$_StatusFile" ]; then
        _Line="$(sed -n 's/^phase=//p' "$_StatusFile" 2>/dev/null | tail -n 1)"
        if [ "$_Line" != "$_StatusOnlyPhase" ]; then
            if [ "$_Locked" -eq 1 ]; then
                rmdir "$_Lk" 2>/dev/null || true
            fi
            return 1
        fi
    fi
    _Tmp="$(mktemp "${_StatusFile}.tmp.XXXXXX" 2>/dev/null)" || _Tmp="${_StatusFile}.tmp.$$.${BASHPID:-$RANDOM}"
    # mktemp legt 0600 an. Der Dienst schreibt als root, die TUI liest als
    # Bediener - ohne das sah sie nur "-" (0.3.2, auf dem Zielrechner gefunden).
    chmod 0644 "$_Tmp" 2>/dev/null || true
    for _Pair in "$@"; do
        _Keys="${_Keys}${_Pair%%=*}|"
    done
    {
        if [ -f "$_StatusFile" ]; then
            while IFS= read -r _Line; do
                _Key="${_Line%%=*}"
                case "$_Keys" in
                    *"|$_Key|"*) ;;
                    *)
                        [ "$_Key" = "updated" ] || printf '%s\n' "$_Line"
                        ;;
                esac
            done < "$_StatusFile"
        fi
        for _Pair in "$@"; do
            printf '%s\n' "$(printf '%s' "$_Pair" | tr '\n\r' '  ')"
        done
        printf 'updated=%s\n' "$(date +%s)"
    } > "$_Tmp" 2>/dev/null && mv -f "$_Tmp" "$_StatusFile" 2>/dev/null
    rm -f "$_Tmp" 2>/dev/null
    if [ "$_Locked" -eq 1 ]; then
        rmdir "$_Lk" 2>/dev/null || true
    fi
    if [ -n "${W2U_STATUS_TRACE:-}" ]; then
        for _Pair in "$@"; do
            case "$_Pair" in
                phase=*) printf '%s\n' "${_Pair#phase=}" >> "$W2U_STATUS_TRACE" ;;
            esac
            case "$_Pair" in
                phase=*|bytes_total=*|bytes_open=*|eta_basis=*|kb_dst_at=*)
                    printf '%s\n' "$_Pair" >> "$W2U_STATUS_TRACE.kv"
                    ;;
            esac
        done
    fi
    return 0
}

# Herzschlag: alle 30 s den Fortschritt nachtragen (erledigte Chunks, Restzeit)
# und das juengste Sample des du-Takts (w2u_du_start, Issue #18). Laeuft als
# Hintergrundprozess bis w2u_cleanup ihn beendet. So sieht die TUI auch in
# langen Phasen (ein Sweep ueber Stunden), dass der Lauf lebt.
#
# Restzeit: aus einem gleitenden Fenster der letzten 60 Minuten, nicht aus dem
# Schnitt seit Phasenbeginn. Nach einem Neustart rauschen die schon kopierten
# Chunks in Sekunden durch (rsync ueberspringt sie); ein Gesamtschnitt waere
# dann tagelang zu optimistisch. Chunks sind ungleich gross - die Schaetzung ist
# grob und wird in der TUI mit "~" angezeigt. Nur im Vorlauf und in der
# parallelen Phase; Sweep und Verify haben keinen Zaehler. Erst wenn das Fenster
# 10 Minuten umspannt, gibt es eine Zahl; ohne Fortschritt ueber diese Spanne
# "stockt" (ein riesiger Chunk kann das auch sein - die TUI sagt nur, was sie sieht).
_EtaWindow=3600
_EtaWarmup=600

# w2u_eta T_alt D_alt T_jetzt D_jetzt Gesamt -> Sekunden bis fertig, oder leer.
w2u_eta() {
    local _TOld="$1" _DOld="$2" _TNow="$3" _DNow="$4" _Total="$5"
    case "$_TOld$_DOld$_TNow$_DNow$_Total" in
        ''|*[!0-9]*) return 0 ;;
    esac
    [ -n "$_Total" ] && [ -n "$_DNow" ] || return 0
    if [ "$_DNow" -ge "$_Total" ]; then
        echo 0
        return 0
    fi
    [ "$_TNow" -gt "$_TOld" ] || return 0
    [ "$_DNow" -gt "$_DOld" ] || return 0
    echo $(( (_Total - _DNow) * (_TNow - _TOld) / (_DNow - _DOld) ))
}

# w2u_eta_sample SCHLUESSEL ZEIT ERLEDIGT. Fenster in _EtaT/_EtaD; _Eta ist danach
# die Schaetzung oder leer. Der Schluessel ist "phase|gesamt": wechselt er oder
# faellt der Zaehler, beginnt das Fenster neu.
w2u_eta_sample() {
    local _Key="$1" _Now="$2" _Done="$3" _I _Total _Last
    _Eta=""
    _Total="${_Key##*|}"
    # Gesamtzahl noch unbekannt (Vorlauf listet gerade die Quelle): nichts
    # schaetzen - sonst meldete das Fenster nach 10 min "stockt".
    case "$_Total" in
        ''|0|*[!0-9]*) return 0 ;;
    esac
    _Last=$(( ${#_EtaD[@]} - 1 ))
    if [ "$_Key" != "$_EtaKey" ] || { [ "$_Last" -ge 0 ] && [ "$_Done" -lt "${_EtaD[$_Last]}" ]; }; then
        _EtaKey="$_Key"
        _EtaT=()
        _EtaD=()
    fi
    _EtaT[${#_EtaT[@]}]="$_Now"
    _EtaD[${#_EtaD[@]}]="$_Done"
    _I=0
    while [ "$_I" -lt "${#_EtaT[@]}" ] && [ $((_Now - _EtaT[_I])) -gt "$_EtaWindow" ]; do
        _I=$((_I + 1))
    done
    if [ "$_I" -gt 0 ]; then
        _EtaT=( "${_EtaT[@]:$_I}" )
        _EtaD=( "${_EtaD[@]:$_I}" )
    fi
    [ $((_Now - _EtaT[0])) -ge "$_EtaWarmup" ] || return 0
    case "$_Total" in
        ''|*[!0-9]*) ;;
        *)
            if [ "$_Done" -ge "$_Total" ]; then
                _Eta=0
                return 0
            fi
            ;;
    esac
    if [ "$_Done" -le "${_EtaD[0]}" ]; then
        _Eta="stockt"
        return 0
    fi
    _Eta="$(w2u_eta "${_EtaT[0]}" "${_EtaD[0]}" "$_Now" "$_Done" "$_Total")"
    # Zweite Schaetzung aus den letzten 10 Minuten; die langsamere gilt. Sonst
    # zieht der Durchlauf schon kopierter Chunks nach einem Neustart die
    # Schaetzung eine Stunde lang ins Optimistische (der Dienst startet nach
    # jedem Verbindungsabbruch neu - das ist der Normalfall, nicht die Ausnahme).
    local _J=0 _Short=""
    while [ "$_J" -lt "${#_EtaT[@]}" ] && [ $((_Now - _EtaT[_J])) -gt "$_EtaWarmup" ]; do
        _J=$((_J + 1))
    done
    if [ "$_J" -lt "${#_EtaT[@]}" ]; then
        _Short="$(w2u_eta "${_EtaT[$_J]}" "${_EtaD[$_J]}" "$_Now" "$_Done" "$_Total")"
    fi
    if [ -n "$_Short" ] && [ -n "$_Eta" ] && [ "$_Short" -gt "$_Eta" ]; then
        _Eta="$_Short"
    fi
}

# ---- Restzeit nach Bytes (Issue #18) ------------------------------------------
# 95 Chunks zu 18 GB zeigten lange "stockt" und 0/95: die Restzeit oben zaehlt
# fertige Chunks, und im 10-min-Fenster wurde keiner fertig. Deshalb jetzt:
#   offen  = Summe der Bytes aller Chunks OHNE Ergebniszeile (Bytetabelle der
#            Phase aus dem Vorlauf-Listing gegen die Ergebnisdatei)
#   Rate   = Zuwachs der du-Samples am Ziel DIESES Auftrags (nicht df: auf
#            derselben Platte koennen andere Transfers laufen)
#   Rest   = offen / Rate, die langsamere aus 60-min- und 10-min-Fenster.
# du liefert nur die RATE, nie den Stand: Neustart, Fremddaten am Ziel und
# Ausschluesse verfaelschen den Stand so nicht. Die Schaetzung liegt hoechstens
# um die laufenden Chunks (P x groesster Chunk) zu hoch. Ohne Bytetabelle
# (Zeilen-Zerlegung, kein Listing) oder ohne frisches du-Sample gilt die
# Chunk-Restzeit von oben (w2u_eta / w2u_eta_sample, unveraendert).

# w2u_open_bytes TABELLE ERGEBNIS -> "gesamt offen" in Bytes, oder leer, wenn
# die Tabelle fehlt. Tabelle: "chunkname<TAB>bytes", Ergebnisdatei: Spalte 1
# ist der Chunkname (doppelte und fremde Zeilen sind egal). %.0f statt %d:
# mawk kappt %d bei 2^31.
w2u_open_bytes() {
    local _Table="$1" _Res="$2"
    [ -s "$_Table" ] || return 0
    awk -F '\t' -v _ResF="$_Res" '
        BEGIN {
            while ((getline _L < _ResF) > 0) {
                split(_L, _A, "\t")
                if (_A[1] != "") done[_A[1]] = 1
            }
            close(_ResF)
        }
        $1 == "" { next }
        {
            tot += $2
            if (!($1 in done)) op += $2
        }
        END { printf "%.0f %.0f\n", tot, op }
    ' "$_Table"
    return 0
}

# w2u_byte_eta SAMPLES JETZT OFFEN_KB -> eine Zeile "zustand eta rate basis",
# Zustand zuerst, fehlende Werte als "-" (ein leeres Feld verschoebe beim
# Einlesen alle folgenden). Zustaende:
#   ok    Restzeit in s und Rate in KB/s
#   warm  noch keine 10 min Messung (nach Start oder nach einem Stillstand)
#   flat  ueber das Kurzfenster kein Byte-Zuwachs
#   skip  Zuwachs nur ein Rinnsal gegen die Bytes fertiger Chunks (Neustart)
#   none  kein du-Sample im 60-min-Fenster
# Samples: "zeit kb basis" je Zeile (basis app|bloecke, vom du-Takt).
# Faellt KB oder die Zeit gegenueber dem Vorgaenger (Stage-out benennt um,
# rsync raeumt Tempdateien ab, Neustart, Uhrsprung), beginnt die Reihe neu.
# Das Langfenster beginnt nach dem letzten Stillstand: sonst drueckte die
# flache Ueberspring-Phase nach einem Neustart die Rate eine Stunde lang.
# Stillstand heisst dort: Schritt unter _EtaFlatKb ODER unter _EtaCutPct der
# Kurzfenster-Rate - ein Rinnsal geaenderter Dateien beim Ueberspringen ist
# kein Transfer (Review #18).
# Das Fenster haengt am juengsten Sample, nicht an "jetzt": braucht du 20 min,
# liegen Samples 40 min auseinander, und ab "jetzt" gerechnet fiele das
# vorige staendig heraus (Review #18). "none" nur, wenn auch das juengste
# Sample aelter als das Fenster ist.
# HISTORIE (optional): "zeit:offen_kb ..." je Herzschlag-Takt. Waechst das Ziel
# im Kurzfenster um weniger als 1/_EtaSkipDiv der Bytes, deren Chunks in
# derselben Spanne fertig wurden, ist das Ueberspringen nach einem Neustart
# -> skip (das Bytewachstum ist dann kein Mass fuer den Rest). Eigener Zustand,
# nicht flat: Bytes kommen an, "stockt" waere falsch - auch wenn im
# nachhinkenden du-Fenster noch Chunks schliessen, die laengst durch sind.
w2u_byte_eta() {
    local _Samples="$1" _Now="$2" _OpenKb="$3" _Hist="${4:-}"
    if [ ! -s "$_Samples" ]; then
        echo "none - - -"
        return 0
    fi
    awk -v _Now="$_Now" -v _Open="$_OpenKb" -v _Win="$_EtaWindow" \
        -v _Warm="$_EtaWarmup" -v _Flat="$_EtaFlatKb" -v _CutPct="$_EtaCutPct" \
        -v _SkipDiv="$_EtaSkipDiv" -v _Hist="$_Hist" '
        # Offene KB laut Historie zur Zeit t: letzter Eintrag bis t, sonst der
        # frueheste (unterschaetzt die fertigen Bytes - im Zweifel kein "prueft").
        function open_at(t,    i, v) {
            v = -1
            for (i = 1; i <= hn; i++) {
                if (HT[i] <= t) v = HO[i]
            }
            if (v < 0 && hn > 0) v = HO[1]
            return v
        }
        BEGIN {
            hn = 0
            m = split(_Hist, _P, " ")
            for (i = 1; i <= m; i++) {
                if (split(_P[i], _Q, ":") == 2 && _Q[1] ~ /^[0-9]+$/ && _Q[2] ~ /^[0-9]+$/) {
                    hn++
                    HT[hn] = _Q[1] + 0
                    HO[hn] = _Q[2] + 0
                }
            }
        }
        $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ { next }
        {
            t = $1 + 0
            k = $2 + 0
            if (n > 0 && (k < K[n] || t < T[n])) n = 0
            n++
            T[n] = t
            K[n] = k
            B[n] = $3
        }
        END {
            if (n == 0 || _Now - T[n] > _Win) { print "none - - -"; exit }
            f = 1
            while (f < n && T[n] - T[f] > _Win) f++
            bas = (B[n] == "bloecke") ? "bytes-bloecke" : "bytes"
            if (_Open + 0 <= 0) { print "ok 0 - " bas; exit }
            # Kurzfenster: juengstes Sample, das mindestens _Warm alt ist.
            j = 0
            for (i = n; i >= f; i--) {
                if (T[n] - T[i] >= _Warm) { j = i; break }
            }
            if (j == 0) { print "warm - - " bas; exit }
            if (K[n] - K[j] < _Flat) { print "flat - - " bas; exit }
            if (hn > 0) {
                fin = open_at(T[j]) - open_at(T[n])
                if (fin > 0 && (K[n] - K[j]) * _SkipDiv < fin) { print "skip - - " bas; exit }
            }
            rk = (K[n] - K[j]) / (T[n] - T[j])
            # Langfenster ab dem letzten Stillstand (absolut oder relativ).
            s = f
            for (i = n; i > f; i--) {
                d = K[i] - K[i - 1]
                if (d < _Flat || d * 100 < rk * _CutPct * (T[i] - T[i - 1])) { s = i; break }
            }
            if (T[n] - T[s] < _Warm) { print "warm - - " bas; exit }
            rl = (K[n] - K[s]) / (T[n] - T[s])
            r = (rk < rl) ? rk : rl
            printf "ok %.0f %.0f %s\n", _Open / r, r, bas
        }
    ' "$_Samples"
    return 0
}

# w2u_chunks_moved JETZT ERLEDIGT: rc 0, wenn der Chunk-Zaehler (Fenster
# _EtaT/_EtaD aus w2u_eta_sample) in den letzten _EtaWarmup Sekunden gestiegen
# ist - oder wenn das unbekannt ist (dann wird nicht "stockt" behauptet).
w2u_chunks_moved() {
    local _Now="$1" _Done="$2" _I _J=-1
    _I=$(( ${#_EtaT[@]} - 1 ))
    while [ "$_I" -ge 0 ]; do
        if [ $((_Now - _EtaT[_I])) -ge "$_EtaWarmup" ]; then
            _J="$_I"
            break
        fi
        _I=$((_I - 1))
    done
    if [ "$_J" -lt 0 ]; then
        return 0
    fi
    [ "$_Done" -gt "${_EtaD[$_J]}" ]
}

# w2u_eta_pick PHASE JETZT ERLEDIGT TABELLE ERGEBNIS SAMPLES [CHUNKS_GESAMT]
# Entscheidung je Herzschlag-Takt. Ergebnis in _Eta, _EtaBasis, _BytesOpen,
# _RateKbs (wie w2u_eta_sample ueber Variablen, kein stdout):
#   keine Tabelle / gesamt 0, oder kein frisches du-Sample -> Chunk-Restzeit, chunks
#   offen = 0                                -> 0, bytes
#   Bytes wachsen seit 10 min                -> Restzeit, bytes / bytes-bloecke
#   Messung noch keine 10 min                -> Chunk-Restzeit, chunks; ohne
#                                               Zahl (auch "stockt") leer, bytes
#   keine Bytes (oder nur ein Rinnsal gegen  -> Chunk-Restzeit oder leer, prueft
#   die fertigen Chunks), Chunks fertig         (Neustart: rsync ueberspringt
#                                               Vorhandenes)
#   keine Bytes und kein Chunk               -> stockt, bytes
# In warm und prueft gilt nur eine ZAHL aus der Chunk-Schaetzung: ihr "stockt"
# bei 0/95 nach 10 min war genau der Fehler aus #18 (Review #18).
# CHUNKS_GESAMT fehlt -> Zeilenzahl der Tabelle. w2u_eta_sample laeuft immer
# mit: es haelt das Chunk-Fenster fuer den Rueckfall und fuer "prueft".
# Dazu die Historie der offenen KB je Takt (_EtaHT/_EtaHO) fuer w2u_byte_eta.
w2u_eta_pick() {
    local _Phase="$1" _Now="$2" _Done="$3" _Table="$4" _Res="$5" _Samples="$6" _Total="${7:-}"
    local _Ob _Tot _Open _OpenKb _St _E _R _B _ChunkEta _Hist _I _Last
    _Eta=""
    _EtaBasis=""
    _BytesOpen=""
    _RateKbs=""
    case "$_Phase" in
        parallel|neu-zuerst) ;;
        *) return 0 ;;
    esac
    if [ -z "$_Total" ] && [ -s "$_Table" ]; then
        _Total="$(grep -c . "$_Table")" || _Total=""
    fi
    w2u_eta_sample "$_Phase|$_Total" "$_Now" "$_Done"
    _ChunkEta=""
    case "$_Eta" in
        ''|*[!0-9]*) ;;
        *) _ChunkEta="$_Eta" ;;
    esac
    _EtaBasis="chunks"
    _Ob="$(w2u_open_bytes "$_Table" "$_Res")"
    _Tot="${_Ob% *}"
    _Open="${_Ob#* }"
    case "$_Tot" in
        ''|*[!0-9]*) return 0 ;;
    esac
    case "$_Open" in
        ''|*[!0-9]*) return 0 ;;
    esac
    if [ "$_Tot" -le 0 ]; then
        return 0
    fi
    _BytesOpen="$_Open"
    if [ "$_Open" -le 0 ]; then
        _Eta=0
        _EtaBasis="bytes"
        return 0
    fi
    _OpenKb=$(( (_Open + 1023) / 1024 ))
    # Historie: neu bei anderer Phase/Gesamtzahl oder wenn offen waechst;
    # aelter als drei Fenster faellt weg (das Fenster haengt am juengsten
    # du-Sample und reicht so hoechstens zwei Fenster zurueck).
    _Last=$(( ${#_EtaHO[@]} - 1 ))
    if [ "$_EtaHKey" != "$_Phase|$_Total" ] || { [ "$_Last" -ge 0 ] && [ "$_OpenKb" -gt "${_EtaHO[$_Last]}" ]; }; then
        _EtaHKey="$_Phase|$_Total"
        _EtaHT=()
        _EtaHO=()
    fi
    _EtaHT[${#_EtaHT[@]}]="$_Now"
    _EtaHO[${#_EtaHO[@]}]="$_OpenKb"
    _I=0
    while [ "$_I" -lt "${#_EtaHT[@]}" ] && [ $((_Now - _EtaHT[_I])) -gt $((3 * _EtaWindow)) ]; do
        _I=$((_I + 1))
    done
    if [ "$_I" -gt 0 ]; then
        _EtaHT=( "${_EtaHT[@]:$_I}" )
        _EtaHO=( "${_EtaHO[@]:$_I}" )
    fi
    _Hist=""
    _I=0
    while [ "$_I" -lt "${#_EtaHT[@]}" ]; do
        _Hist="$_Hist ${_EtaHT[$_I]}:${_EtaHO[$_I]}"
        _I=$((_I + 1))
    done
    set -- $(w2u_byte_eta "$_Samples" "$_Now" "$_OpenKb" "$_Hist")
    _St="${1:-none}"
    _E="${2:--}"
    _R="${3:--}"
    _B="${4:--}"
    case "$_St" in
        ok)
            _Eta="$_E"
            _RateKbs="$_R"
            [ "$_RateKbs" = "-" ] && _RateKbs=""
            _EtaBasis="$_B"
            ;;
        warm)
            if [ -n "$_ChunkEta" ]; then
                _Eta="$_ChunkEta"
                _EtaBasis="chunks"
            else
                _Eta=""
                _EtaBasis="$_B"
            fi
            ;;
        skip)
            _Eta="$_ChunkEta"
            _EtaBasis="prueft"
            ;;
        flat)
            if w2u_chunks_moved "$_Now" "$_Done"; then
                _Eta="$_ChunkEta"
                _EtaBasis="prueft"
            else
                _Eta="stockt"
                _EtaBasis="$_B"
            fi
            ;;
        *)
            # none: Chunk-Restzeit aus w2u_eta_sample bleibt stehen.
            ;;
    esac
    return 0
}

# ---- du-Takt fuer die Rate (Issue #18) --------------------------------------
# Schreibweise fuer die scheinbare Groesse einmal je Prozess erkennen: GNU du
# (Debian) kennt --apparent-size, BSD du (macOS) -A. Ohne scheinbare Groesse
# zaehlt du Bloecke - 4 Mio. kleine Dateien sind dann viele GB Verschnitt, die
# Rate waere zu optimistisch (sichtbar als eta_basis=bytes-bloecke).
# Geprobt an /dev/null, nicht am Ziel: kostet nichts, und das Ziel gibt es beim
# ersten Lauf (--anlegen) vor dem Preflight vielleicht noch nicht - "none" bliebe
# dann faelschlich fuer den ganzen Lauf stehen. Kein "du ... | grep -q": unter
# pipefail ein SIGPIPE-Fehlalarm (#20).
# Dazu nice/ionice: du ist auf Millionen Dateien ein langer Metadaten-Lauf und
# soll den Transfer nicht ausbremsen. ionice gibt es auf macOS nicht; es wird
# nur genommen, wenn es hier auch wirklich darf.
w2u_du_flag() {
    local _Out
    if [ -z "$_DuApp" ]; then
        _Out="$(du -sk --apparent-size /dev/null 2>/dev/null)" || _Out=""
        _Out="${_Out%%[!0-9]*}"
        if [ -n "$_Out" ]; then
            _DuApp="--apparent-size"
        else
            _Out="$(du -skA /dev/null 2>/dev/null)" || _Out=""
            _Out="${_Out%%[!0-9]*}"
            if [ -n "$_Out" ]; then
                _DuApp="-A"
            else
                _DuApp="none"
            fi
        fi
    fi
    if [ "$_DuApp" = "none" ]; then
        _DuBasis="bloecke"
    else
        _DuBasis="app"
    fi
    _DuCmd=( nice -n 19 du -skH )
    if command -v ionice >/dev/null 2>&1 && ionice -c3 true >/dev/null 2>&1; then
        _DuCmd=( ionice -c3 "${_DuCmd[@]}" )
    fi
    if [ "$_DuApp" != "none" ]; then
        _DuCmd=( "${_DuCmd[@]}" "$_DuApp" )
    fi
    return 0
}

# Wie w2u_dst_kb (gleiches Ziel, -H, leer statt 0 bei Fehler, rc immer 0), aber
# scheinbare Groesse (Rueckfall Bloecke, dann _DuBasis=bloecke). w2u_dst_kb
# bleibt fuer die Auto-Messung und den Bericht - dort zaehlen nur Differenzen.
w2u_dst_kb_app() {
    local _Kb
    w2u_du_flag
    _Kb="$("${_DuCmd[@]}" "${_WorkRoot:-$_DstRoot}" 2>/dev/null | awk 'NR == 1 { print $1 }')" || _Kb=""
    case "$_Kb" in
        ''|*[!0-9]*) _Kb="" ;;
    esac
    printf '%s\n' "$_Kb"
    return 0
}

# Eigener Hintergrund-Takt fuer du: auf Millionen Dateien dauert es Minuten,
# und frueher blockierte es alle 10 Takte den Herzschlag. Je Messung eine Zeile
# "zeit kb basis" in $_TmpDir/du.samples, Zeit = MITTE der Messung (du laeuft
# ueber einen wachsenden Baum). Pause mindestens _EtaDuPause, und mindestens so
# lang wie das letzte du - so ist hoechstens die Haelfte der Zeit du. Erste
# Messung sofort. Schreibt NICHT in die Statusdatei: einziger Hintergrund-
# Schreiber bleibt der Herzschlag.
# du und sleep laufen als eigene Kinder mit "wait": so wirkt ein TERM sofort
# (bash fuehrt den Trap waehrend "wait" aus, nicht erst nach dem Kind), und der
# Trap nimmt das Kind mit - keine du-Waise, kein sleep, das die Ausgabe des
# Aufrufers offenhaelt. $_TmpDir/du.pid ist der Rueckhalt fuer w2u_du_stop.
w2u_du_start() {
    [ -n "$_StatusFile" ] || return 0
    (
        set +e
        _DuChild=""
        trap 'if [ -n "$_DuChild" ]; then kill "$_DuChild" 2>/dev/null; fi; exit 0' TERM INT
        w2u_du_flag
        while kill -0 $$ 2>/dev/null; do
            _T0="$(date +%s)"
            "${_DuCmd[@]}" "${_WorkRoot:-$_DstRoot}" > "$_TmpDir/du.out" 2>/dev/null &
            _DuChild=$!
            echo "$_DuChild" > "$_TmpDir/du.pid"
            wait "$_DuChild"
            _DuChild=""
            rm -f "$_TmpDir/du.pid"
            _T1="$(date +%s)"
            _Kb="$(awk 'NR == 1 { print $1 }' "$_TmpDir/du.out" 2>/dev/null)"
            case "$_Kb" in
                ''|*[!0-9]*) ;;
                *)
                    if [ "$_T1" -ge "$_T0" ]; then
                        printf '%s %s %s\n' $(( (_T0 + _T1) / 2 )) "$_Kb" "$_DuBasis" >> "$_TmpDir/du.samples"
                    fi
                    ;;
            esac
            _Pause="${W2U_DU_PAUSE:-$_EtaDuPause}"
            if [ $((_T1 - _T0)) -gt "$_Pause" ]; then
                _Pause=$((_T1 - _T0))
            fi
            sleep "$_Pause" &
            _DuChild=$!
            wait "$_DuChild"
            _DuChild=""
        done
    ) < /dev/null > /dev/null 2>&1 &
    _DuPid=$!
    return 0
}

# Beendet den du-Takt samt laufendem du. Vor dem Herzschlag, vor dem Urteil.
w2u_du_stop() {
    local _P
    if [ -n "$_DuPid" ]; then
        kill "$_DuPid" 2>/dev/null || true
        wait "$_DuPid" 2>/dev/null || true
        _DuPid=""
    fi
    if [ -n "$_TmpDir" ] && [ -s "$_TmpDir/du.pid" ]; then
        _P="$(cat "$_TmpDir/du.pid" 2>/dev/null)" || _P=""
        case "$_P" in
            ''|*[!0-9]*) ;;
            *) kill "$_P" 2>/dev/null || true ;;
        esac
        rm -f "$_TmpDir/du.pid"
    fi
    return 0
}

w2u_heartbeat_start() {
    [ -n "$_StatusFile" ] || return 0
    (
        set +e
        _EtaKey=""
        _EtaT=()
        _EtaD=()
        _EtaHKey=""
        _EtaHT=()
        _EtaHO=()
        _HbLastDuT=""
        while sleep "${W2U_HEARTBEAT_SECS:-30}"; do
            # $$ ist im Subshell der Hauptprozess. Ist er tot (kill -9), darf
            # der Herzschlag nicht weiter "lebt" melden.
            kill -0 $$ 2>/dev/null || exit 0
            # Der Pfad direkt, nicht $_ResultFile: diese Subshell startet vor dem
            # Preflight, _ResultFile wird erst danach gesetzt und waere hier
            # fuer immer leer (Review-Fund: chunks_done blieb 0, REST "stockt").
            _Done="$(grep -c . "$_TmpDir/results" 2>/dev/null)" || _Done=""
            # Vorlauf "neue Dateien zuerst": eigene Ergebnisdatei, eigener Zaehler.
            _NewDone="$(grep -c . "$_TmpDir/results.newfirst" 2>/dev/null)" || _NewDone=""
            # Phase und Gesamtzahl setzt der Hauptprozess NACH dem Start dieser
            # Subshell - sie stehen nur in der Statusdatei.
            _HbPhase="$(sed -n 's/^phase=//p' "$_StatusFile" 2>/dev/null | tail -n 1)"
            _HbNow="$(date +%s)"
            # Restzeit nach Bytes (Issue #18), Rueckfall Chunks: w2u_eta_pick.
            case "$_HbPhase" in
                parallel)
                    _HbTotal="$(sed -n 's/^chunks_total=//p' "$_StatusFile" 2>/dev/null | tail -n 1)"
                    w2u_eta_pick parallel "$_HbNow" "${_Done:-0}" "$_TmpDir/chunks.bytes" \
                        "$_TmpDir/results" "$_TmpDir/du.samples" "$_HbTotal"
                    ;;
                neu-zuerst)
                    _HbTotal="$(sed -n 's/^new_chunks=//p' "$_StatusFile" 2>/dev/null | tail -n 1)"
                    w2u_eta_pick neu-zuerst "$_HbNow" "${_NewDone:-0}" "$_TmpDir/newchunks.bytes" \
                        "$_TmpDir/results.newfirst" "$_TmpDir/du.samples" "$_HbTotal"
                    ;;
                *)
                    _Eta=""
                    _EtaBasis=""
                    _BytesOpen=""
                    _RateKbs=""
                    ;;
            esac
            # kb_dst kommt aus dem du-Takt (w2u_du_start), nicht mehr aus einem
            # du hier: das blockierte auf Millionen Dateien jeden 10. Takt
            # minutenlang. Nur ein NEUES Sample wird uebernommen.
            _HbDuT=""
            _HbDuKb=""
            if [ -s "$_TmpDir/du.samples" ]; then
                _HbLine="$(tail -n 1 "$_TmpDir/du.samples" 2>/dev/null)"
                read -r _HbDuT _HbDuKb _HbRest <<< "$_HbLine"
            fi
            case "$_HbDuT$_HbDuKb" in
                ''|*[!0-9]*)
                    _HbDuT=""
                    ;;
            esac
            # Nur in die Phase schreiben, fuer die gerechnet wurde: setzt der
            # Hauptprozess inzwischen phase=parallel (und leert bytes_open),
            # brachte dieser Takt sonst die Werte des Vorlaufs zurueck ("100%",
            # Review #18). Geprueft unter der Sperre von w2u_status.
            _StatusOnlyPhase="$_HbPhase"
            if [ -n "$_HbDuT" ] && [ "$_HbDuT" != "$_HbLastDuT" ]; then
                if w2u_status "chunks_done=${_Done:-0}" "new_done=${_NewDone:-0}" \
                    "eta=$_Eta" "eta_at=$_HbNow" "eta_basis=$_EtaBasis" \
                    "bytes_open=$_BytesOpen" "rate_kbs=$_RateKbs" \
                    "kb_dst=$_HbDuKb" "kb_dst_at=$_HbDuT"; then
                    _HbLastDuT="$_HbDuT"
                fi
            else
                w2u_status "chunks_done=${_Done:-0}" "new_done=${_NewDone:-0}" \
                    "eta=$_Eta" "eta_at=$_HbNow" "eta_basis=$_EtaBasis" \
                    "bytes_open=$_BytesOpen" "rate_kbs=$_RateKbs"
            fi
            _StatusOnlyPhase=""
        done
    ) &
    _HbPid=$!
    return 0
}

w2u_find_rsync() {
    if [ -n "$_RsyncBin" ]; then
        [ -x "$_RsyncBin" ] || w2u_die "kein ausfuehrbares rsync unter $_RsyncBin"
        return 0
    fi
    local _C
    for _C in /opt/homebrew/bin/rsync /usr/local/bin/rsync; do
        if [ -x "$_C" ]; then
            _RsyncBin="$_C"
            return 0
        fi
    done
    _RsyncBin="$(command -v rsync 2>/dev/null || true)"
    [ -n "$_RsyncBin" ] || w2u_die "kein rsync gefunden"
    return 0
}

# Zwei Zusatz-Argumente, beide aus dem ersten Ernstfall (2026-11-27):
#
# --chmod=Du+rwx,Dg+rx,Fu+rw,Fg+r: Cygwin bildet Windows-ACLs auf Modi wie d---r-x---
#   ab. rsync ohne -p uebernimmt die Quellrechte fuer NEUE Eintraege - danach
#   durfte der Eigentuemer im eigenen Ordner nichts mehr anlegen (mkdir ...
#   Permission denied, Chunks mit rc 23), und find zaehlte nicht hinein
#   ("lokal ?", FAIL). Dazu g+rx/g+r: zeitweise kamen Ordner ganz ohne Rechte
#   (-> drwx------), die Gruppe war ausgesperrt. Entzogen wird nichts, "andere"
#   bleibt, wie die Quelle es hat.
# --protocol=30: rsync 3.4.1 (Cygwin, Windows-Seite) schickte eine Datei mit
#   negativen Nanosekunden; rsync 3.5.0 als Empfaenger bricht daran mit
#   "wire value modtime_nsec out of range" (rc 2) ab - JEDER Lauf, der diese
#   Datei anfasst, auch Verify und Zaehlung. Protokoll 30 uebertraegt keine
#   Nanosekunden. Verglichen wird ohnehin sekundengenau. Nur fuer GNU rsync ab
#   Protokoll 31: openrsync spricht 29 und kennt die Option nicht sicher.
w2u_rsync_extra() {
    local _Ver _Proto=""
    _Ver="$("$_RsyncBin" --version 2>&1)" || _Ver=""
    _XChmod="--chmod=Du+rwx,Dg+rx,Fu+rw,Fg+r"
    _XProto=""
    case "$_Ver" in
        *openrsync*) ;;
        *)
            _Proto="$(printf '%s\n' "$_Ver" | sed -n 's/.*protocol version \([0-9][0-9]*\).*/\1/p' | head -n 1)"
            case "$_Proto" in
                ''|*[!0-9]*) ;;
                *)
                    if [ "$_Proto" -ge 31 ]; then
                        _XProto="--protocol=30"
                    fi
                    ;;
            esac
            ;;
    esac
    _RsyncExtra=( "$_XChmod" )
    [ -n "$_XProto" ] && _RsyncExtra=( "${_RsyncExtra[@]}" "$_XProto" )
    return 0
}

# Rechte im Ziel geradeziehen. Ordner ohne Eigentuemer-Rechte (aus einem Lauf
# vor dem --chmod-Fix) machen rsync-mkdir und die Zaehlung kaputt; Ordner ohne
# Gruppenrechte (Cygwin lieferte zeitweise d--------- -> drwx------, im
# Ernstfall 19 von 1267 Ordnern) sperren die Gruppe aus. Ergaenzt wird nur:
# Ordner u+rwx,g+rx, Dateien u+rw,g+r. Nichts wird entzogen, "andere" bleibt.
# Ordner per "\;": find fuehrt das chmod vor dem Abstieg aus und kommt danach
# auch in einen vorher gesperrten Ordner hinein. Symlinks im Baum werden nicht
# verfolgt (-H gilt nur fuer das Argument selbst).
w2u_fix_perms() {
    local _Dir="$1"
    [ -d "$_Dir" ] || return 0
    # #16: nie durch einen Symlink schreiben. Der eigene Phasen-Link zeigt in
    # den Bestand, in den gerade die Worker schreiben; und der Pruefmodus ist
    # ein Lesepfad - er aendert durch keinen Link Rechte.
    if [ -L "$_Dir" ] && { [ "${_VerifyOnly:-0}" = "1" ] || w2u_is_own_link; }; then
        return 0
    fi
    find -H "$_Dir" -type d ! -perm -u=rwx,g=rx -exec chmod u+rwx,g+rx {} \; 2>/dev/null || true
    find -H "$_Dir" -type f ! -perm -u=rw,g=r -exec chmod u+rw,g+r {} + 2>/dev/null || true
    return 0
}

# Listet GENAU EINE Ebene unterhalb von <basis>/<rel>.
#
# Der rsync-Exit-Code darf hier nicht verworfen werden. Ein nicht lesbares
# Verzeichnis (rc 23, Permission denied) und ein wirklich leeres Verzeichnis
# (rc 0, Ausgabe nur der "."-Eintrag) erzeugen beide null geparste Zeilen -
# ueber die Zeilenzahl allein sind sie nicht zu unterscheiden. w2u_decompose (Task 4) wuerde "null Eintraege" sonst immer
# als leeres Verzeichnis behandeln und den kompletten Unterbaum stillschweigend
# aus der Arbeitsliste fallen lassen. Deshalb: rsync-Aufruf getrennt vom
# Parsen ausfuehren (Ausgabe erst in eine Variable), rc separat pruefen -
# "cmd | parser" wuerde ohnehin nur den rc des Parsers liefern, weil pipefail
# in gesourcten Test-Shells nicht aktiv ist.
#
# Fix (Review): "_Raw=$(...)" ist ein einfaches Kommando - unter set -e
# (aktiv in main()) feuert errexit GENAU an dieser Zuweisung, wenn rsync
# ungleich 0 endet, also bevor "_Rc=$?" gelesen und bevor w2u_die erreicht
# wird. Da stderr in _Raw umgeleitet ist statt aufs Terminal, geht die
# Diagnose mit der verworfenen Variable verloren, und der Aufrufer sieht nur
# ein nacktes rsync-rc ohne Meldung - besonders in Nicht-Substitutions-Form
# (Umleitung in eine Datei, Pipe), wie w2u_decompose (Task 4) sie
# voraussichtlich nutzt. "|| _Rc=$?" ist die dokumentierte errexit-Ausnahme
# und haelt den Aufruf am Leben, bis die rc-Pruefung unten laeuft.
w2u_remote_list() {
    local _Base="$1" _Rel="$2" _Url _Raw _Rc=0
    _Base="${_Base%/}"
    if [ -n "$_Rel" ]; then
        _Url="$_Base/$_Rel/"
    else
        _Url="$_Base/"
    fi
    _Raw="$("$_RsyncBin" ${_XProto:+"$_XProto"} --list-only -d "$_Url" 2>&1)" || _Rc=$?
    if [ "$_Rc" -ne 0 ]; then
        w2u_die "rsync-Listing fehlgeschlagen fuer $_Url (rc $_Rc): $_Raw"
    fi
    printf '%s\n' "$_Raw" | w2u_parse_listing
}

# Zerlegt den Quellbaum in Arbeitspakete (Spec 5.3).
#
# Aufruf: w2u_decompose <basis-url> <schwelle> <ausgabedatei>
# Ergebnis: je Arbeitspaket eine Zeile (relativer Pfad, kein fuehrender Slash).
#
# Invariante: arbeit + queue ueberdecken zu jedem Zeitpunkt exakt den Baum.
# Wird ein Ordner expandiert, ersetzt ihn die VOLLSTAENDIGE Liste seiner Kinder -
# Dateien UND Ordner. Ein LEERER Ordner hat keine Kinder und muss deshalb selbst
# Arbeitspaket bleiben, sonst verschwindet er (im Test nachgewiesen).
#
# Ein expandierter Ordner ist selbst KEIN Arbeitspaket mehr - rsync legt ihn beim
# Uebertragen seiner Kinder implizit mit korrekter mtime an (Spec 2.6).
#
# ANNAHME, auf der die ganze Funktion steht: ein Listing, das mit rc 0
# zurueckkommt, ist VOLLSTAENDIG. Nur darum darf ein expandierter Ordner aus der
# Arbeitsliste verschwinden - seine Kinder stehen ja jetzt drin.
# WAS SIE BRICHT: ein Listing, das ohne Fehler abbricht (ein Daemon, der bei
# "max connections" die Verbindung schliesst; ein Timeout, den rsync nicht als
# Fehler meldet). Dann fehlt ein Teil der Kinder, der Ordner selbst ist aber
# schon ersetzt - der Unterbaum faellt STILL aus der Arbeitsliste, und keine
# spaetere Schicht sieht ihn: die Chunk-Buchfuehrung vergleicht gegen genau
# diese Liste, sie kann nur finden, was drinsteht. Was diese Annahme haelt,
# steht in w2u_remote_list: der rc wird geprueft und nie mit der Zeilenzahl
# verwechselt. Wer dort "|| true" ergaenzt, hebt sie auf, und der Verify plus
# der Dateizahl-Vergleich sind die einzigen Netze, die dann noch tragen.
#
# Das Listing wird ueber eine TEMP-DATEI gelesen, nicht ueber
# eine Prozess-Substitution. In "done < <(w2u_remote_list ...)" liefe
# w2u_remote_list in einem Kindprozess - dessen w2u_die beendete nur das Kind, die
# Schleife hier laese null Zeilen, hielte das Verzeichnis fuer LEER, machte daraus
# ein Arbeitspaket und liesse den gesamten Unterbaum still aus der Arbeitsliste
# fallen. Genau der Fehler, gegen den Task 3 gehaertet wurde. Eine Umleitung
# erzeugt keine Subshell, das exit aus w2u_die beendet damit den ganzen Lauf.
# Issue #5: Ausschluesse schon in der Zerlegung. Sonst steigt sie in
# ausgeschlossene Ordner hinab, und ein unlesbarer Altbestand, den die Worker
# ohnehin nie anfassen, beendet per w2u_die den ganzen Lauf.
#
# Nachgebildet wird rsyncs Regel "die erste passende Regel gewinnt", Ebene fuer
# Ebene - genau so, wie rsync beim Hinabsteigen jeden Pfadteil prueft. Sicher
# nachbildbar sind Muster OHNE inneren Schraegstrich (rsync vergleicht sie mit
# jedem einzelnen Pfadteil), mit "- "/"+ ", Ordner-Suffix "/" und - nur auf der
# obersten Ebene - fuehrendem "/". Alles andere (Muster mit "/", Modifikatoren
# wie "-!", Backslash-Escapes) ist "unbekannt": erreicht die Pruefung eine
# solche Regel, bevor etwas gepasst hat, wird NICHT ausgeschlossen. Die
# Zerlegung listet dann eben mehr, wie bisher. "!" leert die Liste wie bei
# rsync. Sicherheitsnetz in jedem Fall: der Sweep laeuft mit dem echten Filter
# ueber den ganzen Baum.
_DecRPat=()
_DecRKind=()     # ex | in | unk
_DecRDir=()      # 1 = nur Ordner
_DecRTop=()      # 1 = verankert, nur oberste Ebene
w2u_decomp_excl_load() {
    local _File="$1" _Line _Pat _Kind _Dir _Top
    _DecRPat=()
    _DecRKind=()
    _DecRDir=()
    _DecRTop=()
    [ -n "$_File" ] && [ -r "$_File" ] || return 0
    while IFS= read -r _Line || [ -n "$_Line" ]; do
        _Line="${_Line%$'\r'}"
        case "$_Line" in
            ''|'#'*|';'*) continue ;;
            '!')
                _DecRPat=()
                _DecRKind=()
                _DecRDir=()
                _DecRTop=()
                continue
                ;;
        esac
        _Kind=ex
        _Pat="$_Line"
        case "$_Pat" in
            '- '*) _Pat="${_Pat#- }" ;;
            '+ '*) _Pat="${_Pat#+ }"; _Kind=in ;;
            '+'*|'-'*|'!'*) _Kind=unk ;;
        esac
        _Dir=0
        _Top=0
        case "$_Pat" in
            */) _Pat="${_Pat%/}"; _Dir=1 ;;
        esac
        case "$_Pat" in
            /*) _Pat="${_Pat#/}"; _Top=1 ;;
        esac
        # "**" vergleicht rsync mit dem GANZEN Pfad, auch ohne "/".
        case "$_Pat" in
            ''|*/*|*\\*|*'**'*) _Kind=unk ;;
        esac
        _DecRPat[${#_DecRPat[@]}]="$_Pat"
        _DecRKind[${#_DecRKind[@]}]="$_Kind"
        _DecRDir[${#_DecRDir[@]}]="$_Dir"
        _DecRTop[${#_DecRTop[@]}]="$_Top"
    done < "$_File"
    return 0
}

# w2u_decomp_excluded NAME TYP(d|f) OBERSTE(1|0) -> rc 0 = sicher ausgeschlossen.
w2u_decomp_excluded() {
    local _Name="$1" _Type="$2" _AtTop="$3" _I=0
    while [ "$_I" -lt "${#_DecRPat[@]}" ]; do
        [ "${_DecRKind[$_I]}" = "unk" ] && return 1
        if { [ "${_DecRDir[$_I]}" -eq 0 ] || [ "$_Type" = "d" ]; } \
           && { [ "${_DecRTop[$_I]}" -eq 0 ] || [ "$_AtTop" -eq 1 ]; }; then
            # shellcheck disable=SC2254
            case "$_Name" in
                ${_DecRPat[$_I]})
                    [ "${_DecRKind[$_I]}" = "ex" ] && return 0
                    return 1
                    ;;
            esac
        fi
        _I=$((_I + 1))
    done
    return 1
}

w2u_decompose() {
    local _Base="$1" _Threshold="$2" _OutFile="$3"
    [ -n "$_TmpDir" ] || w2u_die "w2u_decompose ohne gesetztes _TmpDir aufgerufen"
    # Bei Schwelle < 2 braeche die Schleife vor der ersten Expansion ab. Die Wurzel
    # selbst ist als leere Zeile kein darstellbares Arbeitspaket und wuerde
    # weggefiltert - das Ergebnis waere eine LEERE Arbeitsliste, also Totalverlust.
    # Aus der Konfiguration (_ThresholdFactor * _PMax) nicht erreichbar, aber ein
    # stiller Totalverlust darf hier unter keinen Umstaenden moeglich sein.
    [ "$_Threshold" -ge 2 ] || w2u_die "Schwelle $_Threshold zu klein - die Wurzel wuerde nie expandiert"

    local _Cur="$_TmpDir/lvl.cur" _Next="$_TmpDir/lvl.next" _ListFile="$_TmpDir/lvl.listing"
    local _Tab
    _Tab="$(printf '\t')"
    : > "$_OutFile"
    printf '\n' > "$_Cur"          # eine leere Zeile = die Wurzel selbst
    local _CurCnt=1
    w2u_decomp_excl_load "$_ExcludeFrom"
    if [ "${#_DecRPat[@]}" -gt 0 ]; then
        w2u_log "Zerlegung beachtet die Ausschluesse aus $_ExcludeFrom (${#_DecRPat[@]} Regeln)"
    fi

    while : ; do
        local _WorkCnt
        _WorkCnt="$(grep -c . "$_OutFile" 2>/dev/null || true)"
        [ -n "$_WorkCnt" ] || _WorkCnt=0
        if [ $((_WorkCnt + _CurCnt)) -ge "$_Threshold" ]; then
            break
        fi

        : > "$_Next"
        local _AnyDir=0 _Rel _Type _Name _Path _EntryCnt _AtTop
        while IFS= read -r _Rel; do
            # "< /dev/null": stdin dieser Schleife ist $_Cur. Ohne die Umleitung
            # erbte rsync diesen Deskriptor und koennte Verzeichniszeilen
            # wegfressen - dieselbe Klasse Fehler, vor der der Skriptkopf warnt.
            w2u_remote_list "$_Base" "$_Rel" > "$_ListFile" < /dev/null
            _AtTop=0
            [ -n "$_Rel" ] || _AtTop=1
            _EntryCnt=0
            while IFS="$_Tab" read -r _Type _Name; do
                [ -n "$_Name" ] || continue
                # Ausgeschlossenes zaehlt nicht mit: ein Ordner, in dem NUR
                # Ausgeschlossenes liegt, wird so selbst ein Arbeitspaket
                # (der Worker legt ihn an, mit demselben Filter).
                if [ "${#_DecRPat[@]}" -gt 0 ] && w2u_decomp_excluded "$_Name" "$_Type" "$_AtTop"; then
                    continue
                fi
                _EntryCnt=$((_EntryCnt + 1))
                if [ -n "$_Rel" ]; then
                    _Path="$_Rel/$_Name"
                else
                    _Path="$_Name"
                fi
                if [ "$_Type" = "d" ]; then
                    printf '%s\n' "$_Path" >> "$_Next"
                    _AnyDir=1
                else
                    printf '%s\n' "$_Path" >> "$_OutFile"
                fi
            done < "$_ListFile"

            # Leerer Ordner: haette keine Kinder, muss selbst Arbeitspaket bleiben.
            if [ "$_EntryCnt" -eq 0 ] && [ -n "$_Rel" ]; then
                printf '%s\n' "$_Rel" >> "$_OutFile"
            fi
        done < "$_Cur"

        # Keine Unterordner mehr auf dieser Ebene: alle Eintraege aus $_Cur sind
        # oben vollstaendig expandiert worden. Die Trunkierung ist PFLICHT, nicht
        # Aufraeumen - ohne sie stuenden die gerade expandierten Verzeichnisse
        # beim Schluss-Flush ZUSAETZLICH zu ihren eigenen Dateien in der
        # Arbeitsliste, und jede dieser Dateien wuerde doppelt uebertragen.
        # Gepinnt durch Fall E samt exaktem Count-Assert (der Mengenvergleich
        # allein wuerde die Ueberdeckung wegnormalisieren).
        if [ "$_AnyDir" -eq 0 ]; then
            : > "$_Cur"
            break
        fi

        local _NextCnt
        _NextCnt="$(grep -c . "$_Next" || true)"
        mv "$_Next" "$_Cur"
        _CurCnt="$_NextCnt"
        if [ "$_NextCnt" -gt "$_MaxItems" ]; then
            # Achtung fuer spaetere Tasks: _MaxItems bremst nur die WEITERE
            # Expansion, es begrenzt NICHT das Ergebnis. Diese Ebene wandert
            # gleich vollstaendig in die Arbeitsliste - die Vollstaendigkeit
            # verlangt es. Die Arbeitsliste kann also mehr als _MaxItems
            # Eintraege haben; wer damit rechnet, rechnet falsch.
            w2u_warn "Ebene mit $_NextCnt Eintraegen ueberschreitet _MaxItems=$_MaxItems - keine weitere Expansion, diese Ebene wird aber VOLLSTAENDIG als Arbeitspakete uebernommen"
            break
        fi
    done

    # Restliche, nicht expandierte Ordner sind Arbeitspakete. Das ist die Zeile,
    # die den gesamten Rest des Baums in die Arbeitsliste bringt - ein
    # verschluckter Fehler hier ergaebe eine Arbeitsliste ohne jedes verbliebene
    # Verzeichnis, und zwar mit rc 0.
    #
    # Deshalb wird grep-rc 1 ("keine Treffer", hier legitim: $_Cur kann leer sein
    # oder nur den Wurzel-Marker enthalten) NICHT mit rc >1 ("Fehler")
    # verschmolzen, und stderr wird nicht nach /dev/null geworfen. Genau diese
    # Verschmelzung ist der Fehler, gegen den Task 3 gehaertet wurde.
    # w2u_die statt nur errexit, weil errexit in gesourcten Test-Shells nicht
    # aktiv ist - ohne den expliziten Abbruch fiele der Fehler dort durch.
    #
    # Reichweite, an /usr/bin/grep (BSD) nachgemessen: fehlende Datei, unlesbare
    # Datei und Verzeichnis liefern rc 2 und werden gefangen; "kein Treffer"
    # liefert rc 1 und wird durchgelassen. NICHT unterscheidbar ist ein
    # Fehlschlag der Umleitung selbst - die Shell meldet dafuer ebenfalls rc 1.
    # Diesen Fall deckt "> $_OutFile" ganz oben ab: schlaegt es fehl, endet der
    # Lauf unter dem set -e aus main() bereits dort, lange vor dieser Zeile.
    grep -v '^$' "$_Cur" >> "$_OutFile" || [ $? -eq 1 ] || w2u_die "Schluss-Flush der Restqueue fehlgeschlagen - Arbeitsliste waere unvollstaendig"

    # Kein nachtraeglicher "Clean"-Schritt: leere Zeilen koennen in $_OutFile gar
    # nicht entstehen (jedes printf steht hinter -n-Pruefung auf _Name bzw. _Rel,
    # und der Flush oben filtert '^$' bereits weg), Duplikate ebenso wenig (ein
    # expandiertes Verzeichnis wird per mv/Trunkierung aus $_Cur entfernt).
    # Ein No-Op, der das fertige Ergebnis per mv ueberschreibt und dabei hinter
    # "|| true" Fehler verschluckt, waere reines Risiko ohne Funktionsgewinn.
}

# Buendelt Arbeitspakete zu Chunks (Spec 5.5).
# Eine feste Chunkgroesse waere falsch: 308 Pakete ergaeben nur 4 Chunks fuer
# 8 Worker. Ziel ist deutlich mehr Chunks als Worker, damit xargs etwas zu
# verteilen hat.
#
# split-Suffixlaenge und rc-Pruefung (Review nach Task 5): BSD split vergibt
# ohne "-a" nur 2 Buchstaben Suffix (aa..zz, 676 Dateien) und bricht danach mit
# "too many files" (rc 65) ab - laesst die bereits geschriebenen 676 Chunks
# aber stehen. Ohne rc-Pruefung wuerde "ls" diesen unvollstaendigen Chunk-Satz
# trotzdem einsammeln und der Rest der Arbeitsliste ginge STILL verloren -
# nachgemessen: 700 Arbeitspakete bei Chunkgroesse 1 ergaben nur 676 Dateien,
# 24 Pakete fehlten, rc 65 kam zurueck und wurde nur bisher nicht geprueft. Im
# Zielprojekt ist stiller Datenverlust der einzige nicht behebbare Fehler, weil
# die Windows-Quelle nach dem Transfer verschrottet wird. "-a 4" hebt die
# Grenze auf 456.976 Dateien an, ersetzt aber NICHT die rc-Pruefung: split kann
# auch aus anderen Gruenden scheitern (z.B. voller Zieldatentraeger), und jeder
# unbemerkte Fehlschlag hier bedeutet fehlende Dateien am Ziel. Der rc wird
# direkt an "split" gehaengt (kein Pipe, keine Command-Substitution dazwischen),
# damit er nicht verlorengeht.
w2u_chunk() {
    local _WorkFile="$1" _ChunkDir="$2" _PMaxLocal="$3" _ListOut="$4"
    local _Total _Divisor _Size _Rc
    _Total="$(grep -c . "$_WorkFile")" || [ $? -eq 1 ] || w2u_die "Arbeitsdatei $_WorkFile nicht lesbar"
    [ "$_Total" -gt 0 ] || w2u_die "keine Arbeitspakete - ist der Quellpfad richtig?"
    _Divisor=$((_ThresholdFactor * _PMaxLocal))
    _Size=$(( (_Total + _Divisor - 1) / _Divisor ))
    [ "$_Size" -gt "$_ChunkMax" ] && _Size="$_ChunkMax"
    rm -f "$_ChunkDir"/chunk.*
    _Rc=0
    split -a 4 -l "$_Size" "$_WorkFile" "$_ChunkDir/chunk." || _Rc=$?
    [ "$_Rc" -eq 0 ] || w2u_die "split fehlgeschlagen (rc $_Rc) - Chunks waeren unvollstaendig"
    ls "$_ChunkDir"/chunk.* > "$_ListOut"
    # Registrierung an der ENTSTEHUNGSSTELLE, nicht beim Aufrufer: der
    # Abschlussbericht (Task 8) gleicht die Ergebniszeilen gegen genau diese
    # Liste ab, und ein Aufrufer, der die Zuweisung vergisst, haette einen
    # Bericht ohne Vergleichsmassstab. ANNAHME: es gibt hoechstens eine gueltige
    # Chunkliste je Lauf (ein spaeterer w2u_chunk-Aufruf ueberschreibt die
    # Registrierung, so wie er die Chunks selbst neu erzeugt). WAS SIE BRICHT:
    # zwei parallele Zerlegungen in einem Prozess - gaebe es die, muesste der
    # Bericht mehrere Listen kennen. Wird diese Zeile entfernt, meldet
    # w2u_report FAIL ("Ergebniszeilen ohne bekannte Chunkliste"), nie PASS.
    _ChunkListFile="$_ListOut"
    w2u_log "$_Total Arbeitspakete, $_Size je Chunk, $(grep -c . "$_ListOut") Chunks"
}

# Issue #17: Zerlegung nach Bytes. Die Zeilen-Zerlegung (w2u_chunk) kennt keine
# Groessen: wenige riesige Ordner ergaben im Ernstfall 29 Chunks zu je 4
# Ordnern, und am Ende lief eine Stunde lang ein einziger rsync. Liegt das
# Listing des Vorlaufs "neu zuerst" vor (rsync -r --list-only der ganzen Quelle
# mit Groessen, mit denselben Ausschluessen), wird
#  1. jedes Arbeitspaket, das groesser ist als die Zielgroesse T, durch seine
#     Kinder ersetzt - so tief wie noetig, bis alles <= T ist oder eine Datei;
#  2. nach Bytes gepackt: Chunks bis T Bytes und _ByteChunkLines Eintraege,
#     groesste zuerst (sie starten frueh, statt den Schluss zu bilden). Die
#     ersten Chunks dienen der Auto-Messung und sind deshalb mittelgross statt
#     die groessten - eine Messrunde auf den groessten dauerte sonst ewig - und
#     hoechstens _ProbeChunkMax gross (Issue #18, siehe unten).
# Dazu die Bytetabelle $_TmpDir/chunks.bytes fuer die Restzeit nach Bytes.
# Abdeckung: --files-from mit einem Ordner holt ihn rekursiv; ein Ordner,
# ersetzt durch ALLE seine Kinder (auch leere Unterordner), deckt dasselbe ab.
# Was das Listing nicht kennt (seither entstanden), bleibt im ungeteilten
# Paket - oder holt der Sweep, der mit dem echten Filter ueber alles laeuft.
# Arbeitspakete, die im Listing fehlen, bleiben als eigene Pakete erhalten.
# rc 1 = kein brauchbares Listing: der Aufrufer nimmt w2u_chunk.
w2u_chunk_bytes() {
    local _WorkFile="$1" _Listing="$2" _ChunkDir="$3" _ListOut="$4" _Sized="$_TmpDir/sized.pkg" _Rc=0 _Info
    local _BytesOut="$_TmpDir/chunks.bytes" _KOut="$_TmpDir/probechunks.n" _ProbeN=0 _P _K=""
    # Bytetabelle fuer die Restzeit (Issue #18): auf JEDEM rc-1-Pfad weg, sonst
    # fuehrte eine alte oder halbe Tabelle die Zeilen-Zerlegung in die Irre.
    rm -f "$_BytesOut" "$_KOut"
    [ -s "$_Listing" ] || return 1
    _Info="$(awk -v _WorkF="$_WorkFile" -v _Fac="$_ByteChunkFactor" -v _PMax="$_PMax" \
                 -v _Min="$_ByteChunkMin" -v _Out="$_Sized" '
        function nm(   n) {
            n = $0
            sub(/^[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ /, "", n)
            if (substr($1, 1, 1) == "l") sub(/ -> .*$/, "", n)
            return n
        }
        function sz(   v) { v = $2; gsub(/[^0-9]/, "", v); return v + 0 }
        function parent(p,   i) { i = match(p, /\/[^\/]*$/); return i ? substr(p, 1, i - 1) : "" }
        BEGIN {
            while ((getline _L < _WorkF) > 0) if (_L != "") inW[_L] = 1
            close(_WorkF)
        }
        # Durchgang 1: Groesse je Ordner (Summe aller Dateien darunter).
        FNR == NR {
            t = substr($1, 1, 1); n = nm()
            if (n == "." || n == "") next
            if (t == "d") { isDir[n] = 1; next }
            v = (t == "-") ? sz() : 0
            total += v
            q = parent(n)
            while (q != "") { dsz[q] += v; q = parent(q) }
            next
        }
        FNR == 1 {
            if (total <= 0) exit 3
            T = total / (_Fac * _PMax)
            if (T < _Min) T = _Min
        }
        # Durchgang 2: Pakete auswaehlen.
        {
            t = substr($1, 1, 1); n = nm()
            if (n == "." || n == "") next
            # naechstes Arbeitspaket ueber (oder gleich) n
            w = n
            while (w != "" && !(w in inW)) w = parent(w)
            if (w == "") next
            v = (t == "d") ? dsz[n] + 0 : (t == "-" ? sz() : 0)
            split_n = (t == "d" && dsz[n] > T)
            if (w == n) {
                seen[w] = 1
                if (!split_n) print v "\t" n > _Out
                next
            }
            # alle Ordner von w bis zum Elternordner von n muessen zerlegt sein
            q = parent(n); ok = 1
            while (1) { if (!(dsz[q] > T)) { ok = 0; break } ; if (q == w) break; q = parent(q) }
            if (ok && !split_n) print v "\t" n > _Out
        }
        END {
            if (total <= 0) exit 3
            for (w in inW) if (!(w in seen)) print 0 "\t" w > _Out
            # %.0f statt %d: mawk kappt %d bei 2^31 - Terabytes waeren 2 GB.
            printf "%.0f %.0f\n", total, T
        }
    ' "$_Listing" "$_Listing")" || _Rc=$?
    if [ "$_Rc" -ne 0 ] || [ ! -s "$_Sized" ]; then
        return 1
    fi
    rm -f "$_ChunkDir"/chunk.*
    # Zahl der Messchunks: 2*P je Messrunde, P = 2, 4, 8 bis _PMax (w2u_autotune
    # nimmt je Runde "head -n 2P" der Restliste). _PMax 8 -> 28, 4 -> 12, 1 -> 0.
    for _P in 2 4 8; do
        if [ "$_P" -le "$_PMax" ]; then
            _ProbeN=$((_ProbeN + 2 * _P))
        fi
    done
    # Groesste zuerst. Die Messrunden laufen auf den ersten _ProbeN Chunks:
    # - Zielgroesse T <= _ProbeChunkMax: wie bisher _ProbeN Chunks aus der Mitte.
    # - T > _ProbeChunkMax (Issue #18: auf 18-GB-Chunks dauerte die Messung
    #   Stunden): eigene Messchunks aus Paketen mit 0 < Groesse <= _ProbeChunkMax,
    #   ab dem Byte-Median dieses Pools (nach Bytegewicht mittelgross - nicht nur
    #   grosse Dateien, nicht nur Kleinstdateien), nie groesser als
    #   _ProbeChunkMax. Danach der Rest wie bisher. 0-Byte-Pakete (leere Ordner,
    #   Symlinks, unbekannte) gehoeren nicht in den Pool - sie gaeben Messchunks
    #   ohne Messwert. Einzelne Dateien > _ProbeChunkMax bleiben ganze Pakete.
    # Je Chunk eine Zeile "chunkname<TAB>bytes" nach _BytesOut (Restzeit).
    sort -t "$(printf '\t')" -k1,1nr "$_Sized" | awk -F '\t' -v _T="${_Info#* }" -v _Max="$_ByteChunkLines" \
        -v _Dir="$_ChunkDir" -v _Pre="${_SrcPrefix:+$_SrcPrefix/}" -v _Probe="$_ProbeN" \
        -v _Cap="$_ProbeChunkMax" -v _BytesOut="$_BytesOut" -v _KOut="$_KOut" '
        function close_chunk() { if (cn > 0) { nC++; lines[nC] = buf; bytes[nC] = cb }; buf = ""; cn = 0; cb = 0 }
        function add(i) { buf = buf _Pre nm[i] "\n"; cn++; cb += sz[i] }
        {
            np++
            sz[np] = $1 + 0
            p = $0; sub(/^[^\t]*\t/, "", p)
            nm[np] = p
        }
        END {
            K = 0
            if (_T + 0 > _Cap + 0 && _Probe > 0) {
                pn = 0; psum = 0
                for (i = 1; i <= np; i++) {
                    if (sz[i] > 0 && sz[i] <= _Cap + 0) { pool[++pn] = i; psum += sz[i] }
                }
                if (pn > 0) {
                    # Start beim Byte-Median: erste Stelle, an der die kumulierte
                    # Poolsumme (von gross nach klein) die Haelfte erreicht.
                    st = pn; c = 0
                    for (i = 1; i <= pn; i++) {
                        c += sz[pool[i]]
                        if (c * 2 >= psum) { st = i; break }
                    }
                    # ab Start nach hinten, dann vom Poolanfang bis vor Start
                    for (q = 0; q < pn; q++) {
                        i = pool[((st - 1 + q) % pn) + 1]
                        if (cn > 0 && (cb + sz[i] > _Cap + 0 || cn >= _Max)) {
                            close_chunk()
                            K++
                            if (K >= _Probe) break
                        }
                        add(i)
                        used[i] = 1
                    }
                    if (cn > 0) { close_chunk(); K++ }
                }
            }
            for (i = 1; i <= np; i++) {
                if (i in used) continue
                add(i)
                if (cb >= _T || cn >= _Max) close_chunk()
            }
            close_chunk()
            # Reihenfolge: mit eigenen Messchunks diese zuerst, dann der Rest
            # absteigend. Sonst wie bisher: Messrunden aus der Mitte (nach
            # Groesse sortiert ist 1..nC absteigend), dann der Rest absteigend.
            k = 0
            if (K == 0 && nC > 2 * _Probe) {
                m = int(nC / 2) - int(_Probe / 2)
                for (i = m; i < m + _Probe; i++) { ord[++k] = i; usedC[i] = 1 }
            }
            for (i = 1; i <= nC; i++) if (!(i in usedC)) ord[++k] = i
            for (j = 1; j <= k; j++) {
                b = sprintf("chunk.b%06d", j)
                f = _Dir "/" b
                printf "%s", lines[ord[j]] > f
                close(f)
                printf "%s\t%.0f\n", b, bytes[ord[j]] > _BytesOut
                print f
            }
            close(_BytesOut)
            if (_T + 0 > _Cap + 0) print K > _KOut
        }
    ' > "$_ListOut" || _Rc=$?
    if [ "$_Rc" -ne 0 ] || [ ! -s "$_ListOut" ]; then
        rm -f "$_BytesOut" "$_KOut"
        return 1
    fi
    _ChunkListFile="$_ListOut"
    if [ -s "$_KOut" ]; then
        _K="$(cat "$_KOut")"
    fi
    if [ -n "$_K" ]; then
        w2u_log "Zerlegung nach Bytes: $(grep -c . "$_Sized") Pakete, $(grep -c . "$_ListOut") Chunks zu etwa $(( ${_Info#* } / 1048576 )) MB (gesamt $(( ${_Info% *} / 1048576 )) MB), davon $_K Messchunks zu hoechstens $(( _ProbeChunkMax / 1048576 )) MB"
        if [ "$_K" -lt "$_ProbeN" ]; then
            w2u_log "nur $_K Messchunks <= $(( _ProbeChunkMax / 1048576 )) MB - spaetere Messrunden laufen auf normalen Chunks"
        fi
    else
        w2u_log "Zerlegung nach Bytes: $(grep -c . "$_Sized") Pakete, $(grep -c . "$_ListOut") Chunks zu etwa $(( ${_Info#* } / 1048576 )) MB (gesamt $(( ${_Info% *} / 1048576 )) MB)"
    fi
    return 0
}

# Uebertraegt einen Chunk (Spec 5.5), mit Retry bis Exit 0 oder _MaxRetry.
#  -W  : Erstkopie, jede Datei ist neu - Delta-Algorithmus kostet nur CPU
#  -l  : Symlinks als Symlinks. NIEMALS -L, das folgt NTFS-Junctions in Schleifen
#  kein -a: -a zieht -pog mit, und Cygwin-Rechte sind synthetisch
#  kein -z: im LAN ist die CPU das Limit, nicht die Leitung
#
# Kein "set +e" / "set -e" um den rsync-Aufruf. Ein abschliessendes "set -e"
# schaltete errexit auch in einer Shell ein, die pull.sh nur gesourct hat
# (W2U_LIB_ONLY=1) - unabhaengig vom vorherigen Zustand. Genau diese Leck-Klasse wurde in Task 1 gefunden und ist der
# Grund, warum "set -euo pipefail" heute die erste Anweisung in main() ist,
# nicht im Dateikopf. Eine Funktion darf die Shell-Optionen ihres Aufrufers
# nicht veraendern. Stattdessen dasselbe Muster wie in w2u_remote_list
# (Task 3): "cmd || _Rc=$?" haelt den Aufruf unter set -e am Leben, ohne
# irgendeine Shell-Option anzufassen. _Rc wird VOR jedem Versuch neu auf 0
# gesetzt - sonst ueberlebte der rc eines fehlgeschlagenen Versuchs in die
# Log-Zeile eines spaeter doch noch erfolgreichen Versuchs, weil
# "cmd || _Rc=$?" bei Erfolg _Rc unangetastet laesst.
#
# Ein rsync-Aufruf, nicht zwei fast identische in
# if/else - genau die Art verbatim duplizierter Logik, die stillschweigend
# auseinanderlaeuft, sobald spaeter nur ein Zweig eine Option dazubekommt.
# Die Argumentliste wird einmal als Array aufgebaut (bash 3.2 kann Arrays)
# und einmal aufgerufen. Das Array ist hier nie leer (mindestens die festen
# Basis-Optionen stehen immer drin), die "${_Args[@]}"-bei-leerem-Array-Falle
# unter set -u betrifft diese Funktion also nicht.
#
# Gibt IMMER 0 zurueck: ein einzelner fehlgeschlagener Chunk darf einen Lauf
# von mehreren hundert GB nicht abbrechen. Der Fehler ist ausschliesslich ueber
# die Ergebniszeile in $_ResultFile sichtbar (Name<TAB>rc<TAB>Versuche) - das
# macht diese Zeile zum einzigen Sicherheitsnetz. rc 23/24 ("manche Dateien
# konnten nicht uebertragen werden") sind auf der Windows-Seite die Signatur
# gesperrter/unlesbarer Dateien und werden hier unveraendert durchgereicht,
# nie verschluckt.
#
# Review-Haertung (Task 6, nach erster Abnahme):
#
# 1) "printf ... >> $_ResultFile" ist unter set -e (main()'s Konfiguration) ein
#    einfaches Kommando: schlaegt der Redirect fehl (Ergebnisverzeichnis nicht
#    beschreibbar o.ae.), reisst errexit die Shell ab, BEVOR "return 0" erreicht
#    wird - genau die Klasse Leck, gegen die der Absatz zu "set +e" oben
#    haertet, nur diesmal am Funktionsende statt am rsync-Aufruf. "|| w2u_log ..." haelt den Schreibfehler
#    selbst am Leben (dieselbe Ausnahme-Idiom wie ueberall sonst) UND macht ihn
#    sichtbar, statt eine verlorene Ergebniszeile spurlos verschwinden zu lassen.
#
# 2) _Rc startet nicht mehr bei 0, sondern bei einem Sentinel (255), der NUR ein
#    tatsaechlich gelaufener rsync-Versuch ueberschreiben kann. Bei "_MaxRetry=0"
#    oder einer while-Bedingung, die aus irgendeinem Grund nie eintritt, macht
#    keine Zeile "Chunk 0 Versuche" mehr wie ein Erfolg aussehen. _MaxRetry und
#    _RetryPause werden zusaetzlich vorab auf nichtnegative Ganzzahlen geprueft:
#    ein nicht-numerisches _RetryPause wuerde sonst "$((_RetryPause * _Try))" zu
#    einem Arithmetikfehler machen, der den GESAMTEN Lauf abbricht statt nur
#    diesen einen Chunk als Fehler zu protokollieren - lieber hier laut und
#    kontrolliert per w2u_die scheitern (ein Konfigurationsfehler, kein
#    Transferfehler) als spaeter unkontrolliert crashen oder falsch gruen sein.
#
# 3) --timeout steht jetzt immer im argv (openrsync-erlaubt) - ohne Timeout
#    wird aus einem haengenden Daemon ein Haenger statt eines Retries, und genau
#    das hebt den Sinn der ganzen Schleife auf.
#
# 4) Jeder Versuch bekommt sein EIGENES Logfile ($_Name.$_Try.log) statt eines
#    gemeinsamen, das jeder neue Versuch ueberschreibt. rc 23/24 listen genau die
#    gesperrten/unlesbaren Dateinamen, die diese Aufgabe ueberhaupt erst
#    interessant machen - verliert Versuch 2 das Log von Versuch 1, ist diese
#    Diagnose weg, und es gibt kein zweites Hinsehen: die Windows-Quelle wird
#    nach dem Transfer verschrottet.
#
# 5) Ein Chunkname mit TAB oder Zeilenumbruch wuerde die einzige Stelle
#    zerstoeren, an der ein Fehlschlag je sichtbar wird ($_ResultFile). Aktuell
#    von "split" (chunk.aaaa) strukturell nicht erzeugbar, aber der Guard ist
#    billig gekauft gegen jeden kuenftigen Aufrufer, der das nicht mehr
#    garantiert.
w2u_run_chunk() {
    local _ChunkFile="$1"
    local _Name _Try=1 _Rc=255 _LogName
    _Name="$(basename "$_ChunkFile")"
    # Der Vorlauf "neue Dateien zuerst" zerlegt in dieselben Namen (chunk.aaaa
    # ...) wie die Hauptphase - ohne eigenes Praefix ueberschriebe die eine die
    # Logs der anderen. Die Ergebniszeile behaelt den Chunknamen.
    _LogName="$_Name"
    case "$_ChunkFile" in
        */newchunks/*) _LogName="neu-$_Name" ;;
    esac

    # ACHTUNG: "$(printf '\n')" waere hier eine Falle - Kommandosubstitution
    # entfernt ALLE abschliessenden Newlines, das Ergebnis ist eine leere
    # Zeichenkette und das Pattern wuerde zu "**" (passt auf ALLES). Deshalb
    # ein echter eingebetteter Zeilenumbruch statt printf-Substitution.
    local _Tab _Nl
    _Tab="$(printf '\t')"
    _Nl="
"
    case "$_Name" in
        *"$_Tab"*|*"$_Nl"*)
            w2u_die "Chunkname enthaelt TAB oder Zeilenumbruch, wuerde \$_ResultFile zerstoeren: '$_Name'"
            ;;
    esac
    case "$_MaxRetry" in
        ''|*[!0-9]*) w2u_die "_MaxRetry ist keine nichtnegative Ganzzahl: '$_MaxRetry'" ;;
    esac
    case "$_RetryPause" in
        ''|*[!0-9]*) w2u_die "_RetryPause ist keine nichtnegative Ganzzahl: '$_RetryPause'" ;;
    esac
    # Quelle und Ziel der PARALLELEN Phase, nicht _SrcUrl/_DstRoot. Warum, steht
    # im Kopf bei _SrcRoot: mit einer Unterpfad-URL findet der Daemon die
    # Eintraege aus --files-from nicht und uebertraegt NICHTS - unter openrsync
    # sogar mit rc 0. Ein Worker ohne diese beiden Werte darf deshalb gar nicht
    # erst rsync aufrufen: er wuerde eine Ergebniszeile schreiben, die wie
    # Erfolg aussieht. Leer heisst hier "der Aufrufer hat die parallele Phase
    # nicht vorbereitet" - ein Programmierfehler, kein Transferfehler.
    [ -n "$_ParSrc" ] || w2u_die "w2u_run_chunk ohne _ParSrc aufgerufen (Modulwurzel fehlt)"
    [ -n "$_ParDst" ] || w2u_die "w2u_run_chunk ohne _ParDst aufgerufen (Ziel der parallelen Phase fehlt)"

    local _Args
    # Kein --stats: seine Ausgabe wird nirgends gelesen (die Messung laeuft
    # ueber "du -sk" am Ziel, weil openrsync und GNU rsync verschiedene
    # Stats-Formate schreiben - siehe w2u_autotune). Eine Option, die im argv
    # steht und deren Ausgabe niemand auswertet, ist ein Versprechen an den
    # naechsten Leser, das nicht gehalten wird.
    _Args=( -rlt -W --partial --numeric-ids "--timeout=$_RsyncTimeout" )
    w2u_xfer_args
    [ -n "$_ExcludeFrom" ] && _Args=( "${_Args[@]}" "--exclude-from=$_ExcludeFrom" )
    _Args=( "${_Args[@]}" "--files-from=$_ChunkFile" )

    while [ "$_Try" -le "$_MaxRetry" ]; do
        _Rc=0
        "$_RsyncBin" "${_Args[@]}" "${_ParSrc%/}/" "${_ParDst%/}/" > "$_LogDir/$_LogName.$_Try.log" 2>&1 || _Rc=$?
        [ "$_Rc" -eq 0 ] && break
        # Abbruch von aussen (Issue #14): rsync beendet sich auf SIGINT/SIGTERM
        # mit rc 20, stirbt also nicht AM Signal - die Huelle haelt es sonst fuer
        # einen gewoehnlichen Fehlschlag und wiederholt. 129/130/143: rsync
        # selbst starb an HUP/INT/TERM. Keine Wiederholung, keine Ergebniszeile
        # (der Chunk gilt als nicht uebertragen), und Exit 255 haelt xargs an:
        # es liest danach keine weiteren Chunks. 137 (SIGKILL, z.B. OOM) zaehlt
        # bewusst NICHT dazu - das soll wiederholt werden.
        case "$_Rc" in
            20|129|130|143)
                printf '%s\t%s\n' "$_Name" "$_Rc" >> "${_ResultFile}.abort" 2>/dev/null
                exit 255
                ;;
        esac
        [ "$_Try" -lt "$_MaxRetry" ] && sleep $((_RetryPause * _Try))
        _Try=$((_Try + 1))
    done
    [ "$_Try" -gt "$_MaxRetry" ] && _Try="$_MaxRetry"

    # Dieses ">>" laeuft aus bis zu _PMax parallelen Prozessen gleichzeitig und
    # ist die EINZIGE Stelle, an der ein fehlgeschlagener Chunk sichtbar wird.
    # Nachgemessen, nicht angenommen (Zahlen im Task-7-Report): der parallele
    # Append haelt.
    #
    # ANNAHME: Zeilenlaenge deutlich unter 1 KB (real 19-23 Byte, gemessene
    # Grenze 1024) und $_ResultFile auf einem LOKALEN Dateisystem.
    # WAS SIE BRICHT: ein aufgeblaehtes Zeilenformat, oder $_ResultFile auf
    # einer SMB-/NFS-Freigabe - moeglich, weil _LogDir per Vorgabe unter dem
    # Zielverzeichnis entsteht und das Ziel ein Mount sein kann. Dann gehoert je
    # Chunk eine eigene Ergebnisdatei her.
    # Oberhalb der Grenze bleiben Zeilen- UND Byteanzahl korrekt, nur der Inhalt
    # ist vermischt - eine Pruefung, die zaehlt, ist dafuer blind. Der Test
    # prueft deshalb das Format jeder Zeile.
    printf '%s\t%s\t%s\n' "$_Name" "$_Rc" "$_Try" >> "$_ResultFile" \
        || w2u_log "WARNUNG: Ergebniszeile fuer $_Name konnte nicht geschrieben werden (rc/Versuche: $_Rc/$_Try)"
    return 0
}

# Arbeitet eine Chunkliste mit <jobs> parallelen Prozessen ab (Spec 5.5).
# Messwerte zu allen unten genannten xargs-Eigenschaften: Task-7-Report.
#
# "xargs -a DATEI" gibt es auf BSD nicht. stdin wird deshalb EXPLIZIT aus der
# Liste umgeleitet, und das ist der eigentliche Punkt: xargs darf nie das
# GEERBTE stdin lesen, beim Start ueber "curl | bash" ist das der Skript-Stream
# selbst.
#
# Hier entsteht die Prozessgrenze, auf die sich das Fail-Fast in w2u_run_chunk
# stuetzt. Sie haelt, solange drei Dinge stimmen:
#   a) je Chunk EIN eigener Prozess ("-I {}" = ein Argument je Aufruf), ein
#      w2u_die im Worker ist damit "exit 1" nur DIESES Prozesses;
#   b) xargs macht nach einem Kind mit rc 1 weiter. NICHT so bei rc 255 und bei
#      Signal-Tod - da hoert xargs auf, die Liste weiterzulesen. w2u_run_chunk
#      fuehrt intern den Sentinel 255, gibt aber IMMER 0 zurueck; wer daraus je
#      "return $_Rc" macht, bricht damit den ganzen Lauf ab;
#   c) der rc von xargs wird abgefangen. Ohne "|| _Rc=$?" risse errexit aus
#      main() den GESAMTEN Transfer ab, sobald ein Worker stirbt - genau das,
#      was die Grenze verhindern soll, nur eine Ebene hoeher.
#
# Exportiert wird, was der Rumpf von w2u_run_chunk braucht - abgeleitet, nicht
# geschaetzt. Eine fehlende Funktion ist im Kind "command not found" (rc 127)
# und KEIN exit: die Ausfuehrung liefe hinter dem Guard weiter und der kaputte
# Chunk bekaeme eine Ergebniszeile, die wie erledigt aussieht.
#
# "-S 4096": BSD-xargs begrenzt die "-I"-Ersetzung per Vorgabe auf 255 Byte und
# bricht darueber die GANZE restliche Liste ab. Erreichbar ueber den Pfad des
# Arbeitsverzeichnisses (der Chunkname ist kurz), und wo $_TmpDir liegt,
# entscheidet main(). 4096 ist das Vierfache von PATH_MAX - ein einzelner
# absoluter Pfad kann die Grenze damit strukturell nicht mehr reissen.
#
# Diese Option gibt es aber NUR bei BSD/macOS. GNU-findutils-xargs kennt kein
# "-S" ueberhaupt und bricht schon am Optionen-Parsen ab ("xargs: invalid
# option -- 'S'"), also BEVOR ein einziger Worker startet - auf jedem
# GNU/Linux-Ziel, das das README zusagt, waere kein Chunk uebertragen worden.
# GNU hat die 255-Byte-Grenze der "-I"-Ersetzung nicht, braucht die Option also
# auch nicht. Deshalb wird sie GEMESSEN statt angenommen: ein Probelauf mit
# genau dieser Option entscheidet, ob sie ins argv kommt.
#
# Das Ergebnis wird NICHT zwischengespeichert. Ein Cache waere genau dann
# falsch, wenn er zaehlt (ein anderes xargs im PATH als beim ersten Aufruf),
# und die Kosten sind ein einzelner fork je PHASE - gegen einen Transfer von
# hunderten GB ist das nicht messbar. Getragen wird die Option in einem ARRAY,
# nicht in einer Variablen: eine leere Variable waere unter "set -u" ein leeres
# ARGUMENT ("xargs -P 4 '' -I {}") und damit ein Fehler statt einer
# Auslassung. Die "+"-Form der Expansion ist Pflicht - "${_Arr[@]}" auf einem
# leeren Array ist unter bash 3.2 mit set -u "unbound variable".
#
# "-I {}" bleibt in jedem Fall stehen: "-n 1" waere die naheliegende
# Alternative, zerlegt aber an Leerzeichen - und $TMPDIR (also der Pfad jedes
# Chunks) darf Leerzeichen enthalten.
#
# "${BASH:-bash}": das Umgebungsformat von "export -f" unterscheidet sich
# zwischen bash 3.2 (Apple) und 4.3+ (Homebrew). Startete ein Skript unter
# Homebrew-bash seine Worker mit /bin/bash, importierte das Kind die Funktionen
# nicht und kein einziger Chunk wuerde uebertragen. $BASH ist derselbe
# Interpreter wie der laufende und laesst die Frage nicht aufkommen.
# Beendet die Worker DIESES Laufs (erkannt am TMP-Pfad im argv, siehe
# w2u_stage_lock) samt ihrer rsync-Kinder.
w2u_kill_workers() {
    local _Pids
    _Pids="$(ps -ww -A -o pid= -o args= 2>/dev/null \
        | W2U_PAT="$_TmpDir" awk -v _Me="$$" 'index($0, ENVIRON["W2U_PAT"]) > 0 && $1 != _Me { printf "%s ", $1 }')" || _Pids=""
    [ -n "$_Pids" ] || return 0
    # shellcheck disable=SC2086
    kill -TERM $_Pids 2>/dev/null || true
    return 0
}

w2u_run_list() {
    local _ListFile="$1" _Jobs="$2" _Rc=0 _Missing="" _MissCnt=0 _Done=""
    local _XargsRepl
    # "-P 0" heisst bei BSD-xargs UNBEGRENZT viele Prozesse - auf einer Quelle
    # mit drehender Platte das Gegenteil dessen, was die Messung erreichen soll.
    case "$_Jobs" in
        ''|*[!0-9]*) w2u_die "Parallelitaet ist keine Ganzzahl: '$_Jobs'" ;;
    esac
    [ "$_Jobs" -ge 1 ] || w2u_die "Parallelitaet muss mindestens 1 sein (bekam $_Jobs; '-P 0' waere bei BSD-xargs unbegrenzt)"
    # "existiert nicht" und "ist leer" duerfen hier NICHT zusammenfallen. Leer
    # ist legitim (chunks.rest nach einer Messung, die alles verbraucht hat) und
    # bleibt still. Fehlend oder unlesbar ist ein Defekt - ein stiller rc 0
    # machte einen Lauf, der NICHTS uebertragen hat, von einem vollstaendigen
    # ununterscheidbar, und danach wird die Quelle verschrottet. Dieselbe
    # Verschmelzung wie in w2u_remote_list (Task 3) und beim head weiter unten.
    [ -e "$_ListFile" ] || w2u_die "Chunkliste $_ListFile existiert nicht - ein stiller rc 0 saehe hier aus wie 'nichts mehr zu tun'"
    [ -r "$_ListFile" ] || w2u_die "Chunkliste $_ListFile ist nicht lesbar"
    # Vervollstaendigt das Trio, das dieser Guard auseinanderhalten soll:
    # fehlend / kaputt / leer. Ein VERZEICHNIS an dieser Stelle existiert (-e),
    # ist lesbar (-r) und nicht leer (-s) - es kaeme also durch, und xargs
    # bekaeme null Chunks bei rc 0. Genau die Verwechslung, gegen die die
    # beiden Zeilen darueber stehen.
    [ -f "$_ListFile" ] || w2u_die "Chunkliste $_ListFile ist keine regulaere Datei - ein Verzeichnis kaeme sonst als 'leere Liste' durch"
    [ -s "$_ListFile" ] || return 0

    # _ParSrc/_ParDst statt _SrcUrl/_DstRoot: der Worker uebertraegt von der
    # MODULWURZEL aus (siehe w2u_run_chunk). Fehlten sie in dieser Liste, waeren
    # sie im Kind leer - dort gilt kein "set -u" - und der Guard in
    # w2u_run_chunk laesse jeden Chunk ohne Ergebniszeile scheitern.
    export _RsyncBin _ParSrc _ParDst _LogDir _ResultFile _MaxRetry _RetryPause _ExcludeFrom _RsyncTimeout _XChmod _XProto _XChown
    export -f w2u_run_chunk w2u_die w2u_log w2u_xfer_args
    # "$0" der Worker-Shell = "w2u-worker:<tmp>": damit steht das TMP-Verzeichnis
    # dieses Laufs im argv von XARGS SELBST (dessen Befehlsvorlage), nicht nur
    # in dem seiner Kinder. Ueberlebt xargs einen kill -9 des Hauptprozesses,
    # findet w2u_stage_lock es daran auch in der Luecke zwischen zwei Chunks.
    # Einmal je Phase nachsehen, ob dieses xargs "-S" kennt (siehe oben).
    # "true" statt eines echten Kommandos: der Probelauf darf nichts tun, nur
    # das Optionen-Parsen ausloesen. Ein fehlendes xargs (rc 127) landet
    # ebenfalls im GNU-Zweig - der echte Aufruf unten scheitert dann ohnehin,
    # und zwar sichtbar.
    _XargsRepl=( )
    if printf 'x\n' | xargs -S 4096 -I {} true >/dev/null 2>&1; then
        _XargsRepl=( -S 4096 )      # BSD: hebt die 255-Byte-Grenze der -I-Ersetzung
    fi                              # GNU: kennt -S nicht und hat die Grenze nicht
    rm -f "${_ResultFile}.abort"
    xargs -P "$_Jobs" ${_XargsRepl[@]+"${_XargsRepl[@]}"} -I {} "${BASH:-bash}" -c 'w2u_run_chunk "$1"' "w2u-worker:$_TmpDir" {} < "$_ListFile" || _Rc=$?
    # Ein Worker wurde von aussen abgebrochen (Issue #14). Kam das Signal auch
    # hier an (Ctrl-C, systemctl stop), hat der Trap den Lauf schon beendet.
    # Sonst (nur ein rsync bekam es): abbrechen statt mit dem Sweep einstroemig
    # weiterzumachen - als Dienst startet systemd neu, wieder parallel.
    if [ -s "${_ResultFile}.abort" ]; then
        # xargs wartet nach Exit 255 nicht auf die anderen Worker. Ohne
        # Dienst (keine cgroup, die systemd abraeumt) schrieben sie sonst
        # neben dem naechsten Lauf weiter.
        w2u_kill_workers
        w2u_die "rsync von aussen abgebrochen (Chunk/rc: $(head -n 1 "${_ResultFile}.abort" | tr '\t' '/')) - derselbe Aufruf setzt fort"
    fi
    if [ "$_Rc" -ne 0 ]; then
        w2u_warn "xargs endete mit rc $_Rc - w2u_run_chunk liefert sonst immer 0 (Abbruch von aussen ist oben behandelt), also ist mindestens ein Worker vorzeitig gestorben. Bei Signal-Tod (z.B. OOM) und bei Exit 255 liest xargs die Liste danach NICHT weiter."
        # Der Abgleich gehoert hierher und nirgendwo sonst: dies ist die einzige
        # Stelle, die beides in der Hand hat - die Eingabeliste und
        # $_ResultFile. Ohne ihn endete ein Lauf, dessen Chunkliste ab Minute
        # drei nie mehr angefasst wurde, mit rc 0 und ohne jede Spur, WELCHE
        # Chunks das waren. Ein Abschlussbericht spaeter hat den Bezug zu dieser
        # konkreten Liste nicht mehr.
        # "$_Done" statt "$_ResultFile" direkt, und Unterscheidung ueber
        # FILENAME statt ueber das uebliche "NR == FNR": beide Abkuerzungen
        # brechen genau dann, wenn die Ergebnisdatei LEER ist - und leer ist sie
        # in genau dem Fall, der hier am meisten zaehlt (xargs scheitert schon
        # am ersten Chunk). "NR == FNR" haelte dann jede Zeile der Chunkliste
        # fuer eine Ergebniszeile und meldete nichts als fehlend.
        _Done="$_ResultFile"
        [ -f "$_Done" ] || _Done="/dev/null"
        _Missing="$(awk -F'\t' -v _DoneFile="$_Done" '
            FILENAME == _DoneFile { _Seen[$1] = 1; next }
            { _N = $0; sub(/^.*\//, "", _N); if (_N != "" && !(_N in _Seen)) print _N }
        ' "$_Done" "$_ListFile")" || _Missing=""
        if [ -n "$_Missing" ]; then
            _MissCnt="$(printf '%s\n' "$_Missing" | grep -c .)" || [ "$?" -eq 1 ] || _MissCnt=0
        fi
        if [ "$_MissCnt" -gt 0 ]; then
            w2u_warn "$_MissCnt Chunk(s) aus $_ListFile haben KEINE Ergebniszeile, wurden also nicht (vollstaendig) uebertragen: $(printf '%s\n' "$_Missing" | head -n 20 | tr '\n' ' ')"
            [ "$_MissCnt" -gt 20 ] && w2u_warn "... und $((_MissCnt - 20)) weitere; die vollstaendige Liste ergibt sich aus $_ListFile abzueglich Spalte 1 von $_ResultFile"
        fi
    fi
    return 0
}

# Belegte KB am Ziel, oder eine LEERE Ausgabe, wenn sich das nicht ermitteln
# laesst. Bewusst kein "0" im Fehlerfall: 0 waere eine Zahl, mit der weiter
# gerechnet wuerde, und aus einem kaputten du wuerde ein Messwert.
# Gibt immer 0 zurueck - unter "set -euo pipefail" wuerde sonst ein
# fehlgeschlagenes du den Lauf abreissen.
w2u_dst_kb() {
    local _Kb
    # Waehrend der parallelen Phase liegt der Bestand im Zwischenordner
    # (_WorkRoot, Issue #7) - unter _DstRoot gibt es dann nichts zu messen.
    # -H: einem Symlink AUF DER KOMMANDOZEILE folgen - waehrend der Phase ist
    # <ziel>/NAME ein Link auf den Zwischenordner (der Herzschlag kennt
    # _WorkRoot nicht, er laeuft seit vor w2u_stage_in). Links im Baum bleiben
    # Links; GNU und BSD du kennen -H.
    _Kb="$(du -skH "${_WorkRoot:-$_DstRoot}" 2>/dev/null | awk 'NR == 1 { print $1 }')" || _Kb=""
    case "$_Kb" in
        ''|*[!0-9]*) _Kb="" ;;
    esac
    printf '%s\n' "$_Kb"
    return 0
}

# Anzahl bereits geschriebener Ergebniszeilen. Marke, um nach einer Probe-Runde
# GENAU deren Zeilen zu betrachten. Eine noch nicht existierende Ergebnisdatei
# ist VOR der ersten Runde legitim (0 Zeilen); danach ist sie es nicht mehr -
# das prueft der Aufrufer, nicht diese Funktion.
w2u_result_lines() {
    local _Cnt=0
    [ -n "$_ResultFile" ] || w2u_die "w2u_result_lines ohne gesetztes _ResultFile - ohne Ergebnisdatei gibt es kein Sicherheitsnetz"
    if [ -f "$_ResultFile" ]; then
        _Cnt="$(grep -c . "$_ResultFile")" || [ "$?" -eq 1 ] || w2u_die "Ergebnisdatei $_ResultFile nicht lesbar - Wiederholungen in einer Probe-Runde waeren nicht erkennbar"
    fi
    printf '%s\n' "$_Cnt"
    return 0
}

# Misst den Durchsatz bei steigender Parallelitaet (Spec 5.4) und gibt die
# gewaehlte Stufe auf stdout aus. Die Probe-Arbeit ist ECHTE Arbeit: was eine
# Runde uebertraegt, verschwindet aus der Restliste ($_TmpDir/chunks.rest) und
# wird nie ein zweites Mal uebertragen. Probe-Runden und Restliste ueberdecken
# die Ausgangsliste zu jedem Zeitpunkt exakt (im Test als sortierter
# Mengenvergleich gepinnt, nicht als Zeilenzahl - eine Summe kann Verlust und
# Duplikat nicht auseinanderhalten).
#
# Gemessen wird ueber "du -sk" am Ziel, NICHT ueber "--stats": openrsync
# schreibt "Total received: 636 B", GNU rsync "Total bytes received: 636" - zwei
# Formate, ein Messfehler mehr als noetig.
#
# WAS DIESE MESSUNG NICHT KANN - die Grenzen sind der Grund fuer die
# Brauchbarkeitsschranken weiter unten:
#
# 1) Jede Runde faehrt ANDERE Chunks (Probe-Arbeit muss echte Arbeit sein, also
#    ist ein kontrolliertes Experiment ausgeschlossen). Eine Stufe kann aus
#    Gruenden schneller aussehen, die mit Parallelitaet nichts zu tun haben.
#    Einziges Gegenmittel ist die Hoehe der Schwelle: 15 Prozent verlangen ein
#    deutliches Signal, kein knappes.
# 2) Die Wanduhr hat Sekundenaufloesung - siehe _ProbeMinSecs.
# 3) Eine Runde mit einer WIEDERHOLUNG enthaelt die Retry-Pause aus
#    w2u_run_chunk (produktiv bis _RetryPause * _MaxRetry Sekunden reiner
#    Schlaf) und misst dann eine gesperrte Windows-Datei statt Parallelitaet.
#    Erkannt an der Versuchszahl, NICHT am Exit-Code: rc 23/24 ist die
#    erwartete Signatur gesperrter Dateien (Spec 5.5), ein Filter darauf wuerde
#    fast jede Runde verwerfen.
#
# Regel in allen Faellen: eine Runde ohne belastbare Aussage wird als "nicht
# verwertbar" mit Grund protokolliert und liefert KEINEN Messwert - die Arbeit
# bleibt erledigt. Ohne verwertbare Runde kommt der Vorgabewert zurueck, im Log
# ausdruecklich als Vorgabe benannt. Eine falsche Zahl mit Messwert-Anmutung
# waere schlimmer als ein zugegebener Default.
w2u_autotune() {
    local _ListFile="$1"
    [ -n "$_TmpDir" ] || w2u_die "w2u_autotune ohne gesetztes _TmpDir aufgerufen"
    local _Rest="$_TmpDir/chunks.rest"
    local _Rc=0
    # _ProbeMinSecs ist nicht nur ein Schwellwert, sondern auch die Zusicherung,
    # dass unten NIE durch 0 geteilt wird: eine Runde wird erst verwertet, wenn
    # ihre Dauer diesen Wert erreicht. Bei 0 (oder einem Text) waere aus einem
    # Konfigurationsfehler mitten im Transfer ein roher Arithmetikfehler.
    case "$_ProbeMinSecs" in
        ''|*[!0-9]*) w2u_die "_ProbeMinSecs ist keine Ganzzahl: '$_ProbeMinSecs'" ;;
    esac
    [ "$_ProbeMinSecs" -ge 1 ] || w2u_die "_ProbeMinSecs muss mindestens 1 sein (bekam $_ProbeMinSecs) - sonst waere die Durchsatzrechnung eine Division durch 0"
    case "$_ProbeMinKb" in
        ''|*[!0-9]*) w2u_die "_ProbeMinKb ist keine Ganzzahl: '$_ProbeMinKb'" ;;
    esac
    case "$_PMax" in
        ''|*[!0-9]*) w2u_die "_PMax ist keine Ganzzahl: '$_PMax'" ;;
    esac
    [ "$_PMax" -ge 1 ] || w2u_die "_PMax muss mindestens 1 sein (bekam $_PMax)"
    [ -n "$_ResultFile" ] || w2u_die "w2u_autotune ohne gesetztes _ResultFile - ohne Ergebnisdatei ist nicht feststellbar, ob eine Runde Wiederholungen enthielt"

    # Wie in w2u_chunk: Altlasten aus einem vorherigen Lauf im selben
    # Arbeitsverzeichnis wuerden den Vollstaendigkeitsbeweis (Probe-Runden plus
    # Rest gegen Ausgangsliste) mit fremden Chunks fuellen.
    rm -f "$_TmpDir"/probe.*
    # Voraussetzung: $_ListFile ist NICHT $_TmpDir/chunks.rest (cp auf sich
    # selbst schlaegt fehl). Aufrufer ist w2u_run_all mit der Chunkliste.
    cp "$_ListFile" "$_Rest" || w2u_die "Restliste $_Rest konnte nicht angelegt werden"

    # Der Vorgabewert darf _PMax nicht ueberschreiten: bei _PMax=1 wird keine
    # Runde gefahren, und eine zurueckgegebene 2 waere eine Parallelitaet, die
    # die Konfiguration ausdruecklich ausschliesst.
    local _BestP=2 _BestRate=0 _Measured=0
    [ "$_PMax" -lt 2 ] && _BestP="$_PMax"
    local _P _Take _Round _Before="" _After _T0 _T1 _Dur _Kb _Rate
    local _LinesBefore _Retried _RetryKnown _Usable _Why _Threshold
    for _P in 2 4 8; do
        [ "$_P" -gt "$_PMax" ] && break
        _Take=$((2 * _P))
        _Round="$_TmpDir/probe.$_P"
        # rc pruefen, nicht nur die Groesse: eine leere Probe-Datei heisst
        # entweder "Restliste ist abgearbeitet" (Abbruchbedingung, voellig
        # normal) oder "head kam an die Restliste nicht heran" (Defekt). Ueber
        # "[ -s ]" allein sind die beiden nicht zu unterscheiden - genau die
        # Verwechslung, gegen die schon w2u_remote_list gehaertet wurde.
        _Rc=0
        head -n "$_Take" "$_Rest" > "$_Round" || _Rc=$?
        [ "$_Rc" -eq 0 ] || w2u_die "Restliste $_Rest nicht lesbar (head rc $_Rc) - eine leere Probe-Runde waere hier nicht von 'fertig' zu unterscheiden"
        [ -s "$_Round" ] || break

        # Die Chunks dieser Runde verlassen die Restliste, BEVOR sie laufen.
        # Kein "|| true" an tail: ein verschlucktes tail plus mv ersetzte die
        # Restliste durch eine leere oder halbe Datei - der komplette Rest des
        # Transfers waere still verschwunden, mit rc 0.
        _Rc=0
        tail -n +$((_Take + 1)) "$_Rest" > "$_Rest.next" || _Rc=$?
        [ "$_Rc" -eq 0 ] || w2u_die "Restliste konnte nicht fortgeschrieben werden (tail rc $_Rc) - Chunks wuerden still verschwinden"
        mv "$_Rest.next" "$_Rest" || w2u_die "Restliste konnte nicht ersetzt werden - Chunks wuerden still verschwinden"

        # Ein du je Runde statt zwei: zwischen dem Ende einer Runde und dem
        # Beginn der naechsten schreibt niemand ans Ziel, der Endwert IST also
        # der Anfangswert der Folgerunde. Auf einem Baum mit hunderttausenden
        # Dateien ist jedes gesparte "du -sk" spuerbar. Nur wenn der Vorwert
        # fehlt (erste Runde, oder ein du, das keine Zahl lieferte), wird neu
        # gemessen.
        [ -n "$_Before" ] || _Before="$(w2u_dst_kb)"
        _LinesBefore="$(w2u_result_lines)"

        _T0="$(date +%s)"
        w2u_run_list "$_Round" "$_P"
        _T1="$(date +%s)"
        _After="$(w2u_dst_kb)"

        _Dur=$((_T1 - _T0))
        [ "$_Dur" -lt 0 ] && _Dur=0
        # Nicht als eine Pipeline: scheitert dort das tail, ist der rc von
        # "kein Treffer" (grep 1) nicht zu unterscheiden, und die Runde galte
        # als wiederholungsfrei - der Guard waere gegenueber den drei anderen
        # Datei-Operationen hier invertiert. Fehlt die Ergebnisdatei nach einer
        # Runde ganz, ist nicht FESTSTELLBAR, ob wiederholt wurde; das ist
        # nicht dasselbe wie "es wurde nicht wiederholt".
        _Retried=0
        _RetryKnown=1
        if [ -f "$_ResultFile" ]; then
            _Rc=0
            tail -n +$((_LinesBefore + 1)) "$_ResultFile" > "$_TmpDir/runde.ergebnis" || _Rc=$?
            [ "$_Rc" -eq 0 ] || w2u_die "Ergebniszeilen der Probe-Runde nicht lesbar (tail rc $_Rc)"
            _Retried="$(cut -f3 "$_TmpDir/runde.ergebnis" | grep -cv '^1$')" \
                || [ "$?" -eq 1 ] || w2u_die "Versuchszahlen der Probe-Runde nicht lesbar"
        else
            _RetryKnown=0
        fi

        _Usable=1
        _Why=""
        _Kb=0
        if [ -z "$_Before" ] || [ -z "$_After" ]; then
            _Usable=0
            _Why="du lieferte am Ziel keine Zahl"
        else
            _Kb=$((_After - _Before))
        fi
        # Kein stilles Klemmen auf 0 bei negativem Delta: "0 KB" liest sich wie
        # "war schon alles da" und waere eine falsche Begruendung. Ein
        # schrumpfendes Ziel heisst, dass jemand anderes daran schreibt - dann
        # misst diese Runde etwas anderes als den Transfer.
        if [ "$_Usable" -eq 1 ] && [ "$_Kb" -lt 0 ]; then
            _Usable=0
            _Why="das Ziel ist waehrend der Runde um $((0 - _Kb)) KB geschrumpft - schreibt noch jemand anderes dorthin?"
        fi
        if [ "$_Usable" -eq 1 ] && [ "$_Dur" -lt "$_ProbeMinSecs" ]; then
            _Usable=0
            _Why="Runde dauerte nur ${_Dur}s, Mindestdauer ${_ProbeMinSecs}s - darunter kann die Sekundenaufloesung der Uhr keine 15 Prozent aufloesen"
        fi
        if [ "$_Usable" -eq 1 ] && [ "$_Kb" -lt "$_ProbeMinKb" ]; then
            _Usable=0
            _Why="nur ${_Kb} KB am Ziel dazugekommen, Mindestmenge ${_ProbeMinKb} KB - vermutlich war das meiste schon vorhanden"
        fi
        if [ "$_Usable" -eq 1 ] && [ "$_RetryKnown" -eq 0 ]; then
            _Usable=0
            _Why="nach der Runde existiert $_ResultFile nicht - ob wiederholt wurde, ist nicht feststellbar"
        fi
        if [ "$_Usable" -eq 1 ] && [ "$_Retried" -gt 0 ]; then
            _Usable=0
            _Why="$_Retried Chunk(s) mussten wiederholt werden - die Retry-Pausen stecken in der Wanduhr dieser Runde"
        fi

        _Before="$_After"

        if [ "$_Usable" -eq 0 ]; then
            w2u_log "Messung P=$_P: nicht verwertbar ($_Why). Die Arbeit dieser Runde bleibt erledigt, sie liefert nur keinen Messwert."
            continue
        fi

        # _Dur ist hier >= _ProbeMinSecs >= 1, die Division ist sicher.
        _Rate=$((_Kb / _Dur))
        _Measured=$((_Measured + 1))
        w2u_log "Messung P=$_P: ${_Rate} KB/s (${_Kb} KB in ${_Dur}s)"
        # "* 115 / 100" und nicht "+ _BestRate / 7": ein Siebtel sind 14,3
        # Prozent. Die Spec und die Logzeile sagen 15 - eine Schwelle, die
        # anders rechnet als sie sich meldet, ist beim Nachvollziehen einer
        # Entscheidung schlimmer als eine etwas andere Zahl.
        _Threshold=$((_BestRate * 115 / 100))
        if [ "$_Rate" -gt "$_Threshold" ]; then
            _BestRate="$_Rate"
            _BestP="$_P"
        else
            w2u_log "P=$_P bringt gegenueber P=$_BestP (${_BestRate} KB/s) keine 15 Prozent (noetig waeren mehr als ${_Threshold} KB/s) - Eskalation endet hier"
            break
        fi
    done

    # Drei Faelle, drei verschiedene Aussagen - der mittlere ist der, der sich
    # sonst als Messergebnis verkleiden wuerde: bei GENAU EINER verwertbaren
    # Runde gab es nichts zu vergleichen. _BestRate startet bei 0, die erste
    # verwertbare Runde gewinnt den Vergleich also immer, egal wie sie ausfiel.
    # Die Zahl ist dann trotzdem die beste verfuegbare - aber sie ist die Rate
    # der einzigen Runde, die zustande kam, und kein Optimum.
    if [ "$_Measured" -eq 0 ]; then
        w2u_log "keine verwertbare Messung zustande gekommen - benutze den Vorgabewert P=$_BestP (KEIN Messergebnis; --jobs N setzt den Wert fest)"
    elif [ "$_Measured" -eq 1 ]; then
        w2u_log "nur EINE verwertbare Runde (P=$_BestP bei ${_BestRate} KB/s) - kein Vergleich moeglich, das ist kein gemessenes Optimum"
    else
        w2u_log "gemessenes Optimum aus $_Measured verwertbaren Runden: P=$_BestP bei ${_BestRate} KB/s"
    fi
    printf '%s\n' "$_BestP"
}

# Orchestriert Messung plus Rest (Spec 5.4/5.5).
# Nach dem Lauf traegt _JobCnt die tatsaechlich benutzte Parallelitaet, damit der
# Abschlussbericht sie nennen kann.
w2u_run_all() {
    local _ListFile="$1" _Jobs
    # Gleiche Haertung wie fuer _MaxRetry in w2u_run_chunk: ein nicht-numerisches
    # _JobCnt (etwa aus einem kuenftigen "--jobs abc") ergaebe unten einen rohen
    # Vergleichsfehler statt einer Meldung.
    case "$_JobCnt" in
        ''|*[!0-9]*) w2u_die "_JobCnt ist keine nichtnegative Ganzzahl: '$_JobCnt'" ;;
    esac
    if [ "$_JobCnt" -gt 0 ]; then
        _Jobs="$_JobCnt"
        w2u_log "feste Parallelitaet: $_Jobs (Auto-Messung uebersprungen)"
        w2u_status "parallel=$_Jobs"
        w2u_run_list "$_ListFile" "$_Jobs"
    else
        # Kein Fallback auf einen Ersatzwert: unter dem errexit aus main() reisst
        # ein w2u_die in der Substitution den Lauf schon hier ab, und auf dem
        # rc-0-Pfad kann w2u_autotune nur eine gueltige Stufe liefern. Ein
        # Zweig, der etwas anderes behandelt, waere toter Code mit einem
        # Kommentar, der das Gegenteil des Tatsaechlichen verspricht. Kaeme doch
        # je etwas Ungueltiges durch, faengt es der Guard in w2u_run_list.
        _Jobs="$(w2u_autotune "$_ListFile")"
        w2u_log "gewaehlte Parallelitaet: $_Jobs"
        w2u_status "parallel=$_Jobs"
        w2u_run_list "$_TmpDir/chunks.rest" "$_Jobs"
    fi
    _JobCnt="$_Jobs"
}

# ---------------------------------------------------------------------------
# Sweep, Verifikation, Abschlussbericht (Spec 5.6/5.7/9.5).
#
# Alles davor bewegt Daten, dieser Abschnitt stellt fest, OB sie angekommen
# sind. Sein Ergebnis ist ein einzelnes PASS/FAIL, und auf ein PASS folgt das
# Verschrotten der Windows-Quelle - es gibt kein zweites Hinsehen. Daraus
# folgt die Regel, der hier jede Einzelentscheidung gehorcht: was nicht
# geprueft werden KONNTE, wird als Fehler gemeldet, niemals als "in Ordnung".
# Ein falsches FAIL kostet einen Nachmittag, ein falsches PASS die Daten.
#
# Drei Schichten, jede faengt, was die anderen nicht sehen:
#   Sweep    - repariert Verzeichnis-mtimes und holt, was die Zerlegung ausliess
#   Verify   - beweist die Gleichheit von Quelle und Ziel
#   Bericht  - wertet die Exit-Codes aus, die einzige Spur der Chunks, die
#              fehlschlugen waehrend der Lauf weiterlief
# ---------------------------------------------------------------------------

# Einzelner vollstaendiger, NICHT paralleler Lauf ueber den Baum (Spec 5.6).
# Die Daten liegen schon, das ist im Wesentlichen ein Metadaten-Durchlauf.
# Gemessen an genau dem Baum, den tests/test_verify.sh aufbaut: vor dem Sweep
# meldet der Verify die zwei Luecken, die eine Zerlegung nach Verzeichnissen
# strukturell hinterlaesst - eine Datei DIREKT in einem aufgeteilten
# Verzeichnis und ein leeres Verzeichnis - plus die mtime der Wurzel; danach
# ist seine Ausgabe leer.
#
# --exclude-from MUSS mit: ohne die Ausschluesse holte ausgerechnet der Sweep
# alles wieder her, was die Chunks bewusst ausgelassen haben.
# --timeout aus demselben Grund wie in w2u_run_chunk: ohne Timeout wird aus
# einem haengenden Daemon ein Haenger statt eines Abbruchs.
# Der rc ist der des rsync; der Aufrufer entscheidet, was er damit tut (main
# warnt und laesst den Verify urteilen - der Sweep ist Reparatur, nicht Beweis).
w2u_sweep() {
    local _Args
    _Args=( -rlt -W --partial --numeric-ids "--timeout=$_RsyncTimeout" )
    w2u_xfer_args
    [ -n "$_ExcludeFrom" ] && _Args=( "${_Args[@]}" "--exclude-from=$_ExcludeFrom" )
    "$_RsyncBin" "${_Args[@]}" "$_SrcUrl/" "$_DstRoot/"
}

# Struktur-Verify (Spec 5.7): ein Trockenlauf, dessen Erwartung LEERE Ausgabe
# ist. Jede Zeile ist ein Befund, rc 1 heisst "nicht sauber".
#
# ANNAHME, die diese Schicht ueberhaupt zu einer Schicht macht: rc 0 plus leere
# Ausgabe heisst "Quelle und Ziel sind gleich". Sie steht auf zwei Beinen -
# der rc sagt, dass der Vergleich WIRKLICH GELAUFEN ist, die leere Ausgabe, dass
# er NICHTS GEFUNDEN hat. Beide werden unten geprueft, und deshalb sind es zwei
# Beine und nicht eines.
# WAS SIE BRICHT: (1) ein verworfener rc - ein abgestuerzter Vergleichslauf hat
# ebenfalls leere Ausgabe, und "nicht gelaufen" saehe dann aus wie "gleich";
# (2) ein "-i", das nichts itemisiert (eine kuenftige rsync-Variante, ein
# --out-format daneben) - dann ist die Ausgabe immer leer und die Schicht immer
# "sauber", also wertlos, ohne dass irgendetwas fehlschlaegt. Gegen (1) steht
# die rc-Pruefung unten, gegen (2) der NEGATIVTEST in tests/test_verify.sh: er
# stellt einen unvollstaendigen Transfer her und verlangt Befunde. Eine
# Verifikation, die nicht nachweislich fehlschlagen KANN, beweist nichts.
#
# Gefiltert wird AUSSCHLIESSLICH die mtime der Wurzel selbst ("./"): sie ist
# systematisch (das Ziel ist oft ein Mountpunkt, dessen mtime nicht gesetzt
# werden kann) und harmlos. Wer pauschal alle .d-Zeilen wegwirft, wirft jeden
# echten Verzeichnisbefund mit weg - genau diese Mutation pinnt der Test mit
# einer verstellten mtime eines UNTERverzeichnisses. Die Punktzahl im
# Itemize-String ist versionsabhaengig (nachgemessen: openrsync 9 Zeichen,
# GNU rsync 3.5 11 Zeichen), deshalb der offene Quantor.
#
# Die Ausgabe geht in eine Arbeitsdatei und wird von dort GESTREAMT, nie in
# einer Shell-Variablen gehalten (dieselbe Form wie w2u_count_remote, aus einem
# schaerferen Grund): die Ausgabe dieses Laufs ist genau dann gross, wenn etwas
# schiefging - ein gescheiterter Transfer itemisiert JEDE Datei. Eine Variable
# plus "printf | grep" hielte davon zwei Kopien im Speicher, und das Fehlerbild
# waere nicht ein falsches FAIL, sondern eine sterbende Shell OHNE gedruckten
# Bericht - das schlimmste Ergebnis ueberhaupt, weil es niemand bemerkt.
# Der rc des grep traegt zugleich das Urteil: 0 = Befunde ausgegeben, 1 = nichts
# ausser der gefilterten Wurzelzeile, alles andere = Ausgabe nicht lesbar.
#
# Der rc des rsync darf NICHT verworfen werden - das ist hier die zentrale
# Falle: stirbt der Vergleichslauf (Daemon weg, Timeout, Verbindungsabbruch),
# ist seine Ausgabe womoeglich leer, und "keine Ausgabe" saehe dann aus wie
# "alles gleich". Ein nicht durchgefuehrter Vergleich ist ein Befund, kein
# Freispruch. Preis dieser Strenge: rc 24 (Quelldateien sind waehrend des Laufs
# verschwunden) erzeugt auf einer lebenden Windows-Kiste ein FAIL, obwohl nichts
# fehlt. Das ist die gewollte Seite der Asymmetrie - ein Nachmittag Nachsehen
# statt vernichteter Daten.
w2u_verify() {
    local _Args _List _Find _Rc=0 _GrepRc=0
    # Issue #22: Ausnahmen gelten nur fuer DIESEN Lauf. Eine Liste aus einem
    # frueheren Lauf neben einem FAIL waere eine falsche Spur.
    _VerifyExcN=0
    _VerifyExcD=0
    [ -n "$_LogDir" ] && rm -f "$_LogDir/verify-ausnahmen.log"
    # In $_TmpDir, nicht direkt in $TMPDIR: nur $_TmpDir raeumt w2u_cleanup weg.
    # Ein Ctrl-C mitten im Vergleichslauf liess diese Datei sonst liegen - und
    # sie ist genau dann GROSS, wenn etwas schiefging (ein gescheiterter
    # Transfer itemisiert JEDE Datei, das sind schnell zweistellige MB). Der
    # Rueckfall auf $TMPDIR bleibt: gesourcte Aufrufer (Tests) haben kein
    # $_TmpDir, und ohne Arbeitsdatei gaebe es hier gar keinen Verify.
    _List="$(mktemp "${_TmpDir:-${TMPDIR:-/tmp}}/w2u.verify.XXXXXXXX" 2>/dev/null)" || _List=""
    _Find="$(mktemp "${_TmpDir:-${TMPDIR:-/tmp}}/w2u.verify.XXXXXXXX" 2>/dev/null)" || _Find=""
    if [ -z "$_List" ] || [ -z "$_Find" ]; then
        [ -n "$_List" ] && rm -f "$_List"
        [ -n "$_Find" ] && rm -f "$_Find"
        printf 'VERIFY NICHT MOEGLICH: keine Arbeitsdatei fuer die Ausgabe des Vergleichslaufs anlegbar\n'
        return 1
    fi
    _Args=( -rlt -W -n -i "--timeout=$_RsyncTimeout" )
    [ -n "$_XProto" ] && _Args=( "${_Args[@]}" "$_XProto" )
    [ "$_DoChecksum" = "1" ] && _Args=( "${_Args[@]}" -c )
    [ -n "$_ExcludeFrom" ] && _Args=( "${_Args[@]}" "--exclude-from=$_ExcludeFrom" )
    "$_RsyncBin" "${_Args[@]}" "$_SrcUrl/" "$_DstRoot/" > "$_List" 2>&1 || _Rc=$?
    # Die Meldung auf STDOUT ist Verdrahtung, nicht Kosmetik: main() entscheidet
    # im Normalpfad an "[ -s verify.log ]", also an der AUSGABE, nicht am rc.
    # Wer sie zu "return 1 genuegt" aufraeumt, haengt die rc-Pruefung still ab.
    if [ "$_Rc" -ne 0 ]; then
        printf 'VERIFY NICHT MOEGLICH: der Vergleichslauf endete mit rc %s - eine leere Ausgabe ist hier KEIN Beweis fuer Gleichheit\n' "$_Rc"
    fi
    # Gefiltert in eine ZWEITE Datei statt direkt auf stdout: die Befunde
    # werden erst gedruckt, wenn feststeht, dass sie keine gepruefte Ausnahme
    # (Issue #22) sind. Weiterhin gestreamt, nie in einer Variablen.
    grep -Ev '^\.d\.\.t[.]* \./$' "$_List" > "$_Find" || _GrepRc=$?
    rm -f "$_List"
    if [ "$_Rc" -ne 0 ]; then
        cat "$_Find"
        rm -f "$_Find"
        return 1
    fi
    case "$_GrepRc" in
        0)
            # Befunde. Nur wenn JEDE Zeile eine gepruefte Ausnahme ist, ist
            # der Verify sauber - eine einzige andere Zeile, und alles bleibt
            # wie es war, inklusive der Kandidaten im Befund.
            if w2u_verify_klemm "$_Find"; then
                rm -f "$_Find"
                return 0
            fi
            cat "$_Find"
            rm -f "$_Find"
            return 1
            ;;
        1)
            rm -f "$_Find"
            return 0
            ;;
        *)
            cat "$_Find"
            rm -f "$_Find"
            printf 'VERIFY NICHT MOEGLICH: die Ausgabe des Vergleichslaufs ist nicht lesbar (grep rc %s)\n' "$_GrepRc"
            return 1
            ;;
    esac
}

# mtime einer Datei in Sekunden seit 1970 (auch negativ), oder rc 1.
# GNU-stat (Linux-Ziel) und BSD-stat (Mac, Tests) zur Laufzeit erkannt: "stat
# -c" gibt es unter BSD nicht, dort greift "-f %m". Akzeptiert wird nur eine
# Ganzzahl - "stat -f" unter GNU waere ein Dateisystem-stat mit anderer Ausgabe.
w2u_mtime() {
    local _M=""
    _M="$(stat -c %Y -- "$1" 2>/dev/null)" || _M=""
    case "$_M" in
        ''|-|*[!0-9-]*|?*-*)
            _M="$(stat -f %m -- "$1" 2>/dev/null)" || _M=""
            ;;
    esac
    case "$_M" in
        ''|-|*[!0-9-]*|?*-*)
            return 1
            ;;
    esac
    printf '%s\n' "$_M"
}

# rsync schreibt Pfade im Itemize-Format mit "\#ooo"-Escapes (z.B. Umlaute
# unter LC_ALL=C). Ergebnis in $_Unesc. Ein Backslash, der KEIN solches Escape
# ist, ist nicht sicher zurueckzuuebersetzen -> rc 1 (der Aufrufer bleibt bei
# FAIL). Der x-Anhang schuetzt einen abschliessenden Zeilenumbruch vor der
# Kommandosubstitution.
w2u_unescape() {
    local _T="$1" _Chk
    case "$_T" in
        *'\'*)
            ;;
        *)
            _Unesc="$_T"
            return 0
            ;;
    esac
    _Chk="$(printf '%s' "$_T" | sed 's/\\#[0-7][0-7][0-7]//g')" || return 1
    case "$_Chk" in
        *'\'*)
            return 1
            ;;
    esac
    _T="${_T//\\#/\\0}"
    _Unesc="$(printf '%b' "$_T"; printf x)" || return 1
    _Unesc="${_Unesc%x}"
    return 0
}

# Issue #22: Datum ausserhalb des Ziel-Dateisystems.
#
# Gemessen 2026-12-07 auf 10.2.16.104 (ext4): Quelldateien mit Datum 1899/1900
# und 7600 landen am Ziel geklemmt auf -2147483648 bzw. 15032385535. Der Verify
# meldet sie bei JEDEM Lauf als ">f..t" - nach drei Laeufen "aufgegeben",
# obwohl nichts fehlt. Eine solche Zeile wird hier zur GEPRUEFTEN Ausnahme,
# und nur unter allen drei Bedingungen:
#   1. JEDE Befundzeile ist eine reine Zeitzeile einer regulaeren Datei
#      ("[.>]f..t", Groesse und Inhalt unveraendert; ".f" heisst die Zeile,
#      wenn der Hauptlauf schon mit -c lief). Eine einzige andere Zeile, und
#      es gibt gar keine Ausnahme - der Lauf ist ohnehin FAIL.
#   2. Die mtime der ZIELdatei liegt GENAU auf einer Klemmgrenze
#      ($_KlemmGrenzen). Eine sonst falsche Zeit ist ein Befund.
#   3. EIN Pruefsummenlauf (-c) ueber genau diese Dateien bestaetigt den
#      Inhalt: rc 0, und seine Ausgabe besteht aus GENAU einer Zeile
#      ".f..t" je Kandidat - nicht mehr, nicht weniger. Der fuehrende Punkt
#      ist der Beweis ("nichts zu uebertragen, nur die Zeit"); ">fc.t" waere
#      ein Inhaltsunterschied. Openrsync schreibt bei Inhaltsunterschied
#      "<f..t" OHNE c und bei Gleichheit gar nichts - beides faellt hier
#      durch, also FAIL statt falscher Ausnahme (nachgemessen).
#      "Jeder Kandidat genau einmal" faengt zugleich die bekannte Falle von
#      --files-from gegen einen Daemon-UNTERPFAD (0 Dateien, rc 0, siehe
#      Kopf bei _SrcRoot): ein Kandidat, der nicht verglichen wurde, fehlt in
#      der Ausgabe - FAIL, nie stilles PASS.
# Das Ergebnis geht nach $_LogDir/verify-ausnahmen.log (Pfad, Ziel-mtime) und
# in $_VerifyExcN; der Bericht nennt die Zahl. Gedruckt wird hier nur im
# Fehlerfall ein Grund - w2u_verify druckt danach die Befunde unveraendert.
w2u_verify_klemm() {
    local _Find="$1" _Work _Rc=0
    _Work="$(mktemp -d "${_TmpDir:-${TMPDIR:-/tmp}}/w2u.klemm.XXXXXXXX" 2>/dev/null)" || return 1
    w2u_verify_klemm_in "$_Find" "$_Work" || _Rc=$?
    rm -rf "$_Work"
    return "$_Rc"
}

# Issue #23: Verzeichnisse. Eine Zeile ".d..t <pfad>/" (nie die Wurzel "./")
# ist Kandidat wie eine Datei, nur ohne Pruefsumme - die hat ein Verzeichnis
# nicht. An ihre Stelle tritt das QUELLdatum, gelesen per --list-only ueber
# genau diese Verzeichnisse (ein Lauf, --files-from: keine Glob-Expansion im
# Daemon - nachgemessen, ein Pfad "x/[1]" listet sonst das Geschwister "x/1").
# Das Jahr muss klar ausserhalb des Bereichs liegen, den die getroffene Grenze
# markiert; das Grenzjahr selbst ist KEINE Ausnahme (Zeitzone, Sicherheitsabstand):
#   -2147483648 (1901-12-13)  -> Quelljahr <= 1900
#    2147483647 (2038-01-19)  -> Quelljahr >= 2039
#   15032385535 (2446-05-10)  -> Quelljahr >= 2447
# Gelesen mit TZ=UTC und LC_ALL=C (festes Datumsformat, Groesse mit "," statt
# lokalem Tausenderzeichen). Jede Zeile, die nicht genau dem Listenformat
# entspricht, ein fehlender oder doppelter Ordner, ein Nicht-Verzeichnis oder
# rc != 0: keine Ausnahme. In der Ausnahmenliste traegt ein Ordner die dritte
# Spalte "ordner"; $_VerifyExcD zaehlt sie getrennt von $_VerifyExcN (Dateien).
w2u_verify_klemm_in() {
    local _Find="$1" _Work="$2" _GrepRc=0 _N _NF=0 _ND=0 _Line _P _Rel _Abs _M _G _Hit _Rc=0
    local _Args _Typ
    grep -vEq '^([.>]f\.\.t[.]* |\.d\.\.t[.]* .+/$)' "$_Find" || _GrepRc=$?
    # 1 = KEINE Zeile ausser reinen Zeitzeilen. 0 = es gibt andere, >1 = Fehler.
    [ "$_GrepRc" -eq 1 ] || return 1
    _N="$(grep -c . "$_Find")" || return 1
    case "$_N" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$_N" -gt 0 ] || return 1
    if [ "$_N" -gt "$_KlemmMax" ]; then
        printf 'VERIFY: %s reine Zeitabweichungen - mehr als %s, keine Pruefung auf Klemmdatum\n' "$_N" "$_KlemmMax"
        return 1
    fi
    : > "$_Work/cand" || return 1
    : > "$_Work/list" || return 1
    : > "$_Work/exc" || return 1
    : > "$_Work/dirs" || return 1
    : > "$_Work/dwant" || return 1
    while IFS= read -r _Line; do
        _P="${_Line#* }"
        w2u_unescape "$_P" || return 1
        case "$_Line" in
            .d*)
                _Typ="d"
                _Rel="${_Unesc%/}"
                # Die Wurzel filtert schon w2u_verify; hier waere sie ein
                # Kandidat ohne Namen. Steuerzeichen: der Namensabgleich mit
                # dem Listing ist zeilenweise - keine Ausnahme.
                case "$_Rel" in
                    ''|.|./*|*[[:cntrl:]]*) return 1 ;;
                esac
                _Abs="${_DstRoot%/}/$_Rel"
                [ -d "$_Abs" ] && [ ! -L "$_Abs" ] || return 1
                ;;
            *)
                _Typ="f"
                _Rel="$_Unesc"
                _Abs="${_DstRoot%/}/$_Rel"
                [ -f "$_Abs" ] && [ ! -L "$_Abs" ] || return 1
                ;;
        esac
        _M="$(w2u_mtime "$_Abs")" || return 1
        _Hit=0
        for _G in $_KlemmGrenzen; do
            if [ "$_M" = "$_G" ]; then
                _Hit=1
            fi
        done
        [ "$_Hit" -eq 1 ] || return 1
        printf '%s %s\n' "$_Typ" "$_P" >> "$_Work/cand" || return 1
        # "./" davor: ein Name mit "#" oder ";" am Anfang ist sonst in
        # --files-from ein Kommentar. NUL-getrennt, weil ein entschluesselter
        # Name einen Zeilenumbruch enthalten kann.
        printf './%s\0' "$_Rel" >> "$_Work/list" || return 1
        if [ "$_Typ" = "d" ]; then
            _ND=$((_ND + 1))
            printf './%s\0' "$_Rel" >> "$_Work/dirs" || return 1
            printf '%s\t%s\n' "$_Rel" "$_M" >> "$_Work/dwant" || return 1
            printf '%s\t%s\tordner\n' "$_Unesc" "$_M" >> "$_Work/exc" || return 1
            continue
        fi
        _NF=$((_NF + 1))
        # Klartext fuer den Menschen (wie ls ihn zeigt); nur ein Name mit
        # Steuerzeichen (Tab, Zeilenumbruch) bleibt escaped, sonst zerfiele
        # eine Ausnahme auf zwei Zeilen.
        case "$_Unesc" in
            *[[:cntrl:]]*)
                printf '%s\t%s\n' "$_P" "$_M" >> "$_Work/exc" || return 1
                ;;
            *)
                printf '%s\t%s\n' "$_Unesc" "$_M" >> "$_Work/exc" || return 1
                ;;
        esac
    done < "$_Find"
    [ $((_NF + _ND)) -eq "$_N" ] || return 1

    _Args=( -lt -W -n -i -c "--timeout=$_RsyncTimeout" )
    [ -n "$_XProto" ] && _Args=( "${_Args[@]}" "$_XProto" )
    _Args=( "${_Args[@]}" --from0 "--files-from=$_Work/list" )
    "$_RsyncBin" "${_Args[@]}" "$_SrcUrl/" "$_DstRoot/" > "$_Work/out" 2>&1 || _Rc=$?
    if [ "$_Rc" -ne 0 ]; then
        printf 'VERIFY: Pruefsummenlauf ueber %s Datei(en)/Ordner mit Klemmdatum endete mit rc %s - keine Ausnahme\n' "$_N" "$_Rc"
        return 1
    fi
    # --files-from listet die Wurzel "./" mit - ihre mtime weicht systematisch
    # ab (Mountpunkt, siehe w2u_verify) und wird dort wie hier ausgefiltert.
    # NUR die Wurzel: eine Verzeichniszeile ist nur fuer einen Ordner-Kandidaten
    # erwartet (Issue #23); jede andere haette schon der Hauptlauf gemeldet,
    # hier waere sie unerklaerlich -> der Abgleich unten scheitert.
    _GrepRc=0
    grep -Ev '^\.d\.\.t[.]* \./$' "$_Work/out" > "$_Work/outf" || _GrepRc=$?
    if [ "$_GrepRc" -gt 1 ]; then
        printf 'VERIFY: Ausgabe des Pruefsummenlaufs nicht lesbar (grep rc %s) - keine Ausnahme\n' "$_GrepRc"
        return 1
    fi
    _GrepRc=0
    grep -vEq '^(\.f\.\.t[.]* |\.d\.\.t[.]* .+/$)' "$_Work/outf" || _GrepRc=$?
    if [ "$_GrepRc" -ne 1 ]; then
        printf 'VERIFY: Pruefsummenlauf meldet mehr als reine Zeitabweichungen - keine Ausnahme\n'
        return 1
    fi
    # Typ (f/d) aus dem Itemize-String plus Pfad: jeder Kandidat genau einmal,
    # und als das, was er im Hauptlauf war.
    sed 's/^\.\([fd]\)[^ ]* /\1 /' "$_Work/outf" | LC_ALL=C sort > "$_Work/got" || return 1
    LC_ALL=C sort "$_Work/cand" > "$_Work/want" || return 1
    if ! cmp -s "$_Work/got" "$_Work/want"; then
        printf 'VERIFY: Pruefsummenlauf hat nicht jeden Kandidaten mit Klemmdatum genau einmal bestaetigt - keine Ausnahme\n'
        return 1
    fi
    if [ "$_ND" -gt 0 ]; then
        w2u_verify_klemm_dirs "$_Work" || return 1
    fi
    if [ -z "$_LogDir" ] || ! cat "$_Work/exc" > "$_LogDir/verify-ausnahmen.log"; then
        printf 'VERIFY: Ausnahmenliste nicht schreibbar - keine Ausnahme\n'
        return 1
    fi
    _VerifyExcN="$_NF"
    _VerifyExcD="$_ND"
    return 0
}

# Issue #23: Quelldatum der Ordner-Kandidaten ($_Work/dirs, NUL-getrennt;
# $_Work/dwant: "pfad<TAB>ziel-mtime") gegen die getroffene Grenze. rc 0 nur,
# wenn JEDER Ordner genau einmal als Verzeichnis gelistet ist und sein Jahr
# klar ausserhalb des Bereichs liegt.
w2u_verify_klemm_dirs() {
    local _Work="$1" _Args _Rc=0 _Re
    _Args=( -n --list-only "--timeout=$_RsyncTimeout" )
    [ -n "$_XProto" ] && _Args=( "${_Args[@]}" "$_XProto" )
    _Args=( "${_Args[@]}" --from0 "--files-from=$_Work/dirs" )
    # Ziel ist ein nie angelegtes Verzeichnis: --files-from verlangt eines,
    # --list-only plus -n schreibt nichts.
    TZ=UTC LC_ALL=C "$_RsyncBin" "${_Args[@]}" "$_SrcUrl/" "$_Work/nichts/" > "$_Work/lo" 2> "$_Work/lo.err" || _Rc=$?
    if [ "$_Rc" -ne 0 ]; then
        printf 'VERIFY: Quelldatum der Ordner mit Klemmdatum nicht lesbar (rc %s) - keine Ausnahme\n' "$_Rc"
        # Die ersten Zeilen der rsync-Fehlerausgabe gehoeren in den Befund:
        # $_Work raeumt der Aufrufer gleich weg, und ohne die Ursache
        # ("link_stat failed", "vanished") ist rc 23 auf dem Ziel nur per
        # Nachlauf zu deuten.
        head -5 "$_Work/lo.err" 2>/dev/null | sed 's/^/VERIFY:   rsync: /'
        return 1
    fi
    if [ ! -s "$_Work/lo" ]; then
        printf 'VERIFY: Quelldatum der Ordner mit Klemmdatum: leeres Listing - keine Ausnahme\n'
        return 1
    fi
    # Geparst unter LC_ALL=C (die Ausgabe ist unter C escaped, ein Rest-Byte
    # ist dort kein ungueltiges Zeichen). Jede Zeile MUSS dem Format genuegen.
    _Re='^([-dlbcps])[^ ]* +[0-9.,]+ ([0-9]{4,})/[0-9]{2}/[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} (.+)$'
    (
        LC_ALL=C
        while IFS= read -r _Line; do
            [[ $_Line =~ $_Re ]] || exit 1
            _T="${BASH_REMATCH[1]}"
            _Y="${BASH_REMATCH[2]}"
            w2u_unescape "${BASH_REMATCH[3]}" || exit 1
            case "$_Unesc" in
                *[[:cntrl:]]*) continue ;;
            esac
            printf '%s\t%s\t%s\n' "$_Unesc" "$_Y" "$_T"
        done < "$_Work/lo"
    ) > "$_Work/src" || {
        printf 'VERIFY: Quelldatum der Ordner mit Klemmdatum: Listing nicht lesbar - keine Ausnahme\n'
        return 1
    }
    if [ ! -s "$_Work/src" ]; then
        printf 'VERIFY: Quelldatum der Ordner mit Klemmdatum: kein verwertbarer Eintrag im Listing - keine Ausnahme\n'
        return 1
    fi
    # Grenze -> geforderter Jahresbereich der Quelle (siehe Kopf).
    LC_ALL=C awk -F '\t' '
        NR == FNR { _C[$1]++; _Y[$1] = $2; _T[$1] = $3; next }
        {
            _Ok = 0
            if (_C[$1] == 1 && _T[$1] == "d") {
                _J = _Y[$1] + 0
                if ($2 == "-2147483648" && _J <= 1900) _Ok = 1
                if ($2 == "2147483647" && _J >= 2039) _Ok = 1
                if ($2 == "15032385535" && _J >= 2447) _Ok = 1
            }
            if (!_Ok) {
                printf "VERIFY: Ordner %s: Ziel auf Klemmgrenze %s, Quelldatum (Jahr %s) liegt nicht klar ausserhalb - keine Ausnahme\n", $1, $2, (_C[$1] == 1 ? _Y[$1] : "nicht eindeutig gelistet")
                _Bad = 1
            }
        }
        END { exit _Bad ? 1 : 0 }
    ' "$_Work/src" "$_Work/dwant" || return 1
    return 0
}

# Anzahl regulaerer Dateien in der Quelle, oder eine LEERE Ausgabe, wenn sie
# sich nicht ermitteln laesst (gleiches Muster wie w2u_dst_kb): eine 0 waere
# eine Zahl, mit der der Bericht weiterrechnete, und aus einem gescheiterten
# Listing wuerde ein Messwert - im schlimmsten Fall "remote 0 / lokal 0, passt".
#
# Das Listing geht in eine Datei statt durch eine Pipe, damit der rc des rsync
# unverfaelscht ankommt: in "rsync | zaehler" haengt der sichtbare rc von
# pipefail ab, und diese Funktion darf sich nicht darauf verlassen, in welcher
# Shell-Konfiguration ihr Aufrufer laeuft. Die Datei statt einer Variablen,
# weil das Listing eines Zielbaums leicht hunderttausende Zeilen hat.
# Die Ausschluesse gelten mit, damit die genannte Zahl zur wirklich erwarteten
# Menge passt; verglichen wird bei aktiven Ausschluessen trotzdem nicht (die
# Filtersemantik von --list-only ist kein Beweis, siehe w2u_report).
w2u_count_remote() {
    local _List _Args _Rc=0 _Cnt="" _Seen=""
    # In $_TmpDir (Grund siehe w2u_verify): nur das raeumt w2u_cleanup weg, und
    # das Listing eines grossen Baums hat leicht hunderttausende Zeilen.
    _List="$(mktemp "${_TmpDir:-${TMPDIR:-/tmp}}/w2u.remotelist.XXXXXXXX" 2>/dev/null)" || _List=""
    if [ -z "$_List" ]; then
        printf '%s\n' ""
        return 0
    fi
    _Args=( -r --list-only "--timeout=$_RsyncTimeout" )
    [ -n "$_XProto" ] && _Args=( "${_Args[@]}" "$_XProto" )
    [ -n "$_ExcludeFrom" ] && _Args=( "${_Args[@]}" "--exclude-from=$_ExcludeFrom" )
    "$_RsyncBin" "${_Args[@]}" "$_SrcUrl/" > "$_List" 2>/dev/null || _Rc=$?
    # Zwei Zahlen, nicht eine: Dateien ("-") UND ueberhaupt erkannte
    # Listing-Zeilen (Rechte-Spalte). rc 0 plus null Datei-Treffer ist zweideutig
    # - es kann ein Baum ganz ohne regulaere Dateien sein ODER eine Ausgabe, die
    # dieser Zaehler nicht versteht (fremdes Format, abgeschnittenes Listing,
    # leere Ausgabe). Nur wenn ueberhaupt eine Listing-Zeile erkannt wurde, ist
    # die Null eine Messung; sonst bleibt die Ausgabe leer, also "nicht
    # ermittelbar". Sonst laese sich "remote 0 / lokal 0" als Uebereinstimmung.
    if [ "$_Rc" -eq 0 ]; then
        _Seen="$(awk '/^-/ { _F++ } /^[-dlbcps]/ { _K++ } END { printf "%d %d\n", _F + 0, _K + 0 }' "$_List")" || _Seen=""
        case "$_Seen" in
            [0-9]*' '[0-9]*)
                set -- $_Seen
                if [ "$2" -gt 0 ]; then
                    _Cnt="$1"
                fi
                ;;
        esac
    fi
    rm -f "$_List"
    printf '%s\n' "$_Cnt"
    return 0
}

# Gegenstueck am Ziel. Leer heisst auch hier "nicht ermittelbar" - ein find,
# das ueber ein unlesbares Verzeichnis stolpert, liefert rc 1 UND eine zu
# kleine Zahl; die duerfte nie als Messwert durchgehen.
#
# $_LogDir wird ausgeschlossen. Seit Task 9 liegt es per Vorgabe NICHT mehr
# unter dem Ziel (eigenes mktemp-Verzeichnis), und ein
# per --log-dir angegebenes unterhalb des Ziels lehnt w2u_preflight ab - der
# Ausschluss hier ist also heute ein Guertel zum Hosentraeger und kein
# tragender Teil. Er bleibt trotzdem stehen: laege das Logverzeichnis je wieder
# im verglichenen Baum, waere die lokale Zahl in JEDEM produktiven Lauf groesser
# als die entfernte - ein garantiertes falsches FAIL. Bei leerem $_LogDir passt
# "-path ''" auf nichts, der Ausdruck bleibt also auch ohne Logverzeichnis
# korrekt. Der abgeschnittene Schraegstrich ist kein Schoenheitsfehler:
# "--log-dir /pfad/" kommt vom Nutzer, und mit Schraegstrich passte "-path"
# nicht mehr - die Logs waeren wieder in der Zahl.
w2u_count_local() {
    local _List _Rc=0 _Cnt=""
    if [ ! -d "$_DstRoot" ]; then
        printf '%s\n' ""
        return 0
    fi
    # In $_TmpDir, gleicher Grund wie in w2u_verify und w2u_count_remote.
    _List="$(mktemp "${_TmpDir:-${TMPDIR:-/tmp}}/w2u.locallist.XXXXXXXX" 2>/dev/null)" || _List=""
    if [ -z "$_List" ]; then
        printf '%s\n' ""
        return 0
    fi
    find -H "$_DstRoot" -path "${_LogDir%/}" -prune -o -type f -print > "$_List" 2>/dev/null || _Rc=$?
    if [ "$_Rc" -eq 0 ]; then
        _Cnt="$(awk 'END { print NR + 0 }' "$_List")" || _Cnt=""
    fi
    rm -f "$_List"
    printf '%s\n' "$_Cnt"
    return 0
}

# Namensvergleich Quelle <-> Ziel. Aufruf: w2u_name_diff <ausgabedatei>.
# rc 0 = der Vergleich stand; rc 1 = nicht ermittelbar (dann sagt der Bericht
# genau das - eine leere Ausgabedatei darf NIE als "keine Unterschiede" gelesen
# werden, das ist dieselbe Verwechslung wie ueberall sonst hier).
#
# Warum es diese Funktion gibt (Fund im Abschluss-Review, an einem echten
# Daemon nachgemessen): ein "pkill -9" auf den Empfaenger laesst rsyncs
# Temp-Datei ".big.bin.AoO9Ya" im Ziel liegen - bei einem gewoehnlichen TERM
# wird sie umbenannt, bei -9 nicht. Der naechste, voellig saubere Lauf holt die
# echte Datei und laesst die Waise daneben stehen: w2u_count_local zaehlt sie
# mit, w2u_count_remote kann sie nicht sehen, und der Bericht meldete
# "ABWEICHUNG in der Dateizahl" mit einer nackten Zahl - dauerhaft, bei jeder
# Wiederholung, ohne jeden Hinweis WELCHE Datei ueberzaehlig ist. Und die
# Wiederaufnahme nach einem harten Abbruch ist eine harte Zusage (Spec 1.3).
#
# Ausgabe je Zeile, Klasse<TAB>modul-relativer Pfad:
#   R  nur in der QUELLE - eine echte Fehlstelle, das Ziel ist unvollstaendig
#   T  nur am ZIEL, in der Form einer rsync-Temp-Datei (".<name>.XXXXXX") UND
#      <name> existiert in der Quelle: die Waise eines abgebrochenen Laufs
#   L  nur am ZIEL, alles andere - unerklaerte ueberzaehlige Datei
# Die Trennung T/L ist der ganze Punkt: nur T darf entschuldigt werden, und die
# Zusatzbedingung "<name> existiert in der Quelle" ist es, die eine echte
# Nutzerdatei wie ".hidden.abcdef" (Temp-FORM, aber ohne Original) in L haelt.
#
# Verglichen wird mit GENAU denselben Filtern wie die beiden Zaehlfunktionen:
# remote "^-" (nur regulaere Dateien, Symlinks sind "l"), lokal "-type f", und
# derselbe -prune auf $_LogDir. Jede Abweichung davon erzeugte Unterschiede,
# die keine sind - ein falsches FAIL aus dem Messwerkzeug selbst.
#
# ANNAHME: kein Dateiname enthaelt einen Zeilenumbruch (beide Listen sind
# zeilenweise). WAS SIE BRICHT: nichts, was hier vorkommt - NTFS-Namen aus
# Windows-Anwendungen haben keine Zeilenumbrueche, und der Dateizahl-Vergleich
# daneben ist gegen dieselbe Annahme blind.
w2u_name_diff() {
    local _Out="$1" _Rem="" _Loc="" _Args _Rc=0
    [ -n "$_Out" ] || return 1
    [ -n "$_DstRoot" ] || return 1
    [ -d "$_DstRoot" ] || return 1
    _Rem="$(mktemp "${_TmpDir:-${TMPDIR:-/tmp}}/w2u.nd-remote.XXXXXXXX" 2>/dev/null)" || _Rem=""
    _Loc="$(mktemp "${_TmpDir:-${TMPDIR:-/tmp}}/w2u.nd-local.XXXXXXXX" 2>/dev/null)" || _Loc=""
    if [ -z "$_Rem" ] || [ -z "$_Loc" ]; then
        rm -f "$_Rem" "$_Loc"
        return 1
    fi
    _Args=( -r --list-only "--timeout=$_RsyncTimeout" )
    [ -n "$_XProto" ] && _Args=( "${_Args[@]}" "$_XProto" )
    # Der Ausschluss-Arm ist heute NICHT erreichbar: der einzige Aufrufer steht
    # im else-Zweig hinter "[ -n "$_ExcludeFrom" ]", auf diesem Pfad sind die
    # Ausschluesse also immer leer. Er bleibt trotzdem stehen, weil er zur
    # Bedingung gehoert, unter der dieser Vergleich ueberhaupt stimmt: WENN je
    # mit Ausschluessen verglichen wird, muessen sie fuer beide Seiten gelten -
    # sonst waere jede ausgeschlossene Datei eine Fehlstelle. Wer das Tor
    # verschiebt, soll den Arm schon vorfinden und nicht erst den Fehler.
    [ -n "$_ExcludeFrom" ] && _Args=( "${_Args[@]}" "--exclude-from=$_ExcludeFrom" )
    "$_RsyncBin" "${_Args[@]}" "$_SrcUrl/" > "$_Rem" 2>/dev/null || _Rc=$?
    if [ "$_Rc" -eq 0 ]; then
        find -H "$_DstRoot" -path "${_LogDir%/}" -prune -o -type f -print > "$_Loc" 2>/dev/null || _Rc=$?
    fi
    if [ "$_Rc" -eq 0 ]; then
        # Unterschieden wird ueber FILENAME, nicht ueber "NR == FNR" - dieselbe
        # Begruendung wie in w2u_run_list und w2u_report: die Abkuerzung bricht
        # genau dann, wenn die erste Datei leer ist.
        # Keine Intervall-Quantoren im Muster: BSD-awk kann sie nicht, deshalb
        # stehen die sechs Zeichen des rsync-Suffixes ausgeschrieben da.
        awk -v _RemFile="$_Rem" -v _Root="$_DstRoot" '
            BEGIN {
                _Skip = length(_Root) + 2
                if (substr(_Root, length(_Root)) == "/") { _Skip = length(_Root) + 1 }
            }
            FILENAME == _RemFile {
                sub(/\r$/, "")
                if (substr($0, 1, 1) != "-") { next }
                if (match($0, / [0-9][0-9][0-9][0-9]\/[0-9][0-9]\/[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9] /) == 0) { next }
                _N = substr($0, RSTART + RLENGTH)
                if (_N != "" && _N != ".") { _R[_N] = 1 }
                next
            }
            {
                _P = substr($0, _Skip)
                if (_P == "") { next }
                _L[_P] = 1
                if (_P in _R) { next }
                _D = ""
                _B = _P
                if (_P ~ /\//) {
                    _D = _P
                    sub(/\/[^\/]*$/, "/", _D)
                    sub(/^.*\//, "", _B)
                }
                if (_B ~ /^\.[^\/]*\.[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]$/) {
                    _Orig = substr(_B, 2, length(_B) - 8)
                    if ((_D _Orig) in _R) {
                        printf "T\t%s\n", _P
                        next
                    }
                }
                printf "L\t%s\n", _P
            }
            END {
                for (_K in _R) {
                    if (!(_K in _L)) { printf "R\t%s\n", _K }
                }
            }
        ' "$_Rem" "$_Loc" > "$_Out" || _Rc=$?
    fi
    rm -f "$_Rem" "$_Loc"
    [ "$_Rc" -eq 0 ] || return 1
    return 0
}

# Abschlussbericht. Das PASS/FAIL-Kriterium ist explizit, weil daran haengt, ob
# die Quelle verschrottet werden darf.
#
# Die Ergebniszeilen werden gegen die CHUNKLISTE abgeglichen, nicht nur
# untereinander ausgewertet. w2u_run_chunk gibt bewusst
# IMMER 0 zurueck, damit ein kaputter Chunk keinen Terabyte-Transfer abbricht -
# die Ergebnisdatei ist damit die einzige Stelle, an der ein Fehlschlag je
# sichtbar wird. Wer nur die Zeilen auswertet, DIE DA SIND, kann einen Chunk
# ohne Ergebniszeile nicht von einem unterscheiden, der nie gelaufen ist:
# abgestuerzter Worker, voller Datentraeger, abgebrochener xargs-Lauf - und
# eine halb geschriebene Ergebnisdatei liest sich als "nichts fehlgeschlagen".
#
# Verglichen werden NAMEN, nicht Zeilenzahlen. Eine Summe kann Verlust und
# Duplikat nicht auseinanderhalten (dieselbe Lehre wie in w2u_autotune): zwei
# Zeilen fuer chunk.aa und keine fuer chunk.ab ergeben exakt die Zeilenzahl
# eines sauberen Laufs.
#
# $_TmpDir/chunks.rest wird hier NICHT gelesen - weder als
# Quelle der Chunkzahl noch sonst. Die Datei entsteht nur im Auto-Messungs-Pfad
# von w2u_run_all, im "--jobs N"-Pfad nie, und niemand entfernt eine alte aus
# einem frueheren Lauf im selben Arbeitsverzeichnis; sie waere im schlimmsten
# Fall die Chunkliste eines anderen Quellverzeichnisses. Der vollstaendige
# Massstab ist ohnehin $_ChunkListFile: Probe-Runden und Restliste ueberdecken
# diese Liste zu jedem Zeitpunkt exakt.
#
# Alle Zahlen werden ERST ermittelt und dann gedruckt, und jede Pruefung steht
# in einem vollstaendigen if-Block: unter dem "set -euo pipefail" aus main()
# risse ein Einzelkommando mit rc 1 (etwa ein "[ ... ] && ..." als Anweisung)
# den Bericht ab, bevor sein Ergebnis auf dem Bildschirm steht - und ein Lauf
# ohne gedrucktes Ergebnis ist genau der, den niemand bemerkt.
# Dauer fuer den Bericht: "16 Std. 14 Min." statt "58479 s". Ab einer Stunde
# ohne Sekunden, ab einem Tag mit Tagen.
w2u_fmt_dur() {
    local _Secs="$1"
    local _Days=$((_Secs / 86400))
    local _Hrs=$(((_Secs % 86400) / 3600))
    local _Mins=$(((_Secs % 3600) / 60))
    local _Rest=$((_Secs % 60))
    if [ "$_Days" -gt 0 ]; then
        if [ "$_Days" -eq 1 ]; then
            printf '1 Tag %d Std. %d Min.\n' "$_Hrs" "$_Mins"
        else
            printf '%d Tage %d Std. %d Min.\n' "$_Days" "$_Hrs" "$_Mins"
        fi
    elif [ "$_Hrs" -gt 0 ]; then
        printf '%d Std. %d Min.\n' "$_Hrs" "$_Mins"
    elif [ "$_Mins" -gt 0 ]; then
        printf '%d Min. %d Sek.\n' "$_Mins" "$_Rest"
    else
        printf '%d Sek.\n' "$_Rest"
    fi
}

w2u_report() {
    local _Fail=0
    local _Lines=0 _Bad=0 _Retried=0 _Malformed=0 _Stats=""
    local _Chunks=0 _MissCnt=0 _DupCnt=0 _UnkCnt=0
    local _Missing="" _Dupes="" _Unknown="" _Recon=""
    local _ResultState="ok" _ListState="ok"
    local _Dur=-1 _Now _Remote="" _Local="" _Rc=0 _Detail=0 _Binding=0
    local _NdFile="" _NdRc=0 _NdMiss=0 _NdOrph=0 _NdExtra=0 _GrowFiles=""

    # ---- Ergebnisdatei: existiert / lesbar / auswertbar? --------------------
    # "existiert nicht" und "ist leer" duerfen nicht zusammenfallen (gleiche
    # Trennung wie in w2u_run_list): leer ist eine Aussage, fehlend ist ein
    # Defekt.
    if [ -z "$_ResultFile" ]; then
        _ResultState="ist nicht gesetzt"
    elif [ ! -e "$_ResultFile" ]; then
        _ResultState="fehlt"
    elif [ ! -r "$_ResultFile" ]; then
        _ResultState="ist nicht lesbar"
    else
        _Rc=0
        _Stats="$(awk -F'\t' '
            length($0) == 0 { next }
            { _L++ }
            (NF != 3 || $1 == "" || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/) { _M++; next }
            $2 != "0" { _B++ }
            $3 + 0 > 1 { _R++ }
            END { printf "%d %d %d %d\n", _L + 0, _M + 0, _B + 0, _R + 0 }
        ' "$_ResultFile")" || _Rc=$?
        if [ "$_Rc" -ne 0 ]; then
            _ResultState="ist nicht auswertbar"
        else
            case "$_Stats" in
                [0-9]*' '[0-9]*' '[0-9]*' '[0-9]*)
                    set -- $_Stats
                    _Lines="$1"; _Malformed="$2"; _Bad="$3"; _Retried="$4"
                    ;;
                *)
                    _ResultState="ist nicht auswertbar"
                    ;;
            esac
        fi
    fi
    if [ "$_ResultState" != "ok" ]; then
        _Fail=1
    fi

    # ---- Chunkliste: der Massstab fuer die Vollstaendigkeit ----------------
    if [ -z "$_ChunkListFile" ]; then
        _ListState="unbekannt"
    elif [ ! -e "$_ChunkListFile" ]; then
        _ListState="fehlt"
    elif [ ! -r "$_ChunkListFile" ]; then
        _ListState="ist nicht lesbar"
    else
        _Rc=0
        _Chunks="$(awk 'length($0) > 0 { _N++ } END { print _N + 0 }' "$_ChunkListFile")" || _Rc=$?
        case "$_Chunks" in
            ''|*[!0-9]*) _Rc=1 ;;
        esac
        if [ "$_Rc" -ne 0 ]; then
            _ListState="ist nicht auswertbar"
            _Chunks=0
        elif [ "$_Chunks" -eq 0 ]; then
            # Gesetzt, aber leer: w2u_chunk bricht bei null Arbeitspaketen ab,
            # eine leere registrierte Liste kann es also gar nicht geben. Sie
            # als "null erwartete Chunks" durchzuwinken hiesse, einen Lauf ohne
            # jede Uebertragung als vollstaendig zu melden.
            _ListState="ist leer"
        fi
    fi

    # ---- Abgleich Chunkliste <-> Ergebniszeilen ---------------------------
    # Ein Durchlauf ueber beide Dateien. Unterschieden wird ueber FILENAME und
    # nicht ueber das uebliche "NR == FNR": diese Abkuerzung bricht genau dann,
    # wenn die Ergebnisdatei LEER ist - also im Fall, in dem am meisten fehlt.
    if [ "$_ListState" = "ok" ] && [ "$_ResultState" = "ok" ]; then
        _Rc=0
        _Recon="$(awk -F'\t' -v _DoneFile="$_ResultFile" '
            FILENAME == _DoneFile {
                if (length($0) > 0 && $1 != "") { _Cnt[$1]++ }
                next
            }
            {
                _N = $0
                sub(/^.*\//, "", _N)
                if (_N != "") { _Want[_N] = 1 }
            }
            END {
                for (_K in _Want) {
                    if (!(_K in _Cnt)) { printf "M\t%s\n", _K }
                }
                for (_K in _Cnt) {
                    if (!(_K in _Want)) { printf "U\t%s\n", _K }
                    if (_Cnt[_K] > 1)   { printf "D\t%s (%dx)\n", _K, _Cnt[_K] }
                }
            }
        ' "$_ResultFile" "$_ChunkListFile")" || _Rc=$?
        if [ "$_Rc" -ne 0 ]; then
            _ListState="ist nicht auswertbar"
        else
            # HIER, und nur hier, hat die Chunk-Buchfuehrung tatsaechlich
            # verglichen - nicht dort, wo ein Vergleich bloss angestossen wird.
            _Binding=1
            _MissCnt="$(printf '%s\n' "$_Recon" | awk -F'\t' '$1 == "M" { _N++ } END { print _N + 0 }')"
            _UnkCnt="$(printf '%s\n' "$_Recon" | awk -F'\t' '$1 == "U" { _N++ } END { print _N + 0 }')"
            _DupCnt="$(printf '%s\n' "$_Recon" | awk -F'\t' '$1 == "D" { _N++ } END { print _N + 0 }')"
            # Nur die ersten 20 je Klasse, und die Begrenzung per Zaehler in awk
            # statt per "| head": head schliesst die Pipe und kann den Schreiber
            # per SIGPIPE (rc 141) toeten - unter pipefail waere das ein
            # Fehlschlag der Zuweisung und unter errexit das Ende des Berichts.
            _Missing="$(printf '%s\n' "$_Recon" | awk -F'\t' '$1 == "M" && _N < 20 { printf "   %s\n", $2; _N++ }')"
            _Unknown="$(printf '%s\n' "$_Recon" | awk -F'\t' '$1 == "U" && _N < 20 { printf "   %s\n", $2; _N++ }')"
            _Dupes="$(printf '%s\n' "$_Recon" | awk -F'\t' '$1 == "D" && _N < 20 { printf "   %s\n", $2; _N++ }')"
        fi
    fi
    if [ "$_ListState" != "ok" ] && [ "$_ListState" != "unbekannt" ]; then
        _Fail=1
    fi
    # Ohne Chunkliste gibt es keine Chunk-Buchfuehrung. Zwei Aussagen, die die
    # allgemeine Bindungs-Regel weiter unten NICHT abdeckt, weil sie nicht von
    # "es wurde nichts geprueft" handeln, sondern von "die Buchfuehrung ist
    # widerspruechlich":
    if [ "$_ListState" = "unbekannt" ]; then
        # a) Ergebniszeilen ohne Massstab: wieviele es haetten sein muessen, ist
        #    nicht feststellbar - und nicht feststellbar ist kein PASS.
        if [ "$_Lines" -gt 0 ]; then
            _Fail=1
        fi
        # b) Ein Lauf, der zerlegen sollte, dessen Massstab aber fehlt: die
        #    Registrierung in w2u_chunk ging verloren. Genau ZWEI Laeufe duerfen
        #    ohne Chunkliste dastehen, und beide sind ausdrueckliche
        #    Entscheidungen, keine Pannen: der --verify-only-Lauf (er
        #    uebertraegt nichts) und der einstroemige Lauf (er zerlegt nicht,
        #    weil die Eintraege in kein Ziel passen - angesagt beim Parsen).
        #    In beiden Faellen traegt der Dateizahl-Vergleich das Urteil allein;
        #    faellt auch der weg, greift die Bindungs-Regel weiter unten.
        if [ "$_VerifyOnly" != "1" ] && [ "$_ParMode" != "einstroemig" ]; then
            _Fail=1
        fi
    fi
    if [ "$_Malformed" -gt 0 ] || [ "$_Bad" -gt 0 ]; then
        _Fail=1
    fi
    if [ "$_MissCnt" -gt 0 ] || [ "$_DupCnt" -gt 0 ] || [ "$_UnkCnt" -gt 0 ]; then
        _Fail=1
    fi
    # Erzwungen wird die Namensmenge, GEDRUCKT wird daneben eine Zeilenzahl.
    # Diese Zeile macht beide zur selben Aussage: eine Zahl im Bericht, an der
    # nichts haengt, laedt dazu ein, ihr zu glauben. Bei exakt deckenden
    # Namensmengen ist sie strukturell nicht ausloesbar (ein Ueberschuss waere
    # ein Duplikat, ein Fehlbetrag ein fehlender Name) - sie ist der Riegel fuer
    # den Fall, dass jemand spaeter am Abgleich schraubt.
    if [ "$_ListState" = "ok" ] && [ "$_ResultState" = "ok" ] && [ "$_Lines" -ne "$_Chunks" ]; then
        _Fail=1
    fi

    # ---- Laufzeit ----------------------------------------------------------
    # Ohne gesetztes _StartTs kaeme hier die Sekunde seit 1970 heraus - eine
    # Zahl mit Messwert-Anmutung. Lieber "unbekannt".
    _Now="$(date +%s)"
    case "$_StartTs" in
        ''|*[!0-9]*)
            _Dur=-1
            ;;
        *)
            if [ "$_StartTs" -gt 0 ]; then
                _Dur=$((_Now - _StartTs))
            else
                _Dur=-1
            fi
            ;;
    esac

    printf '\n'
    printf '========================================================\n'
    printf ' win2unix %s - Abschlussbericht\n' "$W2U_VERSION"
    printf '========================================================\n'
    printf ' Quelle          : %s\n' "$_SrcUrl"
    printf ' Ziel            : %s\n' "$_DstRoot"
    if [ "$_Dur" -ge 0 ]; then
        printf ' Dauer           : %s\n' "$(w2u_fmt_dur "$_Dur")"
    else
        printf ' Dauer           : unbekannt (Startzeit nicht gesetzt)\n'
    fi
    # Der Bericht ueberlebt den Scrollback - er darf nicht leise das Gegenteil
    # dessen behaupten, was der Lauf laut angesagt hat (Review-Fund). _JobCnt
    # traegt nur dann eine Messung, wenn w2u_run_all wirklich gelaufen ist; in
    # jedem anderen Modus stuende dort der ungenutzte Vorgabe- oder --jobs-Wert
    # und behauptete eine Parallelitaet, die es nie gab.
    if [ "$_VerifyOnly" = "1" ]; then
        printf ' Parallelitaet   : entfaellt (nur Verifikation, kein Transfer)\n'
    elif [ "$_ParMode" = "einstroemig" ]; then
        printf ' Parallelitaet   : keine (einstroemiger Lauf, ein rsync-Prozess)\n'
    else
        printf ' Parallelitaet   : %s\n' "$_JobCnt"
    fi

    case "$_ListState" in
        ok)
            printf ' Chunks          : %s laut Liste, %s Ergebniszeile(n), %s mit Wiederholung, %s fehlgeschlagen\n' \
                   "$_Chunks" "$_Lines" "$_Retried" "$_Bad"
            ;;
        unbekannt)
            if [ "$_Lines" -gt 0 ]; then
                printf ' Chunks          : %s Ergebniszeile(n), aber KEINE CHUNKLISTE bekannt - wieviele es haetten sein muessen, ist nicht feststellbar\n' "$_Lines"
            else
                printf ' Chunks          : keine CHUNKLISTE, keine Ergebniszeilen - es gibt keine Chunk-Buchfuehrung\n'
            fi
            # Reihenfolge: --verify-only gewinnt. Beide Bedingungen koennen
            # gleichzeitig wahr sein (ein Verify-Only-Lauf in einer Aufrufform,
            # die auch einstroemig waere) - der Text "der Sweep hat
            # uebertragen" waere dort schlicht falsch, denn dieser Modus
            # uebertraegt nichts.
            if [ "$_VerifyOnly" = "1" ]; then
                :
            elif [ "$_ParMode" = "einstroemig" ]; then
                printf '   Einstroemiger Lauf: es wurde bewusst nicht zerlegt, der Sweep hat uebertragen.\n'
                printf '   Das Urteil traegt hier allein der Dateizahl-Vergleich.\n'
            elif [ "$_VerifyOnly" != "1" ]; then
                printf '   Ohne --verify-only ist das ein Lauf, der zerlegen sollte und dessen Massstab fehlt.\n'
            fi
            ;;
        *)
            printf ' Chunks          : CHUNKLISTE %s (%s) - die Vollstaendigkeit ist damit NICHT pruefbar\n' \
                   "$_ListState" "$_ChunkListFile"
            ;;
    esac

    if [ "$_ResultState" != "ok" ]; then
        _Detail=1
        printf '\n ERGEBNISDATEI %s (%s)\n' "$_ResultState" "$_ResultFile"
        printf '   Sie ist die einzige Stelle, an der ein fehlgeschlagener Chunk sichtbar wird.\n'
    fi

    # Die Filter der Detailblöcke sind IDENTISCH mit denen der Zaehlung oben -
    # eine Liste, die mehr Zeilen zeigt als ihre eigene Zahl nennt, laesst an
    # der ganzen Buchfuehrung zweifeln. Kaputte Zeilen erscheinen deshalb nur
    # im FORMAT-Block, nicht zusaetzlich unter den Exit-Codes.
    if [ "$_Malformed" -gt 0 ]; then
        _Detail=1
        printf '\n %s Ergebniszeile(n) mit ungueltigem FORMAT (erwartet: Name<TAB>rc<TAB>Versuche):\n' "$_Malformed"
        awk -F'\t' '
            length($0) == 0 { next }
            (NF != 3 || $1 == "" || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/) && _N < 20 { printf "   %s\n", $0; _N++ }
        ' "$_ResultFile" || printf '   (Liste konnte nicht gelesen werden)\n'
        printf '   Nicht auswertbar heisst nicht sauber.\n'
    fi

    if [ "$_Bad" -gt 0 ]; then
        _Detail=1
        printf '\n FEHLGESCHLAGENE CHUNKS (Exit 23/24 = Dateien fehlen still!):\n'
        awk -F'\t' '
            length($0) == 0 { next }
            (NF != 3 || $1 == "" || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/) { next }
            $2 != "0" { printf "   %s  Exit %s\n", $1, $2 }
        ' "$_ResultFile" || printf '   (Liste konnte nicht gelesen werden)\n'
    fi

    if [ "$_MissCnt" -gt 0 ]; then
        _Detail=1
        printf '\n %s CHUNK(S) OHNE ERGEBNISZEILE - nicht (vollstaendig) uebertragen:\n' "$_MissCnt"
        printf '%s\n' "$_Missing"
        if [ "$_MissCnt" -gt 20 ]; then
            printf '   ... und %s weitere\n' "$((_MissCnt - 20))"
        fi
    fi

    if [ "$_DupCnt" -gt 0 ]; then
        _Detail=1
        printf '\n %s CHUNK(S) DOPPELT im Ergebnisprotokoll - die Zeilenzahl allein taeuscht Vollstaendigkeit vor:\n' "$_DupCnt"
        printf '%s\n' "$_Dupes"
        if [ "$_DupCnt" -gt 20 ]; then
            printf '   ... und %s weitere\n' "$((_DupCnt - 20))"
        fi
    fi

    if [ "$_UnkCnt" -gt 0 ]; then
        _Detail=1
        printf '\n %s ERGEBNISZEILE(N) ZU UNBEKANNTEN CHUNKS - Protokoll und Chunkliste gehoeren nicht zusammen:\n' "$_UnkCnt"
        printf '%s\n' "$_Unknown"
        if [ "$_UnkCnt" -gt 20 ]; then
            printf '   ... und %s weitere\n' "$((_UnkCnt - 20))"
        fi
    fi

    if [ "$_Detail" -eq 1 ]; then
        printf '\n'
    fi
    if [ "$_DoVerify" = "1" ]; then
        _Remote="$(w2u_count_remote)"
        _Local="$(w2u_count_local)"
        printf ' Dateizahl       : remote %s / lokal %s\n' "${_Remote:-?}" "${_Local:-?}"
        if [ -n "$_ExcludeFrom" ]; then
            # Ausdruecklich NICHT bindend: bei aktiven Ausschluessen sind die
            # Zahlen wirklich nur orientierend. Die Konsequenz daraus ist nicht
            # "dann ignorieren wir sie", sondern "dann traegt dieser Vergleich
            # das Urteil nicht" - und war er der einzige, traegt es niemand.
            printf '   (Hinweis: Ausschluesse aktiv, Zahlen nur orientierend - dieser Vergleich traegt kein Urteil)\n'
        elif [ -z "$_Remote" ] || [ -z "$_Local" ]; then
            printf '   Dateizahl nicht ermittelbar - die Vollstaendigkeit ist damit NICHT bestaetigt\n'
            _Fail=1
        else
            # Erst hier wurden zwei belastbare Zahlen wirklich verglichen.
            _Binding=1
            if [ "$_Remote" != "$_Local" ]; then
                # Ab hier wird die Zahl zu NAMEN aufgeloest. Zwei Gruende, und
                # der zweite ist der eigentliche:
                # 1) Eine nackte Zahl ist als Diagnose nutzlos - der Anwender
                #    weiss nicht, welche Datei fehlt oder ueberzaehlig ist, und
                #    genau das braucht er, bevor er die Quelle verschrottet.
                # 2) Eine rsync-Temp-Datei aus einem hart abgebrochenen Lauf
                #    (nachgemessen: "pkill -9" laesst ".big.bin.AoO9Ya" liegen)
                #    machte JEDEN spaeteren, vollstaendigen Lauf dauerhaft zum
                #    FAIL. Ein falsches FAIL auf dem dokumentierten
                #    Wiederaufnahme-Weg (Spec 1.3) ist kein Schoenheitsfehler:
                #    es ist die Meldung, die niemand mehr wegbekommt.
                # Der zusaetzliche Listing-Lauf kostet Zeit - er laeuft nur auf
                # diesem Zweig, also nur wenn ohnehin etwas nicht stimmt.
                _NdFile="${_TmpDir:-${TMPDIR:-/tmp}}/w2u.namediff.$$"
                _NdRc=0
                w2u_name_diff "$_NdFile" || _NdRc=$?
                if [ "$_NdRc" -ne 0 ]; then
                    # Nicht ermittelbar ist nicht "in Ordnung": die Abweichung
                    # steht, nur ihr Grund bleibt offen.
                    printf '   ABWEICHUNG in der Dateizahl!\n'
                    printf '   Welche Dateien abweichen, liess sich NICHT ermitteln - Abweichung bleibt bestehen.\n'
                    _Fail=1
                else
                    _NdMiss="$(awk -F'\t' '$1 == "R" { _N++ } END { print _N + 0 }' "$_NdFile")" || _NdMiss=""
                    _NdOrph="$(awk -F'\t' '$1 == "T" { _N++ } END { print _N + 0 }' "$_NdFile")" || _NdOrph=""
                    _NdExtra="$(awk -F'\t' '$1 == "L" { _N++ } END { print _N + 0 }' "$_NdFile")" || _NdExtra=""
                    # "x" trennt die drei Felder: ohne Trenner wuerde ein
                    # leeres Feld einfach verschwinden (""+"0"+"0" = "00",
                    # rein numerisch) und der Guard bliebe stumm - genau das
                    # ist der Bug, den dieser case abfangen soll.
                    case "x${_NdMiss}x${_NdOrph}x${_NdExtra}" in
                        *xx*|*[!0-9x]*)
                            printf '   ABWEICHUNG in der Dateizahl!\n'
                            printf '   Welche Dateien abweichen, liess sich NICHT auswerten - Abweichung bleibt bestehen.\n'
                            _Fail=1
                            _NdMiss=0; _NdOrph=0; _NdExtra=0
                            ;;
                    esac
                    # Die Ueberschrift steht VOR den Listen, aber nur wenn die
                    # Abweichung wirklich eine ist: eine abgebrochene
                    # Temp-Datei allein soll keinen Bericht "ABWEICHUNG" rufen
                    # lassen, den der Anwender dann drei Zeilen weiter
                    # entkraeftet findet. Deshalb erst zaehlen, dann drucken.
                    if [ "$_NdMiss" -gt 0 ] || [ "$_NdExtra" -gt 0 ] \
                       || { [ "$_NdMiss" -eq 0 ] && [ "$_NdExtra" -eq 0 ] && [ "$_NdOrph" -eq 0 ]; }; then
                        printf '   ABWEICHUNG in der Dateizahl!\n'
                    fi
                    if [ "$_NdMiss" -gt 0 ]; then
                        printf '   %s Datei(en) FEHLEN am Ziel:\n' "$_NdMiss"
                        awk -F'\t' '$1 == "R" && _N < 20 { printf "     %s\n", $2; _N++ }' "$_NdFile" \
                            || printf '     (Liste konnte nicht gelesen werden)\n'
                        if [ "$_NdMiss" -gt 20 ]; then
                            printf '     ... und %s weitere\n' "$((_NdMiss - 20))"
                        fi
                        _Fail=1
                    fi
                    if [ "$_NdExtra" -gt 0 ]; then
                        printf '   %s Datei(en) am Ziel OHNE Gegenstueck in der Quelle:\n' "$_NdExtra"
                        awk -F'\t' '$1 == "L" && _N < 20 { printf "     %s\n", $2; _N++ }' "$_NdFile" \
                            || printf '     (Liste konnte nicht gelesen werden)\n'
                        if [ "$_NdExtra" -gt 20 ]; then
                            printf '     ... und %s weitere\n' "$((_NdExtra - 20))"
                        fi
                        _Fail=1
                    fi
                    if [ "$_NdOrph" -gt 0 ]; then
                        # Die einzige entschuldigte Klasse - und sie wird
                        # NAMENTLICH genannt, jede einzelne. Entschuldigt wird
                        # nur, was die Form einer rsync-Temp-Datei hat UND
                        # dessen Originaldatei in der Quelle steht; alles andere
                        # steht oben unter L und faellt durch.
                        printf '   %s abgebrochene rsync-Temp-Datei(en) am Ziel - NICHT als Abweichung gewertet:\n' "$_NdOrph"
                        awk -F'\t' '$1 == "T" && _N < 20 { printf "     %s\n", $2; _N++ }' "$_NdFile" \
                            || printf '     (Liste konnte nicht gelesen werden)\n'
                        if [ "$_NdOrph" -gt 20 ]; then
                            printf '     ... und %s weitere\n' "$((_NdOrph - 20))"
                        fi
                        printf '     Sie stammen aus einem hart abgebrochenen Lauf (die Originaldatei ist da).\n'
                        printf '     Nach dem Bericht loeschbar; hier zaehlt sie nicht gegen die Vollstaendigkeit.\n'
                    fi
                    if [ "$_NdMiss" -eq 0 ] && [ "$_NdExtra" -eq 0 ] && [ "$_NdOrph" -eq 0 ]; then
                        # Zahlen verschieden, Namen deckungsgleich: dann hat
                        # sich zwischen den beiden Zaehlungen etwas geaendert
                        # (jemand schreibt noch dorthin) - kein Freispruch.
                        printf '   Die Zahlen gehen auseinander, die Namen aber nicht - schreibt noch jemand an Quelle oder Ziel?\n'
                        _Fail=1
                    fi
                fi
                rm -f "$_NdFile"
            fi
        fi
    else
        printf ' Dateizahl       : Vergleich uebersprungen (--no-verify)\n'
    fi

    # ---- Widerspruch: alle Chunks melden Erfolg, am Ziel liegt nichts -------
    # Die eine Tuer, die --no-verify noch offen laesst: dort setzt die
    # Chunk-Buchfuehrung allein "_Binding=1", ein PASS heisst dann nur "jeder
    # Chunk hat rc 0 gemeldet" - und genau dieses Signal hat in diesem Projekt
    # gelogen (openrsync liefert rc 0 und uebertraegt nichts, siehe Kopf bei
    # _SrcRoot). Ein Widerspruch ist kein PASS, also gehoert er hierher.
    #
    # Zwei Bedingungen MUESSEN zusammenkommen, sonst waere das ein falsches FAIL
    # auf einem voellig normalen Weg:
    #   - das Ziel ist um NULL KB gewachsen, UND
    #   - am Ziel steht keine einzige regulaere Datei.
    # Die zweite Bedingung ist es, die die Wiederaufnahme rettet: ein zweiter
    # Lauf ueber einen vollstaendigen Zielbaum uebertraegt legitim null Bytes -
    # dort liegen aber Dateien, und der Lauf bleibt PASS. Trockenlauf und
    # --verify-only sind ausgenommen (sie uebertragen nichts, das ist kein
    # Widerspruch, sondern ihr Zweck).
    #
    # "$_Local" wird wiederverwendet, wenn der Bericht die Zahl schon hat, sonst
    # neu ermittelt - unter --no-verify ist sie leer, und leer heisst "nicht
    # ermittelbar". Auf einer LEEREN Zeichenkette ist der Vergleich mit "0"
    # falsch, die Pruefung schweigt dann also: keine Aussage statt einer
    # erfundenen. Verlassen darf sich darauf niemand, deshalb steht es hier.
    #
    # ANNAHME: eine Quelle enthaelt mindestens eine regulaere Datei. WAS SIE
    # BRICHT: ein Quellbaum aus ausschliesslich leeren Verzeichnissen - der
    # bekaeme hier ein falsches FAIL. Bewusst so: dieser Baum ist pathologisch,
    # und die Richtung des Irrtums ist die richtige.
    if [ "$_VerifyOnly" != "1" ] && [ "$_DryRun" != "1" ] && [ "$_ParMode" = "parallel" ] \
       && [ "$_ResultState" = "ok" ] && [ "$_ListState" = "ok" ] \
       && [ "$_Lines" -gt 0 ] && [ "$_Bad" -eq 0 ] && [ "$_Malformed" -eq 0 ] \
       && [ -n "$_ParKbBefore" ] && [ -n "$_ParKbAfter" ] && [ "$_ParKbAfter" -le "$_ParKbBefore" ]; then
        _GrowFiles="$_Local"
        [ -n "$_GrowFiles" ] || _GrowFiles="$(w2u_count_local)"
        if [ "$_GrowFiles" = "0" ]; then
            printf '\n WIDERSPRUCH: alle %s Chunks melden rc 0, aber die parallele Phase hat NICHTS ans Ziel gebracht\n' "$_Lines"
            printf '   (Ziel davor %s KB, danach %s KB, und keine einzige Datei am Ziel).\n' "$_ParKbBefore" "$_ParKbAfter"
            printf '   Ein rc 0 ohne uebertragene Daten ist in diesem Projekt gemessen worden -\n'
            printf '   "jeder Chunk meldet Erfolg" ist damit allein kein Nachweis.\n'
            _Fail=1
        fi
    fi

    # Der Ausgang des Vergleichslaufs gehoert in das BERICHTSERGEBNIS, nicht
    # nur in den Exit-Code von main(). Wer ihn dort mit "|| true" verwirft, laesst diesen
    # Bericht "PASS - Transfer vollstaendig" drucken, NACHDEM der Verify
    # Befunde ausgegeben hat - und PASS ist hier die Freigabe, die
    # Quellmaschine zu verschrotten.
    #
    # Bewusst KEIN "_Binding=1": ein Verify OHNE Befunde ist keine Schicht, die
    # dieser Bericht allein tragen kann. Er lief mit derselben Filtersemantik,
    # an der schon der Dateizahl-Vergleich sein Urteil verliert, sobald
    # Ausschluesse aktiv sind - und genau darauf beruht die Ablehnung von
    # "--verify-only + --exclude-from" im Parser (dieser Fall hat KEINE bindende
    # Schicht). Diese Schicht darf also FAIL setzen, aber nie allein ein PASS
    # tragen. Wer hier "_Binding=1" ergaenzt, hebt jene Ablehnung still auf.
    case "$_VerifyState" in
        befunde)
            printf ' Verify          : BEFUNDE - Quelle und Ziel sind NICHT gleich (%s/verify.log)\n' "${_LogDir%/}"
            _Fail=1
            ;;
        sauber)
            if [ "${_VerifyExcD:-0}" -gt 0 ] && [ "${_VerifyExcN:-0}" -eq 0 ]; then
                # Nur Ordner: keine Pruefsummen-Aussage fuer Dateien, die es nicht gibt.
                printf ' Verify          : OK, 0 Datei(en) und %s Ordner mit Datum ausserhalb des Ziel-Dateisystems (Ordner per Quelldatum geprueft), siehe verify-ausnahmen.log\n' "$_VerifyExcD"
            elif [ "${_VerifyExcD:-0}" -gt 0 ]; then
                printf ' Verify          : OK, %s Datei(en) und %s Ordner mit Datum ausserhalb des Ziel-Dateisystems (Dateien per Pruefsumme gleich, Ordner per Quelldatum geprueft), siehe verify-ausnahmen.log\n' "${_VerifyExcN:-0}" "$_VerifyExcD"
            elif [ "${_VerifyExcN:-0}" -gt 0 ]; then
                printf ' Verify          : OK, %s Datei(en) mit Datum ausserhalb des Ziel-Dateisystems (Inhalt per Pruefsumme gleich), siehe verify-ausnahmen.log\n' "$_VerifyExcN"
            else
                printf ' Verify          : Vergleichslauf ohne Befunde\n'
            fi
            ;;
        *)
            :
            ;;
    esac
    # WAS verglichen wurde, gehoert dazu. "Vergleichslauf ohne Befunde" stand
    # bisher gleichlautend da, egal ob mit oder ohne --checksum - und der
    # Unterschied ist erheblich: ohne -c vergleicht rsync Groesse und
    # Zeitstempel, eine inhaltlich veraenderte Datei GLEICHER Groesse und
    # Zeit faellt dabei nicht auf (mit -c faellt sie auf, an openrsync
    # nachgemessen). Wer den Bericht spaeter liest, muss wissen, welche der
    # beiden Aussagen er in der Hand hat.
    if [ -n "$_VerifyState" ]; then
        if [ "$_DoChecksum" = "1" ]; then
            printf '   Verglichen wurden INHALTE (Pruefsummen), dazu Groesse und Zeitstempel.\n'
        else
            printf '   Verglichen wurden nur Groesse und Zeitstempel, NICHT die Inhalte (dafuer --checksum).\n'
        fi
    fi

    # Issue #24: wann sich die Windows-Quelle fruehestens selbst abschaltet.
    # Nur Anzeige - ohne Marker (alte Windows-Version) oder ohne erfolgreiche
    # Abfrage fehlt die Zeile, und der Bericht ist byte-gleich wie vor #24.
    local _SrcClose=""
    if [ -n "$_SrcIdleDays" ] && [ -n "$_SrcSeen" ]; then
        _SrcClose="$(w2u_close_date "$_SrcSeen" "$_SrcIdleDays")" || _SrcClose=""
    fi
    if [ -n "$_SrcClose" ]; then
        printf ' Quelle aus      : fruehestens %s (Windows schaltet sich nach %s Tagen ohne Zugriff selbst ab und loescht win2unix)\n' "$_SrcClose" "$_SrcIdleDays"
    fi

    # DIE REGEL, positiv formuliert und an genau EINER Stelle (Re-Review Task 8):
    # PASS setzt mindestens eine BINDENDE Beweisschicht voraus. Bindend ist eine
    # Schicht nur, wenn ihr Ergebnis "$_Fail" setzen KANN - die Chunk-
    # Buchfuehrung also wirklich Namensmengen verglichen hat, oder zwei
    # belastbare Dateizahlen wirklich gegeneinander standen. Ein Vergleich, der
    # nur angestossen und dann als "orientierend" entwertet wurde, ist keine.
    #
    # Diese Regel ersetzt das Sammeln von Ausnahmen. Die beiden Loecher davor
    # ("--verify-only --no-verify", danach "--verify-only --exclude-from") waren
    # PRODUKTE zweier je einzeln gepruefter Formen; die naechste Kombination
    # waere wieder eine gewesen. Wer hier eine Schicht hinzufuegt, muss nur an
    # der Stelle, an der sie wirklich vergleicht, "_Binding=1" setzen.
    #
    # ANNAHME dieser Regel: "_Binding=1" wird NUR dort gesetzt, wo wirklich
    # verglichen wurde - nicht dort, wo ein Vergleich angestossen oder geplant
    # wurde. Genau zwei Stellen setzen es heute: der Namensabgleich der
    # Chunk-Buchfuehrung und der Dateizahl-Vergleich mit zwei belastbaren
    # Zahlen. WAS SIE BRICHT: ein "_Binding=1" vor einer Pruefung statt nach
    # ihr, oder eines an einer Schicht, die FAIL setzen kann aber kein PASS
    # tragen darf (der Verify - siehe die Begruendung dort). Der Bruch ist
    # lautlos: dieser Bericht meldete dann PASS fuer einen Lauf, der nichts
    # geprueft hat, und PASS ist die Freigabe zum Verschrotten der Quelle. Es
    # gibt keinen Test, der ein falsches "_Binding=1" allgemein faengt -
    # gepinnt sind nur die bekannten Kombinationen. Diese Zeile ist deshalb
    # eine Stelle, an der man nicht "aufraeumt".
    if [ "$_Binding" -eq 0 ]; then
        _Fail=1
        printf '\n KEINE Beweisschicht war bindend - PASS waere eine Behauptung.\n'
        printf '   Dieser Lauf hat nichts Falsches gefunden, aber auch nichts geprueft.\n'
    fi

    printf '\n'
    if [ "$_Fail" -eq 0 ]; then
        printf ' ERGEBNIS: PASS - Transfer vollstaendig.\n'
    else
        printf ' ERGEBNIS: FAIL - NICHT verschrotten, Logs pruefen: %s\n' "$_LogDir"
    fi
    printf '========================================================\n\n'
    return "$_Fail"
}

# ---------------------------------------------------------------------------
# CLI, Preflight, Ablaufsteuerung (Spec 5.1/5.2).
# ---------------------------------------------------------------------------

# Holt den Wert einer Option und faengt die zwei Faelle ab, an denen ein
# naiver "$2"-Zugriff scheitert. Sie muessen BEIDE einzeln stehen - jede fuer
# sich sieht wie ein Sonderfall aus, ihr Produkt ist der Fehler:
#   a) die Option steht am ENDE der Befehlszeile: "$2" ist unter "set -u" ein
#      "unbound variable" mitten im Parser (Abbruch ohne verwertbare Meldung),
#      und ohne set -u ein leerer Wert, mit dem der Lauf weiterliefe;
#   b) der Option folgt die NAECHSTE OPTION: "--jobs --dry-run" wuerde
#      "--dry-run" als Wert verschlucken - die Option waere weg, der Wert
#      Unsinn, und beides faellt erst Stunden spaeter auf.
# Der Wert kommt ueber eine Variable zurueck, NICHT ueber eine
# Kommandosubstitution: w2u_die beendete darin nur die Subshell, der Aufrufer
# liefe mit leerem Wert weiter (dieselbe Falle wie in w2u_decompose).
w2u_take_arg() {
    local _Opt="$1" _Val="${2-}"
    if [ -z "$_Val" ]; then
        w2u_die "Option $_Opt braucht ein Argument, hat aber keines bekommen"
    fi
    case "$_Val" in
        -*)
            w2u_die "Option $_Opt braucht ein Argument, bekam aber die Option '$_Val' - fehlt der Wert?"
            ;;
    esac
    _ArgVal="$_Val"
}

# Schaltet den Transfer auf EINEN Strom um - die einzige Stelle, die das tut.
# <grund> nennt, warum die parallele Phase nicht laufen kann.
#
# Drei Dinge gehoeren zusammen und deshalb in EINE Funktion (aufgerufen aus dem
# Parser UND aus dem Preflight - zwei Stellen, an denen die Umschaltung noetig
# werden kann, und getrennte Kopien liefen garantiert auseinander):
#
# 1) Der Rueckfall wird ANGESAGT. Wer dieses Werkzeug benutzt, tut es wegen der
#    Parallelitaet; still auf einen Strom zurueckzufallen waere dieselbe
#    Fehlerklasse wie der lautlose Ausfall, gegen den der Modulwurzel-Fix steht.
# 2) Ohne Zerlegung gibt es KEINE Chunk-Buchfuehrung. Das Urteil haengt dann
#    allein am Dateizahl-Vergleich - und faellt der auch weg (--no-verify, oder
#    --exclude-from, das ihn zu einer blossen Orientierung macht), bleibt keine
#    bindende Beweisschicht und der Lauf koennte nur FAIL melden. Dieselbe Lage
#    wie bei "--verify-only + --exclude-from", nur aus anderen Faktoren: also
#    gleich ablehnen statt nach Stunden FAIL zu melden.
# 3) --verify-only ist ausgenommen: dieser Modus uebertraegt ohnehin nichts, die
#    Aufrufform spielt dort keine Rolle.
w2u_einstroemig() {
    local _Grund="$1" _Weg="$2"
    _ParMode="einstroemig"
    _ParDst=""
    if [ "$_VerifyOnly" -eq 1 ]; then
        return 0
    fi
    if [ "$_DryRun" -eq 0 ]; then
        if [ "$_DoVerify" -eq 0 ]; then
            w2u_die_setup "Diese Aufrufform uebertraegt einstroemig ($_Grund), es gibt also keine Chunk-Buchfuehrung. Zusammen mit --no-verify bliebe KEINE bindende Beweisschicht - der Bericht koennte nur FAIL melden. Entweder --no-verify weglassen, oder parallel uebertragen: $_Weg"
        fi
        if [ -n "$_ExcludeFrom" ]; then
            w2u_die_setup "Diese Aufrufform uebertraegt einstroemig ($_Grund), es gibt also keine Chunk-Buchfuehrung; mit --exclude-from ist zugleich der Dateizahl-Vergleich nur orientierend. Es bliebe keine bindende Beweisschicht, der Lauf endete zwangslaeufig mit FAIL. Parallel uebertragen, dann traegt die Chunk-Buchfuehrung das Urteil auch mit Ausschluessen: $_Weg"
        fi
    fi
    w2u_warn "Diese Aufrufform uebertraegt EINSTROEMIG, nicht parallel: $_Grund. Der Transfer laeuft vollstaendig und wird verifiziert, dauert aber laenger. Weil es ohne Zerlegung keine Chunk-Buchfuehrung gibt, haengt das Urteil allein am Dateizahl-Vergleich - laesst der sich nicht ermitteln, meldet der Bericht FAIL. $_Weg"
}

# Setzt _SrcUrl, _DstDir, _DstRoot und die Optionen.
#
# Zielpfad-Semantik wie bei rsync: der Slash am ENDE DER QUELLE entscheidet,
# nicht der am Ziel.
#
# Die Kombinationspruefungen am Ende sind der eigentliche Inhalt dieser
# Funktion. Die Lehre aus den beiden PASS-Loechern in w2u_report: die Fehler
# entstehen nicht an einzelnen Flaggen, sondern an ihren PRODUKTEN. Deshalb
# steht hier eine ausdrueckliche Regel, wann eine Kombination abgelehnt wird:
#
#   ABGELEHNT wird sie, wenn sie kein tragfaehiges Urteil erzeugen KANN, oder
#   wenn ihre Wirkung dem widerspricht, was der Anwender ausdruecklich verlangt
#   hat (er bekaeme weniger Pruefung, als er angefordert hat, und merkt es nicht).
#   GEWARNT wird, wenn eine Option wirkungslos bleibt, der Lauf aber ehrlich
#   ist - also kein Urteil faellt, das jemanden zum Verschrotten der Quelle
#   verleiten koennte.
#
# Abgelehnt wird beim PARSEN, nicht nach Stunden Arbeit: ein Lauf, der
# strukturell nur FAIL melden kann, darf nicht erst den ganzen Bestand lesen.
w2u_parse_args() {
    local _Pos=0 _Base _Rest _SrcHost _SrcModule _Weg _SrcSlash=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --jobs)         w2u_take_arg "$1" "${2-}"; _JobCnt="$_ArgVal"; shift 2 ;;
            --exclude-from) w2u_take_arg "$1" "${2-}"; _ExcludeFrom="$_ArgVal"; shift 2 ;;
            --log-dir)      w2u_take_arg "$1" "${2-}"; _LogDir="$_ArgVal"; shift 2 ;;
            --rsync)        w2u_take_arg "$1" "${2-}"; _RsyncBin="$_ArgVal"; shift 2 ;;
            --verify-only)  _VerifyOnly=1; shift ;;
            --no-verify)    _DoVerify=0; shift ;;
            --checksum)     _DoChecksum=1; shift ;;
            --dry-run)      _DryRun=1; shift ;;
            --status-file)  w2u_take_arg "$1" "${2-}"; _StatusFile="$_ArgVal"; shift 2 ;;
            --chown)        w2u_take_arg "$1" "${2-}"; _Chown="$_ArgVal"; shift 2 ;;
            --neu-zuerst)   w2u_take_arg "$1" "${2-}"; _NewDays="$_ArgVal"; shift 2 ;;
            --name)         w2u_take_arg "$1" "${2-}"; _TgtName="$_ArgVal"; shift 2 ;;
            --anlegen)      _MkDst=1; shift ;;
            --version)      printf 'win2unix pull.sh %s\n' "$W2U_VERSION"; exit 0 ;;
            -h|--help)      w2u_usage; exit 0 ;;
            -*)             w2u_die "unbekannte Option: $1" ;;
            *)
                if [ "$_Pos" -eq 0 ]; then
                    _SrcUrl="$1"
                elif [ "$_Pos" -eq 1 ]; then
                    _DstDir="$1"
                else
                    w2u_die "zu viele Argumente: $1"
                fi
                _Pos=$((_Pos + 1))
                shift
                ;;
        esac
    done

    [ -n "$_SrcUrl" ] || { w2u_usage; exit 2; }
    [ -n "$_DstDir" ] || { w2u_usage; exit 2; }
    # Zuerst numerisch pruefen: die Kombinationspruefungen unten rechnen mit
    # _JobCnt, und ein "-eq" auf "abc" waere ein roher Shell-Fehler statt einer
    # Meldung.
    case "$_JobCnt" in
        ''|*[!0-9]*) w2u_die "--jobs braucht eine Zahl, bekam: $_JobCnt" ;;
    esac
    if [ "$_JobCnt" -gt "$_JobsMax" ]; then
        w2u_die "--jobs $_JobCnt ist zu viel (Obergrenze $_JobsMax): es wuerden $_JobCnt rsync-Prozesse gleichzeitig auf EINE alte Windows-Kiste losgehen. Die Auto-Messung eskaliert bis 8; alles darueber ist Handarbeit, und ab hier ist es ein Tippfehler."
    fi
    # Spec 5.3: SCHWELLE = 4 * P_max, und P_max ist "Vorgabe 8 ODER der Wert aus
    # --jobs". Genau diese zweite Haelfte fehlte (Fund im Abschluss-Review):
    # _JobCnt setzte nur die Zahl der Worker, waehrend Zerlegungsschwelle und
    # Chunkgroesse weiter mit 8 rechneten. Nachgerechnet an der gemessenen
    # Datenlage (Fall A, 308 Arbeitspakete) ergab "--jobs 32" damit 31 Chunks -
    # WENIGER Chunks als Worker, also mindestens ein Worker ohne Arbeit und kein
    # Work-Stealing mehr. Genau das, was die Formel aus Spec 5.5 verhindern
    # soll. Mit angehobenem _PMax sind es 103 Chunks auf 32 Worker.
    # Nur ANHEBEN, nie senken: "--jobs 2" darf die Zerlegung nicht groeber
    # machen als die Vorgabe - grobe Chunks sind der Weg zurueck zum Fall
    # "4 Chunks fuer 8 Worker", von dem w2u_chunk handelt.
    if [ "$_JobCnt" -gt "$_PMax" ]; then
        _PMax="$_JobCnt"
    fi
    case "$_SrcUrl" in
        rsync://*) : ;;
        *) w2u_die "Quelle muss mit rsync:// beginnen, bekam: $_SrcUrl" ;;
    esac

    # ---- Zielpfad-Semantik wie bei rsync ---------------------------------
    # Doppelte Schraegstriche im PFADTEIL der URL zusammenziehen (das "//" des
    # Schemas bleibt unangetastet). Ohne das wuerde "rsync://h/e//Archiv" den
    # modul-relativen Praefix zu "/Archiv" machen, und die Kuerzung des Ziels
    # ginge nie auf - der Lauf fiele stillschweigend auf einstroemig zurueck.
    # "tr -s" statt einer Muster-Ersetzung: in bash 3.2 landen die
    # Maskierungszeichen aus "${v//\/\//\/}" im Ergebnis (nachgemessen:
    # "rsync://10.0.0.1\/e\"), und eine Falle in der Pfadberechnung ist genau
    # das, was hier NICHT passieren darf.
    _Rest="$(printf '%s' "${_SrcUrl#rsync://}" | tr -s '/')" \
        || w2u_die "Quell-URL nicht normalisierbar: $_SrcUrl"
    _SrcUrl="rsync://$_Rest"
    # Erst die Schraegstriche am ZIEL abschneiden (mehrere sind erlaubt, "/"
    # bleibt "/"), dann anhand der QUELLE entscheiden.
    while [ "$_DstDir" != "/" ] && [ "${_DstDir%/}" != "$_DstDir" ]; do
        _DstDir="${_DstDir%/}"
    done
    case "$_SrcUrl" in
        */)
            [ -z "$_TgtName" ] || w2u_die "--name geht nur mit einer Quelle OHNE Schraegstrich am Ende (die Schraegstrich-Form schreibt den Inhalt direkt ins Ziel)"
            _SrcSlash=1
            # Inhalt direkt ins Ziel. Auch hier koennen mehrere Schraegstriche
            # stehen ("…/Archiv//"), sonst bliebe einer im Pfad stehen und
            # jeder daraus gebaute URL haette einen doppelten.
            while [ "${_SrcUrl%/}" != "$_SrcUrl" ]; do
                _SrcUrl="${_SrcUrl%/}"
            done
            _DstRoot="$_DstDir"
            ;;
        *)
            _Base="$(basename "$_SrcUrl")"
            if [ -n "$_TgtName" ]; then
                # Der INHALT der Quelle landet in <ziel>/<name> - fuer alles
                # Weitere (Zwischenordner, Sperre, Link) ist das einfach ein
                # anderer Name fuer <ziel>/NAME.
                case "$_TgtName" in
                    .|..|*/*|-*) w2u_die "--name: ungueltiger Ordnername '$_TgtName' (kein /, nicht . oder .., beginnt nicht mit -)" ;;
                esac
                _Base="$_TgtName"
            fi
            if [ "$_DstDir" = "/" ]; then
                _DstRoot="/$_Base"
            else
                _DstRoot="$_DstDir/$_Base"
            fi
            ;;
    esac
    # Erst NACH dem Abschneiden pruefbar: "rsync://10.0.0.1/" ist ohne den
    # Schraegstrich nur noch ein Host ohne Modul, und ein Transfer der
    # Daemon-Wurzel gibt es nicht. Ohne diese Pruefung waere _DstRoot
    # "<ziel>/10.0.0.1" und der Lauf liefe erst beim Listing auf.
    case "${_SrcUrl#rsync://}" in
        */*) : ;;
        *)   w2u_die "Quelle braucht Host UND Modul: rsync://<host>/<modul>[/<pfad>], bekam: $_SrcUrl" ;;
    esac

    # ---- Modulwurzel, Praefix, Pfade der parallelen Phase -----------------
    # Siehe die Herleitung im Kopf bei _SrcRoot: die Worker MUESSEN die
    # Modulwurzel als Quelle bekommen, sonst uebertragen sie nichts.
    _Rest="${_SrcUrl#rsync://}"
    _SrcHost="${_Rest%%/*}"
    _Rest="${_Rest#*/}"
    _SrcModule="${_Rest%%/*}"
    case "$_Rest" in
        */*) _SrcPrefix="${_Rest#*/}" ;;
        *)   _SrcPrefix="" ;;
    esac
    _SrcRoot="rsync://$_SrcHost/$_SrcModule"
    _ParSrc="$_SrcRoot"
    # _ParDst ist definiert durch "_ParDst/<praefix> == _DstRoot". Praktisch:
    # _DstRoot von hinten um den Praefix kuerzen. Geht das nicht exakt auf,
    # gibt es KEIN Ziel, in das die modul-relativen Eintraege passen - dann
    # laeuft der Transfer einstroemig ueber den Sweep. Das Anfuehrungszeichen
    # im Muster ist Pflicht: ein Praefix mit *, ? oder [ waere sonst ein Glob.
    _Stage=0
    _StageDir=""
    _StageLeaf=""
    _StageLock=""
    _StageLink=""
    if [ -z "$_SrcPrefix" ]; then
        _ParDst="$_DstRoot"
        _ParMode="parallel"
    elif [ "${_DstRoot%"/$_SrcPrefix"}" != "$_DstRoot" ]; then
        _ParDst="${_DstRoot%"/$_SrcPrefix"}"
        [ -n "$_ParDst" ] || _ParDst="/"
        _ParMode="parallel"
    elif [ "$_SrcSlash" -eq 0 ]; then
        # Issue #7: das Ziel ist IMMER <ziel>/NAME, egal wie tief die Quelle
        # liegt. Die Kuerzung geht nicht auf, also laeuft die parallele Phase
        # ueber einen Zwischenordner neben dem Ziel (Herleitung bei _Stage).
        # Nur OHNE Schraegstrich am Ende: dann ist <ziel>/NAME ein Verzeichnis,
        # das dieses Werkzeug anlegt und kurz umbenennen darf. MIT Schraegstrich
        # ist das Ziel ein Verzeichnis des Anwenders, das fremde Dateien
        # enthalten kann - das wird nie verschoben (Zweig darunter).
        _Stage=1
        _StageDir="$_DstDir/.w2u-stage-$_Base"
        [ "$_DstDir" = "/" ] && _StageDir="/.w2u-stage-$_Base"
        _StageLeaf="$_StageDir/$_SrcPrefix"
        _StageLock="$_StageDir.lock"
        _StageLink=".w2u-stage-$_Base/$_SrcPrefix"
        _ParDst="$_StageDir"
        _ParMode="parallel"
    else
        # Der Ratschlag MUSS zur Tiefe des Praefixes passen (Fund in Task 12,
        # gegen einen echten Daemon nachgemessen). Die Regel ist: das Ziel muss
        # auf dem GANZEN modul-relativen Pfad enden, nicht bloss auf dessen
        # letztem Teil. Bei einem Praefix aus EINEM Segment ist beides dasselbe,
        # da stimmt '<ziel>' - nachgemessen. Bei jedem tieferen Praefix ist
        # '<ziel>' aber exakt der Aufruf, der gerade abgelehnt wurde: der
        # Anwender folgte dem Vorschlag und landete wieder einstroemig.
        #
        # Zerlegt per Muster-Ersetzung statt per dirname: pull.sh braucht
        # dirname sonst nirgends, und dirname lieferte fuer ein einsegmentiges
        # Praefix "." - also '<ziel>/.', eine Verschlechterung genau des Falls,
        # der heute korrekt ist.
        case "$_SrcPrefix" in
            */*)
                _Weg="Volle Parallelitaet gibt es, wenn das Ziel auf dem GANZEN modul-relativen Pfad '$_SrcPrefix' endet - der Zwischenpfad gehoert also mit ins Zielverzeichnis: 'pull.sh $_SrcRoot/$_SrcPrefix <ziel>/${_SrcPrefix%/*}'. Dieses Zielverzeichnis muss vorher existieren (mkdir -p)."
                ;;
            *)
                _Weg="Volle Parallelitaet gibt es mit einer Quelle OHNE abschliessenden Schraegstrich, deren letzter Pfadteil das Ziel bildet - z.B. 'pull.sh $_SrcRoot/$_SrcPrefix <ziel>'."
                ;;
        esac
        w2u_einstroemig \
            "das Ziel '$_DstRoot' endet nicht auf '/$_SrcPrefix', die modul-relativen Eintraege passen also in kein Verzeichnis" \
            "$_Weg"
    fi

    # ---- Flag-Kombinationen: ABGELEHNT ------------------------------------
    if [ "$_VerifyOnly" -eq 1 ] && [ "$_DoVerify" -eq 0 ]; then
        # Nachgewiesenes Loch. Der eine Lauf soll NUR pruefen, der andere gar
        # nicht - zusammen bleibt weder Chunk-Buchfuehrung noch
        # Dateizahl-Vergleich, also keine bindende Beweisschicht. w2u_report riegelt das seit Task 8 zusaetzlich ab;
        # hier soll die sinnlose Kombination gar nicht erst starten.
        w2u_die "--verify-only und --no-verify widersprechen sich: der eine Lauf soll NUR pruefen, der andere gar nicht. Uebrig bliebe ein Lauf ohne jede bindende Beweisschicht - der Bericht koennte nur FAIL melden. Eines von beiden weglassen."
    fi
    if [ "$_VerifyOnly" -eq 1 ] && [ -n "$_ExcludeFrom" ]; then
        # Bei aktiven Ausschluessen ist der Dateizahl-Vergleich nur
        # orientierend und damit nicht bindend; ohne
        # Uebertragung gibt es zugleich keine Chunk-Buchfuehrung. Der Lauf
        # koennte nach der ganzen Pruefzeit nur FAIL melden - und dieses FAIL
        # saegte nichts ueber die Daten aus.
        w2u_die "--verify-only zusammen mit --exclude-from kann kein bindendes Urteil faellen: bei aktiven Ausschluessen sind die Dateizahlen nur orientierend, und ohne Uebertragung gibt es keine Chunk-Buchfuehrung. Der Lauf endete nach der gesamten Pruefzeit zwangslaeufig mit FAIL, ohne etwas ueber die Daten zu sagen. Entweder ohne --exclude-from pruefen, oder einen vollen Lauf fahren - dessen Chunk-Buchfuehrung traegt das Urteil auch mit Ausschluessen."
    fi
    if [ "$_VerifyOnly" -eq 1 ] && [ "$_DryRun" -eq 1 ]; then
        w2u_die "--verify-only und --dry-run sind zwei verschiedene Betriebsarten; eine von beiden wuerde stillschweigend ignoriert. Eines von beiden weglassen."
    fi
    if [ "$_DoVerify" -eq 0 ] && [ "$_DoChecksum" -eq 1 ]; then
        # Nicht bloss nutzlos, sondern irrefuehrend: wer --checksum tippt, will
        # die STAERKSTE Pruefung und bekaeme gar keine.
        w2u_die "--checksum verstaerkt genau die Verifikation, die --no-verify abschaltet - zusammen bewirkt --checksum NICHTS. Wer Byte-Gleichheit belegt haben will, laesst --no-verify weg."
    fi

    # ---- Flag-Kombinationen: nur GEWARNT ----------------------------------
    # Der Unterschied zur Ablehnung oben: ein Trockenlauf faellt kein Urteil
    # und uebertraegt nichts. Niemand kann sich durch ihn zum Verschrotten der
    # Quelle verleiten lassen - deshalb reicht hier der Hinweis.
    if [ "$_DryRun" -eq 1 ]; then
        if [ "$_DoChecksum" -eq 1 ]; then
            w2u_warn "--checksum bleibt im Trockenlauf wirkungslos"
        fi
        if [ "$_DoVerify" -eq 0 ]; then
            w2u_warn "--no-verify bleibt im Trockenlauf wirkungslos"
        fi
        if [ "$_JobCnt" -gt 0 ]; then
            w2u_warn "--jobs bleibt im Trockenlauf wirkungslos - es wird nichts uebertragen"
        fi
    fi
    if [ "$_VerifyOnly" -eq 1 ] && [ "$_JobCnt" -gt 0 ]; then
        w2u_warn "--jobs bleibt im Verify-Only-Lauf wirkungslos - es wird nichts uebertragen"
    fi
    if [ "$_VerifyOnly" -eq 0 ] && [ "$_DryRun" -eq 0 ] && [ "$_DoVerify" -eq 0 ]; then
        w2u_warn "--no-verify: der Vergleich mit der Quelle entfaellt. Ein PASS heisst dann nur noch 'jeder Chunk hat rc 0 gemeldet' - nicht 'Quelle und Ziel sind gleich'."
    fi

    case "$_NewDays" in
        ''|*[!0-9]*) w2u_die "--neu-zuerst erwartet eine Zahl von Tagen (0 = aus), bekam: '$_NewDays'" ;;
    esac

    # ---- --chown: alles hier, beim Parsen, damit ein Fehler Exit 3 ist ----
    if [ -n "$_Chown" ]; then
        w2u_resolve_owner "$_Chown"
        if [ "$(id -u)" -ne 0 ]; then
            w2u_die "--chown $_Chown braucht root: nur root darf Dateien einem anderen Benutzer geben. Als Dienst (w2u) laeuft pull.sh als root; von Hand: sudo bash pull.sh --chown ..."
        fi
        w2u_find_rsync
        if ! w2u_rsync_has_chown "$_RsyncBin"; then
            w2u_die "--chown: $_RsyncBin kennt die Option --chown nicht (openrsync?). GNU rsync ab 3.1 benutzen (--rsync PFAD)."
        fi
        _XChown="--chown=$_ChownIds"
    fi
}

# Kennt dieses rsync --chown? Die Hilfe wird ERST vollstaendig eingelesen und
# dann durchsucht - NICHT "rsync --help | grep -q": grep -q endet beim ersten
# Treffer, rsync stirbt beim Weiterschreiben an SIGPIPE, und unter pipefail
# meldet die Pipeline 141. Das galt als "kennt --chown nicht", Exit 3, der
# Dienst schaltete sich ab (10.2.16.104, 04.12.). Gemessen mit rsync 3.5.2 auf
# macOS: 198 von 200 Aufrufen falsch.
w2u_rsync_has_chown() {
    local _Help
    _Help="$("$1" --help 2>&1)" || true
    case "$_Help" in
        *--chown*) return 0 ;;
    esac
    return 1
}

# Loest U:G in uid:gid auf und setzt _ChownIds. pull.sh uebertraegt mit
# --numeric-ids - ein Name an rsync koennte dort anders gedeutet werden als
# gemeint. Unbekannte Namen sind ein Einrichtungsfehler (w2u_die beim Parsen).
w2u_resolve_owner() {
    local _Spec="$1" _User _Group _Uid _Gid=""
    case "$_Spec" in
        *:*) ;;
        *) w2u_die "--chown erwartet BENUTZER:GRUPPE, bekam: $_Spec" ;;
    esac
    _User="${_Spec%%:*}"
    _Group="${_Spec#*:}"
    [ -n "$_User" ] && [ -n "$_Group" ] || w2u_die "--chown erwartet BENUTZER:GRUPPE, bekam: $_Spec"
    _Uid="$(id -u "$_User" 2>/dev/null)" || _Uid=""
    case "$_Uid" in
        ''|*[!0-9]*) w2u_die "--chown: Benutzer '$_User' gibt es auf diesem Rechner nicht" ;;
    esac
    case "$_Group" in
        *[!0-9]*)
            if command -v getent >/dev/null 2>&1; then
                _Gid="$(getent group "$_Group" 2>/dev/null | cut -d: -f3)"
            elif command -v dscl >/dev/null 2>&1; then
                _Gid="$(dscl . -read "/Groups/$_Group" PrimaryGroupID 2>/dev/null | awk '{ print $2 }')"
            fi
            ;;
        *) _Gid="$_Group" ;;
    esac
    case "$_Gid" in
        ''|*[!0-9]*) w2u_die "--chown: Gruppe '$_Group' gibt es auf diesem Rechner nicht" ;;
    esac
    _ChownIds="$_Uid:$_Gid"
    return 0
}

# ---- Neue Dateien zuerst (--neu-zuerst TAGE) ---------------------------------
# Meist werden die juengsten Dateien wirklich gebraucht, der Rest ist Archiv.
# Vor der normalen parallelen Phase wird die Quelle EINMAL rekursiv gelistet,
# und alle regulaeren Dateien ab dem Stichtag laufen als eigene Chunkliste
# durch dieselben Worker. Das ist eine VORAB-LIEFERUNG ohne Beweiskraft: eigene
# Ergebnisdatei, keine Wirkung auf den Bericht. Vollstaendig wird es erst durch
# die normale Phase, den Sweep und den Verify, die Vorhandenes ueberspringen.

# ---- Selbstabschaltung der Windows-Quelle (Issue #24) -------------------------
# Die Windows-Seite schaltet sich nach N Tagen ohne Zugriff von aussen selbst ab
# (rsyncd-watch.cmd) und loescht sich. N steht als Marker "[w2u-idle=Nd]" im
# Modul-Kommentar - und damit NUR in der Modulliste "rsync rsync://host/", nie
# in einer --list-only-Ausgabe (gemessen, tests/test_rsyncd_conf.sh). Jede
# Abfrage der Modulliste ist selbst ein Zugriff und beginnt die Frist auf
# Windows neu; "letzter Kontakt + N Tage" ist deshalb das FRUEHESTE Datum
# (spaetere Zugriffe und Ausschaltzeit verschieben nur nach hinten).
# Reine Anzeige: kein Fehler hier darf Exit-Code, PASS oder Bericht aendern -
# am Berichtszeitpunkt kann die Quelle schon weg sein.

# stdin: Ausgabe von "rsync rsync://host/". stdout: N aus dem ersten Marker
# (1-9999, ohne fuehrende Null), sonst nichts. Kein awk-Intervall {n,m}: das
# kann nicht jedes awk. Kein vorzeitiges exit: der Schreiber vor der Pipe
# bekaeme SIGPIPE (pipefail).
w2u_parse_idle() {
    awk '
        _Done { next }
        {
            sub(/\r$/, "")
            if (match($0, /\[w2u-idle=[1-9][0-9]?[0-9]?[0-9]?d\]/)) {
                print substr($0, RSTART + 10, RLENGTH - 12)
                _Done = 1
            }
        }'
}

# TT.MM.JJJJ fuer <epoch> + <tage> Tage, sonst nichts. GNU date (-d @s) oder
# BSD (-r s), wie w2u_cutoff_date.
w2u_close_date() {
    local _Seen="${1:-}" _Days="${2:-}" _Secs
    case "$_Seen" in
        ''|*[!0-9]*) return 0 ;;
    esac
    case "$_Days" in
        ''|*[!0-9]*) return 0 ;;
    esac
    _Secs=$(( _Seen + _Days * 86400 ))
    date -d "@$_Secs" +%d.%m.%Y 2>/dev/null || date -r "$_Secs" +%d.%m.%Y 2>/dev/null || true
    return 0
}

# Fragt die Modulliste des Quellhosts ab und haelt Frist und Zeitpunkt fest
# (_SrcIdleDays, _SrcSeen, Statusschluessel src_idle_days/src_seen). Scheitert
# die Abfrage, bleibt alles, wie es war. Immer rc 0.
w2u_src_idle_probe() {
    local _Host _Out="" _Days="" _Now=""
    _Host="${_SrcRoot#rsync://}"
    _Host="${_Host%%/*}"
    if [ -z "$_Host" ] || [ -z "$_RsyncBin" ]; then
        return 0
    fi
    _Out="$("$_RsyncBin" ${_XProto:+"$_XProto"} --contimeout=15 --timeout=30 "rsync://$_Host/" 2>/dev/null)" || return 0
    _Days="$(printf '%s\n' "$_Out" | w2u_parse_idle)" || _Days=""
    _Now="$(date +%s 2>/dev/null)" || _Now=""
    case "$_Now" in
        ''|*[!0-9]*) return 0 ;;
    esac
    _SrcIdleDays="$_Days"
    _SrcSeen="$_Now"
    w2u_status "src_idle_days=$_Days" "src_seen=$_Now" || true
    return 0
}

# Stichtag JJJJ/MM/TT, heute minus <tage>. GNU date (-d @s) oder BSD (-r s).
w2u_cutoff_date() {
    local _Secs
    _Secs=$(( $(date +%s) - $1 * 86400 ))
    date -d "@$_Secs" +%Y/%m/%d 2>/dev/null || date -r "$_Secs" +%Y/%m/%d
}

# stdin: Zeilen aus "rsync -r --list-only". stdout: Namen regulaerer Dateien
# mit Datum >= <stichtag>. Format je Zeile: Rechte, Groesse (mit Tausender-
# trennern), Datum JJJJ/MM/TT, Uhrzeit, Name - der Name ist der REST der Zeile
# und darf Leerzeichen enthalten. Der Datumsvergleich ist ein Stringvergleich:
# JJJJ/MM/TT sortiert lexikalisch wie zeitlich.
# Optional GROESSENDATEI (Issue #18): zu JEDER ausgegebenen Zeile dort die
# Groesse in Bytes, gleiche Reihenfolge - derselbe Filter, keine zweite Kopie
# der Bedingung. Die Datei legt der Aufrufer an (sie bleibt bei 0 Treffern leer).
w2u_parse_newfiles() {
    awk -v _Cut="$1" -v _SzF="${2:-}" '
        substr($1, 1, 1) != "-" { next }
        $3 < _Cut { next }
        {
            _L = $0
            sub(/^[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ /, "", _L)
            if (_L != "") {
                print _L
                if (_SzF != "") {
                    _V = $2
                    gsub(/[^0-9]/, "", _V)
                    printf "%.0f\n", _V + 0 > _SzF
                }
            }
        }
    '
}

# w2u_chunk_sizes LISTE GROESSEN AUSGABE (Issue #18): Bytetabelle der
# neu-zuerst-Chunks. w2u_chunk zerlegt per "split -l" in zusammenhaengende
# Scheiben in Listenreihenfolge - fuer jede Chunkdatei also: Zeilen zaehlen (n),
# die naechsten n Groessen summieren, "chunkname<TAB>summe" schreiben. stdout:
# die Gesamtsumme. Passt die Zeilenzahl nicht zur Zahl der Groessen: AUSGABE
# geloescht, rc 1 (der Herzschlag nimmt dann die Chunk-Restzeit). Kein
# Assoziativ-Array ueber alle Namen: bei Millionen Dateien waere das RAM.
w2u_chunk_sizes() {
    local _List="$1" _Sizes="$2" _Out="$3" _Sum _Rc=0
    rm -f "$_Out" "$_Out.tmp"
    _Sum="$(awk -v _SzF="$_Sizes" -v _OutF="$_Out.tmp" '
        $0 == "" { next }
        {
            f = $0
            s = 0
            while ((getline _L < f) > 0) {
                if ((getline _Z < _SzF) <= 0) { bad = 1; exit }
                s += _Z
            }
            close(f)
            b = f
            sub(/^.*\//, "", b)
            printf "%s\t%.0f\n", b, s > _OutF
            tot += s
        }
        END {
            if (bad) exit 1
            if ((getline _Z < _SzF) > 0) exit 1
            close(_OutF)
            printf "%.0f\n", tot
        }
    ' "$_List")" || _Rc=$?
    if [ "$_Rc" -ne 0 ] || [ ! -s "$_Out.tmp" ]; then
        rm -f "$_Out" "$_Out.tmp"
        return 1
    fi
    mv -f "$_Out.tmp" "$_Out" || return 1
    printf '%s\n' "$_Sum"
    return 0
}

w2u_newfirst() {
    local _Cut _Rc=0 _Cnt _SaveRes="$_ResultFile" _Jobs=4 _Args _Bytes
    _Cut="$(w2u_cutoff_date "$_NewDays")"
    # bytes_total bei JEDEM Phasenwechsel neu setzen (Issue #18), sonst sickert
    # ein alter Wert in die naechste Phase.
    w2u_status "phase=neu-zuerst" "bytes_total=" "bytes_open=" "eta=" "eta_basis=" "rate_kbs="
    rm -f "$_TmpDir/newchunks.bytes"
    w2u_log "neue Dateien zuerst: alles ab $_Cut (letzte $_NewDays Tage) - liste die Quelle"
    _Args=( -r --list-only "--timeout=$_RsyncTimeout" )
    [ -n "$_XProto" ] && _Args=( "${_Args[@]}" "$_XProto" )
    [ -n "$_ExcludeFrom" ] && _Args=( "${_Args[@]}" "--exclude-from=$_ExcludeFrom" )
    "$_RsyncBin" "${_Args[@]}" "$_SrcUrl/" > "$_TmpDir/newfirst.listing" 2> "$_LogDir/newfirst-listing.log" || _Rc=$?
    if [ "$_Rc" -ne 0 ] && [ "$_Rc" -ne 23 ] && [ "$_Rc" -ne 24 ]; then
        w2u_warn "neue Dateien zuerst: Listing der Quelle scheiterte (rc $_Rc) - Vorlauf entfaellt, die normale Phase holt alles"
        return 0
    fi
    : > "$_TmpDir/newfirst.sizes"
    w2u_parse_newfiles "$_Cut" "$_TmpDir/newfirst.sizes" < "$_TmpDir/newfirst.listing" > "$_TmpDir/newfirst.work"
    _Cnt="$(grep -c . "$_TmpDir/newfirst.work" || true)"
    w2u_status "new_total=${_Cnt:-0}"
    if [ "${_Cnt:-0}" -eq 0 ]; then
        w2u_log "neue Dateien zuerst: keine Datei ab $_Cut"
        return 0
    fi
    if [ -n "$_SrcPrefix" ]; then
        awk -v _P="$_SrcPrefix/" 'length($0) > 0 { print _P $0 }' "$_TmpDir/newfirst.work" > "$_TmpDir/newfirst.par"
    else
        cp "$_TmpDir/newfirst.work" "$_TmpDir/newfirst.par"
    fi
    mkdir -p "$_TmpDir/newchunks"
    w2u_chunk "$_TmpDir/newfirst.par" "$_TmpDir/newchunks" "$_PMax" "$_TmpDir/newchunks.list"
    # Bytes je Chunk fuer die Restzeit; ohne sie gilt die Chunk-Restzeit.
    _Bytes="$(w2u_chunk_sizes "$_TmpDir/newchunks.list" "$_TmpDir/newfirst.sizes" "$_TmpDir/newchunks.bytes")" || _Bytes=""
    if [ -z "$_Bytes" ]; then
        w2u_warn "neue Dateien zuerst: Groessen passen nicht zu den Chunks - Restzeit nur grob nach Chunks"
    fi
    w2u_status "new_chunks=$(grep -c . "$_TmpDir/newchunks.list" || true)" "new_done=0" "bytes_total=$_Bytes"
    if [ "$_JobCnt" -gt 0 ]; then
        _Jobs="$_JobCnt"
    fi
    w2u_log "neue Dateien zuerst: $_Cnt Datei(en), Parallelitaet $_Jobs"
    _ResultFile="$_TmpDir/results.newfirst"
    : > "$_ResultFile"
    w2u_run_list "$_TmpDir/newchunks.list" "$_Jobs"
    _ResultFile="$_SaveRes"
    w2u_log "neue Dateien zuerst: Vorlauf fertig (ohne Beweiskraft - die normale Phase prueft alles)"
    return 0
}

# Abschluss-chown nach PASS. -h: Symlinks im Baum SELBST umstellen, nie ihr
# Ziel (Review-Fund: GNU "chown -R -H" folgt jedem Link im Baum - ein
# haengender Link aus dem rsync-Daemon liess den chown scheitern, ein Link
# nach /etc haette root dort den Besitzer aendern lassen). _DstRoot ist nach
# w2u_stage_out ein echter Ordner, ein -H fuer die Wurzel braucht es nicht.
w2u_final_chown() {
    chown -R -h "$_ChownIds" "$_DstRoot"
}

# Haengt die Zusatz-Argumente an _Args an, die JEDE uebertragende rsync-Instanz
# bekommt (Worker und Sweep; NICHT der Verify-Lauf mit -n, der nichts aendert).
# Eine Stelle statt zwei, damit Worker und Sweep nie auseinanderlaufen.
w2u_xfer_args() {
    [ -n "$_XChmod" ] && _Args=( "${_Args[@]}" "$_XChmod" )
    [ -n "$_XProto" ] && _Args=( "${_Args[@]}" "$_XProto" )
    [ -n "$_XChown" ] && _Args=( "${_Args[@]}" "$_XChown" )
    return 0
}

# Loest einen Pfad zu einem absoluten Pfad OHNE "." und ".." auf, und ohne ihn
# anzulegen. Ergebnis in $_AbsPath, leer wenn nicht aufloesbar.
#
# Warum nicht einfach "cd $_LogDir && pwd -P": das setzt voraus, dass das
# Verzeichnis schon da ist - und genau das Anlegen ist es, was hier erst NACH
# der Pruefung passieren darf (sonst legt ein abgelehntes --log-dir im
# Trockenlauf noch Verzeichnisse an). Rueckgabe ueber eine Variable, aus
# demselben Grund wie bei w2u_take_arg.
#
# REVIEW-FUND, in beide Richtungen reproduziert: den noch nicht existierenden
# Rest einfach LEXIKALISCH anzuhaengen, geht falsch, sobald darin ".." steht.
# "<ziel>/foo/../Archiv/logs" saehe fuer den Vergleich nach "ausserhalb" aus,
# waehrend "mkdir -p" es anschliessend INNERHALB des verglichenen Baums anlegt -
# der Lauf uebertraegt Stunden und faellt am Ende am Dateizahl-Vergleich auf
# FAIL (Logdateien im verglichenen Baum). Umgekehrt wuerde "<ziel>/Archiv/x/../../aussen" grundlos
# abgelehnt, obwohl es kanonisch draussen liegt. Und ".." ist kein Sonderfall
# fuer Bastler: "--log-dir ../logs" ist der normale Aufruf aus einem
# Arbeitsverzeichnis heraus.
#
# Deshalb wird Segment fuer Segment gelaufen: "." faellt weg, ".." nimmt ein
# Segment zurueck (bis hoechstens zur Wurzel), alles andere wird angehaengt -
# und SOBALD der Zwischenstand wirklich existiert, uebernimmt "cd/pwd -P" die
# Aufloesung. Damit loest das Betriebssystem alles, was es aufloesen kann
# (Symlinks eingeschlossen, genau wie beim spaeteren mkdir), und nur der
# wirklich noch nicht existierende Rest wird rein rechnerisch behandelt.
# Zerlegt wird per Parameter-Expansion statt per IFS-Wortzerlegung: die
# braeuchte "set -f" gegen Glob-Zeichen im Pfad, und eine Funktion darf die
# Shell-Optionen ihres Aufrufers nicht anfassen.
w2u_abs_path() {
    local _P="$1" _Rest _Seg _Cur
    _AbsPath=""
    [ -n "$_P" ] || return 0
    case "$_P" in
        /*) : ;;
        *)  _P="$PWD/$_P" ;;
    esac
    _Cur="/"
    _Rest="${_P#/}"
    while [ -n "$_Rest" ]; do
        _Seg="${_Rest%%/*}"
        case "$_Rest" in
            */*) _Rest="${_Rest#*/}" ;;
            *)   _Rest="" ;;
        esac
        case "$_Seg" in
            ''|.)
                continue
                ;;
            ..)
                _Cur="${_Cur%/*}"
                [ -n "$_Cur" ] || _Cur="/"
                ;;
            *)
                if [ "$_Cur" = "/" ]; then
                    _Cur="/$_Seg"
                else
                    _Cur="$_Cur/$_Seg"
                fi
                ;;
        esac
        if [ -d "$_Cur" ]; then
            _Cur="$(cd "$_Cur" 2>/dev/null && pwd -P)" || _Cur=""
            if [ -z "$_Cur" ]; then
                return 0
            fi
        fi
    done
    _AbsPath="$_Cur"
    return 0
}

# Preflight (Spec 5.2). Alles, was den Lauf strukturell unmoeglich macht, wird
# HIER laut - nicht nach der ersten Stunde Uebertragung.
# ---- Zwischenordner (Issue #7) ---------------------------------------------
# Herleitung bei _Stage im Kopf. Fuenf Funktionen, in der Reihenfolge des
# Ablaufs: Sperre und Aufraeumen im Preflight, Hinein und Heraus um die
# parallele Phase, Wegraeumen leerer Reste.
#
# Leitlinie fuer alle fuenf: NIE zusammenfuehren, NIE loeschen, was Inhalt hat.
# Im Zweifel abbrechen und beide Pfade nennen - ein Abbruch kostet einen
# Handgriff, ein falsch zusammengefuehrter Bestand kostet Daten, und das faellt
# erst auf, wenn die Quelle schon verschrottet ist.

# Geraetenummer eines Pfads, oder LEER, wenn sie sich nicht ermitteln laesst.
# GNU: "stat -c %d", BSD: "stat -f %d" - in DIESER Reihenfolge, weil GNU-stat
# "-f" als "Dateisystem-Status" versteht und dann etwas ganz anderes liefert.
w2u_dev_of() {
    local _Dev=""
    _Dev="$(stat -c %d "$1" 2>/dev/null)" || _Dev=""
    case "$_Dev" in
        ''|*[!0-9]*)
            _Dev="$(stat -f %d "$1" 2>/dev/null)" || _Dev=""
            ;;
    esac
    case "$_Dev" in
        ''|*[!0-9]*) _Dev="" ;;
    esac
    printf '%s\n' "$_Dev"
    return 0
}

# Sperre gegen zwei Laeufe auf dasselbe Ziel: zwei Laeufe wuerden sich den
# Bestand gegenseitig in den Zwischenordner und wieder heraus schieben.
# "mkdir" ist die einzige atomare Pruefe-und-setze-Operation, die bash 3.2 auf
# BSD und GNU gleich hat (flock gibt es auf macOS nicht).
# Eine Sperre, deren Prozess nicht mehr lebt, wird UEBERNOMMEN: sonst blockierte
# genau der Absturz (kill -9, Strom), nach dem fortgesetzt werden soll.
#
# Tot ist ein Lauf aber erst, wenn auch seine WORKER tot sind (Review-Fund):
# kill -9 trifft nur den Hauptprozess, xargs und rsync laufen als Waisen weiter
# und schreiben in den Zwischenordner. Wer dann den Bestand zurueckbenennt,
# bekommt zwei halbe Bestaende. Erkannt werden die Waisen am TMP-Verzeichnis
# des toten Laufs, das in der Sperre steht: jeder Worker traegt es im argv
# (--files-from=<tmp>/chunks/..., die bash-Huelle um w2u_run_chunk ebenso).
# Der Pfad stammt aus mktemp und ist damit eindeutig - ein fremder Lauf auf ein
# anderes Ziel mit gleichem Ordnernamen loest das nicht aus.
w2u_stage_lock() {
    local _Pid="" _OldTmp="" _Orph=""
    [ "$_Stage" -eq 1 ] || return 0
    if ! mkdir "$_StageLock" 2>/dev/null; then
        [ -d "$_StageLock" ] || w2u_die "Sperre nicht anlegbar: $_StageLock"
        _Pid="$(cat "$_StageLock/pid" 2>/dev/null)" || _Pid=""
        case "$_Pid" in
            ''|*[!0-9]*) _Pid="" ;;
        esac
        if [ -n "$_Pid" ] && [ "$_Pid" != "$$" ] && kill -0 "$_Pid" 2>/dev/null \
            && ps -ww -o args= -p "$_Pid" 2>/dev/null | grep -q 'pull'; then
            # Lebt die PID UND ist sie ein pull.sh, laeuft wirklich ein anderer
            # Lauf. Nach einem Reboot gehoert eine alte PID oft einem ganz
            # anderen Prozess (Boot-PIDs sind klein und wiederholen sich) -
            # dann ist die Sperre verwaist (Review-Fund).
            w2u_die "Ein anderer Lauf (PID $_Pid) arbeitet schon auf $_DstRoot (Sperre $_StageLock). Dessen Ende abwarten - zwei Laeufe auf dasselbe Ziel schoeben sich den Bestand gegenseitig weg. Laeuft sicher kein pull.sh mehr (PID wiederverwendet): 'rm -r $_StageLock' und neu starten."
        fi
        _OldTmp="$(cat "$_StageLock/tmp" 2>/dev/null)" || _OldTmp=""
        if [ -n "$_OldTmp" ]; then
            # Muster per Umgebung statt per Argument: sonst stuende es im argv
            # von awk und awk faende sich selbst.
            _Orph="$(ps -ww -A -o pid= -o args= 2>/dev/null \
                | W2U_PAT="$_OldTmp" awk 'index($0, ENVIRON["W2U_PAT"]) > 0 { printf "%s ", $1 }')" || _Orph=""
            if [ -n "$_Orph" ]; then
                w2u_die "Der abgebrochene Lauf (PID ${_Pid:-unbekannt}) hat noch Worker, die in den Zwischenordner schreiben: PID ${_Orph% }. Erst beenden ('kill ${_Orph% }'), dann denselben Aufruf wiederholen. Bis dahin wird nichts angefasst."
            fi
        fi
        w2u_warn "uebernehme verwaiste Sperre $_StageLock (Prozess ${_Pid:-unbekannt} laeuft nicht mehr, keine Worker uebrig)"
    fi
    printf '%s\n' "$$" > "$_StageLock/pid" || w2u_die "Sperre nicht beschreibbar: $_StageLock/pid"
    printf '%s\n' "$_TmpDir" > "$_StageLock/tmp" || w2u_die "Sperre nicht beschreibbar: $_StageLock/tmp"
    _StageLockOwned=1
}

# #16: --verify-only ist ein Lesepfad und nimmt die Sperre bewusst nicht. Laeuft
# gerade ein Auftrag (Sperre eines lebenden pull.sh) oder zeigt <ziel>/NAME auf
# den Zwischenordner, wuerde er einen halben Bestand zaehlen und (frueher)
# dessen Rechte aendern. Fail-closed: ist der Zustand nicht sicher bestimmbar
# (fremder Link, Sperre ohne lesbare PID), bricht er ab. Rein lesend, laeuft
# vor jedem Netzzugriff und vor w2u_fix_perms.
w2u_verify_phase_guard() {
    local _Pid=""
    [ "$_VerifyOnly" -eq 1 ] || return 0
    [ "$_Stage" -eq 1 ] || return 0
    if [ -d "$_StageLock" ]; then
        _Pid="$(cat "$_StageLock/pid" 2>/dev/null)" || _Pid=""
        case "$_Pid" in
            ''|*[!0-9]*)
                w2u_die "--verify-only: Sperre $_StageLock ohne lesbare PID - ob ein Auftrag laeuft, ist nicht sicher bestimmbar. Es wird nichts geprueft und nichts geaendert. Ist sicher kein pull.sh mehr aktiv: 'rm -r $_StageLock' und neu pruefen." ;;
        esac
        if kill -0 "$_Pid" 2>/dev/null && ps -ww -o args= -p "$_Pid" 2>/dev/null | grep -q 'pull'; then
            w2u_die "--verify-only: Auftrag laeuft noch (PID $_Pid, Sperre $_StageLock) - erst nach dessen Ende pruefen. Es wurde nichts geaendert."
        fi
    fi
    if [ -L "$_DstRoot" ]; then
        if w2u_is_own_link; then
            w2u_die "--verify-only: Auftrag laeuft noch - $_DstRoot zeigt auf den Zwischenordner $_StageLink. Erst nach dessen Ende pruefen (ist der Lauf abgestuerzt: denselben Aufruf ohne --verify-only wiederholen). Es wurde nichts geaendert."
        fi
        w2u_die "--verify-only: $_DstRoot ist ein Symlink nach '$(readlink "$_DstRoot" 2>/dev/null)', nicht der Link dieses Werkzeugs - der Zustand ist nicht sicher bestimmbar. Es wird nichts geprueft und nichts geaendert."
    fi
}

# Entfernt die leere Kette vom Elternordner des Blatts bis einschliesslich
# _StageDir. rmdir loescht nur Leeres - was Inhalt hat, bleibt mit Warnung.
w2u_stage_prune() {
    local _Dir
    _Dir="${_StageLeaf%/*}"
    while :; do
        rmdir "$_Dir" 2>/dev/null || break
        [ "$_Dir" = "$_StageDir" ] && break
        _Dir="${_Dir%/*}"
    done
    if [ -e "$_StageDir" ]; then
        w2u_warn "Zwischenordner ist nicht leer und bleibt liegen: $_StageDir"
    fi
    return 0
}

# Ein abgebrochener Lauf (Ctrl-C, kill -9, Strom) hinterlaesst den Bestand im
# Zwischenordner. Zurueckgeholt wird nur, wenn das Ziel fehlt oder ein LEERES
# Verzeichnis ist (z.B. von "mkdir -p"). Haben beide Inhalt: Abbruch, nichts
# wird angefasst.
w2u_stage_recover() {
    [ "$_Stage" -eq 1 ] || return 0
    [ -e "$_StageLeaf" ] || return 0
    if [ "$_VerifyOnly" -eq 1 ] || [ "$_DryRun" -eq 1 ]; then
        w2u_warn "Im Zwischenordner liegt ein Bestand aus einem abgebrochenen Lauf: $_StageLeaf. Dieser Lauf veraendert nichts; ein normaler Lauf mit demselben Aufruf holt ihn nach $_DstRoot zurueck."
        return 0
    fi
    # Der eigene Link aus der parallelen Phase (w2u_stage_in) zaehlt als "fehlt":
    # er zeigt genau auf das Blatt, das gleich zurueckbenannt wird. Jeder andere
    # Symlink bleibt unangetastet und faellt unten in "beide haben Inhalt".
    if w2u_is_own_link; then
        rm -f "$_DstRoot" || w2u_die "eigenen Link $_DstRoot nicht entfernbar - der Bestand bleibt im Zwischenordner $_StageLeaf"
    fi
    if [ -d "$_DstRoot" ] && [ ! -L "$_DstRoot" ] && [ -z "$(ls -A "$_DstRoot" 2>/dev/null)" ]; then
        rmdir "$_DstRoot" || w2u_die "leeres Ziel $_DstRoot liess sich nicht entfernen - der Bestand bleibt im Zwischenordner $_StageLeaf"
    fi
    if [ -e "$_DstRoot" ] || [ -L "$_DstRoot" ]; then
        w2u_die_setup "Zwischenordner $_StageLeaf UND Ziel $_DstRoot haben beide Inhalt. Es wird NICHTS zusammengefuehrt oder geloescht. Beide ansehen, von Hand zu einem Bestand machen (der Zwischenordner stammt aus einem abgebrochenen Lauf), den Zwischenordner $_StageDir entfernen und denselben Aufruf wiederholen."
    fi
    mv "$_StageLeaf" "$_DstRoot" || w2u_die "Zwischenordner $_StageLeaf liess sich nicht nach $_DstRoot zurueckbenennen - nichts weiter veraendert"
    w2u_log "Zwischenordner aus einem abgebrochenen Lauf zurueckgeholt: $_StageLeaf -> $_DstRoot"
    w2u_stage_prune
}

# #10 M2: Liegt im Zwischenordner noch etwas, nachdem der eigene Bestand
# zurueckgeholt ist, stammt es von einem Lauf mit ANDEREM Quellpfad (unter
# Windows z.B. andere Schreibweise desselben Ordners). Frueher: alles neu
# uebertragen, der alte Teilbestand blieb mit einer Warnung liegen. Jetzt:
# Abbruch, nichts angefasst - zusammenfuehren kann nur ein Mensch.
w2u_stage_foreign() {
    local _Dir _List
    [ "$_Stage" -eq 1 ] || return 0
    [ -e "$_StageDir" ] || return 0
    # Pruef- und Trockenlauf veraendern nichts, auch keine leeren Ordner.
    if [ "$_VerifyOnly" -eq 1 ] || [ "$_DryRun" -eq 1 ]; then
        return 0
    fi
    # Die eigene leere Kette (z.B. nach einem Absturz direkt nach "mkdir -p")
    # zaehlt nicht.
    _Dir="${_StageLeaf}"
    while [ "$_Dir" != "$_StageDir" ] && [ -n "$_Dir" ]; do
        rmdir "$_Dir" 2>/dev/null || true
        _Dir="${_Dir%/*}"
    done
    rmdir "$_StageDir" 2>/dev/null || true
    [ -e "$_StageDir" ] || return 0
    _List="$(cd "$_StageDir" 2>/dev/null && find . -mindepth 1 -type d 2>/dev/null \
        | awk '{ sub(/^\.\//, ""); print }' | sort | tail -n 3 | tr '\n' ' ')"
    w2u_die_setup "Im Zwischenordner $_StageDir liegt ein Bestand eines Laufs mit ANDEREM Quellpfad: ${_List% }. Er gehoert nicht zu '$_SrcPrefix' und wird nicht angefasst. Gehoert er zu diesem Ziel (andere Schreibweise desselben Windows-Ordners): von Hand nach $_DstRoot verschieben, dann $_StageDir entfernen und denselben Aufruf wiederholen. Sonst nur $_StageDir entfernen."
}

# #10 M4: Laesst sich der Zwischenordner sicher nicht einrichten (Ziel ist ein
# Symlink oder liegt auf einer anderen Platte), steht der Rueckfall auf einen
# Strom schon jetzt fest. Mit --no-verify oder --exclude-from lehnt
# w2u_einstroemig ihn ab - also hier, vor Zerlegung und "mkdir -p", statt
# danach mit einem leeren <ziel>/NAME als Rest.
w2u_stage_precheck() {
    local _Why=""
    [ "$_Stage" -eq 1 ] || return 0
    [ "$_VerifyOnly" -eq 0 ] && [ "$_DryRun" -eq 0 ] || return 0
    [ "$_DoVerify" -eq 0 ] || [ -n "$_ExcludeFrom" ] || return 0
    if [ -L "$_DstRoot" ]; then
        _Why="$_DstRoot ist ein Symlink"
    elif [ -e "$_DstRoot" ] && [ "$(w2u_dev_of "$_DstRoot")" != "$(w2u_dev_of "$_DstDir/.")" ]; then
        _Why="$_DstRoot liegt auf einer anderen Platte als $_DstDir"
    fi
    [ -n "$_Why" ] || return 0
    w2u_einstroemig "der Zwischenordner fuer die parallele Phase ginge nicht: $_Why" \
        "Das Ziel auf dieselbe Platte legen wie das Zielverzeichnis, oder das Ziel auf dem ganzen modul-relativen Pfad enden lassen: 'pull.sh $_SrcRoot/$_SrcPrefix <ziel>/${_SrcPrefix%/*}'."
}

# Vor der parallelen Phase: <ziel>/NAME in den Zwischenordner umbenennen.
# rc 1 heisst: es geht nicht, nichts wurde veraendert - der Aufrufer schaltet
# laut auf einstroemig um. Nur bei GLEICHEM Geraet: "mv" ueber Geraetegrenzen
# KOPIERT still (und loescht danach), aus einer Sekunde wuerden Stunden, und ein
# Abbruch mittendrin hinterliesse zwei halbe Bestaende.
w2u_stage_in() {
    local _DevDst _DevDir
    # Ein Symlink wuerde als LINK verschoben, rsync legte an seiner Stelle ein
    # echtes Verzeichnis an: Daten auf der falschen Platte, Link zerstoert.
    if [ -L "$_DstRoot" ]; then
        w2u_warn "$_DstRoot ist ein Symlink - der wird nicht umbenannt"
        return 1
    fi
    [ ! -e "$_StageLeaf" ] || w2u_die "Zwischenordner existiert schon: $_StageLeaf (haette das Aufraeumen im Preflight erledigen muessen)"
    _DevDst="$(w2u_dev_of "$_DstRoot")"
    _DevDir="$(w2u_dev_of "$_DstDir/.")"     # "/." folgt einem Symlink-<ziel>
    if [ -z "$_DevDst" ] || [ "$_DevDst" != "$_DevDir" ]; then
        w2u_warn "$_DstRoot liegt nicht nachweisbar auf derselben Platte wie $_DstDir (Geraet '${_DevDst:-?}' gegen '${_DevDir:-?}') - umbenennen ginge nur als Kopie"
        return 1
    fi
    if ! mkdir -p "${_StageLeaf%/*}"; then
        w2u_warn "Zwischenordner nicht anlegbar: ${_StageLeaf%/*}"
        w2u_stage_prune
        return 1
    fi
    if ! mv "$_DstRoot" "$_StageLeaf"; then
        w2u_warn "$_DstRoot liess sich nicht nach $_StageLeaf umbenennen"
        w2u_stage_prune
        return 1
    fi
    _WorkRoot="$_StageLeaf"
    w2u_log "Zwischenordner fuer die parallele Phase: $_DstRoot -> $_StageLeaf"
    # Die Phase dauert im Ernstfall Tage: so lange zeigt <ziel>/NAME per Link
    # auf das Blatt, die Dateien sind am gewohnten Ort nutzbar. Relativ, damit
    # er auch stimmt, wenn das Ziel anders eingehaengt wird. Kein Worker und
    # kein Sweep schreibt je durch ihn (Worker -> _ParDst, Sweep erst nach
    # w2u_stage_out). Scheitert er, ist das nur ein Komfortverlust.
    if ln -s "$_StageLink" "$_DstRoot" 2>/dev/null; then
        w2u_log "waehrend der Phase: $_DstRoot -> $_StageLink (Symlink)"
        # #15: Dateien, die jemand durch den Link anlegt, haben kein Gegenstueck
        # in der Quelle - der Dateizahl-Vergleich meldet dann dauerhaft FAIL.
        w2u_warn "Waehrend der parallelen Phase nichts im Ziel aendern (Link nur zum Lesen nutzen): zusaetzliche Dateien lassen den Bericht auf FAIL fallen."
    else
        w2u_warn "Symlink $_DstRoot -> $_StageLink nicht anlegbar - die Dateien liegen bis zum Ende der Phase nur im Zwischenordner"
    fi
    return 0
}

# Ist <ziel>/NAME genau der Link, den w2u_stage_in anlegt?
w2u_is_own_link() {
    [ -n "$_StageLink" ] || return 1
    [ -L "$_DstRoot" ] || return 1
    [ "$(readlink "$_DstRoot" 2>/dev/null)" = "$_StageLink" ]
}

# Nach der parallelen Phase: zurueck nach <ziel>/NAME. Existiert das Ziel
# inzwischen wieder (jemand anderes hat es angelegt), wird NICHT
# zusammengefuehrt - Abbruch, der Bestand bleibt im Zwischenordner, und der
# naechste Lauf meldet beide.
w2u_stage_out() {
    [ -n "$_WorkRoot" ] || return 0
    if w2u_is_own_link; then
        rm -f "$_DstRoot" || w2u_die "eigenen Link $_DstRoot nicht entfernbar - der Bestand bleibt in $_StageLeaf"
    fi
    if [ -e "$_DstRoot" ] || [ -L "$_DstRoot" ]; then
        w2u_die "$_DstRoot ist waehrend der parallelen Phase neu entstanden - der Bestand bleibt in $_StageLeaf, nichts wird zusammengefuehrt"
    fi
    mv "$_StageLeaf" "$_DstRoot" || w2u_die "Zwischenordner $_StageLeaf liess sich nicht nach $_DstRoot zurueckbenennen - derselbe Aufruf versucht es erneut"
    _WorkRoot=""
    w2u_log "Zwischenordner zurueck: $_StageLeaf -> $_DstRoot"
    w2u_stage_prune
}

# Setzt _PrefixHit auf das erste Ausschlussmuster (ohne inneren Schraegstrich,
# keine Einschlussregel, kein Kommentar), das auf einen Teil von PRAEFIX passt
# - als Shell-Glob, das deckt *, ? und [..] wie bei rsync ab. Sonst leer.
w2u_exclude_prefix_hit() {
    local _File="$1" _Prefix="$2" _Line _Pat _Comp _Rest
    _PrefixHit=""
    while IFS= read -r _Line || [ -n "$_Line" ]; do
        _Line="${_Line%$'\r'}"
        _Pat="$_Line"
        while :; do
            case "$_Pat" in
                " "*|"$(printf '\t')"*) _Pat="${_Pat#?}" ;;
                *) break ;;
            esac
        done
        case "$_Pat" in
            ''|'#'*|';'*|'+'*) continue ;;
            '- '*) _Pat="${_Pat#- }" ;;
            '-'*) _Pat="${_Pat#-}" ;;
        esac
        _Pat="${_Pat%/}"
        case "$_Pat" in
            ''|*/*) continue ;;
        esac
        _Rest="$_Prefix"
        while [ -n "$_Rest" ]; do
            _Comp="${_Rest%%/*}"
            # shellcheck disable=SC2254
            case "$_Comp" in
                $_Pat)
                    _PrefixHit="$_Pat"
                    return 0
                    ;;
            esac
            [ "$_Rest" = "${_Rest#*/}" ] && break
            _Rest="${_Rest#*/}"
        done
    done < "$_File"
    return 0
}

# --anlegen: legt das Zielverzeichnis samt fehlender Eltern an. Nur die NEU
# angelegten Ordner bekommen den --chown-Besitzer - vorhandene (z.B.
# /opt/data) bleiben, wie sie sind.
w2u_mkdir_chain() {
    local _Dir="$1" _New="" _D
    _D="$_Dir"
    while [ -n "$_D" ] && [ "$_D" != "/" ] && [ ! -d "$_D" ]; do
        _New="$_D
$_New"
        _D="$(dirname "$_D")"
    done
    mkdir -p "$_Dir" || w2u_die "Zielverzeichnis nicht anlegbar: $_Dir"
    w2u_log "Zielverzeichnis angelegt: $_Dir"
    if [ -n "$_ChownIds" ]; then
        printf '%s' "$_New" | while IFS= read -r _D; do
            [ -n "$_D" ] || continue
            chown "$_ChownIds" "$_D" || w2u_warn "chown $_ChownIds $_D fehlgeschlagen"
        done
    fi
    return 0
}

w2u_preflight() {
    local _Version _VersionAll _Nl _LogAbs _DstAbs _Rc=0 _Probe=""
    # _RsyncTimeout war der einzige Zahlen-Regler ohne die case-Pruefung, die
    # die anderen sechs haben. Er landet als "--timeout=$_RsyncTimeout" im argv
    # von w2u_run_chunk, w2u_sweep, w2u_verify UND w2u_count_remote - deshalb
    # steht die Pruefung EINMAL hier und nicht viermal dort. Gemessen (Task 7):
    # ein leerer Wert wird von GNU rsync 3 geschluckt (rc 0, aber kein Timeout
    # mehr - aus einem haengenden Daemon wird ein Haenger statt eines Retries),
    # von openrsync abgelehnt (rc 1, JEDER Chunk scheitert). Zwei verschiedene
    # Fehlerbilder aus einem Konfigurationsfehler, und beide zeigen auf rsync
    # statt auf die Ursache. Ganz vorne, damit es der erste Satz des Laufs ist.
    case "$_RsyncTimeout" in
        ''|*[!0-9]*) w2u_die "_RsyncTimeout ist keine nichtnegative Ganzzahl: '$_RsyncTimeout' - daraus wuerde '--timeout=$_RsyncTimeout' im argv jedes rsync-Aufrufs" ;;
    esac
    w2u_find_rsync
    # KEIN "| head -1" (nachgemessen, sonst stirbt hier JEDER Lauf): head
    # schliesst die Pipe nach der ersten Zeile, GNU rsync 3.5 schreibt aber
    # noch viele weitere und bekommt dafuer SIGPIPE. Unter dem "pipefail" aus
    # main() ist damit die ganze Zuweisung rc 141, unter errexit endet der Lauf
    # - vor der ersten Ausgabezeile, also voellig stumm. Dieselbe Falle ist in
    # tests/lib/daemon.sh dokumentiert; die Loesung ist dieselbe: einmal
    # vollstaendig einlesen, danach ohne Pipe schneiden.
    _Nl="
"
    _VersionAll="$("$_RsyncBin" --version 2>&1)" || _VersionAll=""
    _Version="${_VersionAll%%"$_Nl"*}"
    w2u_log "rsync: $_RsyncBin ($_Version)"
    w2u_rsync_extra
    w2u_log "Zusatz-Argumente: ${_RsyncExtra[*]}"
    case "$_Version" in
        *openrsync*) w2u_log "openrsync erkannt - kein --info=progress2, kein --iconv (beides unkritisch)" ;;
    esac

    if [ "$_MkDst" -eq 1 ] && [ ! -d "$_DstDir" ] && [ "$_VerifyOnly" -eq 0 ] && [ "$_DryRun" -eq 0 ]; then
        w2u_mkdir_chain "$_DstDir"
    fi
    [ -d "$_DstDir" ] || w2u_die "Zielverzeichnis existiert nicht: $_DstDir"
    w2u_verify_phase_guard
    # Schreibrecht nur verlangen, wo auch geschrieben wird: ein --verify-only
    # gegen ein schreibgeschuetzt gemountetes Archiv ist ein voellig
    # legitimer Anwendungsfall und darf nicht an dieser Pruefung sterben.
    if [ "$_VerifyOnly" -eq 0 ]; then
        [ -w "$_DstDir" ] || w2u_die "Zielverzeichnis nicht beschreibbar: $_DstDir"
    fi
    [ -z "$_ExcludeFrom" ] || [ -r "$_ExcludeFrom" ] || w2u_die "Ausschlussdatei nicht lesbar: $_ExcludeFrom"

    _Probe="$("$_RsyncBin" ${_XProto:+"$_XProto"} --list-only -d "$_SrcUrl/" 2>&1 >/dev/null)" \
        || w2u_die "Quelle nicht erreichbar: $_SrcUrl (laeuft START-RSYNC-SERVER.cmd? Port 873 offen?) - rsync sagte: $(printf '%s' "$_Probe" | tail -n 3 | tr '\n' ' ')"

    # Verankerte Ausschlussmuster werden ABGELEHNT, nicht
    # umgeschrieben.
    #
    # Ausschluesse gelten relativ zur WURZEL DES TRANSFERS. Die ist seit dem
    # Modulwurzel-Fix in der parallelen Phase $_ParSrc, in Sweep und Verify
    # dagegen $_SrcUrl - ein "/Bild" meint also zwei verschiedene Stellen,
    # sobald ein modul-relativer Praefix im Spiel ist. Nur der FUEHRENDE
    # Schraegstrich ist davon betroffen: er verankert an der Transferwurzel.
    # Muster ohne ihn ("*.tmp", "Bild/x") vergleicht rsync gegen das Ende des
    # Pfades und sind damit von der Wurzel unabhaengig.
    #
    # Warum ablehnen statt umschreiben: eine Umschreibung ("/X" -> "/praefix/X")
    # muesste die ganze Filtersyntax treffen (+/- Regeln, Negationen,
    # Verzeichnis-Schraegstriche). Trifft sie daneben, schliesst der Lauf MEHR
    # aus als gewollt - und das ist Datenverlust in einem Werkzeug, dessen
    # Quelle danach verschrottet wird, mit dem Fehlerbild "eine Datei fehlt".
    # Ein abgelehnter Lauf kostet eine Minute.
    #
    # Ohne Praefix (Quelle IST die Modulwurzel) sind verankerte Muster
    # eindeutig - beide Wurzeln sind dieselbe - und bleiben erlaubt. Ebenso im
    # Verify-Only-Lauf: dort laeuft keine parallele Phase, es gibt also nur
    # eine Wurzel.
    if [ -n "$_ExcludeFrom" ] && [ -n "$_SrcPrefix" ] \
       && [ "$_ParMode" = "parallel" ] && [ "$_VerifyOnly" -eq 0 ]; then
        _Rc=0
        # Kommentare (# oder ;), Leerzeilen und CRLF-Enden sind KEINE Muster -
        # eine Ausschlussdatei mit "# /Bild" darf keinen Lauf kosten. Die
        # beiden Kommentar-Zeilen unten koennen bei DIESER Pruefung nicht
        # zuschlagen (was mit "#" beginnt, beginnt nicht mit "/") - sie stehen
        # als Riegel fuer jeden, der die Erkennung spaeter lockert; eine
        # naivere Form ("steht irgendwo ein Schraegstrich?") laege sofort
        # falsch, und der zugehoerige Test faengt genau das ab.
        # Keine Intervall-Quantoren: BSD-awk kann sie nicht.
        awk '
            {
                sub(/\r$/, "")
                _L = $0
                sub(/^[ \t]+/, "", _L)
                if (_L == "") { next }
                if (_L ~ /^[#;]/) { next }
                sub(/^[-+][ \t]*/, "", _L)
                if (_L ~ /^\//) { _N++ }
            }
            END { exit (_N > 0 ? 0 : 1) }
        ' "$_ExcludeFrom" || _Rc=$?
        if [ "$_Rc" -eq 0 ] && [ "$_DryRun" -eq 1 ]; then
            # Eigene Regel, gleiche Begruendung wie bei den Flag-Kombinationen:
            # ein Trockenlauf uebertraegt nichts und faellt kein Urteil, also
            # warnt er, statt abzulehnen.
            w2u_warn "In $_ExcludeFrom stehen VERANKERTE Muster (mit fuehrendem Schraegstrich); ein echter Lauf mit dieser Quelle wuerde deshalb abgelehnt."
        elif [ "$_Rc" -eq 0 ]; then
            w2u_die_setup "In $_ExcludeFrom stehen VERANKERTE Muster (mit fuehrendem Schraegstrich), und die Quelle hat den modul-relativen Praefix '$_SrcPrefix'. Ein '/xyz' meint in der parallelen Phase (Wurzel $_ParSrc) etwas anderes als in Sweep und Verify (Wurzel $_SrcUrl) - ausgeschlossen wuerde je nach Phase Verschiedenes. Zwei Auswege: die Muster OHNE fuehrenden Schraegstrich schreiben (dann gelten sie ueberall gleich), oder gegen die Modulwurzel laufen ('pull.sh $_SrcRoot <ziel>'), wo der Anker eindeutig ist. Umgeschrieben wird hier bewusst nichts: ein daneben getroffenes Muster schliesst zu viel aus, und das faellt erst auf, wenn die Quelle schon verschrottet ist."
        elif [ "$_Rc" -ne 1 ]; then
            w2u_die "Ausschlussdatei $_ExcludeFrom nicht auswertbar (awk rc $_Rc)"
        fi
    fi

    # #10 M5: Ein UNverankertes Muster, das einem Teil des modul-relativen
    # Praefixes gleicht ("Albis" bei .../Albis/AlbisWin/BRIEFE), trifft in der
    # parallelen Phase (Pfade ab der Modulwurzel) die Elternordner und schliesst
    # in jedem Worker ALLES aus - in Sweep und Verify (Wurzel = Quelle) dagegen
    # nichts. Geprueft werden nur Muster ohne inneren Schraegstrich; die
    # vergleicht rsync mit jedem einzelnen Pfadteil.
    if [ -n "$_ExcludeFrom" ] && [ -n "$_SrcPrefix" ] \
       && [ "$_ParMode" = "parallel" ] && [ "$_VerifyOnly" -eq 0 ]; then
        w2u_exclude_prefix_hit "$_ExcludeFrom" "$_SrcPrefix"
        if [ -n "$_PrefixHit" ]; then
            if [ "$_DryRun" -eq 1 ]; then
                w2u_warn "Ausschlussmuster '$_PrefixHit' in $_ExcludeFrom trifft einen Teil des Quellpfads '$_SrcPrefix'; ein echter Lauf wuerde deshalb abgelehnt."
            else
                w2u_die_setup "Ausschlussmuster '$_PrefixHit' in $_ExcludeFrom trifft einen Teil des Quellpfads '$_SrcPrefix'. In der parallelen Phase schloesse es in jedem Worker ALLES aus (alle Chunks scheitern, FAIL). Muster genauer fassen (z.B. mit einem Teil darunter: 'Albis/Sonderordner'), oder gegen die Modulwurzel laufen."
            fi
        fi
    fi

    if [ "$_VerifyOnly" -eq 1 ]; then
        # Ohne Zielbaum gibt es nichts zu vergleichen. Der Lauf wuerde sonst
        # die volle Pruefzeit brauchen und am Ende "remote N / lokal 0" melden -
        # richtig, aber teuer erkauft.
        if [ ! -d "$_DstRoot" ] && [ "$_Stage" -eq 1 ] && [ -e "$_StageLeaf" ]; then
            # #10 M3: nach einem Absturz liegt der Bestand im Zwischenordner.
            w2u_die "--verify-only: $_DstRoot fehlt, der Bestand liegt im Zwischenordner $_StageLeaf (abgebrochener Lauf). Erst ein normaler Lauf mit demselben Aufruf holt ihn zurueck und setzt fort."
        fi
        [ -d "$_DstRoot" ] || w2u_die "--verify-only, aber am Ziel gibt es nichts zu pruefen: $_DstRoot existiert nicht"
    fi
    # ---- Logverzeichnis ---------------------------------------------------
    # $_LogDir darf NICHT unterhalb von $_DstRoot liegen.
    # Der Bericht vergleicht die Zahl regulaerer Dateien remote gegen lokal;
    # Logdateien im verglichenen Baum sind lokale Dateien ohne Gegenstueck auf
    # der Quelle, und JEDER vollstaendige Lauf fiele falsch auf FAIL. Die
    # Vorgabe ist deshalb ein eigenes Verzeichnis ausserhalb des verglichenen
    # Baums - und ausserhalb von $_TmpDir, damit die Logs den Lauf ueberleben
    # und die FAIL-Zeile des Berichts auf ein existierendes Verzeichnis zeigt.
    #
    # Reihenfolge (Review-Fund): GEPRUEFT WIRD, BEVOR ANGELEGT WIRD. Ein
    # "mkdir -p" auf ein abgelehntes --log-dir im Zielbaum legte als
    # Nebenwirkung auch $_DstRoot an - ausgerechnet im Trockenlauf, der nichts
    # anlegen darf, und beide Verzeichnisse blieben liegen (ein fremdes
    # Logverzeichnis raeumt w2u_cleanup zu Recht nie weg).
    if [ -z "$_LogDir" ]; then
        _LogDir="$(mktemp -d "${TMPDIR:-/tmp}/win2unix-logs.XXXXXXXX")" \
            || w2u_die "Logverzeichnis nicht anlegbar"
        _LogDirOwned=1
    fi
    # Auch ein selbst angegebenes Logverzeichnis muss draussen bleiben. Der
    # Ausschluss in w2u_count_local schuetzt nur den LAUFENDEN Lauf: ein
    # spaeterer Lauf mit anderem Logverzeichnis zaehlt diese Dateien mit und
    # faellt falsch auf FAIL. Verglichen werden AUFGELOESTE Pfade (sonst
    # entkaeme jede relative Schreibweise der Pruefung) - und aufgeloest wird
    # ohne anzulegen, siehe w2u_abs_path.
    w2u_abs_path "$_LogDir"; _LogAbs="$_AbsPath"
    w2u_abs_path "$_DstRoot"; _DstAbs="$_AbsPath"
    if [ -n "$_LogAbs" ] && [ -n "$_DstAbs" ]; then
        case "$_LogAbs/" in
            "$_DstAbs"/*)
                w2u_die "--log-dir liegt im Zielbaum ($_LogAbs unter $_DstAbs): die Logdateien wuerden als lokale Dateien mitgezaehlt, und ein spaeterer Lauf faellt dadurch falsch auf FAIL. Logverzeichnis ausserhalb des Ziels waehlen."
                ;;
        esac
    fi
    if [ "$_LogDirOwned" -eq 0 ]; then
        mkdir -p "$_LogDir" || w2u_die "Logverzeichnis nicht anlegbar: $_LogDir"
    fi
    # "mkdir -p" liefert 0 fuer ein bereits existierendes Verzeichnis, auch fuer
    # ein schreibgeschuetztes. Ohne diese Zeile stuerbe der Lauf erst spaeter an
    # einer fehlgeschlagenen Umleitung, und die Diagnose zeigte auf rsync statt
    # auf das Logverzeichnis.
    [ -w "$_LogDir" ] || w2u_die "Logverzeichnis nicht beschreibbar: $_LogDir"
    w2u_log "Logs: $_LogDir"

    # Sperre und Aufraeumen VOR dem Anlegen: das "mkdir -p" darunter legte
    # sonst ein leeres Ziel neben einen liegengebliebenen Zwischenordner.
    if [ "$_VerifyOnly" -eq 0 ] && [ "$_DryRun" -eq 0 ]; then
        w2u_stage_lock
    fi
    w2u_stage_recover
    w2u_stage_foreign
    w2u_stage_precheck

    # Angelegt wird nur, wenn wirklich uebertragen wird: ein Trockenlauf, der
    # Verzeichnisse anlegt, ist kein Trockenlauf.
    # Rechte aus einem Lauf vor dem --chmod-Fix reparieren (siehe
    # w2u_fix_perms) - vor jedem Transfer und vor jeder Zaehlung, auch im
    # --verify-only-Lauf: sonst bleibt "lokal ?" das Urteil.
    if [ "$_DryRun" -eq 0 ]; then
        w2u_fix_perms "$_DstRoot"
    fi

    if [ "$_VerifyOnly" -eq 0 ] && [ "$_DryRun" -eq 0 ]; then
        mkdir -p "$_DstRoot"
        if [ -n "$_ChownIds" ]; then
            # Gleich jetzt, nicht erst nach PASS: der Ordner soll waehrend des
            # wochenlangen Transfers schon dem Zielbenutzer gehoeren.
            chown "$_ChownIds" "$_DstRoot" || w2u_warn "chown $_ChownIds $_DstRoot fehlgeschlagen - wird nach PASS erneut versucht"
        fi
        # Geprueft wird, wo die Worker WIRKLICH schreiben - und das ist
        # $_DstRoot, nicht $_ParDst.
        #
        # Fund im Abschluss-Review: hier stand die Pruefung auf $_ParDst, also
        # auf einem VORFAHREN von $_DstRoot. Die Dateien landen aber unter
        # "_ParDst/<praefix>", und das IST _DstRoot - eben von "mkdir -p"
        # angelegt oder schon vorhanden. Schreibrecht auf den Vorfahren braucht
        # dafuer niemand: existiert die Praefix-Kette, traegt _DstRoot allein.
        # Der Preis der zu strengen Pruefung war kein Schoenheitsfehler: mit
        # --no-verify STIRBT w2u_einstroemig (keine bindende Beweisschicht),
        # ein Lauf, der parallel funktioniert haette, wurde also im Preflight
        # abgelehnt.
        #
        # Der Fall, in dem der Vorfahre wirklich zaehlt - eine noch FEHLENDE
        # Praefix-Ebene unter einem nicht beschreibbaren Vorfahren - kommt hier
        # nie an: dann waere schon das "mkdir -p" oben gescheitert und der Lauf
        # unter dem errexit aus main() dort beendet. Uebrig bleibt genau die
        # Frage, die zaehlt: darf in _DstRoot geschrieben werden?
        # ANNAHME: die Praefix-Verzeichnisse zwischen _ParDst und _DstRoot sind
        # durchquerbar (x-Recht). WAS SIE BRICHT: ein Vorfahre ohne x-Recht -
        # dann kommt aber auch das "mkdir -p" und der Sweep nicht durch, das
        # faellt also laut und nicht still aus.
        if [ "$_ParMode" = "parallel" ]; then
            if [ ! -d "$_DstRoot" ] || [ ! -w "$_DstRoot" ]; then
                w2u_einstroemig \
                    "das Zielverzeichnis '$_DstRoot', in das die Worker schreiben, ist nicht beschreibbar" \
                    "Der Zielpfad selbst stimmt bereits - es fehlen die Rechte: '$_DstRoot' beschreibbar machen."
            fi
        fi
    fi

}

# Fuehrt den Vergleichslauf aus und haelt sein Ergebnis fuer den Bericht fest.
#
# Der Ausgang darf NICHT mit "|| true" verworfen werden,
# sonst druckt w2u_report ein PASS, nachdem der Verify Befunde ausgegeben hat.
# Geprueft werden BEIDE Formen - der rc UND die Ausgabe. w2u_verify meldet
# Befunde ueber beides; wer nur eine Form prueft, verliert die andere, sobald
# jemand an w2u_verify schraubt. Genau dieses Produkt zweier je einzeln
# gepruefter Formen war die Fehlerklasse der Tasks 7 und 8.
w2u_verify_step() {
    local _Rc=0
    w2u_log "Verifikation (Vergleichslauf gegen die Quelle)"
    w2u_verify > "$_LogDir/verify.log" 2>&1 || _Rc=$?
    if [ "$_Rc" -ne 0 ] || [ -s "$_LogDir/verify.log" ]; then
        _VerifyState="befunde"
        w2u_warn "Verify meldet Abweichungen (rc $_Rc), erste Zeilen:"
        head -50 "$_LogDir/verify.log" >&2
    else
        _VerifyState="sauber"
        if [ "${_VerifyExcD:-0}" -gt 0 ] && [ "${_VerifyExcN:-0}" -eq 0 ]; then
            w2u_log "Verify: $_VerifyExcD Ordner mit Klemmdatum, per Quelldatum geprueft ($_LogDir/verify-ausnahmen.log)"
        elif [ "${_VerifyExcD:-0}" -gt 0 ]; then
            w2u_log "Verify: ${_VerifyExcN:-0} Datei(en) und $_VerifyExcD Ordner mit Klemmdatum, Dateien per Pruefsumme gleich, Ordner per Quelldatum ($_LogDir/verify-ausnahmen.log)"
        elif [ "${_VerifyExcN:-0}" -gt 0 ]; then
            w2u_log "Verify: $_VerifyExcN Datei(en) mit Klemmdatum, Inhalt per Pruefsumme gleich ($_LogDir/verify-ausnahmen.log)"
        fi
    fi
}

# Druckt den Abschlussbericht UND legt ihn als Datei ins Logverzeichnis.
#
# Warum als Datei (Fund im Abschluss-Review): der Bericht ging bisher nur aufs
# Terminal. Er ist aber das einzige Dokument, das die Vollstaendigkeit
# bezeugt - und auf ein PASS folgt das Verschrotten der Quelle. Wer danach
# nachsehen will, hat nur noch den Scrollback, und den hat er nicht.
#
# "| tee" und nicht "> datei; cat datei": der Bericht muss WAEHREND seines
# Entstehens auf dem Terminal erscheinen. Bricht w2u_report mitten drin ab,
# steht das Bisherige da - bei "erst Datei, dann cat" saehe der Anwender
# NICHTS, und ein Lauf ohne gedruckten Bericht ist genau der, den niemand
# bemerkt (siehe den Kopf von w2u_report).
#
# Unter dem "pipefail" aus main() traegt der rc der Pipeline auch einen
# Fehlschlag des tee. Das ist gewollt: ein Bericht, der nicht festgehalten
# werden konnte, ist kein PASS. Gedruckt wurde er trotzdem - tee schreibt nach
# stdout weiter, auch wenn die Datei scheitert.
w2u_report_step() {
    local _Rc=0 _Rep="" _Kb
    # du-Takt und Herzschlag beenden, BEVOR das Urteil geschrieben wird: der
    # Herzschlag liest und ersetzt die Statusdatei ebenfalls und koennte
    # result= ueberschreiben; der du-Takt mass sonst neben dem du unten.
    w2u_du_stop
    if [ -n "$_HbPid" ]; then
        kill "$_HbPid" 2>/dev/null || true
        wait "$_HbPid" 2>/dev/null || true
        _HbPid=""
    fi
    # Issue #24: Frist der Windows-Quelle direkt vor dem Bericht noch einmal
    # abfragen (HIER, nicht in w2u_report: der laeuft in der Pipe zu tee, also
    # in einer Subshell). Fehlschlag aendert nichts, der Wert vom Laufbeginn bleibt.
    w2u_src_idle_probe || true
    if [ -n "$_LogDir" ] && [ -d "$_LogDir" ] && [ -w "$_LogDir" ]; then
        _Rep="${_LogDir%/}/report.txt"
        w2u_report | tee "$_Rep" || _Rc=$?
    else
        # Kein Logverzeichnis (oder nicht beschreibbar): drucken geht vor
        # festhalten. Der Preflight hat die Beschreibbarkeit schon geprueft,
        # dieser Zweig ist der Riegel fuer alles, was danach noch passiert.
        w2u_report || _Rc=$?
    fi
    # Das Urteil fuer die TUI. Bewusst aus dem rc von w2u_report, nicht aus
    # dem Text: rc 0 ist dort PASS, alles andere FAIL.
    _Kb="$(w2u_dst_kb_app)"
    if [ "$_Rc" -eq 0 ]; then
        w2u_status "phase=done" "result=PASS" "report=$_Rep" "kb_dst=$_Kb"
    else
        w2u_status "phase=done" "result=FAIL" "report=$_Rep" "kb_dst=$_Kb"
    fi
    return "$_Rc"
}

# Aufraeumen am Ende JEDES Weges aus main() heraus - auch aus w2u_die, auch
# nach einem Signal.
#
# Das Arbeitsverzeichnis geht immer, es enthaelt nur Zwischenstaende. Das
# Logverzeichnis wird geloescht, wenn WIR es angelegt haben UND es LEER ist -
# und sonst nie. Ein per --log-dir angegebenes wird ohnehin nie angefasst, es
# koennte auf alles Moegliche zeigen.
#
# Fund im Abschluss-Review: hier wurde das eigene Logverzeichnis auch nach
# einem ERFOLGREICHEN Lauf geloescht, samt verify.log, sweep.log und allen
# Chunk-Logs, und der Bericht ging ohnehin nur auf das Terminal. Damit
# vernichtete das Werkzeug die Beweise genau in dem Lauf, in dem sie zaehlen:
# PASS ist die Freigabe, die Quellmaschine zu verschrotten, und danach ist der
# Nachweis der Vollstaendigkeit das Einzige, was von ihr uebrig bleibt. Der
# Bericht liegt seit demselben Review als report.txt daneben (w2u_report_step).
#
# Ein LEERES eigenes Logverzeichnis geht weiterhin weg - auch nach einem
# Fehlschlag: scheitert der Lauf vor der ersten Uebertragung (das Listing der
# Quelle bricht ab), bliebe sonst bei jedem Versuch ein leeres Verzeichnis
# zurueck, und die Meldung verspraeche Logs, die es nicht gibt.
w2u_cleanup() {
    local _Rc=$? _LogEmpty=0
    # du-Takt zuerst: kein du darf den Lauf ueberleben (Waise, Memory
    # "Waisen nach kill -9").
    w2u_du_stop
    if [ -n "$_HbPid" ]; then
        kill "$_HbPid" 2>/dev/null || true
        wait "$_HbPid" 2>/dev/null || true
        _HbPid=""
    fi
    # "-e _StageLeaf" dazu (#10 M7): ein Signal zwischen dem "mv" zurueck und
    # "_WorkRoot=''" in w2u_stage_out haette sonst einen Bestand im
    # Zwischenordner gemeldet, der schon am Ziel liegt.
    if [ -n "$_WorkRoot" ] && [ -e "$_StageLeaf" ]; then
        # Kein Zurueckbenennen hier: es koennen noch rsync-Kinder in den
        # Zwischenordner schreiben. Der naechste Lauf raeumt auf.
        printf '[%s] Der Bestand liegt im Zwischenordner %s - derselbe Aufruf holt ihn nach %s zurueck und setzt fort.\n' "$(date '+%H:%M:%S')" "$_StageLeaf" "$_DstRoot" >&2
    fi
    # Liegt der Bestand noch im Zwischenordner, bleibt die Sperre stehen: es
    # koennen noch Worker schreiben (TERM nur an diesen Prozess). Der naechste
    # Lauf sieht die tote PID, prueft per TMP-Pfad auf Waisen und uebernimmt.
    if [ "$_StageLockOwned" -eq 1 ] && [ -z "$_WorkRoot" ]; then
        rm -f "$_StageLock/pid" "$_StageLock/tmp"
        rmdir "$_StageLock" 2>/dev/null || true
    fi
    if [ -n "$_TmpDir" ] && [ -d "$_TmpDir" ]; then
        rm -rf "$_TmpDir"
    fi
    if [ -n "$_LogDir" ] && [ -d "$_LogDir" ]; then
        if [ -z "$(ls -A "$_LogDir" 2>/dev/null)" ]; then
            _LogEmpty=1
        fi
        if [ "$_LogDirOwned" -eq 1 ] && [ "$_LogEmpty" -eq 1 ]; then
            rm -rf "$_LogDir"
        else
            printf '[%s] Logs und Bericht bleiben liegen: %s\n' "$(date '+%H:%M:%S')" "$_LogDir" >&2
        fi
    fi
    return "$_Rc"
}

# Abbruch von aussen. Der Lauf ist an jeder Stelle wiederaufnehmbar - rsync
# holt beim naechsten Mal nur, was fehlt -, deshalb ist hier nichts zu retten,
# sondern nur aufzuraeumen und das klar zu sagen.
#
# Die Kinder gehoeren zur Prozessgruppe dieses Skripts: ein Ctrl-C am Terminal
# erreicht sie damit ohnehin selbst. Wird dagegen gezielt nur diesem Prozess ein
# TERM geschickt, laeuft der Rest weiter - "pkill -P $$" beendet dann die
# DIREKTEN Kinder, also den laufenden xargs; dessen eigene rsync-Kinder erreicht
# es nicht, die beendet xargs beim Sterben oder sie laufen ihren Chunk zu Ende.
# ANNAHME: pkill existiert (BSD und Linux haben es); fehlt es, bleibt es beim
# Aufraeumen. WAS SIE BRICHT: ein Vordergrund-Kind laeuft noch, waehrend das
# Signal kommt - bash fuehrt den Trap erst danach aus, dann ist das Kind
# bereits fertig.
w2u_on_signal() {
    # Ein zweites Signal (systemd schickt TERM an die ganze cgroup, w2u run
    # reicht es zusaetzlich weiter) darf das Aufraeumen nicht abbrechen.
    trap '' INT TERM
    w2u_warn "abgebrochen - derselbe Aufruf setzt fort, bereits uebertragene Dateien bleiben liegen"
    w2u_status "message=abgebrochen (Signal)"
    if command -v pkill >/dev/null 2>&1; then
        pkill -TERM -P $$ >/dev/null 2>&1 || true
    fi
    exit 130
}

main() {
    set -euo pipefail
    if [ "$#" -eq 0 ]; then
        w2u_usage
        exit 2
    fi
    local _Rc=0 _Cnt=0 _BytesTotal=""
    _StartTs="$(date +%s)"
    _Parsing=1
    w2u_parse_args "$@"
    _Parsing=0
    if [ -n "$_StatusFile" ]; then
        # Frisch anlegen: Werte eines frueheren Laufs (result, message) duerfen
        # nicht in diesen hineinwirken.
        : > "$_StatusFile" 2>/dev/null || w2u_die "Statusdatei nicht schreibbar: $_StatusFile"
        # Sperre eines per kill -9 beendeten Vorlaufs: noch schreibt hier niemand.
        rmdir "${_StatusFile}.lk" 2>/dev/null || true
        _StatusReady=1
        w2u_status "phase=preflight" "pid=$$" "started=$(date +%s)" "src=$_SrcUrl" "dst=$_DstRoot" \
            "result=" "message=" "report=" "chunks_total=0" "chunks_done=0" "kb_dst=" "parallel=" \
            "eta=" "eta_at=" "eta_basis=" "bytes_total=" "bytes_open=" "rate_kbs=" "kb_dst_at="
    fi

    # $_TmpDir kommt aus mktemp -d und liegt damit auf einem LOKALEN
    # Dateisystem. Das ist keine Bequemlichkeit: $_ResultFile
    # wird gleich von bis zu _PMax Prozessen gleichzeitig per ">>" beschrieben,
    # und die Messung dazu (32 Schreiber, 116.000 Zeilen, kein Verlust) gilt
    # nur lokal. Das ZIEL dieses Werkzeugs ist oft ein SMB-/NFS-Mount, auf dem
    # sie nicht gilt - eine zerrissene Zeile dort waere ein fehlgeschlagener
    # Chunk, den niemand mehr sieht. Die Ergebnisdatei gehoert deshalb NIE
    # unter $_DstRoot, auch nicht "zu den Logs".
    _TmpDir="$(mktemp -d "${TMPDIR:-/tmp}/win2unix.XXXXXXXX")"
    trap 'w2u_cleanup' EXIT
    trap 'w2u_on_signal' INT TERM

    # Schon vor dem Preflight: auf Millionen Dateien dauern Reparatur der
    # Rechte, Sperre und Aufraeumen Minuten - die TUI soll sehen, dass er lebt.
    w2u_heartbeat_start
    w2u_du_start
    w2u_preflight
    # Issue #24: wann schaltet sich die Windows-Quelle selbst ab? Erst nach dem
    # Preflight - der hat rsync gefunden und die Quelle erreicht. Nur Anzeige.
    w2u_src_idle_probe || true

    _ResultFile="$_TmpDir/results"
    # In JEDEM Modus angelegt, auch in --verify-only.
    # w2u_report stuft eine FEHLENDE Ergebnisdatei als Defekt ein (richtig so -
    # sie ist die einzige Spur eines fehlgeschlagenen Chunks); ohne diese Zeile
    # fiele jeder Verify-Only-Lauf falsch auf FAIL. Das ">" leert sie zugleich:
    # Reste aus einem frueheren Lauf waeren fremde Namen im Abgleich.
    : > "$_ResultFile"

    if [ "$_VerifyOnly" -eq 1 ]; then
        w2u_log "nur Verifikation - es wird nichts uebertragen"
        w2u_status "phase=verify"
        w2u_verify_step
        _Rc=0
        w2u_report_step || _Rc=$?
        exit "$_Rc"
    fi

    if [ "$_ParMode" = "parallel" ]; then
        w2u_status "phase=decompose"
        w2u_log "zerlege $_SrcUrl"
        w2u_decompose "$_SrcUrl" $((_ThresholdFactor * _PMax)) "$_TmpDir/work"

        if [ "$_DryRun" -eq 1 ]; then
            # grep -c liefert rc 1 bei null Treffern - unter errexit waere das
            # das Ende des Laufs, obwohl "keine Arbeitspakete" hier eine Aussage
            # ist und kein Fehler. rc>1 (Datei unlesbar) bleibt ein Fehler.
            _Cnt="$(grep -c . "$_TmpDir/work")" || [ $? -eq 1 ] || w2u_die "Arbeitsdatei nicht lesbar: $_TmpDir/work"
            w2u_log "dry-run: $_Cnt Arbeitspakete, nichts uebertragen"
            head -20 "$_TmpDir/work"
            exit 0
        fi

        # Die Arbeitspakete stehen relativ zu $_SrcUrl - die Worker uebertragen
        # aber von der MODULWURZEL aus, weil --files-from gegen einen Daemon nur
        # so funktioniert (Herleitung im Kopf bei _SrcRoot). Deshalb bekommt
        # jede Zeile hier den modul-relativen Praefix davor. Bewusst an DIESER
        # Stelle und nicht in w2u_decompose: die Zerlegung bleibt damit das, was
        # sie ist (eine Liste relativ zur angeforderten Quelle), und ihre
        # Vollstaendigkeits-Tests messen weiter dasselbe.
        if [ -n "$_SrcPrefix" ]; then
            awk -v _P="$_SrcPrefix/" 'length($0) > 0 { print _P $0 }' "$_TmpDir/work" > "$_TmpDir/work.par" \
                || w2u_die "Arbeitsliste konnte nicht auf modul-relative Pfade umgestellt werden"
        else
            cp "$_TmpDir/work" "$_TmpDir/work.par" \
                || w2u_die "Arbeitsliste konnte nicht kopiert werden"
        fi

        # Erst JETZT umbenennen, nach Zerlegung und Trockenlauf: so kurz wie
        # moeglich liegt der Bestand im Zwischenordner (Issue #7).
        if [ "$_Stage" -eq 1 ] && ! w2u_stage_in; then
            w2u_einstroemig \
                "der Zwischenordner fuer die parallele Phase liess sich nicht einrichten (Warnung oben)" \
                "Das Ziel auf dieselbe Platte legen wie das Zielverzeichnis, oder das Ziel auf dem ganzen modul-relativen Pfad enden lassen: 'pull.sh $_SrcRoot/$_SrcPrefix <ziel>/${_SrcPrefix%/*}'."
        fi
    fi

    if [ "$_ParMode" = "parallel" ]; then
        if [ "$_NewDays" -gt 0 ]; then
            w2u_newfirst
        fi
        mkdir -p "$_TmpDir/chunks"
        rm -f "$_TmpDir/chunks.bytes"
        if ! w2u_chunk_bytes "$_TmpDir/work" "$_TmpDir/newfirst.listing" "$_TmpDir/chunks" "$_TmpDir/chunks.list"; then
            rm -f "$_TmpDir/chunks.bytes"
            w2u_chunk "$_TmpDir/work.par" "$_TmpDir/chunks" "$_PMax" "$_TmpDir/chunks.list"
        fi
        # Gesamtbytes der Phase fuer die TUI (Issue #18); leer = unbekannt.
        _BytesTotal=""
        if [ -s "$_TmpDir/chunks.bytes" ]; then
            _BytesTotal="$(awk -F '\t' '{ s += $2 } END { printf "%.0f", s }' "$_TmpDir/chunks.bytes")" || _BytesTotal=""
        fi
        # Restzeit-Felder des Vorlaufs leeren: ein bytes_open=0 von dort zeigte
        # sonst bis zum naechsten Herzschlag "100%".
        w2u_status "phase=parallel" "chunks_total=$(grep -c . "$_TmpDir/chunks.list" || true)" "chunks_done=0" \
            "bytes_total=$_BytesTotal" "bytes_open=" "eta=" "eta_basis=" "rate_kbs="
        w2u_log "parallele Phase: $_ParSrc/ -> $_ParDst/ (Praefix '${_SrcPrefix:-<keiner>}')"
        # Zwei Messpunkte um die ganze Phase. Sie kosten je ein "du -sk" (dieselbe
        # Funktion, die die Auto-Messung ohnehin benutzt) und sind die Grundlage
        # der Widerspruchspruefung im Bericht: Chunks, die alle Erfolg melden,
        # waehrend am Ziel nichts angekommen ist. Genau dieses Bild wurde in
        # diesem Projekt gemessen (openrsync liefert rc 0 und uebertraegt
        # nichts, siehe Kopf bei _SrcRoot).
        _ParKbBefore="$(w2u_dst_kb)"
        w2u_run_all "$_TmpDir/chunks.list"
        _ParKbAfter="$(w2u_dst_kb)"
        # Ohne kb_dst: _ParKbAfter sind Bloecke fuer den Bericht, kb_dst ist
        # scheinbare Groesse aus dem du-Takt (Issue #18).
        w2u_status "chunks_done=$(grep -c . "$_ResultFile" || true)"
        w2u_stage_out
    else
        # Einstroemig: kein Zerlegen, keine Chunks, keine Buchfuehrung - der
        # Sweep unten macht die ganze Arbeit. Beim Parsen ist das bereits
        # angesagt worden; hier steht es noch einmal an der Stelle, an der es
        # tatsaechlich passiert.
        if [ "$_DryRun" -eq 1 ]; then
            w2u_log "dry-run: einstroemige Aufrufform - es wuerde in EINEM rsync-Lauf uebertragen ($_SrcUrl/ -> $_DstRoot/), ohne Zerlegung"
            exit 0
        fi
        w2u_log "einstroemige Uebertragung (keine Zerlegung, keine Chunk-Buchfuehrung) - der Vergleichslauf urteilt"
    fi

    # Restzeit-Felder der Chunk-Phasen leeren (Issue #18): Sweep und Verify
    # haben keine, und ein stehengebliebenes bytes_open zeigte sonst Prozent.
    w2u_status "phase=sweep" "bytes_open=" "eta_basis=" "rate_kbs="
    w2u_log "Sweep-Pass"
    _Rc=0
    w2u_sweep >> "$_LogDir/sweep.log" 2>&1 || _Rc=$?
    if [ "$_Rc" -ne 0 ]; then
        # Der Sweep ist Reparatur, kein Beweis - sein rc darf den Lauf nicht
        # abbrechen. Urteilen tun Verify und Bericht.
        w2u_warn "Sweep meldete rc $_Rc, siehe $_LogDir/sweep.log"
    fi
    # Rechte am Ende noch einmal geradeziehen (siehe w2u_fix_perms): rsync
    # ohne -p aendert die Rechte vorhandener Eintraege nie, und was ein
    # abgebrochener Worker halb angelegt hat, bekommt hier seine Gruppenrechte.
    if [ "$_DryRun" -eq 0 ]; then
        w2u_fix_perms "$_DstRoot"
    fi

    if [ "$_DoVerify" -eq 1 ]; then
        w2u_status "phase=verify"
        w2u_verify_step
    fi

    _Rc=0
    w2u_report_step || _Rc=$?
    if [ "$_Rc" -eq 0 ] && [ -n "$_ChownIds" ]; then
        w2u_status "phase=chown"
        w2u_log "Besitzer setzen: chown -R $_Chown ($_ChownIds) $_DstRoot"
        if w2u_final_chown; then
            w2u_log "Besitzer gesetzt: alles unter $_DstRoot gehoert $_Chown"
            w2u_status "phase=done"
        else
            # Der Bestand ist vollstaendig, nur der Besitzer stimmt nicht
            # ueberall - fuer den Dienst trotzdem kein Erfolg.
            w2u_warn "chown -R $_ChownIds $_DstRoot fehlgeschlagen - Daten vollstaendig, Besitzer NICHT ueberall gesetzt"
            w2u_status "phase=done" "result=FAIL" "message=chown -R fehlgeschlagen"
            _Rc=1
        fi
    fi
    exit "$_Rc"
}

[ "${W2U_LIB_ONLY:-0}" = "1" ] || main "$@"
