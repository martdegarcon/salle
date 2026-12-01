#include <ggml-backend.h>

static void load_backends(const char *executable) {
    char path[4096];
    strlcpy(path, executable, sizeof(path));
    char *separator = strrchr(path, '/');
    if (separator) {
        *separator = '\0';
        strlcat(path, "/../Frameworks", sizeof(path));
        ggml_backend_load_all_from_path(path);
    }
}
