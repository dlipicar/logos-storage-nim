# [DECISIONS G934] closed-hooks.sh NM LIBRARY: fails when LIBRARY's dynamic symbol table names any
# OPENSSL_memory_* symbol, defined or not. No name is allowed: the three hooks are closed by
# link/hidden.c on every ELF target, and this keeps that state from regressing in silence.
# NM is an `nm` that reads the target's ELF (`nm -D`, or the NDK's `llvm-nm -D`).
nm=$1
library=$2
dynamic=$("$nm" -D "$library")
hooks=$(grep -E 'OPENSSL_memory_' <<<"$dynamic" || true)
if [ -n "$hooks" ]; then
  echo "closed-hooks: $library names BoringSSL's allocator hooks in its dynamic table:" >&2
  echo "$hooks" >&2
  exit 1
fi
echo "closed-hooks: $library names no OPENSSL_memory_* symbol in its dynamic table"
