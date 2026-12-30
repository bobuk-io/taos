#include "tao_core.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void release_error(char *error) {
    if (error != NULL) {
        tao_core_string_free(error);
    }
}

/* A text drawn as a Baukode and read back. */
static int baukode_round_trip(void) {
    const char *input = "{\"text\":\"https://example.org\",\"aspect\":1.6}";
    uint8_t *pixels = NULL;
    size_t length = 0;
    int32_t width = 0;
    int32_t height = 0;
    char *output = NULL;
    char *error = NULL;
    if (tao_baukode_raster(input, 400, 1, &pixels, &length, &width, &height, &error) != 0) {
        fprintf(stderr, "drawing failed: %s\n", error == NULL ? "unknown" : error);
        release_error(error);
        return 1;
    }
    int32_t status = tao_baukode_read_json(pixels, length, width, height, width * 4, 1, 0, &output, &error);
    tao_core_bytes_free(pixels, length);
    release_error(error);
    int found = status == 0 && output != NULL && strstr(output, "https://example.org") != NULL;
    if (output != NULL) {
        tao_core_string_free(output);
    }
    return found ? 0 : 1;
}

int main(void) {
    TaoIdentityHandle *identity = NULL;
    char *error = NULL;
    char *public_json = NULL;
    char *raw_json = NULL;
    TaoIdentityHandle *restored = NULL;

    if (tao_core_abi_version() != 1) {
        return 1;
    }
    if (tao_identity_generate(&identity, &error) != 0) {
        fprintf(stderr, "identity creation failed: %s\n", error == NULL ? "unknown" : error);
        release_error(error);
        return 2;
    }
    if (tao_identity_public_json(identity, &public_json, &error) != 0) {
        fprintf(stderr, "public identity failed: %s\n", error == NULL ? "unknown" : error);
        release_error(error);
        tao_identity_destroy(identity);
        return 3;
    }
    if (strstr(public_json, "account_id") == NULL || strstr(public_json, "private_key") != NULL) {
        tao_core_string_free(public_json);
        tao_identity_destroy(identity);
        return 4;
    }
    tao_core_string_free(public_json);

    if (tao_identity_export_raw_json(identity, &raw_json, &error) != 0) {
        fprintf(stderr, "key export failed: %s\n", error == NULL ? "unknown" : error);
        release_error(error);
        tao_identity_destroy(identity);
        return 5;
    }
    if (tao_identity_import_raw(raw_json, &restored, &error) != 0) {
        fprintf(stderr, "key import failed: %s\n", error == NULL ? "unknown" : error);
        release_error(error);
        tao_core_string_free(raw_json);
        tao_identity_destroy(identity);
        return 6;
    }
    tao_core_string_free(raw_json);
    tao_identity_destroy(restored);
    tao_identity_destroy(identity);
    if (baukode_round_trip() != 0) {
        return 7;
    }
    return 0;
}
