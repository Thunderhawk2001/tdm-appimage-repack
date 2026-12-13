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
      tag_name="${endpoint##*/}"
      status="404"
      if [[ -f "${state}/tag_status_${tag_name}" ]]; then
        status="$(cat "${state}/tag_status_${tag_name}")"
      elif [[ -f "${state}/own_tag_status" ]]; then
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

make_zip_from_file() {
  local zip_path="$1"
  local entry_name="$2"
  local src_file="$3"
  python3 - "$zip_path" "$entry_name" "$src_file" <<'PY'
import sys, zipfile
zip_path, entry_name, src_file = sys.argv[1:4]
with zipfile.ZipFile(zip_path, "w") as zf:
    zf.write(src_file, arcname=entry_name)
PY
}

make_fake_appimage() {
  local out_path="$1"
  local e_machine="$2"
  local gui_content="$3"
  local main_content="${4:-$'def main():\n    return 0\n'}"

  local build_dir
  build_dir="$(mktemp -d "${TEST_ROOT}/mkapp.XXXXXX")"
  local appdir="${build_dir}/AppDir"
  local sqfs="${build_dir}/payload.sqfs"
  mkdir -p "${appdir}/usr/src/__pycache__"
  printf '[Desktop Entry]\nName=Twitch Drops Miner\nX-AppImage-Version=16.dev.0123456\n' > "${appdir}/io.github.devilxd.twitchdropsminer.desktop"
  printf '%s' "${gui_content}" > "${appdir}/usr/src/gui.py"
  printf '%s' "${main_content}" > "${appdir}/usr/src/main.py"
  printf '__version__ = "16.dev.0123456"\n' > "${appdir}/usr/src/version.py"
  printf 'FAKEPYC_GUI' > "${appdir}/usr/src/__pycache__/gui.cpython-310.pyc"
  printf 'FAKEPYC_MAIN' > "${appdir}/usr/src/__pycache__/main.cpython-310.pyc"
  printf 'FAKEPYC_VER' > "${appdir}/usr/src/__pycache__/version.cpython-310.pyc"

  mksquashfs "${appdir}" "${sqfs}" -root-owned -noappend -comp zstd -no-progress >/dev/null

  python3 - "${out_path}" "${e_machine}" "${sqfs}" <<'PY'
import hashlib, struct, sys

out_path, e_machine_str, sqfs_path = sys.argv[1:4]
e_machine = int(e_machine_str)

with open(sqfs_path, "rb") as f:
    sqfs = f.read()

e_ehsize = 64
e_phoff = 64
e_phentsize = 56
e_phnum = 1
md5_off = 120
md5_sz = 16
sig_off = 136
sig_sz = 64
shstr_off = 200
shstrtab = b"\x00.shstrtab\x00.digest_md5\x00.sha256_sig\x00"
shstr_padded = shstrtab.ljust(40, b"\x00")
e_shoff = 240
e_shentsize = 64
e_shnum = 4
rt_size = e_shoff + e_shentsize * e_shnum  # 496

e_ident = b"\x7fELF\x02\x01\x01" + b"\x00" * 9
ehdr = e_ident + struct.pack(
    "<HHIQQQIHHHHHH",
    2, e_machine, 1, 0x400000, e_phoff, e_shoff,
    0, e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, 1,
)
phdr = struct.pack("<IIQQQQQQ", 1, 5, 0, 0x400000, 0x400000, rt_size, rt_size, 0x1000)
shdrs = b"".join([
    struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
    struct.pack("<IIQQQQIIQQ", 1, 3, 0, 0, shstr_off, len(shstrtab), 0, 0, 1, 0),
    struct.pack("<IIQQQQIIQQ", 11, 1, 2, 0, md5_off, md5_sz, 0, 0, 1, 0),
    struct.pack("<IIQQQQIIQQ", 23, 1, 2, 0, sig_off, sig_sz, 0, 0, 1, 0),
])

runtime = bytearray(ehdr + phdr + (b"\x00" * md5_sz) + (b"\xaa" * sig_sz) + shstr_padded + shdrs)
assert len(runtime) == rt_size

hash_rt = bytearray(runtime)
hash_rt[md5_off : md5_off + md5_sz] = b"\x00" * md5_sz
hash_rt[sig_off : sig_off + sig_sz] = b"\x00" * sig_sz
runtime[md5_off : md5_off + md5_sz] = hashlib.md5(bytes(hash_rt) + sqfs).digest()

with open(out_path, "wb") as out:
    out.write(runtime)
    out.write(sqfs)
PY

  chmod +x "${out_path}"
  rm -rf "${build_dir}"
}

