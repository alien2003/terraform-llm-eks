# Prepare VLLM_CACHE_ROOT, then start vLLM in place of this shell. POSIX sh: the
# container runs it with /bin/sh -c, and the chart's arguments to vLLM arrive as
# "$@". VLLM_CACHE_ROOT, and SEED and MODELINFOS when set, come from the env
# (ADR 0087).
set -eu

if [ -n "${MODELINFOS:-}" ]; then
  # vLLM's model registry cache, mounted read-only outside the home volume. It is
  # copied, not mounted, into the cache: a mount point under VLLM_CACHE_ROOT makes
  # the runtime create its parents as root inside the home volume, and vLLM, which
  # runs as another user, can then not write its own cache (window 10). Copies are
  # writable, so a stale file is replaced by vLLM as on any other start.
  mkdir -p "$VLLM_CACHE_ROOT/modelinfos"
  n=0
  for f in "$MODELINFOS"/*.json; do
    [ -e "$f" ] || continue
    cp "$f" "$VLLM_CACHE_ROOT/modelinfos/"
    n=$((n + 1))
  done
  echo "start-vllm: copied $n model info files from $MODELINFOS"
fi

if [ -n "${SEED:-}" ]; then
  if [ -e "$VLLM_CACHE_ROOT/.seeded" ]; then
    # A restart of the container in the same pod: the home volume kept the links.
    echo "start-vllm: compile cache already linked"
  elif [ -d "$SEED/torch_compile_cache" ]; then
    mkdir -p "$VLLM_CACHE_ROOT"
    # cp -s makes the directories and links every file to the image instead of
    # copying it. vLLM writes new entries into those directories and saves an AOT
    # artifact with os.replace, which swaps a link rather than writing through it.
    cp -R -s "$SEED/." "$VLLM_CACHE_ROOT/"
    : >"$VLLM_CACHE_ROOT/.seeded"
    echo "start-vllm: linked $(find "$VLLM_CACHE_ROOT" -type l | wc -l | tr -d ' ') files from $SEED"
  else
    echo "start-vllm: no $SEED/torch_compile_cache, vLLM will compile"
  fi
fi

exec vllm serve "$@"
