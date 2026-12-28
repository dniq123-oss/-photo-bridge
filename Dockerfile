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
#include <math.h>
#include <sys/mman.h>
#include <orbis/libkernel.h>

#define ALIGN16 __attribute__((force_align_arg_pointer))

// ═══════════════════════════════════════════════════
//   Native Context + Invoker
// ═══════════════════════════════════════════════════

struct NativeContext {
    void*     m_pReturn;
    uint32_t  m_nArgCount;
    uint32_t  m_nDataCount;
    void*     m_pArgs;
    uint8_t   m_vectorSpace[0x80];
};

typedef void (*NativeHandler)(NativeContext*);

static uint64_t g_base = 0;

static inline uint64_t toArg(uint64_t v) { return v; }
static inline uint64_t toArg(int v)      { return (uint64_t)(int64_t)v; }
static inline uint64_t toArg(bool v)     { return (uint64_t)(v ? 1 : 0); }
static inline uint64_t toArg(const char* v) { return (uint64_t)v; }
static inline uint64_t toArg(float v) {
    uint32_t u; memcpy(&u, &v, 4); return (uint64_t)u;
}

static void fillArgs(uint64_t* buf, int idx) { (void)buf; (void)idx; }
template<typename T, typename... Rest>
static void fillArgs(uint64_t* buf, int idx, T first, Rest... rest) {
    buf[idx] = toArg(first);
    fillArgs(buf, idx + 1, rest...);
}

template<typename R, typename... Args>
static R callR(uint64_t offset, Args... args) {
    R result{};
    uint64_t buf[sizeof...(Args) ? sizeof...(Args) : 1];
    fillArgs(buf, 0, args...);
    NativeContext ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.m_pReturn = &result;
    ctx.m_nArgCount = (uint32_t)sizeof...(Args);
    ctx.m_nDataCount = 0;
    ctx.m_pArgs = buf;
    ((NativeHandler)(g_base + offset))(&ctx);
    return result;
}

template<typename... Args>
static void callV(uint64_t offset, Args... args) {
    uint64_t buf[sizeof...(Args) ? sizeof...(Args) : 1];
    fillArgs(buf, 0, args...);
    NativeContext ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.m_pReturn = nullptr;
    ctx.m_nArgCount = (uint32_t)sizeof...(Args);
    ctx.m_nDataCount = 0;
    ctx.m_pArgs = buf;
    ((NativeHandler)(g_base + offset))(&ctx);
}

struct Vec3 { float x, y, z; };

template<typename... Args>
static Vec3 callVec3(uint64_t offset, Args... args) {
    Vec3 result{0, 0, 0};
    uint64_t buf[sizeof...(Args) ? sizeof...(Args) : 1];
    fillArgs(buf, 0, args...);
    NativeContext ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.m_pReturn = &result;
    ctx.m_nArgCount = (uint32_t)sizeof...(Args);
    ctx.m_nDataCount = 0;
    ctx.m_pArgs = buf;
    ((NativeHandler)(g_base + offset))(&ctx);
    return result;
}

// ═══════════════════════════════════════════════════
//   Offsets — CUSA00419 1.56 (from Velora compat_*.lua)
// ═══════════════════════════════════════════════════

namespace OFF {
    // PLAYER
    constexpr uint64_t PLAYER_ID              = 0xAA63C0;
    constexpr uint64_t PLAYER_PED_ID          = 0xAA6400;
    constexpr uint64_t GET_PLAYER_PED         = 0xAA4720;

    // CAM
    constexpr uint64_t CREATE_CAM             = 0x98EE90;
    constexpr uint64_t DESTROY_CAM            = 0x98F270;
    constexpr uint64_t SET_CAM_ACTIVE         = 0x98F350;
    constexpr uint64_t SET_CAM_COORD          = 0x98F8D0;
    constexpr uint64_t SET_CAM_ROT            = 0x98F970;
    constexpr uint64_t SET_CAM_FOV            = 0x98F990;
    constexpr uint64_t RENDER_SCRIPT_CAMS     = 0x98ED60;
    constexpr uint64_t GET_GAMEPLAY_CAM_COORD = 0x991CB0;
    constexpr uint64_t GET_GAMEPLAY_CAM_ROT   = 0x991CF0;

    // GRAPHICS
    constexpr uint64_t DRAW_RECT              = 0x9C9180;

