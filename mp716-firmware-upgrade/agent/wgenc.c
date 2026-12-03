#include "wgenc.h"
#include <string.h>

#ifdef MP716_HAVE_MBEDTLS
#include <mbedtls/gcm.h>
#include <mbedtls/sha256.h>

int mp716_wgenc_decrypt(const char *secret, const unsigned char *blob, size_t blob_len,
                        unsigned char *out, size_t out_cap, size_t *out_len)
{
    unsigned char key[32], nonce[12], tag[16];
    const unsigned char *ct;
    size_t ct_len;
    mbedtls_gcm_context gcm;
    int rc = -1;

    if (!secret || !blob || !out || !out_len || blob_len <= 28 || !secret[0])
        return -1;
    if (out_cap > 8192)
        return -1;
    ct_len = blob_len - 28;
    if (ct_len > out_cap)
        return -1;
    memcpy(nonce, blob, 12);
    memcpy(tag, blob + 12, 16);
    ct = blob + 28;
    mbedtls_sha256((const unsigned char *)secret, strlen(secret), key, 0);
    mbedtls_gcm_init(&gcm);
    if (mbedtls_gcm_setkey(&gcm, MBEDTLS_CIPHER_ID_AES, key, 256) != 0)
        goto done;
    if (mbedtls_gcm_auth_decrypt(&gcm, ct_len, nonce, sizeof(nonce), NULL, 0, tag, sizeof(tag),
                                 ct, out) != 0)
        goto done;
    *out_len = ct_len;
    rc = 0;
done:
    mbedtls_gcm_free(&gcm);
    return rc;
}

#else

int mp716_wgenc_decrypt(const char *secret, const unsigned char *blob, size_t blob_len,
                        unsigned char *out, size_t out_cap, size_t *out_len)
{
    (void)secret;
    (void)blob;
    (void)blob_len;
    (void)out;
    (void)out_cap;
    (void)out_len;
    return -1;
}

#endif