#!/usr/bin/env bash
#
# Issue #22: Datum ausserhalb des Ziel-Dateisystems.
#
# Gemessen 2026-12-07 auf 10.2.16.104 (ext4): MediDok hat PDFs mit Datum
# 1899/1900 und 7600. ext4 klemmt sie auf -2147483648 bzw. 15032385535, der
# Verify meldet sie bei JEDEM Lauf als ">f..t......" - FAIL, nach 3x
# "aufgegeben". Eine solche Zeile darf NUR dann als Ausnahme gelten, wenn
#   (1) sie ausschliesslich die Zeit betrifft (keine Groesse, kein Inhalt),
#   (2) die mtime der ZIELdatei genau auf einer Klemmgrenze liegt, und
#   (3) ein Pruefsummenlauf ueber genau diese Dateien den Inhalt bestaetigt.
# Alles andere bleibt FAIL - ein falsches PASS gibt die Quelle zum
# Verschrotten frei.
#
# APFS (Mac) kann 1900 speichern, die untere Grenze ist hier also ECHT gesetzt.
# 15032385535 kann APFS nicht (Maximum ~9223372036), deshalb liefert fuer die
# "7600"-Dateien eine Attrappe von w2u_mtime den geklemmten Wert.
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"
. "$_Here/lib/daemon.sh"
W2U_LIB_ONLY=1 . "$_Root/pull.sh"

if ! d_available; then
    t_skip "kein daemon-faehiges rsync"
    t_summary
fi
if ! command -v python3 >/dev/null 2>&1; then
    t_skip "kein python3 zum Setzen der Zeitstempel"
    t_summary
fi

_Mod="$(mktemp -d)"; _Dst="$(mktemp -d)"; _TmpDir="$(mktemp -d)"
trap 'd_stop; rm -rf "$_Mod" "$_Dst" "$_TmpDir"' EXIT
_Sub="Konverter_50770_S3/MediDok2CSV/Bilder"
_Src="$_Mod/$_Sub"
mkdir -p "$_Src"

if ! d_start "$_Mod"; then
    t_skip "rsync-Daemon konnte auf keinem Port binden"
    t_summary
fi
_RealRsync="$D_Bin"
_RsyncBin="$_RealRsync"
# Unterpfad des Moduls, wie im Ernstfall (rsync://IP/i/Konvertertierung.../Bilder):
# genau dort hat --files-from seine bekannte Falle.
_SrcUrl="$D_Url/$_Sub"
_DstRoot="$_Dst"
_LogDir="$_TmpDir/logs"; mkdir -p "$_LogDir"
_ResultFile="$_TmpDir/results"
_StartTs="$(date +%s)"
_ExcludeFrom=""
_DoChecksum=0

_Lo=-2147483648
_Hi=15032385535

# Die drei vom Nutzer gemessenen Dateien plus fuenf weitere: zusammen die acht
# Zeilen aus dem Ernstfall. Spalten: Pfad, Quell-mtime (Epoche), Art.
# 1900/1899 sind echt; "7600" kann APFS nicht (Maximum ~2262), 9200000000
# steht dafuer - entscheidend ist nur, dass Quelle und Ziel verschieden sind.
_Fixture="$_TmpDir/fixture"
cat > "$_Fixture" <<'EOF'
100Bild/3/000063X1.PDF	-2208556800	lo
499Bild/0/0001KX0G.pdf	-2209248000	lo
100Bild/7/00004AB1.PDF	-2208988800	lo
300Bild/2/0000ZZ11.pdf	-2209075200	lo
400Bild/5/00012QQ3.PDF	-2208556800	lo
200Bild/4/0001CIS0.pdf	9200000000	hi
200Bild/9/0001CIT5.pdf	9200000000	hi
600Bild/1/0002AAA0.pdf	9200000000	hi
EOF

# Attrappe: Dateien in dieser Liste meldet w2u_mtime mit der ext4-Obergrenze.
_HiList="$_TmpDir/hi.list"
: > "$_HiList"
if declare -f w2u_mtime >/dev/null 2>&1; then
    _Def="$(declare -f w2u_mtime)"
    eval "w2u_mtime_echt${_Def#w2u_mtime}"
else
    w2u_mtime_echt() {
        return 1
    }
fi
w2u_mtime() {
    if grep -qxF -- "$1" "$_HiList"; then
        printf '%s\n' "$_Hi"
        return 0
    fi
    w2u_mtime_echt "$1"
}

set_mtime() {
    python3 -c 'import os,sys; os.utime(sys.argv[1], (0, int(sys.argv[2])))' "$1" "$2"
}

