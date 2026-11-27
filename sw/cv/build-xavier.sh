#!/usr/bin/env bash
# Native Xavier build. On a working JetPack 5 image with CUDA 11.4 and cuDNN 8
# development files, run: bash sw/cv/build-xavier.sh
# Also requires CMake >= 3.20 (Ubuntu 20.04's stock version is too old),
# a C++17 compiler, curl, tar, libjpeg-dev, libpng-dev and libv4l-dev.
# No sudo, system installs, device flashing, or changes to the Orin Docker path.
set -euo pipefail

die() { printf '%s\n' "$*" >&2; exit 1; }
[[ $(uname -m) == aarch64 && -r /proc/device-tree/compatible ]] ||
    die 'Run this script on a Jetson Xavier.'
tr '\0' '\n' < /proc/device-tree/compatible | grep -Fx 'nvidia,tegra194' >/dev/null ||
    die 'This build is for Tegra194 (Xavier), not Orin.'
grep -q '^# R35 ' /etc/nv_tegra_release ||
    die 'JetPack 5 / L4T R35 is required. Use the carrier vendor’s supported image.'
for tool in cmake ctest curl tar sha256sum c++; do
    command -v "$tool" >/dev/null || die "Missing tool: $tool"
done
cmake_version=$(cmake --version)
[[ $cmake_version =~ ^cmake[[:space:]]version[[:space:]]([0-9]+)\.([0-9]+) ]] ||
    die 'Unable to identify CMake version.'
(( BASH_REMATCH[1] > 3 || (BASH_REMATCH[1] == 3 && BASH_REMATCH[2] >= 20) )) ||
    die 'CMake 3.20+ is required.'
cuda_home=${CUDA_HOME:-/usr/local/cuda-11.4}
[[ -x "$cuda_home/bin/nvcc" ]] || die "CUDA compiler not found at $cuda_home/bin/nvcc."
nvcc_version=$("$cuda_home/bin/nvcc" --version)
[[ $nvcc_version == *'release 11.4,'* ]] || die 'This build expects CUDA 11.4.'
export PATH="$cuda_home/bin:$PATH"

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
cv_dir=$PWD
work="$cv_dir/build/xavier"
opencv_dir="$work/opencv-install"
jobs=${BUILD_JOBS:-2}
[[ $jobs =~ ^[1-9][0-9]*$ ]] || die 'BUILD_JOBS must be a positive integer.'
mkdir -p "$work"

fetch_source() {
    local project=$1 sha=$2 archive
    archive="$work/$project-4.9.0.tar.gz"
    if ! printf '%s  %s\n' "$sha" "$archive" | sha256sum --status -c; then
        curl -fL --retry 3 --proto '=https' \
            "https://codeload.github.com/opencv/$project/tar.gz/refs/tags/4.9.0" \
            -o "$archive.part"
        printf '%s  %s\n' "$sha" "$archive.part" | sha256sum -c
        mv -f -- "$archive.part" "$archive"
    fi
    tar -xzf "$archive" -C "$work"
}

fetch_source opencv ddf76f9dffd322c7c3cb1f721d0887f62d747b82059342213138dc190f28bc6c
fetch_source opencv_contrib 8952c45a73b75676c522dd574229f563e43c271ae1d5bbbd26f8e2b6bc1a4dae

cmake -S "$work/opencv-4.9.0" -B "$work/opencv-build" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$opencv_dir" \
    -DCMAKE_INSTALL_LIBDIR=lib -DCUDA_TOOLKIT_ROOT_DIR="$cuda_home" \
    -DBUILD_LIST=core,imgproc,imgcodecs,videoio,objdetect,dnn,cudev \
    -DOPENCV_EXTRA_MODULES_PATH="$work/opencv_contrib-4.9.0/modules" \
    -DWITH_CUDA=ON -DWITH_CUBLAS=ON -DWITH_CUDNN=ON -DOPENCV_DNN_CUDA=ON \
    -DCUDA_ARCH_BIN=7.2 -DCUDA_ARCH_PTX= -DWITH_NVCUVID=OFF -DWITH_NVCUVENC=OFF \
    -DWITH_FFMPEG=OFF -DWITH_GSTREAMER=OFF -DWITH_V4L=ON -DWITH_OPENCL=OFF \
    -DBUILD_TESTS=OFF -DBUILD_PERF_TESTS=OFF -DBUILD_EXAMPLES=OFF \
    -DBUILD_opencv_apps=OFF -DBUILD_opencv_python3=OFF -DBUILD_JAVA=OFF
grep -q '^#define HAVE_CUDA' "$work/opencv-build/cvconfig.h" ||
    die 'OpenCV did not detect CUDA.'
grep -q '^#define HAVE_CUDNN' "$work/opencv-build/cvconfig.h" ||
    die 'OpenCV did not detect cuDNN.'
cmake --build "$work/opencv-build" --parallel "$jobs"
cmake --install "$work/opencv-build"

cmake -S "$cv_dir" -B "$work/service" -DCMAKE_BUILD_TYPE=Release \
    -DOpenCV_DIR="$opencv_dir/lib/cmake/opencv4" \
    -DCMAKE_BUILD_RPATH="$opencv_dir/lib" -DBUILD_SERVICE=ON -DBUILD_TESTING=ON
cmake --build "$work/service" --parallel "$jobs"
ctest --test-dir "$work/service" --output-on-failure

cat <<'NEXT'
Build and tracker tests complete. From sw/cv:
  ./build/xavier/service/portal_cv --synthetic       # API smoke test only
  ./build/xavier/service/portal_cv --backend cuda --device /dev/video0
Check /api/v1/state and logs with a real camera and a visible face.
Synthetic input does not validate CUDA or camera throughput.
NEXT
