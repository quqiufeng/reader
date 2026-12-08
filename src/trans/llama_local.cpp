// src/trans/llama_local.cpp — 进程内 llama.cpp 翻译引擎
//
// 不复用 llama-server / HTTP：直接链 libllama.so，在阅读器进程里加载一份
// 量化模型（默认 Hunyuan-MT-7B-Q4_K_M.gguf），逐段贪心生成译文。
//
// 对外 C ABI（与 lua/ffi/trans.lua 对齐，签名不变）：
//   const char *rd_trans_host(void);
//   const char *rd_trans_error(void);
//   int         rd_trans_ping(void);
//   char       *rd_trans_paras(const char *srcs_json, const char *target, int budget);
//   void        rd_trans_free(char *p);

#include "llama.h"
#include <nlohmann/json.hpp>

#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

using json = nlohmann::json;

// 这一版 llama.cpp 把 batch 辅助函数标了 deprecated，但 ABI 稳定；
// 显式静音，保持仓库「构建无告警」的要求。
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"

namespace {

struct Engine {
    llama_model *model = nullptr;
    llama_context *ctx = nullptr;
    const llama_vocab *vocab = nullptr;
    int n_ctx = 4096;
};

Engine g_eng;
std::mutex g_mu;
bool g_tried = false;
std::string g_err;

std::string EnvStr(const char *key, const char *def) {
    const char *v = std::getenv(key);
    return (v && *v) ? std::string(v) : std::string(def);
}

int EnvInt(const char *key, int def) {
    const char *v = std::getenv(key);
    if (!v || !*v) return def;
    char *end = nullptr;
    long n = std::strtol(v, &end, 10);
    return (end == v) ? def : (int)n;
}

std::string ModelPath() {
    return EnvStr("TRANS_MODEL", "/data/models/Hunyuan-MT-7B-Q4_K_M.gguf");
}

std::string LangName(const std::string &target) {
    std::string t;
    for (char c : target) t += (char)std::tolower((unsigned char)c);
    if (t == "zh" || t == "cn" || t == "chinese" || t == "中文") return "Chinese";
    if (t == "en" || t == "english") return "English";
    if (t == "ja" || t == "japanese") return "Japanese";
    if (t == "ko" || t == "korean") return "Korean";
    if (t == "fr" || t == "french") return "French";
    if (t == "de" || t == "german") return "German";
    return target.empty() ? "Chinese" : target;
}

}  // namespace

namespace {

// 懒加载：第一次真要翻译才载入模型（4.4G，GPU 上几秒），平时零开销。
bool EnsureEngine() {
    if (g_eng.ctx) return true;
    if (g_tried) return false;
    g_tried = true;

    const std::string path = ModelPath();
    FILE *f = std::fopen(path.c_str(), "rb");
    if (!f) {
        g_err = "model not found: " + path;
        return false;
    }
    std::fclose(f);

    llama_backend_init();

    llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = EnvInt("TRANS_GPU_LAYERS", 99);

    g_eng.model = llama_model_load_from_file(path.c_str(), mp);
    if (!g_eng.model) {
        g_err = "model load failed: " + path;
        return false;
    }

    g_eng.n_ctx = EnvInt("TRANS_N_CTX", 4096);
    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = (uint32_t)g_eng.n_ctx;
    cp.n_batch = 512;
    cp.n_threads = EnvInt("TRANS_THREADS", 4);
    cp.n_threads_batch = cp.n_threads;

    g_eng.ctx = llama_init_from_model(g_eng.model, cp);
    if (!g_eng.ctx) {
        g_err = "context init failed";
        llama_model_free(g_eng.model);
        g_eng.model = nullptr;
        return false;
    }

    g_eng.vocab = llama_model_get_vocab(g_eng.model);
    g_err.clear();
    return true;
}

// 把一段原文包成 chat 提示词。模型自带模板优先，缺模板时退回纯文本格式。
std::string BuildPrompt(const std::string &src, const std::string &lang) {
    const std::string sys_name = lang == "Chinese" ? "中文" : lang;
    const std::string system =
        "把下面的段落翻译成" + sys_name + "，只输出译文，不要解释、不要注释、不要原文。";

    const char *tmpl = g_eng.model ? llama_model_chat_template(g_eng.model, nullptr) : nullptr;
    if (tmpl) {
        llama_chat_message msgs[2];
        msgs[0].role = "system";
        msgs[0].content = system.c_str();
        msgs[1].role = "user";
        msgs[1].content = src.c_str();

        // 先按 2 倍字符数估长，不够再放大重来一次。
        int32_t need = llama_chat_apply_template(tmpl, msgs, 2, true, nullptr, 0);
        if (need > 0) {
            std::vector<char> buf((size_t)need + 1);
            int32_t got = llama_chat_apply_template(tmpl, msgs, 2, true, buf.data(), (int32_t)buf.size());
            if (got > 0) return std::string(buf.data(), (size_t)got);
        }
    }
    return system + "\n\n" + src + "\n\n";
}

}  // namespace