verify_repacked_appimage() {
  local appimage_path="$1"
  local expected_machine="$2"
  local unpack_dir="$3"
  local sqfs_tmp="${unpack_dir}.sqfs"

  [[ -x "${appimage_path}" ]]

  python3 - "${appimage_path}" "${expected_machine}" "${sqfs_tmp}" <<'PY'
import hashlib, struct, sys

app_path, exp_machine_str, sqfs_out = sys.argv[1:4]
exp_machine = int(exp_machine_str)

with open(app_path, "rb") as f:
    data = f.read()

assert data[:4] == b"\x7fELF" and data[4] == 2 and data[5] == 1
fields = struct.unpack_from("<HHIQQQIHHHHHH", data, 16)
e_machine = fields[1]
e_phoff, e_shoff = fields[4], fields[5]
e_phentsize, e_phnum = fields[8], fields[9]
e_shentsize, e_shnum, e_shstrndx = fields[10], fields[11], fields[12]

assert e_machine == exp_machine, f"expected e_machine {exp_machine}, got {e_machine}"
fs_offset = max(e_shoff + e_shentsize * e_shnum, e_phoff + e_phentsize * e_phnum)
assert data[fs_offset : fs_offset + 4] == b"hsqs", "missing hsqs magic"

_, _, _, _, shstr_off, shstr_sz = struct.unpack_from("<IIQQQQ", data, e_shoff + e_shstrndx * e_shentsize)
shstrtab = data[shstr_off : shstr_off + shstr_sz]
secs = {}
for i in range(e_shnum):
    sh_name, sh_type, _, _, sh_off, sh_sz = struct.unpack_from("<IIQQQQ", data, e_shoff + i * e_shentsize)
    end = shstrtab.find(b"\x00", sh_name)
    name = shstrtab[sh_name:end].decode("ascii")
    if name in (".digest_md5", ".sha256_sig") and sh_type != 8 and sh_sz > 0:
        secs[name] = (sh_off, sh_sz)

md5_off, md5_sz = secs[".digest_md5"]
stored = data[md5_off : md5_off + md5_sz]
buf = bytearray(data)
for off, sz in secs.values():
    buf[off : off + sz] = b"\x00" * sz
calc = hashlib.md5(buf).digest()
assert stored == calc, f".digest_md5 mismatch: stored={stored.hex()} calc={calc.hex()}"

with open(sqfs_out, "wb") as out:
    out.write(data[fs_offset:])
PY

  rm -rf "${unpack_dir}"
  unsquashfs -no-progress -d "${unpack_dir}" "${sqfs_tmp}" >/dev/null
  rm -f "${sqfs_tmp}"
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
  mkdir -p "${state}/patches"
  : > "${state}/calls.log"
  echo "${state}"
}