# Baut Quelle und Ziel neu auf: Ziel = echte Kopie, danach die Zeitstempel so,
# wie ext4 sie hinterlaesst.
fx_reset() {
    local _P _D _K
    rm -rf "${_Src:?}"/* "${_Dst:?}"/* "$_LogDir"/*
    : > "$_HiList"
    while IFS="$(printf '\t')" read -r _P _D _K; do
        mkdir -p "$_Src/$(dirname "$_P")"
        printf 'Inhalt von %s\n' "$_P" > "$_Src/$_P"
        set_mtime "$_Src/$_P" "$_D"
    done < "$_Fixture"
    "$_RealRsync" -rlt "$_SrcUrl/" "$_Dst/" >/dev/null 2>&1
    while IFS="$(printf '\t')" read -r _P _D _K; do
        if [ "$_K" = "lo" ]; then
            set_mtime "$_Dst/$_P" "$_Lo"
        else
            # APFS kann 15032385535 nicht - irgendein anderer Wert, damit der
            # Verify die Zeile meldet; die Attrappe liefert dann die Grenze.
            set_mtime "$_Dst/$_P" 9000000000
            printf '%s\n' "$_Dst/$_P" >> "$_HiList"
        fi
    done < "$_Fixture"
}

report_setup() {
    mkdir -p "$_TmpDir/chunks"
    : > "$_TmpDir/chunks/chunk.aa"
    _ChunkListFile="$_TmpDir/chunks.list"
    printf '%s\n' "$_TmpDir/chunks/chunk.aa" > "$_ChunkListFile"
    printf 'chunk.aa\t0\t1\n' > "$_ResultFile"
}
report_setup

# ---------------------------------------------------------------------------
# Vorbedingung: die Attrappe funktioniert, und die echte w2u_mtime liest eine
# negative mtime richtig (GNU- oder BSD-stat, zur Laufzeit erkannt).
# ---------------------------------------------------------------------------
fx_reset
t_assert_eq "$_Lo" "$(w2u_mtime_echt "$_Dst/100Bild/3/000063X1.PDF")" "w2u_mtime liest die ext4-Untergrenze -2147483648 (echt, ohne Attrappe)"
t_assert_eq "8" "$("$_RealRsync" -rlt -W -n -i "$_SrcUrl/" "$_Dst/" | grep -cE '^>f\.\.t\.* ')" "Vorbedingung: der Vergleich meldet genau die 8 Zeitzeilen aus dem Ernstfall"

# ---------------------------------------------------------------------------
# (a) die 8 echten Faelle: Klemmgrenze + Pruefsumme gleich -> gruen
# ---------------------------------------------------------------------------
fx_reset
_VerifyState=""
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "(a) 8 geklemmte Daten mit gleichem Inhalt: Verify sauber"
t_assert_eq "0" "$(wc -c < "$_LogDir/verify.log" | tr -d ' ')" "(a) verify.log ist leer"
t_assert_eq "8" "$(LC_ALL=C grep -c . "$_LogDir/verify-ausnahmen.log" 2>/dev/null || echo 0)" "(a) verify-ausnahmen.log nennt alle 8 Dateien"
t_assert_contains "$(cat "$_LogDir/verify-ausnahmen.log" 2>/dev/null)" "100Bild/3/000063X1.PDF	$_Lo" "(a) Ausnahme mit Pfad und Ziel-mtime (untere Grenze)"
t_assert_contains "$(cat "$_LogDir/verify-ausnahmen.log" 2>/dev/null)" "200Bild/4/0001CIS0.pdf	$_Hi" "(a) Ausnahme mit Pfad und Ziel-mtime (obere Grenze)"
_Out="$(w2u_report 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "(a) Bericht endet mit PASS-rc"
t_assert_contains "$_Out" "Verify          : OK, 8 Datei(en) mit Datum ausserhalb des Ziel-Dateisystems (Inhalt per Pruefsumme gleich), siehe verify-ausnahmen.log" "(a) Bericht nennt die Ausnahmen"
t_assert_contains "$_Out" "ERGEBNIS: PASS" "(a) ERGEBNIS PASS"

# Ein spaeterer Lauf OHNE Ausnahmen darf keine alte Ausnahmenliste stehen lassen.
"$_RealRsync" -rlt "$_SrcUrl/" "$_Dst/" >/dev/null 2>&1
: > "$_HiList"
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "Gegenprobe: echter Zeitstempel (APFS) -> sauber ohne Ausnahme"
t_assert_eq "nein" "$([ -e "$_LogDir/verify-ausnahmen.log" ] && echo ja || echo nein)" "alte verify-ausnahmen.log wird entfernt"
_Out="$(w2u_report 2>&1)"
t_assert_contains "$_Out" "Vergleichslauf ohne Befunde" "ohne Ausnahmen bleibt die alte Berichtszeile"

# ---------------------------------------------------------------------------
# (b) Zeit anders, Ziel-mtime NICHT an der Grenze -> FAIL
# ---------------------------------------------------------------------------
fx_reset
set_mtime "$_Dst/100Bild/7/00004AB1.PDF" 1000000000
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(b) Zeitabweichung ohne Klemmgrenze bleibt FAIL"
t_assert_contains "$(cat "$_LogDir/verify.log")" "100Bild/7/00004AB1.PDF" "(b) die Datei steht im verify.log"
_Out="$(w2u_report 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "(b) Bericht FAIL"
t_assert_eq "nein" "$([ -e "$_LogDir/verify-ausnahmen.log" ] && echo ja || echo nein)" "(b) bei FAIL keine Ausnahmenliste"

# (a2) Die mtime der Zielwurzel weicht ab (Mountpunkt, systematisch). Der
#      Hauptlauf filtert "./" - der Pruefsummenlauf listet sie per --files-from
#      ebenfalls als ".d..t ./" und darf daran nicht scheitern.
fx_reset
set_mtime "$_Dst" 1000000000
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "(a2) abweichende mtime der Zielwurzel: Ausnahme greift trotzdem"
t_assert_eq "8" "$(LC_ALL=C grep -c . "$_LogDir/verify-ausnahmen.log" 2>/dev/null || echo 0)" "(a2) 8 Ausnahmen trotz abweichender Wurzel-mtime"

# Gegenprobe gegen eine vertauschte Grenze: +2147483648 ist KEINE Klemmgrenze.
fx_reset
set_mtime "$_Dst/100Bild/7/00004AB1.PDF" 2147483648
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(b2) +2147483648 (Vorzeichen vertauscht) ist keine Klemmgrenze"

# ---------------------------------------------------------------------------
# (c) '>f.st': Groesse anders, auch an der Klemmgrenze -> FAIL
# ---------------------------------------------------------------------------
fx_reset
printf 'ganz anderer, laengerer Inhalt\n' > "$_Dst/100Bild/3/000063X1.PDF"
set_mtime "$_Dst/100Bild/3/000063X1.PDF" "$_Lo"
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(c) >f.st an der Klemmgrenze bleibt FAIL"
t_assert_contains "$(cat "$_LogDir/verify.log")" ">f.st" "(c) die Groessenzeile steht im verify.log"

# ---------------------------------------------------------------------------
# (d) Inhalt anders bei gleicher Groesse, Ziel an der Klemmgrenze -> der
#     Vergleich ohne -c meldet nur '>f..t', erst die Pruefsumme findet es.
# ---------------------------------------------------------------------------
fx_reset
_P="100Bild/3/000063X1.PDF"
_Len="$(wc -c < "$_Src/$_P" | tr -d ' ')"
head -c "$_Len" /dev/zero | tr '\0' 'X' > "$_Dst/$_P"
set_mtime "$_Dst/$_P" "$_Lo"
t_assert_contains "$("$_RealRsync" -rlt -W -n -i "$_SrcUrl/" "$_Dst/")" ">f..t...... $_P" "(d) Vorbedingung: ohne -c sieht der Unterschied wie eine reine Zeitzeile aus"
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(d) Kandidat mit Inhaltsunterschied laut -c bleibt FAIL"
t_assert_contains "$(cat "$_LogDir/verify.log")" "$_P" "(d) die Datei steht im verify.log"

# ---------------------------------------------------------------------------
# (e) Der Pruefsummenlauf scheitert oder vergleicht nichts -> FAIL
# ---------------------------------------------------------------------------
_Fake="$_TmpDir/fakebin"; mkdir -p "$_Fake"
cat > "$_Fake/rsync" <<EOF
#!/usr/bin/env bash
for _A in "\$@"; do
    if [ "\$_A" = "-c" ]; then
        case "\$(cat "$_Fake/mode")" in
            rc23) echo "rsync: link_stat failed" >&2; exit 23 ;;
            rc23voll) "$_RealRsync" "\$@" 2>/dev/null; exit 23 ;;
            leer) exit 0 ;;
            halb) "$_RealRsync" "\$@" | head -n 3; exit 0 ;;
            doppelt) _O="\$("$_RealRsync" "\$@")"; printf '%s\n%s\n' "\$_O" "\$(printf '%s\n' "\$_O" | head -n 1)"; exit 0 ;;
            fremd) "$_RealRsync" "\$@"; printf '>f+++++++++ fremd.pdf\n'; exit 0 ;;
            gt) "$_RealRsync" "\$@" | sed 's/^\./>/'; exit 0 ;;
            dirzeile) "$_RealRsync" "\$@"; printf '.d..t...... 100Bild/3/\n'; exit 0 ;;
        esac
    fi
done
exec "$_RealRsync" "\$@"
EOF
chmod +x "$_Fake/rsync"
_RsyncBin="$_Fake/rsync"
for _M in rc23 rc23voll leer halb doppelt fremd gt dirzeile; do
    fx_reset
    printf '%s\n' "$_M" > "$_Fake/mode"
    w2u_verify_step 2>/dev/null
    t_assert_eq "befunde" "$_VerifyState" "(e) Pruefsummenlauf '$_M' -> FAIL"
    t_assert_eq "nein" "$([ -e "$_LogDir/verify-ausnahmen.log" ] && echo ja || echo nein)" "(e) '$_M': keine Ausnahmenliste"
done
_Out="$(w2u_verify 2>&1)"
t_assert_contains "$_Out" "000063X1.PDF" "(e) die Kandidaten bleiben als Befund im Klartext stehen"
# Der Pruefsummenlauf laeuft mit -c, Timeout und dem Protokoll-Zusatz.
printf 'durch\n' > "$_Fake/mode"
cat > "$_Fake/rsync2" <<EOF
#!/usr/bin/env bash
case " \$* " in
    *" -c "*) printf '%s\n' "\$@" > "$_Fake/c.args" ;;
esac
exec "$_RealRsync" "\$@"
EOF
chmod +x "$_Fake/rsync2"
_RsyncBin="$_Fake/rsync2"
_XProto="--protocol=30"
fx_reset
rm -f "$_Fake/c.args"
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "mit --protocol=30 weiterhin sauber"
t_assert_eq "1" "$(grep -cx -- '--protocol=30' "$_Fake/c.args" 2>/dev/null || echo 0)" "der Pruefsummenlauf traegt --protocol=30"
t_assert_eq "1" "$(grep -cx -- "--timeout=$_RsyncTimeout" "$_Fake/c.args" 2>/dev/null || echo 0)" "der Pruefsummenlauf traegt --timeout"
_XProto=""

# Eine Zeile, die KEINE reine Zeitzeile ist, beendet die Pruefung sofort: kein
# Pruefsummenlauf, denn der Lauf ist ohnehin FAIL. Faengt ein gelockertes
# Flag-Muster, das sonst erst die zweite Absicherung abfinge.
fx_reset
printf 'ganz anderer, laengerer Inhalt\n' > "$_Dst/100Bild/3/000063X1.PDF"
set_mtime "$_Dst/100Bild/3/000063X1.PDF" "$_Lo"
rm -f "$_Fake/c.args"
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(c2) >f.st neben 7 Kandidaten -> FAIL"
t_assert_eq "nein" "$([ -e "$_Fake/c.args" ] && echo ja || echo nein)" "(c2) bei einer Groessenzeile startet KEIN Pruefsummenlauf"
_RsyncBin="$_RealRsync"

# ---------------------------------------------------------------------------
# (f) gemischt: 7 Ausnahmen + 1 echte Abweichung -> FAIL, die echte steht drin
# ---------------------------------------------------------------------------
fx_reset
set_mtime "$_Dst/499Bild/0/0001KX0G.pdf" 1234567890
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(f) 7 Ausnahmen + 1 echte Abweichung -> FAIL"
t_assert_contains "$(cat "$_LogDir/verify.log")" "499Bild/0/0001KX0G.pdf" "(f) die echte Abweichung steht im verify.log"
_Out="$(w2u_report 2>&1)"; _Rc=$?
t_assert_rc 1 "$_Rc" "(f) Bericht FAIL"
t_assert_contains "$_Out" "ERGEBNIS: FAIL" "(f) ERGEBNIS FAIL"

# Zu viele Kandidaten: Notbremse, kein Massenlauf.
fx_reset
_SaveMax="${_KlemmMax:-}"
_KlemmMax=7
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "mehr Kandidaten als _KlemmMax -> FAIL"
_KlemmMax="$_SaveMax"

# --checksum im Hauptlauf: dort heisst die Zeile '.f..t' - auch das ist eine
# reine Zeitzeile und muss als Kandidat gelten.
fx_reset
_DoChecksum=1
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "mit --checksum im Hauptlauf: 8 Ausnahmen, sauber"
_DoChecksum=0

# ---------------------------------------------------------------------------
# (g) Pfad mit Leerzeichen und Umlaut, unter UTF-8 und unter LC_ALL=C (dort
#     schreibt rsync \#ooo-Escapes)
# ---------------------------------------------------------------------------
for _Loc in en_US.UTF-8 C; do
    fx_reset
    mkdir -p "$_Src/Ärzte Brief"
    printf 'Umlaut\n' > "$_Src/Ärzte Brief/Schöne Grüße 1.PDF"
    TZ=UTC touch -t 190001050000 "$_Src/Ärzte Brief/Schöne Grüße 1.PDF"
    TZ=UTC touch -t 202001010000 "$_Src/Ärzte Brief"
    "$_RealRsync" -rlt "$_SrcUrl/" "$_Dst/" >/dev/null 2>&1
    set_mtime "$_Dst/Ärzte Brief/Schöne Grüße 1.PDF" "$_Lo"
    while IFS="$(printf '\t')" read -r _P _D _K; do
        if [ "$_K" = "lo" ]; then
            set_mtime "$_Dst/$_P" "$_Lo"
        else
            set_mtime "$_Dst/$_P" 9000000000
            printf '%s\n' "$_Dst/$_P" >> "$_HiList"
        fi
    done < "$_Fixture"
    LC_ALL="$_Loc" w2u_verify_step 2>/dev/null
    t_assert_eq "sauber" "$_VerifyState" "(g) Umlaut + Leerzeichen, LC_ALL=$_Loc: Ausnahme greift"
    t_assert_eq "9" "$(LC_ALL=C grep -c . "$_LogDir/verify-ausnahmen.log" 2>/dev/null || echo 0)" "(g) LC_ALL=$_Loc: 9 Ausnahmen"
    # Der Name steht entschluesselt drin (wie ls ihn zeigt), nicht als \#ooo.
    t_assert_contains "$(cat "$_LogDir/verify-ausnahmen.log" 2>/dev/null)" "Ärzte Brief/Schöne Grüße 1.PDF	$_Lo" "(g) LC_ALL=$_Loc: Name im Klartext in der Ausnahmenliste"
    # und mit Inhaltsunterschied an genau dieser Datei: FAIL
    printf 'UmlauT\n' > "$_Dst/Ärzte Brief/Schöne Grüße 1.PDF"
    set_mtime "$_Dst/Ärzte Brief/Schöne Grüße 1.PDF" "$_Lo"
    LC_ALL="$_Loc" w2u_verify_step 2>/dev/null
    t_assert_eq "befunde" "$_VerifyState" "(g) LC_ALL=$_Loc: Inhaltsunterschied an der Umlautdatei -> FAIL"
done

# ---------------------------------------------------------------------------
# Name mit "#" am Anfang (in --files-from sonst ein Kommentar) und die
# 2038-Grenze (ext4 mit 128-Byte-Inodes, XFS ohne bigtime), beides echt auf APFS
# ---------------------------------------------------------------------------
fx_reset
printf 'Raute\n' > "$_Src/100Bild/3/#1 Brief.pdf"
set_mtime "$_Src/100Bild/3/#1 Brief.pdf" 4000000000
set_mtime "$_Src/100Bild/3" 1600000000
"$_RealRsync" -rlt "$_SrcUrl/" "$_Dst/" >/dev/null 2>&1
set_mtime "$_Dst/100Bild/3/#1 Brief.pdf" 2147483647
for _P in $(cut -f1 "$_Fixture"); do
    case "$(grep -F "$_P" "$_Fixture" | cut -f3)" in
        lo) set_mtime "$_Dst/$_P" "$_Lo" ;;
    esac
done
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "Name mit # am Anfang an der 2038-Grenze: Ausnahme greift"
t_assert_contains "$(cat "$_LogDir/verify-ausnahmen.log" 2>/dev/null)" "100Bild/3/#1 Brief.pdf	2147483647" "die Datei steht mit 2147483647 in der Ausnahmenliste"

# ===========================================================================
# Issue #23: VERZEICHNIS mit Datum ausserhalb des Ziel-Dateisystems.
#
# Verzeichnisse haben keine Pruefsumme. Eine ".d..t"-Zeile wird nur dann zur
# Ausnahme, wenn (1) die Ziel-mtime genau auf einer Klemmgrenze liegt UND
# (2) das per --list-only gelesene QUELLdatum wirklich ausserhalb des Bereichs
# liegt, den diese Grenze markiert (Jahresebene, Grenzjahr selbst -> FAIL).
# Mitte-Jahr-Zeitpunkte, damit keine Zeitzone das Jahr kippen kann.
# ===========================================================================
_Y1899=-2226225600
_Y1900=-2194689600
_Y1901=-2163153600
_Y1950=-616852800
_Y2038=2160216000
_Y2039=2191752000
_Y2100=4116744000
_Y2200=7272417600
_Dir="100Bild/3"

# Wie fx_reset, aber ohne Datei-Kandidaten: Ziel ist eine exakte Kopie.
fx_plain() {
    fx_reset
    "$_RealRsync" -rlt "$_SrcUrl/" "$_Dst/" >/dev/null 2>&1
    : > "$_HiList"
}

# Ordner-mtime in Quelle und Ziel setzen (nach dem Kopieren, sonst zieht rsync
# die Quell-mtime mit).
fx_dir() {
    set_mtime "$_Src/$1" "$2"
    set_mtime "$_Dst/$1" "$3"
}

exc_lines() {
    LC_ALL=C grep -c . "$_LogDir/verify-ausnahmen.log" 2>/dev/null || echo 0
}

# Vorbedingung: der Vergleich meldet die Ordnerzeile (nicht nur Dateien).
fx_plain
fx_dir "$_Dir" "$_Y1899" "$_Lo"
t_assert_contains "$("$_RealRsync" -rlt -W -n -i "$_SrcUrl/" "$_Dst/")" ".d..t" "(#23) Vorbedingung: der Vergleich meldet die Ordnerzeile"

# (o-a) Ordner Quelle 1899, Ziel -2147483648, Dateien gleich -> sauber
fx_plain
fx_dir "$_Dir" "$_Y1899" "$_Lo"
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "(o-a) Ordner 1899 -> Ziel auf Untergrenze: Verify sauber"
t_assert_eq "0" "$(wc -c < "$_LogDir/verify.log" | tr -d ' ')" "(o-a) verify.log ist leer"
t_assert_eq "1" "$(exc_lines)" "(o-a) genau eine Ausnahme"
t_assert_eq "$_Dir/	$_Lo	ordner" "$(cat "$_LogDir/verify-ausnahmen.log" 2>/dev/null)" "(o-a) Ausnahme als Ordner gekennzeichnet"
_Out="$(w2u_report 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "(o-a) Bericht PASS-rc"
t_assert_contains "$_Out" "Verify          : OK, 0 Datei(en) und 1 Ordner mit Datum ausserhalb des Ziel-Dateisystems" "(o-a) Bericht zaehlt den Ordner"
# Nur Ordner: keine Pruefsummen-Bestaetigung fuer Dateien behaupten, die es nicht gibt.
t_assert_contains "$_Out" "(Ordner per Quelldatum geprueft), siehe verify-ausnahmen.log" "(o-a) nur Ordner: Bericht nennt nur die Quelldatum-Pruefung"
t_assert_eq "0" "$(printf '%s\n' "$_Out" | grep -c 'Dateien per Pruefsumme')" "(o-a) nur Ordner: keine Pruefsummen-Aussage im Bericht"
_Err="$(w2u_verify_step 2>&1 >/dev/null)"
t_assert_contains "$_Err" "1 Ordner mit Klemmdatum" "(o-a) nur Ordner: Logzeile nennt den Ordner"
t_assert_eq "0" "$(printf '%s\n' "$_Err" | grep -c 'Pruefsumme')" "(o-a) nur Ordner: keine Pruefsummen-Aussage im Log"
t_assert_contains "$_Out" "ERGEBNIS: PASS" "(o-a) ERGEBNIS PASS"

# Quelle 1900 (Grenze liegt im Dezember 1901): noch ausserhalb -> sauber
fx_plain
fx_dir "$_Dir" "$_Y1900" "$_Lo"
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "(o-a2) Quelle 1900, Ziel Untergrenze -> sauber"

# (o-b) Ziel-mtime NICHT auf der Grenze -> FAIL
fx_plain
fx_dir "$_Dir" "$_Y1899" 1000000000
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(o-b) Ordner-mtime am Ziel nicht auf der Grenze -> FAIL"
t_assert_contains "$(cat "$_LogDir/verify.log")" "$_Dir/" "(o-b) die Ordnerzeile steht im verify.log"
t_assert_eq "nein" "$([ -e "$_LogDir/verify-ausnahmen.log" ] && echo ja || echo nein)" "(o-b) keine Ausnahmenliste"
fx_plain
fx_dir "$_Dir" "$_Y1899" -2147483647
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(o-b2) eine Sekunde neben der Grenze -> FAIL"

# (o-c) Ziel auf der Grenze, Quelle INNERHALB des Bereichs -> FAIL
for _Case in "1950:$_Y1950" "1901:$_Y1901" "2100:$_Y2100"; do
    fx_plain
    fx_dir "$_Dir" "${_Case#*:}" "$_Lo"
    w2u_verify_step 2>/dev/null
    t_assert_eq "befunde" "$_VerifyState" "(o-c) Ziel Untergrenze, Quelle ${_Case%%:*} -> FAIL"
    t_assert_eq "nein" "$([ -e "$_LogDir/verify-ausnahmen.log" ] && echo ja || echo nein)" "(o-c) Quelle ${_Case%%:*}: keine Ausnahmenliste"
done

# 2038-Grenze (echt auf APFS): Quelle 2039 -> sauber, Quelle 2038 -> FAIL
fx_plain
fx_dir "$_Dir" "$_Y2039" 2147483647
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "(o-c) Ziel 2147483647, Quelle 2039 -> sauber"
t_assert_eq "$_Dir/	2147483647	ordner" "$(cat "$_LogDir/verify-ausnahmen.log" 2>/dev/null)" "(o-c) 2038-Grenze in der Ausnahmenliste"
fx_plain
fx_dir "$_Dir" "$_Y2038" 2147483647
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(o-c) Ziel 2147483647, Quelle 2038 (Grenzjahr) -> FAIL"
fx_plain
fx_dir "$_Dir" "$_Y1899" 2147483647
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(o-c) Ziel 2147483647, Quelle 1899 (falsche Grenze) -> FAIL"

# (o-d) Mischfall: 8 Datei- und 1 Ordner-Ausnahme -> sauber
fx_reset
fx_dir "$_Dir" "$_Y1899" "$_Lo"
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "(o-d) 8 Datei- + 1 Ordner-Ausnahme -> sauber"
t_assert_eq "9" "$(exc_lines)" "(o-d) 9 Ausnahmen"
t_assert_eq "1" "$(LC_ALL=C grep -c '	ordner$' "$_LogDir/verify-ausnahmen.log" 2>/dev/null || echo 0)" "(o-d) genau eine als Ordner gekennzeichnet"
t_assert_contains "$(cat "$_LogDir/verify-ausnahmen.log" 2>/dev/null)" "100Bild/3/000063X1.PDF	$_Lo" "(o-d) Datei-Ausnahme unveraendert"
t_assert_eq "0" "$(LC_ALL=C grep -ic 'pdf	.*	' "$_LogDir/verify-ausnahmen.log" 2>/dev/null)" "(o-d) Dateien ohne Ordner-Kennzeichnung"
_Out="$(w2u_report 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "(o-d) Bericht PASS-rc"
t_assert_contains "$_Out" "Verify          : OK, 8 Datei(en) und 1 Ordner mit Datum ausserhalb des Ziel-Dateisystems" "(o-d) Bericht zaehlt Dateien und Ordner getrennt"

# (o-e) Ordner-Ausnahme + echte Dateiabweichung -> FAIL
fx_plain
fx_dir "$_Dir" "$_Y1899" "$_Lo"
set_mtime "$_Dst/499Bild/0/0001KX0G.pdf" 1234567890
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(o-e) Ordner-Ausnahme + echte Dateiabweichung -> FAIL"
t_assert_contains "$(cat "$_LogDir/verify.log")" "499Bild/0/0001KX0G.pdf" "(o-e) die echte Abweichung steht im verify.log"
t_assert_contains "$(cat "$_LogDir/verify.log")" "$_Dir/" "(o-e) die Ordnerzeile bleibt als Befund stehen"
# ... und neben einer Groessenzeile
fx_plain
fx_dir "$_Dir" "$_Y1899" "$_Lo"
printf 'ganz anderer, laengerer Inhalt\n' > "$_Dst/499Bild/0/0001KX0G.pdf"
w2u_verify_step 2>/dev/null
t_assert_eq "befunde" "$_VerifyState" "(o-e) Ordner-Ausnahme + Groessenzeile -> FAIL"
# Wurzelzeile allein bleibt gefiltert, eine Ordnerzeile mit anderen Flags
# (Rechte) ist kein Kandidat.
fx_plain
fx_dir "$_Dir" "$_Y1899" "$_Lo"
set_mtime "$_Dst" 1000000000
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "(o-e) abweichende Wurzel-mtime neben der Ordner-Ausnahme -> sauber"

# (o-f) --list-only der Quelle scheitert oder liefert Unbrauchbares -> FAIL.
#       Die Attrappe greift nur beim Quelldatum-Listing (--list-only mit
#       --files-from), nicht beim Dateizahl-Listing des Berichts.
_FakeL="$_TmpDir/fakebinL"; mkdir -p "$_FakeL"
cat > "$_FakeL/rsync" <<EOF
#!/usr/bin/env bash
_L=0; _F=0; _C=0
for _A in "\$@"; do
    case "\$_A" in
        --list-only) _L=1 ;;
        --files-from=*) _F=1 ;;
        -c) _C=1 ;;
    esac
done
_Mode="\$(cat "$_FakeL/mode")"
if [ "\$_L" = 1 ] && [ "\$_F" = 1 ]; then
    printf '%s\n' "\$@" > "$_FakeL/l.args"
    printf 'TZ=%s LC_ALL=%s\n' "\${TZ:-}" "\${LC_ALL:-}" > "$_FakeL/l.env"
    case "\$_Mode" in
        rc23) "$_RealRsync" "\$@"; exit 23 ;;
        rc23leer) echo "rsync: link_stat failed" >&2; exit 23 ;;
        nurcntrl) printf 'drwxr-xr-x             64 1899/01/01 00:00:00 a\\#001b\n'; exit 0 ;;
        leer) exit 0 ;;
        ohneordner) "$_RealRsync" "\$@" | grep -v ' $_Dir\$'; exit 0 ;;
        doppelt) _O="\$("$_RealRsync" "\$@")"; printf '%s\n' "\$_O"; printf '%s\n' "\$_O" | grep ' $_Dir\$'; exit 0 ;;
        datei) "$_RealRsync" "\$@" | sed 's#^d\(.* $_Dir\)\$#-\1#'; exit 0 ;;
        fremd) "$_RealRsync" "\$@"; printf 'irgendein Text\n'; exit 0 ;;
        kaputt) "$_RealRsync" "\$@" | sed 's#[0-9]*/\([0-9][0-9]/[0-9][0-9] [0-9:]* $_Dir\)\$#xx/\1#'; exit 0 ;;
        jahr*) "$_RealRsync" "\$@" | sed "s#[0-9]*/\([0-9][0-9]/[0-9][0-9] [0-9:]* $_Dir\)\\\$#\${_Mode#jahr}/\1#"; exit 0 ;;
    esac
