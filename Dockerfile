FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld make git wget ca-certificates python3 python3-pil zip xxd \
    libssl3 libicu70 fonts-dejavu-core \
    && rm -rf /var/lib/apt/lists/*

RUN echo "deb http://archive.ubuntu.com/ubuntu focal main" > /etc/apt/sources.list.d/focal.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends libssl1.1 && \
    rm /etc/apt/sources.list.d/focal.list && \
    rm -rf /var/lib/apt/lists/* && \
    ldconfig

# OpenOrbis PS4 Toolchain v0.5.4
RUN set -eux; \
    wget -q -O /tmp/orbis.tar.gz \
      https://github.com/OpenOrbis/OpenOrbis-PS4-Toolchain/releases/download/v0.5.4/toolchain-llvm-18.tar.gz; \
    mkdir -p /tmp/orbis_extract; \
    tar -xzf /tmp/orbis.tar.gz -C /tmp/orbis_extract; \
    ORBIS_ROOT=$(find /tmp/orbis_extract -path '*/include/orbis/libkernel.h' | head -1 | xargs -r dirname | xargs -r dirname | xargs -r dirname); \
    mkdir -p /opt/orbis; \
    cp -a "$ORBIS_ROOT"/. /opt/orbis/; \
    chmod +x /opt/orbis/bin/linux/*; \
    rm -rf /tmp/orbis_extract /tmp/orbis.tar.gz

ENV OO_PS4_TOOLCHAIN=/opt/orbis
WORKDIR /app

# ─────────────────────────────────────── compat.h
RUN cat > compat.h << 'H_EOF'
#pragma once
#include <sys/time.h>
#include <errno.h>
#ifdef __cplusplus
extern "C" {
#endif
int nanosleep(const struct timespec* req, struct timespec* rem);
unsigned int sleep(unsigned int seconds);
int usleep(unsigned int usec);
#ifdef __cplusplus
}
#endif
H_EOF

# ─────────────────────────────────────── main.cpp
RUN cat > main.cpp << 'CPP_EOF'
#include <orbis/libkernel.h>
#include <orbis/Pad.h>
#include <orbis/VideoOut.h>
#include <orbis/Sysmodule.h>

#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/time.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <dirent.h>
#include <fcntl.h>

#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <cstdint>
#include <cstdarg>
#include <string>
#include <vector>
#include <algorithm>

#include "icon_data.h"
#include "font_data.h"

extern "C" {
#include "qrcodegen.h"
}

#define PHOTOS_DIR       "/data/photos"
#define SYS_PHOTO_DIR    "/user/av_contents/photo"
#define LOG_FILE         "/data/photo_bridge.log"
#define ICON_FILE        "/data/icon0.png"
#define BOOT_LOG         "/data/boot.log"
#define HTTP_PORT        8080
#define FB_W             1920
#define FB_H             1080
#define DZ_PREFIX        "DARK00004_"
#define FB_ALIGN         0x200000

static int         g_srv = -1;
static std::string g_mode = "idle";

static uint32_t* g_fb = nullptr;
static size_t    g_fbSize = (size_t)FB_W * FB_H * 4;
static int       g_video = -1;
static int       g_videoOk = 0;
static int       g_dirty = 1;
static off_t     g_directMemOff = 0;

static uint8_t   g_qr[qrcodegen_BUFFER_LEN_MAX];
static int       g_qrSize = 0;
static bool      g_qrOk = false;
static std::string g_url;

static inline uint32_t col(uint8_t r, uint8_t g, uint8_t b) {
    return 0xFF000000u | ((uint32_t)b << 16) | ((uint32_t)g << 8) | (uint32_t)r;
}

static void logf(const char* fmt, ...) {
    FILE* f = fopen(LOG_FILE, "a");
    if (!f) return;
    va_list ap; va_start(ap, fmt); vfprintf(f, fmt, ap); va_end(ap);
    fputc('\n', f); fclose(f);
}

static void rotate_log_if_needed() {
    long sz = 0;
    FILE* f = fopen(LOG_FILE, "rb");
    if (f) { fseek(f, 0, SEEK_END); sz = ftell(f); fclose(f); }
    if (sz > 1024 * 1024) {
        FILE* out = fopen(LOG_FILE, "wb");
        if (out) {
            fprintf(out, "=== log rotated (was %ld bytes) ===\n", sz);
            fclose(out);
        }
    }
}

static void sendNotification(const char* msg) {
    OrbisNotificationRequest req;
    memset(&req, 0, sizeof(req));
    size_t n = strlen(msg);
    if (n > 1023) n = 1023;
    memcpy(req.message, msg, n);
    sceKernelSendNotificationRequest(0, &req, sizeof(req), 0);
}

static long file_size(const char* path) {
    FILE* f = fopen(path, "rb");
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fclose(f);
    return sz;
}

static void self_heal() {
    mkdir("/data", 0777);
    mkdir(PHOTOS_DIR, 0777);

    long isz = file_size(ICON_FILE);
    if (isz <= 0 || (size_t)isz != sce_sys_icon0_png_len) {
        FILE* out = fopen(ICON_FILE, "wb");
        if (out) {
            fwrite(sce_sys_icon0_png, 1, sce_sys_icon0_png_len, out);
            fclose(out);
            logf("heal: icon0.png restored (%zu bytes)", sce_sys_icon0_png_len);
        }
    }

    DIR* d = opendir(PHOTOS_DIR);
    if (!d) {
        mkdir(PHOTOS_DIR, 0777);
        logf("heal: photos dir recreated");
    } else {
        closedir(d);
    }
}

static void set_mode(const char* m) {
    if (!m) return;
    if (strcmp(m, "recv") == 0 || strcmp(m, "send") == 0 || strcmp(m, "idle") == 0) {
        if (g_mode != m) {
            g_mode = m;
            g_dirty = 1;
            logf("mode->%s", m);
        }
    }
}

static void fillRect(int x, int y, int w, int h, uint32_t color) {
    if (!g_videoOk || !g_fb) return;
    int x0 = x < 0 ? 0 : x;
    int y0 = y < 0 ? 0 : y;
    int x1 = x + w; if (x1 > FB_W) x1 = FB_W;
    int y1 = y + h; if (y1 > FB_H) y1 = FB_H;
    for (int yy = y0; yy < y1; ++yy) {
        uint32_t* row = g_fb + (size_t)yy * FB_W;
        for (int xx = x0; xx < x1; ++xx) row[xx] = color;
    }
}

static void drawChar(int x, int y, char ch, int scale, uint32_t color) {
    unsigned char c = (unsigned char)ch;
    if (c < 32 || c > 126) c = '?';
    const unsigned char* glyph = font8x12[c - 32];
    for (int ry = 0; ry < 12; ++ry) {
        unsigned char bits = glyph[ry];
        for (int rx = 0; rx < 8; ++rx) {
            if (bits & (1u << (7 - rx))) {
                fillRect(x + rx * scale, y + ry * scale, scale, scale, color);
            }
        }
    }
}

static void drawTextCentered(const char* s, int y, int scale, uint32_t color) {
    int len = (int)strlen(s);
    int w = len * 8 * scale;
    int x = (FB_W - w) / 2;
    for (int i = 0; i < len; ++i) {
        drawChar(x + i * 8 * scale, y, s[i], scale, color);
    }
}

