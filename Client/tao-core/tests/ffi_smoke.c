#include "tao_core.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void release_error(char *error) {
    if (error != NULL) {
        tao_core_string_free(error);
    }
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
    return 0;
}
