#!/usr/bin/env python3
"""Build wgpu-native and install it for the host platform.

  * macOS/iOS -> packages Dependencies/macos/wgpu_native.xcframework (the
    `CWgpu` binary target) and wgpu_native_framework.xcframework (`CWgpuFW`,
    for iOS), with three slices:

      * macos-arm64_x86_64          (aarch64-apple-darwin + x86_64-apple-darwin)
      * ios-arm64                   (aarch64-apple-ios)
      * ios-arm64_x86_64-simulator  (aarch64-apple-ios-sim + x86_64-apple-ios)

    Each slice wraps the **dynamic** libwgpu_native.dylib (install name
    @rpath/libwgpu_native.dylib — wgpu-native's default). Shipping it
    dynamic, under that exact name, keeps the whole process on ONE wgpu
    runtime: ThorVG's framework already loads
    `@rpath/libwgpu_native.dylib`, so it resolves to the same embedded copy
    the engine links here — a static slice would give each a private copy
    and crossed handles would corrupt/crash.

  * Windows -> builds wgpu_native.dll and installs it with its import library
    (and the headers) under --prefix (default Dependencies/windows), for the
    release's Windows artifact bundle. Native on Windows; from Linux or macOS
    cross-compiled with cargo-xwin (scripts/windows-cross/Dockerfile).

  * Linux -> builds libwgpu_native.so for the host triple and installs it
    (plus headers and a generated wgpu-native.pc) under --prefix (default
    /usr/local), so the `CWgpu` systemLibrary target in Package.swift finds
    it via `pkg-config wgpu-native` — the same discovery mechanism
    CVulkan/CShaderc/CSPIRVCross use for their apt-packaged Linux
    dependencies. There's no distro package for wgpu-native, so this
    build+install step stands in for `apt install` for it. See
    Dependencies/linux/README.md.

The `webgpu`-native-specific Metal accessors the engine relies on
(wgpuTextureGetNativeMetalTexture / wgpuDeviceGetNativeMetalDevice /
wgpuQueueGetNativeMetalCommandQueue) are upstream as of v29.0.1.1 — no fork
patches are carried; we build the pinned tag straight from NucleantUI's fork.

The source is cloned into scripts/.work (shared with build_vulkan.py) so
repeated runs are incremental. Use --clean to start fresh.
"""

from __future__ import annotations

import argparse
import os
import platform
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

# --- Paths -----------------------------------------------------------------

SCRIPT_DIR = Path(__file__).resolve().parent
PACKAGE_ROOT = SCRIPT_DIR.parent
DEPENDENCIES_DIR = PACKAGE_ROOT / "Dependencies"
DEFAULT_WORK_DIR = SCRIPT_DIR / ".work"

# --- Upstream source (NucleantUI's fork of gfx-rs/wgpu-native) -------------

WGPU_REPO = "https://github.com/NucleantUI/wgpu-native.git"
# v29.0.1.1 plus wgpuDeviceCreateTextureWithExportedFd — the exportable-memory
# texture the ThorVG handoff imports on Linux and Android — and, since
# v29.0.1.3, its Windows twin wgpuDeviceCreateTextureWithExportedWin32Handle.
# Upstream has no equivalent, so this tag is the fork's own revision of that
# upstream release.
WGPU_REF = "v29.0.1.3"

DYLIB = "libwgpu_native.dylib"

# Apple deployment targets — must match Package.swift's platforms.
MACOS_DEPLOYMENT = "14.0"
IOS_DEPLOYMENT = "15.0"

# One xcframework slice per Apple platform. Each is lipo'd from its Rust
# target triples; `platform` is only used for logging/labels.
SLICES = {
    "macos": {
        "targets": ["aarch64-apple-darwin", "x86_64-apple-darwin"],
        "deployment_env": ("MACOSX_DEPLOYMENT_TARGET", MACOS_DEPLOYMENT),
    },
    "ios": {
        "targets": ["aarch64-apple-ios"],
        "deployment_env": ("IPHONEOS_DEPLOYMENT_TARGET", IOS_DEPLOYMENT),
    },
    "iossim": {
        "targets": ["aarch64-apple-ios-sim", "x86_64-apple-ios"],
        "deployment_env": ("IPHONEOS_DEPLOYMENT_TARGET", IOS_DEPLOYMENT),
    },
}

ALL_TARGETS = sorted({t for s in SLICES.values() for t in s["targets"]})


