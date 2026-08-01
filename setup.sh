bash <<'BLCKSWAN'
set -Eeuo pipefail

LOG="/tmp/blckswan-realtek-wifi.log"
exec > >(tee -a "$LOG") 2>&1

ok()   { printf '\n\033[1;32m[✓]\033[0m %s\n' "$*"; }
info() { printf '\n\033[1;36m[→]\033[0m %s\n' "$*"; }
warn() { printf '\n\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[✗]\033[0m %s\n' "$*" >&2; exit 1; }

echo '╭──────────────────────────────────────────────╮'
echo '│ BLCKSWAN REALTEK MONITOR DRIVER STACK        │'
echo '│ rtw89 + lwfinger/rtw88 + Aircrack-ng         │'
echo '╰──────────────────────────────────────────────╯'

sudo -v

info "Kontrollerer adapter og Linux-kjerne"

lsusb -d 0bda:8912 >/dev/null ||
    warn "0bda:8912 er ikke koblet til akkurat nå."

KERNEL="$(uname -r)"
KERNEL_VERSION="${KERNEL%%-*}"

dpkg --compare-versions "$KERNEL_VERSION" ge 6.6 ||
    die "rtw89 krever Linux 6.6 eller nyere. Aktiv kjerne: $KERNEL"

info "Installerer byggeverktøy og Wi-Fi-verktøy"

sudo apt-get update
sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y \
    git \
    ca-certificates \
    build-essential \
    dkms \
    "linux-headers-$(uname -r)" \
    libelf-dev \
    bc \
    iw \
    rfkill \
    aircrack-ng \
    usbutils \
    usb-modeswitch \
    ethtool \
    mokutil

mkdir -p "$HOME/.local/src"

clone_or_update() {
    local url="$1"
    local directory="$2"

    if [[ -d "$directory/.git" ]]; then
        git -C "$directory" fetch --prune
        git -C "$directory" reset --hard "origin/$(git -C "$directory" remote show origin |
            awk '/HEAD branch/ {print $NF}')"
    else
        rm -rf "$directory"
        git clone "$url" "$directory"
    fi
}

install_dkms_repo() {
    local directory="$1"
    local conf_file="$2"

    cd "$directory"

    local package version
    package="$(awk -F'"' '/^PACKAGE_NAME=/{print $2; exit}' dkms.conf)"
    version="$(awk -F'"' '/^PACKAGE_VERSION=/{print $2; exit}' dkms.conf)"

    [[ -n "$package" && -n "$version" ]] ||
        die "Kunne ikke lese DKMS-data fra $directory/dkms.conf"

    info "Installerer $package/$version"

    sudo dkms remove "$package/$version" --all >/dev/null 2>&1 || true
    sudo dkms install "$PWD"

    if make -n install_fw >/dev/null 2>&1; then
        sudo make install_fw
    fi

    if [[ -f "$conf_file" ]]; then
        sudo install -m 0644 "$conf_file" \
            "/etc/modprobe.d/$(basename "$conf_file")"
    fi
}

RTW89="$HOME/.local/src/rtw89"
RTW88="$HOME/.local/src/rtw88"

info "Henter morrownr/rtw89 for 0bda:8912"

clone_or_update \
    "https://github.com/morrownr/rtw89.git" \
    "$RTW89"

cd "$RTW89"

info "Rydder gamle eller kolliderende rtw89-drivere"
sudo make cleanup_target_system || true

install_dkms_repo "$RTW89" "$RTW89/rtw89.conf"

info "Henter lwfinger/rtw88 som ekstra Realtek-driverpakke"

clone_or_update \
    "https://github.com/lwfinger/rtw88.git" \
    "$RTW88"

install_dkms_repo "$RTW88" "$RTW88/rtw88.conf"

sudo depmod -a
sudo rfkill unblock wifi || true
sudo iw reg set NO || true

info "Laster driveren for 0bda:8912"

sudo modprobe -r rtw89_8922au_git >/dev/null 2>&1 || true
sudo modprobe -r rtw89_usb_git     >/dev/null 2>&1 || true
sudo modprobe -r rtw89_8922a_git   >/dev/null 2>&1 || true
sudo modprobe -r rtw89_core_git    >/dev/null 2>&1 || true

if ! sudo modprobe rtw89_8922au_git; then
    echo
    warn "Kjernemodulen kunne ikke lastes."

    if mokutil --sb-state 2>/dev/null | grep -qi enabled; then
        echo
        echo "Secure Boot er aktivert."
        echo "Importer DKMS-nøkkelen:"
        echo
        echo "  sudo mokutil --import /var/lib/dkms/mok.pub"
        echo
        echo "Start deretter maskinen på nytt og godkjenn nøkkelen i MOK-menyen."
    fi

    exit 1
fi

sudo udevadm trigger --subsystem-match=usb --action=add || true
sudo udevadm settle --timeout=15 || true

info "Installerer blckmon-verktøy"

sudo tee /usr/local/sbin/blckmon-on >/dev/null <<'MONITOR_ON'
#!/usr/bin/env bash
set -Eeuo pipefail

[[ "$EUID" -eq 0 ]] || {
    echo "Bruk: sudo blckmon-on [kanal]"
    exit 1
}

CHANNEL="${1:-${CHANNEL:-6}}"
MONITOR="blckmon"
STATE="/run/blckmon.state"

