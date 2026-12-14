#include <mupdf/fitz.h>
#include <mupdf/ucdn.h>

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <dirent.h>
#include <unistd.h>
#include <limits.h>
#include <time.h>
#include <strings.h>

#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

typedef struct rd_doc {
    fz_context *ctx;
    fz_document *doc;
    char accel_path[PATH_MAX];  /* EPUB/MOBI 布局加速缓存（页数），空表示不用 */
    int reflowable;
} rd_doc;

int reader_mobi_to_epub(const char *src, const char *out);
static int mobi_to_epub(const char *src, char *out, size_t outsz);
static void books_cache_trim(const char *cache_root, const char *keep);

static fz_context *font_cache_ctx = NULL;
static fz_font *font_cache_regular = NULL;
static fz_font *font_cache_bold = NULL;

static void clear_font_cache(fz_context *ctx)
{
    if (font_cache_ctx != ctx) return;
    if (font_cache_regular) fz_drop_font(ctx, font_cache_regular);
    if (font_cache_bold) fz_drop_font(ctx, font_cache_bold);
    font_cache_regular = font_cache_bold = NULL;
    font_cache_ctx = NULL;
}

static fz_font *tsanger_font(fz_context *ctx, int bold)
{
    if (font_cache_ctx != ctx) {
        if (font_cache_ctx) {
            if (font_cache_regular)
                fz_drop_font(font_cache_ctx, font_cache_regular);
            if (font_cache_bold)
                fz_drop_font(font_cache_ctx, font_cache_bold);
        }
        font_cache_regular = font_cache_bold = NULL;
        font_cache_ctx = ctx;
    }

    fz_font **slot = bold ? &font_cache_bold : &font_cache_regular;
    if (*slot) return fz_keep_font(ctx, *slot);

    const char *env = bold ? getenv("READER_FONT_BOLD") : getenv("READER_FONT");
    const char *path = env && env[0] ? env :
        (bold ? "assets/fonts/TsangerJinKai02-W05.ttf"
              : "assets/fonts/TsangerJinKai02-W04.ttf");
    fz_font *font = NULL;
    fz_try(ctx) {
        font = fz_new_font_from_file(ctx, "TsangerJinKai02", path, 0, 0);
    }
    fz_catch(ctx) {
        font = NULL;
    }
    if (font) *slot = fz_keep_font(ctx, font);
    return font;
}

static fz_font *rd_load_system_font(fz_context *ctx, const char *name,
                                    int bold, int italic, int needs_exact_metrics)
{
    (void)italic;
    (void)needs_exact_metrics;
    if (name && (strstr(name, "Symbol") || strstr(name, "Math") ||
                 strstr(name, "Emoji") || strstr(name, "Dingbat") ||
                 strstr(name, "Wingding")))
        return NULL;
    return tsanger_font(ctx, bold);
}

static fz_font *rd_load_cjk_font(fz_context *ctx, const char *name,
                                 int ordering, int serif)
{
    (void)name;
    (void)ordering;
    (void)serif;
    return tsanger_font(ctx, 0);
}

static fz_font *rd_load_fallback_font(fz_context *ctx, int script, int language,
                                      int serif, int bold, int italic)
{
    (void)language;
    (void)serif;
    (void)italic;
    if (script == UCDN_SCRIPT_HAN || script == UCDN_SCRIPT_HIRAGANA ||
        script == UCDN_SCRIPT_KATAKANA || script == UCDN_SCRIPT_HANGUL ||
        script == UCDN_SCRIPT_BOPOMOFO)
        return tsanger_font(ctx, bold);
    return NULL;
}

static int has_ext(const char *path, const char *ext)
{
    size_t n = strlen(path), m = strlen(ext);
    if (n < m) return 0;
    for (size_t i = 0; i < m; i++) {
        char a = path[n - m + i];
        char b = ext[i];
        if (a >= 'A' && a <= 'Z') a = (char)(a - 'A' + 'a');
        if (b >= 'A' && b <= 'Z') b = (char)(b - 'A' + 'a');
        if (a != b) return 0;
    }
    return 1;
}

int rd_detect_format(const char *path)
{
    if (!path) return 0;
    if (has_ext(path, ".pdf")) return 1;
    if (has_ext(path, ".epub")) return 2;
    if (has_ext(path, ".mobi")) return 3;
    if (has_ext(path, ".azw3")) return 4;
    if (has_ext(path, ".txt")) return 5;
    if (has_ext(path, ".chm")) return 6;
    if (has_ext(path, ".cbz") || has_ext(path, ".cbr")) return 7;

    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    unsigned char head[68];
    size_t n = fread(head, 1, sizeof(head), f);
    fclose(f);

    if (n >= 4 && memcmp(head, "%PDF", 4) == 0) return 1;
    if (n >= 2 && head[0] == 'P' && head[1] == 'K') return 2;
    if (n >= 68 && memcmp(head + 60, "BOOKMOBI", 8) == 0) return 3;
    if (n >= 4 && memcmp(head, "ITSF", 4) == 0) return 6;
    return 0;
}

static void path_basename_noext(const char *path, char *out, size_t outsz)
{
    const char *base = strrchr(path, '/');
    base = base ? base + 1 : path;
    const char *dot = strrchr(base, '.');
    size_t n = dot ? (size_t)(dot - base) : strlen(base);
    if (n >= outsz) n = outsz - 1;
    memcpy(out, base, n);
    out[n] = 0;
}

/* 递归建目录（等价 mkdir -p）；父目录缺失时逐级创建。 */
static int ensure_dir(const char *path)
{
    struct stat st;
    if (!path || !path[0]) return -1;
    if (stat(path, &st) == 0) return S_ISDIR(st.st_mode) ? 0 : -1;
    char buf[PATH_MAX];
    if (snprintf(buf, sizeof(buf), "%s", path) >= (int)sizeof(buf)) return -1;
    for (char *p = buf + 1; *p; p++) {
        if (*p != '/') continue;
        *p = 0;
        if (mkdir(buf, 0700) != 0 && errno != EEXIST) {
            struct stat mid;
            if (stat(buf, &mid) != 0 || !S_ISDIR(mid.st_mode)) { *p = '/'; return -1; }
        }
        *p = '/';
    }
    if (mkdir(buf, 0700) != 0 && errno != EEXIST) return -1;
    if (stat(buf, &st) != 0 || !S_ISDIR(st.st_mode)) return -1;
    return 0;
}

typedef struct cache_entry {
    char *path;
    time_t used;
    long size;
} cache_entry;

static void cache_touch(const char *path)
{
    struct stat st;
    if (stat(path, &st) != 0) return;
    struct timeval tv[2];
    tv[0].tv_sec = time(NULL);
    tv[0].tv_usec = 0;
    tv[1].tv_sec = st.st_mtime;
    tv[1].tv_usec = 0;
    utimes(path, tv);
}

static long cache_max_bytes(void)
{
    const char *env = getenv("READER_CACHE_MAX_MB");
    long mb = env && env[0] ? atol(env) : 4096;
    if (mb < 64) mb = 64;
    return mb * 1024L * 1024L;
}

static int cache_entry_oldest(const void *a, const void *b)
{
    const cache_entry *x = (const cache_entry *)a;
    const cache_entry *y = (const cache_entry *)b;
    if (x->used != y->used) return x->used < y->used ? -1 : 1;
    return 0;
}