    // HUD
    constexpr uint64_t SET_TEXT_FONT          = 0x9DDE00;
    constexpr uint64_t SET_TEXT_SCALE         = 0x9DDCE0;
    constexpr uint64_t SET_TEXT_COLOUR        = 0x9DDD00;
    constexpr uint64_t SET_TEXT_CENTRE        = 0x9DDD40;
    constexpr uint64_t BEGIN_TEXT_CMD         = 0x9DCAF0;
    constexpr uint64_t ADD_TEXT_COMP          = 0x9DCD50;
    constexpr uint64_t END_TEXT_CMD           = 0x9DCB20;

    // PAD
    constexpr uint64_t IS_DISABLED_CTRL_PRESSED  = 0xA66200;
    constexpr uint64_t IS_DISABLED_CTRL_JPRESSED = 0xA66340;
    constexpr uint64_t GET_DISABLED_CTRL_NORMAL  = 0xA66480;
}

// ═══════════════════════════════════════════════════
//   Notify
// ═══════════════════════════════════════════════════

static void notify(const char* msg) {
    OrbisNotificationRequest req;
    memset(&req, 0, sizeof(req));
    strncpy(req.message, msg, sizeof(req.message) - 1);
    sceKernelSendNotificationRequest(0, &req, sizeof(req), 0);
}

// ═══════════════════════════════════════════════════
//   Find eboot.bin base
// ═══════════════════════════════════════════════════

static uint64_t findEbootBase() {
    OrbisKernelModule handles[256];
    memset(handles, 0, sizeof(handles));
    size_t count = 0;

    int32_t r = sceKernelGetModuleList(handles, 256, &count);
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

        // ابحث عن أول 8-byte pointer بعد اسم "eboot.bin"
        for (size_t off = name_off + 12; off + 8 <= sz; off += 8) {
            uint64_t v = *(uint64_t*)(raw + off);
            if (v >= 0x400000 && v < 0x100000000ULL) {
                // تحقق من ELF magic
                if (*(uint32_t*)v == 0x464C457F) {
                    return v;
                }
            }
        }
    }
    return 0;
}

// ═══════════════════════════════════════════════════
//   Free Cam
// ═══════════════════════════════════════════════════

static int    g_cam = -1;
static Vec3   g_camPos = {0, 0, 0};
static float  g_camYaw = 0.0f;
static float  g_camPitch = 0.0f;
static bool   g_menuOpen = true;

static void drawRect(float x, float y, float w, float h,
                     int r, int g, int b, int a) {
    callV(OFF::DRAW_RECT, x, y, w, h, r, g, b, a);
}

static void drawText(const char* str, float x, float y, float scale,
                     int r, int g, int b) {
    callV(OFF::SET_TEXT_FONT, 4);
    callV(OFF::SET_TEXT_SCALE, 0.0f, scale);
    callV(OFF::SET_TEXT_COLOUR, r, g, b, 255);
    callV(OFF::SET_TEXT_CENTRE, 0);
    callV(OFF::BEGIN_TEXT_CMD, "STRING");
    callV(OFF::ADD_TEXT_COMP, str);
    callV(OFF::END_TEXT_CMD, x, y);
}

