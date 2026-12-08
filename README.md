## fix-flac

A simple bash script designed to convert a library of .flac files to a uniform 16-bit 44.1kHz with a uniform FLAC max block size (4608 samples), for better compatibility with music players (some players glitch on files encoded with unusual block sizes), and to make library size more consistent.

Tags, cover art, and cuesheets are preserved byte-for-byte: the script re-encodes the audio with the reference `flac` encoder (the only encoder that can set the block size) and transplants the original file's metadata blocks onto it. The stale SEEKTABLE is dropped.

### Dependencies
- Linux, Windows (WSL)
- ffmpeg
- FLAC plugins including metaflac and the flac CLI
- bash, coreutils (dd, od, head, tail)

### Usage

```bash
$ fix-flac --help
Usage: fix-flac [options] [library-path]

Converts every FLAC under the given path (recursively) to
16-bit / 44100 Hz. Already-conforming files are left
untouched, so this is safe to run as often as you like.

Options:
  -j, --jobs N           Probe/convert up to N files in parallel
                         (default: 16)
  -k, --keep-originals   Copy originals to .originals-<timestamp>/ before replacing
  -n, --dry-run          Show what would be converted, change nothing
  -h, --help             Show this help

Default library path: current directory
```