fi
if [ "\$_C" = 1 ]; then
    case "\$_Mode" in
        cs_ohnedir) "$_RealRsync" "\$@" | grep -v '^\.d\.\.t[.]* $_Dir/\$'; exit 0 ;;
        cs_alsdatei) "$_RealRsync" "\$@" | sed 's#^\.d\(\.\.t[.]* $_Dir/\)\$#.f\1#'; exit 0 ;;
    esac
fi
exec "$_RealRsync" "\$@"
EOF
chmod +x "$_FakeL/rsync"
_RsyncBin="$_FakeL/rsync"

# Gegenprobe: die Attrappe im Durchlauf aendert nichts.
printf 'durch\n' > "$_FakeL/mode"
fx_plain
fx_dir "$_Dir" "$_Y1899" "$_Lo"
rm -f "$_FakeL/l.args" "$_FakeL/l.env"
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "(o-f) Attrappe im Durchlauf: sauber"
t_assert_eq "ja" "$([ -e "$_FakeL/l.args" ] && echo ja || echo nein)" "(o-f) das Quelldatum wird per --list-only gelesen"
t_assert_eq "TZ=UTC LC_ALL=C" "$(cat "$_FakeL/l.env" 2>/dev/null)" "(o-f) --list-only laeuft mit TZ=UTC und LC_ALL=C"
t_assert_eq "1" "$(grep -cx -- "--timeout=$_RsyncTimeout" "$_FakeL/l.args" 2>/dev/null || echo 0)" "(o-f) --list-only traegt --timeout"
_XProto="--protocol=30"
fx_plain
fx_dir "$_Dir" "$_Y1899" "$_Lo"
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "(o-f) mit --protocol=30 sauber"
t_assert_eq "1" "$(grep -cx -- '--protocol=30' "$_FakeL/l.args" 2>/dev/null || echo 0)" "(o-f) --list-only traegt --protocol=30"
_XProto=""
# Nur Datei-Kandidaten: kein Quelldatum-Listing noetig.
fx_reset
rm -f "$_FakeL/l.args"
w2u_verify_step 2>/dev/null
t_assert_eq "sauber" "$_VerifyState" "(o-f) nur Dateien: sauber"
t_assert_eq "nein" "$([ -e "$_FakeL/l.args" ] && echo ja || echo nein)" "(o-f) nur Dateien: kein --list-only"

