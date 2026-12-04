#include "ZJLlamaInferenceRuntime.h"
#include "../Vendor/llama.xcframework/ios-arm64/llama.framework/Headers/llama.h"

#include <dlfcn.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <TargetConditionals.h>

#define ZJ_LLAMA_FUNCTIONS(X) \
    X(llama_backend_init) \
    X(llama_backend_free) \
    X(llama_model_default_params) \
    X(llama_context_default_params) \
    X(llama_model_load_from_file) \
    X(llama_model_free) \
    X(llama_init_from_model) \
    X(llama_free) \
    X(llama_model_get_vocab) \
    X(llama_sampler_init_greedy) \
    X(llama_sampler_free) \
    X(llama_get_memory) \
    X(llama_memory_clear) \
    X(llama_tokenize) \
    X(llama_batch_ext_init) \
    X(llama_batch_ext_free) \
    X(llama_batch_ext_clear) \
    X(llama_batch_ext_add_token) \
    X(llama_batch_ext_set_pos) \
    X(llama_batch_ext_set_output_logits) \
    X(llama_process) \
    X(llama_sampler_sample) \
    X(llama_vocab_is_eog) \
    X(llama_token_to_piece)

#define ZJ_DECLARE_FUNCTION(name) __typeof__(&name) name;
struct ZJLlamaFunctions {
    ZJ_LLAMA_FUNCTIONS(ZJ_DECLARE_FUNCTION)
};

struct ZJLlamaInferenceRuntime {
    void * library;
    struct ZJLlamaFunctions api;
    struct llama_model * model;
    struct llama_context * context;
    const struct llama_vocab * vocab;
    struct llama_sampler * sampler;
    bool backend_started;
};

