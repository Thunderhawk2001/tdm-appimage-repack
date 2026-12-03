> [!WARNING]
> **Experimental / Vibe Coding Test**  
> This repository is merely an automated repackaging pipeline to extract raw `.AppImage` binaries from upstream ZIP releases for integration with **Gear Lever**.  
> No code changes, no support, no guarantees. You have been warned!

Original Repository: https://github.com/DevilXD/TwitchDropsMiner

## How it works

A GitHub Actions workflow ([`repack.yml`](.github/workflows/repack.yml)) delegates the pipeline logic to [`.github/scripts/repack.sh`](.github/scripts/repack.sh) and uses no third-party GitHub Actions (so it stays compatible with `allowed_actions: local_only`). It defines two jobs:

- **`repack`** (`schedule` every 12 hours and `workflow_dispatch`, `contents: write`): checks upstream, verifies assets, and publishes new releases.
- **`test`** (`pull_request` touching `.github/workflows/repack.yml` or `.github/scripts/**`, `contents: read`): runs `shellcheck`, the offline mock test suite ([`.github/scripts/test_repack.sh`](.github/scripts/test_repack.sh)), and a live dry-run (`DRY_RUN=1`).

Pipeline steps:

1. Reads the upstream pre-release `dev-build` and extracts `Reference commit` and `Last build date` (falling back to `published_at`).
2. Exits early if a release named `dev-<first 7 chars of that commit>` already exists in this repository (unless running in dry-run mode).
3. Pre-flight validates both upstream ZIP assets (`Twitch.Drops.Miner.Linux.AppImage-x86_64.zip` and `Twitch.Drops.Miner.Linux.AppImage-aarch64.zip`) for presence, `sha256:` digest, and timestamp consistency (within 30 minutes of the build date and each other) before downloading.
4. Downloads both ZIPs (with retries), verifies their SHA-256 digests against the upstream release API, extracts exactly one `.AppImage` per archive, computes `SHA256SUMS`, re-checks upstream `dev-build` for mid-run updates, and publishes the release.

No upstream source code is stored in this repository.

## Releases

Each release is tagged `dev-<sha7>`, where `<sha7>` is the upstream reference commit the binaries were built from. The release notes list the full commit and the upstream build date.

Files per release:

- `Twitch.Drops.Miner-x86_64.AppImage`
- `Twitch.Drops.Miner-aarch64.AppImage`
- `SHA256SUMS`

The binaries are extracted unmodified from the official upstream release ZIP files.

## License and attribution

The upstream project, [DevilXD/TwitchDropsMiner](https://github.com/DevilXD/TwitchDropsMiner), is licensed under the MIT License, Copyright (c) 2024 DevilXD. The repackaging workflow in this repository is also licensed under the MIT License; the full license text is included in [`LICENSE`](LICENSE).

This repository is not affiliated with or endorsed by the upstream author.

---
