#!/usr/bin/env bash
# Installiert den DSDT-Override nach /boot und haengt ihn per GRUB an jeden
# initrd-Eintrag. Ueberlebt Kernel-Updates.
#
#   sudo ./install.sh              # benutzt build/acpi_override (siehe build.sh)
#   sudo ./install.sh --prebuilt   # benutzt prebuilt/acpi_override (nur BIOS FPCN25WW)
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() { echo "FEHLER: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "bitte mit sudo starten"

SRC="$REPO/build/acpi_override"
if [ "${1:-}" = "--prebuilt" ]; then
    SRC="$REPO/prebuilt/acpi_override"
    BIOS="$(cat /sys/class/dmi/id/bios_version 2>/dev/null || echo unbekannt)"
    if [ "$BIOS" != "FPCN25WW" ]; then
        echo "WARNUNG: prebuilt ist fuer BIOS FPCN25WW gebaut, hier laeuft '$BIOS'."
        echo "         Besser: sudo ./scripts/build.sh (baut aus den eigenen Tabellen)"
        printf "Trotzdem fortfahren? [j/N] "
        read -r a; [ "$a" = "j" ] || exit 1
    fi
fi
[ -f "$SRC" ] || die "$SRC nicht gefunden. Erst 'sudo ./scripts/build.sh' ausfuehren."

# --- Vorbedingungen pruefen ------------------------------------------------
if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    die "Secure Boot ist aktiv - der Kernel blockiert ACPI-Table-Overrides. Erst im BIOS deaktivieren."
fi
if [ -r /sys/kernel/security/lockdown ] && ! grep -q "\[none\]" /sys/kernel/security/lockdown; then
    die "Kernel-Lockdown ist aktiv - ACPI-Table-Overrides sind gesperrt."
fi
if ! grep -q "^CONFIG_ACPI_TABLE_UPGRADE=y" "/boot/config-$(uname -r)" 2>/dev/null; then
    echo "WARNUNG: CONFIG_ACPI_TABLE_UPGRADE nicht als =y gefunden - Override greift moeglicherweise nicht."
fi

# --- Installieren ----------------------------------------------------------
install -m 0644 -o root -g root "$SRC" /boot/acpi_override
echo "==> /boot/acpi_override installiert ($(stat -c%s /boot/acpi_override) bytes)"

# --- GRUB ------------------------------------------------------------------
BACKUP="/etc/default/grub.bak-$(date +%Y%m%d-%H%M%S)"
cp /etc/default/grub "$BACKUP"
echo "==> Backup: $BACKUP"

python3 - <<'PY'
import re
p = '/etc/default/grub'
s = open(p).read()

# Override an jeden initrd-Eintrag haengen.
if 'GRUB_EARLY_INITRD_LINUX_CUSTOM' in s:
    s = re.sub(r'^GRUB_EARLY_INITRD_LINUX_CUSTOM=.*$',
               'GRUB_EARLY_INITRD_LINUX_CUSTOM="acpi_override"', s, flags=re.M)
else:
    s += ('\n# Touchpad-Fix: gepatchte DSDT (TPD0/_CRS ohne EC-Abhaengigkeit)\n'
          'GRUB_EARLY_INITRD_LINUX_CUSTOM="acpi_override"\n')

# Sicherheitsnetz: Menue muss erreichbar bleiben, falls der Override den Boot stoert.
m = re.search(r'^GRUB_TIMEOUT=(\d+)', s, flags=re.M)
if m and int(m.group(1)) < 5:
    s = re.sub(r'^GRUB_TIMEOUT=\d+', 'GRUB_TIMEOUT=5', s, flags=re.M)
    print("    GRUB_TIMEOUT auf 5 gesetzt (Recovery-Fenster)")
s = re.sub(r'^GRUB_TIMEOUT_STYLE=hidden', 'GRUB_TIMEOUT_STYLE=menu', s, flags=re.M)

open(p, 'w').write(s)
print("    GRUB_EARLY_INITRD_LINUX_CUSTOM gesetzt")
PY

update-grub

echo
echo "==> Kontrolle"
grep -E "^\s*initrd" /boot/grub/grub.cfg | head -3

cat <<'EOF'

Fertig. Jetzt neu starten.

Danach pruefen:
  sudo dmesg | grep -i "table upgrade"
  ls /sys/bus/i2c/devices/ | grep -i msft

Falls der Boot haengt: im GRUB-Menue 'e' druecken, '/boot/acpi_override '
aus der initrd-Zeile loeschen, Strg+X. Danach ./scripts/uninstall.sh
EOF
