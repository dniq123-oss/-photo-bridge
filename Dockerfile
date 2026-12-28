FROM ubuntu:22.04
SHELL ["/bin/bash", "-c"]
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld make git wget ca-certificates python3 zip \
    && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    wget -q -O /tmp/orbis.tar.gz \
      https://github.com/OpenOrbis/OpenOrbis-PS4-Toolchain/releases/download/v0.5.4/toolchain-llvm-18.tar.gz; \
    mkdir -p /tmp/x; tar -xzf /tmp/orbis.tar.gz -C /tmp/x; \
    ROOT=$(find /tmp/x -path '*/include/orbis/libkernel.h' | head -1 | xargs -r dirname | xargs -r dirname | xargs -r dirname); \
    mkdir -p /opt/orbis; cp -a "$ROOT"/. /opt/orbis/; \
    chmod +x /opt/orbis/bin/linux/* 2>/dev/null || true; \
    rm -rf /tmp/x /tmp/orbis.tar.gz

RUN git clone --depth 1 https://github.com/GoldHEN/GoldHEN_Plugins_SDK /opt/GoldHEN_SDK

ENV OO_PS4_TOOLCHAIN=/opt/orbis
ENV GOLDHEN_SDK=/opt/GoldHEN_SDK
WORKDIR /app

RUN set -eux; \
    mkdir -p /opt/sdk_libs; \
    CRT_C=$(find /opt/GoldHEN_SDK -name 'crtprx.c' | head -1); \
    clang --target=x86_64-pc-freebsd12-elf -fPIC -funwind-tables -O2 -std=c11 \
          -isysroot /opt/orbis -I/opt/orbis/include -I/opt/GoldHEN_SDK/include \
          -c "$CRT_C" -o /opt/sdk_libs/crtprx.o; \
    ls -la /opt/sdk_libs/crtprx.o

RUN python3 - << 'PYEOF'
import pathlib
ROOT = pathlib.Path("/app/dz"); SRC = ROOT / "src"
SRC.mkdir(parents=True, exist_ok=True)

(SRC / "compat.h").write_text(r'''#pragma once
#include <stdint.h>
#include <stdio.h>
#include <ctype.h>
#include <stdlib.h>
#include <time.h>
#ifdef __cplusplus
extern "C" {
#endif
struct __locale_struct;
typedef struct __locale_struct *locale_t;
static inline int isascii(int c) { return (c & ~0x7f) == 0; }
FILE *fdopen(int fd, const char *mode);
struct timespec;
int nanosleep(const struct timespec *req, struct timespec *rem);
static inline int isalpha_l (int c, locale_t l) { (void)l; return isalpha(c);  }
static inline int isalnum_l (int c, locale_t l) { (void)l; return isalnum(c);  }
static inline int isdigit_l (int c, locale_t l) { (void)l; return isdigit(c);  }
static inline int isxdigit_l(int c, locale_t l) { (void)l; return isxdigit(c); }
static inline int tolower_l (int c, locale_t l) { (void)l; return tolower(c);  }
static inline int toupper_l (int c, locale_t l) { (void)l; return toupper(c);  }
static inline int isspace_l (int c, locale_t l) { (void)l; return isspace(c);  }
static inline int isupper_l (int c, locale_t l) { (void)l; return isupper(c);  }
static inline int islower_l (int c, locale_t l) { (void)l; return islower(c);  }
static inline int isprint_l (int c, locale_t l) { (void)l; return isprint(c);  }
static inline int ispunct_l (int c, locale_t l) { (void)l; return ispunct(c);  }
static inline int isgraph_l (int c, locale_t l) { (void)l; return isgraph(c);  }
static inline int iscntrl_l (int c, locale_t l) { (void)l; return iscntrl(c);  }
static inline int isblank_l (int c, locale_t l) { (void)l; return (c==' '||c=='\t'); }
#ifdef __cplusplus
}
#endif
''')

(SRC / "main.cpp").write_text(r'''#include <stdint.h>
#include <string.h>
#include <stdio.h>
#include <orbis/libkernel.h>

// ─── notification — نستخدم OrbisNotificationRequest الرسمي من SDK ───
static void notify(const char* msg) {
    OrbisNotificationRequest req;
    memset(&req, 0, sizeof(req));
    strncpy(req.message, msg, sizeof(req.message) - 1);
    req.messageLength = (int32_t)strlen(req.message);
    sceKernelSendNotificationRequest(0, &req, sizeof(req), 0);
}

static void logMsg(const char* msg) {
    FILE* f = fopen("/data/darkzone.log", "a");
    if (f) { fprintf(f, "%s\n", msg); fclose(f); }
}

// ─── main logic ───
static void diagnoseModules() {
    logMsg("=== diagnoseModules ===");
    
    OrbisKernelModule handles[256];
    memset(handles, 0, sizeof(handles));
    size_t actual_count = 0;
    
    int32_t ret = sceKernelGetModuleList(handles, 256, &actual_count);
    
    char buf[256];
    snprintf(buf, sizeof(buf), "sceKernelGetModuleList: ret=%d count=%zu", ret, actual_count);
    logMsg(buf);
    
    if (ret < 0 || actual_count == 0 || actual_count > 256) {
        logMsg("can't continue - bad module list");
        return;
    }
    
    for (size_t i = 0; i < actual_count; i++) {
        OrbisKernelModuleInfo info;
        memset(&info, 0, sizeof(info));
        
        int32_t r = sceKernelGetModuleInfo(handles[i], &info);
        
        if (r < 0) {
            snprintf(buf, sizeof(buf), "handle 0x%08x: getInfo ret=%d", 
                     (uint32_t)handles[i], r);
            logMsg(buf);
            continue;
        }
        
        // Scan raw bytes for "eboot" or "GTA"
        const uint8_t* raw = (const uint8_t*)&info;
        int eboot_offset = -1;
        for (size_t off = 0; off < sizeof(info) - 5; off++) {
            if (memcmp(raw + off, "eboot", 5) == 0) {
                eboot_offset = (int)off;
                break;
            }
        }
        
        int gta_offset = -1;
        for (size_t off = 0; off < sizeof(info) - 4; off++) {
            if (memcmp(raw + off, "GTA", 3) == 0) {
                gta_offset = (int)off;
                break;
            }
        }
        
        if (eboot_offset >= 0 || gta_offset >= 0) {
            char* name = (char*)raw + (eboot_offset >= 0 ? eboot_offset : gta_offset);
            snprintf(buf, sizeof(buf), 
                     "*** FOUND: handle=0x%08x, name=%.64s", 
                     (uint32_t)handles[i], name);
            logMsg(buf);
            
            // Dump full struct as hex (first 512 bytes)
            logMsg("--- module info (first 512 bytes) ---");
            for (size_t i2 = 0; i2 < sizeof(info) && i2 < 512; i2 += 16) {
                char hexline[128] = {0};
                for (size_t j = 0; j < 16 && (i2+j) < sizeof(info); j++) {
                    char hex[4];
                    snprintf(hex, sizeof(hex), "%02x ", raw[i2+j]);
                    strncat(hexline, hex, sizeof(hexline) - strlen(hexline) - 1);
                }
                snprintf(buf, sizeof(buf), "off %04zx: %s", i2, hexline);
                logMsg(buf);
            }
            
            // Dump candidate pointers
            logMsg("--- candidate 8-byte values ---");
            for (size_t off = 0; off + 8 <= sizeof(info) && off < 256; off += 8) {
                uint64_t val = *(uint64_t*)(raw + off);
                if (val != 0 && val >= 0x400000 && val < 0x100000000) {
                    snprintf(buf, sizeof(buf), "off %02zx: 0x%016llx", off, 
                             (unsigned long long)val);
                    logMsg(buf);
                }
            }
            
            notify("eboot found - see log");
            return;
        }
    }
    
    logMsg("no eboot module found");
    notify("no eboot in module list");
}

extern "C" int module_start(size_t args, const void* argp) {
    (void)args; (void)argp;
    
    logMsg("=== module_start ===");
    notify("DARK ZONE Loaded");
    
    diagnoseModules();
    
    logMsg("=== module_start end ===");
    return 0;
}

extern "C" int module_stop(size_t args, const void* argp) {
    (void)args; (void)argp;
    logMsg("=== module_stop ===");
    return 0;
}
''')

(ROOT / "Makefile").write_text(r'''TARGET := darkzone
BUILD := build
OBJ_DIR := $(BUILD)/obj
OUT_ELF := $(BUILD)/$(TARGET).elf
OUT_OELF := $(BUILD)/$(TARGET).oelf
OUT_PRX := $(BUILD)/$(TARGET).prx
TOOLCHAIN := /opt/orbis
SDK_LIBS := /opt/sdk_libs
SRCS := src/main.cpp
OBJS := $(patsubst src/%.cpp,$(OBJ_DIR)/%.o,$(SRCS))
CXXFLAGS := --target=x86_64-pc-freebsd12-elf -fPIC -funwind-tables -O2 -std=c++17 \
            -fno-exceptions -fno-rtti -fno-threadsafe-statics \
            -isysroot $(TOOLCHAIN) \
            -I$(TOOLCHAIN)/include -I$(TOOLCHAIN)/include/c++/v1 \
            -I/opt/GoldHEN_SDK/include -Isrc -include src/compat.h
LDFLAGS := -m elf_x86_64 -pie --script $(TOOLCHAIN)/link.x --eh-frame-hdr \
           -L$(TOOLCHAIN)/lib -L$(SDK_LIBS) $(SDK_LIBS)/crtprx.o \
           $(TOOLCHAIN)/lib/libc++.a $(TOOLCHAIN)/lib/libc++abi.a \
           -lc -lkernel -lSceLibcInternal -lScePad
all: $(OUT_PRX)
$(OBJ_DIR)/%.o: src/%.cpp
	@mkdir -p $(dir $@)
	clang++ $(CXXFLAGS) -c $< -o $@
$(OUT_ELF): $(OBJS)
	@mkdir -p $(dir $@)
	ld.lld $(OBJS) -o $@ $(LDFLAGS)
$(OUT_PRX): $(OUT_ELF)
	$(TOOLCHAIN)/bin/linux/create-fself -in=$(OUT_ELF) -out=$(OUT_OELF) --lib=$(OUT_PRX) --paid 0x3800000000000011
clean:
	rm -rf $(BUILD)
''')
print("OK -> /app/dz")
PYEOF

RUN cd /app/dz && make -j 2>&1 | tee /tmp/build.log; test -f /app/dz/build/darkzone.prx

RUN set -eux; \
    mkdir -p /app/out/DARKZONE; \
    cp /app/dz/build/darkzone.prx /app/out/DARKZONE/darkzone.sprx; \
    cd /app/out && zip -r /app/DARKZONE.zip DARKZONE; \
    ls -la /app/DARKZONE.zip

RUN cat > /app/server.py << 'PYEOF'
import http.server, socketserver, os
PORT = int(os.environ.get("PORT", "8080"))
ZIP = "/app/DARKZONE.zip"
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/", ""):
            self.send_response(200); self.send_header("Content-Type","text/html"); self.end_headers()
            self.wfile.write(b"<h1>DARK ZONE</h1><a href='/dl'>Download</a>")
        elif self.path == "/dl":
            if not os.path.isfile(ZIP): self.send_response(404); self.end_headers(); return
            self.send_response(200); self.send_header("Content-Type","application/zip")
            self.send_header("Content-Length", str(os.path.getsize(ZIP)))
            self.send_header("Content-Disposition", "attachment; filename=DARKZONE.zip"); self.end_headers()
            with open(ZIP, "rb") as f:
                while True:
                    c = f.read(65536)
                    if not c: break
                    self.wfile.write(c)
        else:
            self.send_response(404); self.end_headers()
    def log_message(self, *a): pass
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("0.0.0.0", PORT), H) as s: s.serve_forever()
PYEOF
EXPOSE 8080
CMD ["python3", "/app/server.py"]