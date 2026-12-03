#!/usr/bin/env bash
# Check, verify, unpack, and publish upstream TwitchDropsMiner Linux AppImages.
# Env: UPSTREAM, UPSTREAM_TAG, MAX_DRIFT_SECONDS, RETRY_ATTEMPTS, RETRY_DELAY, DRY_RUN, GITHUB_REPOSITORY.
set -euo pipefail

UPSTREAM="${UPSTREAM:-DevilXD/TwitchDropsMiner}"
UPSTREAM_TAG="${UPSTREAM_TAG:-dev-build}"
MAX_DRIFT_SECONDS="${MAX_DRIFT_SECONDS:-1800}"
RETRY_ATTEMPTS="${RETRY_ATTEMPTS:-3}"
RETRY_DELAY="${RETRY_DELAY:-2}"
DRY_RUN="${DRY_RUN:-0}"

# Defense-in-depth: never publish during pull_request runs even if DRY_RUN is unset.
if [[ "${GITHUB_EVENT_NAME:-}" == "pull_request" ]]; then
  DRY_RUN=1
fi

: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

extract_sha() {
  grep -oE 'Reference commit:[^0-9a-f]*[0-9a-f]{40}' <<<"$1" | grep -oE '[0-9a-f]{40}$' | head -n 1 || true
}

extract_build_date() {
  sed -nE 's/.*Last build date:[^0-9]*([0-9]{4}-[0-9]{2}-[0-9]{2}[ T][0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?([+-][0-9]{2}:?[0-9]{2}|Z)?).*/\1/p' <<<"$1" | head -n 1 || true
}

retry() {
  local attempt=1
  local delay="${RETRY_DELAY}"
  while true; do
    if "$@"; then
      return 0
    fi
    if (( attempt >= RETRY_ATTEMPTS )); then
      return 1
    fi
    echo "Attempt ${attempt}/${RETRY_ATTEMPTS} failed for: $*. Retrying in ${delay}s..." >&2
    if (( delay > 0 )); then
      sleep "${delay}"
      delay=$(( delay * 2 ))
    fi
    attempt=$(( attempt + 1 ))
  done
}

download_asset() {
  local asset_id="$1"
  local dest="$2"
  if gh api -H "Accept: application/octet-stream" "repos/${UPSTREAM}/releases/assets/${asset_id}" > "${dest}.tmp"; then
    mv -f "${dest}.tmp" "${dest}"
    return 0
  fi
  rm -f "${dest}.tmp"
  return 1
}

RELEASE_JSON="$(retry gh api "repos/${UPSTREAM}/releases/tags/${UPSTREAM_TAG}")"
BODY="$(jq -r '.body // ""' <<<"${RELEASE_JSON}")"
SHA="$(extract_sha "${BODY}")"
BUILD_DATE="$(extract_build_date "${BODY}")"

if [[ -z "${SHA}" ]]; then
  echo "::error::Kein Reference commit im Upstream-Release gefunden"
  exit 1
fi

if [[ -z "${BUILD_DATE}" ]]; then
  BUILD_DATE="$(jq -r '.published_at // ""' <<<"${RELEASE_JSON}")"
  if [[ -z "${BUILD_DATE}" ]]; then
    echo "::error::Kein Build-Datum (Last build date oder published_at) im Upstream-Release gefunden"
    exit 1
  fi
  echo "Hinweis: Last build date nicht im Body gefunden, nutze published_at: ${BUILD_DATE}"
fi

build_epoch="$(date -u -d "${BUILD_DATE}" +%s)"
OWN_TAG="dev-${SHA:0:7}"
echo "Upstream commit: ${SHA} -> eigener Tag: ${OWN_TAG}"

if err="$(gh api "repos/${GITHUB_REPOSITORY}/releases/tags/${OWN_TAG}" 2>&1 >/dev/null)"; then
  echo "Release ${OWN_TAG} existiert bereits."
  if [[ "${DRY_RUN}" != "1" ]]; then
    echo "Nichts zu tun."
    exit 0
  fi
  echo "Dry-run: fahre trotz bestehendem Release fort."
