# The window's composite: one node's image over the whole viewport, its
# texel unchanged. The engine draws it once for every node, with the
# viewport set to where the node shows (VulkanRenderEngine.recordCompositePass).
#
# Compiled ahead of time, its SPIR-V words checked in as
# Sources/NucleantVulkan/CompositePipeline+Shader.swift, so a window goes up
# without a shader compiler. After changing this file, with PyShader's
# compiler:
#
#     pyshaderc Shaders/composite.py -o composite.spv --target graphics \
#         --content-top-down --optimize -O --optimize --strip-debug
#     python3 scripts/composite_shader_words.py composite.spv
#
# `--content-top-down`: a node's image is stored top row first, and `layer`
# reads it so. The image is the module's one descriptor, at binding 2.

from pyshader import *

# The two triangles of a quad over the whole viewport, in y-up clip space.
QUAD = [
    float2(-1.0, -1.0), float2(1.0, -1.0), float2(1.0, 1.0),
    float2(-1.0, -1.0), float2(1.0, 1.0), float2(-1.0, 1.0),
]


class Corner:
    position: float4
    uv: float2


def vertex(vertex_index: int) -> Corner:
    corner = QUAD[vertex_index]
    return Corner(float4(corner, 0.0, 1.0), uv=corner * 0.5 + 0.5)


def fragment(uv: float2) -> float4:
    return layer(uv)