static void cache_trim(const char *dir, long max_bytes)
{
    DIR *d = opendir(dir);
    if (!d) return;
    cache_entry *arr = NULL;
    size_t n = 0, cap = 0;
    long total = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.') continue;
        size_t len = strlen(de->d_name);
        if (len < 6 || strcasecmp(de->d_name + len - 5, ".epub") != 0) continue;
        char path[PATH_MAX];
        snprintf(path, sizeof(path), "%s/%s", dir, de->d_name);
        struct stat st;
        if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        if (n == cap) {
            size_t ncap = cap ? cap * 2 : 64;
            cache_entry *tmp = (cache_entry *)realloc(arr, ncap * sizeof(*arr));
            if (!tmp) break;
            arr = tmp;
            cap = ncap;
        }
        arr[n].path = strdup(path);
        if (!arr[n].path) break;
        arr[n].used = st.st_atime > st.st_mtime ? st.st_atime : st.st_mtime;
        arr[n].size = (long)st.st_size;
        total += (long)st.st_size;
        n++;
    }
    closedir(d);
    if (n > 0 && total > max_bytes) {
        qsort(arr, n, sizeof(*arr), cache_entry_oldest);
        for (size_t i = 0; i < n && total > max_bytes; i++) {
            if (unlink(arr[i].path) == 0) total -= arr[i].size;
        }
    }
    for (size_t i = 0; i < n; i++) free(arr[i].path);
    free(arr);
}

static int safe_entry_name(const char *name)
{
    if (!name || !name[0]) return 0;
    if (name[0] == '/') return 0;
    if (strstr(name, "..")) return 0;
    if (strchr(name, '\\')) return 0;
    return 1;
}

int rd_extract_book(const char *path, const char *out_dir)
{
    if (!path || !out_dir) return -1;
    fz_context *ctx = fz_new_context(NULL, NULL, FZ_STORE_DEFAULT);
    if (!ctx) return -2;
    fz_register_document_handlers(ctx);
    char epub_path[PATH_MAX];
    const char *src = path;
    int fmt = rd_detect_format(path);
    if (fmt == 3 || fmt == 4) {
        if (mobi_to_epub(path, epub_path, sizeof(epub_path)) != 0) {
            fz_drop_context(ctx);
            return -3;
        }
        src = epub_path;
    } else if (fmt != 2) {
        fz_drop_context(ctx);
        return -4;
    }
    if (ensure_dir(out_dir) != 0) {
        fz_drop_context(ctx);
        return -5;
    }

    int count = 0;
    fz_archive *arch = NULL;
    fz_buffer *buf = NULL;
    fz_try(ctx) {
        arch = fz_open_archive(ctx, src);
        int n = fz_count_archive_entries(ctx, arch);
        for (int i = 0; i < n; i++) {
            const char *name = fz_list_archive_entry(ctx, arch, i);
            if (!safe_entry_name(name)) continue;
            size_t nlen = strlen(name);
            if (nlen && name[nlen - 1] == '/') continue;
            char dst[PATH_MAX];
            if (snprintf(dst, sizeof(dst), "%s/%s", out_dir, name)
                >= (int)sizeof(dst)) continue;
            for (char *p = dst + strlen(out_dir) + 1; *p; p++) {
                if (*p != '/') continue;
                *p = 0;
                ensure_dir(dst);
                *p = '/';
            }
            fz_drop_buffer(ctx, buf);
            buf = NULL;
            buf = fz_read_archive_entry(ctx, arch, name);
            unsigned char *data = NULL;
            size_t blen = fz_buffer_storage(ctx, buf, &data);
            FILE *f = fopen(dst, "wb");
            if (!f) continue;
            size_t w = fwrite(data, 1, blen, f);
            fclose(f);
            if (w == blen) count++;
        }
    }
    fz_catch(ctx) {
        count = -6;
    }
    fz_drop_buffer(ctx, buf);
    fz_drop_archive(ctx, arch);
    fz_drop_context(ctx);
    if (count > 0) {
        char parent[PATH_MAX];
        snprintf(parent, sizeof(parent), "%s", out_dir);
        char *slash = strrchr(parent, '/');
        if (slash) {
            *slash = 0;
            books_cache_trim(parent, out_dir);
        }
    }
    return count;
}

static long tree_size(const char *path)
{
    struct stat st;
    if (lstat(path, &st) != 0) return 0;
    if (!S_ISDIR(st.st_mode)) return (long)st.st_size;
    DIR *d = opendir(path);
    if (!d) return 0;
    long total = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.' &&
            (de->d_name[1] == 0 || (de->d_name[1] == '.' && de->d_name[2] == 0)))
            continue;
        char p[PATH_MAX];
        if (snprintf(p, sizeof(p), "%s/%s", path, de->d_name) >= (int)sizeof(p))
            continue;
        total += tree_size(p);
    }
    closedir(d);
    return total;
}

static int tree_remove(const char *path)
{
    struct stat st;
    if (lstat(path, &st) != 0) return -1;
    if (!S_ISDIR(st.st_mode)) return unlink(path);
    DIR *d = opendir(path);
    if (!d) return -1;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.' &&
            (de->d_name[1] == 0 || (de->d_name[1] == '.' && de->d_name[2] == 0)))
            continue;
        char p[PATH_MAX];
        if (snprintf(p, sizeof(p), "%s/%s", path, de->d_name) >= (int)sizeof(p))
            continue;
        tree_remove(p);
    }
    closedir(d);
    return rmdir(path);
}

typedef struct bookcache_entry {
    char *path;
    time_t used;
    long size;
} bookcache_entry;

static int bookcache_oldest(const void *a, const void *b)
{
    const bookcache_entry *x = (const bookcache_entry *)a;
    const bookcache_entry *y = (const bookcache_entry *)b;
    if (x->used != y->used) return x->used < y->used ? -1 : 1;
    return 0;
}

static void books_cache_trim(const char *cache_root, const char *keep)
{
    long max_bytes = cache_max_bytes();
    DIR *d = opendir(cache_root);
    if (!d) return;
    bookcache_entry *arr = NULL;
    size_t n = 0, cap = 0;
    long total = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strncmp(de->d_name, "book_", 5) != 0) continue;
        char path[PATH_MAX];
        if (snprintf(path, sizeof(path), "%s/%s", cache_root, de->d_name)
            >= (int)sizeof(path)) continue;
        struct stat st;
        if (stat(path, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        if (n == cap) {
            size_t ncap = cap ? cap * 2 : 16;
            bookcache_entry *tmp = (bookcache_entry *)realloc(arr, ncap * sizeof(*arr));
            if (!tmp) break;
            arr = tmp;
            cap = ncap;
        }
        arr[n].path = strdup(path);
        if (!arr[n].path) break;
        arr[n].used = st.st_mtime;
        arr[n].size = tree_size(path);
        total += arr[n].size;
        n++;
    }
    closedir(d);
    if (n > 0 && total > max_bytes) {
        qsort(arr, n, sizeof(*arr), bookcache_oldest);
        for (size_t i = 0; i < n && total > max_bytes; i++) {
            if (keep && strcmp(arr[i].path, keep) == 0) continue;
            if (tree_remove(arr[i].path) == 0) total -= arr[i].size;
        }
    }
    for (size_t i = 0; i < n; i++) free(arr[i].path);
    free(arr);
}

int rd_touch_path(const char *path)
{
    if (!path) return -1;
    struct timeval tv[2];
    tv[0].tv_sec = time(NULL);
    tv[0].tv_usec = 0;
    tv[1].tv_sec = tv[0].tv_sec;
    tv[1].tv_usec = 0;
    return utimes(path, tv);
}

