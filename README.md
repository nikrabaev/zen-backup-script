# zen-backup-script

Standalone macOS shell script to back up and restore Zen Browser data.

## Files

- `zen-data-macos.sh`: backs up or restores the full Zen Browser data directory on macOS.

## Usage

```bash
chmod +x zen-data-macos.sh
./zen-data-macos.sh backup
./zen-data-macos.sh restore
./zen-data-macos.sh restore /path/to/archive.tar.gz
```

## What It Does

- Detects the Zen data root in common macOS locations.
- Creates timestamped `.tar.gz` backups in `~/Backups/ZenBrowser/`.
- Logs copy and archive operations verbosely.
- Restores from backup with a rollback copy of the existing Zen data directory.

## Notes

- Close Zen before backup or restore for the safest result.
- The script is intended for macOS only.
