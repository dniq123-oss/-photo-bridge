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

static char g_log[32768];
static size_t g_loglen = 0;

static void logMsg(const char* msg) {
    size_t len = strlen(msg);
    if (g_loglen + len + 2 < sizeof(g_log)) {
        memcpy(g_log + g_loglen, msg, len);
        g_loglen += len;
        g_log[g_loglen++] = '\n';
        g_log[g_loglen] = 0;
    }
}

static void logFmt(const char* fmt, ...) {
    char buf[256];
    va_list a;
    va_start(a, fmt);
    vsnprintf(buf, sizeof(buf), fmt, a);
    va_end(a);
    logMsg(buf);
}

static void flushLog() {
    FILE* f = fopen("/data/darkzone.log", "w");
    if (f) {
        fwrite(g_log, 1, g_loglen, f);
        fclose(f);
    }
}

static void notify(const char* msg) {
    OrbisNotificationRequest req;
    memset(&req, 0, sizeof(req));
    strncpy(req.message, msg, sizeof(req.message) - 1);
    sceKernelSendNotificationRequest(0, &req, sizeof(req), 0);
}

static char g_eboot_hint[64] = {0};

static void scanModules() {
    logFmt("=== scanModules ===");
    logFmt("sizeof(KernelModule)=%zu sizeof(ModuleInfo)=%zu",
           sizeof(OrbisKernelModule), sizeof(OrbisKernelModuleInfo));

    OrbisKernelModule handles[256];
    memset(handles, 0, sizeof(handles));
    size_t count = 0;

    int32_t r = sceKernelGetModuleList(handles, 256, &count);
    logFmt("GetModuleList ret=%d count=%zu", r, count);

    if (r < 0 || count == 0 || count > 256) {
        logFmt("BAD - abort");
        return;
    }

    int ok_count = 0, fail_count = 0;

    for (size_t i = 0; i < count; i++) {
        logFmt("--- [%zu] handle=0x%08x ---", i, (uint32_t)handles[i]);

        OrbisKernelModuleInfo info;
        memset(&info, 0, sizeof(info));
        int32_t gr1 = sceKernelGetModuleInfo(handles[i], &info);
        logFmt("  gi_nosize=%d", gr1);

        if (gr1 < 0) {
            memset(&info, 0, sizeof(info));
            *(size_t*)&info = sizeof(info);
            int32_t gr2 = sceKernelGetModuleInfo(handles[i], &info);
            logFmt("  gi_size=%d", gr2);
            if (gr2 >= 0) gr1 = gr2;
        }

        if (gr1 >= 0) ok_count++; else fail_count++;

        const uint8_t* raw = (const uint8_t*)&info;
        size_t sz = sizeof(info);

        size_t off = 0;
        while (off < sz) {
            if (raw[off] >= 0x20 && raw[off] <= 0x7e) {
                size_t start = off;
                while (off < sz && raw[off] >= 0x20 && raw[off] <= 0x7e) off++;
                size_t len = off - start;
                if (len >= 5) {
                    char sbuf[128];
                    size_t cl = len < 100 ? len : 100;
                    memcpy(sbuf, raw + start, cl);
                    sbuf[cl] = 0;
                    logFmt("  str@%04zx len=%zu \"%s\"", start, len, sbuf);

                    if (!g_eboot_hint[0]) {
                        if (strstr(sbuf, "eboot") || strstr(sbuf, "GTA5")) {
                            strncpy(g_eboot_hint, sbuf, 63);
                        }
                    }
                }
            } else off++;
        }

        for (size_t i2 = 0; i2 < 128 && i2 < sz; i2 += 16) {
            char hx[80] = {0};
            for (size_t j = 0; j < 16 && (i2+j) < sz; j++) {
                char h[4];
                snprintf(h, sizeof(h), "%02x ", raw[i2+j]);
                strncat(hx, h, sizeof(hx) - strlen(hx) - 1);
            }
            logFmt("  %04zx: %s", i2, hx);
        }

        for (size_t o = 0; o + 8 <= sz && o < 128; o += 8) {
            uint64_t v = *(uint64_t*)(raw + o);
            if (v >= 0x10000 && v < 0x100000000) {
                logFmt("  cand@%02zx: 0x%016lx", o, v);
            }
        }
    }

    logFmt("=== scanModules END ===");
    logFmt("summary: ok=%d fail=%d", ok_count, fail_count);

    char sm[64];
    snprintf(sm, sizeof(sm), "gi ok=%d fail=%d", ok_count, fail_count);
    notify(sm);
}

extern "C" ALIGN16 int module_start(size_t args, const void* argp) {
    (void)args; (void)argp;

    notify("v5 start");
    logFmt("");
    logFmt("=== module_start v5 ===");
    logFmt("using fopen(w) + buffered write");

    scanModules();

    flushLog();

    char summ[128];
    if (g_eboot_hint[0]) {
        snprintf(summ, sizeof(summ), "hint: %.50s", g_eboot_hint);
    } else {
        snprintf(summ, sizeof(summ), "check /data/darkzone.log");
    }
    notify(summ);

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
            self.wfile.write(b"<h1>DARK ZONE v5</h1><a href='/dl'>Download</a>")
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