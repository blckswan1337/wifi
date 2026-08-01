bash <<'BLCKSWAN'
set -Eeuo pipefail

LOG="/tmp/blckswan-rtl8912au-setup.log"
exec > >(tee -a "$LOG") 2>&1

ok()   { printf '\n\033[1;32m[✓]\033[0m %s\n' "$*"; }
info() { printf '\n\033[1;36m[→]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[✗]\033[0m %s\n' "$*" >&2; exit 1; }

echo '╭────────────────────────────────────────────╮'
echo '│ BLCKSWAN RTL8912AU MONITOR MODE INSTALLER  │'
echo '│ 0bda:8912 · rtw89_8922au · Debian          │'
echo '╰────────────────────────────────────────────╯'
echo
echo 'Task 1: sjekk maskinvare og kjerne'
echo 'Task 2: installer verktøy og byggeverktøy'
echo 'Task 3: bygg RTL8912AU-driver med DKMS'
echo 'Task 4: installer firmware og last driver'
echo 'Task 5: aktiver blckmon og test injection'

sudo -v

info "Kontrollerer USB-adapter"
lsusb -d 0bda:8912 >/dev/null ||
    die "Fant ikke 0bda:8912. Koble inn adapteren og kjør blokken igjen."

KERNEL_FULL="$(uname -r)"
KERNEL_BASE="${KERNEL_FULL%%-*}"

dpkg --compare-versions "$KERNEL_BASE" ge 6.6 ||
    die "Kjerne $KERNEL_FULL er for gammel. rtw89-driveren krever minst 6.6."

ok "Fant Realtek 0bda:8912 på Linux $KERNEL_FULL"

info "Installerer nødvendige Debian-pakker"
sudo apt-get update
sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y \
    git ca-certificates build-essential dkms \
    "linux-headers-$(uname -r)" \
    libelf-dev bc \
    iw rfkill aircrack-ng usbutils ethtool mokutil

rfkill unblock wifi || true
sudo iw reg set NO || true

SRC="$HOME/.local/src/rtw89"
mkdir -p "$(dirname "$SRC")"

info "Henter oppdatert rtw89-driver"
if [[ -d "$SRC/.git" ]]; then
    git -C "$SRC" fetch --depth=1 origin main
    git -C "$SRC" reset --hard origin/main
else
    rm -rf "$SRC"
    git clone --depth=1 https://github.com/morrownr/rtw89.git "$SRC"
fi

cd "$SRC"

info "Fjerner eventuelle gamle, kolliderende rtw89-varianter"
sudo make cleanup_target_system || true

PKG="$(awk -F'"' '/PACKAGE_NAME/{print $2; exit}' dkms.conf)"
VER="$(awk -F'"' '/PACKAGE_VERSION/{print $2; exit}' dkms.conf)"

[[ -n "$PKG" && -n "$VER" ]] ||
    die "Kunne ikke lese DKMS-versjonen fra dkms.conf."

sudo dkms remove "$PKG/$VER" --all >/dev/null 2>&1 || true

info "Bygger og installerer $PKG/$VER"
sudo dkms install "$PWD"
sudo make install_fw
sudo install -m 0644 rtw89.conf /etc/modprobe.d/rtw89.conf
sudo depmod -a

MOD="$(
    find "/lib/modules/$(uname -r)" -type f \
        \( -name 'rtw89_8922au_git.ko*' -o -name 'rtw89_8922au.ko*' \) \
        -printf '%f\n' 2>/dev/null |
    sed 's/\.ko.*//' |
    head -n1
)"

[[ -n "$MOD" ]] ||
    die "Fant ikke ferdigbygget 8922AU-kjernemodul."

info "Laster kjernemodulen $MOD"
if ! sudo modprobe "$MOD"; then
    if mokutil --sb-state 2>/dev/null | grep -qi enabled; then
        echo
        echo "Secure Boot blokkerer trolig DKMS-modulen."
        echo "Importer nøkkelen, restart manuelt og kjør blokken igjen:"
        echo
        echo "  sudo mokutil --import /var/lib/dkms/mok.pub"
        echo
    fi
    exit 1
fi

sudo udevadm trigger --subsystem-match=usb --action=add || true
sudo udevadm settle --timeout=15 || true

info "Lager monitor mode-kommandoer"

sudo tee /usr/local/sbin/blckmon-on >/dev/null <<'MONON'
#!/usr/bin/env bash
set -Eeuo pipefail

