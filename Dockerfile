FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld lld-14 zip unzip python3 python3-pil \
    curl wget ca-certificates file \
    && rm -rf /var/lib/apt/lists/*

RUN ln -sf /usr/bin/ld64.lld-14 /usr/bin/ld64.lld || true

# iOS SDK
RUN set -eux; \
    curl -sSL -o /tmp/sdks.zip https://github.com/theos/sdks/archive/refs/heads/master.zip; \
    unzip -q /tmp/sdks.zip -d /tmp/sdkx; \
    SDK=$(find /tmp/sdkx -maxdepth 2 -type d -name 'iPhoneOS*.sdk' | sort -V | tail -1); \
    mkdir -p /opt/sdk; \
    cp -a "$SDK" /opt/sdk/iPhoneOS.sdk; \
    rm -rf /tmp/sdkx /tmp/sdks.zip

WORKDIR /app
RUN mkdir -p build/JailbreakWatch.app

# ─────────────── توليد الأيقونات
RUN python3 - << 'PY'
from PIL import Image, ImageDraw
import os
os.makedirs("build/JailbreakWatch.app", exist_ok=True)
colors = {
    "": (10, 132, 255),
    "IconBlue": (10, 132, 255),
    "IconGreen": (52, 199, 89),
    "IconRed": (255, 59, 48),
    "IconPurple": (175, 82, 222),
}
for name, color in colors.items():
    for scale, suffix in [(2, "@2x"), (3, "@3x")]:
        size = 60 * scale
        img = Image.new("RGB", (size, size), color)
        d = ImageDraw.Draw(img)
        c = size // 2
        r = size // 4
        d.ellipse([c - r, c - r, c + r, c + r], outline=(255, 255, 255), width=size//15)
        d.line([c + r//2, c + r//2, c + r*2//3, c + r*2//3], fill=(255, 255, 255), width=size//12)
        fname = f"build/JailbreakWatch.app/{name}-60{suffix}.png" if name else f"build/JailbreakWatch.app/Icon-60{suffix}.png"
        img.save(fname)
PY

# ─────────────── main.m
RUN cat > main.m << 'M_EOF'
#import <UIKit/UIKit.h>
#import "AppDelegate.h"
int main(int argc, char * argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
M_EOF

# ─────────────── AppDelegate
RUN cat > AppDelegate.h << 'H_EOF'
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
@interface AppDelegate : UIResponder <UIApplicationDelegate, UNUserNotificationCenterDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
H_EOF

RUN cat > AppDelegate.m << 'M_EOF'
#import "AppDelegate.h"
#import "ViewController.h"

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    ViewController *vc = [ViewController new];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:vc];
    [self.window makeKeyAndVisible];

    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    center.delegate = self;
    [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
        completionHandler:^(BOOL granted, NSError *error) {}];
    return YES;
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound);
}
@end
M_EOF

# ─────────────── ViewController
RUN cat > ViewController.h << 'H_EOF'
#import <UIKit/UIKit.h>
@interface ViewController : UIViewController
@end
H_EOF

RUN cat > ViewController.m << 'M_EOF'
#import "ViewController.h"
#import <UserNotifications/UserNotifications.h>

@interface ViewController ()
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) NSMutableSet *seenItems;
- (void)checkNow;
- (void)testNotif;
- (void)promptName;
- (void)promptIcon;
- (void)fireNotification:(NSString *)title body:(NSString *)body;
@end

@implementation ViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:@"app_title"];
    self.title = saved.length > 0 ? saved : @"JB Watch";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    self.seenItems = [NSMutableSet new];
    NSArray *savedArr = [[NSUserDefaults standardUserDefaults] arrayForKey:@"seen"];
    if (savedArr) [self.seenItems addObjectsFromArray:savedArr];

    CGFloat w = self.view.bounds.size.width - 40;
    CGFloat y = 100;

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 90)];
    self.statusLabel.text = @"Tap 'Check Now' to search GitHub for new iOS 27 jailbreak releases.";
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.font = [UIFont systemFontOfSize:14];
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
    [self.view addSubview:self.statusLabel];
    y += 110;

    NSArray *titles = @[@"🔍 Check Now", @"🔔 Test Notification", @"✏️ Change Name", @"🎨 Change Icon"];
    NSArray *colors = @[[UIColor systemBlueColor], [UIColor systemGreenColor], [UIColor systemPurpleColor], [UIColor systemTealColor]];
    SEL actions[4] = {@selector(checkNow), @selector(testNotif), @selector(promptName), @selector(promptIcon)};

    for (int i = 0; i < 4; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:titles[i] forState:UIControlStateNormal];
        b.frame = CGRectMake(20, y, w, 55);
        b.backgroundColor = colors[i];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
        b.layer.cornerRadius = 12;
        [b addTarget:self action:actions[i] forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:b];
        y += 75;
    }
}

- (void)checkNow {
    self.statusLabel.text = @"Checking GitHub...";
    NSURL *url = [NSURL URLWithString:@"https://api.github.com/search/repositories?q=ios+27+jailbreak+in:name,description&sort=updated&order=desc&per_page=15"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"JBWatch" forHTTPHeaderField:@"User-Agent"];

    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                self.statusLabel.text = [NSString stringWithFormat:@"Error: %@", error.localizedDescription];
                return;
            }
            NSError *jsonErr = nil;
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
            NSArray *items = json[@"items"];
            if (![items isKindOfClass:[NSArray class]]) {
                self.statusLabel.text = @"No results";
                return;
            }
            NSInteger newCount = 0;
            for (NSDictionary *item in items) {
                NSString *fn = item[@"full_name"];
                if (fn && ![self.seenItems containsObject:fn]) {
                    [self.seenItems addObject:fn];
                    newCount++;
                }
            }
            [[NSUserDefaults standardUserDefaults] setObject:[self.seenItems allObjects] forKey:@"seen"];
            [[NSUserDefaults standardUserDefaults] synchronize];

            if (newCount > 0) {
                self.statusLabel.text = [NSString stringWithFormat:@"🆕 %ld new repos found!", (long)newCount];
                [self fireNotification:@"Jailbreak Watch" body:[NSString stringWithFormat:@"%ld new iOS 27 jailbreak repos found on GitHub", (long)newCount]];
            } else {
                self.statusLabel.text = [NSString stringWithFormat:@"Checked %ld repos — nothing new", (long)items.count];
            }
        });
    }] resume];
}

- (void)testNotif {
    [self fireNotification:@"🔔 Test Notification" body:@"If you see this, notifications are working!"];
    self.statusLabel.text = @"Test notification sent";
}

- (void)fireNotification:(NSString *)title body:(NSString *)body {
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        if (settings.authorizationStatus != UNAuthorizationStatusAuthorized) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIAlertController *al = [UIAlertController alertControllerWithTitle:@"Notifications off"
                    message:@"Enable notifications in Settings"
                    preferredStyle:UIAlertControllerStyleAlert];
                [al addAction:[UIAlertAction actionWithTitle:@"Open Settings" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:UIApplicationOpenSettingsURLString] options:@{} completionHandler:nil];
                }]];
                [al addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
                [self presentViewController:al animated:YES completion:nil];
            });
            return;
        }
        UNMutableNotificationContent *content = [UNMutableNotificationContent new];
        content.title = title;
        content.body = body;
        content.sound = [UNNotificationSound defaultSound];
        UNTimeIntervalNotificationTrigger *trigger = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:1.0 repeats:NO];
        UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:[NSUUID UUID].UUIDString content:content trigger:trigger];
        [center addNotificationRequest:req withCompletionHandler:^(NSError *e) {
            if (e) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"Notification error"
                        message:e.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
                    [al addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                    [self presentViewController:al animated:YES completion:nil];
                });
            }
        }];
    }];
}

- (void)promptName {
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"App Name" message:@"Enter new title" preferredStyle:UIAlertControllerStyleAlert];
    [al addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.text = self.title; }];
    [al addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *n = al.textFields.firstObject.text;
        if (n.length > 0) {
            [[NSUserDefaults standardUserDefaults] setObject:n forKey:@"app_title"];
            [[NSUserDefaults standardUserDefaults] synchronize];
            self.title = n;
        }
    }]];
    [al addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:al animated:YES completion:nil];
}

- (void)promptIcon {
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"Change Icon" message:@"" preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray *names = @[@"Default (Blue)", @"Green", @"Red", @"Purple"];
    NSArray *ids = @[@"", @"IconGreen", @"IconRed", @"IconPurple"];
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *label = names[i];
        NSString *ident = ids[i];
        [al addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSString *identToUse = ident.length > 0 ? ident : nil;
            [[UIApplication sharedApplication] setAlternateIconName:identToUse completionHandler:^(NSError *err) {
                if (err) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        UIAlertController *e = [UIAlertController alertControllerWithTitle:@"Icon Error" message:err.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
                        [e addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                        [self presentViewController:e animated:YES completion:nil];
                    });
                }
            }];
        }]];
    }
    [al addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:al animated:YES completion:nil];
}
@end
M_EOF

# ─────────────── compile ObjC
RUN set -eux; \
    clang -target arm64-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk -fobjc-arc -fblocks -c main.m -o main.o; \
    clang -target arm64-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk -fobjc-arc -fblocks -c AppDelegate.m -o AppDelegate.o; \
    clang -target arm64-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk -fobjc-arc -fblocks -c ViewController.m -o ViewController.o

# ─────────────── link executable
RUN set -eux; \
    LD=$(command -v ld64.lld || command -v ld64.lld-14); \
    CRT1=$(find /opt/sdk/iPhoneOS.sdk -name crt1.o | head -1); \
    $LD -arch arm64 -platform_version ios 15.0 15.0 -execute \
        -syslibroot /opt/sdk/iPhoneOS.sdk -L/opt/sdk/iPhoneOS.sdk/usr/lib \
        -framework UIKit -framework Foundation -framework UserNotifications \
        -lobjc -lSystem -undefined dynamic_lookup -e _main \
        -o build/JailbreakWatch.app/JailbreakWatch \
        $CRT1 main.o AppDelegate.o ViewController.o || \
    ( $LD -arch arm64 -platform_version ios 15.0 15.0 -execute \
        -syslibroot /opt/sdk/iPhoneOS.sdk -L/opt/sdk/iPhoneOS.sdk/usr/lib \
        -framework UIKit -framework Foundation -framework UserNotifications \
        -lobjc -lSystem -undefined dynamic_lookup -e _main \
        -o build/JailbreakWatch.app/JailbreakWatch \
        main.o AppDelegate.o ViewController.o ); \
    chmod +x build/JailbreakWatch.app/JailbreakWatch; \
    file build/JailbreakWatch.app/JailbreakWatch

# ─────────────── Info.plist
RUN cat > build/JailbreakWatch.app/Info.plist << 'P_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>JailbreakWatch</string>
    <key>CFBundleIdentifier</key><string>com.nyx.jbwatch</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>JailbreakWatch</string>
    <key>CFBundleDisplayName</key><string>JB Watch</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSRequiresIPhoneOS</key><true/>
    <key>MinimumOSVersion</key><string>15.0</string>
    <key>UILaunchScreen</key><dict/>
    <key>UIRequiredDeviceCapabilities</key><array><string>arm64</string></array>
    <key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationPortrait</string></array>
    <key>CFBundleIcons</key>
    <dict>
        <key>CFBundlePrimaryIcon</key>
        <dict>
            <key>CFBundleIconFiles</key>
            <array><string>Icon-60</string></array>
        </dict>
        <key>CFBundleAlternateIcons</key>
        <dict>
            <key>IconBlue</key>
            <dict><key>CFBundleIconFiles</key><array><string>IconBlue-60</string></array></dict>
            <key>IconGreen</key>
            <dict><key>CFBundleIconFiles</key><array><string>IconGreen-60</string></array></dict>
            <key>IconRed</key>
            <dict><key>CFBundleIconFiles</key><array><string>IconRed-60</string></array></dict>
            <key>IconPurple</key>
            <dict><key>CFBundleIconFiles</key><array><string>IconPurple-60</string></array></dict>
        </dict>
    </dict>
</dict>
</plist>
P_EOF

# ─────────────── package IPA
RUN set -eux; \
    rm -rf Payload; mkdir -p Payload; \
    cp -r build/JailbreakWatch.app Payload/; \
    zip -qr JailbreakWatch.ipa Payload; \
    cp JailbreakWatch.ipa /app/JailbreakWatch.ipa; \
    ls -la /app/JailbreakWatch.ipa

# ─────────────── server
RUN cat > server.py << 'PY_EOF'
import http.server, socketserver, os, urllib.parse
PORT = int(os.environ.get("PORT", "8080"))
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        p = urllib.parse.urlparse(self.path).path
        if p in ("/", ""):
            body = "<html><body style='font-family:sans-serif;padding:20px;background:#111;color:#eee'><h1>JB Watch</h1><p><a href='/JailbreakWatch.ipa' style='color:#0a84ff'>JailbreakWatch.ipa</a></p></body></html>"
            self.send_response(200); self.send_header("Content-Type", "text/html"); self.send_header("Content-Length", str(len(body))); self.end_headers()
            self.wfile.write(body.encode())
        elif p == "/JailbreakWatch.ipa":
            fp = "/app/JailbreakWatch.ipa"
            if not os.path.isfile(fp): self.send_response(404); self.end_headers(); return
            self.send_response(200); self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(os.path.getsize(fp)))
            self.send_header("Content-Disposition", 'attachment; filename="JailbreakWatch.ipa"'); self.end_headers()
            with open(fp, "rb") as fh:
                while True:
                    c = fh.read(65536)
                    if not c: break
                    self.wfile.write(c)
        else: self.send_response(404); self.end_headers()
    def log_message(self, *a): pass
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("0.0.0.0", PORT), H) as s: s.serve_forever()
PY_EOF

EXPOSE 8080
CMD ["python3", "/app/server.py"]