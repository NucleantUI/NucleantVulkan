#!/usr/bin/env python3
"""Build a package that takes wgpu_native.xcframework with Xcode for macOS,
next to another library xcframework.

    python scripts/check_xcode_build.py            Dependencies/macos/wgpu_native.xcframework,
                                                   as scripts/build_wgpu.py left it
    python scripts/check_xcode_build.py dist/wgpu_native.xcframework.zip
                                                   an archive of it

Xcode copies every library xcframework's Headers/ into the one
$(BUILT_PRODUCTS_DIR)/include/, so two that both have a module.modulemap at
the root of Headers/ fail the build before anything compiles ("Multiple
commands produce '…/include/module.modulemap'"). An app links wgpu_native
next to whatever other xcframeworks its packages bring. The other one here,
COther, has its module map at the root. `swift build` copies no headers, so
only an Xcode build shows the collision.

The package made here is a library that imports both modules and calls into
each: the build has to place both xcframeworks' headers, and clang has to
find CWgpu's module map where the xcframework keeps it.

It is made in scripts/.work/xcode-check, with its own derived data.
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
PACKAGE_ROOT = SCRIPT_DIR.parent
XCFRAMEWORK = PACKAGE_ROOT / "Dependencies" / "macos" / "wgpu_native.xcframework"
WORK_DIR = SCRIPT_DIR / ".work" / "xcode-check"

OTHER_HEADER = "int other_answer(void);\n"
OTHER_SOURCE = "int other_answer(void) { return 42; }\n"
# At the root of Headers/.
OTHER_MODULEMAP = """module COther {
    header "other.h"
    export *
}
"""

# Read by the SwiftPM inside the Xcode that builds it, which on a GitHub
# runner is older than the Swift the package itself is built with: the tools
# version is one every such Xcode reads.
CONSUMER_MANIFEST = """// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Consumer",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Consumer", targets: ["Consumer"]),
    ],
    targets: [
        .binaryTarget(name: "COther", path: "COther.xcframework"),
        .binaryTarget(name: "CWgpu", path: "wgpu_native.xcframework"),
        .target(name: "Consumer", dependencies: ["COther", "CWgpu"]),
    ]
)
"""

CONSUMER_SOURCE = """import COther
import CWgpu

public func wgpuVersion() -> UInt32 {
    wgpuGetVersion()
}

public func otherAnswer() -> Int32 {
    other_answer()
}
"""


def log(message: str) -> None:
    print(f"[check_xcode_build] {message}", flush=True)


def run(cmd: list[str], cwd: Path | None = None) -> None:
    log("$ " + " ".join(cmd))
    if subprocess.run(cmd, cwd=cwd).returncode != 0:
        sys.exit(f"error: {cmd[0]} failed")


def make_other(consumer: Path) -> None:
    """COther.xcframework: a static library, its module map at the root of Headers/."""
    src = WORK_DIR / "other"
    include = src / "include"
    include.mkdir(parents=True)
    (include / "other.h").write_text(OTHER_HEADER)
    (include / "module.modulemap").write_text(OTHER_MODULEMAP)
    (src / "other.c").write_text(OTHER_SOURCE)
    run(["xcrun", "clang", "-c", "-arch", "arm64", "-arch", "x86_64", "-mmacosx-version-min=14.0",
         str(src / "other.c"), "-o", str(src / "other.o")])
    run(["libtool", "-static", "-o", str(src / "libCOther.a"), str(src / "other.o")])
    run(["xcodebuild", "-create-xcframework", "-library", str(src / "libCOther.a"), "-headers", str(include),
         "-output", str(consumer / "COther.xcframework")])


def take_wgpu(xcframework: Path, consumer: Path) -> None:
    """wgpu_native.xcframework into the package: a binary target's path is
    inside its package."""
    if xcframework.suffix == ".zip":
        run(["ditto", "-x", "-k", str(xcframework), str(consumer)])
    else:
        run(["ditto", str(xcframework), str(consumer / XCFRAMEWORK.name)])
    if not (consumer / XCFRAMEWORK.name / "Info.plist").exists():
        sys.exit(f"error: {xcframework} holds no {XCFRAMEWORK.name}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("xcframework", type=Path, nargs="?", default=XCFRAMEWORK,
                        help="wgpu_native.xcframework, or a zip of it")
    args = parser.parse_args()

    if sys.platform != "darwin":
        sys.exit("error: an Xcode build needs macOS")
    for tool in ("xcrun", "libtool", "xcodebuild", "ditto"):
        if shutil.which(tool) is None:
            sys.exit(f"error: {tool} not found on PATH")
    xcframework: Path = args.xcframework.resolve()
    if not xcframework.exists():
        sys.exit(f"error: no {args.xcframework}: run scripts/build_wgpu.py first")

    if WORK_DIR.exists():
        shutil.rmtree(WORK_DIR)
    consumer = WORK_DIR / "Consumer"
    (consumer / "Sources" / "Consumer").mkdir(parents=True)
    (consumer / "Package.swift").write_text(CONSUMER_MANIFEST)
    (consumer / "Sources" / "Consumer" / "Consumer.swift").write_text(CONSUMER_SOURCE)
    make_other(consumer)
    take_wgpu(xcframework, consumer)

    run(["xcodebuild", "build", "-scheme", "Consumer", "-destination", "platform=macOS",
         "-derivedDataPath", str(WORK_DIR / "DerivedData")], cwd=consumer)
    log("the Xcode build takes wgpu_native next to COther")
    return 0


if __name__ == "__main__":
    sys.exit(main())
