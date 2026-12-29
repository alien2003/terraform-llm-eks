# Seed VLLM_CACHE_ROOT from a cache shipped in the image. POSIX sh: the init
# container runs it with /bin/sh -c. SEED and VLLM_CACHE_ROOT come from the env.
set -eu
if [ ! -d "$SEED/torch_compile_cache" ]; then
  echo "seed-compile-cache: no $SEED/torch_compile_cache, vLLM will compile"
  exit 0
fi
mkdir -p "$VLLM_CACHE_ROOT"
# -R, not -a: the files keep the pod's own uid either way, and -a would try to set
# timestamps and modes the copy does not need.
cp -R "$SEED/." "$VLLM_CACHE_ROOT/"
echo "seed-compile-cache: copied $(du -sk "$VLLM_CACHE_ROOT/torch_compile_cache" | cut -f1) KiB from $SEED"
