#!/usr/bin/env bash
# Stage the CUDA runtime onnxruntime's CUDA execution provider links into an
# already-packaged Linux LivePose AppImage (or AppDir), and repack it in place.
#
# This is the Linux half of bundle-cuda-windows.sh, and it exists for the same
# reason: score-addon-onnx installs exactly what Microsoft's
# onnxruntime-linux-x64-gpu archive contains. libonnxruntime_providers_cuda.so
# is in it; none of the libraries it links are. So the package advertises a CUDA
# provider that cannot load, and onnxruntime silently falls back to the CPU.
# Nothing in the build says so; the app just runs slowly.
#
# WHAT IS DIFFERENT FROM WINDOWS.
#
# 1. Linux DOES need libcudart/libnvrtc/libcurand: the redistributable math
#    libraries do not link the runtime statically on this platform.
#
# 2. cuDNN's dispatch shim dlopen()s its sub-libraries (no DT_NEEDED entry names
#    them), so the whole cuDNN set ships, as on Windows.
#
# 3. The runtime is not downloaded here. It is the SAME version-matched bundle
#    koaia ships (koaia's KOAIA_GPU_RUNTIME, a directory of the CUDA 13 / cuDNN 9
#    / TensorRT 11 .so files), NOT the host's /opt/cuda, so both tools carry an
#    identical CUDA/cuDNN matrix.
#
# 4. The libraries go into usr/lib, which AppRun already places on
#    LD_LIBRARY_PATH, so no launcher change is needed.
#
# libcuda.so.1 is the NVIDIA DRIVER and is deliberately NOT bundled: it must
# match the host kernel module.
#
# TensorRT is deliberately NOT staged: libonnxruntime_providers_tensorrt.so wants
# TensorRT 10 and the version-matched runtime ships TensorRT 11, so it could never
# load. It is removed instead; otherwise onnxruntime advertises a third execution
# provider that always fails.
#
# APPIMAGE PERMISSIONS. The continuous type2 runtime (2026-10-19 on) extracts
# every directory 0700 on --appimage-extract, and continuous appimagetool (build
# 370, 2026-11-06 on) refuses such an AppDir ("found 1 ERROR(S) in the AppDir").
# The extracted tree is chmod'ed back to normal modes before the repack.
#
# COST: about 1 GB on top of the package.
#
# Usage: bundle-cuda-linux.sh <package.AppImage|AppDir> [runtime]
# The runtime defaults to $LIVEPOSE_CUDA_RUNTIME, then $KOAIA_GPU_RUNTIME. It may
# be a directory, or a .zip / .tar.* of one. appimagetool is taken from
# $APPIMAGETOOL when set, else from PATH. Scratch space goes under $TMPDIR
# (default /var/tmp).

set -euo pipefail

TARGET="${1:-}"
RUNTIME="${2:-${LIVEPOSE_CUDA_RUNTIME:-${KOAIA_GPU_RUNTIME:-}}}"

if [[ -z "$TARGET" || -z "$RUNTIME" ]]; then
  echo "usage: $0 <package.AppImage|AppDir> [runtime]" >&2
  echo "       the runtime may also come from \$LIVEPOSE_CUDA_RUNTIME or \$KOAIA_GPU_RUNTIME" >&2
  exit 2
fi

# The provider's DT_NEEDED CUDA libraries plus what they pull in at run time.
CUDA_CORE="libcublas.so.13 libcublasLt.so.13 libcudart.so.13 libcufft.so.12
           libcurand.so.10 libnvrtc.so.13 libnvJitLink.so.13"
CUDNN="libcudnn.so.9 libcudnn_adv.so.9 libcudnn_cnn.so.9
       libcudnn_engines_precompiled.so.9 libcudnn_engines_runtime_compiled.so.9
       libcudnn_graph.so.9 libcudnn_heuristic.so.9 libcudnn_ops.so.9"

# /var/tmp, not /tmp: an extracted AppDir plus the runtime is a couple of GB and
# /tmp is often a tmpfs, so the default would spend that in RAM.
TMP="$(mktemp -d -p "${TMPDIR:-/var/tmp}")"
trap 'rm -rf "$TMP"' EXIT

if [[ -f "$RUNTIME" ]]; then
  # An archived runtime, as a CI repository variable may give it.
  mkdir -p "$TMP/rt"
  case "$RUNTIME" in
    *.zip) unzip -q "$RUNTIME" -d "$TMP/rt" ;;
    *)     tar xaf "$RUNTIME" -C "$TMP/rt" ;;
  esac
  RUNTIME="$TMP/rt"
