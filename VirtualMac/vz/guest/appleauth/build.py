#!/usr/bin/env python3
"""Build the VirtualMac macOS guest Apple ID / iCloud / APNs / IDS compat suite.

Produces in OUT:
  - vmhostanisetted                   (arm64 macOS loopback Anisette-v3 daemon)
  - libvirtualmac_apple_auth.dylib    (x86_64 + arm64 + arm64e universal dylib)
  - libvirtualmac_ids_compat.dylib    (x86_64 + arm64 + arm64e universal dylib)
  - vmhostauth                        (arm64 macOS root launchd injection helper)

Adapted from UniXNU/UniXNU (scripts/apple-auth-compat & scripts/ids-compat)
using clean-room MIT apple-auth v0.1.3 and MbedTLS 3.6.2.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import tarfile
import urllib.request

ROOT = Path(__file__).resolve().parent
REPO_ROOT = ROOT.parents[3]

APPLE_AUTH_REPO = "https://github.com/apple-auth/apple-auth.git"
APPLE_AUTH_TAG = "v0.1.3"
APPLE_AUTH_COMMIT = "98c862f7bebc8283a9b87f1578e703f0765dc81d"
APPLE_AUTH_PATCH = ROOT / "anisetted/apple-auth-store-v1-md.patch"

MBEDTLS_VERSION = "3.6.2"
MBEDTLS_TARBALL_NAME = f"mbedtls-{MBEDTLS_VERSION}.tar.bz2"
MBEDTLS_TARBALL_URL = (
    f"https://github.com/Mbed-TLS/mbedtls/releases/download/"
    f"mbedtls-{MBEDTLS_VERSION}/{MBEDTLS_TARBALL_NAME}"
)
MBEDTLS_TARBALL_SHA256 = "8b54fb9bcf4d5a7078028e0520acddefb7900b3e66fec7f7175bb5b7d85ccdca"

APPLE_AUTH_ADI_SOURCES = (
    "src/adi/core.cpp",
    "src/adi/key_derivation.cpp",
    "src/adi/file_key/mutation.cpp",
    "src/adi/state.cpp",
    "src/adi/otp.cpp",
    "src/adi/mac.cpp",
    "src/adi/android.cpp",
    "src/adi/parameters.cpp",
    "src/adi/provisioning.cpp",
    "src/adi/provisioning/mixer.cpp",
    "src/adi/provisioning/seed.cpp",
    "src/crypto/crypto.cpp",
    "src/store/core.cpp",
)

STATIC_EXPORT_H = """#ifndef APPLE_AUTH_EXPORT_H
#define APPLE_AUTH_EXPORT_H
#define APPLE_AUTH_EXPORT
#define APPLE_AUTH_NO_EXPORT
#define APPLE_AUTH_DEPRECATED
#define APPLE_AUTH_DEPRECATED_EXPORT
#define APPLE_AUTH_DEPRECATED_NO_EXPORT
#endif
"""


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def download_verified(url: str, dst: Path, expected_sha256: str) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.is_file() and sha256_file(dst) == expected_sha256:
        return
    tmp = dst.with_suffix(dst.suffix + ".tmp")
    tmp.unlink(missing_ok=True)
    cafile = os.environ.get("SSL_CERT_FILE") or None
    ctx = ssl.create_default_context(cafile=cafile)
    try:
        with urllib.request.urlopen(url, timeout=120, context=ctx) as resp, tmp.open("wb") as out:
            shutil.copyfileobj(resp, out)
    except Exception:
        tmp.unlink(missing_ok=True)
        subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", str(tmp), url], check=True)
    actual = sha256_file(tmp)
    if actual != expected_sha256:
        tmp.unlink(missing_ok=True)
        raise SystemExit(f"SHA-256 mismatch for {url}: got {actual}, expected {expected_sha256}")
    tmp.replace(dst)


def ensure_apple_auth(cache_dir: Path) -> Path:
    src = cache_dir / f"apple-auth-{APPLE_AUTH_TAG}"
    marker = src / ".unixnu-patched-v1"
    if marker.is_file():
        return src
    if src.exists():
        shutil.rmtree(src)
    src.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["git", "clone", "--depth", "1", "--branch", APPLE_AUTH_TAG, APPLE_AUTH_REPO, str(src)],
        check=True,
    )
    head = subprocess.check_output(["git", "-C", str(src), "rev-parse", "HEAD"], text=True).strip()
    if head != APPLE_AUTH_COMMIT:
        shutil.rmtree(src)
        raise SystemExit(f"apple-auth commit mismatch: got {head}, expected {APPLE_AUTH_COMMIT}")
    subprocess.run(["git", "-C", str(src), "apply", str(APPLE_AUTH_PATCH)], check=True)
    marker.write_text(APPLE_AUTH_COMMIT + "\n", encoding="utf-8")
    return src


def ensure_mbedtls(cache_dir: Path) -> Path:
    tarball = cache_dir / MBEDTLS_TARBALL_NAME
    download_verified(MBEDTLS_TARBALL_URL, tarball, MBEDTLS_TARBALL_SHA256)
    src = cache_dir / f"mbedtls-{MBEDTLS_VERSION}"
    marker = src / ".extracted"
    if marker.is_file():
        return src
    if src.exists():
        shutil.rmtree(src)
    with tarfile.open(tarball, "r:bz2") as tf:
        tf.extractall(cache_dir)
    marker.write_text(MBEDTLS_TARBALL_SHA256 + "\n", encoding="utf-8")
    return src


def compile_static_lib(
    compiler: str,
    sources: list[Path],
    flags: list[str],
    obj_dir: Path,
    lib_path: Path,
) -> Path:
    if lib_path.is_file():
        return lib_path
    obj_dir.mkdir(parents=True, exist_ok=True)
    objs: list[Path] = []
    jobs: list[tuple[Path, Path]] = []
    for s in sources:
        rel = hashlib.sha256(str(s).encode()).hexdigest()[:10]
        obj = obj_dir / f"{s.stem}-{rel}.o"
        objs.append(obj)
        if not obj.is_file():
            jobs.append((s, obj))

    def _compile(pair: tuple[Path, Path]) -> None:
        src_path, obj_path = pair
        subprocess.run([compiler, *flags, "-c", str(src_path), "-o", str(obj_path)], check=True)

    if jobs:
        workers = min(len(jobs), os.cpu_count() or 4)
        with ThreadPoolExecutor(max_workers=workers) as ex:
            list(ex.map(_compile, jobs))

    tmp_lib = lib_path.with_suffix(".a.tmp")
    tmp_lib.unlink(missing_ok=True)
    subprocess.run(["ar", "rcs", str(tmp_lib), *[str(o) for o in objs]], check=True)
    subprocess.run(["ranlib", str(tmp_lib)], check=True)
    tmp_lib.replace(lib_path)
    return lib_path


def sign_and_verify(path: Path) -> None:
    subprocess.run(["codesign", "--force", "--sign", "-", str(path)], check=True)
    subprocess.run(["codesign", "--verify", "--strict", str(path)], check=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument(
        "--cache-dir",
        type=Path,
        default=REPO_ROOT / ".cache/apple-auth-deps",
    )
    args = parser.parse_args()

    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    cache_dir = args.cache_dir.resolve()
    cache_dir.mkdir(parents=True, exist_ok=True)

    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    clang = subprocess.check_output(["xcrun", "--sdk", "macosx", "--find", "clang"], text=True).strip()
    clangxx = subprocess.check_output(["xcrun", "--sdk", "macosx", "--find", "clang++"], text=True).strip()

    # 1. Build 3-slice universal libvirtualmac_apple_auth.dylib (x86_64 + arm64 + arm64e)
    print("==> Building libvirtualmac_apple_auth.dylib (x86_64 arm64 arm64e)")
    auth_slices: list[Path] = []
    for arch in ("x86_64", "arm64", "arm64e"):
        slice_path = out / f"libvirtualmac_apple_auth.{arch}.dylib"
        subprocess.run(
            [
                clang,
                "-arch", arch,
                "-mmacosx-version-min=12.0",
                "-isysroot", sdk,
                "-dynamiclib",
                "-install_name", "/Library/VirtualMac/AppleAuth/libvirtualmac_apple_auth.dylib",
                "-Os",
                "-fobjc-arc",
                "-fblocks",
                "-Wall", "-Wextra",
                "-Wno-unused-parameter",
                "-I", str(ROOT),
                str(ROOT / "VirtualMacAppleAuthCompat.m"),
                "-framework", "Foundation",
                "-framework", "Security",
                "-o", str(slice_path),
            ],
            check=True,
        )
        auth_slices.append(slice_path)
    auth_dylib = out / "libvirtualmac_apple_auth.dylib"
    subprocess.run(["xcrun", "lipo", "-create", *[str(p) for p in auth_slices], "-output", str(auth_dylib)], check=True)
    for p in auth_slices:
        p.unlink(missing_ok=True)
    sign_and_verify(auth_dylib)

    # 2. Build 3-slice universal libvirtualmac_ids_compat.dylib (x86_64 + arm64 + arm64e)
    print("==> Building libvirtualmac_ids_compat.dylib (x86_64 arm64 arm64e)")
    ids_slices: list[Path] = []
    for arch in ("x86_64", "arm64", "arm64e"):
        slice_path = out / f"libvirtualmac_ids_compat.{arch}.dylib"
        subprocess.run(
            [
                clangxx,
                "-std=c++17",
                "-arch", arch,
                "-mmacosx-version-min=13.0",
                "-isysroot", sdk,
                "-dynamiclib",
                "-install_name", "/Library/VirtualMac/AppleAuth/libvirtualmac_ids_compat.dylib",
                "-Os",
                "-fobjc-arc",
                "-fvisibility=hidden",
                "-fstack-protector-strong",
                "-Wall", "-Wextra",
                "-Wno-unused-function",
                "-framework", "Foundation",
                "-framework", "CoreFoundation",
                "-framework", "Security",
                str(ROOT / "VirtualMacIdsCompat.mm"),
                "-o", str(slice_path),
            ],
            check=True,
        )
        ids_slices.append(slice_path)
    ids_dylib = out / "libvirtualmac_ids_compat.dylib"
    subprocess.run(["xcrun", "lipo", "-create", *[str(p) for p in ids_slices], "-output", str(ids_dylib)], check=True)
    for p in ids_slices:
        p.unlink(missing_ok=True)
    sign_and_verify(ids_dylib)

    # 3. Build vmhostauth root launchd injection helper (arm64)
    print("==> Building vmhostauth (arm64)")
    helper_bin = out / "vmhostauth"
    subprocess.run(
        [
            clang,
            "-target", "arm64-apple-macos12.0",
            "-isysroot", sdk,
            "-O2",
            "-fobjc-arc",
            "-fblocks",
            "-Wall", "-Wextra",
            str(ROOT / "vmhostauth.m"),
            "-framework", "Foundation",
            "-o", str(helper_bin),
        ],
        check=True,
    )
    helper_bin.chmod(0o755)
    sign_and_verify(helper_bin)

    # 4. Build vmhostanisetted (arm64 macOS, pinned apple-auth v0.1.3 + MbedTLS 3.6.2)
    print("==> Preparing apple-auth v0.1.3 + MbedTLS 3.6.2 and building vmhostanisetted (arm64)")
    apple_auth_src = ensure_apple_auth(cache_dir)
    mbedtls_src = ensure_mbedtls(cache_dir)

    build_key = "macos-arm64-13"
    dep_build = cache_dir / "build" / build_key
    dep_build.mkdir(parents=True, exist_ok=True)

    mbed_include = mbedtls_src / "include"
    mbed_sources = sorted((mbedtls_src / "library").glob("*.c"))
    mbed_lib = compile_static_lib(
        clang,
        mbed_sources,
        [
            "-target", "arm64-apple-macos13.0",
            "-isysroot", sdk,
            "-Os",
            "-fPIC",
            "-I", str(mbed_include),
            "-I", str(mbedtls_src / "library"),
        ],
        dep_build / "mbed-obj",
        dep_build / "libmbedcrypto.a",
    )

    aa_gen_inc = dep_build / "apple-auth-gen"
    (aa_gen_inc / "apple_auth").mkdir(parents=True, exist_ok=True)
    (aa_gen_inc / "apple_auth/export.h").write_text(STATIC_EXPORT_H, encoding="utf-8")
    aa_sources = [apple_auth_src / rel for rel in APPLE_AUTH_ADI_SOURCES]
    aa_lib = compile_static_lib(
        clangxx,
        aa_sources,
        [
            "-std=c++20",
            "-target", "arm64-apple-macos13.0",
            "-isysroot", sdk,
            "-Os",
            "-fPIC",
            "-I", str(apple_auth_src / "include"),
            "-I", str(apple_auth_src / "src"),
            "-I", str(aa_gen_inc),
            "-I", str(mbed_include),
        ],
        dep_build / "aa-obj",
        dep_build / "libapple_auth.a",
    )

    anisetted_bin = out / "vmhostanisetted"
    subprocess.run(
        [
            clangxx,
            "-std=c++20",
            "-target", "arm64-apple-macos13.0",
            "-isysroot", sdk,
            "-Os",
            "-fobjc-arc",
            "-I", str(ROOT / "anisetted"),
            "-I", str(apple_auth_src / "include"),
            "-I", str(aa_gen_inc),
            "-I", str(mbed_include),
            str(ROOT / "anisetted/vmhostanisetted.mm"),
            str(aa_lib),
            str(mbed_lib),
            "-framework", "Foundation",
            "-framework", "Security",
            "-o", str(anisetted_bin),
        ],
        check=True,
    )
    anisetted_bin.chmod(0o755)
    sign_and_verify(anisetted_bin)

    print(f"Built AppleAuth guest suite in {out}")


if __name__ == "__main__":
    main()
