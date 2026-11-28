#!/bin/bash
#
# Copyright (c) 2010 The Chromium OS Authors. All rights reserved.
# Copyright (c) 2026 Brandon (norespite4me).
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.
#
# The upstream repository does not include that LICENSE file.
# Based on: https://github.com/ComputerPhreaks/chromiumos_user-recovery-tools
#
# Create Chromebook recovery media on macOS.
# This independent project is not affiliated with, endorsed by, or maintained
# by Google.

set -euo pipefail

CONFIGURL_DEFAULT='https://dl.google.com/dl/edgedl/chromeos/recovery/recovery.conf?source=linux_recovery.sh'
CONFIGURL="$CONFIGURL_DEFAULT"
WORKDIR="${WORKDIR:-${TMPDIR:-/tmp}}"
DEVICE="${DEVICE:-}"
WRITER=''
WRITER_NAME=''
SESSION_DIR=''

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: bash recovery.sh [--config URL]

Download a Chromebook recovery image and write it to an external USB disk.
All data on the selected disk will be erased.

Options:
  --config URL  Use an alternate recovery catalog.
  -h, --help    Show this help.

Environment:
  WORKDIR       Directory for temporary downloads (default: macOS temporary directory).
  DEVICE        Preselect a whole USB disk, e.g. /dev/disk4; it is still validated
                and requires confirmation.

The script uses dc3dd if available, otherwise macOS dd. Writing the disk
requires administrator access.
EOF
}

require_tools() {
  local tool
  [ "$(uname -s)" = Darwin ] || die 'This script only supports macOS.'
  for tool in curl diskutil plutil shasum stat unzip awk sudo mktemp df tr sync; do
    command -v "$tool" >/dev/null 2>&1 || die "Required tool not found: $tool"
  done
  [ -x /usr/libexec/PlistBuddy ] || die 'Required tool not found: /usr/libexec/PlistBuddy'

  if command -v dc3dd >/dev/null 2>&1; then
    WRITER="$(command -v dc3dd)"
    WRITER_NAME=dc3dd
  elif command -v dd >/dev/null 2>&1; then
    WRITER="$(command -v dd)"
    WRITER_NAME=dd
  else
    die 'Neither dc3dd nor dd is available.'
  fi
  printf 'Using %s to write the recovery image.\n' "$WRITER_NAME"
}

format_bytes() {
  awk -v bytes="$1" 'BEGIN {
    split("B KiB MiB GiB TiB", units, " ")
    unit=1
    while (bytes >= 1024 && unit < 5) {
      bytes /= 1024
      unit++
    }
    if (unit == 1) printf "%.0f %s", bytes, units[unit]
    else if (bytes >= 100) printf "%.0f %s", bytes, units[unit]
    else if (bytes >= 10) printf "%.1f %s", bytes, units[unit]
    else printf "%.2f %s", bytes, units[unit]
  }'
}

draw_progress() {
  local label="$1" current="$2" total="$3"
  local percent filled remaining i current_text total_text
  percent=$((current * 100 / total))
  [ "$percent" -le 100 ] || percent=100
  filled=$((percent * 18 / 100))
  remaining=$((18 - filled))
  current_text="$(format_bytes "$current")"
  total_text="$(format_bytes "$total")"

  printf '\r\033[2K\033[1;36m%-14.14s\033[0m [' "$label"
  printf '\033[32m'
  for ((i=0; i<filled; i++)); do printf '#'; done
  printf '\033[0m'
  for ((i=0; i<remaining; i++)); do printf '.'; done
  printf '] %3d%%  %8s / %-8s' "$percent" "$current_text" "$total_text"
}

run_with_file_progress() {
  local label="$1" output_file="$2" total="$3"
  local pid current status
  shift 3

  if [ ! -t 2 ]; then
    printf '%s...\n' "$label" >&2
    "$@"
    return
  fi

  "$@" &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    current="$(stat -f %z "$output_file" 2>/dev/null || printf '0')"
    [[ "$current" =~ ^[0-9]+$ ]] || current=0
    draw_progress "$label" "$current" "$total" >&2
    sleep 0.2
  done

  if wait "$pid"; then
    draw_progress "$label" "$total" "$total" >&2
    printf '\n' >&2
  else
    status=$?
    current="$(stat -f %z "$output_file" 2>/dev/null || printf '0')"
    [[ "$current" =~ ^[0-9]+$ ]] || current=0
    draw_progress "$label" "$current" "$total" >&2
    printf '\n' >&2
    return "$status"
  fi
}