static bool zj_load_llama_functions(struct ZJLlamaInferenceRuntime * runtime) {
#define ZJ_LOAD_FUNCTION(name) \
    runtime->api.name = (__typeof__(runtime->api.name)) dlsym(runtime->library, #name); \
    if (!runtime->api.name) return false;
    ZJ_LLAMA_FUNCTIONS(ZJ_LOAD_FUNCTION)
#undef ZJ_LOAD_FUNCTION
    return true;
}

void zj_llama_inference_runtime_destroy(void * pointer) {
    struct ZJLlamaInferenceRuntime * runtime = pointer;
    if (!runtime) return;
    if (runtime->sampler) runtime->api.llama_sampler_free(runtime->sampler);
    if (runtime->context) runtime->api.llama_free(runtime->context);
    if (runtime->model) runtime->api.llama_model_free(runtime->model);
    if (runtime->backend_started) runtime->api.llama_backend_free();
    if (runtime->library) dlclose(runtime->library);
    free(runtime);
}

void * zj_llama_inference_runtime_create(const char * library_path, const char * model_path, int32_t * status) {
    if (status) *status = 1;
    if (!library_path || !model_path) return NULL;
    struct ZJLlamaInferenceRuntime * runtime = calloc(1, sizeof(*runtime));
    if (!runtime) return NULL;
    runtime->library = dlopen(library_path, RTLD_NOW | RTLD_LOCAL);
    if (!runtime->library || !zj_load_llama_functions(runtime)) {
        zj_llama_inference_runtime_destroy(runtime);
        return NULL;
    }
    runtime->api.llama_backend_init();
    runtime->backend_started = true;
    struct llama_model_params model_params = runtime->api.llama_model_default_params();
    #if TARGET_OS_SIMULATOR
    model_params.n_gpu_layers = 0;
    #else
    model_params.n_gpu_layers = 99;
    #endif
    runtime->model = runtime->api.llama_model_load_from_file(model_path, model_params);
    if (!runtime->model) {
        if (status) *status = 2;
        zj_llama_inference_runtime_destroy(runtime);
        return NULL;
    }
    struct llama_context_params context_params = runtime->api.llama_context_default_params();
    context_params.n_ctx = 2048;
    context_params.n_batch = 2048;
    long cores = sysconf(_SC_NPROCESSORS_ONLN);
    int32_t threads = (int32_t)(cores > 2 ? cores - 2 : 1);
    if (threads > 6) threads = 6;
    context_params.n_threads = threads;
    context_params.n_threads_batch = threads;
    runtime->context = runtime->api.llama_init_from_model(runtime->model, context_params);
    if (!runtime->context) {
        if (status) *status = 3;
        zj_llama_inference_runtime_destroy(runtime);
        return NULL;
    }
    runtime->vocab = runtime->api.llama_model_get_vocab(runtime->model);
    runtime->sampler = runtime->api.llama_sampler_init_greedy();
    if (!runtime->vocab || !runtime->sampler) {
        if (status) *status = 3;
        zj_llama_inference_runtime_destroy(runtime);
        return NULL;
    }
    if (status) *status = 0;
    return runtime;
}

static bool zj_add_token(struct ZJLlamaInferenceRuntime * runtime, struct llama_batch_ext * batch,
                      llama_token token, llama_pos position, bool logits) {
    int32_t index = runtime->api.llama_batch_ext_add_token(batch, 0, token);
    return index >= 0
        && runtime->api.llama_batch_ext_set_pos(batch, index, &position)
        && runtime->api.llama_batch_ext_set_output_logits(batch, index, logits);
}

char * zj_llama_inference_runtime_generate(void * pointer, const char * prompt, int32_t * status) {
    if (status) *status = 5;
    struct ZJLlamaInferenceRuntime * runtime = pointer;
    if (!runtime || !prompt) return NULL;
    struct ZJLlamaFunctions * api = &runtime->api;
    size_t length = strlen(prompt);
    if (length > INT32_MAX - 8) {
        if (status) *status = 4;
        return NULL;
    }
    int32_t capacity = (int32_t)length + 8;
    llama_token * tokens = calloc((size_t)capacity, sizeof(*tokens));
    if (!tokens) return NULL;
    int32_t count = api->llama_tokenize(runtime->vocab, prompt, (int32_t)length,
                                         tokens, capacity, false, true);
    if (count <= 0 || count + 96 >= 2048) {
        if (status) *status = 4;
        free(tokens);
        return NULL;
    }
    api->llama_memory_clear(api->llama_get_memory(runtime->context), true);
    struct llama_batch_ext * batch = api->llama_batch_ext_init(runtime->context);
    if (!batch) { free(tokens); return NULL; }
    bool ok = true;
    for (int32_t index = 0; index < count; index++) {
        if (!zj_add_token(runtime, batch, tokens[index], index, index == count - 1)) {
            ok = false;
            break;
        }
    }
    free(tokens);
    if (ok) ok = api->llama_process(runtime->context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0;

    size_t output_capacity = 1024;
    size_t output_length = 0;
    char * output = ok ? malloc(output_capacity) : NULL;
    if (ok && !output) ok = false;
    for (int32_t position = count, generated = 0; ok && generated < 96; generated++, position++) {
        llama_token token = api->llama_sampler_sample(runtime->sampler, runtime->context, -1);
        if (api->llama_vocab_is_eog(runtime->vocab, token)) break;
        char buffer[256];
        char * piece = buffer;
        int32_t size = api->llama_token_to_piece(runtime->vocab, token, buffer, sizeof(buffer), 0, false);
        if (size < 0) {
            piece = malloc((size_t)-size);
            if (!piece) { ok = false; break; }
            size = api->llama_token_to_piece(runtime->vocab, token, piece, -size, 0, false);
        }
        if (size < 0) ok = false;
        if (ok && output_length + (size_t)size + 1 > output_capacity) {
            size_t new_capacity = (output_length + (size_t)size + 1) * 2;
            char * grown = realloc(output, new_capacity);
            if (!grown) ok = false;
            else { output = grown; output_capacity = new_capacity; }
        }
        if (ok) {
            memcpy(output + output_length, piece, (size_t)size);
            output_length += (size_t)size;
        }
        if (piece != buffer) free(piece);
        if (!ok) break;
        api->llama_batch_ext_clear(batch);
        ok = zj_add_token(runtime, batch, token, position, true)
            && api->llama_process(runtime->context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0;
    }
    api->llama_batch_ext_free(batch);
    if (!ok) { free(output); return NULL; }
    output[output_length] = 0;
    if (status) *status = 0;
    return output;
}

void zj_llama_inference_runtime_free_string(char * string) {
    free(string);
}