fi
if [[ ! -d "$RUNTIME" ]]; then
  echo "error: no such CUDA runtime source: $RUNTIME" >&2
  exit 2
fi

REPACK_TO=""
if [[ -f "$TARGET" ]]; then
  REPACK_TO="$(cd "$(dirname "$TARGET")" && pwd)/$(basename "$TARGET")"
  ( cd "$TMP" && APPIMAGE_EXTRACT_AND_RUN=1 "$REPACK_TO" --appimage-extract >/dev/null )
  chmod -R u+rwX,go+rX "$TMP/squashfs-root"
  APPDIR="$TMP/squashfs-root"
else
  APPDIR="$TARGET"
fi

if [[ ! -d "$APPDIR" ]]; then
  echo "error: no such package: $TARGET" >&2
  exit 2
fi

LIB="$APPDIR/usr/lib"
if [[ ! -d "$LIB" ]]; then
  echo "error: $TARGET does not look like a packaged LivePose (no usr/lib)" >&2
  exit 1
fi
if [[ ! -f "$LIB/libonnxruntime_providers_cuda.so" ]]; then
  echo "error: $TARGET has no libonnxruntime_providers_cuda.so; nothing to complete" >&2
  exit 1
fi

# A missing library here does not fail the package, it fails at the user's first
# inference with a silent CPU fallback, so check before shipping.
missing=()
staged=0
for f in $CUDA_CORE $CUDNN; do
  src="$(find "$RUNTIME" -name "$f" -print -quit 2>/dev/null || true)"
  if [[ -n "$src" ]]; then
    cp -aL "$src" "$LIB/"
    staged=$((staged + 1))
  else
    missing+=("$f")
  fi
done
if ((${#missing[@]})); then
  echo "error: missing from the CUDA runtime at $RUNTIME:" >&2
  printf '  %s\n' "${missing[@]}" >&2
  exit 1
fi
# nvrtc dlopen()s its builtins at run time; ship them when the runtime has them.
find "$RUNTIME" -name 'libnvrtc-builtins.so.*' -exec cp -aL {} "$LIB/" \;
echo "cuda: staged $staged libraries into usr/lib"

if [[ -e "$LIB/libonnxruntime_providers_tensorrt.so" ]]; then
  rm -f "$LIB/libonnxruntime_providers_tensorrt.so"
  echo "removed libonnxruntime_providers_tensorrt.so (needs TensorRT 10, the runtime ships 11)"
fi

# Belt and braces: re-derive the provider's DT_NEEDED and confirm every CUDA one
# now resolves inside the package. Keeps this honest across an onnxruntime bump,
# which is exactly when the list above goes stale.
if command -v readelf >/dev/null 2>&1; then
  unresolved=()
  while read -r dep; do
    case "$dep" in
      libcublas*|libcudnn*|libcufft*|libcudart*|libnvrtc*|libnvJitLink*|libcurand*|libnpp*)
        [[ -e "$LIB/$dep" ]] || unresolved+=("$dep") ;;
    esac
  done < <(readelf -d "$LIB/libonnxruntime_providers_cuda.so" 2>/dev/null \
           | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | sort -u)
  if ((${#unresolved[@]})); then
    echo "error: libonnxruntime_providers_cuda.so still needs: ${unresolved[*]}" >&2
    echo "       the staged CUDA set is out of date for this onnxruntime" >&2
    exit 1
  fi
  echo "cuda: provider DT_NEEDED satisfied"
fi

if [[ -n "$REPACK_TO" ]]; then
  TOOL="${APPIMAGETOOL:-}"
  if [[ -z "$TOOL" ]]; then
    TOOL="$(command -v appimagetool || true)"
  fi
  if [[ -z "$TOOL" ]]; then
    echo "error: appimagetool not found; set \$APPIMAGETOOL" >&2
    exit 1
  fi
  ( cd "$TMP" && APPIMAGE_EXTRACT_AND_RUN=1 ARCH=x86_64 "$TOOL" -n squashfs-root "$REPACK_TO.new" >/dev/null 2>&1 ) || {
    echo "error: appimagetool failed to repack $REPACK_TO" >&2
    exit 1
  }
  chmod +x "$REPACK_TO.new"
  mv -f "$REPACK_TO.new" "$REPACK_TO"
  echo "repacked: $REPACK_TO ($(( $(stat -c %s "$REPACK_TO") / 1048576 )) MB)"
fi
