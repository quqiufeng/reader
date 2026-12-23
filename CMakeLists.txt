cmake_minimum_required(VERSION 3.20)
project(native_reader C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(MUPDF_ROOT "/opt/mupdf" CACHE PATH "MuPDF root")
set(MUPDF_LIB "${MUPDF_ROOT}/build/shared-release/libmupdf.so" CACHE FILEPATH "MuPDF library")
file(REAL_PATH "${MUPDF_LIB}" MUPDF_REAL)
set(LIBMOBI_ROOT "/opt/libmobi" CACHE PATH "libmobi root")

find_package(PkgConfig REQUIRED)
pkg_check_modules(SDL2 REQUIRED sdl2)
pkg_check_modules(LIBZIP REQUIRED libzip)
pkg_check_modules(LIBXML2 REQUIRED libxml-2.0)

add_library(reader_native SHARED
    src/shim/reader_api.c
    src/shim/mobi_epub.c)
target_include_directories(reader_native PRIVATE
    ${MUPDF_ROOT}/include
    ${LIBMOBI_ROOT}/src
    ${CMAKE_SOURCE_DIR}/third_party/stb
    ${LIBXML2_INCLUDE_DIRS})
target_link_options(reader_native PRIVATE -Wl,--exclude-libs,ALL)
target_link_libraries(reader_native PRIVATE
    ${MUPDF_LIB}
    ${LIBMOBI_ROOT}/src/.libs/libmobi.a
    ${LIBXML2_LIBRARIES}
    ${LIBZIP_LIBRARIES}
    z m dl pthread)
set_target_properties(reader_native PROPERTIES
    LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}
    OUTPUT_NAME reader_native
    INSTALL_RPATH "$ORIGIN"
    BUILD_WITH_INSTALL_RPATH TRUE)

# ---------------------------------------------------------------- OCR (CPU) --
# PP-OCRv4 (DBNet det + CRNN rec) over ONNX Runtime, exposed through the
# src/shim/ocr_api.cpp C ABI and driven from lua/ffi/ocr.lua.
set(READER_OCR "ON" CACHE BOOL "Build the CPU OCR helper (reader_ocr)")
set(READER_OCR_MODEL_DIR "/data/models/ocr" CACHE PATH "Default PP-OCRv4 model directory")
set(ORT_ROOT "" CACHE PATH "ONNX Runtime root (include/ + lib/)")
find_path(ORT_INCLUDE onnxruntime_cxx_api.h
    PATHS "${ORT_ROOT}/include"
          /data/venv/onnxruntime-linux-x64-gpu-1.20.1/include
          /venv/onnxruntime-linux-x64-gpu-1.26.0/include
          /usr/local/include /usr/include)
# 路径列表必须和上面的 find_path 对齐：/usr/local/lib 只有 provider 的软链，
# 真库在 venv 里；漏一处就会缓存到一个悬空软链上（configure 通过、build 找不到规则）。
find_library(ORT_LIB NAMES onnxruntime libonnxruntime.so.1
    PATHS "${ORT_ROOT}/lib"
          /data/venv/onnxruntime-linux-x64-gpu-1.20.1/lib
          /venv/onnxruntime-linux-x64-gpu-1.26.0/lib
          /usr/local/lib /usr/lib/x86_64-linux-gnu)
if(READER_OCR AND ORT_INCLUDE AND ORT_LIB)
    add_library(reader_ocr SHARED src/shim/ocr_api.cpp src/ocr/ocr.cpp)
    target_compile_definitions(reader_ocr PRIVATE
        READER_OCR_MODEL_DIR="${READER_OCR_MODEL_DIR}")
    target_include_directories(reader_ocr PRIVATE ${ORT_INCLUDE} ${CMAKE_SOURCE_DIR}/src/ocr)
    # Vendored stb headers are noisy; keep the project warning-clean.
    set_source_files_properties(src/ocr/ocr.cpp PROPERTIES COMPILE_OPTIONS "-w")
    target_link_libraries(reader_ocr PRIVATE ${ORT_LIB} m)
    # 运行期 RPATH 要带上「ORT_LIB 实际所在目录」：/usr/local/lib 未必有
    # libonnxruntime.so.1（可能只装了 provider 软链），硬编码会 ldd 找不到。
    get_filename_component(ORT_LIB_DIR "${ORT_LIB}" DIRECTORY)
    set_target_properties(reader_ocr PROPERTIES
        LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}
        OUTPUT_NAME reader_ocr
        INSTALL_RPATH "$ORIGIN:${ORT_LIB_DIR}:/usr/local/lib"
        BUILD_WITH_INSTALL_RPATH TRUE)
    message(STATUS "OCR: enabled (CPU) ort=${ORT_LIB} models=${READER_OCR_MODEL_DIR}")
