#ifndef MP716_WGENC_H
#define MP716_WGENC_H
#include <stddef.h>
/* Decrypt nonce||tag||ciphertext (AES-256-GCM, key=SHA256(secret)). Returns 0 on success. */
int mp716_wgenc_decrypt(const char *secret, const unsigned char *blob, size_t blob_len,
                        unsigned char *out, size_t out_cap, size_t *out_len);
#endif