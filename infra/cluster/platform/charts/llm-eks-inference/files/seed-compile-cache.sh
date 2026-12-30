# Link VLLM_CACHE_ROOT to a torch.compile cache shipped in the image, then start
# vLLM in place of this shell. POSIX sh: the container runs it with /bin/sh -c, and
# the chart's arguments to vLLM arrive as "$@". SEED and VLLM_CACHE_ROOT come from
# the env (ADR 0087).
set -eu
if [ -e "$VLLM_CACHE_ROOT/.seeded" ]; then
  # A restart of the container in the same pod: the home volume kept the links.
  echo "seed-compile-cache: already linked"
elif [ -d "$SEED/torch_compile_cache" ]; then
  mkdir -p "$VLLM_CACHE_ROOT"
  # cp -s makes the directories and links every file to the image instead of
  # copying it. vLLM writes new entries into those directories and saves an AOT
  # artifact with os.replace, which swaps a link rather than writing through it.
  cp -R -s "$SEED/." "$VLLM_CACHE_ROOT/"
  : >"$VLLM_CACHE_ROOT/.seeded"
  echo "seed-compile-cache: linked $(find "$VLLM_CACHE_ROOT" -type l | wc -l | tr -d ' ') files from $SEED"
else
  echo "seed-compile-cache: no $SEED/torch_compile_cache, vLLM will compile"
fi
exec vllm serve "$@"
