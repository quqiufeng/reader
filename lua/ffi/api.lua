-- lua/ffi/api.lua — OpenAI 兼容翻译后端（DeepSeek 等），绑定 reader_api C ABI。
--
-- 异步两段式：submit 立即返回，poll 每帧取结果。UI 线程永不等网络。
--
--   local A = require("ffi/api")
--   A.configure("sk-...", "deepseek-chat")
--   A.submit({ "para one", "para two" }, "Chinese")   -- 0 已提交 / -1 忙 / -2 未配置
--   local out, err = A.poll()                         -- nil = 还在跑
--
-- 段数不符时缺的位置留 nil（宁可少译，不能错位）。

local ffi = require("ffi")

ffi.cdef [[
int         rd_api_configure(const char *url, const char *key, const char *model);
int         rd_api_ready(void);
int         rd_api_submit(const char *srcs_json, const char *target);
int         rd_api_busy(void);
char       *rd_api_poll(void);
const char *rd_api_error(void);
void        rd_api_free(char *p);
]]

local root = os.getenv("READER_ROOT") or "."
local lib, load_err
for _, p in ipairs({
    root .. "/build/libreader_api.so",
    root .. "/lib/libreader_api.so",
    "libreader_api.so",
}) do
    local ok, h = pcall(ffi.load, p)
    if ok then lib = h; break end
    load_err = tostring(h)
end

local cjson = require("cjson")
local M = { lib = lib, load_error = load_err }

-- 端点写死在代码里：用户只填 Key 和模型，不用记 URL，也免手误。
M.ENDPOINT = "https://api.deepseek.com/v1/chat/completions"

-- 兼容旧调用：把任意基址补成完整端点（保留给测试与自检用）
function M.normalize_url(u)
    if type(u) ~= "string" then return "" end
    u = u:gsub("%s+$", ""):gsub("^%s+", "")
    if u == "" then return "" end
    if u:match("/chat/completions$") then return u end
    u = u:gsub("/+$", "")
    if u:match("/v%d+$") then return u .. "/chat/completions" end
    return u .. "/v1/chat/completions"
end

-- configure(key, model)；也接受旧的 (url, key, model)，url 一律忽略（端点固定）
function M.configure(a, b, c)
    if not lib then return false, load_err end
    local key, model
    if c ~= nil then key, model = b, c else key, model = a, b end
    key = (key or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if key == "" then
        lib.rd_api_configure("", "", "")
        return false, "API 未配置"
    end
    lib.rd_api_configure(M.ENDPOINT, key, model or "")
    return true
end

function M.available()
    if not lib then return false end
    return lib.rd_api_ready() == 1
end

function M.error()
    if not lib then return load_err or "libreader_api.so not found" end
    return ffi.string(lib.rd_api_error())
end

-- 返回 0=已提交 / -1=上一个还在跑 / -2=未配置
function M.submit(list, target)
    if not lib then return -2 end
    if type(list) ~= "table" or #list == 0 then return -2 end
    return lib.rd_api_submit(cjson.encode(list), target or "Chinese")
end

function M.busy()
    if not lib then return false end
    return lib.rd_api_busy() == 1
end

-- 返回 out(list)|nil, err
--   out 里 nil 的位置表示该段没译好（调用方跳过）
function M.poll()
    if not lib then return nil, load_err end
    local raw = lib.rd_api_poll()
    if raw == nil then return nil, "poll failed" end
    local s = ffi.string(raw)
    lib.rd_api_free(raw)
    if s == "" then return nil, nil end -- 还在跑
    local ok, res = pcall(cjson.decode, s)
    if not ok or type(res) ~= "table" or type(res.out) ~= "table" then
        return nil, "bad response"
    end
    local err = res.error
    if type(err) == "string" and err == "" then err = nil end
    return res.out, err
end

return M
