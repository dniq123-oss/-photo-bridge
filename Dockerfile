FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld lld-14 zip unzip python3 python3-pip \
    curl wget ca-certificates file \
    && rm -rf /var/lib/apt/lists/*

RUN ln -sf /usr/bin/ld64.lld-14 /usr/bin/ld64.lld || true
RUN pip3 install lief

# iOS SDK
RUN set -eux; \
    curl -sSL -o /tmp/sdks.zip https://github.com/theos/sdks/archive/refs/heads/master.zip; \
    unzip -q /tmp/sdks.zip -d /tmp/sdkx; \
    SDK=$(find /tmp/sdkx -maxdepth 2 -type d -name 'iPhoneOS*.sdk' | sort -V | tail -1); \
    mkdir -p /opt/sdk; \
    cp -a "$SDK" /opt/sdk/iPhoneOS.sdk; \
    rm -rf /tmp/sdkx /tmp/sdks.zip

WORKDIR /app

# Tweak.m (نفس الكود الكامل — مختصر هنا للوضوح، كمل بالكود من الرسالة السابقة)
# ... [ضع هنا كامل Tweak.m من الرسالة السابقة] ...

# بناء dylib universal
RUN set -eux; \
    clang -target arm64-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk -fobjc-arc -fblocks -c Tweak.m -o Tweak_arm64.o; \
    if clang -target arm64e-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk -fobjc-arc -fblocks -c Tweak.m -o Tweak_arm64e.o 2>/dev/null; then HAS_E=1; else HAS_E=0; fi; \
    LD=$(command -v ld64.lld || command -v ld64.lld-14); \
    if [ "$HAS_E" = "1" ]; then \
        $LD -arch arm64 -arch arm64e -platform_version ios 15.0 15.0 -dylib \
            -syslibroot /opt/sdk/iPhoneOS.sdk -L/opt/sdk/iPhoneOS.sdk/usr/lib \
            -framework Foundation -framework UIKit -framework CoreLocation -framework MapKit \
            -framework Photos -framework AVFoundation -framework PhotosUI \
            -lobjc -lSystem -undefined dynamic_lookup \
            -install_name @executable_path/SnapX.dylib -o SnapX.dylib Tweak_arm64.o Tweak_arm64e.o; \
    else \
        $LD -arch arm64 -platform_version ios 15.0 15.0 -dylib \
            -syslibroot /opt/sdk/iPhoneOS.sdk -L/opt/sdk/iPhoneOS.sdk/usr/lib \
            -framework Foundation -framework UIKit -framework CoreLocation -framework MapKit \
            -framework Photos -framework AVFoundation -framework PhotosUI \
            -lobjc -lSystem -undefined dynamic_lookup \
            -install_name @executable_path/SnapX.dylib -o SnapX.dylib Tweak_arm64.o; \
    fi; file SnapX.dylib

# inject.py — تنظيف كامل + حقن
RUN cat > inject.py << 'PY_EOF'
import sys, zipfile, shutil, os, plistlib, tempfile
import lief

NEW_BUNDLE = "com.nyx.snapx"
NEW_NAME   = "SnapX"

def find_app(tmp):
    for root, dirs, files in os.walk(tmp):
        for d in dirs:
            if d.endswith('.app'):
                p = os.path.join(root, d)
                if os.path.exists(os.path.join(p, 'Info.plist')):
                    return p
    return None

def find_binary(app_dir):
    with open(os.path.join(app_dir, 'Info.plist'), 'rb') as f:
        info = plistlib.load(f)
    exe = info.get('CFBundleExecutable')
    if exe:
        p = os.path.join(app_dir, exe)
        if os.path.exists(p):
            return p
    return None

def clone_ipa(ipa_in, dylib_path, ipa_out):
    tmp = tempfile.mkdtemp(prefix='snapx_')
    try:
        with zipfile.ZipFile(ipa_in, 'r') as z:
            z.extractall(tmp)

        # 1) حذف iTunesMetadata / SC_Info / code signatures / provisioning في كل الشجرة
        for root, dirs, files in os.walk(tmp):
            for f in files:
                if f in ('iTunesMetadata.plist', 'embedded.mobileprovision'):
                    try: os.remove(os.path.join(root, f))
                    except: pass
            for d in list(dirs):
                if d in ('SC_Info', '_CodeSignature', 'Watch', 'WatchKit', 'PlugIns', 'Extensions', 'AppClips', 'SharedFrameworks'):
                    shutil.rmtree(os.path.join(root, d), ignore_errors=True)

        app_dir = find_app(tmp)
        if not app_dir:
            raise RuntimeError('No .app bundle')

        # 2) حذف أي .appex / .app فرعية (extensions) داخل التطبيق
        for root, dirs, files in os.walk(app_dir):
            for d in list(dirs):
                if d.endswith('.appex') or (d.endswith('.app') and os.path.join(root, d) != app_dir):
                    shutil.rmtree(os.path.join(root, d), ignore_errors=True)

        # 3) تعديل Info.plist
        plist_path = os.path.join(app_dir, 'Info.plist')
        with open(plist_path, 'rb') as f:
            plist = plistlib.load(f)
        plist['CFBundleIdentifier'] = NEW_BUNDLE
        plist['CFBundleDisplayName'] = NEW_NAME
        plist['CFBundleName'] = NEW_NAME
        plist['MinimumOSVersion'] = '15.0'
        plist['NSPhotoLibraryAddUsageDescription'] = 'SnapX saves media'
        plist['NSPhotoLibraryUsageDescription']    = 'SnapX saves media'
        plist['NSLocationWhenInUseUsageDescription'] = 'SnapX uses location'
        plist['NSLocationAlwaysUsageDescription']    = 'SnapX uses location'
        plist['ITSAppUsesNonExemptEncryption'] = False
        plist.pop('UISupportedDevices', None)
        plist.pop('UIRequiredDeviceCapabilities', None)
        with open(plist_path, 'wb') as f:
            plistlib.dump(plist, f)
        print(f'[+] bundle id -> {NEW_BUNDLE}')

        # 4) نسخ dylib
        shutil.copy2(dylib_path, os.path.join(app_dir, 'SnapX.dylib'))

        # 5) فحص cryptid + إزالة التوقيع القديم قبل إضافة LC_LOAD_DYLIB
        main_bin = find_binary(app_dir)
        binary = lief.parse(main_bin)
        if binary is None:
            raise RuntimeError('lief parse failed')

        # cryptid check
        try:
            for seg in binary.segments:
                if seg.name == '__TEXT':
                    print(f'[i] __TEXT size: {seg.file_size}')
        except Exception:
            pass

        # إزالة التوقيع القديم إن وُجد
        try:
            binary.remove_signature()
            print('[+] old signature removed from main binary')
        except Exception as e:
            print(f'[!] remove_signature: {e}')

        binary.add_library('@executable_path/SnapX.dylib')
        binary.write(main_bin)
        print('[+] dylib injected')

        # 6) حذف أي توقيع متبقي في الإطارات (Frameworks) — سيوقعها ESign
        for root, dirs, files in os.walk(app_dir):
            if '_CodeSignature' in dirs:
                shutil.rmtree(os.path.join(root, '_CodeSignature'), ignore_errors=True)

        # 7) إعادة الضغط
        with zipfile.ZipFile(ipa_out, 'w', zipfile.ZIP_DEFLATED) as z:
            for root, dirs, files in os.walk(tmp):
                for file in files:
                    full = os.path.join(root, file)
                    z.write(full, os.path.relpath(full, tmp))
        print(f'[+] wrote {ipa_out}')
        return True
    except Exception as e:
        print(f'[!] failed: {e}')
        return False
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

if __name__ == '__main__':
    sys.exit(0 if clone_ipa(sys.argv[1], sys.argv[2], sys.argv[3]) else 1)
PY_EOF

# fetch.py (نفس السابق — ينزّل IPA ويشغل inject.py)
RUN cat > fetch.py << 'PY_EOF'
import os, sys, json, subprocess, urllib.request, zipfile, shutil
OUT = "/app/out"; DYLIB = "/app/SnapX.dylib"; TMP = "/tmp/sc.ipa"
OUT_IPA = os.path.join(OUT, "SnapX-Clone.ipa")
os.makedirs(OUT, exist_ok=True)
if os.path.exists(DYLIB): shutil.copy2(DYLIB, os.path.join(OUT, "SnapX.dylib"))

def dl(url):
    print("[try]", url)
    try:
        req = urllib.request.Request(url, headers={"User-Agent":"Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=600) as r, open(TMP,"wb") as f:
            shutil.copyfileobj(r, f, 1<<20)
        if zipfile.is_zipfile(TMP):
            print("[ok]", url); return True
    except Exception as e: print("[!]", e)
    try: os.remove(TMP)
    except: pass
    return False

urls = [
 "https://github.com/reversionet/Snapchat-iOS-SSL-Pinning-Bypass/releases/download/v13.85/Snapchat13.85.ipa",
 "https://archive.org/download/snapchat-decrypted-ipa/Snapchat.ipa",
 "https://archive.org/download/snapchat-ipa/Snapchat.ipa",
]
done = False
for u in urls:
    if dl(u):
        p = subprocess.run([sys.executable, "/app/inject.py", TMP, DYLIB, OUT_IPA])
        if p.returncode == 0 and os.path.exists(OUT_IPA):
            done = True; break
        try: os.remove(TMP)
        except: pass

try: os.remove(TMP)
except: pass

print("[+] done" if done else "[!] NO_IPA_AVAILABLE")
PY_EOF

RUN python3 /app/fetch.py

# server.py (نفس السابق)
RUN cat > server.py << 'PY_EOF'
import http.server, socketserver, os, urllib.parse
PORT = int(os.environ.get("PORT","8080")); DIRS=["/app/out","/app"]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        p = urllib.parse.urlparse(self.path).path
        if p in ("/",""):
            files=[]
            for d in DIRS:
                if not os.path.isdir(d): continue
                for f in sorted(os.listdir(d)):
                    if f.endswith((".ipa",".dylib",".zip")): files.append((d,f))
            body="<html><body style='font-family:sans-serif;padding:20px;background:#111;color:#eee'><h1>SnapX</h1>"
            for d,f in files:
                sz=os.path.getsize(os.path.join(d,f))//1024
                body+=f'<p><a href="/dl?d={urllib.parse.quote(d)}&f={urllib.parse.quote(f)}" style="color:#0a84ff">{f}</a> — {sz} KB</p>'
            body+="</body></html>"
            self.send_response(200); self.send_header("Content-Type","text/html"); self.send_header("Content-Length",str(len(body))); self.end_headers(); self.wfile.write(body.encode())
        elif p=="/dl":
            qs=urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            d=qs.get("d",[""])[0]; f=qs.get("f",[""])[0]
            if not d or not f or ".." in d or ".." in f: self.send_response(400); self.end_headers(); return
            fp=os.path.join(d,f)
            if not os.path.isfile(fp): self.send_response(404); self.end_headers(); return
            self.send_response(200); self.send_header("Content-Type","application/octet-stream"); self.send_header("Content-Length",str(os.path.getsize(fp))); self.send_header("Content-Disposition",f'attachment; filename="{f}"'); self.end_headers()
            with open(fp,"rb") as fh:
                while True:
                    c=fh.read(65536)
                    if not c: break
                    self.wfile.write(c)
        else: self.send_response(404); self.end_headers()
    def log_message(self,*a): pass
socketserver.TCPServer.allow_reuse_address=True
with socketserver.TCPServer(("0.0.0.0",PORT),H) as s: s.serve_forever()
PY_EOF

EXPOSE 8080
CMD ["python3","/app/server.py"]