for _M in rc23 rc23leer leer nurcntrl ohneordner doppelt datei fremd kaputt jahr1950 jahr1901 cs_ohnedir cs_alsdatei; do
    fx_plain
    fx_dir "$_Dir" "$_Y1899" "$_Lo"
    printf '%s\n' "$_M" > "$_FakeL/mode"
    w2u_verify_step 2>/dev/null
    t_assert_eq "befunde" "$_VerifyState" "(o-f) '$_M' -> FAIL"
    t_assert_eq "nein" "$([ -e "$_LogDir/verify-ausnahmen.log" ] && echo ja || echo nein)" "(o-f) '$_M': keine Ausnahmenliste"
    t_assert_contains "$(cat "$_LogDir/verify.log")" "$_Dir/" "(o-f) '$_M': die Ordnerzeile bleibt als Befund"
done
# Jeder Abbruch der Quelldatum-Pruefung nennt einen Grund im verify.log, und
# bei rc != 0 die ersten Zeilen der rsync-Fehlerausgabe (Diagnose auf .104
# ohne Nachlauf per TeamViewer).
for _M in nurcntrl rc23leer; do
    fx_plain
    fx_dir "$_Dir" "$_Y1899" "$_Lo"
    printf '%s\n' "$_M" > "$_FakeL/mode"
    w2u_verify_step 2>/dev/null
    t_assert_contains "$(cat "$_LogDir/verify.log")" "VERIFY: Quelldatum der Ordner mit Klemmdatum" "(o-f) '$_M': Grund steht im verify.log"