static const char *epub_cache_dir(void)
{
    static const char *chosen = NULL;
    if (chosen) return chosen;
    const char *dirs[] = {
        "/dev/shm/native-reader-cache",
        "/tmp/native-reader-cache",
    };
    for (size_t i = 0; i < sizeof(dirs) / sizeof(dirs[0]); i++) {
        if (ensure_dir(dirs[i]) == 0) {
            chosen = dirs[i];
            return chosen;
        }
    }
    return NULL;
}

/* 对 Lua 暴露当前解包缓存根目录（重排格式的 accel 缓存也放在这下面）。 */
const char *rd_cache_dir(void)
{
    return epub_cache_dir();
}

/* 递归建目录，成功返回 0。 */
int rd_mkdir_p(const char *path)
{
    if (!path || !path[0]) return -1;
    return ensure_dir(path);
}

static unsigned int cache_hash(const char *s)
{
    unsigned int h = 5381;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++)
        h = h * 33u + *p;
    return h;
}

/* 删除某本书的解包缓存；返回 1=已删除，0=不存在，<0=错误。 */
int rd_cache_remove_book(const char *book_path)
{
    if (!book_path || !book_path[0]) return -1;
    const char *cache = epub_cache_dir();
    if (!cache) return -2;
    char dir[PATH_MAX];
    if (snprintf(dir, sizeof(dir), "%s/book_%08x", cache, cache_hash(book_path))
        >= (int)sizeof(dir)) return -3;
    struct stat st;
    int removed = 0;
    if (stat(dir, &st) == 0 && S_ISDIR(st.st_mode)) {
        if (tree_remove(dir) != 0) return -4;
        removed = 1;
    }
    const char *dot = strrchr(book_path, '.');
    int src_is_epub = dot && strcasecmp(dot, ".epub") == 0;
    if (!src_is_epub) {
        char name[512];
        path_basename_noext(book_path, name, sizeof(name));
        char epub[PATH_MAX];
        if (name[0] && snprintf(epub, sizeof(epub), "%s/%s.epub", cache, name)
            < (int)sizeof(epub)) {
            if (unlink(epub) == 0) removed = 1;
        }
    }
    return removed;
}

/* 清空所有解包缓存（book_* 目录与转换出的 epub）；返回删除条目数。 */
int rd_cache_clear(void)
{
    const char *cache = epub_cache_dir();
    if (!cache) return -2;
    DIR *d = opendir(cache);
    if (!d) return -3;
    int removed = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.') continue;
        int is_book = strncmp(de->d_name, "book_", 5) == 0;
        size_t len = strlen(de->d_name);
        int is_epub = len >= 5 && strcasecmp(de->d_name + len - 5, ".epub") == 0;
        if (!is_book && !is_epub) continue;
        char path[PATH_MAX];
        if (snprintf(path, sizeof(path), "%s/%s", cache, de->d_name)
            >= (int)sizeof(path)) continue;
        if (tree_remove(path) == 0) removed++;
    }
    closedir(d);
    return removed;
}

static int mobi_to_epub(const char *src, char *out, size_t outsz)
{
    const char *cache = epub_cache_dir();
    if (!cache) return -1;

    char name[512];
    path_basename_noext(src, name, sizeof(name));
    snprintf(out, outsz, "%s/%s.epub", cache, name);

    struct stat ss, es;
    if (stat(out, &es) == 0 && stat(src, &ss) == 0 &&
        es.st_mtime >= ss.st_mtime && es.st_size > 0) {
        return 0;
    }

    int rc = reader_mobi_to_epub(src, out);
    if (rc != 0) return -2;

    if (stat(out, &es) != 0 || es.st_size == 0) return -3;
    return 0;
}


static void build_user_css(char *css, size_t n, float em, float lf, float margin)
{
    if (em < 4) em = 22;
    if (lf < 1) lf = 1.6;
    if (margin < 0) margin = 0;
    snprintf(css, n,
        "body{margin:0;padding:0 %.0fpx;font-size:%.0fpt !important;font-style:normal !important;}"
        "p{font-size:%.0fpt !important;font-style:normal !important;margin:0 0 0.8em 0;line-height:%.2f !important;text-align:justify;}"
        "i,em{font-style:normal !important;}"
        "*{font-family:sans-serif !important;font-style:normal !important;}"
        "p,div,section,li,blockquote,td{font-size:%.0fpt !important;line-height:%.2f !important;}"
        /* 代码块：字号略小于正文，行高与正文一致，避免高亮行被裁 */
        "pre,pre *,code,code *{font-size:%.0fpt !important;line-height:%.2f !important;"
        "text-align:left !important;}"
        "div,section{width:auto!important;max-width:100%%!important;}"
        "img{max-width:100%%!important;height:auto!important;}"
        "table{max-width:100%%!important;}"
        "a{color:#1B365D;text-decoration:none;}"
        "pre{white-space:pre-wrap;}"
        "code{white-space:normal;}"
        "pre code{white-space:pre-wrap;}",
        margin, em, em, lf, em, lf, em * 0.9f, lf);
}

static void *rd_open_impl(const char *path, const char *accel_path, int *err,
                          float em, float lf, float margin, float w, float hgt)
{
    if (err) *err = 0;
    if (!path) {
        if (err) *err = -1;
        return NULL;
    }

    rd_doc *h = (rd_doc *)calloc(1, sizeof(rd_doc));
    if (!h) {
        if (err) *err = -2;
        return NULL;
    }

    h->ctx = fz_new_context(NULL, NULL, FZ_STORE_UNLIMITED);
    if (!h->ctx) {
        free(h);
        if (err) *err = -3;
        return NULL;
    }
    fz_install_load_system_font_funcs(h->ctx, rd_load_system_font,
                                      rd_load_cjk_font, rd_load_fallback_font);
    fz_register_document_handlers(h->ctx);
    if (em > 0) {
        char css[1024];
        build_user_css(css, sizeof(css), em, lf, margin);
        fz_set_user_css(h->ctx, css);
    } else {
        fz_set_user_css(h->ctx,
            "body{margin:0;padding:0;font-style:normal !important;}"
            "p{margin:0 0 0.8em 0;line-height:1.6;text-align:justify;font-style:normal !important;}"
            "i,em{font-style:normal !important;}"
            "div,section{width:auto!important;max-width:100%!important;}"
            "img{max-width:100%!important;height:auto!important;}"
            "table{max-width:100%!important;}"
            "a{color:#1B365D;text-decoration:none;}"
            "*{font-family:sans-serif !important;font-style:normal !important;}"
            "pre{white-space:pre-wrap;}"
            "code{white-space:normal;}"
            "pre code{white-space:pre-wrap;}");
    }

    char epub_path[PATH_MAX];
    const char *open_path = path;
    int fmt = rd_detect_format(path);
    if (fmt == 3 || fmt == 4) {
        if (mobi_to_epub(path, epub_path, sizeof(epub_path)) != 0) {
            if (err) *err = -5;
            fz_drop_context(h->ctx);
            free(h);
            return NULL;
        }
        open_path = epub_path;
    }

    if (accel_path && accel_path[0]) {
        snprintf(h->accel_path, sizeof(h->accel_path), "%s", accel_path);
    }

    fz_try(h->ctx) {
        if (h->accel_path[0]
            && fz_file_exists(h->ctx, h->accel_path)) {
            /* 有加速缓存时用它打开：页数表直接从缓存读，免全书 reflow。
             * 缓存不存在/损坏时退回普通打开，首次布局后由 accel_save 生成。 */
            h->doc = fz_open_accelerated_document(h->ctx, open_path,
                                                  h->accel_path);
        } else {
            h->doc = fz_open_document(h->ctx, open_path);
        }
        h->reflowable = fz_is_document_reflowable(h->ctx, h->doc);
        /* 重排格式必须在这里就按目标尺寸布局：分章页数表（accelerator）
         * 是按 (w,h,em,css) 记录的，布局参数不一致就会被整张作废。
         * 上面已先设好 user css，所以 css_sum 与缓存一致，页数可直接命中。 */
        if (h->reflowable && w >= 0) {
            fz_layout_document(h->ctx, h->doc,
                               w > 100 ? w : 600,
                               hgt > 100 ? hgt : 800,
                               em > 0 ? em : 12);
        }
    }
    fz_catch(h->ctx) {
        if (err) *err = -4;
        fz_drop_context(h->ctx);
        free(h);
        return NULL;
    }
    return h;
}