[[ $EUID -eq 0 ]] || {
    echo "Kjør med sudo: sudo blckmon-on"
    exit 1
}

CHANNEL="${CHANNEL:-6}"
MON="blckmon"
STATE="/run/blckmon.original"

iw dev "$MON" info >/dev/null 2>&1 && {
    echo "$MON er allerede aktiv:"
    iw dev "$MON" info
    exit 0
}

IFACE=""

while read -r candidate; do
    DRIVER="$(
        ethtool -i "$candidate" 2>/dev/null |
        awk '$1 == "driver:" {print $2}'
    )"

    case "$DRIVER" in
        rtw89_8922au|rtw89_8922au_git)
            IFACE="$candidate"
            break
            ;;
    esac
done < <(iw dev | awk '$1 == "Interface" {print $2}')

[[ -n "$IFACE" ]] || {
    echo "Fant ingen nettverksinterface med rtw89_8922au."
    echo "Trekk ut og sett inn USB-adapteren, og prøv igjen."
    exit 1
}

printf '%s\n' "$IFACE" > "$STATE"

command -v nmcli >/dev/null 2>&1 &&
    nmcli device set "$IFACE" managed no >/dev/null 2>&1 || true

systemctl stop "wpa_supplicant@${IFACE}.service" >/dev/null 2>&1 || true

rfkill unblock wifi || true
iw reg set NO || true

ip link set "$IFACE" down
iw dev "$IFACE" set type monitor
ip link set "$IFACE" name "$MON"
ip link set "$MON" up

if ! iw dev "$MON" set channel "$CHANNEL" 2>/dev/null; then
    echo "Kunne ikke velge kanal $CHANNEL. Monitor mode er likevel aktiv."
fi

echo
echo "Monitor mode aktiv:"
iw dev "$MON" info
MONON

sudo tee /usr/local/sbin/blckmon-off >/dev/null <<'MONOFF'
#!/usr/bin/env bash
set -Eeuo pipefail

[[ $EUID -eq 0 ]] || {
    echo "Kjør med sudo: sudo blckmon-off"
    exit 1
}

MON="blckmon"
STATE="/run/blckmon.original"

iw dev "$MON" info >/dev/null 2>&1 || {
    echo "$MON finnes ikke. Ingenting å slå av."
    exit 0
}

ORIGINAL="$(cat "$STATE" 2>/dev/null || printf 'wlan8912')"

ip link set "$MON" down
iw dev "$MON" set type managed
ip link set "$MON" name "$ORIGINAL"
ip link set "$ORIGINAL" up

command -v nmcli >/dev/null 2>&1 && {
    nmcli device set "$ORIGINAL" managed yes >/dev/null 2>&1 || true
    nmcli device connect "$ORIGINAL" >/dev/null 2>&1 || true
}

rm -f "$STATE"

echo "Managed mode gjenopprettet som: $ORIGINAL"
MONOFF

sudo chmod 0755 /usr/local/sbin/blckmon-on \
                /usr/local/sbin/blckmon-off

info "Aktiverer monitor mode på kanal 6"
sudo /usr/local/sbin/blckmon-on

echo
echo '──────────────────────────────────────────────'
echo ' DRIVER'
echo '──────────────────────────────────────────────'
modinfo "$MOD" | grep -E '^(filename|version|description):' || true
echo
sudo ethtool -i blckmon || true

echo
echo '──────────────────────────────────────────────'
echo ' PACKET-INJECTION TEST'
echo '──────────────────────────────────────────────'
echo "Sender bare Aircrack-ng sin innebygde test på valgt kanal."
echo

set +e
sudo timeout 30s aireplay-ng --test blckmon
TEST_RC=$?
set -e

echo
if [[ $TEST_RC -eq 0 ]]; then
    ok "Injection-test fullført uten feil."
else
    echo "[!] Testen ga kode $TEST_RC."
    echo "    Det betyr ikke nødvendigvis at injection mangler."
    echo "    Det kan ganske enkelt mangle et aksesspunkt på kanal 6."
fi

echo
echo 'Kommandoer:'
echo '  sudo blckmon-on'
echo '  sudo env CHANNEL=36 blckmon-on'
echo '  sudo airodump-ng blckmon'
echo '  sudo aireplay-ng --test blckmon'
echo '  sudo blckmon-off'
echo
echo "Logg: $LOG"
BLCKSWAN
