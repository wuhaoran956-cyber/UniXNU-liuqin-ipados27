#!/usr/bin/env bash
# macvm-init.sh — One-shot macOS build-VM initializer for the UniXNU-liuqin compile node.
#
# Run inside the macOS VM (after Remote Login / SSH is enabled), e.g.:
#   scp scripts/macvm/macvm-init.sh user@<vm-ip>:~/
#   ssh user@<vm-ip> 'bash ~/macvm-init.sh'
#
# What it does:
#   1. Installs Homebrew (if missing) and the toolchain required by
#      .github/workflows/macos-build.yml / codemagic.yaml.
#   2. Disables Spotlight indexing (mdutil) and macOS window/Dock animations.
#   3. Validates macOS >= 26.2, Xcode 26.6 (iPhoneOS 26.5 SDK) and an arm64e
#      cross-compile probe, then persists DEVELOPER_DIR + PATH in ~/.macvm-env.
#
# Notes:
#   * The host is AMD Ryzen, so the VMware guest is x86_64 macOS; brew prefix is
#     therefore /usr/local (the script also supports /opt/homebrew).
#   * Spotlight disabling uses sudo. If passwordless sudo is unavailable and
#     stdin is not a TTY, the script prints the two commands to run manually
#     instead of hanging.
set -euo pipefail

export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1
export HOMEBREW_NO_ENV_HINTS=1

log()  { printf '[macvm-init] %s\n' "$*"; }
warn() { printf '[macvm-init] WARN: %s\n' "$*" >&2; }
die()  { printf '[macvm-init] ERROR: %s\n' "$*" >&2; exit 1; }

log "macOS: $(sw_vers -productName 2>/dev/null || true) $(sw_vers -productVersion 2>/dev/null || true) ($(sw_vers -buildVersion 2>/dev/null || true))"
log "Arch:  $(uname -m)  CPU: $(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)"

# ---------------------------------------------------------------------------
# 0. Basic macOS version guard (Xcode 26.6 requires macOS 26.2+)
# ---------------------------------------------------------------------------
if command -v sw_vers >/dev/null 2>&1; then
    MACOS_VER="$(sw_vers -productVersion)"
    if ! awk -v v="$MACOS_VER" 'BEGIN { split(v,a,"."); if (a[1] > 26 || (a[1] == 26 && a[2] >= 2)) exit 0; exit 1 }'; then
        warn "macOS $MACOS_VER detected; Xcode 26.6 officially requires macOS 26.2 (Tahoe) or newer."
    fi
fi

# ---------------------------------------------------------------------------
# 1. Homebrew + host tools
# ---------------------------------------------------------------------------
find_brew() {
    if command -v brew >/dev/null 2>&1; then command -v brew; return 0; fi
    if [ -x /opt/homebrew/bin/brew ]; then echo /opt/homebrew/bin/brew; return 0; fi
    if [ -x /usr/local/bin/brew ]; then echo /usr/local/bin/brew; return 0; fi
    return 1
}

BREW="$(find_brew || true)"
if [ -z "${BREW:-}" ]; then
    if [ "$(uname -m)" = "x86_64" ]; then
        # Homebrew's official installer now refuses Intel macOS; install the
        # legacy /usr/local layout manually (bottles for macOS 26 x86_64 are
        # still served for older formulae, while large ones build from source).
        log "Homebrew not found on x86_64; installing manual /usr/local/Homebrew..."
        sudo mkdir -p /usr/local/Homebrew /usr/local/Cellar /usr/local/bin /usr/local/opt /usr/local/share /usr/local/lib /usr/local/etc /usr/local/include /usr/local/sbin /usr/local/Frameworks /usr/local/var/homebrew/linked /usr/local/var/homebrew/locks
        sudo chown -R "$(whoami):admin" /usr/local/Homebrew /usr/local/Cellar /usr/local/bin /usr/local/opt /usr/local/share /usr/local/lib /usr/local/etc /usr/local/include /usr/local/sbin /usr/local/Frameworks /usr/local/var
        [ -d /usr/local/Homebrew/.git ] || git clone https://github.com/Homebrew/brew.git /usr/local/Homebrew
        ln -sf /usr/local/Homebrew/bin/brew /usr/local/bin/brew
        BREW="/usr/local/bin/brew"
    else
        log "Homebrew not found; installing Homebrew (NONINTERACTIVE=1)..."
        NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
        BREW="$(find_brew || true)"
    fi
    [ -n "${BREW:-}" ] || die "Homebrew installation did not produce brew."