void *rd_open(const char *path, int *err)
{
    return rd_open_impl(path, NULL, err, 0, 0, 0, 0, 0);
}

/* w/h 语义：w < 0 表示先不布局（调用方随后一定自己布局，
 * 这里再探测一遍等于白 reflow）；w/h > 100 按目标尺寸布局；
 * 其余用 600x800 探测，保证 page_count 可用。 */
void *rd_open_styled(const char *path, float w, float h,
                     float em, float lf, float margin, int *err)
{
    return rd_open_impl(path, NULL, err, em, lf, margin, w, h);
}

/* 带布局加速缓存的打开：(w,h,em,lf,margin) 必须与阅览时的布局一致，
 * 才能复用上次记录的分章页数表（免整章 reflow）。 */
void *rd_open_accel(const char *path, const char *accel_path,
                    float w, float h, float em, float lf, float margin,
                    int *err)
{
    return rd_open_impl(path, accel_path, err, em, lf, margin, w, h);
}

/* 把分章页数写回加速缓存（先写临时文件再 rename，避免写坏）。
 * 只有重排格式（EPUB/MOBI/AZW3）且有 accel_path 时才有意义。 */
static void accel_save(rd_doc *h)
{
    if (!h || !h->doc || !h->reflowable || !h->accel_path[0]) return;

    char tmp[PATH_MAX + 8];
    snprintf(tmp, sizeof(tmp), "%s.tmp", h->accel_path);

    int ok = 0;
    fz_try(h->ctx) {
        fz_save_accelerator(h->ctx, h->doc, tmp);
        ok = 1;
    }
    fz_catch(h->ctx) {
        remove(tmp);
        return;
    }
    if (ok && rename(tmp, h->accel_path) != 0) remove(tmp);
}

void rd_close(void *handle)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h) return;
    accel_save(h);
    if (h->doc) fz_drop_document(h->ctx, h->doc);
    if (h->ctx) {
        clear_font_cache(h->ctx);
        fz_drop_context(h->ctx);
    }
    free(h);
}

int rd_page_count(void *handle)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc) return 0;
    int n = 0;
    fz_try(h->ctx) {
        n = fz_count_pages(h->ctx, h->doc);
    }
    fz_catch(h->ctx) {
        n = 0;
    }
    return n;
}

int rd_page_size(void *handle, int page_no, float *out_w, float *out_h)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc || !out_w || !out_h) return -1;

    fz_page *page = NULL;
    fz_rect bounds = { 0, 0, 0, 0 };

    fz_try(h->ctx) {
        page = fz_load_page(h->ctx, h->doc, page_no);
        bounds = fz_bound_page(h->ctx, page);
    }
    fz_catch(h->ctx) {
        if (page) fz_drop_page(h->ctx, page);
        return -2;
    }

    fz_drop_page(h->ctx, page);
    float w = bounds.x1 - bounds.x0;
    float hh = bounds.y1 - bounds.y0;
    if (w <= 0 || hh <= 0) return -3;
    *out_w = w;
    *out_h = hh;
    return 0;
}

static void buf_append(char **buf, size_t *len, size_t *cap, const char *s)
{
    size_t n = strlen(s);
    if (*len + n + 1 > *cap) {
        size_t nc = *cap ? *cap : 4096;
        while (nc < *len + n + 1) nc *= 2;
        char *nb = (char *)realloc(*buf, nc);
        if (!nb) return;
        *buf = nb;
        *cap = nc;
    }
    memcpy(*buf + *len, s, n + 1);
    *len += n;
}

static void buf_append_title(char **buf, size_t *len, size_t *cap, const char *title)
{
    char tmp[1024];
    size_t j = 0;
    for (const char *p = title; p && *p && j < sizeof(tmp) - 1; p++) {
        char c = *p;
        if (c == '\n' || c == '\r' || c == '\t') c = ' ';
        tmp[j++] = c;
    }
    tmp[j] = 0;
    buf_append(buf, len, cap, tmp);
}

static void append_outline(fz_context *ctx, fz_document *doc, fz_outline *o,
                           int level, char **buf, size_t *len, size_t *cap)
{
    for (; o; o = o->next) {
        int page = -1;
        fz_location loc = o->page;
        if (o->uri && o->uri[0]) {
            fz_try(ctx) {
                fz_location resolved =
                    fz_resolve_link(ctx, doc, o->uri, NULL, NULL);
                if (resolved.chapter >= 0 && resolved.page >= 0)
                    loc = resolved;
            }
            fz_catch(ctx) {
            }
        }
        fz_try(ctx) {
            page = fz_page_number_from_location(ctx, doc, loc);
        }
        fz_catch(ctx) {
            page = -1;
        }
        char line[64];
        snprintf(line, sizeof(line), "%d\t%d\t", page, level);
        buf_append(buf, len, cap, line);
        buf_append_title(buf, len, cap, o->title ? o->title : "");
        buf_append(buf, len, cap, "\n");
        if (o->down) {
            append_outline(ctx, doc, o->down, level + 1, buf, len, cap);
        }
    }
}

char *rd_toc(void *handle)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc) return NULL;

    fz_outline *outline = NULL;
    fz_try(h->ctx) {
        outline = fz_load_outline(h->ctx, h->doc);
    }
    fz_catch(h->ctx) {
        outline = NULL;
    }
    if (!outline) {
        char *empty = (char *)malloc(1);
        if (empty) empty[0] = 0;
        return empty;
    }

    char *buf = NULL;
    size_t len = 0, cap = 0;
    append_outline(h->ctx, h->doc, outline, 0, &buf, &len, &cap);
    fz_drop_outline(h->ctx, outline);
    if (!buf) {
        buf = (char *)malloc(1);
        if (buf) buf[0] = 0;
    }
    return buf;
}

int rd_layout(void *handle, float w, float h, float em,
              float line_factor, float margin)
{
    rd_doc *d = (rd_doc *)handle;
    if (!d || !d->doc) return -1;

    if (w < 100) w = 600;
    if (h < 100) h = 800;
    if (em < 4) em = 12;
    if (line_factor < 1) line_factor = 1.6;
    if (margin < 0) margin = 0;

    char css[1024];
    build_user_css(css, sizeof(css), em, line_factor, margin);
    int n = -1;
    fz_try(d->ctx) {
        fz_set_user_css(d->ctx, css);
        if (fz_is_document_reflowable(d->ctx, d->doc))
            fz_layout_document(d->ctx, d->doc, w, h, em);
        n = fz_count_pages(d->ctx, d->doc);
    }
    fz_catch(d->ctx) {
        n = -1;
    }
    /* 布局完成就落盘：下次同参数打开直接复用页数表，
     * 不再依赖 rd_close（强杀/崩溃时也能保住）。 */
    if (n > 0) accel_save(d);
    return n;
}