static void render_screen() {
    if (!g_videoOk || !g_fb) return;

    for (int y = 0; y < FB_H; ++y) {
        float t = (float)y / (float)(FB_H - 1);
        int r = (int)(26 + (10 - 26) * t);
        int g = (int)(13 + (6 - 13) * t);
        int b = (int)(58 + (24 - 58) * t);
        uint32_t c = col((uint8_t)r, (uint8_t)g, (uint8_t)b);
        uint32_t* row = g_fb + (size_t)y * FB_W;
        for (int x = 0; x < FB_W; ++x) row[x] = c;
    }

    drawTextCentered("DARK ZONE", 74, 5, col(212, 168, 255));
    drawTextCentered("Photo Bridge", 158, 3, col(138, 122, 168));

    int urlY = 430;
    if (g_qrOk && g_qrSize > 0) {
        int scale = 520 / g_qrSize;
        if (scale < 6) scale = 6;
        int qrPx = scale * g_qrSize;
        int pad = 36;
        int boxW = qrPx + pad * 2;
        int boxX = (FB_W - boxW) / 2;
        int boxY = 232;
        fillRect(boxX - 12, boxY - 12, boxW + 24, boxW + 24, col(62, 32, 116));
        fillRect(boxX, boxY, boxW, boxW, 0xFFFFFFFF);
        int qx = boxX + pad;
        int qy = boxY + pad;
        for (int y = 0; y < g_qrSize; ++y) {
            for (int x = 0; x < g_qrSize; ++x) {
                if (qrcodegen_getModule(g_qr, x, y)) {
                    fillRect(qx + x * scale, qy + y * scale, scale, scale, col(12, 8, 22));
                }
            }
        }
        urlY = boxY + boxW + 28;
    }

    const char* url = g_url.c_str();
    int len = (int)strlen(url);
    int s = 3;
    while (s > 1 && len * 8 * s > 1600) --s;
    drawTextCentered(url, urlY, s, col(212, 168, 255));

    const char* mt = "MODE: IDLE";
    uint32_t mc = col(138, 122, 168);
    if (g_mode == "recv") {
        mt = "MODE: RECEIVE  (PS4 > PHONE)";
        mc = col(52, 199, 89);
    } else if (g_mode == "send") {
        mt = "MODE: SEND  (PHONE > PS4)";
        mc = col(255, 159, 10);
    }
    drawTextCentered(mt, 978, 3, mc);
}

static void present_screen() {
    if (g_videoOk) sceVideoOutSubmitFlip(g_video, 0, 0, 0);
}

static bool allocate_display_mem() {
    size_t dmem = sceKernelGetDirectMemorySize();
    logf("directMemorySize=%zu", dmem);

    int rc = sceKernelAllocateDirectMemory(0,
                                           0,
                                           g_fbSize,
                                           FB_ALIGN,
                                           3,
                                           &g_directMemOff);
    logf("allocateDirectMemory rc=%d off=%lld", rc, (long long)g_directMemOff);
    if (rc < 0) return false;

    void* p = nullptr;
    rc = sceKernelMapDirectMemory(&p,
                                  g_fbSize,
                                  0x33,
                                  0,
                                  g_directMemOff,
                                  FB_ALIGN);
    logf("mapDirectMemory rc=%d p=%p", rc, p);
    if (rc < 0 || !p) return false;

    g_fb = (uint32_t*)p;
    memset(g_fb, 0, g_fbSize);
    return true;
}

static void init_video() {
    g_video = sceVideoOutOpen(ORBIS_VIDEO_USER_MAIN, ORBIS_VIDEO_OUT_BUS_MAIN, 0, nullptr);
    logf("videoOutOpen rc=%d", g_video);
    if (g_video < 0) return;

    if (!allocate_display_mem()) {
        sceVideoOutClose(g_video);
        g_video = -1;
        return;
    }

    sceVideoOutSetFlipRate(g_video, 0);

    OrbisVideoOutBufferAttribute attr;
    memset(&attr, 0, sizeof(attr));
    sceVideoOutSetBufferAttribute(&attr, 0x80000000u, 1, 0, FB_W, FB_H, FB_W);

    void* bufs[1] = { (void*)g_fb };
    int rc = sceVideoOutRegisterBuffers(g_video, 0, bufs, 1, &attr);
    logf("registerBuffers rc=%d", rc);
    if (rc < 0) {
        sceVideoOutClose(g_video);
        g_video = -1;
        g_fb = nullptr;
        return;
    }

    g_videoOk = 1;
    logf("video ready: %dx%d", FB_W, FB_H);
}

static void build_qr(const std::string& url) {
    static uint8_t temp[qrcodegen_BUFFER_LEN_MAX];
    bool ok = qrcodegen_encodeText(url.c_str(), temp, g_qr,
                                   qrcodegen_Ecc_MEDIUM,
                                   qrcodegen_VERSION_MIN,
                                   qrcodegen_VERSION_MAX,
                                   qrcodegen_Mask_AUTO, true);
    if (ok) {
        g_qrSize = qrcodegen_getSize(g_qr);
        g_qrOk = true;
        logf("qr size=%d for %s", g_qrSize, url.c_str());
    } else {
        g_qrOk = false;
        logf("qr encode failed");
    }
}

static std::string dz_name(const std::string& orig) {
    std::string base = orig;
    size_t slash = base.find_last_of('/');
    if (slash != std::string::npos) base = base.substr(slash + 1);
    if (base.rfind(DZ_PREFIX, 0) == 0) return base;
    return std::string(DZ_PREFIX) + base;
}