namespace {

// 逐段翻译。调用方持有 g_mu。
// 每段开始清 KV、每段独立采样链：段与段不互相污染，同一段译文永远相同。
bool TranslateOne(const std::string &src, const std::string &lang, std::string &out) {
    const std::string prompt = BuildPrompt(src, lang);

    std::vector<llama_token> toks(prompt.size() + 8);
    int32_t n = llama_tokenize(g_eng.vocab, prompt.c_str(), (int32_t)prompt.size(),
                               toks.data(), (int32_t)toks.size(), true, true);
    if (n < 0) {
        toks.resize((size_t)(-n) + 8);
        n = llama_tokenize(g_eng.vocab, prompt.c_str(), (int32_t)prompt.size(),
                           toks.data(), (int32_t)toks.size(), true, true);
    }
    if (n <= 0) {
        g_err = "tokenize failed";
        return false;
    }
    toks.resize((size_t)n);

    const int max_new = EnvInt("TRANS_MAX_NEW", 512);
    if (n + max_new >= g_eng.n_ctx) {
        // 上下文装不下：截断原文重试太危险，直接放弃这段。
        g_err = "prompt too long";
        return false;
    }

    llama_memory_clear(llama_get_memory(g_eng.ctx), true);

    llama_sampler *smpl = llama_sampler_init_greedy();
    if (!smpl) {
        g_err = "sampler init failed";
        return false;
    }

    llama_batch batch = llama_batch_get_one(toks.data(), n);
    if (llama_decode(g_eng.ctx, batch) != 0) {
        g_err = "decode failed (prompt)";
        llama_sampler_free(smpl);
        return false;
    }

    std::string result;
    for (int i = 0; i < max_new; i++) {
        const llama_token id = llama_sampler_sample(smpl, g_eng.ctx, -1);
        if (llama_vocab_is_eog(g_eng.vocab, id)) break;

        char piece[256];
        const int32_t np = llama_token_to_piece(g_eng.vocab, id, piece, (int32_t)sizeof(piece), 0, false);
        if (np > 0) result.append(piece, (size_t)np);

        llama_token next = id;
        llama_batch b1 = llama_batch_get_one(&next, 1);
        if (llama_decode(g_eng.ctx, b1) != 0) break;
        llama_sampler_accept(smpl, id);
    }
    llama_sampler_free(smpl);

    // 去掉首尾空白；模型偶尔会带上提示词残渣，这里只做最小清洗。
    size_t b = result.find_first_not_of(" \t\r\n");
    size_t e = result.find_last_not_of(" \t\r\n");
    if (b == std::string::npos) {
        g_err = "empty translation";
        return false;
    }
    out = result.substr(b, e - b + 1);
    return !out.empty();
}

}  // namespace

extern "C" {

const char *rd_trans_host(void) {
    static std::string path = ModelPath();
    return path.c_str();
}

const char *rd_trans_error(void) {
    return g_err.empty() ? nullptr : g_err.c_str();
}

// 只判断模型文件在不在，不加载模型：让开关双语这一步永远是瞬时的。
int rd_trans_ping(void) {
    const std::string path = ModelPath();
    FILE *f = std::fopen(path.c_str(), "rb");
    if (!f) return 0;
    std::fclose(f);
    return 1;
}

// srcs_json = ["段1","段2",...]，返回 {"out":["译1",...],"error":null}
char *rd_trans_paras(const char *srcs_json, const char *target, int budget) {
    (void)budget;
    json res;
    res["out"] = json::array();

    std::lock_guard<std::mutex> lock(g_mu);

    if (!srcs_json) {
        res["error"] = "no input";
        g_err = "no input";
        std::string s = res.dump();
        char *p = (char *)std::malloc(s.size() + 1);
        std::memcpy(p, s.c_str(), s.size() + 1);
        return p;
    }

    json in = json::parse(srcs_json, nullptr, false);
    if (in.is_discarded() || !in.is_array()) {
        res["error"] = "bad json";
        g_err = "bad json";
        std::string s = res.dump();
        char *p = (char *)std::malloc(s.size() + 1);
        std::memcpy(p, s.c_str(), s.size() + 1);
        return p;
    }

    if (!EnsureEngine()) {
        res["error"] = g_err;
        std::string s = res.dump();
        char *p = (char *)std::malloc(s.size() + 1);
        std::memcpy(p, s.c_str(), s.size() + 1);
        return p;
    }

    const std::string lang = LangName(target ? target : "Chinese");
    int done = 0;
    for (const auto &item : in) {
        if (!item.is_string()) {
            res["out"].push_back(nullptr);
            continue;
        }
        const std::string src = item.get<std::string>();
        size_t b = src.find_first_not_of(" \t\r\n");
        if (b == std::string::npos) {
            res["out"].push_back(nullptr);
            continue;
        }
        std::string tr;
        if (TranslateOne(src, lang, tr)) {
            res["out"].push_back(tr);
            done++;
        } else {
            res["out"].push_back(nullptr);
        }
    }

    res["done"] = done;
    res["error"] = g_err.empty() ? json(nullptr) : json(g_err);

    std::string s = res.dump();
    char *p = (char *)std::malloc(s.size() + 1);
    std::memcpy(p, s.c_str(), s.size() + 1);
    return p;
}

void rd_trans_free(char *p) {
    std::free(p);
}

}  // extern "C"
