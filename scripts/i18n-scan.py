#!/usr/bin/env python3
"""Cerca testi italiani rimasti nel codice, fuori dalle tabelle di traduzione (#93).

Guarda i letterali di stringa nei .zig, saltando commenti, blocchi `test` e diagnostica
(stderr, log, messaggi di panic e di compilazione), che restano in italiano apposta.

Le coppie scritte sul posto, `.{ .it = "…", .en = "…" }`, sono già tradotte.
I dati di prova stanno fra `// i18n-scan: no` e `// i18n-scan: sì`.

  scripts/i18n-scan.py            fallisce se trova qualcosa
  scripts/i18n-scan.py --tutti    elenca ogni letterale con almeno due parole
"""
import os
import re
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src")
TABLES = {"i18n_it.zig", "i18n_en.zig"}
# Strumenti di prova: parlano solo a chi sviluppa.
TOOLS = {"feature_probe.zig", "bench_thumbnails.zig"}
# Non sono testi per l'utente: chiavi di linguaggi, nomi riservati, nomi di file interni.
NOT_TEXT = {"del", "CON", "{s}{c}stampa-{d}.pdf", "stampa-", "{s}{c}aggiornamento"}
TOKEN = re.compile(r'//[^\n]*|\\\\[^\n]*|"(?:[^"\\\n]|\\.)*"|\'(?:[^\'\\\n]|\\.)+\'|[{}();]|@?\w+(?:\.\w+)*')
# Chiamate i cui testi non arrivano all'utente nell'interfaccia.
DIAG = re.compile(r"(^|\.)@?(print|log|panic|warn|info|debug|dbg|note|err|compileError|compileLog|logLine|diag|trace|hwFail)$")
ITALIAN = re.compile(
    r"[àèéìòù]|\b(il|lo|la|gli|le|un|una|uno|di|del|della|dei|delle|dal|dalla|nel|nella|con|per|non|che|"
    r"sono|senza|troppo|trovato|trovata|errore|impossibile|nessun|nessuna|pagina|pagine|cartella|immagine|"
    r"riga|righe|colonna|colonne|foglio|fogli|voce|voci|archivio|formato|memoria|riuscit[ao]|fallit[ao]|"
    r"scaricat[ao]|aggiornamento|annulla|apri|chiudi|cerca|copiat[ao]|copia|salva|stampa|mostra|vertici|"
    r"facce|traccia|durata|anteprima|documento|vuoto|vuota|scaduto|attesa|avanti|indietro|premi|invio|"
    r"elemento|elementi|riprova|disponibile|leggibile|supportato|protetto)\b", re.I)


def literals(text):
    """(riga, letterale, chiamata che lo contiene, in un blocco test)."""
    depth, test_at, pending_test, calls, prev, before = 0, None, False, [], "", ""
    for m in TOKEN.finditer(text):
        t = m.group()
        if t.startswith("//"):
            continue
        if t == "{":
            depth += 1
            if pending_test:
                test_at, pending_test = depth, False
        elif t == "}":
            if test_at == depth:
                test_at = None
            depth -= 1
        elif t == "(":
            calls.append(prev)
        elif t == ")":
            if calls:
                calls.pop()
        elif t == "test" and depth == 0:
            pending_test = True
        elif t[0] == '"' or t.startswith("\\\\"):
            body = t[2:] if t.startswith("\\\\") else t[1:-1]
            yield text.count("\n", 0, m.start()) + 1, body, calls, test_at is not None or pending_test, before in (".it", "it")
        if not t.startswith("//"):
            before, prev = t, t


def main():
    everything = "--tutti" in sys.argv
    found = 0
    for folder, _, files in sorted(os.walk(ROOT)):
        for name in sorted(files):
            if not name.endswith(".zig") or name in TABLES | TOOLS or name.startswith("tests_"):
                continue
            path = os.path.join(folder, name)
            text = open(path, encoding="utf-8").read()
            # Le righe restano, così i numeri non cambiano.
            text = re.sub(r"// i18n-scan: no\n.*?// i18n-scan: sì", lambda m: "\n" * m.group().count("\n"), text, flags=re.S)
            for line, s, calls, in_test, paired in literals(text):
                if in_test or paired or s in NOT_TEXT or any(DIAG.search(c) for c in calls):
                    continue
                if everything:
                    if not re.search(r"\w+[ ,.:'’]+\w", s):
                        continue
                elif not ITALIAN.search(s):
                    continue
                found += 1
                print(f"{os.path.relpath(path, os.path.join(ROOT, '..'))}:{line}: {s}")
    if found and not everything:
        print(f"i18n-scan: {found} testi italiani fuori dalle tabelle")
        sys.exit(1)


main()
