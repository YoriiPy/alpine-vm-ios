#!/usr/bin/env bash
# Plan GPU (experimental, docs/GPU.md): same pinned UTM build as plan A,
# but keeping virglrenderer + epoxy + ANGLE + Vulkan loader +
# MoltenVK and QEMU --enable-opengl --enable-virglrenderer, so the
# guest can use virtio-gpu-gl (VirGL OpenGL / Venus Vulkan -> Metal).
# Bigger IPA and longer build; the minimal software engine remains
# the default and this script is only run via CI engine=gpu.
set -euo pipefail
cd "$(dirname "$0")/.."
export ALPINE_GPU_ENGINE=1
exec bash scripts/build-engine.sh
