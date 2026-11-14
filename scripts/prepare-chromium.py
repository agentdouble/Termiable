#!/usr/bin/env python3
"""Prepare a pinned CEF SDK. Builds fetch and verify SDKs; the app works offline."""
import argparse
import concurrent.futures
import filecmp
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = json.loads((ROOT / "Sources/ChromiumBrowser/Resources/manifest.json").read_text())
CACHE = Path.home() / "Library/Caches/Mimpli/ChromiumSDK"
BUILD = ROOT / ".build/chromium"


def prepare(architecture):
    package = MANIFEST["platforms"][architecture]
    name = "cef_binary_" + MANIFEST["version"] + "_" + package["platform"] + "_minimal"
    archive = CACHE / (name + ".tar.bz2")
    CACHE.mkdir(parents=True, exist_ok=True)
    if not archive.exists():
        incoming = archive.with_suffix(".download")
        urllib.request.urlretrieve(MANIFEST["base_url"] + urllib.parse.quote(archive.name), incoming)
        incoming.replace(archive)
    hash = hashlib.sha256()
    with archive.open("rb") as contents:
        for chunk in iter(lambda: contents.read(1_048_576), b""): hash.update(chunk)
    digest = hash.hexdigest()
    if digest != package["sha256"]:
        archive.unlink()
        raise RuntimeError("Chromium archive checksum mismatch. Retry to download: " + archive.name)
    sdk = CACHE / package["platform"] / name
    if not sdk.exists():
        sdk.parent.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive) as contents:
            contents.extractall(sdk.parent, filter="data")
    output = BUILD / MANIFEST["version"] / architecture
    library = output / "libcef_dll_wrapper/libcef_dll_wrapper.a"
    if not library.exists():
        subprocess.run(["cmake", "-S", str(ROOT / "scripts/chromium"), "-B", str(output),
                        "-DCEF_ROOT=" + str(sdk), "-DPROJECT_ARCH=" + architecture,
                        "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_OSX_SYSROOT=" + subprocess.check_output(
                            ["xcrun", "--show-sdk-path"], text=True).strip()], check=True)
        subprocess.run(["cmake", "--build", str(output), "--target", "libcef_dll_wrapper", "-j", "6"], check=True)
    return sdk, library


def main():
    if sys.version_info < (3, 12):
        raise SystemExit("Preparing Chromium requires Python 3.12 or newer.")
    if not shutil.which("cmake"):
        raise SystemExit("Preparing Chromium requires CMake 3.21 or newer.")
    parser = argparse.ArgumentParser()
    parser.add_argument("--universal", action="store_true")
    args = parser.parse_args()
    architectures = ["arm64", "x86_64"] if args.universal else [os.uname().machine]
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(prepare, architectures))
    BUILD.mkdir(parents=True, exist_ok=True)
    headers = BUILD / "sdk"
    if headers.is_symlink() and headers.resolve() != results[0][0]: headers.unlink()
    if not headers.exists(): headers.symlink_to(results[0][0], target_is_directory=True)
    subprocess.run(["lipo", "-create"] + [str(result[1]) for result in results] +
                   ["-output", str(BUILD / "libcef_dll_wrapper.a")], check=True)
    framework = BUILD / MANIFEST["version"] / ("framework-universal" if args.universal else "framework-" + architectures[0]) / "Chromium Embedded Framework.framework"
    if not framework.exists():
        framework.parent.mkdir(parents=True, exist_ok=True)
        staging = framework.with_suffix(".staging")
        if staging.exists(): shutil.rmtree(staging)
        shutil.copytree(results[0][0] / "Release/Chromium Embedded Framework.framework", staging)
        # Both SDKs have identical resources, plus one V8 snapshot per architecture.
        # Merge Mach-O files and retain both snapshots without duplicating resources.
        if args.universal:
            other = results[1][0] / "Release/Chromium Embedded Framework.framework"
            for source in other.rglob("*"):
                if not source.is_file(): continue
                destination = staging / source.relative_to(other)
                if not destination.exists():
                    shutil.copy2(source, destination)
                elif not filecmp.cmp(source, destination, shallow=False):
                    if subprocess.run(["lipo", "-info", str(source)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
                        raise RuntimeError("Unexpected architecture-dependent resource: " + str(source))
                    merged = destination.with_suffix(".universal")
                    subprocess.run(["lipo", "-create", str(destination), str(source), "-output", str(merged)], check=True)
                    merged.replace(destination)
        staging.rename(framework)
    runtime = BUILD / "runtime"
    if runtime.is_symlink(): runtime.unlink()
    runtime.symlink_to(framework.parent, target_is_directory=True)
    print("Chromium SDK ready: " + MANIFEST["version"])


if __name__ == "__main__": main()