elif [[ "${err}" != *"HTTP 404"* ]]; then
  echo "::error::GitHub API Fehler beim Pruefen von ${OWN_TAG}: ${err}"
  exit 1
fi

ASSETS=(
  "Twitch.Drops.Miner.Linux.AppImage-x86_64.zip"
  "Twitch.Drops.Miner.Linux.AppImage-aarch64.zip"
)
ASSET_IDS=()
ASSET_DIGESTS=()
ASSET_EPOCHS=()

for name in "${ASSETS[@]}"; do
  asset_meta="$(jq -r --arg n "${name}" '
    ([(.assets // [])[] | select(.name == $n)][0]) // empty
    | "\(.id // "")|\(.digest // "")|\(.updated_at // "")"
  ' <<<"${RELEASE_JSON}")"

  if [[ -z "${asset_meta}" ]]; then
    echo "::error::Upstream-Asset fehlt: ${name}"
    exit 1
  fi

  # Use '|' so bash IFS does not collapse consecutive whitespace on empty fields.
  IFS='|' read -r asset_id digest updated_at <<<"${asset_meta}"

  if [[ -z "${asset_id}" ]]; then
    echo "::error::Upstream-Asset-ID fehlt fuer ${name}"
    exit 1
  fi

  if [[ "${digest}" != sha256:* ]]; then
    echo "::error::Fehlender oder ungueltiger SHA-256-Digest fuer ${name}: ${digest}"
    exit 1
  fi

  if [[ -z "${updated_at}" ]]; then
    echo "::error::Fehlender updated_at-Zeitstempel fuer ${name}"
    exit 1
  fi

  # Reject assets too far from BUILD_DATE to avoid mixing files from a rolling dev-build mid-update.
  asset_epoch="$(date -u -d "${updated_at}" +%s)"
  drift=$(( asset_epoch - build_epoch ))
  if (( drift < 0 )); then
    drift=$(( -drift ))
  fi
  if (( drift > MAX_DRIFT_SECONDS )); then
    echo "::error::Upstream-Asset ${name} zeitlich zu weit vom Build-Datum entfernt (${updated_at} vs. ${BUILD_DATE}, Differenz ${drift}s > ${MAX_DRIFT_SECONDS}s)"
    exit 1
  fi

  ASSET_IDS+=("${asset_id}")
  ASSET_DIGESTS+=("${digest}")
  ASSET_EPOCHS+=("${asset_epoch}")
done

min_epoch="${ASSET_EPOCHS[0]}"
max_epoch="${ASSET_EPOCHS[0]}"
for epoch in "${ASSET_EPOCHS[@]}"; do
  if (( epoch < min_epoch )); then
    min_epoch="${epoch}"
  fi
  if (( epoch > max_epoch )); then
    max_epoch="${epoch}"
  fi
done
pair_drift=$(( max_epoch - min_epoch ))
if (( pair_drift > MAX_DRIFT_SECONDS )); then
  echo "::error::Upstream-Assets zeitlich inkonsistent (Differenz ${pair_drift}s > ${MAX_DRIFT_SECONDS}s)"
  exit 1
fi

mkdir -p "${WORK_DIR}/dl" "${WORK_DIR}/release_assets"
RELEASE_FILES=()
: > "${WORK_DIR}/zip_sums.txt"

for i in "${!ASSETS[@]}"; do
  name="${ASSETS[$i]}"
  asset_id="${ASSET_IDS[$i]}"
  digest="${ASSET_DIGESTS[$i]}"

  retry download_asset "${asset_id}" "${WORK_DIR}/dl/${name}"

  expected="${digest#sha256:}"
  actual="$(sha256sum "${WORK_DIR}/dl/${name}" | awk '{print $1}')"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "::error::SHA-256-Abweichung fuer ${name}: erwartet ${expected}, erhalten ${actual}"
    exit 1
  fi
  echo "OK ${name} (${actual})"
  echo "${actual}  ${name}" >> "${WORK_DIR}/zip_sums.txt"

  d="${WORK_DIR}/unpack_${name%.zip}"
  mkdir -p "${d}"
  unzip -o -q "${WORK_DIR}/dl/${name}" -d "${d}"
  # Require exactly one .AppImage per ZIP and reject '#' because gh release create treats it as a display-label separator.
  mapfile -d '' matches < <(find "${d}" -type f -name '*.AppImage' -print0)
  if (( ${#matches[@]} == 0 )); then
    echo "::error::Keine .AppImage-Datei in ${name} gefunden"
    exit 1
  fi
  if (( ${#matches[@]} > 1 )); then
    echo "::error::Mehrere .AppImage-Dateien (${#matches[@]}) in ${name} gefunden"
    exit 1
  fi

  base="$(basename "${matches[0]}")"
  if [[ "${base}" == *'#'* || "${base}" =~ [[:cntrl:]] ]]; then
    echo "::error::Unsicherer Dateiname fuer .AppImage in ${name}: ${base}"
    exit 1
  fi

  target="${WORK_DIR}/release_assets/${base}"
  if [[ -e "${target}" ]]; then
    echo "::error::Dateinamen-Konflikt in release_assets: ${target}"
    exit 1
  fi
  mv "${matches[0]}" "${target}"
  RELEASE_FILES+=("${target}")
done

(cd "${WORK_DIR}/release_assets" && sha256sum -- *.AppImage > SHA256SUMS)
RELEASE_FILES+=("${WORK_DIR}/release_assets/SHA256SUMS")

{
  echo "Automated repack of upstream ${UPSTREAM_TAG} (commit ${SHA}, build date ${BUILD_DATE}). Raw .AppImage files, unmodified."
  echo
  echo "SHA-256 of the published files (also attached as \`SHA256SUMS\`):"
  echo '```'
  cat "${WORK_DIR}/release_assets/SHA256SUMS"
  echo '```'
  echo
  echo "SHA-256 of the verified upstream ZIP files:"
  echo '```'
  cat "${WORK_DIR}/zip_sums.txt"
  echo '```'
} > "${WORK_DIR}/notes.md"

ls -l "${RELEASE_FILES[@]}"
cat "${WORK_DIR}/notes.md"

# Re-check upstream metadata before publishing in case dev-build was replaced mid-run.
RELEASE_JSON_AFTER="$(retry gh api "repos/${UPSTREAM}/releases/tags/${UPSTREAM_TAG}")"
BODY_AFTER="$(jq -r '.body // ""' <<<"${RELEASE_JSON_AFTER}")"
SHA_AFTER="$(extract_sha "${BODY_AFTER}")"
if [[ "${SHA_AFTER}" != "${SHA}" ]]; then
  echo "::error::Upstream-Release hat sich waehrend des Laufs geaendert (Commit ${SHA} -> ${SHA_AFTER})"
  exit 1
fi

for i in "${!ASSETS[@]}"; do
  name="${ASSETS[$i]}"
  after_meta="$(jq -r --arg n "${name}" '([(.assets // [])[] | select(.name == $n)][0]) // empty | "\(.id // "")|\(.digest // "")"' <<<"${RELEASE_JSON_AFTER}")"
  expected_meta="${ASSET_IDS[$i]}|${ASSET_DIGESTS[$i]}"
  if [[ "${after_meta}" != "${expected_meta}" ]]; then
    echo "::error::Upstream-Asset ${name} hat sich waehrend des Laufs geaendert (${expected_meta} -> ${after_meta})"
    exit 1
  fi
done

if [[ "${DRY_RUN}" == "1" ]]; then
  echo "Dry-run: ueberspringe gh release create fuer ${OWN_TAG}."
  exit 0
fi

gh release create "${OWN_TAG}" "${RELEASE_FILES[@]}" \
  --repo "${GITHUB_REPOSITORY}" \
  --title "TwitchDropsMiner ${OWN_TAG}" \
  --notes-file "${WORK_DIR}/notes.md"