# --- Shell helpers ---------------------------------------------------------

def log(message: str) -> None:
    print(f"\033[1;34m[build_wgpu]\033[0m {message}", flush=True)


def run(cmd: list[str], cwd: Path | None = None, env: dict | None = None) -> None:
    log("$ " + " ".join(str(c) for c in cmd) + (f"   (cwd={cwd})" if cwd else ""))
    subprocess.run(cmd, cwd=cwd, env=env, check=True)


def fetch_crates(src: Path, env: dict) -> None:
    """Download wgpu-native's crates before building, retrying: cargo's own
    few retries all come within seconds, so a short blip reaching crates.io
    would fail the whole build. With the crates downloaded, the build after
    needs no network."""
    env = dict(env, CARGO_NET_RETRY="10")
    for attempt in range(1, 4):
        log(f"$ cargo fetch   (cwd={src}, attempt {attempt}/3)")
        if subprocess.run(["cargo", "fetch"], cwd=src, env=env).returncode == 0:
            return
        if attempt < 3:
            log(f"cargo fetch failed; trying again in {60 * attempt}s")
            time.sleep(60 * attempt)
    sys.exit("error: could not download wgpu-native's crates")


def require(tool: str) -> None:
    if shutil.which(tool) is None:
        sys.exit(f"error: required tool '{tool}' not found on PATH")


def sync_repo(repo: str, ref: str, dest: Path) -> None:
    """Clone `repo` at `ref` (with submodules) into `dest`, or update it."""
    require("git")
    if (dest / ".git").is_dir():
        log(f"updating {dest.name} -> {ref}")
        run(["git", "fetch", "--tags", "--depth", "1", "origin", ref], cwd=dest)
        run(["git", "checkout", "--force", ref], cwd=dest)
    else:
        dest.parent.mkdir(parents=True, exist_ok=True)
        log(f"cloning {repo} @ {ref}")
        run(["git", "clone", "--depth", "1", "--branch", ref,
             "--recurse-submodules", repo, str(dest)])
    if (dest / ".gitmodules").is_file():
        run(["git", "submodule", "update", "--init", "--depth", "1"], cwd=dest)


# --- Rust build ------------------------------------------------------------

def ensure_targets(src: Path) -> None:
    """Install the Rust std for every triple onto the repo-pinned toolchain."""
    require("rustup")
    # Run inside the repo so wgpu-native's rust-toolchain.toml override selects
    # the toolchain the std is added to — otherwise it lands on the default
    # toolchain and the pinned one still can't cross-compile.
    run(["rustup", "target", "add", *ALL_TARGETS], cwd=src)


def cargo_build(src: Path, target: str, deployment_env: tuple[str, str]) -> Path:
    """Release-build wgpu-native for one triple; return the built dylib path."""
    require("cargo")
    env = dict(os.environ)
    # Force the rustup shims ahead of any standalone /usr/local/bin rust — the
    # latter ignores the repo's rust-toolchain.toml and only carries the host
    # target's std, so cross builds fail with "can't find crate for core".
    cargo_bin = Path.home() / ".cargo" / "bin"
    env["PATH"] = str(cargo_bin) + os.pathsep + env.get("PATH", "")
    key, value = deployment_env
    env[key] = value
    fetch_crates(src, env)
    run(["cargo", "build", "--release", "--target", target], cwd=src, env=env)
    dylib = src / "target" / target / "release" / DYLIB
    if not dylib.is_file():
        sys.exit(f"error: expected dylib not produced: {dylib}")
    return dylib


def lipo(dylibs: list[Path], out: Path) -> Path:
    """Fuse per-arch dylibs into one fat dylib (or copy through if single), and
    stamp the install name to @rpath/libwgpu_native.dylib — cargo emits an
    absolute build-dir install name, but the whole sharing model (ThorVG's
    framework loads `@rpath/libwgpu_native.dylib`, the engine links the same)
    depends on this exact id."""
    require("lipo")
    require("install_name_tool")
    out.parent.mkdir(parents=True, exist_ok=True)
    if len(dylibs) == 1:
        shutil.copy2(dylibs[0], out)
    else:
        run(["lipo", "-create", *[str(d) for d in dylibs], "-output", str(out)])
    run(["install_name_tool", "-id", f"@rpath/{DYLIB}", str(out)])
    return out


# --- Header module ---------------------------------------------------------