int rd_link_at(void *handle, int page_no, float nx, float ny,
               int *out_page, float *out_x, float *out_y)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc || !out_page) return -1;

    fz_page *page = NULL;
    fz_link *links = NULL;
    int found = 0;

    fz_try(h->ctx) {
        page = fz_load_page(h->ctx, h->doc, page_no);
        fz_rect bounds = fz_bound_page(h->ctx, page);
        float px = bounds.x0 + nx * (bounds.x1 - bounds.x0);
        float py = bounds.y0 + ny * (bounds.y1 - bounds.y0);
        links = fz_load_links(h->ctx, page);
        for (fz_link *l = links; l; l = l->next) {
            if (px < l->rect.x0 || px > l->rect.x1 ||
                py < l->rect.y0 || py > l->rect.y1)
                continue;
            if (!l->uri || !l->uri[0]) continue;
            fz_link_dest dest =
                fz_resolve_link_dest(h->ctx, h->doc, l->uri);
            int target = fz_page_number_from_location(h->ctx, h->doc, dest.loc);
            if (target >= 0) {
                float tx = 0, ty = 0;
                fz_page *target_page = NULL;
                fz_try(h->ctx) {
                    target_page = fz_load_page(h->ctx, h->doc, target);
                    fz_rect tb = fz_bound_page(h->ctx, target_page);
                    float tw = tb.x1 - tb.x0;
                    float th = tb.y1 - tb.y0;
                    if (tw > 0) tx = (dest.x - tb.x0) / tw;
                    if (th > 0) ty = (dest.y - tb.y0) / th;
                }
                fz_catch(h->ctx) {
                    tx = ty = 0;
                }
                if (target_page) fz_drop_page(h->ctx, target_page);
                if (tx < 0) tx = 0; if (tx > 1) tx = 1;
                if (ty < 0) ty = 0; if (ty > 1) ty = 1;
                *out_page = target;
                if (out_x) *out_x = tx;
                if (out_y) *out_y = ty;
                found = 1;
                break;
            }
        }
    }
    fz_catch(h->ctx) {
        found = 0;
    }

    if (links) fz_drop_link(h->ctx, links);
    if (page) fz_drop_page(h->ctx, page);
    return found ? 1 : 0;
}

/* ---------------------------------------------------------------- 点击查词
 * 把页面归一化坐标 (nx,ny) 处的单词取出来，供桌面端点词查询。
 * 命中返回 1，并把单词写入 out_word；out_* 是归一化矩形（相对页面 bounds），
 * Lua 侧可直接用现有的屏幕↔页面换算（与 rd_link_at 同一套）。
 * 非 ASCII 字符（中日韩）不参与英文词扩张，直接返回该单字。 */
#define RD_WORD_MAX 256

static int rd_is_word_char(int c)
{
    if (c < 128)
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
               (c >= '0' && c <= '9') || c == '\'' || c == '-';
    return 0;
}

static int rd_utf8_put(char *dst, int cap, int n, int c)
{
    if (c < 0) return n;
    if (c < 0x80) {
        if (n + 1 >= cap) return n;
        dst[n++] = (char)c;
    } else if (c < 0x800) {
        if (n + 2 >= cap) return n;
        dst[n++] = (char)(0xC0 | (c >> 6));
        dst[n++] = (char)(0x80 | (c & 0x3F));
    } else if (c < 0x10000) {
        if (n + 3 >= cap) return n;
        dst[n++] = (char)(0xE0 | (c >> 12));
        dst[n++] = (char)(0x80 | ((c >> 6) & 0x3F));
        dst[n++] = (char)(0x80 | (c & 0x3F));
    } else {
        if (n + 4 >= cap) return n;
        dst[n++] = (char)(0xF0 | (c >> 18));
        dst[n++] = (char)(0x80 | ((c >> 12) & 0x3F));
        dst[n++] = (char)(0x80 | ((c >> 6) & 0x3F));
        dst[n++] = (char)(0x80 | (c & 0x3F));
    }
    return n;
}

int rd_word_at(void *handle, int page_no, float nx, float ny,
               char *out_word, int out_cap,
               float *out_x0, float *out_y0, float *out_x1, float *out_y1)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc || !out_word || out_cap < 2) return 0;

    fz_page *page = NULL;
    fz_stext_page *text = NULL;
    int cc[RD_WORD_MAX];      /* 行内字符的 unicode */
    fz_rect cr[RD_WORD_MAX];  /* 行内字符的外接矩形（由 quad 得到） */
    int found = 0;

    fz_var(page);
    fz_var(text);
    fz_var(found);

    out_word[0] = 0;

    fz_try(h->ctx) {
        page = fz_load_page(h->ctx, h->doc, page_no);
        fz_rect pb = fz_bound_page(h->ctx, page);
        float pw = pb.x1 - pb.x0, ph = pb.y1 - pb.y0;
        if (pw <= 0 || ph <= 0)
            fz_throw(h->ctx, FZ_ERROR_GENERIC, "empty page bounds");

        float px = pb.x0 + nx * pw;
        float py = pb.y0 + ny * ph;

        text = fz_new_stext_page_from_page(h->ctx, page, NULL);
        for (fz_stext_block *b = text->first_block; b && !found; b = b->next) {
            if (b->type != FZ_STEXT_BLOCK_TEXT) continue;
            for (fz_stext_line *line = b->u.t.first_line; line && !found;
                 line = line->next) {
                int n = 0, hit = -1;
                for (fz_stext_char *ch = line->first_char; ch; ch = ch->next) {
                    if (n < RD_WORD_MAX) {
                        cc[n] = ch->c;
                        cr[n] = fz_rect_from_quad(ch->quad);
                        if (hit < 0 &&
                            px >= cr[n].x0 - 0.5f && px <= cr[n].x1 + 0.5f &&
                            py >= cr[n].y0 - 0.5f && py <= cr[n].y1 + 0.5f)
                            hit = n;
                    }
                    n++;
                }
                if (hit < 0 || hit >= n) continue;

                int lo = hit, hi = hit;
                if (rd_is_word_char(cc[hit])) {
                    while (lo > 0 && rd_is_word_char(cc[lo - 1])) lo--;
                    while (hi + 1 < n && rd_is_word_char(cc[hi + 1])) hi++;
                }
                /* 去掉词首尾的连字符/撇号（"well-" / "'tis" 这类排版残留） */
                while (lo <= hi && (cc[lo] == '-' || cc[lo] == '\'')) lo++;
                while (hi >= lo && (cc[hi] == '-' || cc[hi] == '\'')) hi--;
                if (lo > hi) continue;

                int len = 0;
                fz_rect ub = cr[lo];
                for (int i = lo; i <= hi; i++) {
                    len = rd_utf8_put(out_word, out_cap, len, cc[i]);
                    ub = fz_union_rect(ub, cr[i]);
                }
                out_word[len] = 0;

                if (out_x0) *out_x0 = (ub.x0 - pb.x0) / pw;
                if (out_y0) *out_y0 = (ub.y0 - pb.y0) / ph;
                if (out_x1) *out_x1 = (ub.x1 - pb.x0) / pw;
                if (out_y1) *out_y1 = (ub.y1 - pb.y0) / ph;
                found = 1;
            }
        }
    }
    fz_catch(h->ctx) {
        found = 0;
        out_word[0] = 0;
    }

    if (text) fz_drop_stext_page(h->ctx, text);
    if (page) fz_drop_page(h->ctx, page);
    return found;
}

