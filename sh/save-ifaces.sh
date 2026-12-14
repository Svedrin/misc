#!/usr/bin/env bash
#
# Save current network interfaces as configuration files for systemd, so
# that their names don't change.
#
# Put the resulting config files under /etc/systemd/network.
# 
# Each file contains:
# 
#   [Match]
#   MACAddress=<mac>
#
#   [Link]
#   NamePolicy=  # empty so that systemd doesn't auto-assign one
#   Name=<its current name>
#
# You should probably use names that don't interfere with other naming
# schemes, such as "backend1".


set -euo pipefail

OUTPUT_DIR="./link-files"
FORCE=false

usage() {
    echo "Usage: $0 [--output-dir DIR] [--force]"
    echo "  --output-dir DIR  Output directory (default: ./link-files)"
    echo "  --force           Overwrite existing files"
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output-dir)
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --force)
            FORCE=true
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

mkdir -p "$OUTPUT_DIR"

count=0

for path in /sys/class/net/*; do
    iface="${path##*/}"

    # Loopback ausschließen
    [[ "$iface" == "lo" ]] && continue

    # Bekannte virtuelle Interfaces ausschließen
    case "$iface" in
        docker*|br-*|veth*|virbr*|cni*|flannel*|\
        kube*|wg*|tun*|tap*|podman*|ovs*|\
        bond*|team*|dummy*|ifb*)
            continue
            ;;
    esac

    # Nur Interfaces mit zugeordnetem Hardware-Device
    [[ -e "$path/device" ]] || continue

    # Nur Ethernet
    [[ "$(cat "$path/type")" == "1" ]] || continue

    # MAC-Adresse ermitteln
    mac=$(cat "$path/address")

    # Ungültige / nicht gesetzte MAC-Adressen ausschließen
    [[ "$mac" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || continue
    [[ "$mac" != "00:00:00:00:00:00" ]] || continue

    # Dateiname
    file="$OUTPUT_DIR/10-local-${iface}.link"

    if [[ -e "$file" && "$FORCE" != true ]]; then
        echo "SKIP: $iface - Datei existiert bereits: $file"
        continue
    fi

    cat > "$file" <<EOF
[Match]
MACAddress=$mac

[Link]
NamePolicy=
Name=$iface
EOF

    echo "CREATED: $iface ($mac) -> $file"
    ((count+=1))
done

echo
echo "Fertig. $count Konfiguration(en) erstellt."
echo "Ausgabeverzeichnis: $OUTPUT_DIR"