run_activity() {
  local label="$1" pid status frame=0 elapsed=0
  shift

  if [ ! -t 2 ]; then
    printf '%s...\n' "$label" >&2
    "$@"
    return
  fi

  "$@" &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    printf '\r\033[2K\033[1;36m%-14.14s\033[0m [\033[32m' "$label" >&2
    case "$frame" in
      0) printf '.#................';;
      1) printf '...#..............';;
      2) printf '......#...........';;
      3) printf '.........#........';;
      4) printf '............#.....';;
      *) printf '...............#..';;
    esac
    printf '\033[0m]  %ss' "$elapsed" >&2
    frame=$(((frame + 1) % 6))
    elapsed=$((elapsed + 1))
    sleep 1
  done

  if wait "$pid"; then
    printf '\r\033[2K\033[1;36m%-14.14s\033[0m [\033[32m##################\033[0m] \033[1;32mDone\033[0m\n' "$label" >&2
  else
    status=$?
    printf '\r\033[2K\033[1;36m%-14.14s\033[0m [\033[31mFailed\033[0m]\n' "$label" >&2
    return "$status"
  fi
}

cleanup() {
  if [ -n "$SESSION_DIR" ]; then
    rm -f "$SESSION_DIR/catalog" "$SESSION_DIR/disks.plist" \
      "$SESSION_DIR/disk.plist" "$SESSION_DIR/image.zip" "$SESSION_DIR/image.bin" \
      "$SESSION_DIR/image.sha1"
    rmdir "$SESSION_DIR" || printf 'Warning: could not remove temporary directory %s\n' "$SESSION_DIR" >&2
  fi
}

# Catalog records are separated by blank lines; the last record need not end in one.
catalog_field() {
  awk -v wanted="$1" -v field="$2" '
    BEGIN { RS=""; FS="\n"; n=0 }
    {
      name=""
      for (i=1; i<=NF; i++) if ($i ~ /^name=/) name=substr($i, 6)
      if (name == "") next
      n++
      if (n == wanted) {
        for (i=1; i<=NF; i++) {
          if (index($i, field "=") == 1) {
            print substr($i, length(field)+2)
            exit
          }
        }
        exit
      }
    }
  ' "$SESSION_DIR/catalog"
}

choose_image() {
  local search num count
  count="$(awk 'BEGIN {RS=""; FS="\n"} {for(i=1;i<=NF;i++) if($i ~ /^name=/) {n++; break}} END {print n+0}' "$SESSION_DIR/catalog")"
  [ "$count" -gt 0 ] || die 'The recovery catalog contains no images.'
  while :; do
    printf '\nSearch by Chromebook name or recovery-screen model (Enter lists all): '
    IFS= read -r search || die 'No image selection provided.'
    awk -v search="$search" '
      BEGIN {RS=""; FS="\n"; n=0; search=toupper(search)}
      {
        name=""; channel=""; pattern=""
        for (i=1;i<=NF;i++) {
          if ($i ~ /^name=/) name=substr($i,6)
          else if ($i ~ /^channel=/) channel=substr($i,9)
          else if ($i ~ /^hwidmatch=/) pattern=substr($i,11)
        }
        if (name == "") next
        n++
        if (search == "" || index(toupper(name),search) || index(toupper(pattern),search) ||
            (pattern != "" && search ~ toupper(pattern)))
          printf "%d - %s [%s] %s\n", n, name, channel, pattern
      }
    ' "$SESSION_DIR/catalog"
    printf 'Enter an image number, 0 to quit, or Enter to search again: '
    IFS= read -r num || die 'No image selection provided.'
    case "$num" in
      '') continue ;;
      0) exit 0 ;;
      *[!0-9]*) printf 'Invalid selection.\n' >&2; continue ;;
    esac
    # Avoid shell arithmetic on untrusted, potentially enormous numbers.
    if [ "${#num}" -gt 6 ] || [ "$num" -lt 1 ] || [ "$num" -gt "$count" ]; then
      printf 'Invalid selection.\n' >&2
      continue
    fi
    IMAGE_CHOICE="$num"
    return
  done
}

