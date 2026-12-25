#!/usr/bin/env python3
"""liuqin runtime wrapper: runs UniXNU build-boot-runtime.py then stages AppleAuthStore (4 KiB pages)."""
import argparse
import json
import os
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path


def run(*cmd, env=None):
    print("+", " ".join(str(x) for x in cmd), flush=True)
    subprocess.run([str(x) for x in cmd], check=True, env=env)


def cdhash_of(path: Path, detached: Path | None = None) -> str:
    opts = ["--detached", str(detached)] if detached else []
    run("codesign", "--verify", "--strict", *opts, path)
    detail = subprocess.run(
        ["codesign", "--display", "--verbose=4", *opts, str(path)],
        check=True, capture_output=True, text=True,
    ).stderr
    m = re.search(r"^CDHash=([0-9a-f]{40})$", detail, re.M)
    if not m:
        raise SystemExit(f"no CDHash for {path}")
    return m.group(1)


def read_addon(path: Path) -> dict[str, tuple[int, bytes]]:
    data = path.read_bytes()
    if data[:8] != b"NGPUADD2":
        raise SystemExit(f"invalid NGPUADD2 addon: {path}")
    count = struct.unpack_from("<I", data, 8)[0]
    at = 24
    entries: dict[str, tuple[int, bytes]] = {}
    for _ in range(count):
        plen, mode, size, packed = struct.unpack_from("<IIQQ", data, at)
        at += 24
        name = data[at : at + plen - 1].decode()
        at += (plen + 7) & ~7
        body = zlib.decompress(data[at : at + packed])
        if len(body) != size:
            raise SystemExit(f"addon entry size mismatch: {name}")
        at += (packed + 7) & ~7
        entries[name] = (mode, body)
    return entries