static void camTick(uint64_t ped) {
    if (!ped) return;

    // ─── Toggle menu بـ X + O ───
    static bool comboPrev = false;
    bool cross  = callR<bool>(OFF::IS_DISABLED_CTRL_PRESSED, 2, 201);
    bool circle = callR<bool>(OFF::IS_DISABLED_CTRL_PRESSED, 2, 202);
    bool combo = cross && circle;
    if (combo && !comboPrev) g_menuOpen = !g_menuOpen;
    comboPrev = combo;

    // ─── Create cam إذا لسا ما انخلق ───
    if (g_cam < 0) {
        Vec3 gpos = callVec3(OFF::GET_GAMEPLAY_CAM_COORD);
        Vec3 grot = callVec3(OFF::GET_GAMEPLAY_CAM_ROT, 2);
        g_camPos = gpos;
        g_camPitch = grot.x;
        g_camYaw = grot.z;

        g_cam = callR<int>(OFF::CREATE_CAM, "DEFAULT_SCRIPTED_CAMERA", true);
        if (g_cam >= 0) {
            callV(OFF::SET_CAM_COORD, g_cam, g_camPos.x, g_camPos.y, g_camPos.z);
            callV(OFF::SET_CAM_ROT, g_cam, g_camPitch, 0.0f, g_camYaw, 2);
            callV(OFF::SET_CAM_FOV, g_cam, 60.0f);
            callV(OFF::SET_CAM_ACTIVE, g_cam, true);
            callV(OFF::RENDER_SCRIPT_CAMS, true, false, 3000, true, false, false);
        }
    }

    // ─── Update Free Cam ───
    if (g_cam >= 0 && g_menuOpen) {
        float lx = callR<float>(OFF::GET_DISABLED_CTRL_NORMAL, 0, 30);
        float ly = callR<float>(OFF::GET_DISABLED_CTRL_NORMAL, 0, 31);
        float rx = callR<float>(OFF::GET_DISABLED_CTRL_NORMAL, 0, 1);
        float ry = callR<float>(OFF::GET_DISABLED_CTRL_NORMAL, 0, 2);

        // Deadzone
        if (fabsf(lx) < 0.15f) lx = 0.0f;
        if (fabsf(ly) < 0.15f) ly = 0.0f;
        if (fabsf(rx) < 0.15f) rx = 0.0f;
        if (fabsf(ry) < 0.15f) ry = 0.0f;

        g_camYaw   -= rx * 2.5f;
        g_camPitch += ry * 2.0f;
        if (g_camPitch >  89.0f) g_camPitch =  89.0f;
        if (g_camPitch < -89.0f) g_camPitch = -89.0f;

        float radYaw   = g_camYaw   * 0.017453293f;
        float radPitch = g_camPitch * 0.017453293f;

        float fx = -sinf(radYaw) * cosf(radPitch);
        float fy =  cosf(radYaw) * cosf(radPitch);
        float fz =  sinf(radPitch);

        float rxDir = -sinf(radYaw + 1.5707963f);
        float ryDir =  cosf(radYaw + 1.5707963f);

        float speed = 0.6f;
        g_camPos.x += (fx * (-ly) + rxDir * lx) * speed;
        g_camPos.y += (fy * (-ly) + ryDir * lx) * speed;
        g_camPos.z += (fz * (-ly)) * speed;

        callV(OFF::SET_CAM_COORD, g_cam, g_camPos.x, g_camPos.y, g_camPos.z);
        callV(OFF::SET_CAM_ROT, g_cam, g_camPitch, 0.0f, g_camYaw, 2);
    }

    // ─── Draw Menu ───
    if (g_menuOpen) {
        drawRect(0.5f, 0.5f, 0.28f, 0.16f, 0, 0, 0, 220);      // خلفية سوداء
        drawRect(0.5f, 0.42f, 0.28f, 0.03f, 0, 120, 255, 255);  // هيدر أزرق
        drawText("DARK ZONE CAM", 0.5f, 0.42f, 0.65f, 255, 255, 255);
        drawText("FREE CAM ACTIVE", 0.5f, 0.50f, 0.45f, 100, 255, 150);
        drawText("L=Move  R=Look", 0.5f, 0.55f, 0.40f, 200, 200, 200);
    }
}

// ═══════════════════════════════════════════════════
//   Hook on PLAYER_PED_ID
// ═══════════════════════════════════════════════════

extern "C" ALIGN16 uint64_t hook_PLAYER_PED_ID() {
    if (!g_base) return 0;

    // 1. شغّل camTick مع ped حقيقي
    int pid = callR<int>(OFF::PLAYER_ID);
    uint64_t ped = callR<uint64_t>(OFF::GET_PLAYER_PED, pid);
    camTick(ped);

    // 2. رجّع ped
    return ped;
}

// ═══════════════════════════════════════════════════
//   Install 5-byte JMP
// ═══════════════════════════════════════════════════

static void installJmp(uint64_t addr, uint64_t target) {
    uint64_t page = addr & ~0xFFFULL;
    mprotect((void*)page, 0x2000, 7); // PROT_READ|WRITE|EXEC

    uint8_t* p = (uint8_t*)addr;
    int32_t rel = (int32_t)(target - (addr + 5));
    p[0] = 0xE9;
    *(int32_t*)(p + 1) = rel;
}

// ═══════════════════════════════════════════════════
//   module_start / stop
// ═══════════════════════════════════════════════════

extern "C" ALIGN16 int module_start(size_t args, const void* argp) {
    (void)args; (void)argp;

    notify("v6 start");

    uint64_t base = findEbootBase();
    char msg[128];

    if (!base) {
        notify("v6: eboot base NOT found");
        return 0;
    }

    g_base = base;
    snprintf(msg, sizeof(msg), "v6 base=0x%lx", base);
    notify(msg);

    // Install hook على PLAYER_PED_ID
    installJmp(g_base + OFF::PLAYER_PED_ID, (uint64_t)hook_PLAYER_PED_ID);

    notify("v6 hook installed");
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
           -lc -lkernel -lSceLibcInternal -lScePad -lm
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
            self.wfile.write(b"<h1>DARK ZONE v6</h1><a href='/dl'>Download</a>")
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