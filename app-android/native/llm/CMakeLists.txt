# libllmjni.so = llama.cpp (ARM64 KleidiAI i8mm/dotprod/SME2 + Speculative Decoding) + llm_jni.cpp
cmake_minimum_required(VERSION 3.22)
project(llmjni C CXX ASM)

set(CMAKE_CXX_STANDARD 17)
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
# Enable ARM KleidiAI micro-kernels and runtime Q4_0 -> Q4_0_4_8 / Q4_0_8_8 i8mm weight repacking
# for MediaTek Dimensity (9400/9500 Cortex-X925/X4) and Qualcomm Snapdragon (8 Gen 3 / 8 Elite)
set(GGML_CPU_KLEIDIAI ON CACHE BOOL "" FORCE)
set(GGML_CPU_REPACK ON CACHE BOOL "" FORCE)
set(GGML_CPU_ARM_ARCH "armv8.2-a+dotprod+i8mm+fp16" CACHE STRING "" FORCE)
set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(LLAMA_CURL OFF CACHE BOOL "" FORCE)

add_subdirectory(${LLAMA_SRC} llama.cpp EXCLUDE_FROM_ALL)

add_library(llmjni SHARED llm_jni.cpp)
target_compile_options(llmjni PRIVATE -O3 -ffast-math -funroll-loops)
target_link_libraries(llmjni PRIVATE llama ggml log)
# 16 KB pages (Android 15+ devices), drop unused sections, strip
target_link_options(llmjni PRIVATE -Wl,-z,max-page-size=16384 -Wl,--gc-sections -s)
