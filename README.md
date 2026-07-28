# Lenovo IdeaPad Flex 3 11ADA05 — Touchpad-Fix für Linux

DSDT-Override, der das Touchpad (ELAN `04F3:3072`, ACPI `MSFT0001`) auf dem
Lenovo IdeaPad Flex 3 11ADA05 unter Linux zum Laufen bringt.

Verifiziert auf **Ubuntu 26.04, Kernel 7.0.0-28-generic, BIOS FPCN25WW**.

---

## Symptom

Das Touchpad fehlt vollständig — kein Input-Device, kein Eintrag in
`libinput list-devices`, nichts in `/proc/bus/input/devices`. Unter Windows
funktioniert es. Der Touchscreen desselben Geräts läuft unter Linux problemlos.

Betroffen sind BIOS-Versionen ab **FPCN24WW**. In Foren kursiert als einzige
Lösung ein BIOS-Downgrade auf FPCN21WW (inklusive Windows-Neuinstallation).
Dieser Fix braucht das nicht.

## Ursache

Der ACPI-Knoten des Touchpads (`\_SB.I2CD.TPD0`) fragt in `_CRS` den
Embedded Controller nach dem Touchpad-Typ:

```asl
Method (_CRS, 0, NotSerialized)
{
    Name (SBFG, ResourceTemplate () { GpioInt (...) { 0x0009 } })

    If ((^^^PCI0.LPC0.H_EC.ECRD (RefOf (^^^PCI0.LPC0.H_EC.TPTY)) == 0x01))
    {   /* ELAN:    I2C 0x15 */ Return (ConcatenateResTemplate (SBFB, SBFG)) }

    If ((^^^PCI0.LPC0.H_EC.ECRD (RefOf (^^^PCI0.LPC0.H_EC.TPTY)) == 0x02))
    {   /* Variante: I2C 0x2C */ Return (ConcatenateResTemplate (SBFC, SBFG)) }

    /* kein Fallback — liefert bei jedem anderen Wert NICHTS */
}
```

`ECRD` gibt `0` zurück, solange der EC nicht verfügbar ist:

```asl
Method (ECRD, 1, Serialized)
{
    Local0 = Acquire (ECMT, 0x03E8)
    If ((Local0 == Zero)) {
        If (ECAV) { Local1 = DerefOf (Arg0); Release (ECMT); Return (Local1) }
        Else      { Release (ECMT) }
    }
    Return (0x00)          /* ← EC nicht bereit */
}
```

Die Firmware liefert **keine ECDT-Tabelle**. Linux hat damit keinen frühen
EC-Zugriff. Beim ACPI-Namespace-Scan ist `ECAV` noch nicht gesetzt, `ECRD`
liefert `0`, `_CRS` trifft weder `0x01` noch `0x02` und fällt ohne Rückgabe
durch. Ergebnis: keine `I2cSerialBus`-Ressource → `i2c_acpi_get_info()`
scheitert → es wird nie ein I²C-Client erzeugt. Der Knoten landet stattdessen
als ressourcenloses **Platform-Device** unter `/sys/devices/platform/AMDI0010:01/`.

`_STA` gibt derweil unbedingt `0x0F` zurück — das Gerät meldet sich also als
„vorhanden und funktionsfähig", obwohl es keine Ressourcen hat. Diese
Kombination macht die Diagnose verwirrend.

Zum Vergleich: der funktionierende Touchscreen `\_SB.I2CC.TPL1` benutzt
**statische** `Name (SBFB, ...)`-Templates ohne EC-Abfrage.

### Warum es unter Windows läuft

Reines Timing. Windows wertet `_CRS` zu einem Zeitpunkt aus, an dem der EC
bereits verfügbar ist. Die Firmware ist gegen dieses Verhalten getestet, nicht
gegen die Linux-Reihenfolge.

## Der Fix

Zwei Methoden in `TPD0` verlieren ihre EC-Abhängigkeit:

| Methode | Änderung |
|---|---|
| `_CRS` | Gibt bedingungslos `I2cSerialBusV2 (0x0015, ..., "\_SB.I2CD")` + `GpioInt` Pin `0x0009` zurück |
| `_DSM` Fn 1 | Gibt bedingungslos `0x01` zurück (HID-Deskriptor-Registeradresse) |