run_repack() {
  local state="$1"
  local dry_run="${2:-0}"
  local patch_dir="${3:-${state}/patches}"
  local patch_args=(-u PATCH_DIR)
  if [[ "${patch_dir}" != "DEFAULT" ]]; then
    patch_args=("PATCH_DIR=${patch_dir}")
  fi
  env \
    "${patch_args[@]}" \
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

prepare_appimage_case() {
  local name="$1"
  local gui_content="$2"
  local main_content="${3:-$'def main():\n    return 0\n'}"
  local state
  state="$(setup_case "${name}")"
  make_fake_appimage "${state}/orig_x86.AppImage" 62 "${gui_content}" "${main_content}"
  make_fake_appimage "${state}/orig_arm.AppImage" 183 "${gui_content}" "${main_content}"
  make_zip_from_file "${state}/asset_101.zip" "Twitch.Drops.Miner-x86_64.AppImage" "${state}/orig_x86.AppImage"
  make_zip_from_file "${state}/asset_102.zip" "Twitch.Drops.Miner-aarch64.AppImage" "${state}/orig_arm.AppImage"
  write_release_json "${state}/upstream_1.json" \
    "${SHA1}" "Last build date: ${TS_BUILD}" "${TS_ISO}" \
    101 "$(sha_of "${state}/asset_101.zip")" "${TS_ISO}" \
    102 "$(sha_of "${state}/asset_102.zip")" "${TS_ISO}"
  echo "${state}"
}

SAMPLE_GUI_BEFORE=$'# leading 1\n# leading 2\ndef layout():\n    mode = "old_single_frame"\n    return mode\n'
SAMPLE_GUI_AFTER=$'# leading 1\n# leading 2\ndef layout():\n    mode = "per_campaign_canvas"\n    return mode\n'
SAMPLE_PATCH_1=$'--- a/gui.py\n+++ b/gui.py\n@@ -1,3 +1,3 @@\n def layout():\n-    mode = "old_single_frame"\n+    mode = "per_campaign_canvas"\n     return mode\n'
SAMPLE_PATCH_2=$'--- a/main.py\n+++ b/main.py\n@@ -1,2 +1,2 @@\n def main():\n-    return 0\n+    return 1\n'

# 14. Patch applied on x86_64 + aarch64, removes stale .pyc, updates .digest_md5, uses -p1 tag even if unpatched tag exists
state="$(prepare_appimage_case "patch_applied" "${SAMPLE_GUI_BEFORE}")"
printf '%s' "${SAMPLE_PATCH_1}" > "${state}/patches/0001-fix-x11-badalloc.patch"
echo "200" > "${state}/tag_status_dev-0123456"
echo "404" > "${state}/tag_status_dev-0123456-p1"
assert_pass "14. patch applied" run_repack "${state}" 0
grep -qx "release create dev-0123456-p1" "${state}/calls.log"
[[ -f "${state}/published_files/Twitch.Drops.Miner-x86_64.AppImage" ]]
[[ -f "${state}/published_files/Twitch.Drops.Miner-aarch64.AppImage" ]]
[[ -f "${state}/published_files/SHA256SUMS" ]]
verify_repacked_appimage "${state}/published_files/Twitch.Drops.Miner-x86_64.AppImage" 62 "${state}/verify_x86"
verify_repacked_appimage "${state}/published_files/Twitch.Drops.Miner-aarch64.AppImage" 183 "${state}/verify_arm"
for vdir in "${state}/verify_x86" "${state}/verify_arm"; do
  grep -q 'per_campaign_canvas' "${vdir}/usr/src/gui.py"
  assert_not_grep "14. old content removed" "old_single_frame" "${vdir}/usr/src/gui.py"
  grep -qx 'X-AppImage-Version=16.dev.0123456-p1' "${vdir}/io.github.devilxd.twitchdropsminer.desktop"
  grep -qx '__version__ = "16.dev.0123456-p1"' "${vdir}/usr/src/version.py"
  [[ ! -e "${vdir}/usr/src/gui.py.orig" && ! -e "${vdir}/usr/src/gui.py.rej" ]]
  [[ ! -e "${vdir}/usr/src/__pycache__/gui.cpython-310.pyc" ]]
  [[ ! -e "${vdir}/usr/src/__pycache__/version.cpython-310.pyc" ]]
  [[ -f "${vdir}/usr/src/__pycache__/main.cpython-310.pyc" ]]
done
(cd "${state}/published_files" && sha256sum -c SHA256SUMS >/dev/null)
if cmp -s "${state}/orig_x86.AppImage" "${state}/published_files/Twitch.Drops.Miner-x86_64.AppImage"; then
  echo "FAIL [14. patch applied]: x86_64 AppImage unexpectedly unchanged" >&2
  exit 1
fi
if cmp -s "${state}/orig_arm.AppImage" "${state}/published_files/Twitch.Drops.Miner-aarch64.AppImage"; then
  echo "FAIL [14. patch applied]: aarch64 AppImage unexpectedly unchanged" >&2
  exit 1
fi
grep -q "0001-fix-x11-badalloc.patch" "${state}/published_notes.md"
grep -Fq "(\`usr/src/gui.py\`)" "${state}/published_notes.md"
grep -Fq "Version metadata stamped with \`-p1\`: \`*.desktop\` (\`X-AppImage-Version\`), \`usr/src/version.py\` (\`__version__\`)." "${state}/published_notes.md"
grep -q "$(sha256sum "${state}/asset_101.zip" | awk '{print $1}')" "${state}/published_notes.md"
grep -q "$(sha256sum "${state}/published_files/Twitch.Drops.Miner-x86_64.AppImage" | awk '{print $1}')" "${state}/published_notes.md"
assert_not_grep "14. patched notes not unmodified" "unmodified" "${state}/published_notes.md"

# 15. Existing -p1 release exits 0 early without downloading assets
state="$(prepare_standard_case "patched_existing_skip")"
printf '%s' "${SAMPLE_PATCH_1}" > "${state}/patches/0001-fix-x11-badalloc.patch"
echo "200" > "${state}/tag_status_dev-0123456-p1"
assert_pass "15. existing -p1 skip" run_repack "${state}" 0
assert_not_grep "15. existing -p1 skip" "releases/assets/" "${state}/calls.log"
assert_not_grep "15. existing -p1 skip" "release create" "${state}/calls.log"

# 16. Patch already present upstream auto-skips and keeps original .AppImage files unmodified
state="$(prepare_appimage_case "patch_already_upstream" "${SAMPLE_GUI_AFTER}")"
printf '%s' "${SAMPLE_PATCH_1}" > "${state}/patches/0001-fix-x11-badalloc.patch"
echo "404" > "${state}/tag_status_dev-0123456-p1"
assert_pass "16. patch auto-skip" run_repack "${state}" 0
grep -qx "release create dev-0123456-p1" "${state}/calls.log"
cmp -s "${state}/orig_x86.AppImage" "${state}/published_files/Twitch.Drops.Miner-x86_64.AppImage"
cmp -s "${state}/orig_arm.AppImage" "${state}/published_files/Twitch.Drops.Miner-aarch64.AppImage"
grep -q "unmodified" "${state}/published_notes.md"
grep -q "0001-fix-x11-badalloc.patch" "${state}/published_notes.md"
grep -Fq "(\`usr/src/gui.py\`)" "${state}/published_notes.md"
assert_not_grep "16. unpatched notes no stamp" "Version metadata stamped" "${state}/published_notes.md"

# 17. Multi-patch lexical order: 0001 auto-skipped, 0002 applied (only modified file's .pyc deleted)
state="$(prepare_appimage_case "multi_patch_order" "${SAMPLE_GUI_AFTER}")"
printf '%s' "${SAMPLE_PATCH_1}" > "${state}/patches/0001-fix-x11-badalloc.patch"
printf '%s' "${SAMPLE_PATCH_2}" > "${state}/patches/0002-main-ret.patch"
echo "404" > "${state}/tag_status_dev-0123456-p1"
assert_pass "17. multi-patch lexical" run_repack "${state}" 0
verify_repacked_appimage "${state}/published_files/Twitch.Drops.Miner-x86_64.AppImage" 62 "${state}/verify_x86"
verify_repacked_appimage "${state}/published_files/Twitch.Drops.Miner-aarch64.AppImage" 183 "${state}/verify_arm"
for vdir in "${state}/verify_x86" "${state}/verify_arm"; do
  grep -q 'return 1' "${vdir}/usr/src/main.py"
  [[ ! -e "${vdir}/usr/src/__pycache__/main.cpython-310.pyc" ]]
  [[ -f "${vdir}/usr/src/__pycache__/gui.cpython-310.pyc" ]]
done
grep -q "0002-main-ret.patch" "${state}/published_notes.md"
grep -Fq "(\`usr/src/main.py\`)" "${state}/published_notes.md"
grep -q "Skipped downstream patches" "${state}/published_notes.md"
grep -q "0001-fix-x11-badalloc.patch" "${state}/published_notes.md"
grep -Fq "(\`usr/src/gui.py\`)" "${state}/published_notes.md"

# 18. Incompatible gui.py fails hard before creating release
state="$(prepare_appimage_case "incompatible_gui" $'def incompatible():\n    pass\n')"
printf '%s' "${SAMPLE_PATCH_1}" > "${state}/patches/0001-fix-x11-badalloc.patch"
echo "404" > "${state}/tag_status_dev-0123456-p1"
assert_fail "18. incompatible gui.py" run_repack "${state}" 0
assert_not_grep "18. incompatible gui.py" "release create" "${state}/calls.log"

# 19. Non-ELF AppImage fails cleanly when patches are configured
state="$(prepare_standard_case "non_elf_with_patch")"
printf '%s' "${SAMPLE_PATCH_1}" > "${state}/patches/0001-fix-x11-badalloc.patch"
echo "404" > "${state}/tag_status_dev-0123456-p1"
assert_fail "19. non-elf with patch" run_repack "${state}" 0
assert_not_grep "19. non-elf with patch" "release create" "${state}/calls.log"

# 20. Smoke test using repository's default .github/patches/*.patch
real_patch="${SCRIPT_DIR}/../patches/0001-fix-x11-badalloc-1237.patch"
[[ -s "${real_patch}" ]]
synth_gui="$(python3 - "${real_patch}" <<'PY'
import re, sys
with open(sys.argv[1], encoding="utf-8") as f:
    patch_text = f.read()
lines = []
in_gui = False
for raw in patch_text.splitlines(keepends=True):
    if raw.startswith("--- a/"):
        in_gui = raw[6:].split("\t")[0].strip() == "gui.py"
    elif in_gui and raw.startswith("@@ "):
        m = re.match(r"@@ -(\d+)(?:,\d+)? \+\d+(?:,\d+)? @@", raw)
        target_start = int(m.group(1))
        while len(lines) < target_start - 1:
            lines.append("\n")
    elif in_gui and raw.startswith((" ", "-")) and not raw.startswith("--- "):
        lines.append(raw[1:])
sys.stdout.write("".join(lines))
PY
)"
state="$(prepare_appimage_case "repo_default_patch" "${synth_gui}")"
echo "404" > "${state}/tag_status_dev-0123456-p1"
assert_pass "20. repo default patch smoke" run_repack "${state}" 0 DEFAULT
grep -qx "release create dev-0123456-p1" "${state}/calls.log"
verify_repacked_appimage "${state}/published_files/Twitch.Drops.Miner-x86_64.AppImage" 62 "${state}/verify_x86"
verify_repacked_appimage "${state}/published_files/Twitch.Drops.Miner-aarch64.AppImage" 183 "${state}/verify_arm"
for vdir in "${state}/verify_x86" "${state}/verify_arm"; do
  [[ ! -e "${vdir}/usr/src/__pycache__/gui.cpython-310.pyc" ]]
  [[ -f "${vdir}/usr/src/__pycache__/main.cpython-310.pyc" ]]
done
grep -q "0001-fix-x11-badalloc-1237.patch" "${state}/published_notes.md"
grep -Fq -- "- \`0001-fix-x11-badalloc-1237.patch\` (\`usr/src/gui.py\`): Fix Linux X11/Xwayland BadAlloc (X_CreatePixmap) crash with large inventories ([DevilXD/TwitchDropsMiner#1237](https://github.com/DevilXD/TwitchDropsMiner/issues/1237))" "${state}/published_notes.md"
grep -Fq "Version metadata stamped with \`-p1\`: \`*.desktop\` (\`X-AppImage-Version\`), \`usr/src/version.py\` (\`__version__\`)." "${state}/published_notes.md"

echo "All 21 test checks passed."
