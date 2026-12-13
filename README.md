> [!WARNING]
> **Experimental / Vibe Coding Test**  
> This repository is an automated repackaging pipeline for upstream `.AppImage` binaries with **Gear Lever** integration and optional minimal downstream fixes from [`.github/patches/`](.github/patches).  
> No upstream feature development, no support, no guarantees. You have been warned!

Original Repository: https://github.com/DevilXD/TwitchDropsMiner

## Included Downstream Patches

Every downstream fix lives in [`.github/patches/`](.github/patches), is applied on top of the verified upstream `.AppImage` binaries (`x86_64` and `aarch64`), and is automatically skipped once merged upstream:

| Patch | Patched file(s) | Upstream issue | What changed |
| --- | --- | --- | --- |
| [`0001-fix-x11-badalloc-1237.patch`](.github/patches/0001-fix-x11-badalloc-1237.patch) | `usr/src/gui.py` | [DevilXD/TwitchDropsMiner#1237](https://github.com/DevilXD/TwitchDropsMiner/issues/1237) | Fixes Linux X11/Xwayland `BadAlloc` (`X_CreatePixmap`) crash with large inventories (~140+ campaigns) by giving each campaign frame in `InventoryOverview` its own hidden-by-default `tk.Canvas` window item instead of packing all campaigns into one tall `ttk.Frame` exceeding X11's 32,767 px pixmap limit. |

Whenever at least one patch is applied, `repack.sh` also appends `-${PATCH_REV}` (e.g. `-p1`) to `X-AppImage-Version` in `*.desktop` and `__version__` in `usr/src/version.py` (and removes stale `.pyc` bytecode caches for modified modules) so **Gear Lever** and the app window title clearly distinguish patched builds from upstream. If all patches are skipped, the upstream `.AppImage` binaries remain byte-for-byte unmodified.

## How it works

A GitHub Actions workflow ([`repack.yml`](.github/workflows/repack.yml)) delegates the pipeline logic to [`.github/scripts/repack.sh`](.github/scripts/repack.sh) and uses no third-party GitHub Actions or external `appimagetool` binaries (so it stays compatible with `allowed_actions: local_only`). Both jobs ensure `squashfs-tools` and `patch` from Ubuntu packages:

- **`repack`** (`schedule` every 12 hours and `workflow_dispatch`, `contents: write`): checks upstream, verifies assets, applies optional downstream patches, and publishes new releases.
- **`test`** (`pull_request` touching `.github/workflows/repack.yml`, `.github/scripts/**`, or `.github/patches/**`, `contents: read`): runs `shellcheck`, the offline mock test suite ([`.github/scripts/test_repack.sh`](.github/scripts/test_repack.sh)), and a live dry-run (`DRY_RUN=1`).

Pipeline steps:

1. Reads the upstream pre-release `dev-build` and extracts `Reference commit` and `Last build date` (falling back to `published_at`).
2. Computes the target tag (`dev-<sha7>` or `dev-<sha7>-<PATCH_REV>` when `.github/patches/*.patch` files exist) and exits early if that release already exists in this repository (unless running in dry-run mode).
3. Pre-flight validates both upstream ZIP assets (`Twitch.Drops.Miner.Linux.AppImage-x86_64.zip` and `Twitch.Drops.Miner.Linux.AppImage-aarch64.zip`) for presence, `sha256:` digest, and timestamp consistency (within 30 minutes of the build date and each other) before downloading.
4. Downloads both ZIPs (with retries), verifies their SHA-256 digests against the upstream release API, extracts exactly one `.AppImage` per archive, applies any pending patches from `.github/patches/` across both `x86_64` and `aarch64`, computes `SHA256SUMS`, re-checks upstream `dev-build` for mid-run updates, and publishes the release.

No upstream source code is stored in this repository.

## Patches & Tagging

- **Patch directory (`.github/patches/*.patch`)**: Patch files are discovered and processed in strict lexical order (`LC_ALL=C`).
- **Architecture-independent patching (`x86_64` & `aarch64`)**: Because `aarch64` AppImages cannot execute `--appimage-extract` on an `x86_64` GitHub runner, `repack.sh` parses each Type-2 ELF64 header in Python to separate the runtime from the appended `hsqs` SquashFS payload, unpacks with `unsquashfs`, and runs `patch -d "<squashfs_root>/usr/src" -p1`:
  - First runs a reverse dry-run (`patch --dry-run -R -p1 -s --force`): if upstream already contains the change, the patch is cleanly skipped.
  - Otherwise applies forward (`patch --forward -p1 --batch --no-backup-if-mismatch -r -`); any conflict aborts the run before publishing.
  - Deletes stale Python bytecode caches (`<squashfs_root>/usr/src/__pycache__/<module>.*.pyc`) for patched modules so Python loads the patched source.
  - Only when at least one patch was applied: appends `-${PATCH_REV}` to `X-AppImage-Version` in `<squashfs_root>/*.desktop` and `__version__` in `usr/src/version.py` (invalidating `version.*.pyc` so Gear Lever and the window title display `16.dev.<sha7>-p<N>`), repacks with `mksquashfs ... -root-owned -noappend -comp zstd`, prepends the original ELF runtime, sets `+x`, and recalculates the 16-byte ELF `.digest_md5` section (zeroing `.digest_md5` and `.sha256_sig` while hashing). If all patches were skipped, the original `.AppImage` binary is left untouched.
- **Tagging (`dev-<sha7>-p<N>`)**: Whenever `.github/patches/*.patch` files are configured, `PATCH_REV` (default `p1`, producing tags like `dev-99d12fd-p1`) is appended to `OWN_TAG` before the early existence check. Existing unpatched releases (such as `dev-99d12fd`) therefore still get a patched `-p1` release immediately, while subsequent cron runs skip early once `dev-99d12fd-p1` exists. Bump `PATCH_REV` (or pass the optional `workflow_dispatch` `patch_rev` input, e.g. `p2`) if patches or metadata change for an already-published upstream commit.

## Releases

Each release is tagged `dev-<sha7>` (when no patches are configured) or `dev-<sha7>-p<N>` (when `.github/patches/*.patch` files exist), where `<sha7>` is the upstream reference commit the binaries were built from. Release notes list the full commit, upstream build date, applied/skipped patches (with affected files, summary, and upstream issue link), stamped version metadata (when patched), upstream ZIP SHA-256 checksums, and published `SHA256SUMS`.

Files per release (asset names stay constant so **Gear Lever** detects updates automatically):

- `Twitch.Drops.Miner-x86_64.AppImage`
- `Twitch.Drops.Miner-aarch64.AppImage`
- `SHA256SUMS`

When no patches are applied (none configured, or all already present upstream), the `.AppImage` binaries are published unmodified from the official upstream release ZIP files. Otherwise, they contain only the documented downstream patches applied on top of the verified upstream binaries.

## License and attribution

The upstream project, [DevilXD/TwitchDropsMiner](https://github.com/DevilXD/TwitchDropsMiner), is licensed under the MIT License, Copyright (c) 2024 DevilXD. The repackaging workflow in this repository is also licensed under the MIT License; the full license text is included in [`LICENSE`](LICENSE).

This repository is not affiliated with or endorsed by the upstream author.

---
