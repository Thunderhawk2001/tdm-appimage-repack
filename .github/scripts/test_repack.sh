#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPACK_SCRIPT="${SCRIPT_DIR}/repack.sh"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "${TEST_ROOT}"' EXIT

mkdir -p "${TEST_ROOT}/bin"

cat > "${TEST_ROOT}/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

state="${FAKE_GH_STATE_DIR:?FAKE_GH_STATE_DIR must be set}"
cmd="${1:-}"
shift || true

case "${cmd}" in
  api)
    while (( $# > 0 )); do
      case "$1" in
        -H)
          shift 2
          ;;
        -*)
          shift
          ;;
        *)
          endpoint="$1"
          shift
          ;;
      esac
    done
    echo "api ${endpoint}" >> "${state}/calls.log"

    if [[ "${endpoint}" == "repos/${UPSTREAM}/releases/tags/${UPSTREAM_TAG}" ]]; then
      count=0
      if [[ -f "${state}/upstream_calls" ]]; then
        count="$(cat "${state}/upstream_calls")"
      fi
      count=$(( count + 1 ))
      echo "${count}" > "${state}/upstream_calls"
      if (( count >= 2 )) && [[ -f "${state}/upstream_2.json" ]]; then
        cat "${state}/upstream_2.json"
      else
        cat "${state}/upstream_1.json"
      fi
      exit 0
    fi

    if [[ "${endpoint}" == repos/*/releases/tags/dev-* ]]; then
      status="404"
      if [[ -f "${state}/own_tag_status" ]]; then
        status="$(cat "${state}/own_tag_status")"
      fi
      case "${status}" in
        200)
          echo '{"id":999}'
          exit 0
          ;;
        404)
          echo "gh: Not Found (HTTP 404)" >&2
          exit 1
          ;;
        *)
          echo "gh: Internal Server Error (HTTP ${status})" >&2
          exit 1
          ;;
      esac
    fi

    if [[ "${endpoint}" == repos/*/releases/assets/* ]]; then
      asset_id="${endpoint##*/}"
      if [[ -f "${state}/fail_once_${asset_id}" ]]; then
        rm -f "${state}/fail_once_${asset_id}"
        echo "gh: Bad Gateway (HTTP 502)" >&2
        exit 1
      fi
      cat "${state}/asset_${asset_id}.zip"
      exit 0
    fi

    echo "unexpected fake gh api endpoint: ${endpoint}" >&2
    exit 1
    ;;

  release)
    sub="${1:-}"
    shift || true
    if [[ "${sub}" != "create" ]]; then
      echo "unexpected fake gh release subcommand: ${sub}" >&2
      exit 1
    fi
    tag="$1"
    shift
    echo "release create ${tag}" >> "${state}/calls.log"
    mkdir -p "${state}/published_files"
    while (( $# > 0 )); do
      case "$1" in
        --repo|--title)
          shift 2
          ;;
        --notes-file)
          cp "$2" "${state}/published_notes.md"
          shift 2
          ;;
        *)
          cp "$1" "${state}/published_files/$(basename "$1")"
          shift
          ;;
      esac
    done
    exit 0
    ;;

  *)
    echo "unexpected fake gh command: ${cmd}" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${TEST_ROOT}/bin/gh"

make_zip() {
  local zip_path="$1"
  shift
  python3 - "$zip_path" "$@" <<'PY'
import sys, zipfile
zip_path = sys.argv[1]
entries = sys.argv[2:]
with zipfile.ZipFile(zip_path, "w") as zf:
    for i in range(0, len(entries), 2):
        zf.writestr(entries[i], entries[i + 1].encode("utf-8"))
PY
}

