/* [DECISIONS G934] Closes BoringSSL's three weak allocator hooks in liblogos_storage_module, on
 * every ELF target (Linux desktop, Android). Storage's BoringSSL (nim-boringssl, through
 * nim-libp2p) declares OPENSSL_memory_alloc, OPENSSL_memory_free and OPENSSL_memory_get_size weak
 * on ELF (crypto/mem.cc), so the library would leave them undefined in its dynamic table, where
 * any other library in the process could define them and capture BoringSSL's allocator.
 *
 * This object declares the same three names weak and hidden. The linker merges a symbol's
 * visibility to the most constraining one, so each hook becomes a hidden undefined weak symbol,
 * which a shared library resolves to 0 when it is linked: nothing dynamic, nothing another
 * library can bind. The array only makes the compiler emit the three symbols; nothing here runs.
 *
 * It is linked beside the kit's version script (nix/storage-module.nix, nix/android.nix): the
 * script decides what the library exports, this object three things it imports. No source of
 * storage, nim-libp2p, lsquic or BoringSSL changes (Fable, 2026-12-05, "wrap as it is").
 * Never `--defsym` (ld.bfd turns the null hook into the load address) and never
 * `-z nodynamic-undefined-weak` (it changes every other weak reference). Mach-O has no such hooks.
 */
#include <stddef.h>
extern void *OPENSSL_memory_alloc(size_t) __attribute__((weak, visibility("hidden")));
extern void OPENSSL_memory_free(void *) __attribute__((weak, visibility("hidden")));
extern size_t OPENSSL_memory_get_size(void *) __attribute__((weak, visibility("hidden")));
__attribute__((used)) static void *const lcn_closed_hooks[] = {
    (void *)OPENSSL_memory_alloc, (void *)OPENSSL_memory_free, (void *)OPENSSL_memory_get_size};
