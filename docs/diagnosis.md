# Diagnose-Protokoll

Wie die Ursache eingegrenzt wurde — als Vorlage für ähnliche I²C-HID-Fälle.

## Ausgangslage

```
Lenovo IdeaPad Flex 3 11ADA05 (82G4), AMD
Ubuntu 26.04, Kernel 7.0.0-28-generic
BIOS FPCN25WW (05/07/2022)
```

## 1. Ist überhaupt ein Touchpad da?

```sh
cat /proc/bus/input/devices
```

Gefunden wurde nur ein ELAN-Gerät:

```
N: Name="ELAN238E:00 04F3:2A78"
B: PROP=2
B: KEY=400 0 0 0 0 0
```

`PROP=2` ist `INPUT_PROP_DIRECT`, und im KEY-Bitmap ist einzig Bit `0x14A`
(`BTN_TOUCH`) gesetzt. Das ist ein **Touchscreen**, kein Touchpad. Ein
Touchpad hätte `INPUT_PROP_POINTER` und `BTN_TOOL_FINGER`/`BTN_LEFT`.

**Ergebnis:** kein Touchpad-Device vorhanden — also kein Konfigurations-,
sondern ein Enumerierungsproblem.

### Falsche Fährte

```
i8042: PNP: PS/2 appears to have AUX port disabled, if this is incorrect
       please boot with i8042.nopnp
```

Verleitet dazu, `i8042.nopnp` zu probieren. Auf diesem Gerät hängt das
Touchpad aber an I²C, nicht am PS/2-AUX-Port. Die Meldung ist folgenlos.

## 2. Existiert der ACPI-Knoten?

```sh
ls /sys/bus/acpi/devices/ | grep -iE "ELAN|SYNA|MSFT"
#   ELAN238E:00
#   MSFT0001:00      <- Touchpad
```

`MSFT0001` ist die generische ACPI-ID für Precision-Touchpads.

```sh
cat /sys/bus/acpi/devices/MSFT0001:00/{path,status,modalias}
#   \_SB_.I2CD.TPD0
#   15
#   acpi:MSFT0001:PNP0C50:
```

`status = 15` heißt present + enabled + functional. Der `_CID` `PNP0C50`
weist es als I²C-HID-Gerät aus. Es *sollte* also funktionieren.

## 3. Wie wurde es enumeriert?

```sh
readlink -f /sys/bus/acpi/devices/MSFT0001:00/physical_node
#   /sys/devices/platform/AMDI0010:01/MSFT0001:00        <- Platform-Device!

readlink -f /sys/bus/acpi/devices/ELAN238E:00/physical_node
#   /sys/devices/platform/AMDI0010:00/i2c-0/i2c-ELAN238E:00   <- I²C-Client
```

Das ist der Kern: der Touchscreen wurde als **I²C-Client** angelegt, das
Touchpad nur als ressourcenloses **Platform-Device**.

Hintergrund: beim Registrieren eines I²C-Adapters läuft
`i2c_acpi_register_devices()` über die ACPI-Kinder und ruft
`i2c_acpi_get_info()` auf. Findet die Funktion in `_CRS` keine
`I2cSerialBus`-Ressource, wird kein Client erzeugt und der Knoten fällt auf
die Platform-Bus-Enumerierung zurück.

`waiting_for_supplier` war `0` — es wartete also auf nichts, es hatte
schlicht keine Ressourcen.

## 4. Lebt die Hardware?

```sh
i2cdetect -y -r 1
# 10: -- -- -- -- -- 15 -- -- -- -- -- -- -- -- -- --
```

Das Touchpad antwortet auf `i2c-1` an `0x15`. Nicht stromlos, nicht
abgeschaltet — der Kernel spricht es nur nie an. Damit ist auch die
I²C-Adresse für den Patch belegt statt geraten.

Bus-Zuordnung: `AMDI0010:00` → `i2c-0` → ACPI `I2CC` (Touchscreen),
`AMDI0010:01` → `i2c-1` → ACPI `I2CD` (Touchpad).

## 5. Was sagt `_CRS`?

```sh
sudo acpidump -b
iasl -e ssdt*.dat -d dsdt.dat
```

`\_SB.I2CD.TPD0._CRS` fragt den EC nach `TPTY` und hat für keinen anderen
Wert als `0x01`/`0x02` einen Rückgabepfad — siehe README. `ECRD` wiederum
gibt `0` zurück, wenn `ECAV` nicht gesetzt ist.

