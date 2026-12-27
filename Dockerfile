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

// ─── notification ───
struct OrbisNotify {
    uint32_t type;
    uint32_t reqId;
    char     message[1024];
    uint32_t messageLength;
    uint32_t pad[4];
};

static void notify(const char* msg) {
    OrbisNotify req;
    memset(&req, 0, sizeof(req));
    strncpy(req.message, msg, sizeof(req.message) - 1);
    req.messageLength = (uint32_t)strlen(req.message);
    sceKernelSendNotificationRequest(0, &req, sizeof(req), 0);
}

static void logMsg(const char* msg) {
    FILE* f = fopen("/data/darkzone.log", "a");
    if (f) { fprintf(f, "%s\n", msg); fclose(f); }
}

// ─── module info structures (generous size, safe) ───
struct ModuleInfoBuf {
    uint8_t raw[4096];
};

// Kernel syscalls
extern "C" int sceKernelGetModuleList(uint32_t* handles, uint32_t count, uint32_t* out_count);
extern "C" int sceKernelGetModuleInfo(uint32_t handle, void* info);

// ─── main logic ───
static void diagnoseModules() {
    logMsg("=== diagnoseModules ===");
    
    uint32_t handles[256];
    memset(handles, 0, sizeof(handles));
    uint32_t actual_count = 0;
    
    int ret = sceKernelGetModuleList(handles, 256, &actual_count);
    
    char buf[256];
    snprintf(buf, sizeof(buf), "sceKernelGetModuleList: ret=%d count=%u", ret, actual_count);
    logMsg(buf);
    
    if (ret != 0) {
        logMsg("GetModuleList failed, can't continue");
        return;
    }
    
    if (actual_count == 0 || actual_count > 256) {
        logMsg("unexpected count");
        return;
    }
    
    for (uint32_t i = 0; i < actual_count; i++) {
        ModuleInfoBuf info;
        memset(&info, 0, sizeof(info));
        
        // Set size field (some SDKs need this set before call)
        *(uint32_t*)&info.raw[0] = sizeof(info);
        
        int r = sceKernelGetModuleInfo(handles[i], &info);
        
        if (r != 0) {
            snprintf(buf, sizeof(buf), "handle %u: getInfo ret=%d", handles[i], r);
            logMsg(buf);
            continue;
        }
        
        // Scan for "eboot" string in first 512 bytes
        int eboot_offset = -1;
        for (int off = 0; off < 512; off++) {
            if (memcmp(&info.raw[off], "eboot", 5) == 0) {
                eboot_offset = off;
                break;
            }
        }
        
        if (eboot_offset >= 0) {
            char* name = (char*)&info.raw[eboot_offset];
            snprintf(buf, sizeof(buf), "*** FOUND eboot: handle=0x%x, name_offset=%d, name=%.64s",
                     handles[i], eboot_offset, name);
            logMsg(buf);
            
            // Dump raw bytes around "eboot" for analysis
            logMsg("--- 96 bytes before eboot ---");
            int start = eboot_offset - 96;
            if (start < 0) start = 0;
            for (int i = start; i < eboot_offset + 64; i += 16) {
                char hexline[128] = {0};
                for (int j = 0; j < 16 && (i+j) < (int)sizeof(info.raw); j++) {
                    char hex[4];
                    snprintf(hex, sizeof(hex), "%02x ", info.raw[i+j]);
                    strncat(hexline, hex, sizeof(hexline) - strlen(hexline) - 1);
                }
                snprintf(buf, sizeof(buf), "off %04x: %s", i, hexline);
                logMsg(buf);
            }
            
            // Try to identify base address
            // Common: 8 bytes before name = base ptr, or at offset 16 or 24
            // We'll log candidate 8-byte values from the buffer
            logMsg("--- candidate base pointers ---");
            for (int off = 0; off < eboot_offset && off < 128; off += 8) {
                uint64_t val = *(uint64_t*)&info.raw[off];
                snprintf(buf, sizeof(buf), "off %02x: 0x%016llx", off, (unsigned long long)val);
                logMsg(buf);
            }
            
            // If this is our eboot, also log some info to confirm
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