def assemble_headers(src: Path, out_dir: Path) -> Path:
    """Lay out the CWgpu clang module: wgpu.h + webgpu.h (flat, since wgpu.h
    does `#include "webgpu.h"`) plus a modulemap named to match the existing
    `import CWgpu` — so no Swift import churn.

    The module map goes in a CWgpu/ folder, not beside the headers at the
    root: Xcode copies every library xcframework's Headers/ into the one
    $(BUILT_PRODUCTS_DIR)/include/, where a root module.modulemap collides
    with any other xcframework's ("Multiple commands produce
    '…/include/module.modulemap'"). Clang still finds it for `import CWgpu`,
    in the folder named after the module. The headers stay at the root:
    ThorVG's build reads them there (NucleantThorVG/scripts/build_thorvg.py).
    scripts/check_xcode_build.py checks that an Xcode build takes it so."""
    if out_dir.exists():
        shutil.rmtree(out_dir)
    (out_dir / "CWgpu").mkdir(parents=True)
    shutil.copy2(src / "ffi" / "wgpu.h", out_dir / "wgpu.h")
    shutil.copy2(src / "ffi" / "webgpu-headers" / "webgpu.h", out_dir / "webgpu.h")
    (out_dir / "CWgpu" / "module.modulemap").write_text(
        "// wgpu-native C API, exposed to Swift as `CWgpu` (module name kept so\n"
        "// `import CWgpu` in VulkanRenderEngine/WgpuContext is unchanged).\n"
        "module CWgpu {\n"
        '    header "../wgpu.h"\n'
        "    export *\n"
        "}\n"
    )
    return out_dir


# --- XCFramework -----------------------------------------------------------

def create_xcframework(slice_libs: dict[str, Path], headers: Path, out: Path) -> None:
    require("xcodebuild")
    if out.exists():
        log(f"removing previous {out}")
        shutil.rmtree(out)
    out.parent.mkdir(parents=True, exist_ok=True)
    cmd = ["xcodebuild", "-create-xcframework"]
    for lib in slice_libs.values():
        cmd += ["-library", str(lib), "-headers", str(headers)]
    cmd += ["-output", str(out)]
    run(cmd)
    log(f"wgpu_native.xcframework installed -> {out}")


def create_ios_framework_xcframework(ios_dylib: Path, iossim_dylib: Path,
                                     src: Path, out: Path) -> None:
    """iOS links `.framework` bundles, not bare dylibs — so alongside the
    library xcframework (used on macOS) emit a framework-style one for iOS:
    wgpu_native.framework per slice, install name
    @rpath/wgpu_native.framework/wgpu_native (the same reference ThorVG's iOS
    framework links, so the process shares one embedded copy). Carries a module
    map so Swift can `import wgpu_native`."""
    require("xcodebuild")
    require("install_name_tool")
    if out.exists():
        shutil.rmtree(out)
    stage = out.parent / "_wgpu_fw_stage"
    if stage.exists():
        shutil.rmtree(stage)

    plist = (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleExecutable</key><string>wgpu_native</string>\n'
        '  <key>CFBundleIdentifier</key><string>org.gfx-rs.wgpu-native</string>\n'
        '  <key>CFBundleName</key><string>wgpu_native</string>\n'
        '  <key>CFBundlePackageType</key><string>FMWK</string>\n'
        '  <key>MinimumOSVersion</key><string>15.0</string>\n'
        '</dict></plist>\n'
    )

    def _framework(dylib: Path, slice_name: str) -> Path:
        fw = stage / slice_name / "wgpu_native.framework"
        (fw / "Headers").mkdir(parents=True)
        (fw / "Modules").mkdir(parents=True)
        shutil.copy2(dylib, fw / "wgpu_native")
        run(["install_name_tool", "-id",
             "@rpath/wgpu_native.framework/wgpu_native", str(fw / "wgpu_native")])
        shutil.copy2(src / "ffi" / "wgpu.h", fw / "Headers" / "wgpu.h")
        shutil.copy2(src / "ffi" / "webgpu-headers" / "webgpu.h", fw / "Headers" / "webgpu.h")
        (fw / "Modules" / "module.modulemap").write_text(
            "framework module wgpu_native {\n"
            '    header "wgpu.h"\n'
            "    export *\n"
            "}\n"
        )
        (fw / "Info.plist").write_text(plist)
        return fw

    ios_fw = _framework(ios_dylib, "ios")
    sim_fw = _framework(iossim_dylib, "iossim")
    out.parent.mkdir(parents=True, exist_ok=True)
    run(["xcodebuild", "-create-xcframework",
         "-framework", str(ios_fw), "-framework", str(sim_fw),
         "-output", str(out)])
    shutil.rmtree(stage, ignore_errors=True)
    log(f"wgpu_native_framework.xcframework installed -> {out}")