write_release_json() {
  local out_path="$1"
  local sha="$2"
  local build_line="$3"
  local published_at="$4"
  local id_x86="$5"
  local digest_x86="$6"
  local updated_x86="$7"
  local id_arm="$8"
  local digest_arm="$9"
  local updated_arm="${10}"

  python3 - "$out_path" "$sha" "$build_line" "$published_at" \
    "$id_x86" "$digest_x86" "$updated_x86" \
    "$id_arm" "$digest_arm" "$updated_arm" <<'PY'
import json, sys
(
    out_path, sha, build_line, published_at,
    id_x86, digest_x86, updated_x86,
    id_arm, digest_arm, updated_arm,
) = sys.argv[1:]

body = f"Reference commit: {sha}\n"
if build_line:
    body += f"{build_line}\n"

assets = [
    {
        "name": "Twitch.Drops.Miner.Linux.AppImage-x86_64.zip",
        "id": int(id_x86),
        "digest": digest_x86,
        "updated_at": updated_x86,
    },
    {
        "name": "Twitch.Drops.Miner.Linux.AppImage-aarch64.zip",
        "id": int(id_arm),
        "digest": digest_arm,
        "updated_at": updated_arm,
    },
]
payload = {
    "body": body,
    "published_at": published_at,
    "assets": assets,
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(payload, f)
PY
}

sha_of() {
  sha256sum "$1" | awk '{print "sha256:" $1}'
}

setup_case() {
  local name="$1"
  local state="${TEST_ROOT}/cases/${name}"
  rm -rf "${state}"
  mkdir -p "${state}"
  : > "${state}/calls.log"
  echo "${state}"
}

run_repack() {
  local state="$1"
  local dry_run="${2:-0}"
  PATH="${TEST_ROOT}/bin:${PATH}" \
  FAKE_GH_STATE_DIR="${state}" \
  GITHUB_REPOSITORY="owner/repack-test" \
  GITHUB_EVENT_NAME="" \
  UPSTREAM="DevilXD/TwitchDropsMiner" \
  UPSTREAM_TAG="dev-build" \
  RETRY_DELAY="0" \
  DRY_RUN="${dry_run}" \
  bash "${REPACK_SCRIPT}"
}

assert_fail() {
  local label="$1"
  shift
  if "$@" >"${TEST_ROOT}/last_out" 2>&1; then
    echo "FAIL [${label}]: expected non-zero exit, got 0" >&2
    cat "${TEST_ROOT}/last_out" >&2
    exit 1
  fi
}

assert_pass() {
  local label="$1"
  shift
  if ! "$@" >"${TEST_ROOT}/last_out" 2>&1; then
    echo "FAIL [${label}]: expected exit 0, got failure:" >&2
    cat "${TEST_ROOT}/last_out" >&2
    exit 1
  fi
}

assert_not_grep() {
  local label="$1"
  local pattern="$2"
  local file="$3"
  if grep -q "${pattern}" "${file}"; then
    echo "FAIL [${label}]: unexpected match for '${pattern}' in ${file}" >&2
    cat "${file}" >&2
    exit 1
  fi
}

SHA1="0123456789abcdef0123456789abcdef01234567"
SHA2="fedcba9876543210fedcba9876543210fedcba98"
TS_BUILD="2026-11-22 14:00:00+00:00"
TS_ISO="2026-11-22T14:02:00Z"

prepare_standard_case() {
  local name="$1"
  local state
  state="$(setup_case "${name}")"
  make_zip "${state}/asset_101.zip" "Twitch.Drops.Miner-x86_64.AppImage" "x86-binary"
  make_zip "${state}/asset_102.zip" "Twitch.Drops.Miner-aarch64.AppImage" "arm-binary"
  local d1 d2
  d1="$(sha_of "${state}/asset_101.zip")"
  d2="$(sha_of "${state}/asset_102.zip")"
  write_release_json "${state}/upstream_1.json" \
    "${SHA1}" "Last build date: ${TS_BUILD}" "${TS_ISO}" \
    101 "${d1}" "${TS_ISO}" \
    102 "${d2}" "${TS_ISO}"
  echo "${state}"
}

# 1. Happy path (DRY_RUN=0)
state="$(prepare_standard_case "happy")"
echo "404" > "${state}/own_tag_status"
assert_pass "1. happy path" run_repack "${state}" 0
grep -qx "release create dev-0123456" "${state}/calls.log"
[[ -f "${state}/published_files/Twitch.Drops.Miner-x86_64.AppImage" ]]
[[ -f "${state}/published_files/Twitch.Drops.Miner-aarch64.AppImage" ]]
[[ -f "${state}/published_files/SHA256SUMS" ]]
grep -q "${SHA1}" "${state}/published_notes.md"
grep -q "${TS_BUILD}" "${state}/published_notes.md"

# 2. Existing release (DRY_RUN=0) exits 0 without downloads or publish
state="$(prepare_standard_case "existing_skip")"
echo "200" > "${state}/own_tag_status"
assert_pass "2. existing skip" run_repack "${state}" 0
assert_not_grep "2. existing skip" "releases/assets/" "${state}/calls.log"
assert_not_grep "2. existing skip" "release create" "${state}/calls.log"

# 3. Existing release (DRY_RUN=1) downloads and verifies without publish
state="$(prepare_standard_case "existing_dry_run")"
echo "200" > "${state}/own_tag_status"
assert_pass "3. existing dry-run" run_repack "${state}" 1
grep -q "releases/assets/101" "${state}/calls.log"
grep -q "releases/assets/102" "${state}/calls.log"
assert_not_grep "3. existing dry-run" "release create" "${state}/calls.log"

# 4. Non-404 API error on own tag check fails
state="$(prepare_standard_case "api_500")"
echo "500" > "${state}/own_tag_status"
assert_fail "4. api 500" run_repack "${state}" 0

# 5. Last build date with Z suffix succeeds
state="$(setup_case "z_suffix")"
make_zip "${state}/asset_101.zip" "Twitch.Drops.Miner-x86_64.AppImage" "x86-binary"
make_zip "${state}/asset_102.zip" "Twitch.Drops.Miner-aarch64.AppImage" "arm-binary"
write_release_json "${state}/upstream_1.json" \
  "${SHA1}" "Last build date: 2026-11-22T14:00:00Z" "2026-11-22T14:05:00Z" \
  101 "$(sha_of "${state}/asset_101.zip")" "2026-11-22T14:02:00Z" \
  102 "$(sha_of "${state}/asset_102.zip")" "2026-11-22T14:02:00Z"
echo "404" > "${state}/own_tag_status"
assert_pass "5. Z suffix date" run_repack "${state}" 0
grep -q "2026-11-22T14:00:00Z" "${state}/published_notes.md"

# 6. Missing Last build date falls back to published_at
state="$(setup_case "fallback_date")"
make_zip "${state}/asset_101.zip" "Twitch.Drops.Miner-x86_64.AppImage" "x86-binary"
make_zip "${state}/asset_102.zip" "Twitch.Drops.Miner-aarch64.AppImage" "arm-binary"
write_release_json "${state}/upstream_1.json" \
  "${SHA1}" "" "2026-11-22T14:05:00Z" \
  101 "$(sha_of "${state}/asset_101.zip")" "2026-11-22T14:02:00Z" \
  102 "$(sha_of "${state}/asset_102.zip")" "2026-11-22T14:02:00Z"
echo "404" > "${state}/own_tag_status"
assert_pass "6. fallback published_at" run_repack "${state}" 0
grep -q "2026-11-22T14:05:00Z" "${state}/published_notes.md"

# 7. Stale asset (2 hours older than BUILD_DATE) fails before downloading
state="$(setup_case "stale_asset")"
make_zip "${state}/asset_101.zip" "Twitch.Drops.Miner-x86_64.AppImage" "x86-binary"
make_zip "${state}/asset_102.zip" "Twitch.Drops.Miner-aarch64.AppImage" "arm-binary"
write_release_json "${state}/upstream_1.json" \
  "${SHA1}" "Last build date: 2026-11-22 14:00:00+00:00" "2026-11-22T14:02:00Z" \
  101 "$(sha_of "${state}/asset_101.zip")" "2026-11-22T12:00:00Z" \
  102 "$(sha_of "${state}/asset_102.zip")" "2026-11-22T14:02:00Z"
echo "404" > "${state}/own_tag_status"
assert_fail "7. stale asset" run_repack "${state}" 0
assert_not_grep "7. stale asset" "releases/assets/" "${state}/calls.log"

# 8. Mid-run upstream change fails before release create
state="$(prepare_standard_case "mid_run_change")"
write_release_json "${state}/upstream_2.json" \
  "${SHA2}" "Last build date: ${TS_BUILD}" "${TS_ISO}" \
  101 "$(sha_of "${state}/asset_101.zip")" "${TS_ISO}" \
  102 "$(sha_of "${state}/asset_102.zip")" "${TS_ISO}"
echo "404" > "${state}/own_tag_status"
assert_fail "8. mid-run upstream change" run_repack "${state}" 0
assert_not_grep "8. mid-run upstream change" "release create" "${state}/calls.log"

# 9. Digest mismatch fails
state="$(prepare_standard_case "bad_digest")"
printf 'corrupted' > "${state}/asset_101.zip"
echo "404" > "${state}/own_tag_status"
assert_fail "9. digest mismatch" run_repack "${state}" 0

# 10. Missing digest on second asset fails before downloading first asset
state="$(setup_case "missing_digest_second")"
make_zip "${state}/asset_101.zip" "Twitch.Drops.Miner-x86_64.AppImage" "x86-binary"
make_zip "${state}/asset_102.zip" "Twitch.Drops.Miner-aarch64.AppImage" "arm-binary"
write_release_json "${state}/upstream_1.json" \
  "${SHA1}" "Last build date: ${TS_BUILD}" "${TS_ISO}" \
  101 "$(sha_of "${state}/asset_101.zip")" "${TS_ISO}" \
  102 "" "${TS_ISO}"
echo "404" > "${state}/own_tag_status"
assert_fail "10. missing digest on 2nd asset" run_repack "${state}" 0
assert_not_grep "10. missing digest on 2nd asset" "releases/assets/" "${state}/calls.log"

# 11. Multiple AppImage files in one ZIP fail
state="$(setup_case "multi_appimage")"
make_zip "${state}/asset_101.zip" \
  "One.AppImage" "one" \
  "Two.AppImage" "two"
make_zip "${state}/asset_102.zip" "Twitch.Drops.Miner-aarch64.AppImage" "arm-binary"
write_release_json "${state}/upstream_1.json" \
  "${SHA1}" "Last build date: ${TS_BUILD}" "${TS_ISO}" \
  101 "$(sha_of "${state}/asset_101.zip")" "${TS_ISO}" \
  102 "$(sha_of "${state}/asset_102.zip")" "${TS_ISO}"
echo "404" > "${state}/own_tag_status"
assert_fail "11. multiple AppImages" run_repack "${state}" 0

# 12a. Unsafe '#' in AppImage filename fails
state="$(setup_case "unsafe_hash_name")"
make_zip "${state}/asset_101.zip" "Twitch#Miner.AppImage" "x86-binary"
make_zip "${state}/asset_102.zip" "Twitch.Drops.Miner-aarch64.AppImage" "arm-binary"
write_release_json "${state}/upstream_1.json" \
  "${SHA1}" "Last build date: ${TS_BUILD}" "${TS_ISO}" \
  101 "$(sha_of "${state}/asset_101.zip")" "${TS_ISO}" \
  102 "$(sha_of "${state}/asset_102.zip")" "${TS_ISO}"
echo "404" > "${state}/own_tag_status"
assert_fail "12a. unsafe # filename" run_repack "${state}" 0

# 12b. Duplicate basename collision across ZIPs fails
state="$(setup_case "duplicate_basename")"
make_zip "${state}/asset_101.zip" "a/Same.AppImage" "x86-binary"
make_zip "${state}/asset_102.zip" "b/Same.AppImage" "arm-binary"
write_release_json "${state}/upstream_1.json" \
  "${SHA1}" "Last build date: ${TS_BUILD}" "${TS_ISO}" \
  101 "$(sha_of "${state}/asset_101.zip")" "${TS_ISO}" \
  102 "$(sha_of "${state}/asset_102.zip")" "${TS_ISO}"
echo "404" > "${state}/own_tag_status"
assert_fail "12b. duplicate basename" run_repack "${state}" 0

# 13. Transient download failure retries and succeeds
state="$(prepare_standard_case "retry_download")"
: > "${state}/fail_once_101"
echo "404" > "${state}/own_tag_status"
assert_pass "13. retry transient download" run_repack "${state}" 0
grep -qx "release create dev-0123456" "${state}/calls.log"

echo "All 14 test checks passed."