/* ---------------------------------------------------------------- 整页分词
 * 把整页的英文词连同归一化矩形吐出来，供「词库命中加红色下划线」用。
 * 每行：x0\ty0\tx1\t y1\tword（坐标相对页面 bounds，与 rd_word_at 同一口径）。
 * 只收连续的 rd_is_word_char 串（去掉首尾连字符/撇号），长度 ≥ 2 才出。 */
char *rd_page_words(void *handle, int page_no)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc) return NULL;

    fz_page *page = NULL;
    fz_stext_page *text = NULL;
    char *buf = NULL;
    size_t len = 0, cap = 0;
    int cc[RD_WORD_MAX];
    fz_rect cr[RD_WORD_MAX];

    fz_var(page);
    fz_var(text);

    fz_try(h->ctx) {
        page = fz_load_page(h->ctx, h->doc, page_no);
        fz_rect pb = fz_bound_page(h->ctx, page);
        float pw = pb.x1 - pb.x0, ph = pb.y1 - pb.y0;
        if (pw <= 0 || ph <= 0)
            fz_throw(h->ctx, FZ_ERROR_GENERIC, "empty page bounds");

        text = fz_new_stext_page_from_page(h->ctx, page, NULL);
        for (fz_stext_block *b = text->first_block; b; b = b->next) {
            if (b->type != FZ_STEXT_BLOCK_TEXT) continue;
            for (fz_stext_line *line = b->u.t.first_line; line; line = line->next) {
                int n = 0;
                for (fz_stext_char *ch = line->first_char; ch; ch = ch->next) {
                    if (n < RD_WORD_MAX) {
                        cc[n] = ch->c;
                        cr[n] = fz_rect_from_quad(ch->quad);
                    }
                    n++;
                }
                if (n > RD_WORD_MAX) n = RD_WORD_MAX;

                int i = 0;
                while (i < n) {
                    if (!rd_is_word_char(cc[i])) { i++; continue; }
                    int lo = i, hi = i;
                    while (hi + 1 < n && rd_is_word_char(cc[hi + 1])) hi++;
                    i = hi + 1;
                    while (lo <= hi && (cc[lo] == '-' || cc[lo] == '\'')) lo++;
                    while (hi >= lo && (cc[hi] == '-' || cc[hi] == '\'')) hi--;
                    if (hi - lo + 1 < 2) continue;

                    char word[RD_WORD_MAX + 1];
                    int wl = 0;
                    fz_rect ub = cr[lo];
                    for (int k = lo; k <= hi; k++) {
                        wl = rd_utf8_put(word, (int)sizeof(word), wl, cc[k]);
                        ub = fz_union_rect(ub, cr[k]);
                    }
                    word[wl] = 0;

                    char row[512];
                    snprintf(row, sizeof(row), "%.6f\t%.6f\t%.6f\t%.6f\t%s\n",
                             (ub.x0 - pb.x0) / pw, (ub.y0 - pb.y0) / ph,
                             (ub.x1 - pb.x0) / pw, (ub.y1 - pb.y0) / ph, word);
                    buf_append(&buf, &len, &cap, row);
                }
            }
        }
    }
    fz_catch(h->ctx) {
    }

    if (text) fz_drop_stext_page(h->ctx, text);
    if (page) fz_drop_page(h->ctx, page);
    if (!buf) {
        buf = (char *)malloc(1);
        if (buf) buf[0] = 0;
    }
    return buf;
}

char *rd_page_links(void *handle, int page_no)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc) return NULL;

    fz_page *page = NULL;
    fz_link *links = NULL;
    char *buf = NULL;
    size_t len = 0, cap = 0;

    fz_try(h->ctx) {
        page = fz_load_page(h->ctx, h->doc, page_no);
        fz_rect sb = fz_bound_page(h->ctx, page);
        float sw = sb.x1 - sb.x0;
        float sh = sb.y1 - sb.y0;
        links = fz_load_links(h->ctx, page);
        for (fz_link *l = links; l; l = l->next) {
            if (!l->uri || !l->uri[0]) continue;
            fz_link_dest dest = fz_resolve_link_dest(h->ctx, h->doc, l->uri);
            int target = fz_page_number_from_location(h->ctx, h->doc, dest.loc);
            if (target < 0) continue;

            float ty = 0;
            float x0 = sw > 0 ? (l->rect.x0 - sb.x0) / sw : 0;
            float y0 = sh > 0 ? (l->rect.y0 - sb.y0) / sh : 0;
            float x1 = sw > 0 ? (l->rect.x1 - sb.x0) / sw : 0;
            float y1 = sh > 0 ? (l->rect.y1 - sb.y0) / sh : 0;
            char line[160];
            snprintf(line, sizeof(line), "%.6f\t%.6f\t%.6f\t%.6f\t%d\t%.6f\n",
                     x0, y0, x1, y1, target, ty);
            buf_append(&buf, &len, &cap, line);
        }
    }
    fz_catch(h->ctx) {
    }

    if (links) fz_drop_link(h->ctx, links);
    if (page) fz_drop_page(h->ctx, page);
    if (!buf) {
        buf = (char *)malloc(1);
        if (buf) buf[0] = 0;
    }
    return buf;
}

char *rd_page_images(void *handle, int page_no)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc) return NULL;

    fz_page *page = NULL;
    fz_stext_page *text = NULL;
    char *buf = NULL;
    size_t len = 0, cap = 0;

    fz_try(h->ctx) {
        page = fz_load_page(h->ctx, h->doc, page_no);
        fz_rect sb = fz_bound_page(h->ctx, page);
        float sw = sb.x1 - sb.x0;
        float sh = sb.y1 - sb.y0;
        fz_stext_options opts = { 0 };
        opts.flags = FZ_STEXT_PRESERVE_IMAGES;
        text = fz_new_stext_page_from_page(h->ctx, page, &opts);
        if (sw > 0 && sh > 0) {
            for (fz_stext_block *b = text->first_block; b; b = b->next) {
                if (b->type != FZ_STEXT_BLOCK_IMAGE) continue;
                float x0 = (b->bbox.x0 - sb.x0) / sw;
                float y0 = (b->bbox.y0 - sb.y0) / sh;
                float x1 = (b->bbox.x1 - sb.x0) / sw;
                float y1 = (b->bbox.y1 - sb.y0) / sh;
                if (x1 - x0 <= 0.002f || y1 - y0 <= 0.002f) continue;
                char line[128];
                snprintf(line, sizeof(line), "%.6f\t%.6f\t%.6f\t%.6f\n",
                         x0, y0, x1, y1);
                buf_append(&buf, &len, &cap, line);
            }
        }
    }
    fz_catch(h->ctx) {
    }

    if (text) fz_drop_stext_page(h->ctx, text);
    if (page) fz_drop_page(h->ctx, page);
    if (!buf) {
        buf = (char *)malloc(1);
        if (buf) buf[0] = 0;
    }
    return buf;
}

