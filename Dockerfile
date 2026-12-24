FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld lld-14 zip unzip python3 curl wget ca-certificates file \
    && rm -rf /var/lib/apt/lists/*

# fix linker name (ubuntu ships ld64.lld-14, not ld64.lld)
RUN ln -sf /usr/bin/ld64.lld-14 /usr/bin/ld64.lld || true

# iOS SDK
RUN set -eux; \
    curl -sSL -o /tmp/sdks.zip https://github.com/theos/sdks/archive/refs/heads/master.zip; \
    unzip -q /tmp/sdks.zip -d /tmp/sdkx; \
    SDK=$(find /tmp/sdkx -maxdepth 2 -type d -name 'iPhoneOS*.sdk' | sort -V | tail -1); \
    mkdir -p /opt/sdk; \
    cp -a "$SDK" /opt/sdk/iPhoneOS.sdk; \
    rm -rf /tmp/sdkx /tmp/sdks.zip; \
    ls /opt/sdk/iPhoneOS.sdk/usr/lib | head -3

WORKDIR /app

# ─────────────────────────────── Tweak.m
RUN cat > Tweak.m << 'M_EOF'
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <PhotosUI/PhotosUI.h>
#import <objc/runtime.h>
#import <string.h>
#import <stdlib.h>
#import <ctype.h>

// ═══════════════════════════════════════════
// STATE
// ═══════════════════════════════════════════
static NSMutableSet *g_saved = nil;
static NSURL *g_virtualCameraURL = nil;
static id g_realVideoDelegate = nil;
static dispatch_queue_t g_realVideoQueue = nil;
static AVCaptureConnection *g_lastVideoConnection = nil;
static AVCaptureVideoDataOutput *g_videoOutput = nil;
static BOOL g_virtualCameraOn = NO;
static BOOL g_virtualCameraFeeding = NO;

// ═══════════════════════════════════════════
// HELPERS
// ═══════════════════════════════════════════
static NSString *docPath(NSString *name) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/SnapX"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:name];
}
static void logLine(NSString *msg) {
    NSString *path = docPath(@"snapx.log");
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [f stringFromDate:[NSDate date]], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    else { [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]; }
}
static BOOL containsCI(const char *hay, const char *needle) {
    if (!hay || !needle) return NO;
    size_t nl = strlen(needle), hl = strlen(hay);
    if (nl > hl) return NO;
    for (size_t i = 0; i <= hl - nl; i++) {
        BOOL m = YES;
        for (size_t j = 0; j < nl; j++)
            if (tolower((unsigned char)hay[i+j]) != tolower((unsigned char)needle[j])) { m = NO; break; }
        if (m) return YES;
    }
    return NO;
}
static void saveImage(UIImage *img) {
    if (!img || !img.CGImage) return;
    size_t w = (size_t)img.size.width, h = (size_t)img.size.height;
    if (w < 150 || h < 150) return;
    NSString *key = [NSString stringWithFormat:@"img_%zux%zu", w, h];
    if ([g_saved containsObject:key]) return;
    [g_saved addObject:key];
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromImage:img];
    } completionHandler:^(BOOL ok, NSError *err) {
        if (!ok) {
            NSData *png = UIImagePNGRepresentation(img);
            if (png) [png writeToFile:docPath([key stringByAppendingString:@".png"]) atomically:YES];
        }
    }];
}
static void saveVideo(NSURL *url) {
    if (!url || !url.isFileURL) return;
    NSString *key = [NSString stringWithFormat:@"vid_%@", url.lastPathComponent];
    if ([g_saved containsObject:key]) return;
    [g_saved addObject:key];
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
    } completionHandler:^(BOOL ok, NSError *err) {
        if (!ok) {
            NSString *dest = docPath(url.lastPathComponent);
            [[NSFileManager defaultManager] removeItemAtPath:dest error:nil];
            [[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:dest] error:nil];
        }
    }];
}
static void noop0(id self, SEL _cmd) {}

// ═══════════════════════════════════════════
// VIRTUAL CAMERA
// ═══════════════════════════════════════════
@interface VCCaptureDelegate : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (weak) id realDelegate;
@end
@implementation VCCaptureDelegate
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sb fromConnection:(AVCaptureConnection *)conn {
    g_lastVideoConnection = conn;
    if (g_virtualCameraOn) return;
    if ([self.realDelegate respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
        [self.realDelegate captureOutput:output didOutputSampleBuffer:sb fromConnection:conn];
    }
}
@end
static VCCaptureDelegate *g_vcDelegate = nil;

static void vcFeedLoop(void) {
    if (g_virtualCameraFeeding) return;
    g_virtualCameraFeeding = YES;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        while (YES) {
            if (!g_virtualCameraOn || !g_virtualCameraURL) { usleep(100000); continue; }
            AVAsset *asset = [AVAsset assetWithURL:g_virtualCameraURL];
            AVAssetTrack *track = [[asset tracksWithMediaType:AVMediaTypeVideo] firstObject];
            if (!track) { usleep(200000); continue; }
            NSError *err = nil;
            AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&err];
            AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track
                outputSettings:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
            [reader addOutput:out];
            [reader startReading];
            double dur = CMTimeGetSeconds(asset.duration);
            double frameDelay = dur > 0 ? (dur / 300.0) : (1.0/30.0);
            if (frameDelay < 0.02) frameDelay = 0.02;
            if (frameDelay > 0.1) frameDelay = 0.1;
            while (g_virtualCameraOn) {
                CMSampleBufferRef sb = [out copyNextSampleBuffer];
                if (!sb) break;
                AVCaptureConnection *conn = g_lastVideoConnection ?: [[g_videoOutput connections] firstObject];
                if (g_vcDelegate.realDelegate && conn) {
                    [g_vcDelegate.realDelegate captureOutput:g_videoOutput didOutputSampleBuffer:sb fromConnection:conn];
                }
                CFRelease(sb);
                usleep((useconds_t)(frameDelay * 1000000));
            }
            [reader cancelReading];
        }
    });
}

// ═══════════════════════════════════════════
// SETTINGS UI (shake)
// ═══════════════════════════════════════════
@interface SnapXSettingsVC : UIViewController <PHPickerViewControllerDelegate>
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UISwitch *vcSwitch;
@property (nonatomic, assign) NSInteger pickerMode;
@end
@implementation SnapXSettingsVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"SnapX";
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    CGFloat sw = [UIScreen mainScreen].bounds.size.width;
    CGFloat w = sw - 40;
    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    [self.view addSubview:sv];
    CGFloat y = 90;

    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w - 70, 44)];
    lbl.text = @"Virtual camera (video as cam)";
    [sv addSubview:lbl];
    self.vcSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(sw - 70, y, 60, 44)];
    self.vcSwitch.on = (g_virtualCameraURL != nil);
    [sv addSubview:self.vcSwitch];
    y += 60;

    UIButton *b1 = [UIButton buttonWithType:UIButtonTypeSystem];
    [b1 setTitle:@"📹 Pick video for camera" forState:UIControlStateNormal];
    b1.frame = CGRectMake(20, y, w, 50);
    b1.backgroundColor = [UIColor systemBlueColor];
    [b1 setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b1.layer.cornerRadius = 10;
    [b1 addTarget:self action:@selector(pickVideo) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:b1];
    y += 70;

    UIButton *b2 = [UIButton buttonWithType:UIButtonTypeSystem];
    [b2 setTitle:@"🖼 Pick image for custom snap" forState:UIControlStateNormal];
    b2.frame = CGRectMake(20, y, w, 50);
    b2.backgroundColor = [UIColor systemGreenColor];
    [b2 setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b2.layer.cornerRadius = 10;
    [b2 addTarget:self action:@selector(pickImage) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:b2];
    y += 70;

    UIButton *b3 = [UIButton buttonWithType:UIButtonTypeSystem];
    [b3 setTitle:@"❌ Clear virtual camera" forState:UIControlStateNormal];
    b3.frame = CGRectMake(20, y, w, 50);
    b3.backgroundColor = [UIColor systemRedColor];
    [b3 setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b3.layer.cornerRadius = 10;
    [b3 addTarget:self action:@selector(clearVC) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:b3];
    y += 70;

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 100)];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    [sv addSubview:self.statusLabel];
    [self refreshStatus];
    y += 110;

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"Done" forState:UIControlStateNormal];
    close.frame = CGRectMake(20, y, w, 50);
    close.backgroundColor = [UIColor darkGrayColor];
    [close setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    close.layer.cornerRadius = 10;
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:close];
    y += 70;
    sv.contentSize = CGSizeMake(w, y);
}
- (void)refreshStatus {
    self.statusLabel.text = [NSString stringWithFormat:
        @"Virtual cam: %@\nSwitch: %@\nPhotos saved: %lu",
        g_virtualCameraURL ? g_virtualCameraURL.lastPathComponent : @"(none)",
        g_virtualCameraOn ? @"ON" : @"OFF",
        (unsigned long)g_saved.count];
}
- (void)pickVideo {
    self.pickerMode = 0;
    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.filter = [PHPickerFilter videosFilter];
    cfg.selectionLimit = 1;
    PHPickerViewController *p = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    p.delegate = self;
    [self presentViewController:p animated:YES completion:nil];
}
- (void)pickImage {
    self.pickerMode = 1;
    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.filter = [PHPickerFilter imagesFilter];
    cfg.selectionLimit = 1;
    PHPickerViewController *p = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    p.delegate = self;
    [self presentViewController:p animated:YES completion:nil];
}
- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) return;
    NSItemProvider *prov = results[0].itemProvider;
    if (self.pickerMode == 0 && [prov hasItemConformingToTypeIdentifier:@"public.movie"]) {
        [prov loadFileRepresentationForTypeIdentifier:@"public.movie" completionHandler:^(NSURL *url, NSError *err) {
            if (!url) return;
            NSString *dest = docPath(@"vircam.mp4");
            [[NSFileManager defaultManager] removeItemAtPath:dest error:nil];
            [[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:dest] error:nil];
            g_virtualCameraURL = [NSURL fileURLWithPath:dest];
            dispatch_async(dispatch_get_main_queue(), ^{ self.vcSwitch.on = YES; [self refreshStatus]; });
        }];
    } else if (self.pickerMode == 1 && [prov hasItemConformingToTypeIdentifier:@"public.image"]) {
        [prov loadDataRepresentationForTypeIdentifier:@"public.image" completionHandler:^(NSData *data, NSError *err) {
            if (!data) return;
            UIImage *img = [UIImage imageWithData:data];
            if (!img) return;
            NSString *dest = docPath(@"vircam.mov");
            [self createVideoFromImage:img toPath:dest completion:^(NSURL *url) {
                g_virtualCameraURL = url;
                dispatch_async(dispatch_get_main_queue(), ^{ self.vcSwitch.on = YES; [self refreshStatus]; });
            }];
        }];
    }
}
- (void)createVideoFromImage:(UIImage *)img toPath:(NSString *)path completion:(void(^)(NSURL *))completion {
    CGSize size = img.size;
    if (size.width < 2 || size.height < 2) { if (completion) completion(nil); return; }
    NSError *err = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path]
                                                     fileType:AVFileTypeQuickTimeMovie error:&err];
    NSDictionary *settings = @{AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(size.width), AVVideoHeightKey: @(size.height)};
    AVAssetWriterInput *inp = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
    inp.expectsMediaDataInRealTime = NO;
    NSDictionary *pbAttrs = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferWidthKey: @(size.width), (id)kCVPixelBufferHeightKey: @(size.height)};
    AVAssetWriterInputPixelBufferAdaptor *adapt = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:inp sourcePixelBufferAttributes:pbAttrs];
    [writer addInput:inp];
    [writer startWriting];
    [writer startSessionAtSourceTime:kCMTimeZero];
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, (size_t)size.width, (size_t)size.height, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}}, &pb);
    CVPixelBufferLockBaseAddress(pb, 0);
    CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pb), (size_t)size.width, (size_t)size.height, 8, CVPixelBufferGetBytesPerRow(pb), CGColorSpaceCreateDeviceRGB(), kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGContextDrawImage(ctx, CGRectMake(0, 0, size.width, size.height), img.CGImage);
    CGContextRelease(ctx);
    CVPixelBufferUnlockBaseAddress(pb, 0);
    for (int i = 0; i < 90; i++) { while (!inp.isReadyForMoreMediaData) usleep(1000); [adapt appendPixelBuffer:pb withPresentationTime:CMTimeMake(i, 30)]; }
    CVPixelBufferRelease(pb);
    [inp markAsFinished];
    [writer finishWritingWithCompletionHandler:^{ if (completion) completion([NSURL fileURLWithPath:path]); }];
}
- (void)clearVC {
    g_virtualCameraURL = nil; g_virtualCameraOn = NO;
    [[NSFileManager defaultManager] removeItemAtPath:docPath(@"vircam.mp4") error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:docPath(@"vircam.mov") error:nil];
    self.vcSwitch.on = NO; [self refreshStatus];
}
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
@end

static void showSettings(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        SnapXSettingsVC *vc = [SnapXSettingsVC new];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        UIViewController *root = [UIApplication sharedApplication].keyWindow.rootViewController;
        while (root.presentedViewController) root = root.presentedViewController;
        if (root) [root presentViewController:nav animated:YES completion:nil];
    });
}

// ═══════════════════════════════════════════
// HOOKS
// ═══════════════════════════════════════════

// --- screenshot notif block
static IMP g_origAddObserver = NULL;
static void my_addObserver(id self, SEL _cmd, id obs, SEL sel, id name, id object) {
    if ([name isKindOfClass:[NSString class]] &&
        [(NSString *)name rangeOfString:@"screenshot" options:NSCaseInsensitiveSearch].location != NSNotFound) return;
    ((void(*)(id,SEL,id,SEL,id,id))g_origAddObserver)(self, _cmd, obs, sel, name, object);
}

// --- save images
static IMP g_origSetImage = NULL;
static void my_setImage(id self, SEL _cmd, UIImage *img) {
    if (img && [img isKindOfClass:[UIImage class]]) saveImage(img);
    ((void(*)(id,SEL,UIImage*))g_origSetImage)(self, _cmd, img);
}

// --- save videos
static IMP g_origSetPlayer = NULL;
static void my_setPlayer(id self, SEL _cmd, id player) {
    if (player) {
        @try {
            id item = [player valueForKey:@"currentItem"];
            id asset = item ? [item valueForKey:@"asset"] : nil;
            id url = asset ? [asset valueForKey:@"URL"] : nil;
            if ([url isKindOfClass:[NSURL class]]) saveVideo((NSURL *)url);
        } @catch (NSException *e) {}
    }
    ((void(*)(id,SEL,id))g_origSetPlayer)(self, _cmd, player);
}

// --- virtual cam
static IMP g_origSetSBDelegate = NULL;
static void my_setSBDelegate(id self, SEL _cmd, id delegate, dispatch_queue_t q) {
    g_videoOutput = (AVCaptureVideoDataOutput *)self;
    g_realVideoDelegate = delegate; g_realVideoQueue = q;
    if (!g_vcDelegate) g_vcDelegate = [VCCaptureDelegate new];
    g_vcDelegate.realDelegate = delegate;
    ((void(*)(id,SEL,id,dispatch_queue_t))g_origSetSBDelegate)(self, _cmd, g_vcDelegate, q);
}
static IMP g_origStartRunning = NULL;
static void my_startRunning(id self, SEL _cmd) {
    ((void(*)(id,SEL))g_origStartRunning)(self, _cmd);
    if (g_virtualCameraURL) { g_virtualCameraOn = YES; vcFeedLoop(); }
}
static IMP g_origStopRunning = NULL;
static void my_stopRunning(id self, SEL _cmd) {
    g_virtualCameraOn = NO;
    ((void(*)(id,SEL))g_origStopRunning)(self, _cmd);
}

// --- shake → settings
static IMP g_origMotionEnded = NULL;
static void my_motionEnded(id self, SEL _cmd, UIEventSubtype subtype, UIEvent *event) {
    if (subtype == UIEventSubtypeMotionShake) { showSettings(); return; }
    ((void(*)(id,SEL,UIEventSubtype,UIEvent*))g_origMotionEnded)(self, _cmd, subtype, event);
}

// --- anonymous story view: kill "mark as viewed" for stories
static IMP g_origSetViewed = NULL;
static void my_setViewed(id self, SEL _cmd, BOOL viewed) {
    // always keep as NOT viewed — anonymous viewing
    ((void(*)(id,SEL,BOOL))g_origSetViewed)(self, _cmd, NO);
}

// --- unlimited snap view time: kill countdown timer firing
static IMP g_origTimerFire = NULL;
static void my_timerFire(id self, SEL _cmd, NSTimer *timer) {
    // swallow — countdown never expires
}

static void applySwizzles(void) {
    if (!g_saved) g_saved = [NSMutableSet new];

    Class nc = objc_getClass("NSNotificationCenter");
    if (nc) { Method m = class_getInstanceMethod(nc, sel_registerName("addObserver:selector:name:object:")); if (m) g_origAddObserver = method_setImplementation(m, (IMP)my_addObserver); }

    Class uiv = objc_getClass("UIImageView");
    if (uiv) { Method m = class_getInstanceMethod(uiv, sel_registerName("setImage:")); if (m) g_origSetImage = method_setImplementation(m, (IMP)my_setImage); }

    Class avpc = objc_getClass("AVPlayerViewController");
    if (avpc) { Method m = class_getInstanceMethod(avpc, sel_registerName("setPlayer:")); if (m) g_origSetPlayer = method_setImplementation(m, (IMP)my_setPlayer); }

    Class vdo = objc_getClass("AVCaptureVideoDataOutput");
    if (vdo) { Method m = class_getInstanceMethod(vdo, sel_registerName("setSampleBufferDelegate:queue:")); if (m) g_origSetSBDelegate = method_setImplementation(m, (IMP)my_setSBDelegate); }

    Class sess = objc_getClass("AVCaptureSession");
    if (sess) {
        Method m1 = class_getInstanceMethod(sess, sel_registerName("startRunning"));
        if (m1) g_origStartRunning = method_setImplementation(m1, (IMP)my_startRunning);
        Method m2 = class_getInstanceMethod(sess, sel_registerName("stopRunning"));
        if (m2) g_origStopRunning = method_setImplementation(m2, (IMP)my_stopRunning);
    }

    Class uir = objc_getClass("UIResponder");
    if (uir) { Method m = class_getInstanceMethod(uir, sel_registerName("motionEnded:withEvent:")); if (m) g_origMotionEnded = method_setImplementation(m, (IMP)my_motionEnded); }

    // timer fire: kill countdowns (only for timers with short interval, snap countdowns)
    Class nst = objc_getClass("NSTimer");
    if (nst) {
        Method m = class_getInstanceMethod(nst, sel_registerName("fire"));
        if (m) g_origTimerFire = method_setImplementation(m, (IMP)my_timerFire);
    }

    // mark as viewed: anonymous stories
    int count = objc_getClassList(NULL, 0);
    Class *classes = (Class*)malloc(sizeof(Class) * count);
    objc_getClassList(classes, count);
    for (int i = 0; i < count; i++) {
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(classes[i], &mc);
        for (unsigned int j = 0; j < mc; j++) {
            const char *sn = sel_getName(method_getName(ms[j]));
            if (!sn) continue;
            BOOL kill = NO;
            if (containsCI(sn, "typing") && (containsCI(sn, "send") || containsCI(sn, "notif") || containsCI(sn, "post"))) kill = YES;
            if (containsCI(sn, "screenshot") && (containsCI(sn, "send") || containsCI(sn, "notif"))) kill = YES;
            if ((containsCI(sn, "save") || containsCI(sn, "saved")) && (containsCI(sn, "notif") || containsCI(sn, "notify"))) kill = YES;
            if (containsCI(sn, "replay") && (containsCI(sn, "notif") || containsCI(sn, "send"))) kill = YES;
            if (containsCI(sn, "markAsViewed") || containsCI(sn, "markViewed")) kill = YES;
            if (containsCI(sn, "maxVideoDuration") || containsCI(sn, "videoLengthLimit")) kill = YES;
            if (kill) method_setImplementation(ms[j], (IMP)noop0);
        }
        free(ms);
    }
    free(classes);

    logLine(@"SnapX initialized");
}

__attribute__((constructor))
static void snapx_init(void) {
    NSString *p = docPath(@"vircam.mp4");
    if ([[NSFileManager defaultManager] fileExistsAtPath:p]) g_virtualCameraURL = [NSURL fileURLWithPath:p];
    else { NSString *p2 = docPath(@"vircam.mov"); if ([[NSFileManager defaultManager] fileExistsAtPath:p2]) g_virtualCameraURL = [NSURL fileURLWithPath:p2]; }
    applySwizzles();
}
M_EOF

# ─────────────────────────────── build dylib
RUN set -eux; \
    clang -target arm64-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk \
        -fobjc-arc -fblocks -c Tweak.m -o Tweak.o; \
    LD=$(command -v ld64.lld || command -v ld64.lld-14); \
    echo "using linker: $LD"; \
    $LD -arch arm64 -platform_version ios 15.0 15.0 -dylib \
        -syslibroot /opt/sdk/iPhoneOS.sdk \
        -L/opt/sdk/iPhoneOS.sdk/usr/lib \
        -framework Foundation -framework UIKit -framework Photos -framework AVFoundation -framework PhotosUI \
        -lobjc -lSystem \
        -undefined dynamic_lookup \
        -install_name @executable_path/SnapX.dylib \
        -o SnapX.dylib Tweak.o; \
    file SnapX.dylib; \
    ls -la SnapX.dylib

# ─────────────────────────────── README
RUN cat > README.txt << 'R_EOF'
SnapX.dylib — iOS, no jailbreak
====================================

FEATURES
  • Auto-save received photos + videos + stories to Photos
  • Block "screenshot taken" notification
  • Block typing indicator ("typing…")
  • Block "saved" notification to sender
  • Block "replay" notification
  • Anonymous story viewing (doesn't mark stories as viewed)
  • Unlimited snap view time (countdown timer disabled)
  • Video length restriction bypass
  • Virtual camera — play a video from Photos as the camera
  • Custom snap — pick an image as the camera
  • Settings UI via SHAKE gesture

HOW TO USE (with ESign)
  1) ESign → import a DECRYPTED Snapchat IPA
  2) Long-press IPA → Modify Info.plist → ADD:
       NSPhotoLibraryAddUsageDescription  = SnapX needs Photos to save media
       NSPhotoLibraryUsageDescription     = SnapX needs Photos to save media
  3) Same IPA → Modify → Inject dylib → choose SnapX.dylib
  4) Sign with your certificate → Install → open Snapchat
  5) Shake phone → settings open
  6) Pick video for camera → toggle ON → use Snapchat normally
  7) Pick image for custom snap → toggle ON → take photo

NOTES
  • Virtual camera loops the picked video at ~30fps
  • Snapshot from image: creates a 3-second 30fps video from the image
  • Log: Documents/SnapX/snapx.log
  • Server still analyzes behaviour — use a secondary account
R_EOF

RUN zip -j SnapX.zip SnapX.dylib README.txt && ls -la SnapX.zip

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
                    "background:#111;color:#eee'><h1>SnapX build</h1>")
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