fi
eval "$("$BREW" shellenv)"
log "Using Homebrew at: $("$BREW" --prefix)"

"$BREW" tap blacktop/tap >/dev/null 2>&1 || true
"$BREW" trust blacktop/tap >/dev/null 2>&1 || true

if [ "$(uname -m)" = "x86_64" ]; then
    # llvm, lld, python@3.13, cmake, ninja, glslang, shaderc, spirv-tools have
    # no Intel macOS 26 bottles and would build from source for hours. Use
    # prebuilt macOS X64 releases for those (see artifacts/vm-tools) and only
    # let Homebrew install formulae that ship bottles or build in <2 min.
    FORMULAS=(
        mtools
        dtc
        nasm
        bison
        unifdef
        rsync
        blacktop/tap/ipsw
    )
else
    FORMULAS=(
        python@3.13
        llvm
        lld
        mtools
        dtc
        nasm
        glslang
        bison
        shaderc
        spirv-tools
        ninja
        unifdef
        rsync
        blacktop/tap/ipsw
    )
fi

log "Installing Homebrew formulas: ${FORMULAS[*]}"
for formula in "${FORMULAS[@]}"; do
    if "$BREW" list --formula "$formula" >/dev/null 2>&1; then
        log "  already installed: $formula"
    else
        log "  installing: $formula"
        "$BREW" install "$formula"
    fi
done

BREW_PREFIX="$("$BREW" --prefix)"
PY_PREFIX="$("$BREW" --prefix python@3.13 2>/dev/null || echo "$BREW_PREFIX")"
LLVM_PREFIX="$("$BREW" --prefix llvm 2>/dev/null || echo "$BREW_PREFIX/opt/llvm")"
LLD_PREFIX="$("$BREW" --prefix lld 2>/dev/null || echo "$BREW_PREFIX/opt/lld")"
BISON_PREFIX="$("$BREW" --prefix bison 2>/dev/null || echo "$BREW_PREFIX/opt/bison")"
UNIFDEF_PREFIX="$("$BREW" --prefix unifdef 2>/dev/null || echo "$BREW_PREFIX/opt/unifdef")"
CMAKE_PREFIX="$("$BREW" --prefix cmake 2>/dev/null || echo "$BREW_PREFIX/opt/cmake")"

TOOL_PATH="$PY_PREFIX/libexec/bin:$LLVM_PREFIX/bin:$LLD_PREFIX/bin:$BISON_PREFIX/bin:$UNIFDEF_PREFIX/bin:$CMAKE_PREFIX/bin:$BREW_PREFIX/bin:$PATH"
if [ -d /usr/local/opt/llvm/bin ] && [ ! -d "$LLVM_PREFIX/bin" ]; then
    TOOL_PATH="/usr/local/opt/llvm/bin:$TOOL_PATH"
fi
export PATH="$TOOL_PATH"

PYTHON_BIN="$PY_PREFIX/libexec/bin/python3"
if [ ! -x "$PYTHON_BIN" ]; then
    PYTHON_BIN="$(command -v python3 || true)"
fi
[ -n "$PYTHON_BIN" ] && [ -x "$PYTHON_BIN" ] || die "python3 not found after Homebrew install."
log "Python: $("$PYTHON_BIN" --version 2>&1)"

# python.org macOS builds ship without a CA bundle; install certifi so urllib
# (used by ./unixnu ipsw fetch) can verify Apple CDN TLS certificates.
if ! "$PYTHON_BIN" -c 'import certifi' >/dev/null 2>&1; then
    "$PYTHON_BIN" -m pip install --user --break-system-packages --upgrade certifi >/dev/null 2>&1 \
        || warn "certifi install failed; TLS downloads may fail with CERTIFICATE_VERIFY_FAILED."
fi
SSL_CERT_FILE="$("$PYTHON_BIN" -c 'import certifi; print(certifi.where())' 2>/dev/null || true)"
export SSL_CERT_FILE

