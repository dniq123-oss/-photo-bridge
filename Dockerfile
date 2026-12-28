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
#include <stdarg.h>
#include <string.h>
#include <stdio.h>
#include <orbis/libkernel.h>

#define ALIGN16 __attribute__((force_align_arg_pointer))

static char g_log[16384];
static size_t g_loglen = 0;

static void logMsg(const char* m) {
    size_t len = strlen(m);
    if (g_loglen + len + 2 < sizeof(g_log)) {
        memcpy(g_log + g_loglen, m, len);
        g_loglen += len;
        g_log[g_loglen++] = '\n';
        g_log[g_loglen] = 0;
    }
}
static void logFmt(const char* fmt, ...) {
    char b[256];
    va_list a; va_start(a, fmt);
    vsnprintf(b, sizeof(b), fmt, a);
    va_end(a);
    logMsg(b);
}
static void flushLog() {
    FILE* f = fopen("/data/darkzone.log", "w");
    if (f) { fwrite(g_log, 1, g_loglen, f); fclose(f); }
}

static void notify(const char* m) {
    OrbisNotificationRequest req;
    memset(&req, 0, sizeof(req));
    strncpy(req.message, m, sizeof(req.message) - 1);
    sceKernelSendNotificationRequest(0, &req, sizeof(req), 0);
}

static uint64_t findBaseAndDump() {
    logFmt("=== findBaseAndDump ===");
    logFmt("sizeof(OrbisKernelModuleInfo)=%zu", sizeof(OrbisKernelModuleInfo));

    OrbisKernelModule handles[256];
    memset(handles, 0, sizeof(handles));
    size_t count = 0;

    int32_t r = sceKernelGetModuleList(handles, 256, &count);
    logFmt("GetModuleList ret=%d count=%zu", r, count);
    if (r < 0 || count == 0 || count > 256) return 0;

    for (size_t i = 0; i < count; i++) {
        OrbisKernelModuleInfo info;
        memset(&info, 0, sizeof(info));
        if (sceKernelGetModuleInfo(handles[i], &info) < 0) continue;

        const uint8_t* raw = (const uint8_t*)&info;
        size_t sz = sizeof(info);

        size_t name_off = 0;
        bool found = false;
        for (size_t off = 0; off + 9 < sz; off++) {
            if (memcmp(raw + off, "eboot.bin", 9) == 0) {
                name_off = off;
                found = true;
                break;
            }
        }
        if (!found) continue;

        logFmt("FOUND eboot.bin at name_off=%zu", name_off);
        logFmt("struct dump (first 352 bytes):");
        for (size_t i2 = 0; i2 < 352 && i2 < sz; i2 += 16) {
            char hx[80] = {0};
            for (size_t j = 0; j < 16 && (i2+j) < sz; j++) {
                char h[4];
                snprintf(h, sizeof(h), "%02x ", raw[i2+j]);
                strncat(hx, h, sizeof(hx) - strlen(hx) - 1);
            }
            logFmt("  %04zx: %s", i2, hx);
        }

        // الـ segment array يبدأ بعد الاسم (256 بايت)
        const uint8_t* seg = raw + name_off + 256;
        uint64_t seg_addrs[4] = {0};
        uint32_t seg_sizes[4] = {0};
        uint32_t seg_prots[4] = {0};

        logFmt("--- segments (16 bytes each) ---");
        for (int s = 0; s < 4; s++) {
            uint64_t addr = *(uint64_t*)(seg + s*16);
            uint32_t sz2 = *(uint32_t*)(seg + s*16 + 8);
            uint32_t prot = *(uint32_t*)(seg + s*16 + 12);
            seg_addrs[s] = addr;
            seg_sizes[s] = sz2;
            seg_prots[s] = prot;
            logFmt("seg%d: addr=0x%lx size=0x%x prot=0x%x", s, addr, sz2, prot);
        }

        // base = seg0
        uint64_t base = seg_addrs[0];
        logFmt("CHOSEN base = seg0 = 0x%lx", base);

        // اقرأ أول 16 بايت من base (ELF magic?)
        if (base >= 0x400000 && base < 0x100000000ULL) {
            const uint8_t* p = (const uint8_t*)base;
            char hx[80] = {0};
            for (int j = 0; j < 16; j++) {
                char h[4];
                snprintf(h, sizeof(h), "%02x ", p[j]);
                strncat(hx, h, sizeof(hx) - strlen(hx) - 1);
            }
            logFmt("base[0..16] = %s", hx);
        }

        // اقرأ 16 بايت من base + PLAYER_ID offset
        const uint64_t PLAYER_ID_OFF = 0xAA63C0;
        if (base >= 0x400000 && base < 0x100000000ULL) {
            const uint8_t* p = (const uint8_t*)(base + PLAYER_ID_OFF);
            char hx[80] = {0};
            for (int j = 0; j < 16; j++) {
                char h[4];
                snprintf(h, sizeof(h), "%02x ", p[j]);
                strncat(hx, h, sizeof(hx) - strlen(hx) - 1);
            }
            logFmt("base+PLAYER_ID_OFF[0..16] = %s", hx);
        }

        return base;
    }

    logFmt("no module containing 'eboot.bin' found");
    return 0;
}

extern "C" ALIGN16 int module_start(size_t args, const void* argp) {
    (void)args; (void)argp;

    notify("v7 start");

    uint64_t base = findBaseAndDump();
    flushLog();

    if (!base) {
        notify("v7: no base");
        return 0;
    }

    char msg[128];
    snprintf(msg, sizeof(msg), "v7 base=0x%lx", base);
    notify(msg);

    return 0;
}

extern "C" ALIGN16 int module_stop(size_t args, const void* argp) {
    (void)args; (void)argp;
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
            -fno-exceptions -fno-rtti -fno-threadsafe-statics -mstackrealign \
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
            self.wfile.write(b"<h1>DARK ZONE v7</h1><a href='/dl'>Download</a>")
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