#!/usr/bin/env python3
"""Zeigt eine Datei zeilenweise: links Hex, rechts der Text."""
import argparse
import sys

RED, OFF = "\033[1;31m", "\033[0m"
SYMBOLS = {"\t": "→", "\r": "␍", "\n": "⏎"}


def cell(char, color):
    """Liefert (Bytes, Hex-Darstellung, Anzeigezeichen) für ein Zeichen."""
    raw = char.encode("utf-8", "surrogateescape")
    hexed = raw.hex(" ")
    shown = SYMBOLS.get(char, char if char.isprintable() else "·")
    # auffällig: alles außer druckbarem ASCII, Tab und Zeilenumbruch
    if color and not (" " <= char <= "~" or char in "\t\n"):
        hexed, shown = RED + hexed + OFF, RED + shown + OFF
    return len(raw), hexed, shown


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("datei")
    parser.add_argument("-w", "--width", type=int, default=48,
                        help="Bytes pro Ausgabezeile (Standard: 48)")
    args = parser.parse_args()
    if args.width < 4:
        parser.error("--width muss mindestens 4 sein")
    color = sys.stdout.isatty()

    def emit(number, hexes, text, used):
        padding = " " * (args.width * 3 - (used * 3 - 1))
        print(f"{number:>4}  {' '.join(hexes)}{padding}| {''.join(text)}")

    if args.datei == "-":
        args.datei = "/dev/stdin"

    with open(args.datei, "rb") as f:
        for number, line in enumerate(f, 1):
            label, hexes, text, used = number, [], [], 0
            for char in line.decode("utf-8", "surrogateescape"):
                size, hexed, shown = cell(char, color)
                if used + size > args.width:  # lange Zeile umbrechen
                    emit(label, hexes, text, used)
                    label, hexes, text, used = "", [], [], 0
                hexes.append(hexed)
                text.append(shown)
                used += size
            emit(label, hexes, text, used)


if __name__ == "__main__":
    main()