done
t_assert_contains "$(cat "$_LogDir/verify.log")" "rsync: link_stat failed" "(o-f) 'rc23leer': rsync-Fehlerausgabe steht im verify.log"

# Obergrenze 15032385535 (APFS kann sie nicht, Attrappe w2u_mtime liefert sie;
# das Quelljahr setzt die --list-only-Attrappe): 2447 -> sauber, 2446 -> FAIL.
for _Case in "jahr2447:sauber" "jahr2446:befunde" "durch:befunde"; do
    fx_plain
    fx_dir "$_Dir" "$_Y2200" 9000000000
    printf '%s\n' "$_Dst/$_Dir" >> "$_HiList"
    printf '%s\n' "${_Case%%:*}" > "$_FakeL/mode"
    w2u_verify_step 2>/dev/null
    t_assert_eq "${_Case#*:}" "$_VerifyState" "(o-c) Ziel 15032385535, Quelle '${_Case%%:*}' -> ${_Case#*:}"
done
t_assert_eq "$_Dir/	$_Hi	ordner" "$(fx_plain; fx_dir "$_Dir" "$_Y2200" 9000000000; printf '%s\n' "$_Dst/$_Dir" >> "$_HiList"; printf 'jahr2447\n' > "$_FakeL/mode"; w2u_verify_step >/dev/null 2>&1; cat "$_LogDir/verify-ausnahmen.log" 2>/dev/null)" "(o-c) Obergrenze in der Ausnahmenliste"
_RsyncBin="$_RealRsync"