def stage_apple_auth(
    tree: Path,
    auth_dir: Path,
    out_dir: Path,
    in_addon: Path,
    in_trust: Path,
    pagesize: int = 4096,
    target: str = "arm64e-apple-ios27.0",
) -> tuple[Path, Path]:
    cache_dir = Path(os.environ.get("LIUQIN_APPLE_AUTH_CACHE", str(tree / ".cache/apple-auth-deps"))).resolve()
    cache_dir.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="liuqin-apple-auth-") as tmp:
        work = Path(tmp)
        compat_dir = work / "compat"
        bin_dir = work / "bin"
        xpc_dir = work / "xpc"
        bin_dir.mkdir(parents=True, exist_ok=True)
        xpc_dir.mkdir(parents=True, exist_ok=True)

        # 1. Build 4 KiB-signed libunixnu_apple_auth_store.dylib
        run(
            sys.executable,
            auth_dir / "scripts/build-compat.py",
            "--output", compat_dir,
            "--target", target,
            "--pagesize", str(pagesize),
        )
        compat_lib_dir = compat_dir / "lib"
        dylib = compat_lib_dir / "libunixnu_apple_auth_store.dylib"
        if not dylib.is_file():
            raise SystemExit(f"Missing built compat dylib: {dylib}")

        # 2. Build 4 KiB-signed unixnu-anisetted
        anisetted = bin_dir / "unixnu-anisetted"
        run(
            sys.executable,
            auth_dir / "scripts/build-anisetted.py",
            "--cache-dir", cache_dir,
            "--output", anisetted,
            "--target", target,
            "--pagesize", str(pagesize),
            "--sign",
        )
        anisetted.chmod(anisetted.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

        # 2b. Build 4 KiB-signed unixnu-sapd (on-device Mescal/NAC daemon) and fetch verified fp-engines
        sapd = bin_dir / "unixnu-sapd"
        run(
            sys.executable,
            auth_dir / "sapd/scripts/build-sapd.py",
            "--cache-dir", cache_dir / "unicorn-ios",
            "--output", sapd,
            "--pagesize", str(pagesize),
            "--sign",
        )
        sapd.chmod(sapd.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

        fp_engines_dir = bin_dir / "unixnu-fp-engines"
        run(
            sys.executable,
            auth_dir / "sapd/scripts/fetch-fp-engines.py",
            "--cache-dir", cache_dir / "fp-engines",
            "--output", fp_engines_dir,
        )
        run(
            sys.executable,
            auth_dir / "sapd/scripts/fetch-aoskit.py",
            "--cache-dir", cache_dir / "aoskit",
            "--output", fp_engines_dir,
        )

        # 3. Merge org.unixnu.anisetted.plist and org.unixnu.sapd.plist into existing xpc/launchd.plist
        #    (preserves bluetooth overrides and iconservicesagent software-renderer env).
        addon_entries = read_addon(in_addon)
        if "xpc/launchd.plist" not in addon_entries:
            raise SystemExit(f"Expected xpc/launchd.plist inside {in_addon} to merge org.unixnu.anisetted.plist")
        merged = plistlib.loads(addon_entries["xpc/launchd.plist"][1])
        daemon_plist_path = auth_dir / "anisetted/org.unixnu.anisetted.plist"
        daemon_job = plistlib.loads(daemon_plist_path.read_bytes())
        merged.setdefault("LaunchDaemons", {})[
            "/System/Library/LaunchDaemons/org.unixnu.anisetted.plist"
        ] = daemon_job
        sapd_plist_path = auth_dir / "sapd/org.unixnu.sapd.plist"
        sapd_job = plistlib.loads(sapd_plist_path.read_bytes())
        merged.setdefault("LaunchDaemons", {})[
            "/System/Library/LaunchDaemons/org.unixnu.sapd.plist"
        ] = sapd_job

        launchd_plist = xpc_dir / "launchd.plist"
        launchd_sig = xpc_dir / "launchd.plist.sig"
        launchd_plist.write_bytes(plistlib.dumps(merged, fmt=plistlib.FMT_XML, sort_keys=False))
        run("plutil", "-convert", "binary1", launchd_plist)
        assert plistlib.loads(launchd_plist.read_bytes()) == merged

        run(
            "codesign", "--force", "--sign", "-",
            "--pagesize", str(pagesize),
            "--digest-algorithm", "sha256",
            "--identifier", "org.unixnu.wifi.launchd-cache",
            "--detached", launchd_sig,
            launchd_plist,
        )

        # 4. Collect CDHashes and append to owner-trust.bundle
        hashes = [
            cdhash_of(dylib),
            cdhash_of(anisetted),
            cdhash_of(sapd),
            cdhash_of(launchd_plist, detached=launchd_sig),
        ]

        out_addon = out_dir / "apple-auth-addon.bin"
        out_trust = out_dir / "apple-auth-owner-trust.bundle"
        tmp_addon = work / "apple-auth-addon.bin"
        tmp_trust = work / "apple-auth-owner-trust.bundle"

        run(
            sys.executable,
            tree / "scripts/addon-add-dir.py",
            in_addon, tmp_addon,
            "lib", compat_lib_dir,
            "bin", bin_dir,
            "xpc", xpc_dir,
        )
        run(
            sys.executable,
            tree / "scripts/trust-append-module.py",
            in_trust, tmp_trust,
            *hashes,
        )
        shutil.copy2(tmp_addon, out_addon)
        shutil.copy2(tmp_trust, out_trust)

        report = {
            "apple_auth_dir": str(auth_dir),
            "pagesize": pagesize,
            "target": target,
            "cdhashes": {
                "libunixnu_apple_auth_store.dylib": hashes[0],
                "unixnu-anisetted": hashes[1],
                "unixnu-sapd": hashes[2],
                "xpc/launchd.plist": hashes[3],
            },
            "addon": str(out_addon),
            "trust_cache": str(out_trust),
        }
        (out_dir / "apple-auth-store.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        print("AppleAuthStore staged:", json.dumps(report), flush=True)
        return out_addon, out_trust


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--request", type=Path, required=True)
    args = parser.parse_args()

    request = json.loads(args.request.read_text(encoding="utf-8"))
    tree = Path(request["tree"]).resolve()
    out_dir = Path(request["output"]).resolve()

    # Run upstream UniXNU runtime builder first (builds/reuses GPU, Audio, Bluetooth, AppSync, xpc/launchd.plist).
    run(sys.executable, tree / "scripts/build-boot-runtime.py", "--request", args.request)

    gen_path = out_dir / "generated.json"
    generated = json.loads(gen_path.read_text(encoding="utf-8"))

    auth_env = os.environ.get("LIUQIN_APPLE_AUTH_DIR", "").strip()
    auth_dir = Path(auth_env).resolve() if auth_env else None
    if auth_dir and auth_dir.is_dir() and generated.get("gpu_addon") and generated.get("trust_cache"):
        new_addon, new_trust = stage_apple_auth(
            tree=tree,
            auth_dir=auth_dir,
            out_dir=out_dir,
            in_addon=Path(generated["gpu_addon"]),
            in_trust=Path(generated["trust_cache"]),
            pagesize=4096,
            target="arm64e-apple-ios27.0",
        )
        generated["gpu_addon"] = str(new_addon)
        generated["trust_cache"] = str(new_trust)
        gen_path.write_text(json.dumps(generated, indent=2) + "\n", encoding="utf-8")
    else:
        print(f"NOTE: LIUQIN_APPLE_AUTH_DIR not set or missing ({auth_env!r}); skipping AppleAuthStore staging", flush=True)


if __name__ == "__main__":
    main()
