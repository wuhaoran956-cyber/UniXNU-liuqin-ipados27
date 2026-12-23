#!/usr/bin/env bash
# fast-kext-build.sh — Windows/Git-Bash orchestrator for the local macOS compile node.
#
# IMPORTANT (real build chain of this repository):
#   There is NO standalone AppleARMBacklight.kext in UniXNU-liuqin.
#   package/AppleARMBacklight.cpp is compiled into AppleARMBacklight.o,
#   stripped to AppleARMBacklight.late.o with llvm-objcopy, archived into
#   libNativeLegacyDisplay.late.a, force-linked into the monolithic arm64e
#   XNU MH_FILESET kernel (kernel.macho), prelinked against Apple's reference
#   kernelcache, and packed into the 160 MiB FAT32 payload inside boot.img.
#
# Flow performed by this script:
#   1. rsync (or tar-over-SSH fallback) device repo -> macOS VM
#   2. SSH triggers incremental `./unixnu build kernel -D device`
#      (which recompiles AppleARMBacklight.cpp and relinks/prelinks kernel.macho)
#   3. Replace EFI/UniXNU/Payloads/kernel.macho inside the cached base boot.img
#      payload FAT32 with mtools (mcopy), rebuild boot.img with base header/UEFI/DTB
#   4. Pull new boot.img back to Windows, verify size + SHA-256, print timings
#
# Usage:
#   MACVM_HOST=user@192.168.x.x ./scripts/macvm/fast-kext-build.sh
#   ./scripts/macvm/fast-kext-build.sh user@192.168.x.x
#
# Optional environment variables:
#   MACVM_PORT=22
#   MACVM_WORKDIR=unixnu-work          (relative to remote $HOME, or absolute)
#   MACVM_DEVICE_DIR=                  (default: $MACVM_WORKDIR/device)
#   MACVM_UNIXNU_DIR=                  (default: $MACVM_WORKDIR/UniXNU)
#   MACVM_CACHE_DIR=                   (default: $MACVM_WORKDIR/macvm-cache)
#   BASE_BOOT_IMG=../artifacts/bootimg-cm-v7/cm-artifacts/boot.img
#   OUT_DIR=../artifacts/macvm
#   OUT_BOOT_IMG=                      (default: $OUT_DIR/boot.img)
#   DATA_UUID=E908A582-6240-4399-80B2-E52BC383963F
#   MACVM_BOOTSTRAP=0                  (set 1 to clone/fetch/build UniXNU tree once)
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
IOS_ROOT="$(cd "$REPO_ROOT/.." && pwd)"

