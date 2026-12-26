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


def patch_compat_buyparams(auth_dir: Path) -> None:
    """Rewrite internal iPadOS 27.0.1 (24A446 / iPad17,3 / OSBuildType=internal)
    buyProduct parameters in appstored to release iPadOS 26.6.2 (23G90 / iPad16,5)
    so Apple MZBuy does not reject the internal build with HTTP 500."""
    src = auth_dir / "compat/AppleAuthStoreCompat.mm"
    text = src.read_text(encoding="utf-8")
    marker = "rw_liuqin_sanitize_buyparams"
    if marker in text:
        return

    anchor_fn = "static id (*orig_ams_encode_purchase)(id, SEL);"
    helper_code = """static id (*orig_ams_encode_purchase)(id, SEL);
static id (*orig_ams_encode_params)(id, SEL);

static void
rw_liuqin_sanitize_buyparams(id info)
{
\tif (!g_is_appstored || info == nil) {
\t\treturn;
\t}
\t@try {
\t\tSEL bpSel = sel_registerName("buyParams");
\t\tif (![info respondsToSelector:bpSel]) {
\t\t\treturn;
\t\t}
\t\tid bp = ((id (*)(id, SEL))objc_msgSend)(info, bpSel);
\t\tif (bp == nil) {
\t\t\treturn;
\t\t}
\t\tSEL setParamSel = sel_registerName("setParameter:forKey:");
\t\tSEL setPropSel = sel_registerName("setProperty:forKey:");
\t\tSEL setter = [bp respondsToSelector:setParamSel] ? setParamSel
\t\t    : ([bp respondsToSelector:setPropSel] ? setPropSel : NULL);
\t\tif (setter == NULL) {
\t\t\treturn;
\t\t}
\t\t((void (*)(id, SEL, id, id))objc_msgSend)(bp, setter, @"26.6.2", @"osVersion");
\t\t((void (*)(id, SEL, id, id))objc_msgSend)(bp, setter, @"23G90", @"osBuildNumber");
\t\t((void (*)(id, SEL, id, id))objc_msgSend)(bp, setter, @"23G90", @"mtOsBuildNumber");
\t\t((void (*)(id, SEL, id, id))objc_msgSend)(bp, setter, @"iPad16,5", @"hardwareModel");
\t\t((void (*)(id, SEL, id, id))objc_msgSend)(bp, setter, @"iPad16,5", @"mtHardwareModel");
\t\t((void (*)(id, SEL, id, id))objc_msgSend)(bp, setter, nil, @"OSBuildType");
\t\trw_log("unixnu_auth[%s]: sanitized internal buyParams (os=26.6.2 build=23G90 model=iPad16,5)\\n", g_proc);
\t} @catch (NSException *ex) {
\t\t(void)ex;
\t}
}

static id
hook_ams_encode_params(id self, SEL _cmd)
{
\tid res = orig_ams_encode_params != NULL ? orig_ams_encode_params(self, _cmd) : nil;
\tif (!g_is_appstored || ![res isKindOfClass:[NSDictionary class]]) {
\t\treturn res;
\t}
\t@try {
\t\tNSMutableDictionary *m = [(NSDictionary *)res mutableCopy];
\t\tBOOL changed = NO;
\t\tif (m[@"OSBuildType"] != nil) { [m removeObjectForKey:@"OSBuildType"]; changed = YES; }
\t\tif ([m[@"osVersion"] isKindOfClass:[NSString class]] && [(NSString *)m[@"osVersion"] hasPrefix:@"27."]) {
\t\t\tm[@"osVersion"] = @"26.6.2"; changed = YES;
\t\t}
\t\tif ([m[@"osBuildNumber"] isKindOfClass:[NSString class]] && [(NSString *)m[@"osBuildNumber"] hasPrefix:@"24A"]) {
\t\t\tm[@"osBuildNumber"] = @"23G90"; changed = YES;
\t\t}
\t\tif ([m[@"mtOsBuildNumber"] isKindOfClass:[NSString class]] && [(NSString *)m[@"mtOsBuildNumber"] hasPrefix:@"24A"]) {
\t\t\tm[@"mtOsBuildNumber"] = @"23G90"; changed = YES;
\t\t}
\t\tif ([m[@"hardwareModel"] isKindOfClass:[NSString class]] && [(NSString *)m[@"hardwareModel"] isEqualToString:@"iPad17,3"]) {
\t\t\tm[@"hardwareModel"] = @"iPad16,5"; changed = YES;
\t\t}
\t\tif ([m[@"mtHardwareModel"] isKindOfClass:[NSString class]] && [(NSString *)m[@"mtHardwareModel"] isEqualToString:@"iPad17,3"]) {
\t\t\tm[@"mtHardwareModel"] = @"iPad16,5"; changed = YES;
\t\t}
\t\tif (changed) {
\t\t\trw_log("unixnu_auth[%s]: sanitized encodeParameters dict (os=26.6.2 build=23G90 model=iPad16,5)\\n", g_proc);
\t\t\treturn m;
\t\t}
\t} @catch (NSException *ex) {
\t\t(void)ex;
\t}
\treturn res;
}"""

    anchor_call = '\t\tSEL bpSel = sel_registerName("buyParams");\n\t\tif ([info respondsToSelector:bpSel]) {\n\t\t\thas_bp = (((id (*)(id, SEL))objc_msgSend)(info, bpSel) != nil) ? 1 : 0;\n\t\t}'
    call_repl = anchor_call + "\n\t\trw_liuqin_sanitize_buyparams(info);"

    anchor_hook = '\t\tcnt += rw_hook_method("AMSPurchaseRequestEncoder", "encodeRequest", false, (IMP)hook_ams_encode_purchase, (IMP *)&orig_ams_encode_purchase) ? 1 : 0;'
    hook_repl = anchor_hook + '\n\t\tcnt += rw_hook_method("AMSPurchaseRequestEncoder", "encodeParameters", false, (IMP)hook_ams_encode_params, (IMP *)&orig_ams_encode_params) ? 1 : 0;'

    for label, anc in [("fn", anchor_fn), ("call", anchor_call), ("hook", anchor_hook)]:
        if anc not in text:
            raise SystemExit(f"patch_compat_buyparams: anchor {label} not found in {src}")
    text = text.replace(anchor_fn, helper_code, 1)
    text = text.replace(anchor_call, call_repl, 1)
    text = text.replace(anchor_hook, hook_repl, 1)
    src.write_text(text, encoding="utf-8")
    print(f"Patched {src} with liuqin buyParams release sanitizer", flush=True)