# --- Linux -------------------------------------------------------------

LINUX_SO = "libwgpu_native.so"

def cargo_build_host(src: Path) -> Path:
    """Release-build wgpu-native for the host triple; return the built .so."""
    require("cargo")
    env = dict(os.environ)
    cargo_bin = Path.home() / ".cargo" / "bin"
    env["PATH"] = str(cargo_bin) + os.pathsep + env.get("PATH", "")
    fetch_crates(src, env)
    run(["cargo", "build", "--release"], cwd=src, env=env)
    so = src / "target" / "release" / LINUX_SO
    if not so.is_file():
        sys.exit(f"error: expected shared object not produced: {so}")
    return so


def write_pkgconfig(prefix: Path, version: str) -> Path:
    """Emit prefix/lib/pkgconfig/wgpu-native.pc so `pkgConfig: "wgpu-native"`
    in Package.swift's CWgpu systemLibrary target can find the library —
    same discovery path as the apt-packaged shaderc.pc / spirv-cross-c-shared.pc."""
    pc_dir = prefix / "lib" / "pkgconfig"
    pc_dir.mkdir(parents=True, exist_ok=True)
    pc_file = pc_dir / "wgpu-native.pc"
    pc_file.write_text(
        f"prefix={prefix}\n"
        "exec_prefix=${prefix}\n"
        "libdir=${prefix}/lib\n"
        "includedir=${prefix}/include\n"
        "\n"
        "Name: wgpu-native\n"
        "Description: wgpu-native (WebGPU implementation in Rust)\n"
        f"Version: {version}\n"
        "\n"
        "Libs: -L${libdir} -lwgpu_native\n"
        "Cflags: -I${includedir}\n"
    )
    return pc_file


def install_linux(so: Path, src: Path, prefix: Path, version: str) -> None:
    lib_dir = prefix / "lib"
    include_dir = prefix / "include"
    lib_dir.mkdir(parents=True, exist_ok=True)
    include_dir.mkdir(parents=True, exist_ok=True)

    try:
        shutil.copy2(so, lib_dir / LINUX_SO)
        # Flat layout matching the macOS/iOS xcframework headers: wgpu.h
        # #includes "webgpu.h" from the same directory.
        shutil.copy2(src / "ffi" / "wgpu.h", include_dir / "wgpu.h")
        shutil.copy2(src / "ffi" / "webgpu-headers" / "webgpu.h", include_dir / "webgpu.h")
        write_pkgconfig(prefix, version)
    except PermissionError:
        sys.exit(
            f"error: no permission to write under {prefix}\n"
            "  Either re-run with sudo, or pass --prefix to install somewhere "
            "writable (e.g. --prefix ~/.local) and export PKG_CONFIG_PATH to "
            "include <prefix>/lib/pkgconfig so pkg-config can find it."
        )

    log(f"wgpu-native installed -> {lib_dir / LINUX_SO}")
    log(f"headers installed -> {include_dir}")
    log(f"pkg-config file installed -> {lib_dir / 'pkgconfig' / 'wgpu-native.pc'}")


def build_linux(work_dir: Path, ref: str, prefix: Path) -> None:
    src = work_dir / "wgpu-native"
    sync_repo(WGPU_REPO, ref, src)
    so = cargo_build_host(src)
    version = ref.lstrip("v")
    install_linux(so, src, prefix, version)


# --- Windows ---------------------------------------------------------------
#
# wgpu_native.dll for the release's Windows artifact bundle — the DLL ThorVG's
# wg engine loads too, so the process keeps one wgpu runtime, as with
# libwgpu_native.so on Linux:
#
#   <prefix>/bin/wgpu_native.dll
#   <prefix>/lib/wgpu_native.lib     the DLL's import library
#   <prefix>/include/wgpu.h, webgpu.h
#
# cargo names the import library wgpu_native.dll.lib; its wgpu_native.lib is
# the crate's *static* library (crate-type staticlib), which would give the
# product a copy of wgpu of its own. So the import library is installed under
# the name the product links, -lwgpu_native.
#
# Native on Windows (MSVC); from Linux or macOS cross-compiled with cargo-xwin,
# which brings clang-cl/lld-link and Microsoft's CRT and SDK — the
# scripts/windows-cross/Dockerfile image has it. Either way an MSVC-ABI DLL.

