#!/usr/bin/env bash
# Entfernt den DSDT-Override wieder. Die Firmware bleibt unberuehrt.
set -euo pipefail

die() { echo "FEHLER: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "bitte mit sudo starten"

if [ -f /boot/acpi_override ]; then
    rm -f /boot/acpi_override
    echo "==> /boot/acpi_override entfernt"
else
    echo "==> /boot/acpi_override war nicht vorhanden"
fi

if grep -q "GRUB_EARLY_INITRD_LINUX_CUSTOM" /etc/default/grub 2>/dev/null; then
    BACKUP="/etc/default/grub.bak-$(date +%Y%m%d-%H%M%S)"
    cp /etc/default/grub "$BACKUP"
    echo "==> Backup: $BACKUP"
    # Die Zeile und den zugehoerigen Kommentar entfernen.
    sed -i '/# Touchpad-Fix: gepatchte DSDT/d; /^GRUB_EARLY_INITRD_LINUX_CUSTOM=/d' /etc/default/grub
    echo "==> GRUB_EARLY_INITRD_LINUX_CUSTOM entfernt"
fi

update-grub

echo
echo "Fertig. Nach dem naechsten Reboot ist wieder die originale BIOS-DSDT aktiv"
echo "(und das Touchpad entsprechend wieder tot)."
echo
echo "Hinweis: GRUB_TIMEOUT/GRUB_TIMEOUT_STYLE wurden nicht zurueckgesetzt."
echo "Falls gewuenscht, von Hand in /etc/default/grub anpassen."
