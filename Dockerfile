FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld zip unzip python3 curl wget ca-certificates file \
    && rm -rf /var/lib/apt/lists/*

# iOS SDK (theos/sdks)
RUN set -eux; \
    curl -sSL -o /tmp/sdks.zip https://github.com/theos/sdks/archive/refs/heads/master.zip; \
    unzip -q /tmp/sdks.zip -d /tmp/sdkx; \
    SDK=$(find /tmp/sdkx -maxdepth 2 -type d -name 'iPhoneOS*.sdk' | sort -V | tail -1); \
    echo "SDK=$SDK"; \
    mkdir -p /opt/sdk; \
    cp -a "$SDK" /opt/sdk/iPhoneOS.sdk; \
    rm -rf /tmp/sdkx /tmp/sdks.zip; \
    ls /opt/sdk/iPhoneOS.sdk/usr/lib | head -5

WORKDIR /app

# ─────────────────────────────── Tweak.m
RUN cat > Tweak.m << 'M_EOF'
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <string.h>
#include <stdlib.h>

static IMP g_origAddObserver = NULL;

static void my_addObserver(id self, SEL _cmd, id observer, SEL selector, id name, id object) {
    if ([name isKindOfClass:[NSString class]] &&
        [(NSString *)name isEqualToString:@"UIApplicationUserDidTakeScreenshotNotification"]) {
        return; // swallow — Snapchat never learns about the screenshot
    }
    ((void (*)(id, SEL, id, SEL, id, id))g_origAddObserver)(self, _cmd, observer, selector, name, object);
}

static void noop(id self, SEL _cmd) {}

static void swizzleAll(void) {
    Class nc = objc_getClass("NSNotificationCenter");
    if (nc) {
        Method m = class_getInstanceMethod(nc, sel_registerName("addObserver:selector:name:object:"));
        if (m) g_origAddObserver = method_setImplementation(m, (IMP)my_addObserver);
    }
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * count);
    if (!classes) return;
    objc_getClassList(classes, count);
    for (int i = 0; i < count; i++) {
        unsigned int n = 0;
        Method *methods = class_copyMethodList(classes[i], &n);
        for (unsigned int j = 0; j < n; j++) {
            const char *nm = sel_getName(method_getName(methods[j]));
            if (!nm || !strstr(nm, "Typing")) continue;
            const char *rt = method_getTypeEncoding(methods[j]);
            if (rt && rt[0] == 'v') method_setImplementation(methods[j], (IMP)noop);
        }
        free(methods);
    }
    free(classes);
}

__attribute__((constructor))
static void snap_saver_init(void) { swizzleAll(); }
M_EOF

# ─────────────────────────────── build dylib
RUN set -eux; \
    clang -target arm64-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk \
        -fobjc-arc -c Tweak.m -o Tweak.o; \
    LD64=$(command -v ld64.lld || command -v ld64.lld-14 || command -v ld64.lld-15 || true); \
    if [ -z "$LD64" ]; then LD64="clang -fuse-ld=lld"; fi; \
    echo "using linker: $LD64"; \
    $LD64 -arch arm64 -platform_version ios 15.0 15.0 -dylib \
        -syslibroot /opt/sdk/iPhoneOS.sdk \
        -L/opt/sdk/iPhoneOS.sdk/usr/lib \
        -framework Foundation -lobjc \
        -install_name @executable_path/SnapSaver.dylib \
        -o SnapSaver.dylib Tweak.o; \
    file SnapSaver.dylib; \
    ls -la SnapSaver.dylib

# ─────────────────────────────── README + zip
RUN cat > README.txt << 'R_EOF'
SnapSaver.dylib — iOS, no jailbreak
====================================

WHAT IT DOES
  • Blocks Snapchat's "screenshot taken" notification
  • Kills the "typing…" indicator

HOW TO USE (with ESign)
  1) Open ESign → import a DECRYPTED Snapchat IPA
     (App Store IPA is encrypted; use any IPA library that gives decrypted ones)
  2) Long-press the IPA in ESign → Modify / 注入 dylib
  3) Pick SnapSaver.dylib from this zip
  4) Save, then Sign with your certificate
  5) Install → open Snapchat
  6) Take a screenshot — the other person gets no alert
  7) Type — the other person sees no "typing…"

NOTES
  • Works on iOS 15+ (arm64)
  • No MobileSubstrate needed
  • Snapchat updates may break selectors — re-download if a version stops working
  • Snapchat's server still analyzes behaviour — use a secondary account
R_EOF

RUN zip -j SnapSaver.zip SnapSaver.dylib README.txt && ls -la SnapSaver.zip

# ─────────────────────────────── server.py
RUN cat > server.py << 'PY_EOF'
import http.server, socketserver, os, urllib.parse

PORT = int(os.environ.get("PORT", "8080"))
DIR = "/app"

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if path in ("/", ""):
            files = [f for f in sorted(os.listdir(DIR)) if f.endswith((".zip", ".dylib"))]
            body = ("<html><body style='font-family:sans-serif;padding:20px;"
                    "background:#111;color:#eee'><h1>SnapSaver build</h1>")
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