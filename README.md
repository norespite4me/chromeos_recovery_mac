# Chromebook recovery media for macOS

This is an independent project. It is not affiliated with, endorsed by, or
maintained by Google.

Run `bash recovery.sh` on a Mac to download a recovery image and write it to an
USB drive. Select the Chromebook by name or by the model shown on its recovery
screen. **The selected USB drive will be completely erased.**

The script uses `dc3dd` if it is available in your PATH, or falls back to the
`dd` included with macOS. It does not install either tool. Run the script as a
normal user: it asks for administrator authorization before writing to the disk.

The recovery catalog and archive are downloaded from Google. The archive's size
and SHA-1 checksum and the extracted image's size are checked against the
catalog before writing. Only whole, external, ejectable USB disks are eligible;
the script checks the disk again immediately before and after unmounting it.
Do not disconnect or swap drives during this process.

Temporary downloads are removed when the script exits. Set `WORKDIR` to an
existing writable directory with enough free space for both the archive and
the extracted image. For example:

```sh
WORKDIR="$HOME/Downloads" bash recovery.sh
```

To preselect a drive, set `DEVICE` to a whole disk such as `/dev/disk4`. The
same eligibility checks and destructive-write confirmations still apply.
`--config URL` selects an alternate catalog; use only catalogs you trust, as
their checksums and image URLs determine what is written.

Run the offline safety tests with `bash tests/recovery_test.sh`.

## Attribution

Copyright (c) 2026 Brandon (norespite4me).

Based on the Chromium OS recovery script in
[chromiumos_user-recovery-tools](https://github.com/ComputerPhreaks/chromiumos_user-recovery-tools),
which retains its original Chromium OS Authors copyright notice.
The upstream notice refers to a LICENSE file, but that file is not present in
the linked repository or this project; the applicable license terms have not
been verified.