def patch_compat_hyper_store_loader(auth_dir: Path) -> None:
    """Load /usr/lib/libhakios-storeget.dylib inside AppStore so Get taps route
    through installerd -> ipatool -> unfairplay -> libunixnu-ldid (4 KiB)."""
    src = auth_dir / "compat/AppleAuthStoreCompat.mm"
    text = src.read_text(encoding="utf-8")
    marker = "libhakios-storeget.dylib"
    if marker in text:
        return
    anchor = "\tif (!rw_store_hooks_complete_for_proc() || g_wants_vfx) {"
    snippet = (
        '\tif (g_is_appstore && access("/var/hakios/disable-hyper-store", F_OK) != 0) {\n'
        '\t\tvoid *hs_img = dlopen("/usr/lib/libhakios-storeget.dylib", RTLD_NOW | RTLD_LOCAL);\n'
        '\t\tif (hs_img != NULL) {\n'
        '\t\t\tvoid (*hs_install)(void) = (void (*)(void))dlsym(hs_img, "hakios_get_install");\n'
        '\t\t\tif (hs_install != NULL) {\n'
        '\t\t\t\ths_install();\n'
        '\t\t\t\trw_log("unixnu_auth[AppStore]: loaded libhakios-storeget.dylib (hyper-store pipeline armed)\\n");\n'
        '\t\t\t}\n'
        '\t\t} else {\n'
        '\t\t\tconst char *hs_err = dlerror();\n'
        '\t\t\trw_log("unixnu_auth[AppStore]: dlopen libhakios-storeget.dylib failed: %s\\n", hs_err != NULL ? hs_err : "unknown");\n'
        '\t\t}\n'
        '\t}\n'
        + anchor
    )
    if anchor not in text:
        raise SystemExit(f"patch_compat_hyper_store_loader: anchor not found in {src}")
    text = text.replace(anchor, snippet, 1)
    src.write_text(text, encoding="utf-8")
    print(f"Patched {src} with hyper-store loader for AppStore", flush=True)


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

        # 1. Patch internal iPadOS 27 buyParams -> release 26.6.2, then build 4 KiB-signed dylib
        patch_compat_buyparams(auth_dir)
        patch_compat_hyper_store_loader(auth_dir)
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

        # 3b. Build & stage ios-hyper App Store pipeline (libhakios-storeget + installerd + ipatool + unfairplay)
        hyper_env = os.environ.get("LIUQIN_HYPER_STORE_DIR", "").strip()
        hyper_dir = Path(hyper_env).resolve() if hyper_env else (Path(__file__).resolve().parents[1] / "hyper-store")
        hyper_cdhashes: dict[str, str] = {}
        if hyper_dir.is_dir() and (hyper_dir / "scripts/build-hyper-store.py").is_file():
            hyper_cache = Path(
                os.environ.get("LIUQIN_HYPER_STORE_CACHE", str(tree / ".cache/hyper-store-bins"))
            ).resolve()
            hyper_out = work / "hyper-store"
            run(
                sys.executable,
                hyper_dir / "scripts/build-hyper-store.py",
                "--output", hyper_out,
                "--cache-dir", hyper_cache,
                "--target", target,
                "--pagesize", str(pagesize),
            )
            for src_lib in (hyper_out / "lib").glob("*.dylib"):
                shutil.copy2(src_lib, compat_lib_dir / src_lib.name)
            for src_bin in (hyper_out / "bin").iterdir():
                if src_bin.is_file():
                    dst_bin = bin_dir / src_bin.name
                    shutil.copy2(src_bin, dst_bin)
                    dst_bin.chmod(dst_bin.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
            inst_plist_path = hyper_dir / "installer/com.ioshyper.installerd.plist"
            inst_job = plistlib.loads(inst_plist_path.read_bytes())
            merged.setdefault("LaunchDaemons", {})[
                "/System/Library/LaunchDaemons/com.ioshyper.installerd.plist"
            ] = inst_job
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
            hyper_report = json.loads((hyper_out / "report.json").read_text(encoding="utf-8"))
            hyper_cdhashes = hyper_report.get("cdhashes", {})
            print("Hyper-Store staged:", json.dumps(hyper_report), flush=True)
        else:
            print(f"NOTE: hyper-store dir not found ({hyper_dir}); skipping", flush=True)

        # 4. Collect CDHashes and append to owner-trust.bundle
        hashes = [
            cdhash_of(dylib),
            cdhash_of(anisetted),
            cdhash_of(sapd),
            cdhash_of(launchd_plist, detached=launchd_sig),
            *hyper_cdhashes.values(),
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
                **hyper_cdhashes,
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