WINDOWS_SO = "wgpu_native.dll"

# --windows-arch -> Rust target triple.
WINDOWS_TARGETS = {
    "x86_64": "x86_64-pc-windows-msvc",
    "arm64": "aarch64-pc-windows-msvc",
}


def default_windows_arch() -> str:
    """The host's architecture on Windows (the build is native there); x86_64
    for a cross-compile."""
    if platform.system() == "Windows" and platform.machine().upper() == "ARM64":
        return "arm64"
    return "x86_64"


def xwin_environment(src: Path, triple: str, env: dict) -> dict:
    """cargo-xwin's environment for `triple` — clang-cl and lld-link against
    Microsoft's CRT and SDK — for a plain cargo build, with MS compatibility
    added to bindgen's clang arguments. bindgen runs libclang over wgpu.h, and
    the MSVC stdint.h spells UINT32_MAX `0xffffffffui32`, a literal only an
    MS-compatible clang reads: without it every WGPU_*_UNDEFINED constant
    (UINT32_MAX, SIZE_MAX) drops out of the bindings. cargo-xwin sets that
    variable itself, so `cargo xwin build` cannot be told."""
    listing = subprocess.run(["cargo", "xwin", "env", "--target", triple], cwd=src, env=env,
                             check=True, capture_output=True, text=True).stdout
    env = dict(env)
    for line in listing.splitlines():
        match = re.fullmatch(r'export (\w+)="(.*)";', line.strip())
        if match:
            env[match[1]] = match[2]
    key = "BINDGEN_EXTRA_CLANG_ARGS_" + triple.replace("-", "_")
    env[key] = (env.get(key, "") + " -fms-extensions -fms-compatibility").strip()
    return env


def cargo_build_windows(src: Path, triple: str) -> Path:
    """Release-build wgpu-native for one Windows triple; return the build's
    output directory."""
    require("cargo")
    require("rustup")
    env = dict(os.environ)
    cargo_bin = Path.home() / ".cargo" / "bin"
    env["PATH"] = str(cargo_bin) + os.pathsep + env.get("PATH", "")
    # Inside the repo, so the std lands on the toolchain rust-toolchain.toml
    # pins (see ensure_targets).
    run(["rustup", "target", "add", triple], cwd=src, env=env)
    fetch_crates(src, env)
    if platform.system() != "Windows":
        require("cargo-xwin")
        env = xwin_environment(src, triple, env)
    run(["cargo", "build", "--release", "--target", triple], cwd=src, env=env)
    out = src / "target" / triple / "release"
    for name in (WINDOWS_SO, WINDOWS_SO + ".lib"):
        if not (out / name).is_file():
            sys.exit(f"error: expected {name} not produced under {out}")
    return out


def build_windows(work_dir: Path, ref: str, arch: str, prefix: Path) -> None:
    src = work_dir / "wgpu-native"
    sync_repo(WGPU_REPO, ref, src)
    out = cargo_build_windows(src, WINDOWS_TARGETS[arch])

    bin_dir = prefix / "bin"
    lib_dir = prefix / "lib"
    include_dir = prefix / "include"
    for d in (bin_dir, lib_dir, include_dir):
        d.mkdir(parents=True, exist_ok=True)
    shutil.copy2(out / WINDOWS_SO, bin_dir / WINDOWS_SO)
    shutil.copy2(out / (WINDOWS_SO + ".lib"), lib_dir / "wgpu_native.lib")
    # Flat, as everywhere: wgpu.h #includes "webgpu.h" from beside it.
    shutil.copy2(src / "ffi" / "wgpu.h", include_dir / "wgpu.h")
    shutil.copy2(src / "ffi" / "webgpu-headers" / "webgpu.h", include_dir / "webgpu.h")
    log(f"wgpu-native ({arch}) installed -> {bin_dir / WINDOWS_SO}")
    log(f"import library installed -> {lib_dir / 'wgpu_native.lib'}")
    log(f"headers installed -> {include_dir}")


