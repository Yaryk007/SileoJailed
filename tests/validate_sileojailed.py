#!/usr/bin/env python3
import json, sys
from pathlib import Path
ROOT = Path(__file__).resolve().parent.parent
FAIL = 0
def check(name, ok, detail=""):
    global FAIL
    print(("PASS  " if ok else "FAIL  ") + name + (" - " + detail if detail else ""))
    if not ok: FAIL += 1
def read(rel): return (ROOT / rel).read_text(errors="replace")

def main():
    proj = read("project.yml")
    check("Sileo target + jailed/tweak paths wired", all(s in proj for s in [
        "name: SileoJailed", "PRODUCT_BUNDLE_IDENTIFIER: com.jaycetheog.sileojailed",
        "TARGET_SANDBOX=1", "- path: Sileo", "- path: App", "- path: RemoteCall",
        "Vendor/Terminus/kpf", "Vendor/Lara/lib/libxpf.dylib", "device_profiles"
    ]))
    check(".deb converter and JavaScriptCore runtime wired", all(s in proj for s in [
        "-framework JavaScriptCore"
    ]) and all((ROOT / p).is_file() for p in [
        "App/DebArchive.swift", "App/DebDecompress.h", "App/DebDecompress.m",
        "App/JailedTweakEngine.h", "App/JailedTweakEngine.m",
        "App/PackageTweakStore.swift", "App/PackageTweaksView.swift"
    ]))
    hdr = read("Sileo/Sileo-Bridging-Header.h")
    check("L1ght backend exposed to Sileo Swift", all(s in hdr for s in [
        "L1ghtTerminusBridge.h", "L1ghtRemoteCall.h", "L1ghtLiveTweaks.h",
        "darksword.h", "apfs.h", "DebDecompress.h", "JailedTweakEngine.h"
    ]))
    app = read("Sileo/AppDelegate.swift")
    check("Tweaks tab replaces News; lifecycle gated", all(s in app for s in [
        "SileoJailedRootView", "UIHostingController", "controllers[1] = tweaksNav",
        "applicationDidBecomeActive", "applicationWillResignActive",
        "applicationDidEnterBackground", "applicationWillEnterForeground",
        "applicationWillTerminate", "L1ghtKeepAlive.shared.start()"
    ]))
    check("Terminus preparation auto-starts at app launch", "autoPrepare()" in app and
          "func autoPrepare()" in read("App/AccessController.swift"))
    ui = read("App/TweaksView.swift")
    check("Tweaks UI has L1ght originals + Cyanide tweaks + diagnostics", all(s in ui for s in [
        "Cylinder Reborn", "Dock 3D", "Cyanide Tweaks", "Kernel Console", "Full Log"
    ]) and "PackageTweaksView" in ui)
    store = read("App/PackageTweakStore.swift")
    engine = read("App/JailedTweakEngine.m")
    dpar = read("App/DebArchive.swift")
    check("deb to JavaScript conversion rejects native payloads", all(s in store for s in [
        "nativePayloadUnsupported", "noJavaScriptPayload", "jailed-tweak.json",
        "JailedTweakEngineRun", "index.json"
    ]) and "nativePaths" in dpar and "JavaScriptCore" in engine and
          "AOADebDecompress" in dpar)
    check("package open/download flows convert .deb in sandbox", all(s in app for s in [
        "convertExternalDeb", "PackageTweakStore.shared.importDeb"
    ]) and "PackageTweakStore.shared.convert" in read(
        "Sileo/Backend/Download Manager/DownloadManager.swift"))
    dpkg = read("Sileo/Backend/DPKG Wrapper/DpkgWrapper.swift")
    check("local .deb metadata no longer faked as bash", "Package: bash" not in dpkg and
          "DebArchive.controlFieldsText" in dpkg)
    info = read("Sileo/Info.plist")
    check("Info.plist has background audio keepalive", "<string>audio</string>" in info and "UIBackgroundModes" in info)
    rm = read("Sileo/Backend/Repo Manager/RepoManager.swift")
    zstd = read("Sileo/Backend/Decompression/ZSTD.swift")
    dc = read("Sileo/Backend/C Contrib/decompression.c")
    check("jailed repo browser uses system gzip/bzip2 only", "extensions = [\"gz\", \"bz2\", \"\"]" in rm and "libzstd" not in dc and "lzma.h" not in dc and "Deps/libzstd/libzstd.1.tbd" not in proj)
    dl = read("Sileo/UI/DownloadsViewController/DownloadsTableViewController.swift")
    check("jailed install no longer fakes apt success", "testAPTStatus" not in dl and "Package installation unavailable" in dl)
    off = read("RemoteCall/kexploit/offsets.m")
    tb = read("RemoteCall/kexploit/terminus_bridge.m")
    rc = read("RemoteCall/L1ghtRemoteCall.m")
    check("universal RemoteCall profile: sizeof key, VA geometry, preflight", all(s in off for s in [
        'TERM_OFF("sizeof_ipc_entry", rc_sizeof_ipc_entry)',
        "terminus_bridge_va_bits()", "rc_t1sz_boot = 64 - vaBits", "terminus_bridge_va_range"
    ]) and all(s in tb for s in [
        "terminus_bridge_va_range", "deviceVersion", "0xfffffe0000000000ULL"
    ]) and all(s in rc for s in [
        "RCPreflightLiveOffsets", "L1ghtRemoteCallAppDidBecomeActive",
        "L1ghtRemoteCallSetBackgrounded", "L1ghtRemoteCallSetBackgroundLive",
        "kL1ghtActivationSettleNs"
    ]))
    th = read("RemoteCall/TaskRop/Thread.m")
    rcm = read("RemoteCall/TaskRop/RemoteCall.m")
    check("RemoteCall writes use observed kwritebuf, not exact/zero while bulk open",
          "krw_kwrite64_exact" not in th and "krw_kmax64" not in th and
          "krw_kwrite64_exact" not in rcm and "krw_kmax64" not in rcm and
          "kwrite64(addr, value)" in th)

    prof = json.loads(read("RemoteCall/device_profiles/remotecall_profiles.json"))["profiles"]
    check("RemoteCall offsets table complete (1507 entries)", len(prof) >= 1500 and any(v["va_layout"]["bits"] == 42 for v in prof.values()))
    check("Sileo license + L1ght notices retained", (ROOT / "LICENSE").is_file() and (ROOT / "LICENSE-L1ght").is_file() and (ROOT / "THIRD_PARTY_NOTICES-L1ght.md").is_file())
    if FAIL:
        print(f"\n{FAIL} FAILED"); sys.exit(1)
    print("\nALL SILEOJAILED CHECKS PASSED")

if __name__ == "__main__":
    main()