static const char UI[] = R"UI(<!doctype html>
<html lang="ar" dir="rtl"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
<title>دارك زون — جسر الصور</title>
<style>
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{font-family:system-ui,-apple-system,"Segoe UI",Tahoma,sans-serif;background:radial-gradient(circle at 50% 0%,#1a0d3a 0%,#0a0618 60%);color:#e8e0f5;margin:0;padding:16px;min-height:100vh;direction:rtl}
html[lang="en"] body{direction:ltr}
[data-lang="ar"] .en{display:none}
[data-lang="en"] .ar{display:none}
.lang-btn{position:fixed;top:12px;left:12px;background:#150c2e;border:1px solid #2a1f3d;color:#d4a8ff;padding:8px 14px;border-radius:20px;font-size:13px;cursor:pointer;font-weight:600;z-index:100}
html[lang="en"] .lang-btn{left:auto;right:12px}
.header{text-align:center;margin-bottom:20px}
.logo{width:96px;height:96px;border-radius:22px;margin:0 auto 12px;display:block;box-shadow:0 0 40px rgba(175,82,222,.6),0 4px 20px rgba(0,0,0,.5);border:2px solid #af52de}
h1{font-size:24px;margin:0 0 4px;color:#d4a8ff;font-weight:800;letter-spacing:.5px}
.subtitle{color:#8a7aa8;font-size:13px;margin:0}
.modes{display:flex;gap:8px;margin-bottom:14px}
.modes button{flex:1;padding:16px 8px;border:2px solid #2a1f3d;border-radius:14px;font-size:15px;background:#150c2e;color:#b8a8d8;cursor:pointer;font-weight:700;transition:all .2s;display:flex;flex-direction:column;align-items:center;gap:4px}
.modes button .en{font-size:11px;opacity:.7;font-weight:500}
.modes button.active{background:linear-gradient(135deg,#af52de,#6a1fbd);color:#fff;border-color:#af52de;box-shadow:0 6px 24px rgba(175,82,222,.5);transform:translateY(-1px)}
#status{padding:14px 16px;border-radius:14px;background:#150c2e;border:1px solid #2a1f3d;margin-bottom:14px;text-align:center;font-size:15px;font-weight:600;transition:all .3s}
.recv #status{background:linear-gradient(135deg,#1f7a4d,#34c759);color:#fff;border-color:#34c759}
.send #status{background:linear-gradient(135deg,#8a5a20,#ff9f0a);color:#fff;border-color:#ff9f0a}
.upload,.browse{display:none}
.recv .browse{display:block}
.send .upload{display:block}
.upload input{display:none}
.upload label{display:block;padding:44px 20px;border:2px dashed #af52de;border-radius:18px;text-align:center;font-size:16px;cursor:pointer;color:#d4a8ff;background:rgba(175,82,222,.08);font-weight:700;transition:all .2s}
.upload label:active{background:rgba(175,82,222,.25);transform:scale(.98)}
.upload label .en{display:block;font-size:12px;opacity:.7;margin-top:4px;font-weight:500}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(130px,1fr));gap:10px}
.grid .item{background:#150c2e;border:1px solid #2a1f3d;border-radius:12px;overflow:hidden}
.grid img{width:100%;height:120px;object-fit:cover;display:block}
.grid .name{display:block;font-size:11px;padding:6px 8px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:#b8a8d8;direction:ltr;text-align:left}
.grid .btns{display:flex;gap:4px;padding:0 6px 8px}
.grid .btn{flex:1;text-align:center;text-decoration:none;font-size:11px;font-weight:700;padding:8px 4px;border-radius:8px;cursor:pointer;border:0}
.grid .dl{background:#af52de;color:#fff}
.grid .dl:active{background:#6a1fbd}
.grid .keep{background:#1f7a4d;color:#fff}
.grid .keep:active{background:#14532d}
.empty{grid-column:1/-1;text-align:center;padding:48px 20px;color:#6a5a88;font-size:14px;background:#150c2e;border:1px dashed #2a1f3d;border-radius:14px}
.qr-section{background:#150c2e;border:1px solid #2a1f3d;border-radius:14px;padding:16px;margin-top:16px;text-align:center}
.qr-section h3{margin:0 0 12px;font-size:14px;color:#d4a8ff;font-weight:700}
.qr-section h3 .en{display:block;font-size:11px;opacity:.7;font-weight:500;margin-top:2px}
#qrcode{display:inline-block;background:#fff;padding:12px;border-radius:14px;box-shadow:0 4px 20px rgba(175,82,222,.3)}
#qrcode img{display:block;width:200px;height:200px}
.url-text{margin-top:12px;font-size:13px;color:#d4a8ff;font-family:ui-monospace,Menlo,Consolas,monospace;word-break:break-all;background:#0a0618;padding:10px 14px;border-radius:10px;display:inline-block;direction:ltr;border:1px solid #2a1f3d;letter-spacing:.3px;text-align:center}
.url-text .label{display:block;font-size:10px;color:#8a7aa8;margin-bottom:4px;font-family:system-ui,sans-serif;letter-spacing:0}
.url-text .link{color:#d4a8ff;font-weight:700;font-size:14px}
.footer{text-align:center;margin-top:24px;padding-top:20px;border-top:1px solid #2a1f3d;color:#6a5a88;font-size:12px}
.footer p{margin:4px 0}
.brand-footer{font-weight:800;color:#d4a8ff;letter-spacing:1px;font-size:13px;margin-bottom:6px}
</style>
<button class="lang-btn" onclick="toggleLang()">🌐 EN</button>
<div id="root">
  <div class="header">
    <img src="/logo" class="logo" alt="Dark Zone">
    <h1><span class="ar">دارك زون</span><span class="en">Dark Zone</span></h1>
    <p class="subtitle"><span class="ar">جسر الصور — PS4 Photo Bridge</span><span class="en">Photo Bridge — PS4</span></p>
  </div>
  <div class="modes">
    <button data-mode="recv"><span class="ar">📥 استقبال</span><span class="en">📥 Receive</span></button>
    <button data-mode="idle"><span class="ar">⏸️ إيقاف</span><span class="en">⏸️ Stop</span></button>
    <button data-mode="send"><span class="ar">📤 إرسال</span><span class="en">📤 Send</span></button>
  </div>
  <div id="status"><span class="ar">جارٍ الاتصال بالخادم...</span><span class="en">Connecting...</span></div>
  <div class="upload">
    <label for="file">
      <span class="ar">📸 اضغط هنا لاختيار صور من هاتفك</span>
      <span class="en">📸 Tap to pick photos from your phone</span>
    </label>
    <input id="file" type="file" accept="image/*" multiple>
  </div>
  <div class="browse"><div id="grid" class="grid"></div></div>
  <div class="qr-section">
    <h3><span class="ar">رمز QR للاتصال السريع</span><span class="en">Quick-connect QR code</span></h3>
    <div id="qrcode"></div>
    <div class="url-text" id="urltext">
      <span class="label"><span class="ar">الرابط</span><span class="en">URL</span></span>
      <span class="link" id="urllink">—</span>
    </div>
  </div>
  <div class="footer">
    <div class="brand-footer">DARK ZONE</div>
    <p>© 2026 Dark Zone</p>
  </div>
</div>
<script src="https://cdn.jsdelivr.net/npm/qrcode-generator@1.4.4/qrcode.min.js"></script>
<script>
const $=s=>document.querySelector(s),root=$('#root'),status=$('#status');
function applyLang(l){
  document.documentElement.lang=l;
  document.documentElement.dir=l==='ar'?'rtl':'ltr';
  document.body.dataset.lang=l;
  localStorage.setItem('lang',l);
  document.querySelector('.lang-btn').textContent=l==='ar'?'🌐 EN':'🌐 ع';
}
function toggleLang(){
  const cur=document.documentElement.lang;
  applyLang(cur==='ar'?'en':'ar');
}
applyLang(localStorage.getItem('lang')||'ar');
async function setMode(m){await fetch('/mode?m='+m,{method:'POST'});poll()}
function statusMsg(mode){
  const lang=document.documentElement.lang;
  if(lang==='en'){
    if(mode==='recv')return '📥 Tap a photo to download it to your phone';
    if(mode==='send')return '📤 Send photos from your phone to PS4';
    return '⏸️ Idle';
  }
  if(mode==='recv')return '📥 اختر صورة للتحميل أو حفظها في دارك';
  if(mode==='send')return '📤 أرسل صوراً من هاتفك إلى السوني';
  return '⏸️ التطبيق في وضع الانتظار';
}
async function poll(){
  try{
    const r=await fetch('/state'),j=await r.json();
    root.className=j.mode;
    status.textContent=statusMsg(j.mode);
    if(j.mode==='recv'){
      const g=$('#grid');g.innerHTML='';
      if(!j.files.length){
        g.innerHTML='<div class="empty">'+(
          document.documentElement.lang==='en'?'No photos on PS4':'لا توجد صور على السوني')+'</div>';
      }
      for(const f of j.files){
        const enc=encodeURIComponent(f);
        const short=f.split('/').pop();
        const item=document.createElement('div');
        item.className='item';
        item.innerHTML='<img src="/file?name='+enc+'" loading="lazy"><span class="name">'+short+'</span>';
        const btns=document.createElement('div');
        btns.className='btns';
        const dl=document.createElement('a');
        dl.className='btn dl';
        dl.href='/file?name='+enc+'&dl=1';
        dl.textContent=document.documentElement.lang==='en'?'Download':'تحميل';
        const kp=document.createElement('button');
        kp.className='btn keep';
        kp.textContent=document.documentElement.lang==='en'?'Save':'حفظ في دارك';
        kp.onclick=async()=>{
          kp.textContent='...';
          await fetch('/keep?name='+enc,{method:'POST'});
          kp.textContent=document.documentElement.lang==='en'?'Saved':'تم';
        };
        btns.appendChild(dl);
        btns.appendChild(kp);
        item.appendChild(btns);
        g.appendChild(item);
      }
    }
  }catch(e){
    status.textContent=document.documentElement.lang==='en'
      ?'⚠️ Connection lost'
      :'⚠️ انقطع الاتصال بالخادم';
  }
}
document.querySelectorAll('.modes button').forEach(b=>{
  b.onclick=()=>setMode(b.dataset.mode);
});
$('#file').onchange=async e=>{
  const files=e.target.files;let done=0;
  const lang=document.documentElement.lang;
  for(const f of files){
    status.textContent=(lang==='en'?`📤 Sending ${done+1}/${files.length}...`:`📤 جارٍ الإرسال ${done+1}/${files.length}...`);
    const r=await fetch('/upload?name='+encodeURIComponent(f.name),{method:'POST',body:f});
    if(r.ok)done++;
  }
  status.textContent=(lang==='en'?`✅ Sent ${done} photos`:`✅ تم إرسال ${done} صورة إلى السوني`);
  e.target.value='';
};
$('#urllink').textContent = location.origin;
if(window.qrcode){
  try{
    var qr=qrcode(0,'M');
    qr.addData(location.origin);
    qr.make();
    $('#qrcode').innerHTML=qr.createImgTag(4,8);
  }catch(e){$('#qrcode').innerHTML='<p>QR error</p>'}
}else{
  $('#qrcode').innerHTML='<p>QR lib not loaded</p>';
}
poll();setInterval(poll,1000);
</script></html>)UI";

static void send_all(int fd, const void* b, size_t n) {
    auto* p = (const char*)b;
    while (n) { ssize_t s = send(fd, p, n, 0); if (s <= 0) return; p += s; n -= (size_t)s; }
}
static void respond(int fd, int code, const char* ct, const void* b, size_t n,
                    const char* extra_hdr = nullptr) {
    const char* rs = code==200?"OK":code==404?"Not Found":"Error";
    char h[768]; int k = snprintf(h,sizeof(h),
        "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\n"
        "Connection: close\r\nAccess-Control-Allow-Origin: *\r\n%s\r\n",
        code, rs, ct, n, extra_hdr ? extra_hdr : "");
    send_all(fd,h,(size_t)k); if (n) send_all(fd,b,n);
}
static bool read_line(int fd, std::string& s) {
    s.clear(); char c;
    while (recv(fd,&c,1,0)==1) {
        if (c=='\n') { if (!s.empty()&&s.back()=='\r') s.pop_back(); return true; }
        s+=c; if (s.size()>4096) return false;
    } return false;
}
static std::string urldec(const std::string& s) {
    std::string r;
    for (size_t i=0;i<s.size();++i) {
        if (s[i]=='%'&&i+2<s.size()) { char h[3]={s[i+1],s[i+2],0}; r+=(char)strtol(h,0,16); i+=2; }
        else if (s[i]=='+') r+=' '; else r+=s[i];
    } return r;
}
static std::string qget(const std::string& q, const std::string& k) {
    size_t p=0;
    while (p<=q.size()) {
        size_t e=q.find('&',p); if (e==std::string::npos) e=q.size();
        auto kv=q.substr(p,e-p); auto eq=kv.find('=');
        if (eq!=std::string::npos && kv.substr(0,eq)==k) return kv.substr(eq+1);
        p=e+1;
    } return "";
}
static std::string safe_name(const std::string& n) {
    std::string r;
    for (char c : n) if (c!='/'&&c!='\\'&&(unsigned char)c>=32) r+=c;
    return r.empty()?"file":r;
}

static void scan_dir(const std::string& dir, std::vector<std::string>& out, int depth) {
    if (depth > 6) return;
    DIR* d = opendir(dir.c_str());
    if (!d) return;
    dirent* e;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        std::string name = e->d_name;
        std::string full = dir + "/" + name;
        struct stat st;
        if (stat(full.c_str(), &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            scan_dir(full, out, depth + 1);
        } else {
            std::string lower = name;
            for (auto& ch : lower) ch = (char)tolower((unsigned char)ch);
            if (lower.size() >= 4 &&
                (lower.substr(lower.size()-4) == ".jpg" ||
                 lower.substr(lower.size()-4) == ".png")) {
                out.push_back(full);
            }
        }
    }
    closedir(d);
}

static std::vector<std::string> list_photos() {
    std::vector<std::string> out;
    scan_dir(SYS_PHOTO_DIR, out, 0);
    scan_dir(PHOTOS_DIR, out, 0);
    std::sort(out.begin(), out.end());
    return out;
}

static std::string resolve_photo(const std::string& name) {
    if (name.find('/') != std::string::npos) return name;
    auto fs = list_photos();
    for (auto& f : fs) {
        if (f.size() >= name.size() &&
            f.substr(f.size()-name.size()) == name) return f;
    }
    return std::string(PHOTOS_DIR) + "/" + name;
}

static void serve_file_bytes(int fd, const char* path, const char* ctype,
                             const std::string& downloadName) {
    FILE* f = fopen(path,"rb");
    if (!f) { respond(fd,404,"text/plain","not found",9); return; }
    fseek(f,0,SEEK_END); long sz=ftell(f); fseek(f,0,SEEK_SET);
    char h[512]; int k=snprintf(h,sizeof(h),
        "HTTP/1.1 200 OK\r\nContent-Type: %s\r\n"
        "Content-Length: %ld\r\nConnection: close\r\nCache-Control: public, max-age=3600\r\n"
        "Content-Disposition: attachment; filename=\"%s\"\r\n\r\n",
        ctype, sz, downloadName.c_str());
    send_all(fd,h,(size_t)k);
    char buf[16384]; size_t rd;
    while ((rd=fread(buf,1,sizeof(buf),f))>0) send_all(fd,buf,rd);
    fclose(f);
}

static bool copy_file(const std::string& src, const std::string& dst) {
    FILE* in = fopen(src.c_str(), "rb");
    if (!in) return false;
    FILE* out = fopen(dst.c_str(), "wb");
    if (!out) { fclose(in); return false; }
    char buf[16384]; size_t r;
    while ((r = fread(buf, 1, sizeof(buf), in)) > 0) fwrite(buf, 1, r, out);
    fclose(in); fclose(out);
    return true;
}

static void handle(int fd) {
    std::string ln;
    if (!read_line(fd, ln)) { close(fd); return; }
    auto s1 = ln.find(' '); if (s1==std::string::npos) { close(fd); return; }
    auto s2 = ln.find(' ', s1+1); if (s2==std::string::npos) { close(fd); return; }
    std::string method = ln.substr(0, s1);
    std::string target = ln.substr(s1+1, s2-s1-1);
    std::string query;
    auto q = target.find('?');
    if (q != std::string::npos) { query = target.substr(q+1); target = target.substr(0,q); }
    size_t clen = 0;
    while (read_line(fd, ln) && !ln.empty())
        if (ln.rfind("Content-Length:",0)==0) clen = strtoull(ln.c_str()+15,0,10);

    if (method=="GET" && target=="/") {
        respond(fd,200,"text/html; charset=utf-8",UI,sizeof(UI)-1);
    }
    else if (method=="GET" && target=="/state") {
        auto fs = list_photos();
        std::string j = "{\"mode\":\""+g_mode+"\",\"files\":[";
        for (size_t i=0;i<fs.size();++i) {
            if(i) j+=",";
            j += "\"" + fs[i] + "\"";
        }
        j += "]}";
        respond(fd,200,"application/json",j.c_str(),j.size());
    }
    else if (method=="GET" && target=="/logo") {
        serve_file_bytes(fd, ICON_FILE, "image/png", "DARK00004_icon.png");
    }
    else if (method=="GET" && target=="/file") {
        std::string name = urldec(qget(query,"name"));
        std::string p = resolve_photo(name);
        std::string base = p;
        size_t sl = base.find_last_of('/');
        if (sl != std::string::npos) base = base.substr(sl + 1);
        std::string dl = dz_name(base);
        serve_file_bytes(fd, p.c_str(), "application/octet-stream", dl);
    }
    else if (method=="POST" && target=="/keep") {
        std::string name = urldec(qget(query,"name"));
        std::string src = resolve_photo(name);
        std::string base = src;
        size_t sl = base.find_last_of('/');
        if (sl != std::string::npos) base = base.substr(sl + 1);
        std::string dst = std::string(PHOTOS_DIR) + "/" + dz_name(base);
        bool ok = copy_file(src, dst);
        logf("keep: %s -> %s (%s)", src.c_str(), dst.c_str(), ok ? "ok" : "fail");
        std::string j = std::string("{\"ok\":") + (ok ? "true" : "false") + "}";
        respond(fd,200,"application/json",j.c_str(),j.size());
    }
    else if (method=="POST" && target=="/upload") {
        std::string n = safe_name(urldec(qget(query,"name")));
        std::string dst = std::string(PHOTOS_DIR) + "/" + dz_name(n);
        FILE* f = fopen(dst.c_str(),"wb");
        if (!f) { respond(fd,500,"text/plain","cannot open",11); close(fd); return; }
        size_t rem = clen; char buf[16384];
        while (rem>0) {
            size_t w = rem<sizeof(buf)?rem:sizeof(buf);
            ssize_t r = recv(fd,buf,w,0); if (r<=0) break;
            fwrite(buf,1,(size_t)r,f); rem -= (size_t)r;
        }
        fclose(f);
        char m[256]; int k=snprintf(m,sizeof(m),
            "{\"ok\":true,\"name\":\"%s\",\"size\":%zu}", dst.c_str(), clen);
        respond(fd,200,"application/json",m,(size_t)k);
        logf("upload: %s (%zu)", dst.c_str(), clen);
    }
    else if (method=="POST" && target=="/mode") {
        auto m = qget(query,"m");
        set_mode(m.c_str());
        char junk[256]; size_t rem=clen;
        while (rem>0) { size_t w=rem<sizeof(junk)?rem:sizeof(junk);
            ssize_t s=recv(fd,junk,w,0); if (s<=0) break; rem-=(size_t)s; }
        std::string j = "{\"mode\":\""+g_mode+"\"}";
        respond(fd,200,"application/json",j.c_str(),j.size());
    }
    else {
        respond(fd,404,"text/plain","not found",9);
    }
    close(fd);
}

static bool start_server() {
    g_srv = socket(AF_INET, SOCK_STREAM, 0);
    if (g_srv < 0) { logf("socket failed"); return false; }
    int opt = 1;
    setsockopt(g_srv, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    sockaddr_in a{}; a.sin_family = AF_INET; a.sin_port = htons(HTTP_PORT);
    a.sin_addr.s_addr = INADDR_ANY;
    if (bind(g_srv,(sockaddr*)&a,sizeof(a))<0) { logf("bind failed"); return false; }
    listen(g_srv, 8);
    logf("listening :%d", HTTP_PORT);
    return true;
}

static std::string detect_ip() {
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s >= 0) {
        sockaddr_in target{};
        target.sin_family = AF_INET;
        target.sin_port = htons(53);
        target.sin_addr.s_addr = 0x08080808;
        if (connect(s, (sockaddr*)&target, sizeof(target)) == 0) {
            sockaddr_in local{};
            socklen_t len = sizeof(local);
            if (getsockname(s, (sockaddr*)&local, &len) == 0) {
                unsigned char* b = (unsigned char*)&local.sin_addr.s_addr;
                char ipbuf[32];
                snprintf(ipbuf, sizeof(ipbuf), "%u.%u.%u.%u", b[0], b[1], b[2], b[3]);
                close(s);
                return std::string(ipbuf);
            }
        }
        close(s);
    }
    return "192.168.1.100";
}

int main() {
    FILE* bf = fopen(BOOT_LOG, "a");
    if (bf) { fprintf(bf, "=== v6.06 boot ===\n"); fclose(bf); }

    self_heal();
    logf("=== Dark Zone Photo Bridge v6.06 start ===");

    init_video();

    if (!start_server()) { logf("server start failed"); return 1; }

    std::string ip = detect_ip();
    g_url = "http://" + ip + ":" + std::to_string(HTTP_PORT) + "/";
    logf("URL: %s", g_url.c_str());

    build_qr(g_url);

    if (g_videoOk) {
        render_screen();
        present_screen();
        g_dirty = 0;
    } else {
        sendNotification(g_url.c_str());
    }

    sceSysmoduleLoadModule(ORBIS_SYSMODULE_PAD);
    int pad = scePadOpen(ORBIS_VIDEO_USER_MAIN, 0, 0, nullptr);
    logf("pad=%d", pad);

    bool run = true;
    int tick = 0;
    while (run) {
        fd_set fs; FD_ZERO(&fs); FD_SET(g_srv, &fs);
        timeval tv{0, 100000};
        if (select(g_srv+1, &fs, nullptr, nullptr, &tv) > 0 && FD_ISSET(g_srv, &fs)) {
            sockaddr_in ca; socklen_t cl = sizeof(ca);
            int c = accept(g_srv, (sockaddr*)&ca, &cl);
            if (c >= 0) handle(c);
        }
        if (g_dirty) {
            render_screen();
            present_screen();
            g_dirty = 0;
        }
        if (++tick % 600 == 0) {
            rotate_log_if_needed();
        }

        if (pad >= 0) {
            OrbisPadData pd{};
            if (scePadReadState(pad, &pd) == 0) {
                if (pd.buttons & ORBIS_PAD_BUTTON_CROSS)    { set_mode("recv"); }
                else if (pd.buttons & ORBIS_PAD_BUTTON_CIRCLE) { set_mode("send"); }
                else if (pd.buttons & ORBIS_PAD_BUTTON_SQUARE) {
                    if (g_videoOk) { g_dirty = 1; }
                    else sendNotification(g_url.c_str());
                }
                else if (pd.buttons & ORBIS_PAD_BUTTON_TRIANGLE) { run = false; }
                sceKernelUsleep(150000);
            }
        }
    }
    close(g_srv); if (pad>=0) scePadClose(pad);
    logf("=== exit ===");
    return 0;
}
CPP_EOF

# ─────────────────────────────────────── Makefile
RUN cat > Makefile << 'MK_EOF'
.RECIPEPREFIX = >
TITLE      := Dark Zone
VERSION    := 6.06
TITLE_ID   := DARK00004
CONTENT_ID := IV0000-DARK00004_00-DARKZONE00000006

LIBS := -lc -lkernel -lScePad -lSceNet -lSceVideoOut -lSceSysmodule -lc++ -lc++abi
EXTRAFLAGS := -std=c++20

TOOLCHAIN := $(OO_PS4_TOOLCHAIN)
PROJDIR   := $(notdir $(CURDIR))
INTDIR    := $(PROJDIR)/x64/Debug

OBJS := $(INTDIR)/main.o $(INTDIR)/qrcodegen.o

BIN     := $(TOOLCHAIN)/bin/linux
PKGTOOL := $(BIN)/PkgTool.Core
FSELF   := $(BIN)/create-fself
GP4     := $(BIN)/create-gp4
LINKX   := $(TOOLCHAIN)/link.x
CRT1    := $(TOOLCHAIN)/lib/crt1.o

CFLAGS := --target=x86_64-pc-freebsd12-elf -fPIC -funwind-tables -c $(EXTRAFLAGS) \
          -isysroot $(TOOLCHAIN) -isystem $(TOOLCHAIN)/include
CXXFLAGS := $(CFLAGS) -isystem $(TOOLCHAIN)/include/c++/v1 \
            -fno-exceptions -fno-rtti \
            -include /app/compat.h
CFLAGS_C := --target=x86_64-pc-freebsd12-elf -fPIC -funwind-tables -c \
            -isysroot $(TOOLCHAIN) -isystem $(TOOLCHAIN)/include
LDFLAGS := -m elf_x86_64 -pie --script $(LINKX) --eh-frame-hdr \
           -L$(TOOLCHAIN)/lib $(LIBS) $(CRT1)

_unused := $(shell mkdir -p $(INTDIR))

CC := clang
CCX := clang++
LD := ld.lld

all: darkzone.pkg

darkzone.pkg: pkg.gp4
>$(PKGTOOL) pkg_build $< .
>mv $(CONTENT_ID).pkg darkzone.pkg

pkg.gp4: eboot.bin sce_sys/about/right.sprx sce_sys/param.sfo sce_sys/icon0.png sce_module/libc.prx sce_module/libSceFios2.prx
>$(GP4) -out $@ --content-id=$(CONTENT_ID) --files "$^"

sce_sys/param.sfo: Makefile
>$(PKGTOOL) sfo_new $@
>$(PKGTOOL) sfo_setentry $@ APP_TYPE --type Integer --maxsize 4 --value 1
>$(PKGTOOL) sfo_setentry $@ APP_VER --type Utf8 --maxsize 8 --value '$(VERSION)'
>$(PKGTOOL) sfo_setentry $@ ATTRIBUTE --type Integer --maxsize 4 --value 0
>$(PKGTOOL) sfo_setentry $@ CATEGORY --type Utf8 --maxsize 4 --value 'gd'
>$(PKGTOOL) sfo_setentry $@ CONTENT_ID --type Utf8 --maxsize 48 --value '$(CONTENT_ID)'
>$(PKGTOOL) sfo_setentry $@ DOWNLOAD_DATA_SIZE --type Integer --maxsize 4 --value 0
>$(PKGTOOL) sfo_setentry $@ SYSTEM_VER --type Integer --maxsize 4 --value 0
>$(PKGTOOL) sfo_setentry $@ TITLE --type Utf8 --maxsize 128 --value '$(TITLE)'
>$(PKGTOOL) sfo_setentry $@ TITLE_ID --type Utf8 --maxsize 12 --value '$(TITLE_ID)'
>$(PKGTOOL) sfo_setentry $@ VERSION --type Utf8 --maxsize 8 --value '$(VERSION)'

eboot.bin: $(OBJS)
>$(LD) $(OBJS) -o $(INTDIR)/$(PROJDIR).elf $(LDFLAGS)
>$(FSELF) -in=$(INTDIR)/$(PROJDIR).elf -out=$(INTDIR)/$(PROJDIR).oelf --eboot "eboot.bin" --paid 0x3800000000000011

$(INTDIR)/main.o: main.cpp icon_data.h font_data.h qrcodegen.h
>$(CCX) $(CXXFLAGS) -o $@ $<

$(INTDIR)/qrcodegen.o: qrcodegen.c qrcodegen.h
>$(CC) $(CFLAGS_C) -o $@ $<
MK_EOF

# ─────────────────────────────────────── icon0.png + icon_data.h
RUN cat > make_icon.py << 'PY_EOF'
from PIL import Image, ImageDraw, ImageFont
img = Image.new('RGB', (512, 512), (15, 8, 35))
d = ImageDraw.Draw(img)
for r in range(250, 0, -2):
    t = 1 - r/250.0
    col = (int(15 + 100*t), int(8 + 30*t), int(35 + 150*t))
    d.ellipse([256-r, 256-r, 256+r, 256+r], fill=col)
d.ellipse([16, 16, 496, 496], outline=(212, 168, 255), width=6)
try:
    font = ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf', 200)
except Exception:
    font = ImageFont.load_default()
d.text((256, 256), 'DZ', fill=(212, 168, 255), font=font, anchor='mm')
img.save('sce_sys/icon0.png')
print('icon0.png generated')
PY_EOF

RUN mkdir -p sce_sys/about && \
    python3 make_icon.py && \
    xxd -i sce_sys/icon0.png > icon_data.h && \
    head -2 icon_data.h

# ─────────────────────────────────────── runtime QR library (nayuki C)
RUN wget -q -O qrcodegen.h https://raw.githubusercontent.com/nayuki/QR-Code-generator/master/c/qrcodegen.h && \
    wget -q -O qrcodegen.c https://raw.githubusercontent.com/nayuki/QR-Code-generator/master/c/qrcodegen.c && \
    test -s qrcodegen.h && test -s qrcodegen.c && ls -l qrcodegen.*

# ─────────────────────────────────────── bitmap font for framebuffer text
RUN cat > make_font.py << 'PY_EOF'
from PIL import Image, ImageDraw, ImageFont
W, H = 8, 12
try:
    font = ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf', 10)
except Exception:
    try:
        font = ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf', 10)
    except Exception:
        font = ImageFont.load_default()
rows_all = []
for code in range(32, 127):
    ch = chr(code)
    im = Image.new('L', (W, H), 0)
    d = ImageDraw.Draw(im)
    if ch != ' ':
        bbox = d.textbbox((0, 0), ch, font=font)
        w = bbox[2] - bbox[0]; h = bbox[3] - bbox[1]
        ox = (W - w) // 2 - bbox[0]
        oy = (H - h) // 2 - bbox[1]
        d.text((ox, oy), ch, fill=255, font=font)
    rows = []
    for y in range(H):
        b = 0
        for x in range(W):
            if im.getpixel((x, y)) > 100:
                b |= 1 << (7 - x)
        rows.append(b)
    rows_all.append(rows)
with open('font_data.h', 'w') as f:
    f.write('static const unsigned char font8x12[95][12] = {\n')
    for rows in rows_all:
        f.write('  {' + ','.join('0x%02X' % b for b in rows) + '},\n')
    f.write('};\n')
print('font_data.h generated')
PY_EOF

RUN python3 make_font.py && head -5 font_data.h

# ─────────────────────────────────────── mandatory support modules + right.sprx
RUN set -eux; \
    mkdir -p sce_module sce_sys/about; \
    LIBC_SRC=""; FIOS_SRC=""; RIGHT_SRC=""; \
    for d in "${OO_PS4_TOOLCHAIN}/src/modules" "${OO_PS4_TOOLCHAIN}/samples/hello_world/sce_module"; do \
        if [ -z "$LIBC_SRC" ] && [ -f "$d/libc.prx" ]; then LIBC_SRC="$d/libc.prx"; fi; \
        if [ -z "$FIOS_SRC" ] && [ -f "$d/libSceFios2.prx" ]; then FIOS_SRC="$d/libSceFios2.prx"; fi; \
    done; \
    for d in "${OO_PS4_TOOLCHAIN}/samples/hello_world/sce_sys/about" "${OO_PS4_TOOLCHAIN}/sce_sys/about"; do \
        if [ -z "$RIGHT_SRC" ] && [ -f "$d/right.sprx" ]; then RIGHT_SRC="$d/right.sprx"; fi; \
    done; \
    fetch() { \
        out="$1"; shift; \
        for u in "$@"; do \
            if wget -q -O "$out" "$u" && [ -s "$out" ]; then return 0; fi; \
        done; \
        rm -f "$out"; return 1; \
    }; \
    if [ -n "$LIBC_SRC" ]; then cp "$LIBC_SRC" sce_module/libc.prx; else \
        fetch sce_module/libc.prx \
          "https://raw.githubusercontent.com/OpenOrbis/OpenOrbis-PS4-Toolchain/v0.5.4/samples/hello_world/sce_module/libc.prx" \
          "https://raw.githubusercontent.com/OpenOrbis/OpenOrbis-PS4-Toolchain/main/samples/hello_world/sce_module/libc.prx"; \
    fi; \
    if [ -n "$FIOS_SRC" ]; then cp "$FIOS_SRC" sce_module/libSceFios2.prx; else \
        fetch sce_module/libSceFios2.prx \
          "https://raw.githubusercontent.com/OpenOrbis/OpenOrbis-PS4-Toolchain/v0.5.4/samples/hello_world/sce_module/libSceFios2.prx" \
          "https://raw.githubusercontent.com/OpenOrbis/OpenOrbis-PS4-Toolchain/main/samples/hello_world/sce_module/libSceFios2.prx"; \
    fi; \
    if [ -n "$RIGHT_SRC" ]; then cp "$RIGHT_SRC" sce_sys/about/right.sprx; else \
        fetch sce_sys/about/right.sprx \
          "https://raw.githubusercontent.com/OpenOrbis/OpenOrbis-PS4-Toolchain/v0.5.4/samples/hello_world/sce_sys/about/right.sprx" \
          "https://raw.githubusercontent.com/OpenOrbis/OpenOrbis-PS4-Toolchain/main/samples/hello_world/sce_sys/about/right.sprx"; \
    fi; \
    test -s sce_module/libc.prx; \
    test -s sce_module/libSceFios2.prx; \
    test -s sce_sys/about/right.sprx; \
    ls -l sce_module sce_sys/about

# ─────────────────────────────────────── build pkg
RUN make -j

# ─────────────────────────────────────── verify inner PFS contents
RUN set -eux; \
    ls -la /app/*.pkg /app/pkg.gp4 2>&1 || true; \
    test -f darkzone.pkg; \
    rm -rf /tmp/pkgcheck; mkdir -p /tmp/pkgcheck; \
    /opt/orbis/bin/linux/PkgTool.Core pkg_extract darkzone.pkg /tmp/pkgcheck; \
    find /tmp/pkgcheck -type f | sort; \
    find /tmp/pkgcheck -name libc.prx | grep -q .; \
    find /tmp/pkgcheck -name libSceFios2.prx | grep -q .; \
    find /tmp/pkgcheck -name right.sprx | grep -q .; \
    ls -l darkzone.pkg

# ─────────────────────────────────────── preview generator (8 images)
RUN cat > make_preview.py << 'PY_EOF'
import base64, io, os
from PIL import Image, ImageDraw, ImageFont

os.makedirs('/app/preview_imgs', exist_ok=True)

def load_font(size):
    try:
        return ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf', size)
    except Exception:
        return ImageFont.load_default()

colors = [
    ((175,82,222), 'PHOTO 1'),
    ((52,199,89),  'PHOTO 2'),
    ((255,159,10), 'PHOTO 3'),
    ((10,132,255), 'PHOTO 4'),
    ((255,69,58),  'PHOTO 5'),
    ((90,200,250), 'PHOTO 6'),
    ((255,55,95),  'PHOTO 7'),
    ((94,92,230),  'PHOTO 8'),
]

grid_items = []
for i,(rgb,label) in enumerate(colors, 1):
    im = Image.new('RGB', (360,360), rgb)
    d = ImageDraw.Draw(im)
    d.text((180,180), label, fill='white', anchor='mm', font=load_font(52))
    jp = f'/app/preview_imgs/photo_{i}.jpg'
    im.save(jp, 'JPEG', quality=75)
    buf = io.BytesIO(); im.save(buf, 'JPEG', quality=75)
    b64 = 'data:image/jpeg;base64,' + base64.b64encode(buf.getvalue()).decode()
    grid_items.append(
        f'<a href="#"><img src="{b64}"><span>photo_{i}.jpg</span></a>'
    )
grid_html = '\n    '.join(grid_items)

logo = Image.new('RGB', (256,256), (15,8,35))
ld = ImageDraw.Draw(logo)
ld.ellipse([12,12,244,244], outline=(212,168,255), width=8)
ld.text((128,128), 'DZ', fill=(212,168,255), font=load_font(110), anchor='mm')
lbuf = io.BytesIO(); logo.save(lbuf, 'PNG')
logo_b64 = 'data:image/png;base64,' + base64.b64encode(lbuf.getvalue()).decode()

TEMPLATE = r'''<!doctype html>
<html lang="ar" dir="rtl"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
<title>دارك زون — معاينة</title>
<style>
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{font-family:system-ui,-apple-system,"Segoe UI",Tahoma,sans-serif;background:radial-gradient(circle at 50% 0%,#1a0d3a 0%,#0a0618 60%);color:#e8e0f5;margin:0;padding:16px;min-height:100vh;direction:rtl}
html[lang="en"] body{direction:ltr}
[data-lang="ar"] .en{display:none}
[data-lang="en"] .ar{display:none}
.lang-btn{position:fixed;top:12px;left:12px;background:#150c2e;border:1px solid #2a1f3d;color:#d4a8ff;padding:8px 14px;border-radius:20px;font-size:13px;cursor:pointer;font-weight:600;z-index:100}
html[lang="en"] .lang-btn{left:auto;right:12px}
.header{text-align:center;margin-bottom:20px}
.logo{width:96px;height:96px;border-radius:22px;margin:0 auto 12px;display:block;box-shadow:0 0 40px rgba(175,82,222,.6),0 4px 20px rgba(0,0,0,.5);border:2px solid #af52de}
h1{font-size:24px;margin:0 0 4px;color:#d4a8ff;font-weight:800;letter-spacing:.5px}
.subtitle{color:#8a7aa8;font-size:13px;margin:0}
.modes{display:flex;gap:8px;margin-bottom:14px}
.modes button{flex:1;padding:16px 8px;border:2px solid #2a1f3d;border-radius:14px;font-size:15px;background:#150c2e;color:#b8a8d8;cursor:pointer;font-weight:700;transition:all .2s;display:flex;flex-direction:column;align-items:center;gap:4px}
.modes button .en{font-size:11px;opacity:.7;font-weight:500}
.modes button.active{background:linear-gradient(135deg,#af52de,#6a1fbd);color:#fff;border-color:#af52de;box-shadow:0 6px 24px rgba(175,82,222,.5);transform:translateY(-1px)}
#status{padding:14px 16px;border-radius:14px;background:#150c2e;border:1px solid #2a1f3d;margin-bottom:14px;text-align:center;font-size:15px;font-weight:600;transition:all .3s}
.recv #status{background:linear-gradient(135deg,#1f7a4d,#34c759);color:#fff;border-color:#34c759}
.send #status{background:linear-gradient(135deg,#8a5a20,#ff9f0a);color:#fff;border-color:#ff9f0a}
.upload,.browse{display:none}
.recv .browse{display:block}
.send .upload{display:block}
.upload input{display:none}
.upload label{display:block;padding:44px 20px;border:2px dashed #af52de;border-radius:18px;text-align:center;font-size:16px;cursor:pointer;color:#d4a8ff;background:rgba(175,82,222,.08);font-weight:700}
.upload label .en{display:block;font-size:12px;opacity:.7;margin-top:4px;font-weight:500}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(120px,1fr));gap:8px}
.grid a{display:block;text-decoration:none;color:#e8e0f5;background:#150c2e;border:1px solid #2a1f3d;border-radius:10px;overflow:hidden}
.grid img{width:100%;height:120px;object-fit:cover;display:block}
.grid span{display:block;font-size:11px;padding:6px 8px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:#b8a8d8}
.qr-section{background:#150c2e;border:1px solid #2a1f3d;border-radius:14px;padding:16px;margin-top:16px;text-align:center}
.qr-section h3{margin:0 0 12px;font-size:14px;color:#d4a8ff;font-weight:700}
.qr-section h3 .en{display:block;font-size:11px;opacity:.7;font-weight:500;margin-top:2px}
#qrcode{display:inline-block;background:#fff;padding:12px;border-radius:14px;box-shadow:0 4px 20px rgba(175,82,222,.3)}
#qrcode img{display:block;width:200px;height:200px}
.url-text{margin-top:12px;font-size:13px;color:#d4a8ff;font-family:ui-monospace,Menlo,Consolas,monospace;word-break:break-all;background:#0a0618;padding:10px 14px;border-radius:10px;display:inline-block;direction:ltr;border:1px solid #2a1f3d;letter-spacing:.3px;text-align:center}
.url-text .label{display:block;font-size:10px;color:#8a7aa8;margin-bottom:4px;font-family:system-ui,sans-serif;letter-spacing:0}
.url-text .link{color:#d4a8ff;font-weight:700;font-size:14px}
.footer{text-align:center;margin-top:24px;padding-top:20px;border-top:1px solid #2a1f3d;color:#6a5a88;font-size:12px}
.footer p{margin:4px 0}
.brand-footer{font-weight:800;color:#d4a8ff;letter-spacing:1px;font-size:13px;margin-bottom:6px}
.preview-badge{display:inline-block;background:#af52de;color:#fff;padding:4px 12px;border-radius:12px;font-size:11px;font-weight:700;margin-bottom:8px}
</style>
<button class="lang-btn" onclick="toggleLang()">🌐 EN</button>
<div id="root" class="recv">
  <div class="header">
    <div class="preview-badge">معاينة — Preview</div>
    <img src="__LOGO__" class="logo" alt="Dark Zone">
    <h1><span class="ar">دارك زون</span><span class="en">Dark Zone</span></h1>
    <p class="subtitle"><span class="ar">جسر الصور — PS4 Photo Bridge</span><span class="en">Photo Bridge — PS4</span></p>
  </div>
  <div class="modes">
    <button data-mode="recv" class="active"><span class="ar">📥 استقبال</span><span class="en">📥 Receive</span></button>
    <button data-mode="idle"><span class="ar">⏸️ إيقاف</span><span class="en">⏸️ Stop</span></button>
    <button data-mode="send"><span class="ar">📤 إرسال</span><span class="en">📤 Send</span></button>
  </div>
  <div id="status"></div>
  <div class="upload">
    <label for="file">
      <span class="ar">📸 اضغط هنا لاختيار صور من هاتفك</span>
      <span class="en">📸 Tap to pick photos from your phone</span>
    </label>
    <input id="file" type="file" accept="image/*" multiple>
  </div>
  <div class="browse"><div id="grid" class="grid">
    __GRID__
  </div></div>
  <div class="qr-section">
    <h3><span class="ar">رمز QR للاتصال السريع</span><span class="en">Quick-connect QR code</span></h3>
    <div id="qrcode"></div>
    <div class="url-text" id="urltext">
      <span class="label"><span class="ar">الرابط</span><span class="en">URL</span></span>
      <span class="link" id="urllink">—</span>
    </div>
  </div>
  <div class="footer">
    <div class="brand-footer">DARK ZONE</div>
    <p>© 2026 Dark Zone</p>
  </div>
</div>
<script src="https://cdn.jsdelivr.net/npm/qrcode-generator@1.4.4/qrcode.min.js"></script>
<script>
const $=s=>document.querySelector(s),root=$('#root'),status=$('#status');
function applyLang(l){
  document.documentElement.lang=l;
  document.documentElement.dir=l==='ar'?'rtl':'ltr';
  document.body.dataset.lang=l;
  localStorage.setItem('lang',l);
  document.querySelector('.lang-btn').textContent=l==='ar'?'🌐 EN':'🌐 ع';
}
function toggleLang(){ applyLang(document.documentElement.lang==='ar'?'en':'ar'); updateStatus(); }
function statusMsg(mode){
  const lang=document.documentElement.lang;
  if(lang==='en'){
    if(mode==='recv')return '📥 Tap a photo to download it to your phone';
    if(mode==='send')return '📤 Send photos from your phone to PS4';
    return '⏸️ Idle';
  }
  if(mode==='recv')return '📥 اضغط على صورة لتحميلها على هاتفك';
  if(mode==='send')return '📤 أرسل صوراً من هاتفك إلى السوني';
  return '⏸️ التطبيق في وضع الانتظار';
}
let curMode='recv';
function updateStatus(){ status.textContent=statusMsg(curMode); }
document.querySelectorAll('.modes button').forEach(b=>{
  b.onclick=()=>{
    curMode=b.dataset.mode;
    root.className=curMode;
    document.querySelectorAll('.modes button').forEach(x=>x.classList.toggle('active', x.dataset.mode===curMode));
    updateStatus();
  };
});
applyLang(localStorage.getItem('lang')||'ar');
updateStatus();
const PREVIEW_URL = 'http://192.168.1.100:8080/';
$('#urllink').textContent = PREVIEW_URL;
if(window.qrcode){
  try{
    var qr=qrcode(0,'M');
    qr.addData(PREVIEW_URL);
    qr.make();
    $('#qrcode').innerHTML=qr.createImgTag(4,8);
  }catch(e){$('#qrcode').innerHTML='<p>QR error</p>'}
}else{
  $('#qrcode').innerHTML='<p>QR lib not loaded</p>';
}
</script></html>'''

html = (TEMPLATE
    .replace('__LOGO__', logo_b64)
    .replace('__GRID__', grid_html))
with open('/app/preview.html','w',encoding='utf-8') as f:
    f.write(html)
print('preview.html written:', os.path.getsize('/app/preview.html'))
PY_EOF

RUN python3 make_preview.py

RUN set -eux; \
    rm -f /app/preview.zip; \
    zip -j /app/preview.zip /app/preview.html \
        /app/preview_imgs/photo_1.jpg \
        /app/preview_imgs/photo_2.jpg \
        /app/preview_imgs/photo_3.jpg \
        /app/preview_imgs/photo_4.jpg \
        /app/preview_imgs/photo_5.jpg \
        /app/preview_imgs/photo_6.jpg \
        /app/preview_imgs/photo_7.jpg \
        /app/preview_imgs/photo_8.jpg; \
    ls -la /app/preview.zip /app/preview.html

# ─────────────────────────────────────── server.py
RUN cat > server.py << 'PY_EOF'
import http.server, socketserver, os, urllib.parse

PORT = int(os.environ.get("PORT", "8080"))
DIR = "/app"

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if path in ("/", ""):
            pkgs = []
            previews = []
            try:
                for f in sorted(os.listdir(DIR)):
                    if f.endswith(".pkg") or f == "eboot.bin":
                        pkgs.append(f)
                    elif f in ("preview.html", "preview.zip"):
                        previews.append(f)
            except Exception:
                pass
            body = ("<html><body style='font-family:sans-serif;padding:20px;"
                    "background:#0a0618;color:#e8e0f5'>"
                    "<h1 style='color:#d4a8ff'>Dark Zone v6.06</h1>")
            body += "<h2 style='color:#d4a8ff;font-size:16px'>التثبيت — Install</h2>"
            for f in pkgs:
                body += f'<p><a href="/{f}" style="color:#af52de">{f}</a></p>'
            body += "<h2 style='color:#d4a8ff;font-size:16px'>المعاينة — Preview</h2>"
            for f in previews:
                body += f'<p><a href="/{f}" style="color:#af52de">{f}</a></p>'
            body += "</body></html>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body.encode())
        else:
            fname = os.path.basename(path)
            fpath = os.path.join(DIR, fname)
            if os.path.isfile(fpath):
                ctype = "application/octet-stream"
                if fname.endswith(".html"):
                    ctype = "text/html; charset=utf-8"
                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(os.path.getsize(fpath)))
                if fname.endswith((".pkg", ".zip")):
                    self.send_header("Content-Disposition", f'attachment; filename="{fname}"')
                self.end_headers()
                with open(fpath, "rb") as f:
                    while True:
                        c = f.read(65536)
                        if not c: break
                        self.wfile.write(c)
            else:
                self.send_response(404)
                self.end_headers()
    def log_message(self, *a): pass

socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("0.0.0.0", PORT), H) as s:
    s.serve_forever()
PY_EOF

EXPOSE 8080
CMD ["python3", "/app/server.py"]