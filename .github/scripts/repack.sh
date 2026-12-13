#!/usr/bin/env bash
# Check, verify, unpack, optionally patch, and publish upstream TwitchDropsMiner Linux AppImages.
# Env: UPSTREAM, UPSTREAM_TAG, MAX_DRIFT_SECONDS, RETRY_ATTEMPTS, RETRY_DELAY, DRY_RUN, PATCH_DIR, PATCH_REV, GITHUB_REPOSITORY.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
UPSTREAM="${UPSTREAM:-DevilXD/TwitchDropsMiner}"
UPSTREAM_TAG="${UPSTREAM_TAG:-dev-build}"
MAX_DRIFT_SECONDS="${MAX_DRIFT_SECONDS:-1800}"
RETRY_ATTEMPTS="${RETRY_ATTEMPTS:-3}"
RETRY_DELAY="${RETRY_DELAY:-2}"
DRY_RUN="${DRY_RUN:-0}"
PATCH_DIR="${PATCH_DIR:-${REPO_ROOT}/.github/patches}"
PATCH_REV="${PATCH_REV:-p1}"

# Defense-in-depth: never publish during pull_request runs even if DRY_RUN is unset.
if [[ "${GITHUB_EVENT_NAME:-}" == "pull_request" ]]; then
  DRY_RUN=1
fi

: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"

WORK_DIR="$(mktemp -d)"
cleanup_work_dir() {
  chmod -R u+w "${WORK_DIR}" 2>/dev/null || true
  rm -rf "${WORK_DIR}"
}
trap cleanup_work_dir EXIT

PATCH_FILES=()
if [[ -d "${PATCH_DIR}" ]]; then
  mapfile -d '' PATCH_FILES < <(find "${PATCH_DIR}" -maxdepth 1 -type f -name '*.patch' -print0 | LC_ALL=C sort -z)
fi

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