# pyimg4 is optional in the CI workflow (the workflow uses blacktop/ipsw), but
# install it into the Homebrew Python when available so UniXNU helpers can use it.
if ! "$PYTHON_BIN" -c 'import pyimg4' >/dev/null 2>&1; then
    log "Installing optional Python package pyimg4..."
    "$PYTHON_BIN" -m pip install --user --break-system-packages --upgrade pyimg4 >/dev/null 2>&1 \
        || warn "pyimg4 optional install failed; continuing (workflow uses ipsw CLI instead)."
fi

# ---------------------------------------------------------------------------
# 2. Disable Spotlight indexing
# ---------------------------------------------------------------------------
if [ "${SKIP_SPOTLIGHT:-0}" != "1" ]; then
    log "Disabling Spotlight indexing..."
    if sudo -n true 2>/dev/null; then
        sudo -n mdutil -a -i off >/dev/null 2>&1 || warn "mdutil -a -i off failed"
        sudo -n mdutil -a -E >/dev/null 2>&1 || true
        log "  Spotlight indexing disabled."
    elif [ -t 0 ]; then
        sudo mdutil -a -i off >/dev/null 2>&1 || warn "mdutil -a -i off failed"
        sudo mdutil -a -E >/dev/null 2>&1 || true
        log "  Spotlight indexing disabled."
    else
        warn "passwordless sudo unavailable; run manually: sudo mdutil -a -i off && sudo mdutil -a -E"
    fi
fi

# ---------------------------------------------------------------------------
# 3. Disable window / Dock / Finder animations
# ---------------------------------------------------------------------------
if [ "${SKIP_ANIM:-0}" != "1" ]; then
    log "Disabling window/Dock animations..."
    defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false || true
    defaults write NSGlobalDomain NSWindowResizeTime -float 0.001 || true
    defaults write com.apple.dock expose-animation-duration -float 0.1 || true
    defaults write com.apple.dock launchanim -bool false || true
    defaults write com.apple.finder DisableAllAnimations -bool true || true
    killall Dock >/dev/null 2>&1 || true
    killall Finder >/dev/null 2>&1 || true
fi

# ---------------------------------------------------------------------------
# 4. Locate and validate Xcode 26.6 + iPhoneOS 26.5 SDK
# ---------------------------------------------------------------------------
find_xcode() {
    if [ -n "${DEVELOPER_DIR:-}" ] && [ -d "$DEVELOPER_DIR" ]; then
        echo "$DEVELOPER_DIR"
        return 0
    fi
    ls -d \
        /Applications/Xcode_26*.app/Contents/Developer \
        /Applications/Xcode-26*.app/Contents/Developer \
        /Applications/Xcode.app/Contents/Developer \
        2>/dev/null | sort -V | tail -1 || true
}

DEVELOPER_DIR="$(find_xcode || true)"
XCODE_OK=0
SDK_PATH=""
SDK_VER=""
if [ -n "${DEVELOPER_DIR:-}" ] && [ -d "$DEVELOPER_DIR" ]; then
    export DEVELOPER_DIR
    XCODE_VER_LINE="$(xcodebuild -version | head -1)"
    XCODE_VER="$(echo "$XCODE_VER_LINE" | awk '{print $2}')"
    log "Xcode: $XCODE_VER_LINE (DEVELOPER_DIR=$DEVELOPER_DIR)"
    if awk -v v="$XCODE_VER" 'BEGIN { split(v,a,"."); if (a[1] > 26 || (a[1] == 26 && a[2] >= 6)) exit 0; exit 1 }'; then
        XCODE_OK=1
    else
        warn "Xcode $XCODE_VER is too old. Xcode 26.6 is required (Xcode 26.3 lacks arm64e __ARM_ARCH_8_2__ and fails sched_clutch.c)."
    fi
else
    warn "No Xcode found under /Applications (need Xcode 26.6 Universal)."
fi

if [ "$XCODE_OK" = "1" ]; then
    SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
    SDK_VER="$(xcrun --sdk iphoneos --show-sdk-version)"
    log "iPhoneOS SDK: $SDK_VER ($SDK_PATH)"
    [ -d "$SDK_PATH" ] || die "iPhoneOS SDK path does not exist: $SDK_PATH"
    if ! awk -v v="$SDK_VER" 'BEGIN { split(v,a,"."); if (a[1] > 26 || (a[1] == 26 && a[2] >= 5)) exit 0; exit 1 }'; then
        warn "iPhoneOS SDK $SDK_VER is older than 26.5; workflow expects Xcode 26.6 / iPhoneOS 26.5 SDK."
    fi

    log "Clang: $(xcrun clang --version | head -1)"
    log "LD:    $(xcrun ld -v 2>&1 | head -1)"

    # arm64e cross-compile probe
    PROBE_DIR="${TMPDIR:-/tmp}/macvm-arm64e-probe.$$"
    mkdir -p "$PROBE_DIR"
    trap 'rm -rf "$PROBE_DIR"' EXIT
    cat > "$PROBE_DIR/probe.c" <<'EOF'
