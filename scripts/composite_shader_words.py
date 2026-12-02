#!/usr/bin/env python3
"""Write the composite shader's SPIR-V into the Swift source that carries it.

    python3 scripts/composite_shader_words.py composite.spv

`composite.spv` is Shaders/composite.py as PyShader's compiler writes it (the
command is at the top of that file). This rewrites the words in
Sources/NucleantVulkan/CompositePipeline+Shader.swift, between its two
marker lines, and nothing else in it.
"""

from __future__ import annotations

import pathlib
import struct
import sys

PACKAGE_ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE = PACKAGE_ROOT / "Sources" / "NucleantVulkan" / "CompositePipeline+Shader.swift"
BEGIN = "        // words: begin\n"
END = "        // words: end\n"


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    data = pathlib.Path(sys.argv[1]).read_bytes()
    if len(data) % 4 or data[:4] != struct.pack("<I", 0x07230203):
        sys.exit(f"error: {sys.argv[1]} is not a little-endian SPIR-V module")
    words = struct.unpack(f"<{len(data) // 4}I", data)
    lines = [
        "        " + " ".join(f"0x{word:08x}," for word in words[i:i + 6]) + "\n"
        for i in range(0, len(words), 6)
    ]
    text = SOURCE.read_text()
    before, rest = text.split(BEGIN)
    _, after = rest.split(END)
    SOURCE.write_text(before + BEGIN + "".join(lines) + END + after)
    print(f"{SOURCE.relative_to(PACKAGE_ROOT)}: {len(words)} words")


if __name__ == "__main__":
    main()
