#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int receive(void *payload, size_t count) {
    return fread(payload, 1, count, stdin) == count;
}

static void reply(const char *payload) {
    const uint32_t length = (uint32_t) strlen(payload);
    fwrite(&length, sizeof(length), 1, stdout);
    fwrite(payload, 1, length, stdout);
    fflush(stdout);
}
