#!/bin/sh
# Give a RunPod NVIDIA pod the EGL and GLES libraries Sol ML needs. Pods expose
# the compute libraries only, so this takes the graphics ones from NVIDIA's
# installer for the host's exact driver version. Nothing is installed system-wide
# except glvnd (libegl1, libgles2). Source the printed exports before running Sol.
set -e
V=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1)
G=${SOL_NVGL:-/root/nvgl}
apt-get install -y -qq libegl1 libgles2 >/dev/null 2>&1 ||
  { apt-get update -qq && apt-get install -y -qq libegl1 libgles2; } >/dev/null
curl -sSfL -o /tmp/nv.run "https://download.nvidia.com/XFree86/Linux-x86_64/$V/NVIDIA-Linux-x86_64-$V.run"
sh /tmp/nv.run --extract-only --target /tmp/nv >/dev/null
mkdir -p "$G/vendor"
for lib in EGL_nvidia GLESv2_nvidia nvidia-eglcore nvidia-glcore nvidia-glsi nvidia-tls nvidia-glvkspirv nvidia-gpucomp
do cp "/tmp/nv/lib$lib.so.$V" "$G/"; done
ln -sf "libEGL_nvidia.so.$V" "$G/libEGL_nvidia.so.0"
ln -sf "libGLESv2_nvidia.so.$V" "$G/libGLESv2_nvidia.so.2"
cp /tmp/nv/10_nvidia.json "$G/vendor/"
rm -rf /tmp/nv /tmp/nv.run
echo "export __EGL_VENDOR_LIBRARY_DIRS=$G/vendor"
echo "export LD_LIBRARY_PATH=$G:/usr/lib/x86_64-linux-gnu\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