else()
    message(STATUS "OCR: disabled (set ORT_ROOT / ORT_INCLUDE / ORT_LIB to enable)")
endif()

# ------------------------------------------------------------- Translation --
# Hunyuan-MT 进程内翻译：直接链 libllama.so，不走 llama-server / HTTP。
# C ABI rd_trans_* 由 src/trans/llama_local.cpp 提供，lua/ffi/trans.lua 驱动。
set(READER_LLAMA_ROOT "/opt/llama.cpp" CACHE PATH "llama.cpp root (include/llama.h)")
set(READER_LLAMA_LIB  "${READER_LLAMA_ROOT}/build/bin" CACHE PATH "dir with libllama.so")
find_library(LLAMA_LIB NAMES llama PATHS "${READER_LLAMA_LIB}" NO_DEFAULT_PATH)
add_library(reader_trans SHARED src/trans/llama_local.cpp)
target_include_directories(reader_trans PRIVATE
    ${CMAKE_SOURCE_DIR}/src/trans/thirdparty
    ${READER_LLAMA_ROOT}/include
    ${READER_LLAMA_ROOT}/ggml/include)
if(LLAMA_LIB)
    target_link_libraries(reader_trans PRIVATE ${LLAMA_LIB})
    set_target_properties(reader_trans PROPERTIES
        LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}
        OUTPUT_NAME reader_trans
        INSTALL_RPATH "$ORIGIN:${READER_LLAMA_LIB}"
        BUILD_WITH_INSTALL_RPATH TRUE)
    message(STATUS "TRANS: enabled (in-process libllama=${LLAMA_LIB})")
else()
    message(STATUS "TRANS: skipped (libllama.so not found under ${READER_LLAMA_LIB})")
    set_target_properties(reader_trans PROPERTIES
        LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}
        OUTPUT_NAME reader_trans
        INSTALL_RPATH "$ORIGIN"
        BUILD_WITH_INSTALL_RPATH TRUE)
endif()

# OpenAI 兼容 HTTP 后端（DeepSeek 等）：只依赖 libcurl，
# 没有 llama.cpp 的机器也能装双语右栏。C ABI rd_api_*。
find_package(CURL)
find_package(Threads REQUIRED)
if(CURL_FOUND)
    add_library(reader_api SHARED src/trans/api_client.cpp)
    target_include_directories(reader_api PRIVATE ${CMAKE_SOURCE_DIR}/src/trans/thirdparty)
    target_link_libraries(reader_api PRIVATE CURL::libcurl Threads::Threads)
    set_target_properties(reader_api PROPERTIES
        LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}
        OUTPUT_NAME reader_api
        INSTALL_RPATH "$ORIGIN"
        BUILD_WITH_INSTALL_RPATH TRUE)
    message(STATUS "TRANS: online API backend enabled (libcurl=${CURL_LIBRARIES})")
else()
    message(STATUS "TRANS: online API backend skipped (libcurl not found)")
endif()