fetch_image() {
  local name url zip_size image_size checksum actual_size actual_sum available_kb
  name="$(catalog_field "$IMAGE_CHOICE" file)"
  url="$(catalog_field "$IMAGE_CHOICE" url)"
  zip_size="$(catalog_field "$IMAGE_CHOICE" zipfilesize)"
  image_size="$(catalog_field "$IMAGE_CHOICE" filesize)"
  checksum="$(catalog_field "$IMAGE_CHOICE" sha1)"

  [[ "$name" =~ ^[a-zA-Z0-9._-]+$ && "$name" != "." && "$name" != ".." ]] || die 'Invalid image filename in catalog.'
  [[ "$url" == https://* ]] || die 'The image URL must use HTTPS.'
  [[ "$zip_size" =~ ^[1-9][0-9]*$ && "$image_size" =~ ^[1-9][0-9]*$ ]] &&
    [ "${#zip_size}" -le 15 ] && [ "${#image_size}" -le 15 ] || die 'Invalid image sizes in catalog.'
  [[ "$checksum" =~ ^[0-9a-fA-F]{40}$ ]] || die 'Invalid SHA-1 checksum in catalog.'
  checksum="$(printf '%s' "$checksum" | tr 'A-F' 'a-f')"
  available_kb="$(df -Pk "$SESSION_DIR" | awk 'NR == 2 {print $4}')"
  [[ "$available_kb" =~ ^[0-9]+$ ]] || die 'Unable to determine available working-directory space.'
  awk -v available="$available_kb" -v zip="$zip_size" -v image="$image_size" \
    'BEGIN {exit !(available * 1024 >= zip + image)}' || die 'Not enough free space for the archive and extracted image.'

  printf '\n'
  run_with_file_progress 'Download image' "$SESSION_DIR/image.zip" "$zip_size" \
    curl --fail --location --proto '=https' --proto-redir '=https' --show-error \
    --silent --output "$SESSION_DIR/image.zip" "$url" || die 'Image download failed.'
  actual_size="$(stat -f %z "$SESSION_DIR/image.zip")"
  [ "$actual_size" = "$zip_size" ] || die "Downloaded archive size does not match the catalog (expected $zip_size, got $actual_size)."
  run_activity 'Verify checksum' sh -c \
    'shasum -a 1 "$1" > "$2"' sh "$SESSION_DIR/image.zip" "$SESSION_DIR/image.sha1" ||
    die 'Unable to calculate the downloaded archive checksum.'
  actual_sum="$(awk 'NR == 1 {print $1}' "$SESSION_DIR/image.sha1")"
  [ "$actual_sum" = "$checksum" ] || die 'Downloaded archive SHA-1 checksum does not match the catalog.'

  run_with_file_progress 'Extract image' "$SESSION_DIR/image.bin" "$image_size" \
    sh -c 'unzip -p "$1" "$2" > "$3"' sh \
    "$SESSION_DIR/image.zip" "$name" "$SESSION_DIR/image.bin" ||
    die 'Unable to extract the image from the archive.'
  actual_size="$(stat -f %z "$SESSION_DIR/image.bin")"
  [ "$actual_size" = "$image_size" ] || die "Extracted image size does not match the catalog (expected $image_size, got $actual_size)."
  IMAGE_SIZE="$image_size"
}

plist_value() {
  plutil -extract "$1" raw -o - "$SESSION_DIR/disk.plist" 2>/dev/null
}

# Reject partitions, internal disks, virtual disks, and non-USB devices.
inspect_disk() {
  local disk="$1" whole internal ejectable protocol identifier size name path
  [[ "$disk" =~ ^disk[0-9]+$ ]] || return 1
  diskutil info -plist "/dev/$disk" > "$SESSION_DIR/disk.plist" 2>/dev/null || return 1
  whole="$(plist_value WholeDisk)" || return 1
  internal="$(plist_value Internal)" || return 1
  ejectable="$(plist_value Ejectable)" || return 1
  protocol="$(plist_value BusProtocol)" || return 1
  identifier="$(plist_value DeviceIdentifier)" || return 1
  size="$(plist_value TotalSize)" || return 1
  name="$(plist_value MediaName)" || return 1
  path="$(plist_value DeviceTreePath)" || return 1
  [ "$whole" = true ] && [ "$internal" = false ] && [ "$ejectable" = true ] &&
    [ "$protocol" = USB ] && [ "$identifier" = "$disk" ] &&
    [[ "$size" =~ ^[0-9]+$ ]] && [ -n "$name" ] && [ -n "$path" ] || return 1
  DISK_SIZE="$size"
  DISK_NAME="$name"
  DISK_IDENTITY="$identifier|$size|$name|$path"
}

choose_disk() {
  local disk index num count
  local -a disks
  if [ -n "$DEVICE" ]; then
    disk="${DEVICE#/dev/}"
    inspect_disk "$disk" || die "DEVICE must identify an external, ejectable whole USB disk: $DEVICE"
    SELECTED_DISK="$disk"
    return
  fi
  while :; do
    diskutil list -plist physical external > "$SESSION_DIR/disks.plist" || die 'Unable to list external disks.'
    disks=()
    index=0
    while disk="$(/usr/libexec/PlistBuddy -c "Print :AllDisks:$index" "$SESSION_DIR/disks.plist" 2>/dev/null)"; do
      index=$((index + 1))
      if inspect_disk "$disk"; then
        disks[${#disks[@]}]="$disk"
        printf '%d - /dev/%s: %s (%s bytes)\n' "${#disks[@]}" "$disk" "$DISK_NAME" "$DISK_SIZE"
      fi
    done
    count="${#disks[@]}"
    [ "$count" -gt 0 ] || printf 'No external, ejectable USB disks found.\n'
    printf 'Select a disk, 0 to quit, or Enter to rescan: '
    IFS= read -r num || die 'No disk selection provided.'
    case "$num" in
      '') continue ;;
      0) exit 0 ;;
      *[!0-9]*) printf 'Invalid selection.\n' >&2; continue ;;
    esac
    if [ "${#num}" -gt 6 ] || [ "$num" -lt 1 ] || [ "$num" -gt "$count" ]; then
      printf 'Invalid selection.\n' >&2
      continue
    fi
    SELECTED_DISK="${disks[$((10#$num - 1))]}"
    return
  done
}

write_image() {
  local identity answer
  inspect_disk "$SELECTED_DISK" || die 'The selected disk is no longer an eligible USB disk.'
  [ "$DISK_SIZE" -ge "$IMAGE_SIZE" ] || die "The selected disk is too small ($DISK_SIZE bytes; image requires $IMAGE_SIZE bytes)."
  identity="$DISK_IDENTITY"
  printf '\nSelected: /dev/%s - %s (%s bytes)\n' "$SELECTED_DISK" "$DISK_NAME" "$DISK_SIZE"
  printf 'ALL DATA ON THIS DISK WILL BE PERMANENTLY ERASED.\n'
  printf "Type YES to continue: "
  IFS= read -r answer || die 'Confirmation not provided.'
  [ "$answer" = YES ] || die 'Cancelled; no disk was written.'
  printf "Type DoIt to erase /dev/%s: " "$SELECTED_DISK"
  IFS= read -r answer || die 'Confirmation not provided.'
  [ "$answer" = DoIt ] || die 'Cancelled; no disk was written.'

  sudo -v || die 'Administrator authorization failed.'
  inspect_disk "$SELECTED_DISK" && [ "$DISK_IDENTITY" = "$identity" ] || die 'The selected disk changed; refusing to write.'
  diskutil unmountDisk "/dev/$SELECTED_DISK" || die 'Unable to unmount the entire disk.'
  inspect_disk "$SELECTED_DISK" && [ "$DISK_IDENTITY" = "$identity" ] || die 'The selected disk changed after unmounting; refusing to write.'
  printf '\nUsing %s to write /dev/r%s.\n' "$WRITER_NAME" "$SELECTED_DISK"
  if [ "$WRITER_NAME" = dc3dd ]; then
    run_activity 'Write to USB' sudo "$WRITER" \
      "if=$SESSION_DIR/image.bin" "of=/dev/r$SELECTED_DISK" bufsz=4M ||
      die 'dc3dd failed to write the image.'
  else
    run_activity 'Write to USB' sudo "$WRITER" \
      "if=$SESSION_DIR/image.bin" "of=/dev/r$SELECTED_DISK" bs=4194304 ||
      die 'dd failed to write the image.'
  fi
  sync
  printf '\nRecovery image written successfully. You can now eject /dev/%s using Disk Utility.\n' "$SELECTED_DISK"
}

main() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --config)
        [ "$#" -ge 2 ] || die '--config requires a URL.'
        CONFIGURL="$2"
        shift 2 ;;
      -h|--help) usage; return ;;
      *) usage >&2; die "Unknown argument: $1" ;;
    esac
  done
  require_tools
  [ -d "$WORKDIR" ] && [ -w "$WORKDIR" ] || die "WORKDIR must be an existing writable directory: $WORKDIR"
  SESSION_DIR="$(mktemp -d "${WORKDIR%/}/cros-recovery.XXXXXXXX")" || die 'Unable to create a temporary working directory.'
  trap cleanup EXIT

  printf 'Downloading recovery catalog...\n'
  curl --fail --location --show-error --silent --output "$SESSION_DIR/catalog" "$CONFIGURL" || die 'Unable to download the recovery catalog.'
  choose_image
  fetch_image
  choose_disk
  write_image
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