log()  { printf '[fast-build %s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[fast-build %s] WARN: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '[fast-build %s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        openssl dgst -sha256 "$1" | awk '{print $NF}'
    fi
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
MACVM_HOST="${MACVM_HOST:-${1:-}}"
[ -n "$MACVM_HOST" ] || die "MACVM_HOST is required (usage: MACVM_HOST=user@<vm-ip> $0)"
if [[ "$MACVM_HOST" != *@* ]] && [ -n "${MACVM_USER:-}" ]; then
    MACVM_HOST="${MACVM_USER}@${MACVM_HOST}"
fi
MACVM_PORT="${MACVM_PORT:-22}"
MACVM_WORKDIR="${MACVM_WORKDIR:-unixnu-work}"
MACVM_WORKDIR="${MACVM_WORKDIR#\~/}"
MACVM_DEVICE_DIR="${MACVM_DEVICE_DIR:-}"
MACVM_DEVICE_DIR="${MACVM_DEVICE_DIR#\~/}"
MACVM_UNIXNU_DIR="${MACVM_UNIXNU_DIR:-}"
MACVM_UNIXNU_DIR="${MACVM_UNIXNU_DIR#\~/}"
MACVM_CACHE_DIR="${MACVM_CACHE_DIR:-}"
MACVM_CACHE_DIR="${MACVM_CACHE_DIR#\~/}"
MACVM_BOOTSTRAP="${MACVM_BOOTSTRAP:-0}"

BASE_BOOT_IMG="${BASE_BOOT_IMG:-$IOS_ROOT/artifacts/bootimg-cm-v7/cm-artifacts/boot.img}"
if command -v cygpath >/dev/null 2>&1 && [[ "$BASE_BOOT_IMG" =~ ^[A-Za-z]: ]]; then
    BASE_BOOT_IMG="$(cygpath -u "$BASE_BOOT_IMG")"
fi
[ -f "$BASE_BOOT_IMG" ] || die "Base boot.img not found: $BASE_BOOT_IMG"

OUT_DIR="${OUT_DIR:-$IOS_ROOT/artifacts/macvm}"
mkdir -p "$OUT_DIR"
OUT_BOOT_IMG="${OUT_BOOT_IMG:-$OUT_DIR/boot.img}"
REMOTE_LOG="$OUT_DIR/remote-build.log"

# Data UUID: keep the same persistent Data volume UUID as the base boot.img build.
if [ -z "${DATA_UUID:-}" ]; then
    DATA_JSON="$(dirname "$BASE_BOOT_IMG")/liuqin-data.dbr.json"
    if [ -f "$DATA_JSON" ]; then
        DATA_UUID="$(sed -n 's/.*"uuid"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$DATA_JSON" | head -1)"
    fi
fi
DATA_UUID="${DATA_UUID:-E908A582-6240-4399-80B2-E52BC383963F}"

# Locate SSH / SCP / RSYNC. Prefer MSYS/Git-Bash binaries when running under Git Bash.
SSH_BIN="${SSH_BIN:-$(command -v ssh 2>/dev/null || true)}"
SCP_BIN="${SCP_BIN:-$(command -v scp 2>/dev/null || true)}"
if [ -z "${SSH_BIN:-}" ]; then
    for p in /c/Windows/System32/OpenSSH/ssh.exe /d/environment/Git/usr/bin/ssh.exe; do
        [ -x "$p" ] && SSH_BIN="$p" && break
    done
fi
if [ -z "${SCP_BIN:-}" ]; then
    for p in /c/Windows/System32/OpenSSH/scp.exe /d/environment/Git/usr/bin/scp.exe; do
        [ -x "$p" ] && SCP_BIN="$p" && break
    done
fi
[ -n "${SSH_BIN:-}" ] && [ -x "$SSH_BIN" ] || die "ssh client not found (checked PATH and Windows/Git OpenSSH)."
[ -n "${SCP_BIN:-}" ] && [ -x "$SCP_BIN" ] || die "scp client not found."

SSH_OPTS=(-p "$MACVM_PORT" -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ConnectTimeout=15)
SCP_OPTS=(-P "$MACVM_PORT" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
MACVM_SSH_KEY="${MACVM_SSH_KEY:-$HOME/.ssh/id_ed25519_macvm}"
if [ -f "$MACVM_SSH_KEY" ]; then
    SSH_OPTS+=(-i "$MACVM_SSH_KEY" -o IdentitiesOnly=yes)
    SCP_OPTS+=(-i "$MACVM_SSH_KEY" -o IdentitiesOnly=yes)
fi
RSYNC_RSH_CMD="$SSH_BIN"
[ -f "$MACVM_SSH_KEY" ] && RSYNC_RSH_CMD="$SSH_BIN -i $MACVM_SSH_KEY -o IdentitiesOnly=yes"

# Remote cache path as seen by scp/ssh (relative to remote $HOME unless absolute).
REMOTE_CACHE_PATH="${MACVM_CACHE_DIR:-${MACVM_WORKDIR}/macvm-cache}"
REMOTE_BOOT_REL="${REMOTE_CACHE_PATH}/boot.img"

log "Repo:       $REPO_ROOT"
log "Base boot:  $BASE_BOOT_IMG"
log "VM target:  $MACVM_HOST:$MACVM_PORT"
log "Workdir:    $MACVM_WORKDIR (remote cache: $REMOTE_CACHE_PATH)"
log "Data UUID:  $DATA_UUID"

T0="$(date +%s)"
BASE_SHA="$(sha256_file "$BASE_BOOT_IMG")"
BASE_SIZE="$(wc -c < "$BASE_BOOT_IMG" | tr -d ' ')"
log "Base SHA256: $BASE_SHA  ($BASE_SIZE bytes)"

# ---------------------------------------------------------------------------
# Stage 0: SSH connectivity + remote dirs
# ---------------------------------------------------------------------------
log "[1/5] Checking SSH connectivity..."
"$SSH_BIN" "${SSH_OPTS[@]}" "$MACVM_HOST" \
    "echo SSH_OK; uname -a; sw_vers -productVersion 2>/dev/null || true" \
    || die "SSH connection failed. Ensure macOS Remote Login is enabled and the VM IP is reachable."

"$SSH_BIN" "${SSH_OPTS[@]}" "$MACVM_HOST" \
    "mkdir -p \"$MACVM_WORKDIR\" \"${MACVM_DEVICE_DIR:-$MACVM_WORKDIR/device}\" \"${MACVM_UNIXNU_DIR:-$MACVM_WORKDIR/UniXNU}\" \"$REMOTE_CACHE_PATH\""

# ---------------------------------------------------------------------------
# Stage 1: Sync device repository to VM
# ---------------------------------------------------------------------------
T_SYNC0="$(date +%s)"
log "[2/5] Syncing device repository to VM (rsync incremental preferred)..."
if command -v rsync >/dev/null 2>&1; then
    RSYNC_RSH="$RSYNC_RSH_CMD -p $MACVM_PORT -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30" \
    rsync -az --delete \
        --exclude '.git/' \
        --exclude 'build/' \
        --exclude 'out/' \
        --exclude '.cache/' \
        --exclude 'artifacts/' \
        --exclude '__pycache__/' \
        --exclude '*.pyc' \
        --exclude '*.img' \
        --exclude '*.fd' \
        "$REPO_ROOT/" "$MACVM_HOST:${MACVM_DEVICE_DIR:-$MACVM_WORKDIR/device}/"
else
    warn "rsync not found on Windows host; falling back to tar-over-SSH (not delta-incremental)."
    warn "Install rsync (e.g. cwRsync/MSYS2) for true incremental sync."
    tar -C "$REPO_ROOT" -cf - \
        --exclude='.git' --exclude='build' --exclude='out' --exclude='.cache' \
        --exclude='artifacts' --exclude='__pycache__' --exclude='*.pyc' \
        --exclude='*.img' --exclude='*.fd' . \
        | "$SSH_BIN" "${SSH_OPTS[@]}" "$MACVM_HOST" \
            "mkdir -p '${MACVM_DEVICE_DIR:-$MACVM_WORKDIR/device}' && tar -C '${MACVM_DEVICE_DIR:-$MACVM_WORKDIR/device}' -xf -"
fi
T_SYNC1="$(date +%s)"
log "Sync done in $((T_SYNC1 - T_SYNC0))s"

# ---------------------------------------------------------------------------
# Stage 2: Ensure base boot.img is cached on the VM
# ---------------------------------------------------------------------------
T_UPLOAD0="$(date +%s)"
REMOTE_BASE_SHA="$("$SSH_BIN" "${SSH_OPTS[@]}" "$MACVM_HOST" \
    "if [ -f '$REMOTE_CACHE_PATH/base-boot.img' ]; then (command -v sha256sum >/dev/null 2>&1 && sha256sum '$REMOTE_CACHE_PATH/base-boot.img' || shasum -a 256 '$REMOTE_CACHE_PATH/base-boot.img') | awk '{print \$1}'; fi" \
    2>/dev/null || true)"
if [ "$REMOTE_BASE_SHA" != "$BASE_SHA" ]; then
    log "[3/5] Uploading base boot.img to VM cache (one-time / base changed)..."
    if command -v rsync >/dev/null 2>&1; then
        RSYNC_RSH="$RSYNC_RSH_CMD -p $MACVM_PORT -o StrictHostKeyChecking=accept-new" \
        rsync -az "$BASE_BOOT_IMG" "$MACVM_HOST:$REMOTE_CACHE_PATH/base-boot.img"
    else
        LOCAL_BASE_FOR_SCP="$BASE_BOOT_IMG"
        if [[ "$SCP_BIN" == /c/Windows/* ]] && command -v cygpath >/dev/null 2>&1; then
            LOCAL_BASE_FOR_SCP="$(cygpath -w "$BASE_BOOT_IMG")"
        fi
        "$SCP_BIN" "${SCP_OPTS[@]}" "$LOCAL_BASE_FOR_SCP" "$MACVM_HOST:$REMOTE_CACHE_PATH/base-boot.img"
    fi
else
    log "[3/5] Base boot.img already cached on VM (SHA-256 match)."
fi
T_UPLOAD1="$(date +%s)"

# ---------------------------------------------------------------------------
# Stage 3: Remote incremental build + payload injection + boot.img repack
# ---------------------------------------------------------------------------
log "[4/5] Running remote incremental build on VM (log: $REMOTE_LOG)..."
set +e
"$SSH_BIN" "${SSH_OPTS[@]}" "$MACVM_HOST" \
    "bash -s -- '$MACVM_WORKDIR' '$MACVM_DEVICE_DIR' '$MACVM_UNIXNU_DIR' '$MACVM_CACHE_DIR' '$BASE_SHA' '$DATA_UUID' '$MACVM_BOOTSTRAP'" <<'REMOTE' | tee "$REMOTE_LOG"
set -euo pipefail

WORK_ARG="$1"; DEVICE_ARG="$2"; UNIXNU_ARG="$3"; CACHE_ARG="$4"; BASE_SHA="$5"; DATA_UUID="$6"; BOOTSTRAP="$7"

# Expand relative paths and leading ~/ relative to remote $HOME.
expand_path() {
    local p="$1"
    case "$p" in
        "~/"*) p="$HOME/${p#\~/}" ;;
        /*) ;;
        "") ;;
        *) p="$HOME/$p" ;;
    esac
    printf '%s' "$p"
}
WORK="$(expand_path "${WORK_ARG:-unixnu-work}")"
DEVICE="$(expand_path "${DEVICE_ARG:-$WORK_ARG/device}")"
UNIXNU="$(expand_path "${UNIXNU_ARG:-$WORK_ARG/UniXNU}")"
CACHE="$(expand_path "${CACHE_ARG:-$WORK_ARG/macvm-cache}")"
mkdir -p "$WORK" "$CACHE"

if [ -f "$HOME/.macvm-env" ]; then
    # shellcheck disable=SC1090
    . "$HOME/.macvm-env"
fi
for d in /usr/local/bin /usr/local/opt/llvm/bin /usr/local/opt/bison/bin /usr/local/opt/unifdef/bin /usr/local/opt/cmake/bin; do
    [ -d "$d" ] && PATH="$d:$PATH"
done
if command -v brew >/dev/null 2>&1; then
    for d in \
        "$(brew --prefix python@3.13 2>/dev/null)/libexec/bin" \
        "$(brew --prefix llvm 2>/dev/null)/bin" \
        "$(brew --prefix lld 2>/dev/null)/bin" \
        "$(brew --prefix bison 2>/dev/null)/bin" \
        "$(brew --prefix unifdef 2>/dev/null)/bin"; do
        [ -d "$d" ] && PATH="$d:$PATH"
    done
fi
export PATH HOMEBREW_NO_AUTO_UPDATE=1
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export UNIXNU_DEVICE="$DEVICE"
export LIUQIN_ATH12K_SHARED="${LIUQIN_ATH12K_SHARED:-$WORK/ath12k-shared}"
export LIUQIN_LINUX_ATH11K="${LIUQIN_LINUX_ATH11K:-$WORK/linux-ath11k}"
export MTOOLS_SKIP_CHECK=1

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}
file_size() { stat -f%z "$1" 2>/dev/null || stat -c%s "$1"; }

echo "[remote] WORK=$WORK DEVICE=$DEVICE UNIXNU=$UNIXNU CACHE=$CACHE"
for t in python3 git dtc mcopy mdir llvm-objcopy llvm-nm ld64.lld ld.lld cmake ninja ipsw xcrun; do
    command -v "$t" >/dev/null 2>&1 || { echo "MISSING_TOOL=$t" >&2; exit 1; }
done
echo "[remote] python=$(python3 --version 2>&1) llvm-objcopy=$(command -v llvm-objcopy) cmake=$(command -v cmake) ninja=$(command -v ninja) ipsw=$(command -v ipsw)"
[ -d "$DEVICE" ] || { echo "DEVICE_DIR_MISSING=$DEVICE" >&2; exit 1; }
[ -f "$CACHE/base-boot.img" ] || { echo "BASE_BOOT_MISSING=$CACHE/base-boot.img" >&2; exit 1; }
ACTUAL_BASE_SHA="$(sha256 "$CACHE/base-boot.img")"
[ "$ACTUAL_BASE_SHA" = "$BASE_SHA" ] || { echo "BASE_SHA_MISMATCH actual=$ACTUAL_BASE_SHA expected=$BASE_SHA" >&2; exit 1; }

# Normalize patch files copied from Windows (CRLF -> LF) so `git apply` works.
normalize_patches() {
    find "$DEVICE/patches" -name '*.patch' -exec sed -i '' 's/\r$//' {} + 2>/dev/null || true
    find "$DEVICE/patches" -name 'series' -exec sed -i '' 's/\r$//' {} + 2>/dev/null || true
    if [ -d "$WORK/UniXNU-sm8475-common/patches" ]; then
        find "$WORK/UniXNU-sm8475-common/patches" -type f -exec sed -i '' 's/\r$//' {} + 2>/dev/null || true
    fi
}
apply_device_patches() {
    [ -d "$UNIXNU/.git" ] || return 0
    normalize_patches
    for patch in "$DEVICE/patches/unixnu/"*.patch; do
        [ -e "$patch" ] || continue
        if git -C "$UNIXNU" apply --reverse --check "$patch" >/dev/null 2>&1; then
            echo "[remote] patch already applied: $(basename "$patch")"
        else
            echo "[remote] applying patch: $(basename "$patch")"
            git -C "$UNIXNU" apply "$patch"
        fi
    done
    for patch in "$DEVICE/patches/adrenometal/"*.patch; do
        [ -e "$patch" ] || continue
        if git -C "$UNIXNU/drivers/AdrenoMetal" apply --reverse --check "$patch" >/dev/null 2>&1; then
            echo "[remote] patch already applied: $(basename "$patch")"
        else
            echo "[remote] applying AdrenoMetal patch: $(basename "$patch")"
            git -C "$UNIXNU/drivers/AdrenoMetal" apply "$patch"
        fi
    done
}

# --- One-time bootstrap of UniXNU checkout/build tree ----------------------
if [ ! -f "$UNIXNU/unixnu" ] || [ "$BOOTSTRAP" = "1" ]; then
    echo "[remote] Bootstrapping UniXNU checkout at pinned commit 8542980d..."
    mkdir -p "$WORK"
    if [ ! -d "$UNIXNU/.git" ]; then
        rm -rf "$UNIXNU"
        git clone --recursive https://github.com/UniXNU/UniXNU.git "$UNIXNU"
    fi
    git -C "$UNIXNU" checkout 8542980d02b4d2cc5c32ee3542de1760b2562aac
    git -C "$UNIXNU" submodule update --init --recursive
    apply_device_patches
    rm -rf "$WORK/UniXNU-sm8475-common"
    cp -R "$DEVICE/soc/sm8475" "$WORK/UniXNU-sm8475-common"
    (
        cd "$UNIXNU"
        ./unixnu defconfig liuqin_ipados27_defconfig -D "$DEVICE"
        ./unixnu fetch -D "$DEVICE"
        echo "[remote] Fetching iPadOS 27.0.1 (24A446) OS IPSW (one-time, several GB)..."
        os_image="$(./unixnu ipsw fetch OS -D "$DEVICE" | tail -1)"
        [ -f "$os_image" ] || { echo "OS_IMAGE_MISSING=$os_image" >&2; exit 1; }
    )
    ( cd "$DEVICE" && python3 scripts/build-liuqin-dtb.py )
    if [ ! -d "$WORK/ath12k-shared/.git" ]; then
        rm -rf "$WORK/ath12k-shared"
        git init --quiet "$WORK/ath12k-shared"
        git -C "$WORK/ath12k-shared" remote add origin https://github.com/UniXNU/Ath12kWifi.git
        git -C "$WORK/ath12k-shared" fetch --quiet --depth 1 origin 61c3fac122ccfdc54c4adc70eae93c545918928c
        git -C "$WORK/ath12k-shared" checkout --quiet FETCH_HEAD
    fi
    if [ ! -d "$WORK/linux-ath11k/.git" ]; then
        rm -rf "$WORK/linux-ath11k"
        git clone --depth 1 --branch v7.0.14 --filter=blob:none --sparse \
            https://github.com/gregkh/linux.git "$WORK/linux-ath11k"
        git -C "$WORK/linux-ath11k" sparse-checkout set \
            drivers/net/wireless/ath drivers/bus/mhi drivers/soc/qcom \
            include/linux include/net include/uapi/linux include/kunit include/crypto lib
    fi
else
    apply_device_patches
fi

# If the UniXNU tree exists but was never configured/fetched, do it once.
if [ ! -d "$UNIXNU/out/liuqin" ]; then
    echo "[remote] out/liuqin missing; running unixnu defconfig + fetch..."
    ( cd "$UNIXNU" && ./unixnu defconfig liuqin_ipados27_defconfig -D "$DEVICE" && ./unixnu fetch -D "$DEVICE" )
fi

# --- Bind persistent Data volume UUID into the VM-side defconfig -----------
python3 - "$DEVICE/configs/liuqin_ipados27_defconfig" "$DATA_UUID" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1]); uuid = sys.argv[2]
t = p.read_text()
if 'CONFIG_XNU_OWNER_DATA_MOUNT=y' not in t:
    t += 'CONFIG_XNU_OWNER_DATA_MOUNT=y\n'
line = f'CONFIG_XNU_OWNER_DATA_VOLUME_UUID="{uuid}"'
if re.search(r'^CONFIG_XNU_OWNER_DATA_VOLUME_UUID=', t, re.M):
    t = re.sub(r'^CONFIG_XNU_OWNER_DATA_VOLUME_UUID=.*$', line, t, flags=re.M)
else:
    t += line + '\n'
p.write_text(t)
print(f'[remote] Bound Data UUID {uuid}')
PY

CFG_SHA="$(sha256 "$DEVICE/configs/liuqin_ipados27_defconfig")"
if [ ! -f "$CACHE/defconfig.sha256" ] || [ "$(cat "$CACHE/defconfig.sha256")" != "$CFG_SHA" ] || [ ! -d "$UNIXNU/out/liuqin" ]; then
    echo "[remote] Running ./unixnu defconfig liuqin_ipados27_defconfig -D device ..."
    ( cd "$UNIXNU" && ./unixnu defconfig liuqin_ipados27_defconfig -D "$DEVICE" )
    echo "$CFG_SHA" > "$CACHE/defconfig.sha256"
fi

# --- Incremental kernel build (recompiles AppleARMBacklight.cpp + relinks) --
T_BUILD0="$(date +%s)"
echo "[remote] Running ./unixnu build kernel -D device ..."
( cd "$UNIXNU" && ./unixnu build kernel -D "$DEVICE" )
T_BUILD1="$(date +%s)"
REMOTE_BUILD_SEC="$((T_BUILD1 - T_BUILD0))"

KERNEL_MACHO="$(find "$UNIXNU/out/liuqin" -type f -path '*/kernel/kernel.macho' | head -1)"
[ -n "$KERNEL_MACHO" ] && [ -f "$KERNEL_MACHO" ] || { echo "KERNEL_MACHO_NOT_FOUND" >&2; exit 1; }
KERNEL_SHA="$(sha256 "$KERNEL_MACHO")"
KERNEL_SIZE="$(file_size "$KERNEL_MACHO")"
echo "[remote] Built kernel.macho: $KERNEL_MACHO ($KERNEL_SIZE bytes, sha256=$KERNEL_SHA)"
if command -v strings >/dev/null 2>&1; then
    strings "$KERNEL_MACHO" > "$CACHE/kernel.strings" 2>/dev/null || true
    if grep -q 'liuqin backlight: display' "$CACHE/kernel.strings"; then
        echo "[remote] Standby log string present in kernel.macho"
    else
        echo "[remote] WARN: 'liuqin backlight: display' string not found in kernel.macho" >&2
    fi
    rm -f "$CACHE/kernel.strings"
fi

# --- Split base boot.img once (header + padded kernel/DTB + 160 MiB FAT32 payload + signature) ---
if [ ! -f "$CACHE/base-head.bin" ] || [ ! -f "$CACHE/base-payload.img" ] || [ ! -f "$CACHE/base-tail.bin" ] \
   || [ "$(cat "$CACHE/base.sha256" 2>/dev/null || true)" != "$BASE_SHA" ]; then
    echo "[remote] Splitting base boot.img into head / payload / tail..."
    python3 - "$CACHE/base-boot.img" "$CACHE" <<'PY'
import struct, sys
from pathlib import Path
boot = Path(sys.argv[1]).read_bytes()
cache = Path(sys.argv[2])
assert boot[:8] == b'ANDROID!', 'bad ANDROID! magic'
kernel_size, ramdisk_size = struct.unpack_from('<II', boot, 8)
page = 4096
kernel_padded = (kernel_size + page - 1) & ~(page - 1)
off = page + kernel_padded
assert off + ramdisk_size <= len(boot), 'bad boot header sizes'
(cache / 'base-head.bin').write_bytes(boot[:off])
(cache / 'base-payload.img').write_bytes(boot[off:off + ramdisk_size])
(cache / 'base-tail.bin').write_bytes(boot[off + ramdisk_size:])
print(f'[remote] split: kernel_size={kernel_size} ramdisk_size={ramdisk_size} payload_off={off} tail={len(boot) - off - ramdisk_size}')
PY
    echo "$BASE_SHA" > "$CACHE/base.sha256"
fi

# --- Inject new kernel.macho into payload FAT32 with mtools -----------------
WORK_PAYLOAD="$CACHE/payload-work.img"
cp -f "$CACHE/base-payload.img" "$WORK_PAYLOAD"
echo "[remote] Replacing ::/EFI/UniXNU/Payloads/kernel.macho in payload FAT32..."
mcopy -o -i "$WORK_PAYLOAD" "$KERNEL_MACHO" "::/EFI/UniXNU/Payloads/kernel.macho"

EXTRACTED="$CACHE/extracted-kernel.macho"
rm -f "$EXTRACTED"
mcopy -o -i "$WORK_PAYLOAD" "::/EFI/UniXNU/Payloads/kernel.macho" "$EXTRACTED"
EXTRACTED_SHA="$(sha256 "$EXTRACTED")"
[ "$EXTRACTED_SHA" = "$KERNEL_SHA" ] || {
    echo "INJECTION_VERIFY_FAILED built=$KERNEL_SHA extracted=$EXTRACTED_SHA" >&2
    exit 1
}
rm -f "$EXTRACTED"
echo "[remote] FAT32 injection verified (sha256=$EXTRACTED_SHA)"

# --- Rebuild boot.img = base head + new payload + base tail ----------------
OUT_BOOT="$CACHE/boot.img"
cat "$CACHE/base-head.bin" "$WORK_PAYLOAD" "$CACHE/base-tail.bin" > "$OUT_BOOT"
OUT_SIZE="$(file_size "$OUT_BOOT")"
BASE_SIZE="$(file_size "$CACHE/base-boot.img")"
[ "$OUT_SIZE" = "$BASE_SIZE" ] || { echo "BOOT_SIZE_MISMATCH out=$OUT_SIZE base=$BASE_SIZE" >&2; exit 1; }
python3 - "$OUT_BOOT" <<'PY'
import struct, sys
from pathlib import Path
boot = Path(sys.argv[1]).read_bytes()
assert boot[:8] == b'ANDROID!', 'bad output boot magic'
ks, rs = struct.unpack_from('<II', boot, 8)
print(f'[remote] output boot header OK: kernel_size={ks} ramdisk_size={rs} bytes={len(boot)}')
PY
BOOT_SHA="$(sha256 "$OUT_BOOT")"

echo "REMOTE_BUILD_SECONDS=$REMOTE_BUILD_SEC"
echo "KERNEL_MACHO=$KERNEL_MACHO"
echo "KERNEL_SIZE=$KERNEL_SIZE"
echo "KERNEL_SHA256=$KERNEL_SHA"
echo "REMOTE_BOOT=$OUT_BOOT"
echo "BOOT_SIZE=$OUT_SIZE"
echo "BOOT_SHA256=$BOOT_SHA"
REMOTE
RC=$?
set -e
[ "$RC" -eq 0 ] || die "Remote build failed (exit $RC). See $REMOTE_LOG"

REMOTE_BUILD_SEC="$(grep '^REMOTE_BUILD_SECONDS=' "$REMOTE_LOG" | tail -1 | cut -d= -f2 || true)"
REMOTE_BOOT_SHA="$(grep '^BOOT_SHA256=' "$REMOTE_LOG" | tail -1 | cut -d= -f2 || true)"
REMOTE_BOOT_SIZE="$(grep '^BOOT_SIZE=' "$REMOTE_LOG" | tail -1 | cut -d= -f2 || true)"
[ -n "${REMOTE_BOOT_SHA:-}" ] || die "Could not parse remote BOOT_SHA256 from $REMOTE_LOG"

# ---------------------------------------------------------------------------
# Stage 4: Pull new boot.img back to Windows and verify
# ---------------------------------------------------------------------------
T_PULL0="$(date +%s)"
log "[5/5] Pulling new boot.img back to $OUT_BOOT_IMG ..."
if command -v rsync >/dev/null 2>&1; then
    RSYNC_RSH="$RSYNC_RSH_CMD -p $MACVM_PORT -o StrictHostKeyChecking=accept-new" \
    rsync -az "$MACVM_HOST:$REMOTE_BOOT_REL" "$OUT_BOOT_IMG"
else
    LOCAL_OUT_FOR_SCP="$OUT_BOOT_IMG"
    if [[ "$SCP_BIN" == /c/Windows/* ]] && command -v cygpath >/dev/null 2>&1; then
        LOCAL_OUT_FOR_SCP="$(cygpath -w "$OUT_BOOT_IMG")"
    fi
    "$SCP_BIN" "${SCP_OPTS[@]}" "$MACVM_HOST:$REMOTE_BOOT_REL" "$LOCAL_OUT_FOR_SCP"
fi
T_PULL1="$(date +%s)"

LOCAL_SIZE="$(wc -c < "$OUT_BOOT_IMG" | tr -d ' ')"
LOCAL_SHA="$(sha256_file "$OUT_BOOT_IMG")"
MAGIC="$(dd if="$OUT_BOOT_IMG" bs=1 count=8 2>/dev/null || true)"
[ "$MAGIC" = "ANDROID!" ] || die "Pulled boot.img has bad magic: $MAGIC"
[ "$LOCAL_SIZE" = "$BASE_SIZE" ] || die "Pulled boot.img size mismatch: $LOCAL_SIZE != base $BASE_SIZE"
[ "$LOCAL_SHA" = "$REMOTE_BOOT_SHA" ] || die "Pulled boot.img SHA mismatch: local=$LOCAL_SHA remote=$REMOTE_BOOT_SHA"
[ "$LOCAL_SIZE" = "$REMOTE_BOOT_SIZE" ] || die "Pulled boot.img size mismatch vs remote: $LOCAL_SIZE != $REMOTE_BOOT_SIZE"
printf '%s  %s\n' "$LOCAL_SHA" "$(basename "$OUT_BOOT_IMG")" > "${OUT_BOOT_IMG}.sha256"

T_TOTAL=$(( $(date +%s) - T0 ))
echo
echo "================ fast-kext-build summary ================"
echo "output:          $OUT_BOOT_IMG"
echo "size:            $LOCAL_SIZE bytes (base $BASE_SIZE bytes)"
echo "sha256:          $LOCAL_SHA"
echo "remote kernel:   $(grep '^KERNEL_MACHO=' "$REMOTE_LOG" | tail -1 | cut -d= -f2 || true)"
echo "remote build:    ${REMOTE_BUILD_SEC:-?}s (unixnu build kernel + inject + repack)"
echo "sync:            $((T_SYNC1 - T_SYNC0))s"
echo "base upload:     $((T_UPLOAD1 - T_UPLOAD0))s"
echo "pull:            $((T_PULL1 - T_PULL0))s"
echo "total wall time: ${T_TOTAL}s"
if [ "${T_TOTAL:-999}" -gt 30 ]; then
    echo "NOTE: total > 30s target. The repo builds a monolithic MH_FILESET kernel (not a standalone kext);"
    echo "      first run may also include one-time UniXNU/IPSW/XNU cache bootstrap. See $REMOTE_LOG"
fi
echo "========================================================="
echo "Not flashing/booting. Next: review boot.img, then manually run: fastboot boot <boot.img>"