if iw dev "$MONITOR" info >/dev/null 2>&1; then
    iw dev "$MONITOR" set channel "$CHANNEL"
    echo "blckmon var allerede aktiv. Kanal satt til $CHANNEL."
    iw dev "$MONITOR" info
    exit 0
fi

PREFERRED=""
FALLBACK=""

while read -r iface; do
    driver="$(
        ethtool -i "$iface" 2>/dev/null |
        awk '$1 == "driver:" {print $2}'
    )"

    case "$driver" in
        rtw89_8922au_git|rtw89_8922au)
            PREFERRED="$iface"
            break
            ;;

        rtw89_*u_git|rtw89_*u|rtw_*)
            [[ -z "$FALLBACK" ]] && FALLBACK="$iface"
            ;;
    esac
done < <(iw dev | awk '$1 == "Interface" {print $2}')

IFACE="${PREFERRED:-$FALLBACK}"

[[ -n "$IFACE" ]] || {
    echo "Fant ingen støttet Realtek USB Wi-Fi-adapter."
    echo
    iw dev || true
    lsusb || true
    exit 1
}

DRIVER="$(
    ethtool -i "$IFACE" 2>/dev/null |
    awk '$1 == "driver:" {print $2}'
)"

printf 'interface=%q\n' "$IFACE" > "$STATE"
printf 'driver=%q\n' "$DRIVER" >> "$STATE"

rfkill unblock wifi || true
iw reg set NO || true

if command -v nmcli >/dev/null 2>&1; then
    nmcli device disconnect "$IFACE" >/dev/null 2>&1 || true
    nmcli device set "$IFACE" managed no >/dev/null 2>&1 || true
fi

systemctl stop "wpa_supplicant@${IFACE}.service" \
    >/dev/null 2>&1 || true

ip link set "$IFACE" down
iw dev "$IFACE" set type monitor
ip link set "$IFACE" name "$MONITOR"
ip link set "$MONITOR" up

if ! iw dev "$MONITOR" set channel "$CHANNEL"; then
    echo "Monitor mode er aktiv, men kanal $CHANNEL kunne ikke velges."
fi

echo
echo "Monitor mode aktivert:"
echo "  Interface : $MONITOR"
echo "  Driver    : $DRIVER"
echo "  Kanal     : $CHANNEL"
echo

iw dev "$MONITOR" info
MONITOR_ON

sudo tee /usr/local/sbin/blckmon-off >/dev/null <<'MONITOR_OFF'
#!/usr/bin/env bash
set -Eeuo pipefail

[[ "$EUID" -eq 0 ]] || {
    echo "Bruk: sudo blckmon-off"
    exit 1
}

MONITOR="blckmon"
STATE="/run/blckmon.state"

if ! iw dev "$MONITOR" info >/dev/null 2>&1; then
    echo "blckmon er ikke aktiv."
    exit 0
fi

ORIGINAL="wlan-realtek"

if [[ -f "$STATE" ]]; then
    # Filen opprettes lokalt av blckmon-on.
    source "$STATE"
    ORIGINAL="${interface:-$ORIGINAL}"
fi

ip link set "$MONITOR" down
iw dev "$MONITOR" set type managed
ip link set "$MONITOR" name "$ORIGINAL"
ip link set "$ORIGINAL" up

if command -v nmcli >/dev/null 2>&1; then
    nmcli device set "$ORIGINAL" managed yes >/dev/null 2>&1 || true
    nmcli device connect "$ORIGINAL" >/dev/null 2>&1 || true
fi

rm -f "$STATE"

echo "Monitor mode avsluttet."
echo "Adapteren heter igjen: $ORIGINAL"
MONITOR_OFF

sudo tee /usr/local/sbin/blckmon-test >/dev/null <<'MONITOR_TEST'
#!/usr/bin/env bash
set -Eeuo pipefail

[[ "$EUID" -eq 0 ]] || {
    echo "Bruk: sudo blckmon-test"
    exit 1
}

iw dev blckmon info >/dev/null 2>&1 || {
    echo "blckmon er ikke aktiv."
    echo "Start først med: sudo blckmon-on 6"
    exit 1
}

echo "Kjører Aircrack-ng sin standard injection-test."
echo "Bruk bare mot nett du eier eller har tillatelse til å teste."
echo

timeout 40s aireplay-ng --test blckmon
MONITOR_TEST

sudo tee /usr/local/sbin/blckmon-status >/dev/null <<'MONITOR_STATUS'
#!/usr/bin/env bash

echo "USB:"
lsusb | grep -Ei 'realtek|0bda:' || true

echo
echo "Trådløse interface:"
iw dev 2>/dev/null || true

echo
echo "Lastede Realtek-moduler:"
lsmod | grep -E '^(rtw|mac80211|cfg80211)' || true

echo
echo "DKMS:"
dkms status | grep -E 'rtw88|rtw89' || true
MONITOR_STATUS

sudo chmod 0755 \
    /usr/local/sbin/blckmon-on \
    /usr/local/sbin/blckmon-off \
    /usr/local/sbin/blckmon-test \
    /usr/local/sbin/blckmon-status

echo
ok "rtw89 og rtw88 er installert."
echo
echo "Din 0bda:8912 bruker:"
echo "  rtw89_8922au_git"
echo
echo "Daglig bruk:"
echo "  sudo blckmon-on 6"
echo "  sudo airodump-ng blckmon"
echo "  sudo blckmon-test"
echo "  sudo blckmon-off"
echo
echo "Status:"
echo "  sudo blckmon-status"
echo
echo "Logg:"
echo "  $LOG"
BLCKSWAN
