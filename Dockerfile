FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld make git wget ca-certificates python3 curl xxd \
    libssl3 \
    && rm -rf /var/lib/apt/lists/*

# OpenOrbis PS4 Toolchain — prebuilt release (binaries + headers + libs)
RUN set -e; \
    for URL in \
      https://github.com/OpenOrbis/OpenOrbis-PS4-Toolchain/releases/download/v0.5.4/toolchain-llvm-18.tar.gz \
      https://github.com/OpenOrbis/OpenOrbis-PS4-Toolchain/releases/download/v0.5.4/OpenOrbis-PS4-Toolchain.tar.gz \
      https://github.com/OpenOrbis/OpenOrbis-PS4-Toolchain/releases/download/v0.5.4/toolchain.tar.gz \
      https://github.com/OpenOrbis/OpenOrbis-PS4-Toolchain/releases/latest/download/toolchain-llvm-18.tar.gz ; \
    do \
      echo "trying $URL" ; \
      if wget -q -O /tmp/orbis.tar.gz "$URL"; then \
        if tar -tzf /tmp/orbis.tar.gz >/dev/null 2>&1; then \
          echo "downloaded: $URL" ; break ; \
        fi ; \
      fi ; \
    done ; \
    mkdir -p /opt/orbis ; \
    tar -xzf /tmp/orbis.tar.gz -C /opt/orbis --strip-components=1 ; \
    rm /tmp/orbis.tar.gz ; \
    chmod +x /opt/orbis/bin/linux/* ; \
    ls /opt/orbis/bin/linux/PkgTool.Core ; \
    ls /opt/orbis/bin/linux/create-fself ; \
    ls /opt/orbis/include/sys/types.h

ENV OO_PS4_TOOLCHAIN=/opt/orbis
WORKDIR /app

# ─────────────────────────────────────── main.cpp
RUN cat > main.cpp << 'CPP_EOF'
#include <orbis/libkernel.h>
#include <orbis/Pad.h>
#include <orbis/SystemService.h>
#include <orbis/Net.h>

#include <sys/socket.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <netinet/in.h>
#include <net/if.h>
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

#define PHOTOS_DIR "/data/photos"
#define LOG_FILE   "/data/photo_bridge.log"
#define HTTP_PORT  8080

static int         g_srv = -1;
static std::string g_mode = "idle";
static char        g_ip[64] = "0.0.0.0";

static void logf(const char* fmt, ...) {
    FILE* f = fopen(LOG_FILE, "a");
    if (!f) return;
    va_list ap; va_start(ap, fmt); vfprintf(f, fmt, ap); va_end(ap);
    fputc('\n', f); fclose(f);
}

static const char UI[] = R"UI(<!doctype html>
<html lang="ar" dir="rtl"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
<title>Photo Bridge</title>
<style>
*{box-sizing:border-box}body{font-family:system-ui,sans-serif;background:#0d0d0d;color:#eee;margin:0;padding:16px;min-height:100vh}
h1{font-size:18px;margin:0 0 12px;color:#888;font-weight:500}
.modes{display:flex;gap:6px;margin-bottom:12px}
.modes button{flex:1;padding:14px 8px;border:0;border-radius:10px;font-size:14px;background:#1a1a1a;color:#ccc;cursor:pointer;font-weight:600}
.modes button.active{background:#0a84ff;color:#fff}
#status{padding:14px;border-radius:10px;background:#1a1a1a;margin-bottom:14px;text-align:center;font-size:15px;font-weight:600}
.recv #status{background:#1f7a4d;color:#fff}.send #status{background:#8a5a20;color:#fff}
.upload,.browse{display:none}.recv .upload{display:block}.send .browse{display:block}
.upload input{display:none}.upload label{display:block;padding:32px 16px;border:2px dashed #333;border-radius:12px;text-align:center;font-size:16px;cursor:pointer;color:#aaa}
.upload label:active{background:#1a1a1a}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(110px,1fr));gap:6px}
.grid a{display:block;text-decoration:none;color:#eee;background:#1a1a1a;border-radius:8px;overflow:hidden}
.grid img{width:100%;height:110px;object-fit:cover;display:block}
.grid span{display:block;font-size:10px;padding:4px 6px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:#888}
.empty{grid-column:1/-1;text-align:center;padding:32px;color:#555}
</style>
<div id="root">
<h1>PS4 Photo Bridge</h1>
<div class="modes">
<button data-mode="recv">استلام</button>
<button data-mode="idle">إيقاف</button>
<button data-mode="send">إرسال</button>
</div>
<div id="status">جاري التحقق…</div>
<div class="upload"><label for="file">📸 اضغط لإرسال صورة للسوني</label><input id="file" type="file" accept="image/*" multiple></div>
<div class="browse"><div id="grid" class="grid"></div></div>
</div>
<script>
const $=s=>document.querySelector(s),root=$('#root'),status=$('#status');
async function setMode(m){await fetch('/mode?m='+m,{method:'POST'});poll()}
async function poll(){
try{
const r=await fetch('/state'),j=await r.json();
root.className=j.mode;
if(j.mode==='recv')status.textContent='📤 أرسل صورة من جوالك للسوني';
else if(j.mode==='send')status.textContent='📥 اضغط صورة لتنزيلها على الجوال';
else status.textContent='⏸️ في وضع الانتظار';
if(j.mode==='send'){
const g=$('#grid');g.innerHTML='';
if(!j.files.length)g.innerHTML='<div class="empty">لا توجد صور</div>';
for(const f of j.files){
const a=document.createElement('a');
a.href='/file?name='+encodeURIComponent(f);a.download=f;
a.innerHTML='<img src="/file?name='+encodeURIComponent(f)+'" loading="lazy"><span>'+f+'</span>';
g.appendChild(a);}
}
}catch(e){status.textContent='⚠️ انقطع الاتصال'}
}
document.querySelectorAll('.modes button').forEach(b=>{
b.onclick=()=>setMode(b.dataset.mode);
b.classList.toggle('active',b.dataset.mode==='idle');
});
$('#file').onchange=async e=>{
const files=e.target.files;let done=0;
for(const f of files){
status.textContent=`📤 إرسال ${done+1}/${files.length}…`;
const r=await fetch('/upload?name='+encodeURIComponent(f.name),{method:'POST',body:f});
if(r.ok)done++;}
status.textContent=`✅ تم إرسال ${done} صورة`;
e.target.value='';
};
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
    else if (method=="GET" && target=="/file") {
        auto n = safe_name(urldec(qget(query,"name")));
        std::string p = std::string(PHOTOS_DIR)+"/"+n;
        FILE* f = fopen(p.c_str(),"rb");
        if (!f) { respond(fd,404,"text/plain","not found",9); close(fd); return; }
        fseek(f,0,SEEK_END); long sz=ftell(f); fseek(f,0,SEEK_SET);
        char h[256]; int k=snprintf(h,sizeof(h),
            "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
            "Content-Length: %ld\r\nConnection: close\r\n\r\n", sz);
        send_all(fd,h,(size_t)k);
        char buf[16384]; size_t rd;
        while ((rd=fread(buf,1,sizeof(buf),f))>0) send_all(fd,buf,rd);
        fclose(f);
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

static void detect_ip() {
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return;
    for (const char* iface : {"eth0", "wlan0"}) {
        ifreq ifr{}; strncpy(ifr.ifr_name, iface, IFNAMSIZ-1);
        if (ioctl(s, SIOCGIFADDR, &ifr) == 0) {
            sockaddr_in* a = (sockaddr_in*)&ifr.ifr_addr;
            strncpy(g_ip, inet_ntoa(a->sin_addr), sizeof(g_ip)-1);
            break;
        }
    }
    close(s);
}

int main() {
    mkdir("/data",0777); mkdir(PHOTOS_DIR,0777);
    logf("=== start ===");
    detect_ip();
    logf("ip=%s", g_ip);

    if (!start_server()) { logf("server start failed"); return 1; }

    int pad = scePadOpen(-1, 0, 0);
    char url[80];
    snprintf(url, sizeof(url), "http://%s:%d/", g_ip, HTTP_PORT);
    logf("URL: %s", url);

    bool run = true;
    while (run) {
        fd_set fs; FD_ZERO(&fs); FD_SET(g_srv, &fs);
        timeval tv{0,100000};
        if (select(g_srv+1, &fs, nullptr, nullptr, &tv) > 0 &&
            FD_ISSET(g_srv, &fs)) {
            sockaddr_in ca; socklen_t cl=sizeof(ca);
            int c = accept(g_srv,(sockaddr*)&ca,&cl);
            if (c >= 0) handle(c);
        }
        if (pad >= 0) {
            ScePadData pd{};
            if (scePadReadState(pad,&pd) > 0) {
                if (pd.buttons & SCE_PAD_BUTTON_CROSS)    { if (g_mode!="recv") { g_mode="recv"; logf("mode->recv"); } }
                else if (pd.buttons & SCE_PAD_BUTTON_CIRCLE) { if (g_mode!="send") { g_mode="send"; logf("mode->send"); } }
                else if (pd.buttons & SCE_PAD_BUTTON_SQUARE) { sceSystemServiceLaunchWebBrowser(url); }
                else if (pd.buttons & SCE_PAD_BUTTON_TRIANGLE) { run = false; }
                usleep(150000);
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
TITLE      := Photo Bridge
VERSION    := 1.00
TITLE_ID   := BREW00091
CONTENT_ID := IV0000-BREW00091_00-PHOTOBRIDGE0001

LIBS := -lc -lkernel -lPad -lSystemService -lNet
EXTRAFLAGS := -std=c++20

ASSETS :=
LIBMODULES :=

TOOLCHAIN := $(OO_PS4_TOOLCHAIN)
PROJDIR   := $(notdir $(CURDIR))
INTDIR    := $(PROJDIR)/x64/Debug

OBJS := $(INTDIR)/main.o

CFLAGS := --target=x86_64-pc-freebsd12-elf -fPIC -funwind-tables -c $(EXTRAFLAGS) \
          -isysroot $(TOOLCHAIN) -isystem $(TOOLCHAIN)/include
CXXFLAGS := $(CFLAGS) -isystem $(TOOLCHAIN)/include/c++/v1 -fno-exceptions -fno-rtti
LDFLAGS := -m elf_x86_64 -pie --script $(TOOLCHAIN)/link.x --eh-frame-hdr \
           -L$(TOOLCHAIN)/lib $(LIBS) $(TOOLCHAIN)/lib/crt1.o

_unused := $(shell mkdir -p $(INTDIR))

UNAME_S := $(shell uname -s)
ifeq ($(UNAME_S),Linux)
  CC := clang
  CCX := clang++
  LD := ld.lld
  CDIR := linux
endif

all: $(CONTENT_ID).pkg

$(CONTENT_ID).pkg: pkg.gp4
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core pkg_build $< .

pkg.gp4: eboot.bin sce_sys/about/right.sprx sce_sys/param.sfo sce_sys/icon0.png $(LIBMODULES) $(ASSETS)
	$(TOOLCHAIN)/bin/$(CDIR)/create-gp4 -out $@ --content-id=$(CONTENT_ID) --files "$^"

sce_sys/param.sfo: Makefile
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_new $@
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_setentry $@ APP_TYPE --type Integer --maxsize 4 --value 1
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_setentry $@ APP_VER --type Utf8 --maxsize 8 --value '$(VERSION)'
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_setentry $@ ATTRIBUTE --type Integer --maxsize 4 --value 0
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_setentry $@ CATEGORY --type Utf8 --maxsize 4 --value 'gd'
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_setentry $@ CONTENT_ID --type Utf8 --maxsize 48 --value '$(CONTENT_ID)'
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_setentry $@ DOWNLOAD_DATA_SIZE --type Integer --maxsize 4 --value 0
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_setentry $@ SYSTEM_VER --type Integer --maxsize 4 --value 0
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_setentry $@ TITLE --type Utf8 --maxsize 128 --value '$(TITLE)'
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_setentry $@ TITLE_ID --type Utf8 --maxsize 12 --value '$(TITLE_ID)'
	$(TOOLCHAIN)/bin/$(CDIR)/PkgTool.Core sfo_setentry $@ VERSION --type Utf8 --maxsize 8 --value '$(VERSION)'

eboot.bin: $(OBJS)
	$(LD) $(OBJS) -o $(INTDIR)/$(PROJDIR).elf $(LDFLAGS)
	$(TOOLCHAIN)/bin/$(CDIR)/create-fself \
	    -in=$(INTDIR)/$(PROJDIR).elf \
	    -out=$(INTDIR)/$(PROJDIR).oelf \
	    --eboot "eboot.bin" \
	    --paid 0x3800000000000011

$(INTDIR)/main.o: main.cpp
	$(CCX) $(CXXFLAGS) -o $@ $<
MK_EOF

# ─────────────────────────────────────── sce_sys assets
RUN mkdir -p sce_sys/about && \
    printf '\x00\x00\x00\x00' > sce_sys/about/right.sprx && \
    python3 -c "import base64; open('sce_sys/icon0.png','wb').write(base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='))"

# ─────────────────────────────────────── build
RUN make -j

# ─────────────────────────────────────── server.py
RUN cat > server.py << 'PY_EOF'
import http.server, socketserver, os, urllib.parse

PORT = int(os.environ.get("PORT", "8080"))
DIR = "/app"

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if path in ("/", ""):
            files = []
            try:
                for f in sorted(os.listdir(DIR)):
                    if f.endswith(".pkg") or f == "eboot.bin":
                        files.append(f)
            except Exception:
                pass
            body = "<html><body style='font-family:sans-serif;padding:20px;background:#111;color:#eee'>"
            body += "<h1>Photo Bridge build</h1>"
            for f in files:
                body += f'<p><a href="/{f}" style="color:#0a84ff">{f}</a></p>'
            body += "</body></html>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body.encode())
        else:
            fname = os.path.basename(path)
            fpath = os.path.join(DIR, fname)
            if os.path.isfile(fpath):
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(os.path.getsize(fpath)))
                self.send_header("Content-Disposition", f'attachment; filename="{fname}"')
                self.end_headers()
                with open(fpath, "rb") as f:
                    while chunk := f.read(65536):
                        self.wfile.write(chunk)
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