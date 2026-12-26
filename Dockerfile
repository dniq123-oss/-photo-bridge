FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld make wget ca-certificates python3 zip \
    && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    wget -q -O /tmp/orbis.tar.gz \
      https://github.com/OpenOrbis/OpenOrbis-PS4-Toolchain/releases/download/v0.5.4/toolchain-llvm-18.tar.gz; \
    mkdir -p /tmp/x; \
    tar -xzf /tmp/orbis.tar.gz -C /tmp/x; \
    ROOT=$(find /tmp/x -path '*/include/orbis/libkernel.h' | head -1 | xargs -r dirname | xargs -r dirname | xargs -r dirname); \
    mkdir -p /opt/orbis; \
    cp -a "$ROOT"/. /opt/orbis/; \
    chmod +x /opt/orbis/bin/linux/* 2>/dev/null || true; \
    rm -rf /tmp/x /tmp/orbis.tar.gz

ENV OO_PS4_TOOLCHAIN=/opt/orbis
WORKDIR /app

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

#ifndef __locale_t_defined
#define __locale_t_defined
struct __locale_struct;
typedef struct __locale_struct *locale_t;
#endif

static inline int isascii(int c) {
    return (c & ~0x7f) == 0;
}

#ifndef fdopen
FILE *fdopen(int fd, const char *mode);
#endif

#ifndef nanosleep
struct timespec;
int nanosleep(const struct timespec *req, struct timespec *rem);
#endif

static inline int isalpha_l (int c, locale_t l) { (void)l; return isalpha(c);  }
static inline int isalnum_l (int c, locale_t l) { (void)l; return isalnum(c);  }
static inline int isblank_l (int c, locale_t l) { (void)l; return (c==' '||c=='\t'); }
static inline int iscntrl_l (int c, locale_t l) { (void)l; return iscntrl(c);  }
static inline int isdigit_l (int c, locale_t l) { (void)l; return isdigit(c);  }
static inline int isgraph_l (int c, locale_t l) { (void)l; return isgraph(c);  }
static inline int islower_l (int c, locale_t l) { (void)l; return islower(c);  }
static inline int isprint_l (int c, locale_t l) { (void)l; return isprint(c);  }
static inline int ispunct_l (int c, locale_t l) { (void)l; return ispunct(c);  }
static inline int isspace_l (int c, locale_t l) { (void)l; return isspace(c);  }
static inline int isupper_l (int c, locale_t l) { (void)l; return isupper(c);  }
static inline int isxdigit_l(int c, locale_t l) { (void)l; return isxdigit(c); }
static inline int tolower_l (int c, locale_t l) { (void)l; return tolower(c);  }
static inline int toupper_l (int c, locale_t l) { (void)l; return toupper(c);  }

#ifdef __cplusplus
}
#endif
''')

(SRC / "gta_native.cpp").write_text(r'''#include <cstdint>
extern "C" void     nativeInit(uint64_t h)   { (void)h; }
extern "C" void     nativePush64(uint64_t v) { (void)v; }
extern "C" uint64_t nativeCall()             { return 0; }
''')

(SRC / "gta_native.hpp").write_text(r'''#pragma once
#include <cstdint>
extern "C" {
    void     nativeInit(uint64_t hash);
    void     nativePush64(uint64_t value);
    uint64_t nativeCall();
}
inline uint32_t joaat(const char* s) {
    uint32_t h = 0;
    while (*s) { h += (uint8_t)*s++; h += h << 10; h ^= h >> 6; }
    h += h << 3; h ^= h >> 11; h += h << 15;
    return h;
}
''')

(SRC / "natives.hpp").write_text(r'''#pragma once
#include <cstdint>
namespace NAT {
constexpr uint64_t PLAYER_PED_ID                  = 0xD80958FC74E988A6;
constexpr uint64_t SET_ENTITY_COORDS              = 0x06843DA7060A026B;
constexpr uint64_t SET_ENTITY_HEADING             = 0x8E2530AA8ADA980E;
constexpr uint64_t REQUEST_MODEL                  = 0x963D27A58DF860AC;
constexpr uint64_t HAS_MODEL_LOADED               = 0x98A4EB5D89A0C952;
constexpr uint64_t SET_MODEL_AS_NO_LONGER_NEEDED  = 0xE532F5D78798DAAB;
constexpr uint64_t CREATE_PED                     = 0xD49F9B0955C367DE;
constexpr uint64_t CREATE_VEHICLE                 = 0xAF35D0D2583051B0;
constexpr uint64_t DELETE_VEHICLE                 = 0xEA386986E786A54F;
constexpr uint64_t SET_PED_INTO_VEHICLE           = 0xF75B0D629E1C063D;
constexpr uint64_t SET_VEHICLE_ON_GROUND_PROPERLY = 0x49733E92263139D1;
constexpr uint64_t REQUEST_ANIM_DICT              = 0xD3BD40951411A1FA;
constexpr uint64_t HAS_ANIM_DICT_LOADED           = 0xD3BD40951411A1FA;
constexpr uint64_t TASK_PLAY_ANIM                 = 0xEA47FE3719165B94;
constexpr uint64_t DRAW_RECT                      = 0x3A618A217E5154F0;
constexpr uint64_t SET_TEXT_FONT                  = 0x66E0276CC5F6B9DA;
constexpr uint64_t SET_TEXT_SCALE                 = 0x07C837F9A01C34C9;
constexpr uint64_t SET_TEXT_COLOUR                = 0xBE6B23FFA53FB442;
constexpr uint64_t SET_TEXT_CENTRE                = 0xC02F4DBFB51D988B;
constexpr uint64_t _SET_TEXT_ENTRY                = 0x25FBB336DF1804CB;
constexpr uint64_t _DRAW_TEXT                     = 0xCD015E5BB0D96A57;
constexpr uint64_t ADD_TEXT_COMPONENT_STRING      = 0x6C188BE134E074AA;
}
''')

(SRC / "input.hpp").write_text(r'''#pragma once
#include <orbis/Pad.h>
#include <cstdint>
#include <cstring>
enum : uint32_t {
    BTN_TRIANGLE = 0x1000, BTN_CIRCLE = 0x2000,
    BTN_CROSS    = 0x4000, BTN_SQUARE = 0x8000,
    BTN_UP       = 0x0010, BTN_RIGHT  = 0x0020,
    BTN_DOWN     = 0x0040, BTN_LEFT   = 0x0080,
};
class Input {
public:
    bool open() { m_handle = scePadOpen(-1, 0, 0, nullptr); return m_handle >= 0; }
    void close() { if (m_handle >= 0) { scePadClose(m_handle); m_handle = -1; } }
    void poll() {
        m_prev = m_cur;
        if (m_handle < 0) { m_cur = 0; return; }
        OrbisPadData d{};
        if (scePadReadState(m_handle, &d) != 0) { m_cur = 0; return; }
        uint32_t v = 0;
        std::memcpy(&v, &d.buttons, 4);
        m_cur = v;
    }
    bool pressed(uint32_t mask) { return (m_cur & mask) && !(m_prev & mask); }
    bool combo(uint32_t a, uint32_t b) { return (m_cur & a) && (m_cur & b); }
private:
    int m_handle = -1;
    uint32_t m_cur = 0, m_prev = 0;
};
''')

(SRC / "notify.hpp").write_text(r'''#pragma once
#include <orbis/libkernel.h>
#include <cstring>
#include <cstdio>
inline void dz_toast(const char* title, const char* msg) {
    OrbisNotificationRequest req;
    std::memset(&req, 0, sizeof(req));
    std::snprintf(req.message, sizeof(req.message), "%s\n%s", title, msg);
    sceKernelSendNotificationRequest(0, &req, sizeof(req), 0);
}
''')

(SRC / "scanner.hpp").write_text(r'''#pragma once
#include <string>
#include <vector>
struct Entry {
    std::string name, model, category;
    float x = 0, y = 0, z = 0, h = 0;
    bool has_coords = false;
};
class Scanner {
public:
    std::vector<Entry> vehicles, maps, peds, anims;
    bool loaded = false;
    int  total() const { return (int)(vehicles.size() + maps.size() + peds.size() + anims.size()); }
    bool scanAll(const std::string& root);
private:
    void scanDir(const std::string& dir, std::vector<Entry>& out, bool want_coords);
    static std::vector<std::string> listSubdirs(const std::string& dir);
    static bool readManifest(const std::string& dir, Entry& e, bool want_coords);
    static std::string trim(const std::string& s);
    static std::string lower(std::string s);
    static bool isDirectory(const std::string& path);
    static std::string num(int n);
    std::string signature();
    std::string m_sig;
};
''')

(SRC / "scanner.cpp").write_text(r'''#include "scanner.hpp"
#include <dirent.h>
#include <sys/stat.h>
#include <stdio.h>
#include <string.h>
#include <algorithm>
#include <cctype>
#include <cstdlib>

std::string Scanner::trim(const std::string& s) {
    size_t a = 0, b = s.size();
    while (a < b && std::isspace((unsigned char)s[a])) ++a;
    while (b > a && std::isspace((unsigned char)s[b-1])) --b;
    return s.substr(a, b - a);
}
std::string Scanner::lower(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(),
                   [](unsigned char c){ return (char)std::tolower(c); });
    return s;
}
bool Scanner::isDirectory(const std::string& path) {
    struct stat st;
    if (stat(path.c_str(), &st) != 0) return false;
    return S_ISDIR(st.st_mode);
}
std::string Scanner::num(int n) {
    char buf[32];
    snprintf(buf, sizeof(buf), "%d", n);
    return std::string(buf);
}
std::vector<std::string> Scanner::listSubdirs(const std::string& dir) {
    std::vector<std::string> out;
    DIR* d = opendir(dir.c_str());
    if (!d) return out;
    struct dirent* ent;
    while ((ent = readdir(d)) != nullptr) {
        if (ent->d_name[0] == '.') continue;
        std::string p = dir + "/" + ent->d_name;
        if (isDirectory(p)) out.push_back(p);
    }
    closedir(d);
    std::sort(out.begin(), out.end());
    return out;
}
bool Scanner::readManifest(const std::string& dir, Entry& e, bool want_coords) {
    std::string mp = dir + "/mod.txt";
    FILE* f = fopen(mp.c_str(), "r");
    if (!f) return false;
    char buf[512];
    while (fgets(buf, sizeof(buf), f)) {
        std::string line = trim(buf);
        if (line.empty() || line[0] == '#' || line[0] == ';') continue;
        size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string k = lower(trim(line.substr(0, eq)));
        std::string v = trim(line.substr(eq + 1));
        if      (k == "name")     e.name     = v;
        else if (k == "model")    e.model    = v;
        else if (k == "category") e.category = lower(v);
        else if (k == "dict")     e.model    = v;
        else if (k == "clip")     e.category = v;
        else if (want_coords) {
            if      (k == "x") { e.x = strtof(v.c_str(), nullptr); e.has_coords = true; }
            else if (k == "y") { e.y = strtof(v.c_str(), nullptr); }
            else if (k == "z") { e.z = strtof(v.c_str(), nullptr); }
            else if (k == "h") { e.h = strtof(v.c_str(), nullptr); }
        }
    }
    fclose(f);
    return !e.name.empty();
}
void Scanner::scanDir(const std::string& dir, std::vector<Entry>& out, bool want_coords) {
    for (auto& sub : listSubdirs(dir)) {
        Entry e;
        if (!readManifest(sub, e, want_coords)) {
            size_t pos = sub.find_last_of('/');
            e.name = (pos == std::string::npos) ? sub : sub.substr(pos + 1);
            e.model = e.name;
        }
        if (e.model.empty() && !want_coords) e.model = e.name;
        out.push_back(std::move(e));
    }
}
std::string Scanner::signature() {
    std::string s;
    s += num((int)vehicles.size()); s += ",";
    s += num((int)maps.size());     s += ",";
    s += num((int)peds.size());     s += ",";
    s += num((int)anims.size());
    for (auto& v : vehicles) { s += "|"; s += v.name; s += ":"; s += v.model; }
    for (auto& m : maps)     { s += "|"; s += m.name; s += ":"; s += num((int)m.x); s += ","; s += num((int)m.y); }
    for (auto& p : peds)     { s += "|"; s += p.name; s += ":"; s += p.model; }
    for (auto& a : anims)    { s += "|"; s += a.name; s += ":"; s += a.model; }
    return s;
}
bool Scanner::scanAll(const std::string& root) {
    vehicles.clear(); maps.clear(); peds.clear(); anims.clear();
    scanDir(root + "/vehicles", vehicles, false);
    scanDir(root + "/maps",     maps,     true);
    scanDir(root + "/peds",     peds,     false);
    scanDir(root + "/anims",    anims,    false);
    loaded = true;
    std::string sig = signature();
    bool changed = (sig != m_sig);
    m_sig = sig;
    return changed;
}
''')

(SRC / "settings.hpp").write_text(r'''#pragma once
#include <string>
class Settings {
public:
    std::string root;
    int font_id = 4;
    int cursorRoot = 0;
    int cursorVehicles = 0;
    int cursorMaps = 0;
    int cursorPeds = 0;
    int cursorAnims = 0;
    void load();
    void save();
};
''')

(SRC / "settings.cpp").write_text(r'''#include "settings.hpp"
#include <stdio.h>
#include <sys/stat.h>
#include <cstdlib>
#include <cctype>
#include <algorithm>

static std::string tr(const std::string& s) {
    size_t a = 0, b = s.size();
    while (a < b && std::isspace((unsigned char)s[a])) ++a;
    while (b > a && std::isspace((unsigned char)s[b-1])) --b;
    return s.substr(a, b - a);
}

void Settings::load() {
    std::string path = root + "/settings/config.txt";
    FILE* f = fopen(path.c_str(), "r");
    if (!f) return;
    char buf[512];
    while (fgets(buf, sizeof(buf), f)) {
        std::string line = tr(buf);
        size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string k = tr(line.substr(0, eq));
        std::string v = tr(line.substr(eq + 1));
        if      (k == "font")           font_id        = atoi(v.c_str());
        else if (k == "cursorRoot")     cursorRoot     = atoi(v.c_str());
        else if (k == "cursorVehicles") cursorVehicles = atoi(v.c_str());
        else if (k == "cursorMaps")     cursorMaps     = atoi(v.c_str());
        else if (k == "cursorPeds")     cursorPeds     = atoi(v.c_str());
        else if (k == "cursorAnims")    cursorAnims    = atoi(v.c_str());
    }
    fclose(f);
}

void Settings::save() {
    std::string dir = root + "/settings";
    mkdir(dir.c_str(), 0777);
    std::string path = dir + "/config.txt";
    FILE* f = fopen(path.c_str(), "w");
    if (!f) return;
    fprintf(f, "font=%d\n", font_id);
    fprintf(f, "cursorRoot=%d\n", cursorRoot);
    fprintf(f, "cursorVehicles=%d\n", cursorVehicles);
    fprintf(f, "cursorMaps=%d\n", cursorMaps);
    fprintf(f, "cursorPeds=%d\n", cursorPeds);
    fprintf(f, "cursorAnims=%d\n", cursorAnims);
    fclose(f);
}
''')

(SRC / "systems.hpp").write_text(r'''#pragma once
#include <string>
#include <cstdint>
namespace Sys {
void     teleport(float x, float y, float z, float h = 0.f);
uint64_t spawnVehicle(const std::string& model);
uint64_t spawnPed(const std::string& model);
bool     playAnim(const std::string& dict, const std::string& clip, int dur = -1);
void     clearSpawned();
}
''')

(SRC / "systems.cpp").write_text(r'''#include "systems.hpp"
#include "natives.hpp"
#include "gta_native.hpp"
#include <cstring>
#include <vector>
namespace {
std::vector<uint64_t> g_spawned;
inline uint64_t f2u(float f) { uint64_t u; std::memcpy(&u, &f, sizeof(u)); return u; }
uint64_t playerPed() { nativeInit(NAT::PLAYER_PED_ID); return nativeCall(); }
}
namespace Sys {
void teleport(float x, float y, float z, float h) {
    uint64_t ped = playerPed();
    nativeInit(NAT::SET_ENTITY_COORDS);
    nativePush64(ped); nativePush64(f2u(x)); nativePush64(f2u(y)); nativePush64(f2u(z));
    nativePush64(1); nativeCall();
    nativeInit(NAT::SET_ENTITY_HEADING); nativePush64(ped); nativePush64(f2u(h)); nativeCall();
}
uint64_t spawnVehicle(const std::string& model) {
    uint32_t hash = joaat(model.c_str());
    nativeInit(NAT::REQUEST_MODEL); nativePush64(hash); nativeCall();
    nativeInit(NAT::HAS_MODEL_LOADED); nativePush64(hash); if (!nativeCall()) return 0;
    uint64_t ped = playerPed();
    nativeInit(NAT::CREATE_VEHICLE);
    nativePush64(hash);
    nativePush64(f2u(0.f)); nativePush64(f2u(0.f)); nativePush64(f2u(0.f));
    nativePush64(f2u(0.f)); nativePush64(1); nativePush64(0); nativePush64(0);
    uint64_t veh = nativeCall();
    if (veh) {
        g_spawned.push_back(veh);
        nativeInit(NAT::SET_VEHICLE_ON_GROUND_PROPERLY); nativePush64(veh); nativeCall();
        nativeInit(NAT::SET_PED_INTO_VEHICLE);
        nativePush64(ped); nativePush64(veh); nativePush64(uint64_t(-1)); nativeCall();
    }
    nativeInit(NAT::SET_MODEL_AS_NO_LONGER_NEEDED); nativePush64(hash); nativeCall();
    return veh;
}
uint64_t spawnPed(const std::string& model) {
    uint32_t hash = joaat(model.c_str());
    nativeInit(NAT::REQUEST_MODEL); nativePush64(hash); nativeCall();
    nativeInit(NAT::HAS_MODEL_LOADED); nativePush64(hash); if (!nativeCall()) return 0;
    nativeInit(NAT::CREATE_PED);
    nativePush64(4); nativePush64(hash);
    nativePush64(f2u(1.f)); nativePush64(f2u(0.f)); nativePush64(f2u(0.f));
    nativePush64(0); nativePush64(0); nativePush64(1);
    uint64_t ped = nativeCall();
    if (ped) g_spawned.push_back(ped);
    nativeInit(NAT::SET_MODEL_AS_NO_LONGER_NEEDED); nativePush64(hash); nativeCall();
    return ped;
}
bool playAnim(const std::string& dict, const std::string& clip, int dur) {
    uint64_t ped = playerPed();
    nativeInit(NAT::REQUEST_ANIM_DICT);    nativePush64(uint64_t(dict.c_str())); nativeCall();
    nativeInit(NAT::HAS_ANIM_DICT_LOADED); nativePush64(uint64_t(dict.c_str()));
    if (!nativeCall()) return false;
    nativeInit(NAT::TASK_PLAY_ANIM);
    nativePush64(ped); nativePush64(uint64_t(dict.c_str())); nativePush64(uint64_t(clip.c_str()));
    nativePush64(f2u(8.f)); nativePush64(f2u(-8.f)); nativePush64(f2u(-1.f));
    nativePush64(0); nativePush64(0); nativePush64(0); nativePush64(dur);
    nativeCall();
    return true;
}
void clearSpawned() {
    for (auto h : g_spawned) {
        nativeInit(NAT::DELETE_VEHICLE); nativePush64(h); nativePush64(1); nativeCall();
    }
    g_spawned.clear();
}
}
''')

(SRC / "ui.hpp").write_text(r'''#pragma once
#include <string>
#include <vector>
extern int g_font_id;
struct Item { std::string label, hint; bool enabled = true; };
class UI {
public:
    bool open = false;
    int cursor = 0;
    std::string title = "DARK ZONE";
    std::string subtitle = "Mod Menu";
    std::string count = "";
    std::vector<Item> items;
    void setItems(std::vector<Item> v) { items = std::move(v); cursor = 0; }
    void draw();
};
void drawRect(float x,float y,float w,float h,unsigned char r,unsigned char g,unsigned char b,unsigned char a);
void drawText(const std::string& t,float x,float y,float s,unsigned char r,unsigned char g,unsigned char b,bool center=false);
''')

(SRC / "ui.cpp").write_text(r'''#include "ui.hpp"
#include "natives.hpp"
#include "gta_native.hpp"
#include <cstring>
#include <algorithm>
int g_font_id = 4;
static inline uint64_t f2u(float f){ uint64_t u; std::memcpy(&u,&f,sizeof(u)); return u; }
static inline uint64_t rgba(unsigned char r,unsigned char g,unsigned char b,unsigned char a){
    return (uint64_t(r)<<24)|(uint64_t(g)<<16)|(uint64_t(b)<<8)|a;
}
void drawRect(float x,float y,float w,float h,unsigned char r,unsigned char g,unsigned char b,unsigned char a){
    nativeInit(NAT::DRAW_RECT);
    nativePush64(f2u(x+w*0.5f)); nativePush64(f2u(y+h*0.5f));
    nativePush64(f2u(w)); nativePush64(f2u(h)); nativePush64(rgba(r,g,b,a)); nativeCall();
}
void drawText(const std::string& t,float x,float y,float s,unsigned char r,unsigned char g,unsigned char b,bool center){
    nativeInit(NAT::SET_TEXT_FONT);    nativePush64(g_font_id); nativeCall();
    nativeInit(NAT::SET_TEXT_SCALE);   nativePush64(0); nativePush64(f2u(s)); nativeCall();
    nativeInit(NAT::SET_TEXT_COLOUR);  nativePush64(r); nativePush64(g); nativePush64(b); nativePush64(255); nativeCall();
    nativeInit(NAT::SET_TEXT_CENTRE);  nativePush64(center?1:0); nativeCall();
    nativeInit(NAT::_SET_TEXT_ENTRY);  nativePush64(uint64_t("STRING")); nativeCall();
    nativeInit(NAT::ADD_TEXT_COMPONENT_STRING); nativePush64(uint64_t(t.c_str())); nativeCall();
    nativeInit(NAT::_DRAW_TEXT); nativePush64(f2u(x)); nativePush64(f2u(y)); nativeCall();
}
void UI::draw(){
    if(!open) return;
    const float X=560, Y=90, W=800, HDR=76, BAR=32, ROW=48, GAP=4;
    const int MAXV=12;
    drawRect(0,0,1920,1080,0,0,0,130);
    drawRect(X,Y,W,HDR,8,10,14,245);
    drawRect(X,Y+HDR-3,W,3,30,144,255,255);
    drawText(title, X+W*0.5f, Y+8, 0.95f, 30,144,255, true);
    drawText(subtitle, X+W*0.5f, Y+46, 0.42f, 170,170,170, true);
    float barY = Y + HDR + 4;
    drawRect(X, barY, W, BAR, 6,8,12,240);
    drawText("Mod Menu", X+22, barY+4, 0.42f, 255,255,255, false);
    if(!count.empty()) drawText(count, X+W-22, barY+4, 0.42f, 200,200,200, false);
    int start = std::max(0, cursor - MAXV + 1);
    int end   = std::min((int)items.size(), start + MAXV);
    float cy  = barY + BAR + 8;
    for(int i=start;i<end;i++){
        bool act = (i==cursor); bool en = items[i].enabled;
        drawRect(X,cy,W,ROW, act?30:14, act?144:14, act?255:22, 220);
        drawRect(X,cy,4,ROW, 30,144,255, act?255:(en?70:30));
        unsigned char v = en?255:130;
        drawText(items[i].label, X+22, cy+10, 0.62f, act?255:v, act?255:v, act?255:v, false);
        if(!items[i].hint.empty())
            drawText(items[i].hint, X+W-22, cy+12, 0.42f, 140,140,140, false);
        if(en) drawText(">", X+W-40, cy+12, 0.62f, act?255:150, act?255:150, act?255:150, false);
        cy += ROW + GAP;
    }
    float footY = cy + 6;
    drawRect(X, footY, W, 28, 6,8,12,240);
    drawText("DARK ZONE", X+W*0.5f, footY+4, 0.42f, 30,144,255, true);
}
''')

(SRC / "main.cpp").write_text(r'''#include "notify.hpp"
#include "input.hpp"
#include "ui.hpp"
#include "scanner.hpp"
#include "settings.hpp"
#include "systems.hpp"
#include "gta_native.hpp"
#include <orbis/libkernel.h>
#include <pthread.h>
#include <atomic>
#include <string>
#include <vector>

static UI g_ui;
static Scanner g_scan;
static Settings g_set;
static Input g_pad;
static std::atomic<bool> g_running{false};
static std::string g_root = "/data/DARKZONE";
static pthread_t g_thread;

enum class Screen { Root, Vehicles, Maps, Peds, Anims };
static Screen g_screen = Screen::Root;

static std::string i2s(int n) {
    char buf[32];
    snprintf(buf, sizeof(buf), "%d", n);
    return std::string(buf);
}

static void buildRoot() {
    std::vector<Item> v;
    v.push_back({ "VEHICLES",   i2s((int)g_scan.vehicles.size()) + " mods", !g_scan.vehicles.empty() });
    v.push_back({ "MAPS",       i2s((int)g_scan.maps.size())     + " spots", !g_scan.maps.empty() });
    v.push_back({ "PEDS",       i2s((int)g_scan.peds.size())     + " mods", !g_scan.peds.empty() });
    v.push_back({ "ANIMATIONS", i2s((int)g_scan.anims.size())    + " anims", !g_scan.anims.empty() });
    v.push_back({ "RELOAD",     "rescan folder now", true });
    g_ui.setItems(std::move(v));
    g_ui.cursor = std::min(g_set.cursorRoot, (int)g_ui.items.size() - 1);
    if (g_ui.cursor < 0) g_ui.cursor = 0;
    g_ui.subtitle = "DARK ZONE";
    g_ui.count = "1 / " + i2s((int)g_ui.items.size());
    g_screen = Screen::Root;
}
static void buildVehicles() {
    std::vector<Item> v;
    for (auto& e : g_scan.vehicles) v.push_back({ e.name, e.model, true });
    if (v.empty()) v.push_back({ "(empty)", "drop mods in /data/DARKZONE/vehicles/", false });
    g_ui.setItems(std::move(v));
    g_ui.cursor = std::min(g_set.cursorVehicles, (int)g_ui.items.size() - 1);
    if (g_ui.cursor < 0) g_ui.cursor = 0;
    g_ui.subtitle = "VEHICLES";
    g_ui.count = "1 / " + i2s((int)g_ui.items.size());
    g_screen = Screen::Vehicles;
}
static void buildMaps() {
    std::vector<Item> v;
    for (auto& e : g_scan.maps) v.push_back({ e.name, e.has_coords ? "teleport" : "no coords", e.has_coords });
    if (v.empty()) v.push_back({ "(empty)", "drop mods in /data/DARKZONE/maps/", false });
    g_ui.setItems(std::move(v));
    g_ui.cursor = std::min(g_set.cursorMaps, (int)g_ui.items.size() - 1);
    if (g_ui.cursor < 0) g_ui.cursor = 0;
    g_ui.subtitle = "MAPS";
    g_ui.count = "1 / " + i2s((int)g_ui.items.size());
    g_screen = Screen::Maps;
}
static void buildPeds() {
    std::vector<Item> v;
    for (auto& e : g_scan.peds) v.push_back({ e.name, e.model, true });
    if (v.empty()) v.push_back({ "(empty)", "drop mods in /data/DARKZONE/peds/", false });
    g_ui.setItems(std::move(v));
    g_ui.cursor = std::min(g_set.cursorPeds, (int)g_ui.items.size() - 1);
    if (g_ui.cursor < 0) g_ui.cursor = 0;
    g_ui.subtitle = "PEDS";
    g_ui.count = "1 / " + i2s((int)g_ui.items.size());
    g_screen = Screen::Peds;
}
static void buildAnims() {
    std::vector<Item> v;
    for (auto& e : g_scan.anims) v.push_back({ e.name, "play", true });
    if (v.empty()) v.push_back({ "(empty)", "drop mods in /data/DARKZONE/anims/", false });
    g_ui.setItems(std::move(v));
    g_ui.cursor = std::min(g_set.cursorAnims, (int)g_ui.items.size() - 1);
    if (g_ui.cursor < 0) g_ui.cursor = 0;
    g_ui.subtitle = "ANIMATIONS";
    g_ui.count = "1 / " + i2s((int)g_ui.items.size());
    g_screen = Screen::Anims;
}
static void rememberCursor() {
    switch (g_screen) {
        case Screen::Root:     g_set.cursorRoot     = g_ui.cursor; break;
        case Screen::Vehicles: g_set.cursorVehicles = g_ui.cursor; break;
        case Screen::Maps:     g_set.cursorMaps     = g_ui.cursor; break;
        case Screen::Peds:     g_set.cursorPeds     = g_ui.cursor; break;
        case Screen::Anims:    g_set.cursorAnims    = g_ui.cursor; break;
    }
}
static void doRescan(bool announce) {
    g_scan.scanAll(g_root);
    if (announce) {
        std::string m = i2s((int)g_scan.vehicles.size()) + " vehicles, "
                      + i2s((int)g_scan.maps.size())     + " maps, "
                      + i2s((int)g_scan.peds.size())     + " peds, "
                      + i2s((int)g_scan.anims.size())    + " anims";
        dz_toast("DARK ZONE", m.c_str());
    }
    if (g_ui.open && g_screen == Screen::Root) buildRoot();
}
static void tick() {
    g_ui.draw();
    if (!g_ui.open) return;
    if (g_pad.pressed(BTN_UP)   && g_ui.cursor > 0) { --g_ui.cursor; rememberCursor(); }
    if (g_pad.pressed(BTN_DOWN) && g_ui.cursor + 1 < (int)g_ui.items.size()) { ++g_ui.cursor; rememberCursor(); }
    if (g_pad.pressed(BTN_CROSS)) {
        auto sel = g_ui.items[g_ui.cursor];
        if (!sel.enabled) return;
        switch (g_screen) {
            case Screen::Root: {
                if      (g_ui.cursor == 0) buildVehicles();
                else if (g_ui.cursor == 1) buildMaps();
                else if (g_ui.cursor == 2) buildPeds();
                else if (g_ui.cursor == 3) buildAnims();
                else if (g_ui.cursor == 4) { doRescan(true); buildRoot(); }
                break;
            }
            case Screen::Vehicles: {
                for (auto& e : g_scan.vehicles)
                    if (e.name == sel.label) {
                        Sys::spawnVehicle(e.model);
                        dz_toast("DARK ZONE", ("Spawn: " + e.name).c_str());
                        break;
                    }
                break;
            }
            case Screen::Maps: {
                for (auto& e : g_scan.maps)
                    if (e.name == sel.label && e.has_coords) {
                        Sys::teleport(e.x, e.y, e.z, e.h);
                        dz_toast("DARK ZONE", ("TP: " + e.name).c_str());
                        break;
                    }
                break;
            }
            case Screen::Peds: {
                for (auto& e : g_scan.peds)
                    if (e.name == sel.label) {
                        Sys::spawnPed(e.model);
                        dz_toast("DARK ZONE", ("Ped: " + e.name).c_str());
                        break;
                    }
                break;
            }
            case Screen::Anims: {
                for (auto& e : g_scan.anims)
                    if (e.name == sel.label) {
                        Sys::playAnim(e.model, e.category);
                        dz_toast("DARK ZONE", ("Anim: " + e.name).c_str());
                        break;
                    }
                break;
            }
        }
    }
    if (g_pad.pressed(BTN_CIRCLE)) {
        if (g_screen == Screen::Root) { g_ui.open = false; g_set.save(); }
        else buildRoot();
    }
}
static void* worker(void*) {
    bool comboPrev = false;
    int tickCounter = 0;
    while (g_running.load()) {
        g_pad.poll();
        bool combo = g_pad.combo(BTN_CROSS, BTN_CIRCLE);
        if (combo && !comboPrev) {
            g_ui.open = !g_ui.open;
            if (g_ui.open && g_screen == Screen::Root) buildRoot();
            if (!g_ui.open) g_set.save();
        }
        comboPrev = combo;
        if (g_ui.open) tick();
        if (++tickCounter >= 18750) { tickCounter = 0; doRescan(false); }
        sceKernelUsleep(16000);
    }
    return nullptr;
}
extern "C" int module_start(size_t args, const void* argp) {
    (void)args; (void)argp;
    dz_toast("DARK ZONE", "v1.0 | GTA V 1.53-1.57 | US+EU");
    g_set.root = g_root;
    g_set.load();
    g_font_id = g_set.font_id;
    doRescan(true);
    g_pad.open();
    g_running.store(true);
    pthread_create(&g_thread, nullptr, worker, nullptr);
    return 0;
}
extern "C" int module_stop(size_t args, const void* argp) {
    (void)args; (void)argp;
    g_set.save();
    g_running.store(false);
    g_pad.close();
    Sys::clearSpawned();
    return 0;
}

// main() required by crt1.o when linking with -pie
extern "C" int main(int argc, char** argv) {
    (void)argc; (void)argv;
    return 0;
}
''')

(ROOT / "Makefile").write_text(r'''TARGET           := darkzone
OO_PS4_TOOLCHAIN := /opt/orbis
SRCS := src/main.cpp src/ui.cpp src/scanner.cpp src/settings.cpp src/systems.cpp src/gta_native.cpp
OBJS := $(SRCS:.cpp=.o)
INCLUDES := -I$(OO_PS4_TOOLCHAIN)/include -I$(OO_PS4_TOOLCHAIN)/include/c++/v1 -Isrc
CFLAGS   := --target=x86_64-pc-freebsd12-elf -fPIC -funwind-tables -O2 -std=c++17 \
            -fno-exceptions -fno-rtti -fno-threadsafe-statics \
            -isysroot $(OO_PS4_TOOLCHAIN) $(INCLUDES) \
            -include src/compat.h
LDFLAGS  := -m elf_x86_64 -pie --script $(OO_PS4_TOOLCHAIN)/link.x --eh-frame-hdr \
            -L$(OO_PS4_TOOLCHAIN)/lib \
            $(OO_PS4_TOOLCHAIN)/lib/crt1.o \
            $(OO_PS4_TOOLCHAIN)/lib/libc++.a \
            $(OO_PS4_TOOLCHAIN)/lib/libc++abi.a \
            -lc -lpthread -lSceLibcInternal -lkernel -lScePad
all: $(TARGET).sprx
%.o: %.cpp
	clang++ $(CFLAGS) -c $< -o $@
$(TARGET).elf: $(OBJS)
	ld.lld $(OBJS) -o $@ $(LDFLAGS)
$(TARGET).oelf: $(TARGET).elf
	$(OO_PS4_TOOLCHAIN)/bin/linux/create-fself -in=$< -out=$@ --eboot "$(TARGET).sprx" --paid 0x3800000000000011
$(TARGET).sprx: $(TARGET).oelf
	mv $< $@
clean:
	rm -f $(OBJS) $(TARGET).elf $(TARGET).oelf $(TARGET).sprx
''')
print("OK -> /app/dz")
PYEOF

RUN cd /app/dz && make -j 2>&1 | tee /tmp/build.log; test -f /app/dz/darkzone.sprx

RUN set -eux; \
    STAGE=/app/stage/DARKZONE; \
    mkdir -p $STAGE/vehicles $STAGE/maps $STAGE/peds $STAGE/anims $STAGE/settings; \
    cp /app/dz/darkzone.sprx $STAGE/; \
    \
    for v in "adder:Adder:super" "zentorno:Zentorno:super" "t20:T20:super" \
             "osiris:Osiris:super" "entityxf:Entity XF:super" "cheetah:Cheetah:super" \
             "sultan:Sultan:sports" "kuruma:Kuruma:sports" "elegy2:Elegy RH8:sports" \
             "comet2:Comet:sports" "banshee:Banshee:sports" "infernus:Infernus:super"; do \
        IFS=: read -r model name cat <<< "$v"; \
        mkdir -p $STAGE/vehicles/$model; \
        printf "name=%s\nmodel=%s\ncategory=%s\n" "$name" "$model" "$cat" > $STAGE/vehicles/$model/mod.txt; \
    done; \
    \
    for m in "airport:Airport:-1034.6:-2733.6:13.9" \
             "maze_bank:Maze Bank Roof:-75:-818:326" \
             "chiliad:Mount Chiliad:450:5566:806" \
             "zancudo:Fort Zancudo:-2359.6:3248.5:32.8" \
             "sandy:Sandy Shores:1700:3700:35" \
             "paleto:Paleto Bay:-137:6366:31" \
             "vespucci:Vespucci Beach:-1370:-1250:4"; do \
        IFS=: read -r dir name x y z <<< "$m"; \
        mkdir -p $STAGE/maps/$dir; \
        printf "name=%s\nx=%s\ny=%s\nz=%s\nh=0\n" "$name" "$x" "$y" "$z" > $STAGE/maps/$dir/mod.txt; \
    done; \
    \
    mkdir -p $STAGE/maps/almatar; \
    printf 'name=المطار الدولي\nx=-1034.6\ny=-2733.6\nz=13.9\nh=0\n' > $STAGE/maps/almatar/mod.txt; \
    \
    for p in "michael:Michael:player_zero" "franklin:Franklin:player_one" "trevor:Trevor:player_two" \
             "cop:Cop:s_m_y_cop_01" "swat:SWAT:s_m_y_swat_01"; do \
        IFS=: read -r dir name model <<< "$p"; \
        mkdir -p $STAGE/peds/$dir; \
        printf "name=%s\nmodel=%s\n" "$name" "$model" > $STAGE/peds/$dir/mod.txt; \
    done; \
    \
    mkdir -p $STAGE/anims/thriller; \
    printf 'name=Thriller\ndict=mini@strip_club@private_dance@part1\nclip=priv_dance_p1\n' > $STAGE/anims/thriller/mod.txt; \
    mkdir -p $STAGE/anims/clap; \
    printf 'name=Clap\ndict=amb@world_human_cheering@male_a\nclip=base\n' > $STAGE/anims/clap/mod.txt; \
    \
    printf '# DARK ZONE settings\nfont=4\ncursorRoot=0\ncursorVehicles=0\ncursorMaps=0\ncursorPeds=0\ncursorAnims=0\n' > $STAGE/settings/config.txt; \
    \
    printf '# DARK ZONE — GTA V PS4\n# Supports: 1.53 -> 1.57 (focus 1.56)\n# Regions: US (CUSA00419) + EU/UK (CUSA00411)\n\n[CUSA00419]\n/data/GoldHEN/plugins/darkzone.sprx=true\n\n[CUSA00411]\n/data/GoldHEN/plugins/darkzone.sprx=true\n' > /app/stage/plugins.ini; \
    \
    printf 'DARK ZONE v1.0 — GTA V PS4 Mod Menu\n\nSUPPORTED\n=========\n  GTA V 1.53 -> 1.57 (focus 1.56)\n  Regions: US (CUSA00419) + EU/UK (CUSA00411)\n\nINSTALL\n=======\n1. FTP DARKZONE/ folder -> /data/DARKZONE/\n2. darkzone.sprx -> /data/GoldHEN/plugins/darkzone.sprx\n3. plugins.ini -> /data/GoldHEN/plugins.ini\n4. Reboot PS4 (full)\n5. Launch GTA V\n6. Notification: "DARK ZONE v1.0"\n7. Press X + O\n\nMENU\n====\n  VEHICLES   /data/DARKZONE/vehicles/<name>/mod.txt\n  MAPS       /data/DARKZONE/maps/<name>/mod.txt\n  PEDS       /data/DARKZONE/peds/<name>/mod.txt\n  ANIMATIONS /data/DARKZONE/anims/<name>/mod.txt\n  RELOAD     rescan now\n\nARABIC\n======\nPut UTF-8 Arabic in name= fields. If it shows boxes,\ntry font=7 or font=8 in settings/config.txt.\n\nCONTROLS\n========\n  X + O   open / close\n  UP/DOWN navigate\n  X       activate\n  O       back\n\nNO ORBX NEEDED\n' > $STAGE/README.txt; \
    \
    cd /app/stage && zip -r /app/DARKZONE.zip *; \
    ls -la /app/DARKZONE.zip

RUN cat > /app/server.py << 'PYEOF'
import http.server, socketserver, os, sys
PORT = int(os.environ.get("PORT", "8080"))
ZIP = "/app/DARKZONE.zip"

PAGE = """<!doctype html>
<html><head><meta charset="utf-8"><title>DARK ZONE</title>
<style>
body { font-family: sans-serif; padding: 24px; background:#0a0618; color:#e8e0f5; }
h1 { color:#3a90ff; letter-spacing:2px; }
a.dl { display:inline-block; padding:12px 24px; background:#3a90ff; color:#000;
       text-decoration:none; border-radius:6px; font-weight:bold; margin:12px 0; }
pre { background:#111; padding:12px; border-radius:6px; color:#c8c8c8; overflow:auto; }
small { color:#888; }
</style></head><body>
<h1>DARK ZONE v1.0</h1>
<p>GTA V PS4 — 1.53 → 1.57 (focus 1.56) &nbsp;|&nbsp; US + EU</p>
<a class="dl" href="/dl">⬇ DARKZONE.zip</a>
<h3>Install</h3>
<pre>1. Unzip
2. DARKZONE/  →  /data/DARKZONE/
3. darkzone.sprx  →  /data/GoldHEN/plugins/darkzone.sprx
4. plugins.ini  →  /data/GoldHEN/plugins.ini
5. Reboot PS4, launch GTA V
6. Press X + O</pre>
<h3>Menu</h3>
<pre>VEHICLES   /data/DARKZONE/vehicles/&lt;name&gt;/mod.txt
MAPS       /data/DARKZONE/maps/&lt;name&gt;/mod.txt
PEDS       /data/DARKZONE/peds/&lt;name&gt;/mod.txt
ANIMATIONS /data/DARKZONE/anims/&lt;name&gt;/mod.txt
RELOAD     rescan folder</pre>
<p><small>No Orbx needed &nbsp;|&nbsp; Auto-scan every 5 min &nbsp;|&nbsp; Arabic supported</small></p>
</body></html>"""

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/", ""):
            body = PAGE.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/dl":
            if not os.path.isfile(ZIP):
                self.send_response(404); self.end_headers(); return
            self.send_response(200)
            self.send_header("Content-Type", "application/zip")
            self.send_header("Content-Length", str(os.path.getsize(ZIP)))
            self.send_header("Content-Disposition",
                             'attachment; filename="DARKZONE.zip"')
            self.end_headers()
            with open(ZIP, "rb") as f:
                while True:
                    c = f.read(65536)
                    if not c: break
                    self.wfile.write(c)
        elif self.path == "/health":
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.end_headers()
            self.wfile.write(b"ok")
        else:
            self.send_response(404); self.end_headers()
    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("0.0.0.0", PORT), H) as s:
    sys.stderr.write("DARK ZONE server on port %d\n" % PORT)
    s.serve_forever()
PYEOF

EXPOSE 8080
CMD ["python3", "/app/server.py"]