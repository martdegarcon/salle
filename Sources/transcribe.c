#include "protocol.h"
#include <whisper.h>
#include "backends.h"

static void quiet(enum ggml_log_level level, const char *message, void *user) {
    (void) level; (void) message; (void) user;
}

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    whisper_log_set(quiet, NULL);
    load_backends(argv[0]);
    struct whisper_context *context = whisper_init_from_file_with_params(argv[1], whisper_context_default_params());
    if (!context) { reply("!Не удалось загрузить Whisper"); return 1; }
    reply("ready");
    uint32_t samples;
    while (receive(&samples, sizeof(samples)) && samples > 0 && samples <= 160000) {
        float *audio = malloc(samples * sizeof(float));
        if (!audio || !receive(audio, samples * sizeof(float))) { free(audio); break; }
        struct whisper_full_params params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
        params.language = "ru";
        params.n_threads = 4;
        params.no_context = true;
        params.no_timestamps = true;
        params.suppress_nst = true;
        params.print_progress = false;
        params.print_realtime = false;
        params.print_timestamps = false;
        params.audio_ctx = samples / 320 + 32;
        int status = whisper_full(context, params, audio, (int) samples);
        free(audio);
        if (status) { reply("!Ошибка распознавания речи"); continue; }
        char result[4096] = {0};
        int count = whisper_full_n_segments(context);
        for (int i = 0; i < count; i++) {
            if (whisper_full_get_segment_no_speech_prob(context, i) < 0.75f) {
                strlcat(result, whisper_full_get_segment_text(context, i), sizeof(result));
            }
        }
        reply(result);
    }
    whisper_free(context);
    return 0;
}