Und:

```sh
ls /sys/firmware/acpi/tables/ | grep -i ecdt      # leer
```

**Keine ECDT-Tabelle.** Ohne die hat Linux keinen frühen EC-Zugriff. Beim
ACPI-Scan ist `ECAV` noch `0`, `ECRD` liefert `0`, `_CRS` liefert nichts.

Gegenprobe im Bootlog — der EC wird erst deutlich später fertig:

```
[    0.334425] ACPI: \_SB_.PCI0.LPC0.H_EC: Boot DSDT EC used to handle transactions
[    0.385322] ACPI: \_SB_.PCI0.LPC0.H_EC: Boot DSDT EC initialization complete
```

## 6. Verworfene Ansätze

**Laufzeit-Rebind des I²C-Controllers.** Naheliegend, weil der EC im
laufenden System verfügbar ist — ein erneuter Adapter-Scan müsste `_CRS`
neu auswerten:

```sh
echo AMDI0010:01 > /sys/bus/platform/drivers/i2c_designware/unbind
echo AMDI0010:01 > /sys/bus/platform/drivers/i2c_designware/bind
```

Wirkungslos. ACPI hat den Knoten bereits als enumeriert markiert und
überspringt ihn beim erneuten Scan.

**`new_device`-Instanziierung.** `echo hid-over-i2c 0x15 > .../new_device`
erzeugt zwar einen I²C-Client, aber ohne ACPI-Companion. `i2c_hid_acpi`
kommt so nicht an die HID-Deskriptor-Adresse (`_DSM`) und an den GPIO-IRQ.

**BIOS-Downgrade auf FPCN21WW.** Die in Foren übliche Lösung. Erfordert
Windows und ein Firmware-Downgrade — unverhältnismäßig für ein
Software-Problem.

## 7. Die Falle beim Table-Override

Erster Versuch: DSDT gepatcht, kompiliert, als initrd-cpio eingehängt.
Nach dem Reboot:

```
[0.006932] ACPI: DSDT ACPI table found in initrd [kernel/firmware/acpi/dsdt.aml][0x6d61]
[0.007024] ACPI: DSDT 0x00000000B9845000 00703A (v01 LENOVO AMD  00001000 INTL 20180313)
```

Tabelle gefunden (`0x6d61` = unsere 28001 Bytes), aber geladen wurde weiter
die originale (`0x703A` = 28730 Bytes). Die Zeile `Table Upgrade: override`
fehlte, und `/sys/firmware/acpi/tables/DSDT` enthielt unverändert das
Original.

Signature, OEM-ID und OEM-Table-ID stimmten byteweise überein. Die
[Kernel-Doku](https://www.kernel.org/doc/html/latest/admin-guide/acpi/initrd_table_override.html)
nennt die fehlende Bedingung:

> If the table put here matches a platform table (similar Table Signature,
> and similar OEMID, and similar OEM Table ID) **with a more recent OEM
> Revision**, the platform table will be upgraded by this table.

Die OEM-Revision muss **höher** sein. Sie stand unverändert auf
`0x00001000`. Nach `0x00001000` → `0x00002000` im `DefinitionBlock`:

```
[0.006744] ACPI: Table Upgrade: override [DSDT-LENOVO-     AMD]
```

Der Fehlerfall ist tückisch, weil er still ist: die `found in initrd`-Meldung
erscheint, sie kommt im Kernel sogar erst *nach* bestandener
Checksummenprüfung — die Tabelle ist also nachweislich gültig und wird
trotzdem verworfen.

## 8. Endzustand

```
$ sudo dmesg | grep -i "table upgrade"
ACPI: Table Upgrade: override [DSDT-LENOVO-     AMD]

$ ls /sys/bus/i2c/devices/ | grep -i msft
i2c-MSFT0001:00

$ grep -A6 MSFT0001 /proc/bus/input/devices
N: Name="MSFT0001:00 04F3:3072 Touchpad"
S: Sysfs=/devices/platform/AMDI0010:01/i2c-1/i2c-MSFT0001:00/0018:04F3:3072.0001/input/input15
B: PROP=5
B: EV=1b
B: ABS=2e0800000000003
```

`PROP=5` = `INPUT_PROP_POINTER | INPUT_PROP_BUTTONPAD` — als Clickpad
erkannt. libinput aktiviert Tap-to-Click, Zwei-Finger-Scroll und Gesten
daraufhin ohne weitere Konfiguration.