# --- Android ---------------------------------------------------------------
#
# Unlike Linux there is no system prefix and no pkg-config: the .so is vendored
# per ABI under Dependencies/android/<abi>/lib, which is exactly where the
# `CWgpu` target's -L points when Package.swift resolves to `.android`. Headers
# are NOT installed here — CWgpu vendors wgpu.h/webgpu.h in its own include/
# directory (publicHeadersPath), the same as on Linux.
#
# ThorVG's `wg` engine and this engine must land on the SAME loaded
# libwgpu_native.so, so the soname stays the default libwgpu_native.so and
# Gradle stages exactly one copy into jniLibs.

ANDROID_SO = "libwgpu_native.so"

# ABI -> (rust target triple, NDK clang prefix). The clang prefix differs from
# the rust triple for 32-bit ARM: rust says armv7-linux-androideabi, the NDK
# ships armv7a-linux-androideabi<api>-clang.
ANDROID_ABIS: dict[str, tuple[str, str]] = {
    "arm64-v8a":   ("aarch64-linux-android",     "aarch64-linux-android"),
    "x86_64":      ("x86_64-linux-android",      "x86_64-linux-android"),
    "armeabi-v7a": ("armv7-linux-androideabi",   "armv7a-linux-androideabi"),
}

# Matches [tool.kivy-school.android] min_api, which is pinned at the Swift
# Android SDK's floor.
ANDROID_API_DEFAULT = 28



def find_ndk(explicit: Path | None) -> Path:
    """Locate an Android NDK, preferring anything the caller/environment names.

    No hardcoded install location and no probing: ksproject provisions the
    Android toolchain and exports it, so the path is handed in — either as
    --ndk or via ANDROID_NDK_HOME.
    """
    if explicit is not None:
        return explicit.resolve()
    # Env first: this is what ksproject exports when *it* drives the build.
    for var in ("ANDROID_NDK_HOME", "ANDROID_NDK_ROOT", "NDK_HOME"):
        value = os.environ.get(var)
        if value:
            return Path(value).resolve()
    sys.exit(
        "error: no Android NDK given.\n"
        "  Pass --ndk <path>, or set ANDROID_NDK_HOME — ksproject exports it\n"
        "  when it drives the build; resolve it yourself with\n"
        "  `uv run ksproject android get-path ndk`."
    )


def ndk_toolchain_bin(ndk: Path) -> Path:
    host = platform.system().lower()
    machine = "x86_64" if platform.machine() in ("x86_64", "AMD64") else platform.machine()
    tag = f"{'darwin' if host == 'darwin' else 'linux'}-{machine}"
    bin_dir = ndk / "toolchains" / "llvm" / "prebuilt" / tag / "bin"
    if not bin_dir.is_dir():
        sys.exit(f"error: NDK toolchain not found at {bin_dir}")
    return bin_dir


def cargo_build_android(src: Path, abi: str, ndk: Path, api: int) -> Path:
    """Release-build wgpu-native for one Android ABI; return the built .so."""
    require("cargo")
    require("rustup")
    triple, clang_prefix = ANDROID_ABIS[abi]

    run(["rustup", "target", "add", triple], cwd=src)

    bin_dir = ndk_toolchain_bin(ndk)
    clang = bin_dir / f"{clang_prefix}{api}-clang"
    if not clang.is_file():
        sys.exit(
            f"error: NDK has no compiler for API {api}: {clang}\n"
            "  Pass --api with a level this NDK supports."
        )

    sysroot = bin_dir.parent / "sysroot"
    if not sysroot.is_dir():
        sys.exit(f"error: NDK sysroot not found at {sysroot}")

    env = dict(os.environ)
    cargo_bin = Path.home() / ".cargo" / "bin"
    env["PATH"] = str(cargo_bin) + os.pathsep + env.get("PATH", "")
    # Cargo reads the linker from CARGO_TARGET_<TRIPLE>_LINKER with the triple
    # upper-cased and dashes turned into underscores; the cc crate (used by
    # wgpu's C dependencies) reads CC_/AR_ keyed by the plain triple.
    env[f"CARGO_TARGET_{triple.upper().replace('-', '_')}_LINKER"] = str(clang)
    env[f"CC_{triple}"] = str(clang)
    env[f"AR_{triple}"] = str(bin_dir / "llvm-ar")
    # wgpu-native's build.rs runs bindgen over its own headers. bindgen drives
    # libclang directly and does NOT inherit the target from cargo, so without
    # this it parses against the *host* headers and dies in /usr/include on
    # `bits/libc-header-start.h` (a glibc-only header the NDK's bionic has no
    # equivalent of). Pointing it at the NDK target + sysroot is what makes it
    # read bionic's headers instead.
    env["BINDGEN_EXTRA_CLANG_ARGS"] = (
        f"--target={clang_prefix}{api} --sysroot={sysroot}"
    )
    # Stamp a SONAME. Without one, anything linking this records the resolved
    # *build-host path* as its DT_NEEDED, which does not exist on device. It
    # also underpins the single-instance rule: ThorVG's `wg` engine and this
    # engine must resolve to the same loaded libwgpu_native.so out of the app's
    # native library directory, which only works if both record the bare name.
    rustflags = env.get("RUSTFLAGS", "")
    env["RUSTFLAGS"] = (
        f"{rustflags} -Clink-arg=-Wl,-soname,{ANDROID_SO}".strip()
    )

    fetch_crates(src, env)
    run(["cargo", "build", "--release", "--target", triple], cwd=src, env=env)
    so = src / "target" / triple / "release" / ANDROID_SO
    if not so.is_file():
        sys.exit(f"error: expected shared object not produced: {so}")
    return so