int macvm_arm64e_probe(void) { return 0; }
EOF
    xcrun clang -target arm64e-apple-ios27.0 -isysroot "$SDK_PATH" -c "$PROBE_DIR/probe.c" -o "$PROBE_DIR/probe.o"
    if ! file "$PROBE_DIR/probe.o" | grep -q 'arm64e'; then
        die "arm64e compile probe did not produce an arm64e Mach-O object: $(file "$PROBE_DIR/probe.o")"
    fi
    log "arm64e compile probe: OK"
elif [ "${MACVM_ALLOW_NO_XCODE:-0}" = "1" ]; then
    warn "Xcode 26.6 not installed yet; skipping SDK validation (MACVM_ALLOW_NO_XCODE=1)."
    DEVELOPER_DIR=""
else
    die "Xcode 26.6 not available under /Applications. Install Xcode 26.6 Universal and re-run."
fi

# ---------------------------------------------------------------------------
# 5. Verify required tools and write ~/.macvm-env
# ---------------------------------------------------------------------------
MISSING=0
for tool in python3 git rsync dtc mcopy mdir ipsw ninja bison unifdef llvm-objcopy; do
    if command -v "$tool" >/dev/null 2>&1; then
        log "  tool OK: $tool -> $(command -v "$tool")"
    else
        warn "  tool MISSING: $tool"
        MISSING=1
    fi
done
if command -v ld64.lld >/dev/null 2>&1 || command -v ld.lld >/dev/null 2>&1; then
    log "  tool OK: lld -> $(command -v ld64.lld 2>/dev/null || command -v ld.lld)"
else
    warn "  lld not found (workflow installs Homebrew lld; check $(brew --prefix lld 2>/dev/null)/bin)"
fi
[ "$MISSING" -eq 0 ] || die "One or more required tools are missing (see warnings above)."

{
    echo "# Generated by macvm-init.sh — sourced by fast-kext-build.sh remote helper"
    echo "export HOMEBREW_NO_AUTO_UPDATE=1"
    if [ -n "${DEVELOPER_DIR:-}" ]; then
        echo "export DEVELOPER_DIR=\"$DEVELOPER_DIR\""
    fi
    if [ -n "${SSL_CERT_FILE:-}" ]; then
        echo "export SSL_CERT_FILE=\"$SSL_CERT_FILE\""
    fi
    echo "export PATH=\"$TOOL_PATH\""
} > "$HOME/.macvm-env"

for rc in "$HOME/.zshrc" "$HOME/.bash_profile" "$HOME/.profile"; do
    [ -f "$rc" ] || touch "$rc"
    grep -q 'macvm-env' "$rc" 2>/dev/null || echo '[ -f "$HOME/.macvm-env" ] && . "$HOME/.macvm-env"' >> "$rc"
done

log "Wrote toolchain environment to ~/.macvm-env"

# ---------------------------------------------------------------------------
# 6. Summary + Remote Login hint
# ---------------------------------------------------------------------------
log "--- summary ---"
sw_vers || true
xcodebuild -version || true
log "SDK: ${SDK_VER:-<not installed yet>}"
log "Python: $("$PYTHON_BIN" --version 2>&1)"
log "ipsw: $(ipsw version 2>/dev/null | head -1 || true)"
log "mcopy: $(mcopy --version 2>&1 | head -1 || true)"
IP_ADDR="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
log "VM IP (en0/en1): ${IP_ADDR:-<not detected>}"
if pgrep -x sshd >/dev/null 2>&1; then
    log "Remote Login (SSH) daemon: running"
else
    warn "Remote Login (SSH) does not appear to be running. Enable: System Settings > General > Sharing > Remote Login."
fi
log "macvm-init complete. Next: from Windows run scripts/macvm/fast-kext-build.sh with MACVM_HOST=user@<vm-ip>."