Zusätzlich wird die **OEM-Revision** der DSDT von `0x00001000` auf `0x00002000`
angehoben. Das ist zwingend: der Kernel wendet einen Table-Override nur an,
wenn Signature, OEM-ID und OEM-Table-ID übereinstimmen **und die OEM-Revision
höher ist**. Ohne den Bump wird die Tabelle geladen, aber stillschweigend
verworfen — man sieht dann zwar `ACPI table found in initrd`, aber nie
`Table Upgrade: override`.

Die Adresse `0x15` ist nicht geraten, sondern gemessen:

```
$ i2cdetect -y -r 1
10: -- -- -- -- -- 15 -- -- -- -- -- -- -- -- -- --
```

## Installation

### Variante A — aus den eigenen ACPI-Tabellen bauen (empfohlen)

Baut den Patch aus der DSDT **dieses** Rechners. Robust gegen abweichende
BIOS-Versionen, solange die Struktur von `TPD0` gleich bleibt.

```sh
sudo ./scripts/build.sh      # dumpen, patchen, kompilieren -> build/acpi_override
sudo ./scripts/install.sh    # nach /boot kopieren, GRUB konfigurieren
sudo reboot
```

### Variante B — vorgebautes Image

Nur für **BIOS FPCN25WW**. Bei anderer BIOS-Version Variante A benutzen.

```sh
sudo ./scripts/install.sh --prebuilt
sudo reboot
```

## Verifikation

Nach dem Reboot:

```sh
sudo dmesg | grep -i "table upgrade"
#   ACPI: Table Upgrade: override [DSDT-LENOVO-     AMD]

ls /sys/bus/i2c/devices/ | grep -i msft
#   i2c-MSFT0001:00

grep -A6 "MSFT0001" /proc/bus/input/devices | grep Name
#   N: Name="MSFT0001:00 04F3:3072 Touchpad"
```

`PROP=5` im Input-Device bedeutet `INPUT_PROP_POINTER` + `INPUT_PROP_BUTTONPAD`
— das Touchpad wird korrekt als Clickpad erkannt, libinput aktiviert damit
Tap-to-Click, Zwei-Finger-Scroll und Gesten von selbst.

## Deinstallation

```sh
sudo ./scripts/uninstall.sh
sudo reboot
```

Entfernt `/boot/acpi_override` und den GRUB-Eintrag. Die Firmware bleibt
unangetastet — dieser Fix schreibt **nichts** ins BIOS.

## Wenn der Rechner nicht mehr bootet

Der Override betrifft alle GRUB-Einträge. Zur Sicherheit setzt `install.sh`
`GRUB_TIMEOUT` auf mindestens 5 Sekunden, damit das Menü erreichbar bleibt.

1. Im GRUB-Menü den Eintrag markieren, **`e`** drücken
2. In der `initrd`-Zeile `/boot/acpi_override ` löschen (nur das)
3. **`Strg+X`** bootet einmalig ohne Override
4. Danach `sudo ./scripts/uninstall.sh`

## Einschränkungen

- Die ELAN-Variante (`TPTY == 1`, I²C `0x15`) ist **fest verdrahtet**. Geräte
  mit der zweiten Variante (`TPTY == 2`, I²C `0x2C`) brauchen einen angepassten
  Patch — `i2cdetect -y -r 1` zeigt, welche verbaut ist.
- Bei Secure Boot oder aktivem Kernel-Lockdown wird der Table-Override vom
  Kernel blockiert. Prüfen mit `mokutil --sb-state` und
  `cat /sys/kernel/security/lockdown`.
- Ein BIOS-Update kann die DSDT ändern. Dann Variante A neu ausführen.
- Der Fix überlebt Kernel-Updates: `GRUB_EARLY_INITRD_LINUX_CUSTOM` hängt den
  Override automatisch an jeden neuen Eintrag.

## Hintergrund

- [Kernel-Doku: Upgrading ACPI tables via initrd](https://www.kernel.org/doc/html/latest/admin-guide/acpi/initrd_table_override.html)
- [linux-input: I2C MSFT0001 (04F3:3072) touchpad is not recognized](https://www.spinics.net/lists/linux-input/msg75085.html)
- [Launchpad #1947417 — Touchpad not recognized after BIOS update](https://bugs.launchpad.net/ubuntu/+bug/1947417)
- [Arch Forums — Touchpad not working (Flex 3)](https://bbs.archlinux.org/viewtopic.php?id=270444)

Ausführliche Diagnose: [`docs/diagnosis.md`](docs/diagnosis.md)