def write_android_pkgconfig(abi: str, include_dir: Path, version: str) -> Path:
    """Emit a per-ABI wgpu-native.pc.

    Swift does not need this — the CWgpu target links by -L/-l directly. ThorVG
    does: its `wg` engine resolves wgpu_native through pkg-config, and since
    thorvg builds both ABIs in one run, each needs its own .pc pointing at its
    own libdir. Mirrors write_pkgconfig() for Linux.
    """
    lib_dir = DEPENDENCIES_DIR / "android" / abi / "lib"
    pc_dir = lib_dir / "pkgconfig"
    pc_dir.mkdir(parents=True, exist_ok=True)
    pc_file = pc_dir / "wgpu-native.pc"
    pc_file.write_text(
        f"libdir={lib_dir}\n"
        f"includedir={include_dir}\n"
        "\n"
        "Name: wgpu-native\n"
        "Description: wgpu-native (WebGPU implementation in Rust)\n"
        f"Version: {version}\n"
        "\n"
        "Libs: -L${libdir} -lwgpu_native\n"
        "Cflags: -I${includedir}\n"
    )
    return pc_file


def build_android(work_dir: Path, ref: str, abis: list[str], ndk: Path, api: int) -> None:
    src = work_dir / "wgpu-native"
    sync_repo(WGPU_REPO, ref, src)
    log(f"using NDK {ndk} (API {api})")

    # Headers are ABI-independent. Flat layout matching the Linux install and
    # the xcframework: wgpu.h #includes "webgpu.h" from the same directory.
    include_dir = DEPENDENCIES_DIR / "android" / "include"
    include_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src / "ffi" / "wgpu.h", include_dir / "wgpu.h")
    shutil.copy2(src / "ffi" / "webgpu-headers" / "webgpu.h", include_dir / "webgpu.h")
    log(f"headers installed -> {include_dir}")

    version = ref.lstrip("v")
    for abi in abis:
        so = cargo_build_android(src, abi, ndk, api)
        lib_dir = DEPENDENCIES_DIR / "android" / abi / "lib"
        lib_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(so, lib_dir / ANDROID_SO)
        log(f"{abi}: wgpu-native installed -> {lib_dir / ANDROID_SO}")
        pc = write_android_pkgconfig(abi, include_dir, version)
        log(f"{abi}: pkg-config file -> {pc}")


# --- macOS/iOS -----------------------------------------------------------

def build_apple(work_dir: Path, ref: str) -> None:
    src = work_dir / "wgpu-native"
    sync_repo(WGPU_REPO, ref, src)
    ensure_targets(src)

    # Build every triple once, then fuse into per-platform slices.
    built: dict[str, Path] = {t: cargo_build(src, t, _env_for(t)) for t in ALL_TARGETS}

    stage = work_dir / "stage"
    slice_libs: dict[str, Path] = {}
    for name, spec in SLICES.items():
        fused = lipo([built[t] for t in spec["targets"]], stage / name / DYLIB)
        slice_libs[name] = fused

    headers = assemble_headers(src, stage / "Headers")
    macos_dir = DEPENDENCIES_DIR / "macos"
    create_xcframework(slice_libs, headers, macos_dir / "wgpu_native.xcframework")

    # iOS also gets a framework-style xcframework (iOS links frameworks, not
    # bare dylibs); macOS keeps using the library one above.
    create_ios_framework_xcframework(
        slice_libs["ios"], slice_libs["iossim"], src,
        macos_dir / "wgpu_native_framework.xcframework")