appimage_tool() {
  python3 - "$@" <<'PY'
import glob
import hashlib
import os
import re
import struct
import sys


def parse_elf64_header(f):
    f.seek(0)
    hdr = f.read(64)
    if len(hdr) < 64 or hdr[:4] != b"\x7fELF":
        raise RuntimeError("Not an ELF binary")
    if hdr[4] != 2:
        raise RuntimeError(f"Unsupported ELF class {hdr[4]} (expected ELF64)")
    if hdr[5] == 1:
        endian = "<"
    elif hdr[5] == 2:
        endian = ">"
    else:
        raise RuntimeError(f"Unsupported ELF endianness {hdr[5]}")
    fields = struct.unpack_from(f"{endian}HHIQQQIHHHHHH", hdr, 16)
    return endian, {
        "e_phoff": fields[4],
        "e_shoff": fields[5],
        "e_phentsize": fields[8],
        "e_phnum": fields[9],
        "e_shentsize": fields[10],
        "e_shnum": fields[11],
        "e_shstrndx": fields[12],
    }


def cmd_split(appimage_path, runtime_out, sqfs_out):
    with open(appimage_path, "rb") as f:
        _, elf = parse_elf64_header(f)
        fs_offset = max(
            elf["e_shoff"] + elf["e_shentsize"] * elf["e_shnum"],
            elf["e_phoff"] + elf["e_phentsize"] * elf["e_phnum"],
        )
        file_size = os.fstat(f.fileno()).st_size
        if fs_offset <= 0 or fs_offset >= file_size - 4:
            raise RuntimeError(f"Invalid SquashFS offset {fs_offset} for size {file_size}")
        f.seek(fs_offset)
        magic = f.read(4)
        if magic != b"hsqs":
            raise RuntimeError(f"Expected 'hsqs' magic at offset {fs_offset}, got {magic!r}")

        chunk_size = 1024 * 1024
        f.seek(0)
        remaining = fs_offset
        with open(runtime_out, "wb") as out_rt:
            while remaining > 0:
                chunk = f.read(min(chunk_size, remaining))
                if not chunk:
                    raise RuntimeError("Unexpected EOF reading ELF runtime")
                out_rt.write(chunk)
                remaining -= len(chunk)

        with open(sqfs_out, "wb") as out_sq:
            while True:
                chunk = f.read(chunk_size)
                if not chunk:
                    break
                out_sq.write(chunk)


def hash_py_tree(src_dir):
    entries = {}
    for root, dirs, files in os.walk(src_dir):
        dirs[:] = [d for d in dirs if d != "__pycache__"]
        for name in files:
            if not name.endswith(".py"):
                continue
            full_path = os.path.join(root, name)
            rel_path = os.path.relpath(full_path, src_dir).replace(os.sep, "/")
            h = hashlib.sha256()
            with open(full_path, "rb") as f:
                while True:
                    chunk = f.read(65536)
                    if not chunk:
                        break
                    h.update(chunk)
            entries[rel_path] = h.hexdigest()
    return entries


def cmd_snapshot_py(src_dir, snapshot_out):
    entries = hash_py_tree(src_dir)
    with open(snapshot_out, "w", encoding="utf-8") as f:
        for rel_path in sorted(entries):
            f.write(f"{rel_path}\t{entries[rel_path]}\n")


def cmd_stamp_version(sqfs_root, patch_rev):
    suffix = f"-{patch_rev}"

    for desktop_path in sorted(glob.glob(os.path.join(sqfs_root, "*.desktop"))):
        with open(desktop_path, "r", encoding="utf-8") as f:
            orig = f.read()

        def repl_desktop(m):
            val = m.group(1).strip()
            if not val or val.endswith(suffix):
                return m.group(0)
            return f"X-AppImage-Version={val}{suffix}"

        updated = re.sub(r"^X-AppImage-Version=(.+)$", repl_desktop, orig, flags=re.MULTILINE)
        if updated != orig:
            with open(desktop_path, "w", encoding="utf-8") as f:
                f.write(updated)
            print(f"Stamped {os.path.basename(desktop_path)} with {suffix}")

    version_py = os.path.join(sqfs_root, "usr", "src", "version.py")
    if os.path.isfile(version_py):
        with open(version_py, "r", encoding="utf-8") as f:
            orig = f.read()

        def repl_ver(m):
            val = m.group(2)
            if val.endswith(suffix):
                return m.group(0)
            return f"{m.group(1)}{val}{suffix}{m.group(3)}"

        updated = re.sub(
            r'^(__version__\s*=\s*["\'])([^"\']+)(["\'])',
            repl_ver,
            orig,
            flags=re.MULTILINE,
        )
        if updated != orig:
            with open(version_py, "w", encoding="utf-8") as f:
                f.write(updated)
            print(f"Stamped usr/src/version.py with {suffix}")


def cmd_clean_pyc(src_dir, snapshot_in):
    before = {}
    with open(snapshot_in, "r", encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line:
                continue
            rel_path, digest = line.split("\t", 1)
            before[rel_path] = digest

    after = hash_py_tree(src_dir)
    for rel_path, digest in sorted(after.items()):
        if before.get(rel_path) == digest:
            continue
        full_path = os.path.join(src_dir, *rel_path.split("/"))
        parent_dir = os.path.dirname(full_path)
        stem = os.path.splitext(os.path.basename(full_path))[0]
        candidates = glob.glob(os.path.join(parent_dir, "__pycache__", f"{glob.escape(stem)}.*.pyc"))
        direct_pyc = os.path.join(parent_dir, f"{stem}.pyc")
        if os.path.isfile(direct_pyc):
            candidates.append(direct_pyc)
        for pyc_path in sorted(set(candidates)):
            os.remove(pyc_path)
            print(f"Removed stale bytecode cache: {os.path.relpath(pyc_path, src_dir)}")


def cmd_update_md5(appimage_path):
    with open(appimage_path, "r+b") as f:
        endian, elf = parse_elf64_header(f)
        file_size = os.fstat(f.fileno()).st_size
        e_shoff = elf["e_shoff"]
        e_shentsize = elf["e_shentsize"]
        e_shnum = elf["e_shnum"]
        e_shstrndx = elf["e_shstrndx"]

        if e_shoff <= 0 or e_shnum <= 0 or e_shentsize < 64 or e_shstrndx >= e_shnum:
            raise RuntimeError("Invalid ELF64 section table metadata")
        if e_shoff + e_shentsize * e_shnum > file_size:
            raise RuntimeError("ELF64 section table extends beyond EOF")

        shdr_fmt = f"{endian}IIQQQQ"
        f.seek(e_shoff + e_shstrndx * e_shentsize)
        _, _, _, _, shstr_off, shstr_size = struct.unpack(shdr_fmt, f.read(40))
        if shstr_off + shstr_size > file_size:
            raise RuntimeError("ELF64 shstrtab extends beyond EOF")
        f.seek(shstr_off)
        shstrtab = f.read(shstr_size)

        target_sections = {}
        for i in range(e_shnum):
            f.seek(e_shoff + i * e_shentsize)
            sh_name, sh_type, _, _, sh_offset, sh_size = struct.unpack(shdr_fmt, f.read(40))
            if sh_name >= len(shstrtab):
                continue
            end = shstrtab.find(b"\x00", sh_name)
            sec_name = shstrtab[sh_name : end if end != -1 else len(shstrtab)].decode("ascii", errors="replace")
            if sec_name in (".digest_md5", ".sha256_sig") and sh_type != 8 and sh_size > 0:
                target_sections[sec_name] = (sh_offset, sh_size)

        if ".digest_md5" not in target_sections:
            raise RuntimeError("Missing .digest_md5 section in ELF64 header")
        md5_off, md5_size = target_sections[".digest_md5"]
        if md5_size != 16:
            raise RuntimeError(f"Unexpected .digest_md5 size {md5_size} (expected 16)")

        zero_ranges = sorted((off, off + sz) for off, sz in target_sections.values())
        prev_end = 0
        for r_start, r_end in zero_ranges:
            if r_start < prev_end or r_end > file_size:
                raise RuntimeError("Invalid or overlapping ELF64 digest/signature section ranges")
            prev_end = r_end

        h = hashlib.md5()
        pos = 0
        f.seek(0)
        chunk_size = 1024 * 1024
        for r_start, r_end in zero_ranges:
            while pos < r_start:
                chunk = f.read(min(chunk_size, r_start - pos))
                if not chunk:
                    raise RuntimeError("Unexpected EOF hashing AppImage")
                h.update(chunk)
                pos += len(chunk)
            h.update(b"\x00" * (r_end - r_start))
            f.seek(r_end)
            pos = r_end
        while pos < file_size:
            chunk = f.read(chunk_size)
            if not chunk:
                break
            h.update(chunk)
            pos += len(chunk)

        f.seek(md5_off)
        f.write(h.digest())


def cmd_describe_patch(patch_path):
    """Emit a Markdown bullet summarizing a patch's affected files, description, and bug link."""
    patch_name = os.path.basename(patch_path)
    description = ""
    bug_url = ""
    files = []
    in_header = True
    last_old_rel = ""

    with open(patch_path, "r", encoding="utf-8", errors="replace") as f:
        for raw_line in f:
            line = raw_line.rstrip("\r\n")
            if in_header:
                if line == "---" or line.startswith(("diff --git ", "--- ")):
                    in_header = False
                else:
                    m_desc = re.match(r"^Description:\s*(.+)$", line, re.IGNORECASE)
                    if m_desc and not description:
                        description = m_desc.group(1).strip()
                    m_subj = re.match(r"^Subject:\s*(?:\[PATCH[^\]]*\]\s*)?(.+)$", line, re.IGNORECASE)
                    if m_subj and not description:
                        description = m_subj.group(1).strip()
                    m_bug = re.match(r"^Bug(?:-[A-Za-z0-9-]+)?:\s*(\S+)\s*$", line, re.IGNORECASE)
                    if m_bug and not bug_url:
                        bug_url = m_bug.group(1).strip()

            if line.startswith("--- "):
                old_target = line[4:].split("\t", 1)[0].strip()
                if old_target != "/dev/null" and "/" in old_target:
                    last_old_rel = old_target.split("/", 1)[1]
                else:
                    last_old_rel = ""
            elif line.startswith("+++ "):
                new_target = line[4:].split("\t", 1)[0].strip()
                rel = ""
                if new_target == "/dev/null":
                    rel = last_old_rel
                elif "/" in new_target:
                    rel = new_target.split("/", 1)[1]
                elif new_target:
                    rel = new_target
                if rel:
                    disp = f"usr/src/{rel}"
                    if disp not in files:
                        files.append(disp)
                last_old_rel = ""

    bug_md = ""
    if bug_url:
        m_gh = re.match(
            r"^https://github\.com/([^/\s]+/[^/\s]+)/(?:issues|pull)/(\d+)/?$",
            bug_url,
        )
        if m_gh:
            bug_md = f"[{m_gh.group(1)}#{m_gh.group(2)}]({bug_url})"
        else:
            bug_md = bug_url

    bullet = f"- `{patch_name}`"
    if files:
        bullet += " (" + ", ".join(f"`{p}`" for p in files) + ")"
    if description and bug_md:
        bullet += f": {description} ({bug_md})"
    elif description:
        bullet += f": {description}"
    elif bug_md:
        bullet += f" ({bug_md})"
    print(bullet)


def main():
    cmd = sys.argv[1]
    if cmd == "split":
        cmd_split(*sys.argv[2:5])
    elif cmd == "snapshot-py":
        cmd_snapshot_py(*sys.argv[2:4])
    elif cmd == "clean-pyc":
        cmd_clean_pyc(*sys.argv[2:4])
    elif cmd == "stamp-version":
        cmd_stamp_version(*sys.argv[2:4])
    elif cmd == "describe-patch":
        cmd_describe_patch(*sys.argv[2:3])
    elif cmd == "update-md5":
        cmd_update_md5(*sys.argv[2:3])
    else:
        raise RuntimeError(f"Unknown subcommand: {cmd}")


if __name__ == "__main__":
    main()
PY
}

patch_appimage() {
  local idx="$1"
  local target_path="$2"
  local base
  base="$(basename "${target_path}")"

  local app_work="${WORK_DIR}/patch_${idx}"
  local sqfs_root="${app_work}/squashfs-root"
  mkdir -p "${app_work}"

  if ! appimage_tool split "${target_path}" "${app_work}/runtime.bin" "${app_work}/payload.sqfs"; then
    echo "::error::ELF64/SquashFS-Trennung fehlgeschlagen fuer ${base}"
    exit 1
  fi

  if ! unsquashfs -no-progress -d "${sqfs_root}" "${app_work}/payload.sqfs" >/dev/null; then
    echo "::error::unsquashfs fehlgeschlagen fuer ${base}"
    exit 1
  fi

  if [[ ! -d "${sqfs_root}/usr/src" ]]; then
    echo "::error::Verzeichnis usr/src fehlt im entpackten AppImage ${base}"
    exit 1
  fi

  appimage_tool snapshot-py "${sqfs_root}/usr/src" "${app_work}/py_before.tsv"

  local arch_applied=()
  local arch_skipped=()
  local patch_file patch_name
  for patch_file in "${PATCH_FILES[@]}"; do
    patch_name="$(basename "${patch_file}")"
    if patch -d "${sqfs_root}/usr/src" --dry-run -R -p1 -s --force < "${patch_file}" >/dev/null 2>&1; then
      echo "Ueberspringe Patch ${patch_name} fuer ${base} (bereits in Upstream enthalten)."
      arch_skipped+=("${patch_name}")
    else
      echo "Wende Patch ${patch_name} auf ${base} an..."
      if ! patch -d "${sqfs_root}/usr/src" --forward -p1 --batch --no-backup-if-mismatch -r - < "${patch_file}"; then
        echo "::error::Patch fehlgeschlagen fuer ${base}: ${patch_name}"
        exit 1
      fi
      arch_applied+=("${patch_name}")
    fi
  done

  if (( idx == 0 )); then
    APPLIED_PATCHES=("${arch_applied[@]}")
    SKIPPED_PATCHES=("${arch_skipped[@]}")
  else
    local mismatch=0 k
    if (( ${#arch_applied[@]} != ${#APPLIED_PATCHES[@]} || ${#arch_skipped[@]} != ${#SKIPPED_PATCHES[@]} )); then
      mismatch=1
    else
      for k in "${!arch_applied[@]}"; do
        [[ "${arch_applied[$k]}" == "${APPLIED_PATCHES[$k]}" ]] || mismatch=1
      done
      for k in "${!arch_skipped[@]}"; do
        [[ "${arch_skipped[$k]}" == "${SKIPPED_PATCHES[$k]}" ]] || mismatch=1
      done
    fi
    if (( mismatch != 0 )); then
      echo "::error::Inkonsistenter Patch-Status zwischen Architekturen fuer ${base}"
      exit 1
    fi
  fi

  if (( ${#arch_applied[@]} > 0 )); then
    appimage_tool stamp-version "${sqfs_root}" "${PATCH_REV}"
    appimage_tool clean-pyc "${sqfs_root}/usr/src" "${app_work}/py_before.tsv"
    mksquashfs "${sqfs_root}" "${app_work}/repacked.sqfs" -root-owned -noappend -comp zstd -no-progress >/dev/null
    cat "${app_work}/runtime.bin" "${app_work}/repacked.sqfs" > "${target_path}.patched"
    chmod +x "${target_path}.patched"
    appimage_tool update-md5 "${target_path}.patched"
    mv -f "${target_path}.patched" "${target_path}"
    echo "Gepatchtes AppImage neu verpackt: ${base}"
  else
    echo "Keine Patches angewendet fuer ${base}; behalte Original-AppImage unveraendert."
  fi

  chmod -R u+w "${app_work}" 2>/dev/null || true
  rm -rf "${app_work}"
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
if (( ${#PATCH_FILES[@]} > 0 )); then
  if [[ ! "${PATCH_REV}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "::error::Ungueltiges PATCH_REV: ${PATCH_REV}"
    exit 1
  fi
  OWN_TAG="dev-${SHA:0:7}-${PATCH_REV}"
else
  OWN_TAG="dev-${SHA:0:7}"
fi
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

if (( ${#PATCH_FILES[@]} > 0 )); then
  for cmd in unsquashfs mksquashfs patch python3; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
      echo "::error::Benoetigtes Werkzeug fehlt fuer AppImage-Patching: ${cmd}"
      exit 1
    fi
  done
  echo "Konfigurierte Downstream-Patches (${#PATCH_FILES[@]}, Revision ${PATCH_REV})"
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
APPLIED_PATCHES=()
SKIPPED_PATCHES=()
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
  if (( ${#PATCH_FILES[@]} > 0 )); then
    patch_appimage "${i}" "${target}"
  fi
  RELEASE_FILES+=("${target}")
done

(cd "${WORK_DIR}/release_assets" && sha256sum -- *.AppImage > SHA256SUMS)
RELEASE_FILES+=("${WORK_DIR}/release_assets/SHA256SUMS")

{
  if (( ${#APPLIED_PATCHES[@]} > 0 )); then
    echo "Automated repack of upstream ${UPSTREAM_TAG} (commit ${SHA}, build date ${BUILD_DATE}) with downstream patches applied (patch revision \`${PATCH_REV}\`)."
    echo
    echo "Applied downstream patches:"
    for patch_name in "${APPLIED_PATCHES[@]}"; do
      appimage_tool describe-patch "${PATCH_DIR}/${patch_name}"
    done
    if (( ${#SKIPPED_PATCHES[@]} > 0 )); then
      echo
      echo "Skipped downstream patches (already present upstream):"
      for patch_name in "${SKIPPED_PATCHES[@]}"; do
        appimage_tool describe-patch "${PATCH_DIR}/${patch_name}"
      done
    fi
    echo
    echo "Version metadata stamped with \`-${PATCH_REV}\`: \`*.desktop\` (\`X-AppImage-Version\`), \`usr/src/version.py\` (\`__version__\`)."
    echo
    echo "SHA-256 of the published patched files (also attached as \`SHA256SUMS\`):"
  else
    echo "Automated repack of upstream ${UPSTREAM_TAG} (commit ${SHA}, build date ${BUILD_DATE}). Raw .AppImage files, unmodified."
    if (( ${#SKIPPED_PATCHES[@]} > 0 )); then
      echo
      echo "Skipped downstream patches (already present upstream):"
      for patch_name in "${SKIPPED_PATCHES[@]}"; do
        appimage_tool describe-patch "${PATCH_DIR}/${patch_name}"
      done
    fi
    echo
    echo "SHA-256 of the published files (also attached as \`SHA256SUMS\`):"
  fi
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