# ---------------------------------------------------------------- 卡片出图 --
# Markdown / HTML → 长图 PNG / 矢量 PDF：md4c 解析（Lua 侧）+ litehtml 布局 +
# cairo 光栅化（src/card/，搬自 lite 的 src/html/）。C ABI 同名 lite_html_*：
# lite_html_render / lite_html_render_pdf / lite_html_error / lite_html_set_base_dir。
set(READER_CARD "ON" CACHE BOOL "Build the card renderer (reader_card: litehtml + cairo)")
set(LITEHTML_ROOT "/opt/litehtml" CACHE PATH "litehtml root (include/ + build-pic/)")
set(LITEHTML_LIB "${LITEHTML_ROOT}/build-pic/liblitehtml.so" CACHE FILEPATH "liblitehtml.so")
set(LITEHTML_GUMBO_DIR "${LITEHTML_ROOT}/build-pic/src/gumbo" CACHE PATH "libgumbo.so.0 dir")
find_library(CAIRO_LIB cairo)
if(READER_CARD AND EXISTS "${LITEHTML_LIB}" AND CAIRO_LIB)
    add_library(reader_card SHARED
        src/card/render.cpp src/card/prepass.cpp src/card/imgcache.cpp)
    target_include_directories(reader_card PRIVATE ${LITEHTML_ROOT}/include)
    target_link_libraries(reader_card PRIVATE ${LITEHTML_LIB} ${CAIRO_LIB} fontconfig)
    # libgumbo 直接 NEEDED：liblitehtml 自己的 RUNPATH 是绝对路径，目标机没有
    # /opt/litehtml 时会断在 libgumbo 上。--no-as-needed 必需（render.cpp 不直接引用它）。
    if(EXISTS "${LITEHTML_GUMBO_DIR}/libgumbo.so.0")
        target_link_libraries(reader_card PRIVATE
            -Wl,--no-as-needed "${LITEHTML_GUMBO_DIR}/libgumbo.so.0" -Wl,--as-needed)
    endif()
    target_compile_options(reader_card PRIVATE -O2 -Wall)
    set_target_properties(reader_card PROPERTIES
        LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}
        OUTPUT_NAME reader_card
        INSTALL_RPATH "$ORIGIN;${LITEHTML_ROOT}/build-pic;${LITEHTML_GUMBO_DIR}"
        BUILD_RPATH "$ORIGIN;${LITEHTML_ROOT}/build-pic;${LITEHTML_GUMBO_DIR}"
        BUILD_WITH_INSTALL_RPATH TRUE)
    # 随包自解析：liblitehtml.so.0 / libgumbo.so.0 拷进 build/，$ORIGIN 就能找到
    # （目标机没有 /opt/litehtml 也不断链）。
    add_custom_command(TARGET reader_card POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${LITEHTML_ROOT}/build-pic/liblitehtml.so.0.0.0"
            "$<TARGET_FILE_DIR:reader_card>/liblitehtml.so.0"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${LITEHTML_GUMBO_DIR}/libgumbo.so.0"
            "$<TARGET_FILE_DIR:reader_card>/libgumbo.so.0"
        VERBATIM)
    message(STATUS "CARD: reader_card enabled (litehtml=${LITEHTML_LIB})")
else()
    message(STATUS "CARD: reader_card skipped (need ${LITEHTML_LIB} + cairo; markdown 出图为可选能力)")
endif()

add_library(reader_ctl SHARED src/ctl/reader_ctl.c)
set_target_properties(reader_ctl PROPERTIES
    LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}
    OUTPUT_NAME reader_ctl
    INSTALL_RPATH "$ORIGIN"
    BUILD_WITH_INSTALL_RPATH TRUE)

# Vendored LuaJIT: build the bundled static library, no system luajit.
set(LUAJIT_DIR "${CMAKE_SOURCE_DIR}/third_party/luajit")
# LuaJIT 的 Makefile 不支持独立输出目录，src/*.o 是宿主/交叉共用的。
# 交叉编译时用 -DLUAJIT_LIB=<交叉产物>/src/libluajit.a 指向另建的源码树，
# 否则交叉构建会把宿主的 .o 覆盖掉（反过来也一样）。
set(LUAJIT_LIB "${LUAJIT_DIR}/src/libluajit.a" CACHE FILEPATH
    "libluajit.a 路径；默认从内置源码树构建")
if(LUAJIT_LIB STREQUAL "${LUAJIT_DIR}/src/libluajit.a")
    add_custom_command(
        OUTPUT ${LUAJIT_LIB}
        COMMAND ${CMAKE_MAKE_PROGRAM} -C ${LUAJIT_DIR} BUILDMODE=static
        COMMENT "Building bundled LuaJIT (static)"
        VERBATIM)
endif()
add_custom_target(luajit_static DEPENDS ${LUAJIT_LIB})

add_executable(native-reader src/main.c)
target_include_directories(native-reader PRIVATE ${LUAJIT_DIR}/src)
target_link_libraries(native-reader PRIVATE
    ${LUAJIT_LIB}
    ${SDL2_LIBRARIES}
    m dl pthread)
target_link_options(native-reader PRIVATE -rdynamic)
set_target_properties(native-reader PROPERTIES
    INSTALL_RPATH "$ORIGIN/lib:$ORIGIN"
    BUILD_WITH_INSTALL_RPATH TRUE)
add_dependencies(native-reader luajit_static)

add_custom_command(TARGET reader_native POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E create_symlink
        "${MUPDF_REAL}" "$<TARGET_FILE_DIR:reader_native>/libmupdf.so.28.0"
    VERBATIM)
