#ifndef CZLIB_H
#define CZLIB_H

#include <stddef.h>

/// zlib (RFC 1950) streams for map tiles (SPEC.md 5.5). Thin wrappers so that
/// Swift does not depend on zlib's types or macros.

/// Compresses `src` with `compress2` at `level`. `*dest_len` is the size of
/// `dest` on input and the stream length on output. Returns a zlib status.
int czlib_compress(unsigned char *dest, size_t *dest_len, const unsigned char *src, size_t src_len, int level);

/// Upper bound of the stream length for `src_len` input bytes.
size_t czlib_compress_bound(size_t src_len);

/// Decompresses one zlib stream. `*dest_len` is the size of `dest` on input and
/// the bytes written on output; `*src_len` is the input length on input and
/// the bytes consumed on output. Returns a zlib status (0 when the stream ended).
int czlib_uncompress(unsigned char *dest, size_t *dest_len, const unsigned char *src, size_t *src_len);

#endif
