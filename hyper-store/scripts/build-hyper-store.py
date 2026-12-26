#!/usr/bin/env python3
"""Build & 4 KiB-sign the ios-hyper App Store pipeline for UniXNU-liuqin (iPadOS 27, arm64e/arm64).

Produces:
  <output>/lib/libhakios-storeget.dylib   (arm64e, 4 KiB ad-hoc signed)
  <output>/bin/installerd                 (arm64e, 4 KiB ad-hoc signed with installerd.entitlements)
  <output>/bin/ipatool                    (arm64 + Unicorn 2.1.4, 4 KiB ad-hoc signed with dynamic-codesigning)
  <output>/bin/unfairplay                 (arm64 + --extract-dir patch, 4 KiB ad-hoc signed)
  <output>/report.json                    (CDHashes + file sizes)
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import tempfile
import urllib.request
from pathlib import Path

IPATOOL_REPO = "https://github.com/majd/ipatool.git"
IPATOOL_COMMIT = "3b02b4c55576562f2a55284cda9db9a4411d3067"
UNICORN_URL = "https://github.com/unicorn-engine/unicorn/archive/refs/tags/2.1.4.tar.gz"
UNICORN_SHA256 = "ea8863f095a0136388694e5a6063afd9bb7650e30243dd6251af59c5ce5601f4"
UNFAIRPLAY_REPO = "https://github.com/DrWhax/unfairplay.git"
UNFAIRPLAY_COMMIT = "ff1743a2983a81f4b4f6dcd0742786b92f4bc524"


def run(cmd: list[str], cwd: Path | None = None, env: dict[str, str] | None = None) -> None:
    print("+", " ".join(str(x) for x in cmd), flush=True)
    subprocess.run([str(x) for x in cmd], check=True, cwd=cwd, env=env)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def cdhash_of(binary: Path) -> str:
    run(["codesign", "--verify", "--strict", str(binary)])
    detail = subprocess.run(
        ["codesign", "--display", "--verbose=4", str(binary)],
        check=True, capture_output=True, text=True,
    ).stderr
    m = re.search(r"^CDHash=([0-9a-f]{40})$", detail, re.M)
    if not m:
        raise SystemExit(f"signed binary has no CDHash: {binary}")
    return m.group(1)


def sign_4k(binary: Path, pagesize: int, identifier: str, entitlements: Path | None = None) -> str:
    cmd = [
        "codesign", "--force", "--sign", "-",
        "--pagesize", str(pagesize),
        "--digest-algorithm", "sha256",
        "--identifier", identifier,
    ]
    if entitlements is not None:
        cmd.extend(["--entitlements", str(entitlements)])
    cmd.append(str(binary))
    run(cmd)
    return cdhash_of(binary)


def download_verified(url: str, dest: Path, expected_sha256: str) -> None:
    if dest.is_file() and sha256_file(dest) == expected_sha256:
        return
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(".tmp")
    print(f"Downloading {url} -> {dest}", flush=True)
    urllib.request.urlretrieve(url, tmp)
    got = sha256_file(tmp)
    if got != expected_sha256:
        tmp.unlink(missing_ok=True)
        raise SystemExit(f"SHA256 mismatch for {url}: got {got}, expected {expected_sha256}")
    tmp.replace(dest)


def clone_pinned(repo: str, commit: str, dest: Path, patch_file: Path) -> None:
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True, exist_ok=True)
    run(["git", "init", "--quiet"], cwd=dest)
    run(["git", "remote", "add", "origin", repo], cwd=dest)
    run(["git", "fetch", "--quiet", "--depth", "1", "origin", commit], cwd=dest)
    run(["git", "checkout", "--quiet", "FETCH_HEAD"], cwd=dest)
    run(["patch", "-s", "-p1", "-i", str(patch_file)], cwd=dest)


def write_cc_wrapper(path: Path, sdk: str, arch: str, min_ios: str, cxx: bool = False) -> None:
    tool = "clang++" if cxx else "clang"
    clang_path = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--find", tool], text=True).strip()
    path.write_text(
        "#!/bin/sh\n"
        "set -e\n"
        'out=""\n'
        "skip_next=0\n"
        'for arg in "$@"; do\n'
        '    if [ "$skip_next" = "1" ]; then\n'
        "        skip_next=0\n"
        "        continue\n"
        "    fi\n"
        '    case "$arg" in\n'
        "        -m64|-mcx16)\n"
        "            continue\n"
        "            ;;\n"
        "        -arch)\n"
        "            skip_next=1\n"
        "            continue\n"
        "            ;;\n"
        "    esac\n"
        "    escaped=$(printf '%s' \"$arg\" | sed \"s/'/'\\\\\\\\''/g\")\n"
        '    out="$out \'$escaped\'"\n'
        "done\n"
        f'eval "exec \\"{clang_path}\\" -target {arch}-apple-ios{min_ios} -isysroot \\"{sdk}\\" -Qunused-arguments $out"\n',
        encoding="utf-8",
    )
    path.chmod(0o755)


def build_ipatool(root: Path, cache_dir: Path, sdk: str, out_bin: Path, pagesize: int) -> None:
    cached_bin = cache_dir / f"ipatool-{IPATOOL_COMMIT[:7]}-p{pagesize}"
    cached_ent = cache_dir / f"ipatool-{IPATOOL_COMMIT[:7]}.entitlements.plist"
    if cached_bin.is_file() and cached_ent.is_file():
        print(f"CACHE HIT: reusing {cached_bin}", flush=True)
        shutil.copy2(cached_bin, out_bin)
        out_bin.chmod(0o755)
        sign_4k(out_bin, pagesize, "com.ioshyper.ipatool", entitlements=cached_ent)
        return

    with tempfile.TemporaryDirectory(prefix="build-ipatool-") as td:
        w = Path(td)
        src = w / "src"
        clone_pinned(IPATOOL_REPO, IPATOOL_COMMIT, src, root / "patches/ipatool-3b02b4c.patch")

        tarball = cache_dir / "unicorn-2.1.4.tar.gz"
        download_verified(UNICORN_URL, tarball, UNICORN_SHA256)
        run(["tar", "-xzf", str(tarball), "-C", str(w)])
        uc_src = w / "unicorn-2.1.4"
        run(["patch", "-s", "-p1", "-i", str(src / "tools/patches/unicorn-ios.patch")], cwd=uc_src)
        run(["patch", "-s", "-p1", "-i", str(root / "patches/unicorn-code-cache.patch")], cwd=uc_src)

        cc = w / "cc-ios.sh"
        cxx = w / "cxx-ios.sh"
        write_cc_wrapper(cc, sdk, "arm64", "15.0", cxx=False)
        write_cc_wrapper(cxx, sdk, "arm64", "15.0", cxx=True)
        ar = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--find", "ar"], text=True).strip()
        ranlib = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--find", "ranlib"], text=True).strip()

        uc_build = w / "uc-build"
        run([
            "cmake", "-S", str(uc_src), "-B", str(uc_build), "-G", "Ninja",
            "-DCMAKE_SYSTEM_NAME=Darwin",
            "-DCMAKE_SYSTEM_PROCESSOR=arm64",
            "-DCMAKE_C_COMPILER=" + str(cc),
            "-DCMAKE_AR=" + ar,
            "-DCMAKE_RANLIB=" + ranlib,
            "-DCMAKE_BUILD_TYPE=Release",
            "-DBUILD_SHARED_LIBS=OFF",
            "-DUNICORN_ARCH=aarch64",
            "-DUNICORN_BUILD_TESTS=OFF",
            "-DUNICORN_INSTALL=OFF",
        ])
        cfg_h = uc_build / "config-host.h"
        if cfg_h.is_file():
            cfg_txt = cfg_h.read_text(encoding="utf-8")
            extra_defs = []
            if "HOST_AARCH64" not in cfg_txt:
                extra_defs.append("#define HOST_AARCH64 1")
            if "CONFIG_INT128" not in cfg_txt:
                extra_defs.append("#define CONFIG_INT128 1")
            if extra_defs:
                cfg_h.write_text(cfg_txt + "\n" + "\n".join(extra_defs) + "\n", encoding="utf-8")
        run(["cmake", "--build", str(uc_build), "--parallel", str(os.cpu_count() or 4)])

        uc_lib = uc_build / "libunicorn.a"
        if not uc_lib.is_file():
            parts = [
                uc_build / "libunicorn-static.a",
                uc_build / "libunicorn-common.a",
                uc_build / "libaarch64-softmmu.a",
            ]
            missing_parts = [p for p in parts if not p.is_file()]
            if missing_parts:
                cands = sorted(uc_build.rglob("*.a"))
                raise SystemExit(f"Unicorn archives missing ({missing_parts}); found: {cands}")
            uc_lib = uc_build / "libunicorn_all.a"
            run(["libtool", "-static", "-o", str(uc_lib), *(str(p) for p in parts)])

        go_env = os.environ.copy()
        go_env.update({
            "CGO_ENABLED": "1",
            "GOOS": "ios",
            "GOARCH": "arm64",
            "GOTOOLCHAIN": "auto",
            "CC": str(cc),
            "CXX": str(cxx),
            "CGO_LDFLAGS": f"-Wl,-force_load,{uc_lib} -Wl,-export_dynamic",
        })
        run([
            "go", "build", "-trimpath",
            "-ldflags=-s -w -X github.com/majd/ipatool/v2/cmd.version=2.8.1-hakios",
            "-o", str(out_bin), ".",
        ], cwd=src, env=go_env)
        out_bin.chmod(0o755)

        ent_in = src / "resources/ios-entitlements.plist"
        ent_dict = plistlib.loads(ent_in.read_bytes()) if ent_in.is_file() else {}
        ent_dict["dynamic-codesigning"] = True
        ent_dict["platform-application"] = True
        ent_dict["com.apple.private.security.no-sandbox"] = True
        cached_ent.parent.mkdir(parents=True, exist_ok=True)
        cached_ent.write_bytes(plistlib.dumps(ent_dict, fmt=plistlib.FMT_XML))

        sign_4k(out_bin, pagesize, "com.ioshyper.ipatool", entitlements=cached_ent)
        shutil.copy2(out_bin, cached_bin)


def build_unfairplay(root: Path, cache_dir: Path, sdk: str, out_bin: Path, pagesize: int) -> None:
    cached_bin = cache_dir / f"unfairplay-{UNFAIRPLAY_COMMIT[:7]}-p{pagesize}"
    cached_ent = cache_dir / f"unfairplay-{UNFAIRPLAY_COMMIT[:7]}.entitlements.plist"
    if cached_bin.is_file() and cached_ent.is_file():
        print(f"CACHE HIT: reusing {cached_bin}", flush=True)
        shutil.copy2(cached_bin, out_bin)
        out_bin.chmod(0o755)
        sign_4k(out_bin, pagesize, "com.ioshyper.unfairplay", entitlements=cached_ent)
        return

    with tempfile.TemporaryDirectory(prefix="build-unfairplay-") as td:
        w = Path(td)
        src = w / "src"
        clone_pinned(UNFAIRPLAY_REPO, UNFAIRPLAY_COMMIT, src, root / "patches/unfairplay-ff1743a.patch")

        cc = w / "cc-ios.sh"
        write_cc_wrapper(cc, sdk, "arm64", "16.0", cxx=False)

        go_env = os.environ.copy()
        go_env.update({
            "CGO_ENABLED": "1",
            "GOOS": "ios",
            "GOARCH": "arm64",
            "GOTOOLCHAIN": "auto",
            "CC": str(cc),
        })
        run([
            "go", "build", "-trimpath",
            "-ldflags=-s -w",
            "-o", str(out_bin), "./cmd/unfairplay",
        ], cwd=src, env=go_env)
        out_bin.chmod(0o755)

        ent_dict = {
            "platform-application": True,
            "com.apple.private.security.no-sandbox": True,
        }
        cached_ent.parent.mkdir(parents=True, exist_ok=True)
        cached_ent.write_bytes(plistlib.dumps(ent_dict, fmt=plistlib.FMT_XML))

        sign_4k(out_bin, pagesize, "com.ioshyper.unfairplay", entitlements=cached_ent)
        shutil.copy2(out_bin, cached_bin)


def build_installerd(root: Path, sdk: str, target: str, out_bin: Path, pagesize: int) -> str:
    src = root / "installer/installerd.m"
    ent = root / "installer/installerd.entitlements"
    extra_tbds: list[Path] = []
    sdk_tbd_text = ""
    for rel in ("usr/lib/libSystem.B.tbd", "usr/lib/system/libsystem_kernel.tbd"):
        cand = Path(sdk) / rel
        if cand.is_file():
            sdk_tbd_text += cand.read_text(encoding="utf-8", errors="ignore")
    missing_proc = [
        sym for sym in ("_proc_pidpath", "_proc_listallpids", "_proc_name")
        if sym not in sdk_tbd_text
    ]
    if missing_proc:
        proc_tbd = out_bin.parent / "libproc_spi.tbd"
        proc_tbd.write_text(
            "--- !tapi-tbd\n"
            "tbd-version:     4\n"
            "targets:         [ arm64-ios, arm64e-ios ]\n"
            "install-name:    '/usr/lib/libSystem.B.dylib'\n"
            "exports:\n"
            "  - targets:         [ arm64-ios, arm64e-ios ]\n"
            f"    symbols:         [ {', '.join(missing_proc)} ]\n"
            "...\n",
            encoding="utf-8",
        )
        extra_tbds.append(proc_tbd)
    try:
        run([
            "xcrun", "--sdk", "iphoneos", "clang",
            "-target", target,
            "-isysroot", sdk,
            "-O2", "-g0", "-fobjc-arc",
            "-Wno-deprecated-declarations", "-Wno-unused-function", "-Wno-unused-variable",
            "-Wno-unguarded-availability-new",
            f"-I{root / 'installer'}",
            f"-I{root / 'common'}",
            str(src),
            *(str(t) for t in extra_tbds),
            "-framework", "Foundation",
            "-framework", "CoreFoundation",
            "-lz",
            "-o", str(out_bin),
        ])
    finally:
        for t in extra_tbds:
            t.unlink(missing_ok=True)
    out_bin.chmod(0o755)
    return sign_4k(out_bin, pagesize, "com.ioshyper.installerd", entitlements=ent)


def build_storeget_dylib(root: Path, sdk: str, target: str, out_dylib: Path, pagesize: int) -> str:
    srcs = [
        root / "store/hakios_get.m",
        root / "store/hakios_account.m",
        root / "store/hakios_key.m",
    ]
    run([
        "xcrun", "--sdk", "iphoneos", "clang",
        "-target", target,
        "-isysroot", sdk,
        "-dynamiclib", "-O2", "-g0", "-fobjc-arc",
        "-Wno-deprecated-declarations", "-Wno-unused-function", "-Wno-unused-variable",
        "-Wl,-not_for_dyld_shared_cache",
        "-install_name", "/usr/lib/libhakios-storeget.dylib",
        f"-I{root / 'store'}",
        f"-I{root / 'common'}",
        *(str(s) for s in srcs),
        "-framework", "Foundation",
        "-framework", "UIKit",
        "-framework", "CoreGraphics",
        "-framework", "QuartzCore",
        "-framework", "UniformTypeIdentifiers",
        "-lobjc",
        "-o", str(out_dylib),
    ])
    out_dylib.chmod(0o755)
    return sign_4k(out_dylib, pagesize, "com.ioshyper.storeget")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cache-dir", type=Path, required=True)
    parser.add_argument("--target", default="arm64e-apple-ios27.0")
    parser.add_argument("--pagesize", type=int, default=4096)
    args = parser.parse_args()

    root = Path(__file__).resolve().parents[1]
    out = args.output.expanduser().resolve()
    cache_dir = args.cache_dir.expanduser().resolve()
    lib_dir = out / "lib"
    bin_dir = out / "bin"
    lib_dir.mkdir(parents=True, exist_ok=True)
    bin_dir.mkdir(parents=True, exist_ok=True)
    cache_dir.mkdir(parents=True, exist_ok=True)

    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()

    storeget = lib_dir / "libhakios-storeget.dylib"
    installerd = bin_dir / "installerd"
    ipatool = bin_dir / "ipatool"
    unfairplay = bin_dir / "unfairplay"

    h_storeget = build_storeget_dylib(root, sdk, args.target, storeget, args.pagesize)
    h_installerd = build_installerd(root, sdk, args.target, installerd, args.pagesize)
    build_ipatool(root, cache_dir, sdk, ipatool, args.pagesize)
    h_ipatool = cdhash_of(ipatool)
    build_unfairplay(root, cache_dir, sdk, unfairplay, args.pagesize)
    h_unfairplay = cdhash_of(unfairplay)

    report = {
        "pagesize": args.pagesize,
        "target": args.target,
        "cdhashes": {
            "libhakios-storeget.dylib": h_storeget,
            "installerd": h_installerd,
            "ipatool": h_ipatool,
            "unfairplay": h_unfairplay,
        },
        "sizes": {
            "libhakios-storeget.dylib": storeget.stat().st_size,
            "installerd": installerd.stat().st_size,
            "ipatool": ipatool.stat().st_size,
            "unfairplay": unfairplay.stat().st_size,
        },
    }
    (out / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print("Built ios-hyper store pipeline:", json.dumps(report, indent=2), flush=True)


if __name__ == "__main__":
    main()
