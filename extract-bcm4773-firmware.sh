#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="$PROJECT_DIR/firmware"
OUTPUT_FILE="$OUTPUT_DIR/bcm_sensorhub_a1.bin"

if (($# != 1)); then
    echo "Usage: $0 <samsung-stock-kernel-source-dir-or-bcm_sensorhub_a1.bin>" >&2
    exit 2
fi

KERNEL_SRC="$1"
if [[ -f "$1" && ( "$1" == *.zip || "$1" == *.tar.gz ) ]]; then
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    if [[ "$1" == *.zip ]]; then
        unzip -p "$1" Kernel.tar.gz
    else
        cat "$1"
    fi | tar -xzf - -C "$TMP" --wildcards '*drivers/sensorhub/brcm/bbdpl/*'
    KERNEL_SRC="$TMP"
fi

SOURCE=""
if [[ -f "$KERNEL_SRC" && "$KERNEL_SRC" == *.bin ]]; then
    SOURCE="$KERNEL_SRC"
elif [[ ! -d "$KERNEL_SRC" ]]; then
    echo "Error: not a directory, .bin, .zip or .tar.gz: $KERNEL_SRC" >&2
    exit 1
fi

BBDPL_DIR="$KERNEL_SRC/drivers/sensorhub/brcm/bbdpl"
if [[ -z "$SOURCE" ]]; then
    DIRECT_BIN="$(find "$KERNEL_SRC" -name 'bcm_sensorhub_a1.bin' -type f 2>/dev/null | head -n1)"
    if [[ -n "$DIRECT_BIN" ]]; then
        SOURCE="$DIRECT_BIN"
    else
        if [[ ! -d "$BBDPL_DIR" ]]; then
            echo "Error: no bcm_sensorhub_a1.bin and no bbdpl directory at $BBDPL_DIR" >&2
            exit 1
        fi
        PREFERRED="$BBDPL_DIR/r_os/bbd_patch_file_beyond.h"
        if [[ -f "$PREFERRED" ]]; then
            SOURCE="$PREFERRED"
        else
            SOURCE="$(find "$BBDPL_DIR" -name 'bbd_patch_file_beyond*.h' -type f 2>/dev/null | sort | head -n1)"
        fi
        if [[ -z "$SOURCE" ]]; then
            echo "Error: no bbd_patch_file_beyond*.h found under $BBDPL_DIR" >&2
            exit 1
        fi
    fi
fi

mkdir -p "$OUTPUT_DIR"

python3 - "$SOURCE" "$OUTPUT_FILE" << 'PYEOF'
import re
import sys

MAX_DATA = 912
source_path, output_path = sys.argv[1], sys.argv[2]

with open(source_path, 'rb') as f:
    raw = f.read()

if source_path.endswith('.bin'):
    blob = raw
    meta = {}
else:
    try:
        text = raw.decode('utf-8')
    except UnicodeDecodeError:
        print(f"Error: {source_path} is not valid UTF-8 text", file=sys.stderr)
        sys.exit(1)

    strings = re.findall(r'"((?:[^"\\]|\\.)*)"', text)
    if not strings:
        print(f"Error: no C string literals found in {source_path}", file=sys.stderr)
        sys.exit(1)

    full = ''
    for s in strings:
        s = s.replace('\\n', '\n').replace('\\t', '\t')
        s = s.replace('\\\\', '\\').replace('\\"', '"').replace("\\'", "'")
        full += s

    meta = dict(re.findall(r'<([A-Za-z]+)=([^>]*)>', full))

    blob_match = re.search(r'<Blob=([0-9A-Fa-f\s]+)>', full, re.DOTALL)
    if not blob_match:
        print(f"Error: no <Blob=...> found in {source_path}", file=sys.stderr)
        sys.exit(1)
    blob_hex = re.sub(r'\s+', '', blob_match.group(1))
    if len(blob_hex) % 2 != 0:
        print(f"Error: odd-length blob hex in {source_path}", file=sys.stderr)
        sys.exit(1)
    try:
        blob = bytes.fromhex(blob_hex)
    except ValueError:
        print(f"Error: invalid hex in blob of {source_path}", file=sys.stderr)
        sys.exit(1)

if not blob:
    print(f"Error: empty firmware blob in {source_path}", file=sys.stderr)
    sys.exit(1)

if source_path.endswith('.bin'):
    off = 0
    count = 0
    while off < len(blob):
        if off + 3 > len(blob):
            print(f"Error: truncated F1 record header at offset {off}", file=sys.stderr)
            sys.exit(1)
        rtype = blob[off]
        rlen = blob[off + 1] | (blob[off + 2] << 8)
        if rtype != 0xF1:
            print(f"Error: expected F1 record type at offset {off}, got 0x{rtype:02X}", file=sys.stderr)
            sys.exit(1)
        if rlen < 5:
            print(f"Error: F1 record at offset {off} is shorter than the address field", file=sys.stderr)
            sys.exit(1)
        if rlen - 4 > MAX_DATA:
            print(f"Error: F1 record at offset {off} exceeds the {MAX_DATA}-byte data limit", file=sys.stderr)
            sys.exit(1)
        if off + 3 + rlen > len(blob):
            print(f"Error: F1 record at offset {off} overruns blob (len={rlen})", file=sys.stderr)
            sys.exit(1)
        off += 3 + rlen
        count += 1
    if off != len(blob):
        print(f"Error: F1 record framing does not consume blob exactly ({off} != {len(blob)})", file=sys.stderr)
        sys.exit(1)
    print(f"source={source_path} records={count} bytes={len(blob)}")
else:
    expected = {
        'Name': 'bcm_sensorhub_a1',
        'AsicVersion': '0x004775B0',
        'PatchAddress': '0x00800161',
    }
    for key, want in expected.items():
        got = meta.get(key)
        if got != want:
            print(f"Error: expected <{key}={want}>, got <{key}={got}> in {source_path}", file=sys.stderr)
            sys.exit(1)

    blob_length_str = meta.get('BlobLength')
    if blob_length_str is None:
        print(f"Error: missing <BlobLength=...> in {source_path}", file=sys.stderr)
        sys.exit(1)
    try:
        blob_length = int(blob_length_str)
    except ValueError:
        print(f"Error: invalid <BlobLength={blob_length_str}> in {source_path}", file=sys.stderr)
        sys.exit(1)
    if blob_length != len(blob):
        print(f"Error: BlobLength={blob_length} but decoded {len(blob)} bytes from {source_path}", file=sys.stderr)
        sys.exit(1)

    off = 0
    count = 0
    while off < len(blob):
        if off + 3 > len(blob):
            print(f"Error: truncated F1 record header at offset {off}", file=sys.stderr)
            sys.exit(1)
        rtype = blob[off]
        rlen = blob[off + 1] | (blob[off + 2] << 8)
        if rtype != 0xF1:
            print(f"Error: expected F1 record type at offset {off}, got 0x{rtype:02X}", file=sys.stderr)
            sys.exit(1)
        if rlen < 5:
            print(f"Error: F1 record at offset {off} is shorter than the address field", file=sys.stderr)
            sys.exit(1)
        if rlen - 4 > MAX_DATA:
            print(f"Error: F1 record at offset {off} exceeds the {MAX_DATA}-byte data limit", file=sys.stderr)
            sys.exit(1)
        if off + 3 + rlen > len(blob):
            print(f"Error: F1 record at offset {off} overruns blob (len={rlen})", file=sys.stderr)
            sys.exit(1)
        off += 3 + rlen
        count += 1
    if off != len(blob):
        print(f"Error: F1 record framing does not consume blob exactly ({off} != {len(blob)})", file=sys.stderr)
        sys.exit(1)

    print(f"source={source_path} records={count} bytes={len(blob)}")

with open(output_path, 'wb') as f:
    f.write(blob)
PYEOF
printf 'Firmware extracted to %s\n' "$OUTPUT_FILE"
