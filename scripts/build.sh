#!/usr/bin/env bash
# Baut den DSDT-Override aus den ACPI-Tabellen DIESES Rechners.
# Ergebnis: build/acpi_override  (cpio fuer initrd) und build/dsdt.aml
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$REPO/build"

die() { echo "FEHLER: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "bitte mit sudo starten"

# --- Abhaengigkeiten -------------------------------------------------------
for t in iasl acpidump cpio; do
    command -v "$t" >/dev/null 2>&1 || die "'$t' fehlt. Installieren mit: apt install acpica-tools cpio"
done

rm -rf "$BUILD"; mkdir -p "$BUILD/tables"
cd "$BUILD/tables"

# --- 1. Tabellen dumpen ----------------------------------------------------
echo "==> ACPI-Tabellen dumpen"
acpidump -b >/dev/null 2>&1
[ -f dsdt.dat ] || die "acpidump hat keine dsdt.dat erzeugt"

# --- 2. Dekompilieren (SSDTs als Externals, sonst unaufloesbare Referenzen) -
echo "==> DSDT dekompilieren"
iasl -e ssdt*.dat -d dsdt.dat >/dev/null 2>&1 || true
[ -f dsdt.dsl ] || die "Dekompilieren fehlgeschlagen"

cp dsdt.dsl "$BUILD/dsdt-orig.dsl"

# --- 3. Patchen ------------------------------------------------------------
echo "==> TPD0 patchen"
python3 - "$BUILD/tables/dsdt.dsl" <<'PY'
import re, sys

path = sys.argv[1]
src  = open(path, encoding='utf-8', errors='surrogateescape').read()

# --- TPD0-Block isolieren --------------------------------------------------
# Ersetzungen nur innerhalb des Geraeteblocks, damit gleichartige Muster in
# anderen Geraeten nicht versehentlich getroffen werden.
start = src.find("        Device (TPD0)")
if start < 0:
    sys.exit("FEHLER: 'Device (TPD0)' nicht in der DSDT gefunden")

i, depth, end = src.index("{", start), 0, -1
while i < len(src):
    if src[i] == "{":
        depth += 1
    elif src[i] == "}":
        depth -= 1
        if depth == 0:
            end = i + 1
            break
    i += 1
if end < 0:
    sys.exit("FEHLER: TPD0-Block nicht geschlossen - kaputte Dekompilierung?")

block = src[start:end]

# _DSM Funktion 1: HID-Deskriptor-Registeradresse fest auf 0x01.
old_dsm = r"""                        Case (0x01)
                        {
                            If ((^^^PCI0.LPC0.H_EC.ECRD (RefOf (^^^PCI0.LPC0.H_EC.TPTY)) == 0x01))
                            {
                                Return (0x01)
                            }

                            If ((^^^PCI0.LPC0.H_EC.ECRD (RefOf (^^^PCI0.LPC0.H_EC.TPTY)) == 0x02))
                            {
                                Return (0x20)
                            }
                        }"""
new_dsm = r"""                        Case (0x01)
                        {
                            Return (0x01)
                        }"""

# _CRS: I2cSerialBus + GpioInt bedingungslos zurueckgeben (ELAN-Variante, 0x15).
old_crs = r"""                If ((^^^PCI0.LPC0.H_EC.ECRD (RefOf (^^^PCI0.LPC0.H_EC.TPTY)) == 0x01))
                {
                    Name (SBFB, ResourceTemplate ()
                    {
                        I2cSerialBusV2 (0x0015, ControllerInitiated, 0x00061A80,
                            AddressingMode7Bit, "\\_SB.I2CD",
                            0x00, ResourceConsumer, , Exclusive,
                            )
                    })
                    Return (ConcatenateResTemplate (SBFB, SBFG))
                }

                If ((^^^PCI0.LPC0.H_EC.ECRD (RefOf (^^^PCI0.LPC0.H_EC.TPTY)) == 0x02))
                {
                    Name (SBFC, ResourceTemplate ()
                    {
                        I2cSerialBusV2 (0x002C, ControllerInitiated, 0x00061A80,
                            AddressingMode7Bit, "\\_SB.I2CD",
                            0x00, ResourceConsumer, , Exclusive,
                            )
                    })
                    Return (ConcatenateResTemplate (SBFC, SBFG))
                }"""
new_crs = r"""                Name (SBFB, ResourceTemplate ()
                {
                    I2cSerialBusV2 (0x0015, ControllerInitiated, 0x00061A80,
                        AddressingMode7Bit, "\\_SB.I2CD",
                        0x00, ResourceConsumer, , Exclusive,
                        )
                })
                Return (ConcatenateResTemplate (SBFB, SBFG))"""

# Die EC-Referenz ist das Unterscheidungsmerkmal zwischen Original und Patch.
# Auf sie zu pruefen ist robuster als ein Vergleich mit dem gepatchten Text:
# iasl normalisiert beim Rueckuebersetzen 0x00/0x01 zu Zero/One, ein
# Textvergleich wuerde daran scheitern.
if "TPTY" in block:
    for name, old, new in (("_DSM", old_dsm, new_dsm), ("_CRS", old_crs, new_crs)):
        n = block.count(old)
        if n != 1:
            sys.exit(f"FEHLER: {name}-Muster {n}x in TPD0 gefunden (erwartet: 1). "
                     f"Abweichende BIOS-Version? Patch von Hand pruefen.")
        block = block.replace(old, new)
        print(f"    {name} gepatcht")

    if "TPTY" in block:
        sys.exit("FEHLER: TPD0 enthaelt nach dem Patchen noch TPTY-Referenzen")
else:
    # Tritt auf, wenn dieser Rechner bereits mit aktivem Override laeuft:
    # acpidump liefert dann die bereits gepatchte Tabelle.
    if "I2cSerialBusV2 (0x0015" not in block:
        sys.exit("FEHLER: TPD0 hat keine EC-Abhaengigkeit, aber auch keine "
                 "I2C-Ressource 0x15. Unbekannte BIOS-Variante.")
    print("    TPD0 war bereits gepatcht (Override aktiv) - unveraendert uebernommen")
    print("    HINWEIS: fuer einen Build aus der originalen BIOS-DSDT vorher")
    print("             'sudo ./scripts/uninstall.sh' + Reboot ausfuehren.")

src = src[:start] + block + src[end:]

# OEM-Revision anheben. Zwingend: der Kernel wendet den Override nur an, wenn
# die Revision hoeher ist als die der Original-Tabelle.
m = re.search(r'(DefinitionBlock \("", "DSDT", \d+, "[^"]*", "[^"]*", )(0x[0-9A-Fa-f]+)(\))', src)
if not m:
    sys.exit("FEHLER: DefinitionBlock-Zeile nicht gefunden")
old_rev = int(m.group(2), 16)
new_rev = old_rev + 0x1000
src = src[:m.start()] + m.group(1) + f"0x{new_rev:08X}" + m.group(3) + src[m.end():]

open(path, 'w', encoding='utf-8', errors='surrogateescape').write(src)
print(f"    OEM-Revision 0x{old_rev:08X} -> 0x{new_rev:08X}")
PY

# --- 4. Kompilieren --------------------------------------------------------
echo "==> Kompilieren"
COMPILE_LOG="$(iasl -tc dsdt.dsl 2>&1)"
echo "$COMPILE_LOG" | grep -E "Compilation successful|Error" || true
echo "$COMPILE_LOG" | grep -q "0 Errors" || die "Kompilieren fehlgeschlagen"
[ -f dsdt.aml ] || die "keine dsdt.aml erzeugt"

# --- 5. Gegenprobe ---------------------------------------------------------
echo "==> Gegenprobe"
rm -rf "$BUILD/verify"; mkdir -p "$BUILD/verify"
cp dsdt.aml "$BUILD/verify/"
( cd "$BUILD/verify" && iasl -d dsdt.aml >/dev/null 2>&1 )
if sed -n '/Device (TPD0)/,/^        }$/p' "$BUILD/verify/dsdt.dsl" | grep -q TPTY; then
    die "TPD0 enthaelt noch TPTY-Referenzen - Patch unvollstaendig"
fi
echo "    OK: keine EC-Abhaengigkeit mehr in TPD0"

# --- 6. cpio bauen ---------------------------------------------------------
echo "==> initrd-cpio bauen"
rm -rf "$BUILD/cpio"; mkdir -p "$BUILD/cpio/kernel/firmware/acpi"
cp dsdt.aml "$BUILD/cpio/kernel/firmware/acpi/dsdt.aml"
( cd "$BUILD/cpio" && find kernel | cpio -H newc --create 2>/dev/null ) > "$BUILD/acpi_override"
cp dsdt.aml "$BUILD/dsdt.aml"

# Artefakte dem aufrufenden Benutzer zurueckgeben, nicht root.
if [ -n "${SUDO_UID:-}" ] && [ -n "${SUDO_GID:-}" ]; then
    chown -R "$SUDO_UID:$SUDO_GID" "$BUILD"
fi

echo
echo "Fertig:"
echo "  $BUILD/acpi_override   ($(stat -c%s "$BUILD/acpi_override") bytes)"
echo "  $BUILD/dsdt.aml        ($(stat -c%s "$BUILD/dsdt.aml") bytes)"
echo
echo "Weiter mit:  sudo $REPO/scripts/install.sh"