# (o-g) Ordnernamen mit Leerzeichen, Umlaut und Glob-Zeichen; daneben ein
#       Geschwister "1", auf das ein ungeschuetztes "[1]" passen wuerde
#       (der Daemon expandiert Globs - nachgemessen).
for _Loc in en_US.UTF-8 C; do
    fx_plain
    mkdir -p "$_Src/Ärzte Brief/[1]" "$_Src/Ärzte Brief/1"
    "$_RealRsync" -rlt "$_SrcUrl/" "$_Dst/" >/dev/null 2>&1
    fx_dir "Ärzte Brief/[1]" "$_Y1899" "$_Lo"
    fx_dir "Ärzte Brief" "$_Y1899" "$_Lo"
    LC_ALL="$_Loc" w2u_verify_step 2>/dev/null
    t_assert_eq "sauber" "$_VerifyState" "(o-g) Umlaut/Leerzeichen/Glob, LC_ALL=$_Loc: sauber"
    t_assert_eq "2" "$(exc_lines)" "(o-g) LC_ALL=$_Loc: 2 Ordner-Ausnahmen"
    t_assert_contains "$(cat "$_LogDir/verify-ausnahmen.log" 2>/dev/null)" "Ärzte Brief/[1]/	$_Lo	ordner" "(o-g) LC_ALL=$_Loc: Name im Klartext, gekennzeichnet"
    # Das Geschwister "1" ist innerhalb des Bereichs: "[1]" auf 1950 -> FAIL,
    # auch wenn ein Glob "1" (Datum heute) treffen koennte.
    fx_dir "Ärzte Brief/[1]" "$_Y1950" "$_Lo"
    LC_ALL="$_Loc" w2u_verify_step 2>/dev/null
    t_assert_eq "befunde" "$_VerifyState" "(o-g) LC_ALL=$_Loc: '[1]' mit Quelle 1950 -> FAIL"
    # und umgekehrt: das Geschwister "1" (selbst eine echte Ausnahme, 1899)
    # darf "[1]" (Quelle 1950) nicht freisprechen
    fx_dir "Ärzte Brief/1" "$_Y1899" "$_Lo"
    LC_ALL="$_Loc" w2u_verify_step 2>/dev/null
    t_assert_eq "befunde" "$_VerifyState" "(o-g) LC_ALL=$_Loc: Geschwister '1' mit 1899 spricht '[1]' nicht frei"
