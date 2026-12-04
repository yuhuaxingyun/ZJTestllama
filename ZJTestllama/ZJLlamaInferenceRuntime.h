#ifndef ZJ_LLAMA_INFERENCE_RUNTIME_H
#define ZJ_LLAMA_INFERENCE_RUNTIME_H

#include <stdint.h>

// Status: 0 success, 1 library, 2 model, 3 context, 4 input length, 5 inference.
void * zj_llama_inference_runtime_create(const char * library_path, const char * model_path, int32_t * status);
char * zj_llama_inference_runtime_generate(void * runtime, const char * prompt, int32_t * status);
void zj_llama_inference_runtime_free_string(char * string);
void zj_llama_inference_runtime_destroy(void * runtime);

#endif