int rd_render_region(void *handle, int page_no,
                     float x0, float y0, float x1, float y1,
                     int max_w, int max_h,
                     uint8_t **out, int *out_w, int *out_h, int *out_stride)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc || !out || !out_w || !out_h || !out_stride) return -1;
    if (max_w < 16) max_w = 1024;
    if (max_h < 16) max_h = 1024;
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > 1) x1 = 1;
    if (y1 > 1) y1 = 1;

    fz_page *page = NULL;
    fz_pixmap *pix = NULL;

    fz_try(h->ctx) {
        page = fz_load_page(h->ctx, h->doc, page_no);
        fz_rect b = fz_bound_page(h->ctx, page);
        float sw = b.x1 - b.x0, sh = b.y1 - b.y0;
        if (sw <= 0 || sh <= 0) fz_throw(h->ctx, FZ_ERROR_ARGUMENT, "bad page");
        float rx0 = b.x0 + x0 * sw, ry0 = b.y0 + y0 * sh;
        float rx1 = b.x0 + x1 * sw, ry1 = b.y0 + y1 * sh;
        float rw = rx1 - rx0, rh = ry1 - ry0;
        if (rw <= 0 || rh <= 0) fz_throw(h->ctx, FZ_ERROR_ARGUMENT, "bad region");

        float needw = (float)max_w / rw, needh = (float)max_h / rh;
        float zoom = needw < needh ? needw : needh;
        if (zoom < 0.1f) zoom = 0.1f;
        if (zoom > 8.0f) zoom = 8.0f;
        float cap = 3000.0f / (sw > sh ? sw : sh);
        if (zoom > cap) zoom = cap;
        if (zoom < 0.1f) zoom = 0.1f;

        pix = fz_new_pixmap_from_page(h->ctx, page, fz_scale(zoom, zoom),
                                      fz_device_rgb(h->ctx), 1);
    }
    fz_catch(h->ctx) {
        if (pix) fz_drop_pixmap(h->ctx, pix);
        if (page) fz_drop_page(h->ctx, page);
        return -2;
    }

    fz_rect b = fz_bound_page(h->ctx, page);
    float sw = b.x1 - b.x0, sh = b.y1 - b.y0;
    float rx0 = b.x0 + x0 * sw, ry0 = b.y0 + y0 * sh;
    float rx1 = b.x0 + x1 * sw, ry1 = b.y0 + y1 * sh;
    float needw = (float)max_w / (rx1 - rx0), needh = (float)max_h / (ry1 - ry0);
    float zoom = needw < needh ? needw : needh;
    if (zoom < 0.1f) zoom = 0.1f;
    if (zoom > 8.0f) zoom = 8.0f;
    float cap = 3000.0f / (sw > sh ? sw : sh);
    if (zoom > cap) zoom = cap;

    int ox = (int)(rx0 * zoom + 0.5f) - pix->x;
    int oy = (int)(ry0 * zoom + 0.5f) - pix->y;
    int ow = (int)((rx1 - rx0) * zoom + 0.999f);
    int oh = (int)((ry1 - ry0) * zoom + 0.999f);
    if (ox < 0) { ow += ox; ox = 0; }
    if (oy < 0) { oh += oy; oy = 0; }
    if (ox + ow > pix->w) ow = pix->w - ox;
    if (oy + oh > pix->h) oh = pix->h - oy;
    if (ow < 1 || oh < 1) {
        fz_drop_pixmap(h->ctx, pix);
        fz_drop_page(h->ctx, page);
        return -3;
    }

    int n = pix->n;
    int pstride = (int)pix->stride;
    uint8_t *buf = (uint8_t *)malloc((size_t)ow * (size_t)oh * 4);
    if (!buf) {
        fz_drop_pixmap(h->ctx, pix);
        fz_drop_page(h->ctx, page);
        return -4;
    }
    for (int y = 0; y < oh; y++) {
        const uint8_t *src = pix->samples + (size_t)(oy + y) * (size_t)pstride + (size_t)ox * n;
        uint8_t *dst = buf + (size_t)y * (size_t)ow * 4;
        if (n >= 4) {
            for (int x = 0; x < ow; x++) {
                uint8_t a = src[x * n + 3];
                int inv = 255 - a;
                dst[x * 4 + 0] = (uint8_t)(src[x * n + 0] + (255 * inv + 127) / 255);
                dst[x * 4 + 1] = (uint8_t)(src[x * n + 1] + (255 * inv + 127) / 255);
                dst[x * 4 + 2] = (uint8_t)(src[x * n + 2] + (255 * inv + 127) / 255);
                dst[x * 4 + 3] = 255;
            }
        } else {
            for (int x = 0; x < ow; x++) {
                uint8_t v = src[x * n];
                dst[x * 4 + 0] = v;
                dst[x * 4 + 1] = v;
                dst[x * 4 + 2] = v;
                dst[x * 4 + 3] = 255;
            }
        }
    }
    fz_drop_pixmap(h->ctx, pix);
    fz_drop_page(h->ctx, page);
    *out = buf;
    *out_w = ow;
    *out_h = oh;
    *out_stride = ow * 4;
    return 0;
}

char *rd_list_dir(const char *path)
{
    DIR *dir = opendir(path ? path : ".");
    if (!dir) {
        char *empty = (char *)malloc(1);
        if (empty) empty[0] = 0;
        return empty;
    }

    char *buf = NULL;
    size_t len = 0, cap = 0;
    struct dirent *e;
    while ((e = readdir(dir)) != NULL) {
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0)
            continue;
        char full[PATH_MAX];
        snprintf(full, sizeof(full), "%s/%s", path ? path : ".", e->d_name);
        struct stat st;
        if (stat(full, &st) != 0) continue;
        const char *type = S_ISDIR(st.st_mode) ? "d" : "f";
        buf_append(&buf, &len, &cap, type);
        buf_append(&buf, &len, &cap, "\t");
        buf_append(&buf, &len, &cap, e->d_name);
        buf_append(&buf, &len, &cap, "\n");
    }
    closedir(dir);
    if (!buf) {
        buf = (char *)malloc(1);
        if (buf) buf[0] = 0;
    }
    return buf;
}

char *rd_page_fonts(void *handle, int page_no)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc) return NULL;

    fz_page *page = NULL;
    fz_stext_page *text = NULL;
    char *buf = NULL;
    size_t len = 0, cap = 0;

    fz_try(h->ctx) {
        page = fz_load_page(h->ctx, h->doc, page_no);
        text = fz_new_stext_page_from_page(h->ctx, page, NULL);
        for (fz_stext_block *b = text->first_block; b; b = b->next) {
            if (b->type != FZ_STEXT_BLOCK_TEXT) continue;
            for (fz_stext_line *line = b->u.t.first_line; line; line = line->next) {
                for (fz_stext_char *ch = line->first_char; ch; ch = ch->next) {
                    const char *name = ch->font ? fz_font_name(h->ctx, ch->font) : NULL;
                    if (!name) continue;
                    char line[512];
                    snprintf(line, sizeof(line), "%s\t%d\n", name,
                             ch->font ? fz_font_is_italic(h->ctx, ch->font) : 0);
                    buf_append(&buf, &len, &cap, line);
                }
            }
        }
    }
    fz_catch(h->ctx) {
    }

    if (text) fz_drop_stext_page(h->ctx, text);
    if (page) fz_drop_page(h->ctx, page);
    if (!buf) {
        buf = (char *)malloc(1);
        if (buf) buf[0] = 0;
    }
    return buf;
}

char *rd_page_text(void *handle, int page_no)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc) return NULL;

    fz_page *page = NULL;
    fz_stext_page *text = NULL;
    fz_buffer *buf = NULL;
    fz_output *out = NULL;
    char *result = NULL;

    fz_try(h->ctx) {
        page = fz_load_page(h->ctx, h->doc, page_no);
        text = fz_new_stext_page_from_page(h->ctx, page, NULL);
        buf = fz_new_buffer(h->ctx, 4096);
        out = fz_new_output_with_buffer(h->ctx, buf);
        fz_print_stext_page_as_text(h->ctx, out, text);
        fz_close_output(h->ctx, out);
    }
    fz_catch(h->ctx) {
        result = NULL;
    }

    if (out) fz_drop_output(h->ctx, out);
    if (text) fz_drop_stext_page(h->ctx, text);
    if (page) fz_drop_page(h->ctx, page);

    if (buf) {
        unsigned char *data = NULL;
        size_t len = fz_buffer_extract(h->ctx, buf, &data);
        if (data) {
            result = (char *)malloc(len + 1);
            if (result) {
                memcpy(result, data, len);
                result[len] = 0;
            }
            fz_free(h->ctx, data);
        }
        fz_drop_buffer(h->ctx, buf);
    }
    return result;
}