def build_apple_target(work_dir: Path, ref: str, target: str) -> None:
    """One Apple triple only, without packaging — so a build can go one
    architecture at a time; the plain run after finds each one built."""
    if target not in ALL_TARGETS:
        sys.exit(f"error: unknown Apple target {target}; choices: {', '.join(ALL_TARGETS)}")
    src = work_dir / "wgpu-native"
    sync_repo(WGPU_REPO, ref, src)
    ensure_targets(src)
    cargo_build(src, target, _env_for(target))


# --- Entry point -----------------------------------------------------------

def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--ref", default=WGPU_REF, help="git tag/branch to build")
    parser.add_argument("--work-dir", type=Path, default=DEFAULT_WORK_DIR)
    parser.add_argument("--prefix", type=Path, default=None,
                        help="Linux: install prefix (default: /usr/local); "
                             "Windows: install root (default: Dependencies/windows)")
    parser.add_argument("--clean", action="store_true",
                        help="wipe the work directory before building")
    # Android is never the host, so unlike macOS/Linux it cannot be inferred —
    # it has to be asked for explicitly.
    parser.add_argument("--android", action="store_true",
                        help="cross-compile for Android instead of the host")
    parser.add_argument("--abis", default="arm64-v8a,x86_64",
                        help="Android only: comma-separated ABIs to build "
                             f"(choices: {','.join(ANDROID_ABIS)})")
    parser.add_argument("--ndk", type=Path, default=None,
                        help="Android only: NDK path (else ANDROID_NDK_HOME / "
                             "ANDROID_SDK_ROOT/ndk)")
    parser.add_argument("--api", type=int, default=ANDROID_API_DEFAULT,
                        help=f"Android only: API level (default: {ANDROID_API_DEFAULT})")
    # Like Android, Windows can be built from another host (cross-compiled),
    # so it can be asked for explicitly; on a Windows host it is the default.
    parser.add_argument("--windows", action="store_true",
                        help="build for Windows (native on Windows, else cross-compiled "
                             "with cargo-xwin)")
    parser.add_argument("--windows-arch", choices=list(WINDOWS_TARGETS), default=None,
                        help="Windows only: architecture (default: the host's on Windows, "
                             "else x86_64)")
    parser.add_argument("--apple-target", default=None,
                        help="macOS only: build just this Rust triple, without packaging "
                             f"(choices: {', '.join(ALL_TARGETS)})")
    args = parser.parse_args()

    work_dir: Path = args.work_dir.resolve()
    if args.clean and work_dir.exists():
        log(f"cleaning {work_dir}")
        shutil.rmtree(work_dir)
    work_dir.mkdir(parents=True, exist_ok=True)

    if args.android:
        abis = [a.strip() for a in args.abis.split(",") if a.strip()]
        unknown = [a for a in abis if a not in ANDROID_ABIS]
        if unknown:
            sys.exit(f"error: unknown ABI(s) {unknown}; "
                     f"choices: {', '.join(ANDROID_ABIS)}")
        build_android(work_dir, args.ref, abis, find_ndk(args.ndk), args.api)
        log("done")
        return 0

    system = platform.system()
    if args.windows or system == "Windows":
        prefix = args.prefix or DEPENDENCIES_DIR / "windows"
        build_windows(work_dir, args.ref, args.windows_arch or default_windows_arch(),
                      prefix.resolve())
    elif system == "Darwin" and args.apple_target:
        build_apple_target(work_dir, args.ref, args.apple_target)
    elif system == "Darwin":
        build_apple(work_dir, args.ref)
    elif system == "Linux":
        build_linux(work_dir, args.ref, (args.prefix or Path("/usr/local")).resolve())
    else:
        sys.exit(f"error: unsupported platform '{system}' (need Darwin, Linux or Windows)")

    log("done")
    return 0


def _env_for(target: str) -> tuple[str, str]:
    for spec in SLICES.values():
        if target in spec["targets"]:
            return spec["deployment_env"]
    return ("MACOSX_DEPLOYMENT_TARGET", MACOS_DEPLOYMENT)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except subprocess.CalledProcessError as exc:
        sys.exit(f"error: command failed with exit code {exc.returncode}")
    except KeyboardInterrupt:
        sys.exit(130)
