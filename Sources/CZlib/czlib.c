#include "CZlib.h"
#include <zlib.h>

int czlib_compress(unsigned char *dest, size_t *dest_len, const unsigned char *src, size_t src_len, int level) {
    uLongf out = (uLongf)*dest_len;
    int status = compress2(dest, &out, src, (uLong)src_len, level);
    *dest_len = (size_t)out;
    return status;
}

size_t czlib_compress_bound(size_t src_len) {
    return (size_t)compressBound((uLong)src_len);
}

int czlib_uncompress(unsigned char *dest, size_t *dest_len, const unsigned char *src, size_t *src_len) {
    uLongf out = (uLongf)*dest_len;
    uLong in = (uLong)*src_len;
    int status = uncompress2(dest, &out, src, &in);
    *dest_len = (size_t)out;
    *src_len = (size_t)in;
    return status;
}
