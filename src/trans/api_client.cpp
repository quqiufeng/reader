// src/trans/api_client.cpp — OpenAI 兼容 HTTP 翻译后端（DeepSeek 等）
//
// 为什么单独一个 .so：本机模型要 libllama，装不上 llama.cpp 的机器也能用 API，
// 所以 libreader_api.so 只依赖 libcurl，和 libreader_trans.so 互不牵连。
//
// 为什么异步：HTTP 一次几秒，直接在 UI 线程里等会把阅读器冻住。
// 这里单工作线程 + 单槽任务队列，Lua 侧 submit 立即返回，poll 取结果。
//
// 对外 C ABI（与 lua/ffi/trans.lua 对齐）：
//   int         rd_api_configure(const char *url, const char *key, const char *model);
//   int         rd_api_ready(void);
//   int         rd_api_submit(const char *srcs_json, const char *target);
//   int         rd_api_busy(void);
//   char       *rd_api_poll(void);
//   const char *rd_api_error(void);
//   void        rd_api_free(char *p);

#include <curl/curl.h>
#include <nlohmann/json.hpp>

#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

using json = nlohmann::json;

namespace {

struct Config {
    std::string url, key, model;
    std::mutex mu;
};

Config g_cfg;

std::mutex g_mu;
std::condition_variable g_cv;
bool g_quit = false;
bool g_has_job = false;
bool g_busy = false;
std::string g_srcs;   // 待译段落 JSON 数组
std::string g_target;
std::string g_result; // 完成后的结果（JSON），poll 取走
std::string g_err;
std::thread g_worker;
bool g_started = false;
volatile bool g_abort = false;

// 一次性初始化 curl 全局态
void EnsureCurl() {
    static bool done = false;
    static std::mutex m;
    std::lock_guard<std::mutex> lk(m);
    if (!done) {
        curl_global_init(CURL_GLOBAL_DEFAULT);
        done = true;
    }
}

int ProgressCb(void *, curl_off_t, curl_off_t, curl_off_t, curl_off_t) {
    return g_abort ? 1 : 0; // 1 = 中止传输
}

size_t WriteCb(char *ptr, size_t size, size_t nmemb, void *ud) {
    auto *s = static_cast<std::string *>(ud);
    s->append(ptr, size * nmemb);
    return size * nmemb;
}

// 剥掉模型偶尔加的 ```json 围栏
// 模型偶尔会把我们给的编号一起抄回来（"1. 译文"）。原文段里本来没有编号，
// 右栏就会多出假的 "1."，读起来像正文。只剥开头「数字 + . 、 ) 」」这一种形态。
std::string StripIndex(const std::string &s) {
    size_t i = 0;
    while (i < s.size() && (s[i] == ' ' || s[i] == '\t')) i++;
    size_t d = i;
    while (d < s.size() && s[d] >= '0' && s[d] <= '9') d++;
    if (d == i) return s; // 没有数字开头
    if (d - i > 3) return s; // 太长的数字不像序号，别乱切
    size_t j = d;
    if (j < s.size() && s[j] == '.') {
        j++;
    } else if (j + 2 < s.size() && (unsigned char)s[j] == 0xE3 &&
               (unsigned char)s[j + 1] == 0x80 &&
               (unsigned char)s[j + 2] == 0x81) { // 、
        j += 3;
    } else if (j + 2 < s.size() && (unsigned char)s[j] == 0xEF &&
               (unsigned char)s[j + 1] == 0xBC &&
               (unsigned char)s[j + 2] == 0x89) { // ）
        j += 3;
    } else if (j < s.size() && s[j] == ')') {
        j++;
    } else {
        return s; // 数字后面不是分隔符，按原文保留
    }
    while (j < s.size() && (s[j] == ' ' || s[j] == '\t')) j++;
    std::string rest = s.substr(j);
    if (rest.empty()) return s;
    return rest;
}

std::string StripFences(const std::string &s) {
    std::string t = s;
    size_t b = t.find("```");
    if (b != std::string::npos) {
        size_t e = t.find("```", b + 3);
        size_t nl = t.find('\n', b);
        if (nl != std::string::npos && (e == std::string::npos || nl < e)) {
            t = t.substr(nl + 1, (e == std::string::npos ? t.size() : e) - nl - 1);
        }
    }
    return t;
}

std::string BuildPrompt(const std::vector<std::string> &srcs, const std::string &target) {
    std::string sys =
        "You are a professional literary translator. Translate each numbered paragraph "
        "into " + target + ". Keep paragraph order and count identical. "
        "Preserve proper nouns, book titles and technical terms. "
        "Reply with ONLY a JSON array of strings, one element per input paragraph, "
        "no markdown fence, no commentary.";
    json user = json::array();
    for (size_t i = 0; i < srcs.size(); i++) {
        user.push_back(std::to_string(i + 1) + ". " + srcs[i]);
    }
    json msgs = json::array();
    msgs.push_back({{"role", "system"}, {"content", sys}});
    msgs.push_back({{"role", "user"}, {"content", user.dump()}});
    json body = {{"model", ""}, {"messages", msgs}, {"temperature", 0.2},
                 {"stream", false}};
    return body.dump();
}

// 返回 {"out":[...],"error":""}；任何异常都落到 error，绝不返回半截结果
std::string DoRequest(const std::string &srcs_json, const std::string &target) {
    EnsureCurl();
    json out = {{"out", json::array()}, {"error", ""}};

    std::vector<std::string> srcs;
    try {
        json a = json::parse(srcs_json);
        for (auto &x : a) srcs.push_back(x.get<std::string>());
    } catch (const std::exception &e) {
        out["error"] = std::string("bad input: ") + e.what();
        return out.dump();
    }
    if (srcs.empty()) return out.dump();

    std::string url, key, model;
    {
        std::lock_guard<std::mutex> lk(g_cfg.mu);
        url = g_cfg.url;
        key = g_cfg.key;
        model = g_cfg.model;
    }
    if (url.empty() || key.empty()) {
        out["error"] = "API 未配置";
        return out.dump();
    }

    std::string payload = BuildPrompt(srcs, target);
    if (model.empty()) model = "deepseek-chat";
    try {
        json b = json::parse(payload);
        b["model"] = model;
        payload = b.dump();
    } catch (...) {
    }

    CURL *h = curl_easy_init();
    if (!h) {
        out["error"] = "curl init failed";
        return out.dump();
    }
    std::string resp;
    struct curl_slist *hdrs = nullptr;
    hdrs = curl_slist_append(hdrs, "Content-Type: application/json");
    std::string auth = "Authorization: Bearer " + key;
    hdrs = curl_slist_append(hdrs, auth.c_str());

    char errbuf[CURL_ERROR_SIZE] = {0};
    curl_easy_setopt(h, CURLOPT_URL, url.c_str());
    curl_easy_setopt(h, CURLOPT_HTTPHEADER, hdrs);
    curl_easy_setopt(h, CURLOPT_POSTFIELDS, payload.c_str());
    curl_easy_setopt(h, CURLOPT_POSTFIELDSIZE, (long)payload.size());
    curl_easy_setopt(h, CURLOPT_WRITEFUNCTION, WriteCb);
    curl_easy_setopt(h, CURLOPT_WRITEDATA, &resp);
    curl_easy_setopt(h, CURLOPT_TIMEOUT, 120L);
    curl_easy_setopt(h, CURLOPT_CONNECTTIMEOUT, 10L);
    curl_easy_setopt(h, CURLOPT_ERRORBUFFER, errbuf);
    curl_easy_setopt(h, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(h, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(h, CURLOPT_USERAGENT, "native-reader/1.0");
    curl_easy_setopt(h, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(h, CURLOPT_XFERINFOFUNCTION, ProgressCb);

    CURLcode rc = curl_easy_perform(h);
    long code = 0;
    curl_easy_getinfo(h, CURLINFO_RESPONSE_CODE, &code);
    curl_slist_free_all(hdrs);
    curl_easy_cleanup(h);

    if (rc != CURLE_OK) {
        out["error"] = std::string("网络错误: ") + (errbuf[0] ? errbuf : curl_easy_strerror(rc));
        return out.dump();
    }
    if (code < 200 || code >= 300) {
        std::string snippet = resp.substr(0, 300);
        out["error"] = "HTTP " + std::to_string(code) + ": " + snippet;
        return out.dump();
    }

    std::string content;
    try {
        json r = json::parse(resp);
        content = r["choices"][0]["message"]["content"].get<std::string>();
    } catch (const std::exception &e) {
        out["error"] = std::string("响应格式异常: ") + e.what();
        return out.dump();
    }

    std::string body = StripFences(content);
    // 只取第一个 '[' 到最后一个 ']'，容忍前后夹带文字
    size_t lb = body.find('['), rb = body.rfind(']');
    if (lb == std::string::npos || rb == std::string::npos || rb < lb) {
        out["error"] = "译文不是 JSON 数组";
        return out.dump();
    }
    body = body.substr(lb, rb - lb + 1);

    try {
        json arr = json::parse(body);
        if (!arr.is_array()) {
            out["error"] = "译文不是数组";
            return out.dump();
        }
        // 段数不符时按位置尽力对齐，缺的留空 —— 宁可少译也不能错位
        json res = json::array();
        for (size_t i = 0; i < srcs.size(); i++) {
            if (i < arr.size() && arr[i].is_string()) {
                std::string t = StripIndex(arr[i].get<std::string>());
                if (!t.empty()) res.push_back(t);
                else res.push_back(nullptr);
            } else {
                res.push_back(nullptr);
            }
        }
        if (arr.size() != srcs.size()) {
            out["error"] = "段数不符 " + std::to_string(arr.size()) + "/" +
                           std::to_string(srcs.size());
        }
        out["out"] = res;
    } catch (const std::exception &e) {
        out["error"] = std::string("译文解析失败: ") + e.what();
        return out.dump();
    }
    return out.dump();
}

void Worker() {
    for (;;) {
        std::string srcs, target;
        {
            std::unique_lock<std::mutex> lk(g_mu);
            g_cv.wait(lk, [] { return g_quit || g_has_job; });
            if (g_quit) return;
            srcs = g_srcs;
            target = g_target;
            g_srcs.clear();
            g_has_job = false;
            g_busy = true;
        }
        std::string res = DoRequest(srcs, target);
        {
            std::lock_guard<std::mutex> lk(g_mu);
            g_result = std::move(res);
            g_busy = false;
        }
    }
}

void EnsureWorker() {
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_started) return;
    g_worker = std::thread(Worker);
    g_started = true;
}

// 进程退出：中断在飞的请求再 join，避免带线程析构导致 segfault。
// （dlclose/exit 时跑，线程最多多活一次 curl 返回的时间）
struct Shutdown {
    ~Shutdown() {
        g_abort = true;
        {
            std::lock_guard<std::mutex> lk(g_mu);
            g_quit = true;
            g_has_job = false;
        }
        g_cv.notify_all();
        if (g_worker.joinable()) g_worker.join();
    }
};
Shutdown g_shutdown;

} // namespace

extern "C" {

int rd_api_configure(const char *url, const char *key, const char *model) {
    std::lock_guard<std::mutex> lk(g_cfg.mu);
    g_cfg.url = url ? url : "";
    g_cfg.key = key ? key : "";
    g_cfg.model = model ? model : "";
    EnsureWorker();
    return 1;
}

int rd_api_ready(void) {
    std::lock_guard<std::mutex> lk(g_cfg.mu);
    return (!g_cfg.url.empty() && !g_cfg.key.empty()) ? 1 : 0;
}

int rd_api_submit(const char *srcs_json, const char *target) {
    if (!srcs_json || !*srcs_json) return -2;
    if (!rd_api_ready()) return -2;
    EnsureWorker();
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_has_job || g_busy) return -1; // 忙
    g_abort = false;
    g_srcs = srcs_json;
    g_target = (target && *target) ? target : "Chinese";
    g_has_job = true;
    g_cv.notify_one();
    return 0;
}

int rd_api_busy(void) {
    std::lock_guard<std::mutex> lk(g_mu);
    return (g_has_job || g_busy) ? 1 : 0;
}

// 返回 malloc 的字符串：空串 = 还没结果；否则 {"out":[...],"error":""}
char *rd_api_poll(void) {
    std::string r;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (!g_result.empty()) r.swap(g_result);
    }
    char *p = static_cast<char *>(std::malloc(r.size() + 1));
    if (!p) return nullptr;
    if (!r.empty()) std::memcpy(p, r.c_str(), r.size());
    p[r.size()] = '\0';
    return p;
}

const char *rd_api_error(void);
//   void        rd_api_free(char *p);

const char *rd_api_error(void) {
    std::lock_guard<std::mutex> lk(g_cfg.mu);
    if (g_cfg.url.empty()) return "未配置 API 地址";
    if (g_cfg.key.empty()) return "未配置 API Key";
    return "";
}

void rd_api_free(char *p) { std::free(p); }

} // extern "C"