int rd_render_page(void *handle, int page_no, float zoom,
                   int bg_r, int bg_g, int bg_b,
                   uint8_t **out, int *out_w, int *out_h, int *out_stride)
{
    rd_doc *h = (rd_doc *)handle;
    if (!h || !h->doc || !out || !out_w || !out_h || !out_stride) return -1;

    if (bg_r < 0) bg_r = 255;
    if (bg_g < 0) bg_g = 255;
    if (bg_b < 0) bg_b = 255;
    if (bg_r > 255) bg_r = 255;
    if (bg_g > 255) bg_g = 255;
    if (bg_b > 255) bg_b = 255;

    fz_context *ctx = h->ctx;
    fz_page *page = NULL;
    fz_pixmap *pix = NULL;
    fz_device *dev = NULL;

    fz_var(page);
    fz_var(pix);
    fz_var(dev);

    /* 直接渲染成不透明 RGBA：先建带 alpha 的 pixmap 并铺满背景色，
     * 再让页面画上去。省掉旧实现里“渲染透明通道 + 逐像素混背景 +
     * 逐像素转 RGBA”的两趟全图遍历（1261x1272 约 3-4ms），
     * 输出可以直接 memcpy 给 SDL。 */
    fz_try(ctx) {
        page = fz_load_page(ctx, h->doc, page_no);
        fz_rect bounds = fz_bound_page(ctx, page);
        fz_matrix ctm = fz_scale(zoom, zoom);
        fz_irect bbox = fz_round_rect(fz_transform_rect(bounds, ctm));
        pix = fz_new_pixmap_with_bbox(ctx, fz_device_rgb(ctx), bbox, NULL, 1);
        if (bg_r == 255 && bg_g == 255 && bg_b == 255) {
            fz_clear_pixmap_with_value(ctx, pix, 0xff);
        } else {
            int pw = pix->w, ph = pix->h, pn = pix->n;
            unsigned char *sp = pix->samples;
            for (int y = 0; y < ph; y++) {
                unsigned char *row = sp + (size_t)y * (size_t)pix->stride;
                for (int x = 0; x < pw; x++) {
                    row[x * pn + 0] = (unsigned char)bg_r;
                    row[x * pn + 1] = (unsigned char)bg_g;
                    row[x * pn + 2] = (unsigned char)bg_b;
                    row[x * pn + 3] = 255;
                }
            }
        }
        /* 注意：ctm 已经交给 draw device（用户空间→像素空间），
         * fz_run_page 必须用单位矩阵，否则 zoom 会被叠加两次
         * （zoom=2 实际渲染成 4 倍宽，页面右侧被裁掉）。 */
        dev = fz_new_draw_device(ctx, ctm, pix);
        fz_run_page(ctx, page, dev, fz_identity, NULL);
        fz_close_device(ctx, dev);
        fz_drop_device(ctx, dev);
        dev = NULL;
    }
    fz_catch(ctx) {
        if (dev) fz_drop_device(ctx, dev);
        if (pix) fz_drop_pixmap(ctx, pix);
        if (page) fz_drop_page(ctx, page);
        return -2;
    }

    int w = pix->w;
    int hh = pix->h;
    int n = pix->n;
    int stride = (int)pix->stride;
    if (w <= 0 || hh <= 0) {
        fz_drop_pixmap(ctx, pix);
        fz_drop_page(ctx, page);
        return -3;
    }

    uint8_t *buf = (uint8_t *)malloc((size_t)w * (size_t)hh * 4);
    if (!buf) {
        fz_drop_pixmap(ctx, pix);
        fz_drop_page(ctx, page);
        return -4;
    }

    if (n == 4 && stride == w * 4) {
        memcpy(buf, pix->samples, (size_t)w * (size_t)hh * 4);
    } else {
        for (int y = 0; y < hh; y++) {
            const uint8_t *src = pix->samples + (size_t)y * (size_t)stride;
            uint8_t *dst = buf + (size_t)y * (size_t)w * 4;
            if (n >= 4) {
                for (int x = 0; x < w; x++) {
                    uint8_t a = src[x * n + 3];
                    int inv = 255 - a;
                    dst[x * 4 + 0] = (uint8_t)(src[x * n + 0] + (bg_r * inv + 127) / 255);
                    dst[x * 4 + 1] = (uint8_t)(src[x * n + 1] + (bg_g * inv + 127) / 255);
                    dst[x * 4 + 2] = (uint8_t)(src[x * n + 2] + (bg_b * inv + 127) / 255);
                    dst[x * 4 + 3] = 255;
                }
            } else if (n == 3) {
                for (int x = 0; x < w; x++) {
                    dst[x * 4 + 0] = src[x * 3 + 0];
                    dst[x * 4 + 1] = src[x * 3 + 1];
                    dst[x * 4 + 2] = src[x * 3 + 2];
                    dst[x * 4 + 3] = 255;
                }
            } else {
                for (int x = 0; x < w; x++) {
                    uint8_t v = src[x];
                    dst[x * 4 + 0] = v;
                    dst[x * 4 + 1] = v;
                    dst[x * 4 + 2] = v;
                    dst[x * 4 + 3] = 255;
                }
            }
        }
    }

    fz_drop_pixmap(ctx, pix);
    fz_drop_page(ctx, page);

    *out = buf;
    *out_w = w;
    *out_h = hh;
    *out_stride = w * 4;
    return 0;
}

void rd_free(void *p)
{
    free(p);
}

int rd_save_pages_png(const char *path,
                      const uint8_t *a, int aw, int ah,
                      const uint8_t *b, int bw, int bh,
                      int br, int bg, int bb, int gap)
{
    if (!path || !a || aw <= 0 || ah <= 0) return -1;
    if (gap < 0) gap = 0;
    int total_w = aw + (b ? gap + bw : 0);
    int total_h = ah > bh ? ah : bh;
    uint8_t *out = (uint8_t *)malloc((size_t)total_w * (size_t)total_h * 4);
    if (!out) return -2;

    for (int i = 0; i < total_w * total_h; i++) {
        out[i * 4 + 0] = (uint8_t)br;
        out[i * 4 + 1] = (uint8_t)bg;
        out[i * 4 + 2] = (uint8_t)bb;
        out[i * 4 + 3] = 255;
    }
    for (int y = 0; y < ah; y++) {
        memcpy(out + (size_t)y * total_w * 4, a + (size_t)y * aw * 4,
               (size_t)aw * 4);
    }
    if (b) {
        for (int y = 0; y < bh; y++) {
            memcpy(out + (size_t)y * total_w * 4 + (size_t)(aw + gap) * 4,
                   b + (size_t)y * bw * 4, (size_t)bw * 4);
        }
    }
    int ok = stbi_write_png(path, total_w, total_h, 4, out, total_w * 4);
    free(out);
    return ok ? 0 : -3;
}

int rd_save_png(const char *path, int w, int h, const uint8_t *rgba)
{
    if (!path || !rgba || w <= 0 || h <= 0) return -1;
    return stbi_write_png(path, w, h, 4, rgba, w * 4) ? 0 : -2;
}
