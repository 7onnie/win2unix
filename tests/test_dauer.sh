#!/usr/bin/env bash
# Abschlussbericht: Dauer lesbar statt "58479 s".
set -uo pipefail
_Here="$(cd "$(dirname "$0")" && pwd)"
_Root="$(cd "$_Here/.." && pwd)"
. "$_Here/lib/testlib.sh"

W2U_LIB_ONLY=1 . "$_Root/pull.sh"

t_assert_eq "0 Sek."                    "$(w2u_fmt_dur 0)"      "0 Sekunden"
t_assert_eq "42 Sek."                   "$(w2u_fmt_dur 42)"     "unter einer Minute"
t_assert_eq "1 Min. 5 Sek."             "$(w2u_fmt_dur 65)"     "Minuten und Sekunden"
t_assert_eq "16 Std. 14 Min."           "$(w2u_fmt_dur 58479)"  "Stunden ohne Sekunden"
t_assert_eq "1 Std. 0 Min."             "$(w2u_fmt_dur 3600)"   "volle Stunde"
t_assert_eq "1 Tag 3 Std. 5 Min."       "$(w2u_fmt_dur 97500)"  "ein Tag"
t_assert_eq "2 Tage 0 Std. 0 Min."      "$(w2u_fmt_dur 172800)" "mehrere Tage"

t_summary
