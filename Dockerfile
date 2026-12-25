FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld make git wget curl ca-certificates python3 python3-pil zip xxd \
    libssl3 libicu70 fonts-dejavu-core \
    && rm -rf /var/lib/apt/lists/*

RUN echo "deb http://archive.ubuntu.com/ubuntu focal main" > /etc/apt/sources.list.d/focal.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends libssl1.1 && \
    rm /etc/apt/sources.list.d/focal.list && \
    rm -rf /var/lib/apt/lists/* && \
    ldconfig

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

RUN cat > main.cpp << 'CPP_EOF'
#include <orbis/libkernel.h>
#include <orbis/Pad.h>

#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/time.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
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
#include "bg_data.h"

#define PHOTOS_DIR "/data/photos"
#define LOG_FILE   "/data/photo_bridge.log"
#define ICON_FILE  "/data/icon0.png"
#define BG_FILE    "/data/bg.jpg"
#define HTTP_PORT  8080

static int         g_srv = -1;
static std::string g_mode = "idle";
static char        g_notif[256] = {0};

static void logf(const char* fmt, ...) {
    FILE* f = fopen(LOG_FILE, "a");
    if (!f) return;
    va_list ap; va_start(ap, fmt); vfprintf(f, fmt, ap); va_end(ap);
    fputc('\n', f); fclose(f);
}

static const char UI[] = R"UI(<!doctype html>
<html lang="ar" dir="rtl"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
<title>دارك زون — جسر الصور</title>
<style>
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{font-family:system-ui,-apple-system,"Segoe UI",Tahoma,sans-serif;background:linear-gradient(rgba(0,0,0,.45),rgba(0,0,0,.7)),url("/bg") center/cover no-repeat fixed;color:#e8e0f5;margin:0;padding:16px;min-height:100vh;direction:rtl}
html[lang="en"] body{direction:ltr}
[data-lang="ar"] .en{display:none}
[data-lang="en"] .ar{display:none}
.lang-btn{position:fixed;top:12px;left:12px;background:#150c2e;border:1px solid #2a1f3d;color:#d4a8ff;padding:8px 14px;border-radius:20px;font-size:13px;cursor:pointer;font-weight:600;z-index:100}
html[lang="en"] .lang-btn{left:auto;right:12px}
.header{text-align:center;margin-bottom:20px}
.logo{width:96px;height:96px;border-radius:22px;margin:0 auto 12px;display:block;box-shadow:0 0 40px rgba(175,82,222,.6),0 4px 20px rgba(0,0,0,.5);border:2px solid #af52de;background:#fff}
h1{font-size:24px;margin:0 0 4px;color:#fff;font-weight:800;letter-spacing:.5px;text-shadow:0 2px 8px rgba(0,0,0,.9)}
.subtitle{color:#d4a8ff;font-size:13px;margin:0;text-shadow:0 1px 4px rgba(0,0,0,.9)}
.modes{display:flex;gap:8px;margin-bottom:14px}
.modes button{flex:1;padding:16px 8px;border:2px solid #2a1f3d;border-radius:14px;font-size:15px;background:rgba(21,12,46,.85);color:#b8a8d8;cursor:pointer;font-weight:700;transition:all .2s;display:flex;flex-direction:column;align-items:center;gap:4px;backdrop-filter:blur(8px)}
.modes button .en{font-size:11px;opacity:.7;font-weight:500}
.modes button.active{background:linear-gradient(135deg,#af52de,#6a1fbd);color:#fff;border-color:#af52de;box-shadow:0 6px 24px rgba(175,82,222,.5);transform:translateY(-1px)}
#status{padding:14px 16px;border-radius:14px;background:rgba(21,12,46,.85);border:1px solid #2a1f3d;margin-bottom:14px;text-align:center;font-size:15px;font-weight:600;transition:all .3s;backdrop-filter:blur(8px)}
.recv #status{background:linear-gradient(135deg,#1f7a4d,#34c759);color:#fff;border-color:#34c759}
.send #status{background:linear-gradient(135deg,#8a5a20,#ff9f0a);color:#fff;border-color:#ff9f0a}
.upload,.browse{display:none}
.recv .upload{display:block}
.send .browse{display:block}
.upload input{display:none}
.upload label{display:block;padding:44px 20px;border:2px dashed #af52de;border-radius:18px;text-align:center;font-size:16px;cursor:pointer;color:#d4a8ff;background:rgba(175,82,222,.15);font-weight:700;transition:all .2s;backdrop-filter:blur(8px)}
.upload label:active{background:rgba(175,82,222,.35);transform:scale(.98)}
.upload label .en{display:block;font-size:12px;opacity:.7;margin-top:4px;font-weight:500}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(120px,1fr));gap:8px}
.grid a{display:block;text-decoration:none;color:#e8e0f5;background:rgba(21,12,46,.85);border:1px solid #2a1f3d;border-radius:10px;overflow:hidden;transition:all .2s;backdrop-filter:blur(8px)}
.grid a:active{transform:scale(.96);border-color:#af52de}
.grid img{width:100%;height:120px;object-fit:cover;display:block}
.grid span{display:block;font-size:11px;padding:6px 8px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:#b8a8d8}
.empty{grid-column:1/-1;text-align:center;padding:48px 20px;color:#b8a8d8;font-size:14px;background:rgba(21,12,46,.85);border:1px dashed #2a1f3d;border-radius:14px;backdrop-filter:blur(8px)}
.qr-section{background:rgba(21,12,46,.85);border:1px solid #2a1f3d;border-radius:14px;padding:16px;margin-top:16px;text-align:center;backdrop-filter:blur(8px)}
.qr-section h3{margin:0 0 12px;font-size:14px;color:#d4a8ff;font-weight:700}
.qr-section h3 .en{display:block;font-size:11px;opacity:.7;font-weight:500;margin-top:2px}
#qrcode{display:inline-block;background:#fff;padding:12px;border-radius:14px;box-shadow:0 4px 20px rgba(175,82,222,.3)}
#qrcode img{display:block;width:200px;height:200px}
.footer{text-align:center;margin-top:24px;padding-top:20px;border-top:1px solid #2a1f3d;color:#d4a8ff;font-size:12px;text-shadow:0 1px 4px rgba(0,0,0,.9)}
.footer p{margin:4px 0}
.brand-footer{font-weight:800;color:#fff;letter-spacing:1px;font-size:13px;margin-bottom:6px;text-shadow:0 1px 4px rgba(0,0,0,.9)}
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
function toggleLang(){ applyLang(document.documentElement.lang==='ar'?'en':'ar'); }
applyLang(localStorage.getItem('lang')||'ar');
async function setMode(m){await fetch('/mode?m='+m,{method:'POST'});poll()}
function statusMsg(mode){
  const lang=document.documentElement.lang;
  if(lang==='en'){
    if(mode==='recv')return '📥 Send photos from your phone to PS4';
    if(mode==='send')return '📤 Tap a photo to download it to your phone';
    return '⏸️ Idle';
  }
  if(mode==='recv')return '📥 أرسل صوراً من هاتفك إلى السوني';
  if(mode==='send')return '📤 اضغط على صورة لتحميلها على هاتفك';
  return '⏸️ التطبيق في وضع الانتظار';
}
async function poll(){
  try{
    const r=await fetch('/state'),j=await r.json();
    root.className=j.mode;
    status.textContent=statusMsg(j.mode);
    if(j.mode==='send'){
      const g=$('#grid');g.innerHTML='';
      if(!j.files.length){
        g.innerHTML='<div class="empty">'+(
          document.documentElement.lang==='en'?'No photos on PS4':'لا توجد صور على السوني')+'</div>';
      }
      for(const f of j.files){
        const a=document.createElement('a');
        a.href='/file?name='+encodeURIComponent(f);a.download=f;
        a.innerHTML='<img src="/file?name='+encodeURIComponent(f)+'" loading="lazy"><span>'+f+'</span>';
        g.appendChild(a);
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
if(window.qrcode){
  try{
    var qr=qrcode(0,'M');
    qr.addData(location.origin);
    qr.make();
    $('#qrcode').innerHTML=qr.createImgTag(4,8);
  }catch(e){$('#qrcode').innerHTML='<p>QR error</p>'}
}
poll();setInterval(poll,1000);
</script></html>)UI";

static void send_all(int fd, const void* b, size_t n) {
    auto* p = (const char*)b;
    while (n) { ssize_t s = send(fd, p, n, 0); if (s <= 0) return; p += s; n -= (size_t)s; }
}
static void respond(int fd, int code, const char* ct, const void* b, size_t n) {
    const char* rs = code==200?"OK":code==404?"Not Found":"Error";
    char h[512]; int k = snprintf(h,sizeof(h),
        "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\n"
        "Connection: close\r\nAccess-Control-Allow-Origin: *\r\n\r\n",
        code, rs, ct, n);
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
static std::vector<std::string> list_photos() {
    std::vector<std::string> r;
    DIR* d = opendir(PHOTOS_DIR);
    if (!d) return r;
    while (dirent* e = readdir(d)) if (e->d_name[0] != '.') r.emplace_back(e->d_name);
    closedir(d); std::sort(r.begin(), r.end()); return r;
}

static void serve_file_bytes(int fd, const char* path, const char* ctype) {
    FILE* f = fopen(path,"rb");
    if (!f) { respond(fd,404,"text/plain","not found",9); return; }
    fseek(f,0,SEEK_END); long sz=ftell(f); fseek(f,0,SEEK_SET);
    char h[300]; int k=snprintf(h,sizeof(h),
        "HTTP/1.1 200 OK\r\nContent-Type: %s\r\n"
        "Content-Length: %ld\r\nConnection: close\r\nCache-Control: public, max-age=3600\r\n\r\n",
        ctype, sz);
    send_all(fd,h,(size_t)k);
    char buf[16384]; size_t rd;
    while ((rd=fread(buf,1,sizeof(buf),f))>0) send_all(fd,buf,rd);
    fclose(f);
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
        for (size_t i=0;i<fs.size();++i) { if(i) j+=","; j+="\""+fs[i]+"\""; }
        j += "]}";
        respond(fd,200,"application/json",j.c_str(),j.size());
    }
    else if (method=="GET" && target=="/logo") {
        serve_file_bytes(fd, ICON_FILE, "image/png");
    }
    else if (method=="GET" && target=="/bg") {
        serve_file_bytes(fd, BG_FILE, "image/jpeg");
    }
    else if (method=="GET" && target=="/file") {
        auto n = safe_name(urldec(qget(query,"name")));
        std::string p = std::string(PHOTOS_DIR)+"/"+n;
        serve_file_bytes(fd, p.c_str(), "application/octet-stream");
    }
    else if (method=="POST" && target=="/upload") {
        auto n = safe_name(urldec(qget(query,"name")));
        std::string p = std::string(PHOTOS_DIR)+"/"+n;
        FILE* f = fopen(p.c_str(),"wb");
        if (!f) { respond(fd,500,"text/plain","cannot open",11); close(fd); return; }
        size_t rem = clen; char buf[16384];
        while (rem>0) {
            size_t w = rem<sizeof(buf)?rem:sizeof(buf);
            ssize_t r = recv(fd,buf,w,0); if (r<=0) break;
            fwrite(buf,1,(size_t)r,f); rem -= (size_t)r;
        }
        fclose(f);
        char m[128]; int k=snprintf(m,sizeof(m),
            "{\"ok\":true,\"name\":\"%s\",\"size\":%zu}",n.c_str(),clen);
        respond(fd,200,"application/json",m,(size_t)k);
        logf("upload: %s (%zu)", n.c_str(), clen);
    }
    else if (method=="POST" && target=="/mode") {
        auto m = qget(query,"m");
        if (m=="recv"||m=="send"||m=="idle") { g_mode=m; logf("mode->%s",m.c_str()); }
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
        inet_pton(AF_INET, "8.8.8.8", &target.sin_addr);
        if (connect(s, (sockaddr*)&target, sizeof(target)) == 0) {
            sockaddr_in local{}; socklen_t len = sizeof(local);
            if (getsockname(s, (sockaddr*)&local, &len) == 0) {
                char buf[32];
                if (inet_ntop(AF_INET, &local.sin_addr, buf, sizeof(buf))) {
                    close(s); return std::string(buf);
                }
            }
        }
        close(s);
    }
    char hostname[256] = {0};
    if (gethostname(hostname, sizeof(hostname)) == 0 && hostname[0]) {
        addrinfo hints{}; hints.ai_family = AF_INET;
        addrinfo* res = nullptr;
        if (getaddrinfo(hostname, nullptr, &hints, &res) == 0 && res) {
            sockaddr_in* sin = (sockaddr_in*)res->ai_addr;
            char buf[32];
            if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) {
                freeaddrinfo(res); return std::string(buf);
            }
            freeaddrinfo(res);
        }
    }
    return "YOUR_PS4_IP";
}

static void write_embedded_icon() {
    FILE* check = fopen(ICON_FILE, "rb");
    if (check) { fclose(check); return; }
    FILE* out = fopen(ICON_FILE, "wb");
    if (out) {
        fwrite(sce_sys_icon0_png, 1, sce_sys_icon0_png_len, out);
        fclose(out);
    }
}

static void write_embedded_bg() {
    FILE* check = fopen(BG_FILE, "rb");
    if (check) { fclose(check); return; }
    FILE* out = fopen(BG_FILE, "wb");
    if (out) {
        fwrite(bg_jpg, 1, bg_jpg_len, out);
        fclose(out);
    }
}

int main() {
    mkdir("/data",0777); mkdir(PHOTOS_DIR,0777);
    write_embedded_icon();
    write_embedded_bg();
    logf("=== Dark Zone Photo Bridge start ===");

    if (!start_server()) { logf("server start failed"); return 1; }

    std::string ip = detect_ip();
    snprintf(g_notif, sizeof(g_notif),
        "Dark Zone — افتح المتصفح: http://%s:%d/", ip.c_str(), HTTP_PORT);
    logf("URL: http://%s:%d/", ip.c_str(), HTTP_PORT);
    sceKernelSendNotificationRequest(0, g_notif, sizeof(g_notif), 0);

    int pad = scePadOpen(-1, 0, 0, nullptr);
    logf("pad=%d", pad);

    bool run = true;
    while (run) {
        fd_set fs; FD_ZERO(&fs); FD_SET(g_srv, &fs);
        timeval tv{0, 100000};
        if (select(g_srv+1, &fs, nullptr, nullptr, &tv) > 0 && FD_ISSET(g_srv, &fs)) {
            sockaddr_in ca; socklen_t cl = sizeof(ca);
            int c = accept(g_srv, (sockaddr*)&ca, &cl);
            if (c >= 0) handle(c);
        }
        if (pad >= 0) {
            OrbisPadData pd{};
            if (scePadReadState(pad, &pd) == 0) {
                if (pd.buttons & ORBIS_PAD_BUTTON_CROSS)    { g_mode = "recv"; logf("mode->recv"); }
                else if (pd.buttons & ORBIS_PAD_BUTTON_CIRCLE) { g_mode = "send"; logf("mode->send"); }
                else if (pd.buttons & ORBIS_PAD_BUTTON_SQUARE) {
                    sceKernelSendNotificationRequest(0, g_notif, sizeof(g_notif), 0);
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

RUN cat > Makefile << 'MK_EOF'
.RECIPEPREFIX = >
TITLE      := Dark Zone
VERSION    := 1.00
TITLE_ID   := BREW00091
CONTENT_ID := IV0000-BREW00091_00-DARKZONE00000001

LIBS := -lc -lkernel -lScePad -lSceNet -lc++ -lc++abi
EXTRAFLAGS := -std=c++20

TOOLCHAIN := $(OO_PS4_TOOLCHAIN)
PROJDIR   := $(notdir $(CURDIR))
INTDIR    := $(PROJDIR)/x64/Debug

OBJS := $(INTDIR)/main.o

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
LDFLAGS := -m elf_x86_64 -pie --script $(LINKX) --eh-frame-hdr \
           -L$(TOOLCHAIN)/lib $(LIBS) $(CRT1)

_unused := $(shell mkdir -p $(INTDIR))

CC := clang
CCX := clang++
LD := ld.lld

all: $(CONTENT_ID).pkg

$(CONTENT_ID).pkg: pkg.gp4
>$(PKGTOOL) pkg_build $< .

pkg.gp4: eboot.bin sce_sys/about/right.sprx sce_sys/param.sfo sce_sys/icon0.png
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

$(INTDIR)/main.o: main.cpp icon_data.h bg_data.h
>$(CCX) $(CXXFLAGS) -o $@ $<
MK_EOF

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
    wget -q -O sce_sys/about/right.sprx \
      https://github.com/OpenOrbis/OpenOrbis-PS4-Toolchain/raw/main/samples/hello_world/sce_sys/about/right.sprx || \
    printf '\x00\x00\x00\x00' > sce_sys/about/right.sprx; \
    python3 make_icon.py && \
    xxd -i sce_sys/icon0.png > icon_data.h && \
    head -2 icon_data.h

# ─────────────────────────────── background: try download, else procedural
RUN cat > make_bg.py << 'BG_EOF'
import os
from PIL import Image, ImageDraw, ImageFont

def load_valid(path):
    try:
        im = Image.open(path); im.verify()
        return Image.open(path).convert('RGB')
    except Exception:
        return None

im = None
for p in ['/app/bg.png','/app/bg.jpg','/app/bg.jpeg','/app/background.png','/app/background.jpg','/app/bg_download.png']:
    if os.path.isfile(p):
        im = load_valid(p)
        if im is not None:
            print('using image file:', p)
            break

if im is None:
    print('no valid image — generating procedural Dark Zone background')
    W,H = 1280,720
    im = Image.new('RGB', (W,H), (0,0,0))
    d = ImageDraw.Draw(im)
    for i in range(-10, 40):
        x = i*90
        shade = 12 + (i % 6) * 7
        d.polygon([(x, H), (x+130, H), (x+420, 0), (x+290, 0)], fill=(shade, shade, shade))
    # vignette
    vg = Image.new('L', (W,H), 0)
    vd = ImageDraw.Draw(vg)
    vd.ellipse([-W//3,-H//2,W+W//3,H+H//2], fill=180)
    vg = Image.eval(vg, lambda v: 255 - v)
    black = Image.new('RGB', (W,H), (0,0,0))
    im = Image.composite(im, black, vg)
    d = ImageDraw.Draw(im)
    try:
        f1 = ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf', 130)
        f2 = ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf', 74)
    except Exception:
        f1 = f2 = ImageFont.load_default()
    d.text((W//2, H//2 - 60), 'DARK', fill=(240,240,240), font=f1, anchor='mm')
    d.text((W//2, H//2 + 90), 'zone', fill=(180,180,180), font=f2, anchor='mm')

im.thumbnail((1280, 1280))
im.save('/app/bg_used.jpg', 'JPEG', quality=82)
print('bg_used saved', im.size)
BG_EOF

RUN set -eux; \
    curl -fL --max-time 45 -A "Mozilla/5.0" -o /app/bg_download.png \
        "https://plain-eeur-prod-public.komododecks.com/202612/25/QUFKu3eyVD590YLtFbqzJ/image.png" \
        || echo "URL download failed — will fall back"; \
    python3 /app/make_bg.py; \
    xxd -i -n bg_jpg /app/bg_used.jpg > /app/bg_data.h; \
    head -2 /app/bg_data.h

# ─────────────────────────────── build pkg
RUN make -j

# ─────────────────────────────── preview generator
RUN cat > make_preview.py << 'PY_EOF'
import base64, io, os
from PIL import Image, ImageDraw, ImageFont

os.makedirs('/app/preview_imgs', exist_ok=True)

def load_font(size):
    try:
        return ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf', size)
    except Exception:
        return ImageFont.load_default()

cols = [((175,82,222), 'PHOTO 1'), ((52,199,89), 'PHOTO 2'), ((255,159,10), 'PHOTO 3')]
b64s = []
for i,(rgb,label) in enumerate(cols, 1):
    im = Image.new('RGB', (360,360), rgb)
    d = ImageDraw.Draw(im)
    d.text((180,180), label, fill='white', anchor='mm', font=load_font(52))
    im.save(f'/app/preview_imgs/photo_{i}.jpg', 'JPEG', quality=75)
    buf = io.BytesIO(); im.save(buf, 'JPEG', quality=75)
    b64s.append('data:image/jpeg;base64,' + base64.b64encode(buf.getvalue()).decode())

logo = Image.new('RGB', (256,256), (15,8,35))
ld = ImageDraw.Draw(logo)
ld.ellipse([12,12,244,244], outline=(212,168,255), width=8)
ld.text((128,128), 'DZ', fill=(212,168,255), font=load_font(110), anchor='mm')
lbuf = io.BytesIO(); logo.save(lbuf, 'PNG')
logo_b64 = 'data:image/png;base64,' + base64.b64encode(lbuf.getvalue()).decode()

bg_im = Image.open('/app/bg_used.jpg')
bg_im.thumbnail((1280,1280))
bbuf = io.BytesIO()
bg_im.save(bbuf, 'JPEG', quality=80)
bg_b64 = 'data:image/jpeg;base64,' + base64.b64encode(bbuf.getvalue()).decode()

TEMPLATE = r'''<!doctype html>
<html lang="ar" dir="rtl"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
<title>دارك زون — معاينة</title>
<style>
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{font-family:system-ui,-apple-system,"Segoe UI",Tahoma,sans-serif;background:linear-gradient(rgba(0,0,0,.45),rgba(0,0,0,.7)),url(__BG__) center/cover no-repeat fixed;color:#e8e0f5;margin:0;padding:16px;min-height:100vh;direction:rtl}
html[lang="en"] body{direction:ltr}
[data-lang="ar"] .en{display:none}
[data-lang="en"] .ar{display:none}
.lang-btn{position:fixed;top:12px;left:12px;background:#150c2e;border:1px solid #2a1f3d;color:#d4a8ff;padding:8px 14px;border-radius:20px;font-size:13px;cursor:pointer;font-weight:600;z-index:100}
html[lang="en"] .lang-btn{left:auto;right:12px}
.header{text-align:center;margin-bottom:20px}
.logo{width:96px;height:96px;border-radius:22px;margin:0 auto 12px;display:block;box-shadow:0 0 40px rgba(175,82,222,.6),0 4px 20px rgba(0,0,0,.5);border:2px solid #af52de;background:#fff}
h1{font-size:24px;margin:0 0 4px;color:#fff;font-weight:800;letter-spacing:.5px;text-shadow:0 2px 8px rgba(0,0,0,.9)}
.subtitle{color:#d4a8ff;font-size:13px;margin:0;text-shadow:0 1px 4px rgba(0,0,0,.9)}
.modes{display:flex;gap:8px;margin-bottom:14px}
.modes button{flex:1;padding:16px 8px;border:2px solid #2a1f3d;border-radius:14px;font-size:15px;background:rgba(21,12,46,.85);color:#b8a8d8;cursor:pointer;font-weight:700;display:flex;flex-direction:column;align-items:center;gap:4px;backdrop-filter:blur(8px)}
.modes button.active{background:linear-gradient(135deg,#af52de,#6a1fbd);color:#fff;border-color:#af52de;box-shadow:0 6px 24px rgba(175,82,222,.5)}
#status{padding:14px 16px;border-radius:14px;background:rgba(21,12,46,.85);border:1px solid #2a1f3d;margin-bottom:14px;text-align:center;font-size:15px;font-weight:600;backdrop-filter:blur(8px)}
.recv #status{background:linear-gradient(135deg,#1f7a4d,#34c759);color:#fff;border-color:#34c759}
.send #status{background:linear-gradient(135deg,#8a5a20,#ff9f0a);color:#fff;border-color:#ff9f0a}
.upload,.browse{display:none}
.recv .upload{display:block}
.send .browse{display:block}
.upload input{display:none}
.upload label{display:block;padding:44px 20px;border:2px dashed #af52de;border-radius:18px;text-align:center;font-size:16px;cursor:pointer;color:#d4a8ff;background:rgba(175,82,222,.15);font-weight:700;backdrop-filter:blur(8px)}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(120px,1fr));gap:8px}
.grid a{display:block;text-decoration:none;color:#e8e0f5;background:rgba(21,12,46,.85);border:1px solid #2a1f3d;border-radius:10px;overflow:hidden;backdrop-filter:blur(8px)}
.grid img{width:100%;height:120px;object-fit:cover;display:block}
.grid span{display:block;font-size:11px;padding:6px 8px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:#b8a8d8}
.qr-section{background:rgba(21,12,46,.85);border:1px solid #2a1f3d;border-radius:14px;padding:16px;margin-top:16px;text-align:center;backdrop-filter:blur(8px)}
.qr-section h3{margin:0 0 12px;font-size:14px;color:#d4a8ff;font-weight:700}
#qrcode{display:inline-block;background:#fff;padding:12px;border-radius:14px}
#qrcode img{display:block;width:200px;height:200px}
.footer{text-align:center;margin-top:24px;padding-top:20px;border-top:1px solid #2a1f3d;color:#d4a8ff;font-size:12px;text-shadow:0 1px 4px rgba(0,0,0,.9)}
.footer p{margin:4px 0}
.brand-footer{font-weight:800;color:#fff;letter-spacing:1px;font-size:13px;margin-bottom:6px;text-shadow:0 1px 4px rgba(0,0,0,.9)}
.preview-badge{display:inline-block;background:#af52de;color:#fff;padding:4px 12px;border-radius:12px;font-size:11px;font-weight:700;margin-bottom:8px}
</style>
<button class="lang-btn" onclick="toggleLang()">🌐 EN</button>
<div id="root" class="send">
  <div class="header">
    <div class="preview-badge">معاينة — Preview</div>
    <img src="__LOGO__" class="logo" alt="Dark Zone">
    <h1><span class="ar">دارك زون</span><span class="en">Dark Zone</span></h1>
    <p class="subtitle"><span class="ar">جسر الصور — PS4 Photo Bridge</span><span class="en">Photo Bridge — PS4</span></p>
  </div>
  <div class="modes">
    <button data-mode="recv"><span class="ar">📥 استقبال</span><span class="en">📥 Receive</span></button>
    <button data-mode="idle"><span class="ar">⏸️ إيقاف</span><span class="en">⏸️ Stop</span></button>
    <button data-mode="send" class="active"><span class="ar">📤 إرسال</span><span class="en">📤 Send</span></button>
  </div>
  <div id="status"></div>
  <div class="upload">
    <label for="file"><span class="ar">📸 اضغط هنا لاختيار صور من هاتفك</span><span class="en">📸 Tap to pick photos from your phone</span></label>
    <input id="file" type="file" accept="image/*" multiple>
  </div>
  <div class="browse"><div id="grid" class="grid">
    <a href="#"><img src="__P1__"><span>photo_1.jpg</span></a>
    <a href="#"><img src="__P2__"><span>photo_2.jpg</span></a>
    <a href="#"><img src="__P3__"><span>photo_3.jpg</span></a>
  </div></div>
  <div class="qr-section">
    <h3><span class="ar">رمز QR للاتصال السريع</span><span class="en">Quick-connect QR code</span></h3>
    <div id="qrcode"></div>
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
    if(mode==='recv')return '📥 Send photos from your phone to PS4';
    if(mode==='send')return '📤 Tap a photo to download it to your phone';
    return '⏸️ Idle';
  }
  if(mode==='recv')return '📥 أرسل صوراً من هاتفك إلى السوني';
  if(mode==='send')return '📤 اضغط على صورة لتحميلها على هاتفك';
  return '⏸️ التطبيق في وضع الانتظار';
}
let curMode='send';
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
if(window.qrcode){
  try{
    var qr=qrcode(0,'M');
    qr.addData('http://192.168.1.100:8080/');
    qr.make();
    $('#qrcode').innerHTML=qr.createImgTag(4,8);
  }catch(e){$('#qrcode').innerHTML='<p>QR error</p>'}
}
</script></html>'''

html = (TEMPLATE
    .replace('__LOGO__', logo_b64)
    .replace('__P1__', b64s[0])
    .replace('__P2__', b64s[1])
    .replace('__P3__', b64s[2])
    .replace('__BG__', bg_b64))
with open('/app/preview.html','w',encoding='utf-8') as f:
    f.write(html)
print('preview.html written:', os.path.getsize('/app/preview.html'))
PY_EOF

RUN python3 make_preview.py

RUN set -eux; \
    rm -f /app/preview.zip; \
    zip -j /app/preview.zip /app/preview.html /app/preview_imgs/photo_1.jpg /app/preview_imgs/photo_2.jpg /app/preview_imgs/photo_3.jpg; \
    ls -la /app/preview.zip /app/preview.html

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
                    "<h1 style='color:#d4a8ff'>Dark Zone</h1>")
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