done

# ---------------------------------------------------------------------------
# Ende-zu-Ende ueber main(): "pull.sh --verify-only" als eigener Prozess (ohne
# Attrappe - also nur die echt gesetzte Untergrenze). Exit 0, Hinweis im
# Bericht, und die Ausnahmenliste ueberlebt das Aufraeumen nach PASS.
# ---------------------------------------------------------------------------
fx_reset
while IFS="$(printf '\t')" read -r _P _D _K; do
    [ "$_K" = "hi" ] && set_mtime "$_Dst/$_P" "$_D"
done < "$_Fixture"
_E2eLog="$_TmpDir/e2e-logs"
_Out="$(bash "$_Root/pull.sh" --verify-only --rsync "$_RealRsync" --log-dir "$_E2eLog" --name "$(basename "$_Dst")" "$_SrcUrl" "$(dirname "$_Dst")" 2>&1)"; _Rc=$?
t_assert_rc 0 "$_Rc" "e2e: pull.sh --verify-only mit 5 Klemmdaten endet mit 0"
t_assert_contains "$_Out" "Verify          : OK, 5 Datei(en) mit Datum ausserhalb des Ziel-Dateisystems" "e2e: Bericht nennt die 5 Ausnahmen"
t_assert_contains "$_Out" "ERGEBNIS: PASS" "e2e: ERGEBNIS PASS"
t_assert_eq "5" "$(LC_ALL=C grep -c . "$_E2eLog/verify-ausnahmen.log" 2>/dev/null || echo 0)" "e2e: verify-ausnahmen.log bleibt nach PASS liegen"

t_summary
