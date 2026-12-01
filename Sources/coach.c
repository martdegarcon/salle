#include "protocol.h"
#include <llama.h>
#include "backends.h"

static void quiet(enum ggml_log_level level, const char *message, void *user) {
    (void) level; (void) message; (void) user;
}

static void answer(struct llama_context *context, const struct llama_model *model, const char *prompt) {
    const struct llama_vocab *vocab = llama_model_get_vocab(model);
    llama_token tokens[3072];
    int count = llama_tokenize(vocab, prompt, (int32_t) strlen(prompt), tokens, 3072, false, true);
    llama_memory_clear(llama_get_memory(context), true);
    if (count <= 0 || count > 3000 || llama_decode(context, llama_batch_get_one(tokens, count))) {
        reply("!Не удалось обработать контекст");
        return;
    }
    struct llama_sampler *sampler = llama_sampler_init_greedy();
    char result[2048] = {0};
    size_t length = 0;
    int lines = 0;
    int has_text = 0;
    for (int i = 0; i < 72; i++) {
        llama_token next = llama_sampler_sample(sampler, context, -1);
        if (llama_vocab_is_eog(vocab, next)) break;
        char piece[256];
        int bytes = llama_token_to_piece(vocab, next, piece, sizeof(piece), 0, false);
        if (bytes < 0 || length + (size_t) bytes >= sizeof(result)) break;
        for (int j = 0; j < bytes; j++) {
            if (piece[j] == '\n') {
                if (has_text) lines++;
                has_text = 0;
                if (lines == 2) break;
            } else if (piece[j] != '\r' && piece[j] != ' ') {
                has_text = 1;
            }
            result[length++] = piece[j];
        }
        if (lines == 2) break;
        if (llama_decode(context, llama_batch_get_one(&next, 1))) break;
    }
    llama_sampler_free(sampler);
    reply(result);
}

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    llama_log_set(quiet, NULL);
    load_backends(argv[0]);
    struct llama_model_params model_params = llama_model_default_params();
    model_params.n_gpu_layers = 99;
    struct llama_model *model = llama_model_load_from_file(argv[1], model_params);
    if (!model) { reply("!Не удалось загрузить Qwen"); return 1; }
    struct llama_context_params params = llama_context_default_params();
    params.n_ctx = 3072;
    params.n_batch = 3072;
    params.n_threads = 4;
    params.n_threads_batch = 4;
    struct llama_context *context = llama_init_from_model(model, params);
    if (!context) { reply("!Не удалось подготовить Qwen"); llama_model_free(model); return 1; }
    reply("ready");
    uint32_t size;
    while (receive(&size, sizeof(size)) && size > 0 && size < 24000) {
        char prompt[24000];
        if (!receive(prompt, size)) break;
        prompt[size] = '\0';
        answer(context, model, prompt);
    }
    llama_free(context);
    llama_model_free(model);
    return 0;
}
