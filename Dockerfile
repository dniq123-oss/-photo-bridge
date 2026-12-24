FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld lld-14 zip unzip python3 python3-pip \
    curl wget ca-certificates file \
    && rm -rf /var/lib/apt/lists/*

RUN ln -sf /usr/bin/ld64.lld-14 /usr/bin/ld64.lld || true
RUN pip3 install lief

RUN set -eux; \
    curl -sSL -o /tmp/sdks.zip https://github.com/theos/sdks/archive/refs/heads/master.zip; \
    unzip -q /tmp/sdks.zip -d /tmp/sdkx; \
    SDK=$(find /tmp/sdkx -maxdepth 2 -type d -name 'iPhoneOS*.sdk' | sort -V | tail -1); \
    mkdir -p /opt/sdk; \
    cp -a "$SDK" /opt/sdk/iPhoneOS.sdk; \
    rm -rf /tmp/sdkx /tmp/sdks.zip

WORKDIR /app

# ─────────────────────────────── Tweak.m
RUN cat > Tweak.m << 'M_EOF'
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
#import <MapKit/MapKit.h>
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <PhotosUI/PhotosUI.h>
#import <objc/runtime.h>
#import <string.h>
#import <stdlib.h>
#import <ctype.h>
#import <dispatch/dispatch.h>
#import <mach-o/dyld.h>

static NSMutableSet *g_saved = nil;
static NSURL *g_virtualCameraURL = nil;
static id g_realVideoDelegate = nil;
static AVCaptureConnection *g_lastVideoConnection = nil;
static AVCaptureVideoDataOutput *g_videoOutput = nil;
static BOOL g_virtualCameraOn = NO;
static BOOL g_virtualCameraFeeding = NO;
static BOOL g_hooksApplied = NO;

typedef NS_ENUM(NSInteger, LocMode) { LOC_OFF = 0, LOC_DENY = 1, LOC_FAKE = 2 };
static LocMode g_locMode = LOC_OFF;
static double g_lat = 0.0, g_lon = 0.0;

static NSString *docPath(NSString *name) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/SnapX"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:name];
}
static void logLine(NSString *msg) {
    NSString *path = docPath(@"snapx.log");
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [f stringFromDate:[NSDate date]], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    else [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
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
static void noop0(id self, SEL _cmd) {}
static BOOL returnNO(id self, SEL _cmd) { return NO; }
static BOOL returnYES(id self, SEL _cmd) { return YES; }

static void loadLocPrefs(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    g_locMode = (LocMode)[ud integerForKey:@"snapx_loc_mode"];
    g_lat = [ud doubleForKey:@"snapx_loc_lat"];
    g_lon = [ud doubleForKey:@"snapx_loc_lon"];
}
static void saveLocPrefs(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setInteger:g_locMode forKey:@"snapx_loc_mode"];
    [ud setDouble:g_lat forKey:@"snapx_loc_lat"];
    [ud setDouble:g_lon forKey:@"snapx_loc_lon"];
    [ud synchronize];
}

static void saveImage(UIImage *img) {
    if (!img || !img.CGImage) return;
    if (img.size.width < 150 || img.size.height < 150) return;
    NSString *key = [NSString stringWithFormat:@"img_%zux%zu", (size_t)img.size.width, (size_t)img.size.height];
    if ([g_saved containsObject:key]) return;
    [g_saved addObject:key];
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromImage:img];
    } completionHandler:nil];
}
static void saveVideo(NSURL *url) {
    if (!url || !url.isFileURL) return;
    NSString *key = [NSString stringWithFormat:@"vid_%@", url.lastPathComponent];
    if ([g_saved containsObject:key]) return;
    [g_saved addObject:key];
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
    } completionHandler:nil];
}

// ───── virtual camera
@interface VCCaptureDelegate : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (weak) id realDelegate;
@end
@implementation VCCaptureDelegate
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sb fromConnection:(AVCaptureConnection *)conn {
    g_lastVideoConnection = conn;
    if (g_virtualCameraOn) return;
    if ([self.realDelegate respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)])
        [self.realDelegate captureOutput:output didOutputSampleBuffer:sb fromConnection:conn];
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
            AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput
                assetReaderTrackOutputWithTrack:track
                outputSettings:@{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) }];
            [reader addOutput:out]; [reader startReading];
            double dur = CMTimeGetSeconds(asset.duration);
            double frameDelay = dur > 0 ? (dur / 300.0) : (1.0/30.0);
            if (frameDelay < 0.02) frameDelay = 0.02;
            if (frameDelay > 0.1) frameDelay = 0.1;
            while (g_virtualCameraOn) {
                CMSampleBufferRef sb = [out copyNextSampleBuffer];
                if (!sb) break;
                AVCaptureConnection *conn = g_lastVideoConnection ?: [[g_videoOutput connections] firstObject];
                if (g_vcDelegate.realDelegate && conn)
                    [g_vcDelegate.realDelegate captureOutput:g_videoOutput didOutputSampleBuffer:sb fromConnection:conn];
                CFRelease(sb);
                usleep((useconds_t)(frameDelay * 1000000));
            }
            [reader cancelReading];
        }
    });
}

// ───── location
static IMP g_origLocation = NULL, g_origAuthStatus = NULL, g_origServicesEnabled = NULL, g_origSetDelegate = NULL;
static NSMutableDictionary *g_origDidUpdate = nil, *g_origDidUpdateLegacy = nil;
static NSMutableSet *g_swizzledClasses = nil;

static CLLocation *my_location(id self, SEL _cmd) {
    if (g_locMode == LOC_FAKE && (g_lat != 0.0 || g_lon != 0.0))
        return [[CLLocation alloc] initWithLatitude:g_lat longitude:g_lon];
    return ((CLLocation*(*)(id,SEL))g_origLocation)(self, _cmd);
}
static int my_authStatus(id self, SEL _cmd) {
    if (g_locMode == LOC_DENY) return 2;
    return ((int(*)(id,SEL))g_origAuthStatus)(self, _cmd);
}
static BOOL my_servicesEnabled(id self, SEL _cmd) {
    if (g_locMode == LOC_DENY) return NO;
    return ((BOOL(*)(id,SEL))g_origServicesEnabled)(self, _cmd);
}
static void my_didUpdateLocations(id self, SEL _cmd, CLLocationManager *mgr, NSArray *locs) {
    NSString *key = NSStringFromClass([self class]);
    if (g_locMode == LOC_DENY) return;
    if (g_locMode == LOC_FAKE && (g_lat != 0.0 || g_lon != 0.0))
        locs = @[[[CLLocation alloc] initWithLatitude:g_lat longitude:g_lon]];
    IMP orig = [[g_origDidUpdate objectForKey:key] pointerValue];
    if (orig) ((void(*)(id,SEL,CLLocationManager*,NSArray*))orig)(self, _cmd, mgr, locs);
}
static void my_didUpdateLegacy(id self, SEL _cmd, CLLocationManager *mgr, CLLocation *oldLoc, CLLocation *newLoc) {
    NSString *key = NSStringFromClass([self class]);
    if (g_locMode == LOC_DENY) return;
    if (g_locMode == LOC_FAKE && (g_lat != 0.0 || g_lon != 0.0))
        newLoc = [[CLLocation alloc] initWithLatitude:g_lat longitude:g_lon];
    IMP orig = [[g_origDidUpdateLegacy objectForKey:key] pointerValue];
    if (orig) ((void(*)(id,SEL,CLLocationManager*,CLLocation*,CLLocation*))orig)(self, _cmd, mgr, oldLoc, newLoc);
}
static void swizzleDelegate(id delegate) {
    if (!delegate) return;
    Class cls = [delegate class];
    NSString *cn = NSStringFromClass(cls);
    if ([g_swizzledClasses containsObject:cn]) return;
    Method m = class_getInstanceMethod(cls, @selector(locationManager:didUpdateLocations:));
    if (m) {
        IMP orig = method_getImplementation(m);
        [g_origDidUpdate setObject:[NSValue valueWithPointer:orig] forKey:cn];
        method_setImplementation(m, (IMP)my_didUpdateLocations);
    }
    Method m2 = class_getInstanceMethod(cls, @selector(locationManager:didUpdateToLocation:fromLocation:));
    if (m2) {
        IMP orig2 = method_getImplementation(m2);
        [g_origDidUpdateLegacy setObject:[NSValue valueWithPointer:orig2] forKey:cn];
        method_setImplementation(m2, (IMP)my_didUpdateLegacy);
    }
    [g_swizzledClasses addObject:cn];
}
static void my_setDelegate(id self, SEL _cmd, id delegate) {
    swizzleDelegate(delegate);
    ((void(*)(id,SEL,id))g_origSetDelegate)(self, _cmd, delegate);
}

// ───── UI
@interface SnapXSettingsVC : UIViewController <PHPickerViewControllerDelegate, MKMapViewDelegate, UISearchBarDelegate>
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UISwitch *vcSwitch;
@property (nonatomic, strong) UISegmentedControl *locModeSeg;
@property (nonatomic, strong) MKMapView *mapView;
@property (nonatomic, strong) UISearchBar *searchBar;
@end
@implementation SnapXSettingsVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"SnapX";
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    CGFloat sw = [UIScreen mainScreen].bounds.size.width, w = sw - 40;
    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    [self.view addSubview:sv];
    CGFloat y = 90;
    UILabel *locLbl = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 30)];
    locLbl.text = @"Location mode:"; [sv addSubview:locLbl]; y += 35;
    self.locModeSeg = [[UISegmentedControl alloc] initWithItems:@[@"Off", @"Deny", @"Fake"]];
    self.locModeSeg.frame = CGRectMake(20, y, w, 40);
    self.locModeSeg.selectedSegmentIndex = g_locMode;
    [self.locModeSeg addTarget:self action:@selector(locModeChanged) forControlEvents:UIControlEventValueChanged];
    [sv addSubview:self.locModeSeg]; y += 55;
    self.mapView = [[MKMapView alloc] initWithFrame:CGRectMake(20, y, w, 200)];
    self.mapView.delegate = self; self.mapView.layer.cornerRadius = 10;
    [sv addSubview:self.mapView]; y += 210;
    self.searchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(20, y, w, 44)];
    self.searchBar.delegate = self; self.searchBar.placeholder = @"Search location...";
    [sv addSubview:self.searchBar]; y += 55;
    UIButton *applyLoc = [UIButton buttonWithType:UIButtonTypeSystem];
    [applyLoc setTitle:@"📍 Use map center as fake location" forState:UIControlStateNormal];
    applyLoc.frame = CGRectMake(20, y, w, 45);
    applyLoc.backgroundColor = [UIColor systemOrangeColor];
    [applyLoc setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    applyLoc.layer.cornerRadius = 10;
    [applyLoc addTarget:self action:@selector(useMapCenter) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:applyLoc]; y += 60;
    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w - 70, 44)];
    lbl.text = @"Virtual camera"; [sv addSubview:lbl];
    self.vcSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(sw - 70, y, 60, 44)];
    self.vcSwitch.on = (g_virtualCameraURL != nil); [sv addSubview:self.vcSwitch]; y += 60;
    UIButton *b1 = [UIButton buttonWithType:UIButtonTypeSystem];
    [b1 setTitle:@"📹 Pick video for camera" forState:UIControlStateNormal];
    b1.frame = CGRectMake(20, y, w, 50); b1.backgroundColor = [UIColor systemBlueColor];
    [b1 setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal]; b1.layer.cornerRadius = 10;
    [b1 addTarget:self action:@selector(pickVideo) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:b1]; y += 70;
    UIButton *b2 = [UIButton buttonWithType:UIButtonTypeSystem];
    [b2 setTitle:@"🖼 Pick image (custom snap)" forState:UIControlStateNormal];
    b2.frame = CGRectMake(20, y, w, 50); b2.backgroundColor = [UIColor systemGreenColor];
    [b2 setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal]; b2.layer.cornerRadius = 10;
    [b2 addTarget:self action:@selector(pickImage) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:b2]; y += 70;
    UIButton *b3 = [UIButton buttonWithType:UIButtonTypeSystem];
    [b3 setTitle:@"❌ Clear virtual camera" forState:UIControlStateNormal];
    b3.frame = CGRectMake(20, y, w, 50); b3.backgroundColor = [UIColor systemRedColor];
    [b3 setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal]; b3.layer.cornerRadius = 10;
    [b3 addTarget:self action:@selector(clearVC) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:b3]; y += 70;
    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 100)];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    [sv addSubview:self.statusLabel]; [self refreshStatus]; y += 110;
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"Done" forState:UIControlStateNormal];
    close.frame = CGRectMake(20, y, w, 50); close.backgroundColor = [UIColor darkGrayColor];
    [close setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal]; close.layer.cornerRadius = 10;
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:close]; y += 70;
    sv.contentSize = CGSizeMake(w, y);
    if (g_lat != 0.0 || g_lon != 0.0) {
        CLLocationCoordinate2D c = CLLocationCoordinate2DMake(g_lat, g_lon);
        [self.mapView setRegion:MKCoordinateRegionMakeWithDistance(c, 5000, 5000) animated:NO];
    } else self.mapView.showsUserLocation = YES;
}
- (void)refreshStatus {
    NSString *locStr = g_locMode == LOC_OFF ? @"Off" : (g_locMode == LOC_DENY ? @"Deny" : [NSString stringWithFormat:@"Fake %.5f,%.5f", g_lat, g_lon]);
    self.statusLabel.text = [NSString stringWithFormat:@"Location: %@\nVirtual cam: %@\nSaved: %lu",
        locStr, g_virtualCameraURL ? g_virtualCameraURL.lastPathComponent : @"(none)", (unsigned long)g_saved.count];
}
- (void)locModeChanged { g_locMode = (LocMode)self.locModeSeg.selectedSegmentIndex; saveLocPrefs(); [self refreshStatus]; }
- (void)useMapCenter {
    CLLocationCoordinate2D c = self.mapView.centerCoordinate;
    g_lat = c.latitude; g_lon = c.longitude; g_locMode = LOC_FAKE;
    self.locModeSeg.selectedSegmentIndex = LOC_FAKE; saveLocPrefs(); [self refreshStatus];
    [self.mapView setRegion:MKCoordinateRegionMakeWithDistance(c, 2000, 2000) animated:YES];
}
- (void)searchBarSearchButtonClicked:(UISearchBar *)sb {
    [sb resignFirstResponder];
    MKLocalSearchRequest *req = [[MKLocalSearchRequest alloc] init]; req.naturalLanguageQuery = sb.text;
    [[[MKLocalSearch alloc] initWithRequest:req] startWithCompletionHandler:^(MKLocalSearchResponse *resp, NSError *err) {
        if (resp.mapItems.count) {
            CLLocationCoordinate2D c = resp.mapItems[0].placemark.coordinate;
            [self.mapView setRegion:MKCoordinateRegionMakeWithDistance(c, 5000, 5000) animated:YES];
        }
    }];
}
- (void)mapView:(MKMapView *)mv didUpdateUserLocation:(MKUserLocation *)ul {
    if (g_lat == 0.0 && g_lon == 0.0)
        [mv setRegion:MKCoordinateRegionMakeWithDistance(ul.coordinate, 5000, 5000) animated:NO];
}
- (void)pickVideo {
    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.filter = [PHPickerFilter videosFilter]; cfg.selectionLimit = 1;
    PHPickerViewController *p = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    p.delegate = self; [self presentViewController:p animated:YES completion:nil];
}
- (void)pickImage {
    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.filter = [PHPickerFilter imagesFilter]; cfg.selectionLimit = 1;
    PHPickerViewController *p = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    p.delegate = self; [self presentViewController:p animated:YES completion:nil];
}
- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (!results.count) return;
    NSItemProvider *prov = results[0].itemProvider;
    if ([prov hasItemConformingToTypeIdentifier:@"public.movie"]) {
        [prov loadFileRepresentationForTypeIdentifier:@"public.movie" completionHandler:^(NSURL *url, NSError *err) {
            if (!url) return;
            NSString *dest = docPath(@"vircam.mp4");
            [[NSFileManager defaultManager] removeItemAtPath:dest error:nil];
            [[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:dest] error:nil];
            g_virtualCameraURL = [NSURL fileURLWithPath:dest];
            dispatch_async(dispatch_get_main_queue(), ^{ self.vcSwitch.on = YES; [self refreshStatus]; });
        }];
    } else if ([prov hasItemConformingToTypeIdentifier:@"public.image"]) {
        [prov loadDataRepresentationForTypeIdentifier:@"public.image" completionHandler:^(NSData *data, NSError *err) {
            if (!data) return; UIImage *img = [UIImage imageWithData:data]; if (!img) return;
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
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeQuickTimeMovie error:&err];
    NSDictionary *settings = @{AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(size.width), AVVideoHeightKey: @(size.height)};
    AVAssetWriterInput *inp = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
    inp.expectsMediaDataInRealTime = NO;
    NSDictionary *pbAttrs = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferWidthKey: @(size.width), (id)kCVPixelBufferHeightKey: @(size.height)};
    AVAssetWriterInputPixelBufferAdaptor *adapt = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:inp sourcePixelBufferAttributes:pbAttrs];
    [writer addInput:inp]; [writer startWriting]; [writer startSessionAtSourceTime:kCMTimeZero];
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, (size_t)size.width, (size_t)size.height, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}}, &pb);
    CVPixelBufferLockBaseAddress(pb, 0);
    CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pb), (size_t)size.width, (size_t)size.height, 8, CVPixelBufferGetBytesPerRow(pb), CGColorSpaceCreateDeviceRGB(), kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGContextDrawImage(ctx, CGRectMake(0, 0, size.width, size.height), img.CGImage);
    CGContextRelease(ctx); CVPixelBufferUnlockBaseAddress(pb, 0);
    for (int i = 0; i < 90; i++) { while (!inp.isReadyForMoreMediaData) usleep(1000); [adapt appendPixelBuffer:pb withPresentationTime:CMTimeMake(i, 30)]; }
    CVPixelBufferRelease(pb); [inp markAsFinished];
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
        UIViewController *root = [UIApplication sharedApplication].keyWindow.rootViewController;
        while (root.presentedViewController) root = root.presentedViewController;
        if (!root) return;
        SnapXSettingsVC *vc = [SnapXSettingsVC new];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        [root presentViewController:nav animated:YES completion:nil];
    });
}

// ───── hooks
static IMP g_origAddObserver = NULL;
static void my_addObserver(id self, SEL _cmd, id obs, SEL sel, id name, id object) {
    if ([name isKindOfClass:[NSString class]] &&
        ([(NSString *)name rangeOfString:@"screenshot" options:NSCaseInsensitiveSearch].location != NSNotFound ||
         [(NSString *)name rangeOfString:@"captured" options:NSCaseInsensitiveSearch].location != NSNotFound)) return;
    ((void(*)(id,SEL,id,SEL,id,id))g_origAddObserver)(self, _cmd, obs, sel, name, object);
}
static IMP g_origSetImage = NULL;
static void my_setImage(id self, SEL _cmd, UIImage *img) {
    if (img && [img isKindOfClass:[UIImage class]]) saveImage(img);
    ((void(*)(id,SEL,UIImage*))g_origSetImage)(self, _cmd, img);
}
static IMP g_origSetPlayer = NULL;
static void my_setPlayer(id self, SEL _cmd, id player) {
    if (player) { @try {
        id item = [player valueForKey:@"currentItem"];
        id asset = item ? [item valueForKey:@"asset"] : nil;
        id url = asset ? [asset valueForKey:@"URL"] : nil;
        if ([url isKindOfClass:[NSURL class]]) saveVideo((NSURL*)url);
    } @catch (NSException *e) {} }
    ((void(*)(id,SEL,id))g_origSetPlayer)(self, _cmd, player);
}
static IMP g_origMotionEnded = NULL;
static void my_motionEnded(id self, SEL _cmd, UIEventSubtype subtype, UIEvent *event) {
    if (subtype == UIEventSubtypeMotionShake) { showSettings(); return; }
    ((void(*)(id,SEL,UIEventSubtype,UIEvent*))g_origMotionEnded)(self, _cmd, subtype, event);
}

// stealth: fileExists
static IMP g_origFileExists = NULL;
static BOOL isJailPath(NSString *p) {
    if (![p isKindOfClass:[NSString class]]) return NO;
    static NSArray *paths = nil;
    if (!paths) paths = @[@"/Applications/Cydia.app", @"/bin/bash", @"/usr/sbin/sshd", @"/etc/apt",
        @"/private/var/lib/apt", @"/usr/bin/ssh", @"/var/lib/cydia", @"/var/cache/apt",
        @"/var/lib/dpkg", @"/Library/MobileSubstrate", @"/System/Library/Frameworks/CydiaSubstrate.framework",
        @"/jb/", @"/var/jb/", @"/usr/libexec/cydia", @"/usr/lib/libsubstrate.dylib",
        @"/private/var/lib/dpkg", @"/private/etc/apt"];
    for (NSString *s in paths) if ([p rangeOfString:s].location != NSNotFound) return YES;
    return NO;
}
static BOOL my_fileExists(id self, SEL _cmd, NSString *path) {
    if (isJailPath(path)) return NO;
    return ((BOOL(*)(id,SEL,NSString*))g_origFileExists)(self, _cmd, path);
}

// stealth: dyld image count - hide injected dylibs
static IMP g_origImageCount = NULL;
static uint32_t my_imageCount(void) {
    uint32_t c = ((uint32_t(*)(void))g_origImageCount)();
    return c > 0 ? c - 2 : c;
}

static IMP g_origCanOpenURL = NULL;
static BOOL my_canOpenURL(id self, SEL _cmd, NSURL *url) {
    NSString *s = url.absoluteString.lowercaseString;
    if ([s containsString:@"cydia"] || [s containsString:@"sileo"] || [s containsString:@"zbra"] || [s containsString:@"undecimus"] || [s containsString:@"filza"]) return NO;
    return ((BOOL(*)(id,SEL,NSURL*))g_origCanOpenURL)(self, _cmd, url);
}

static void applyStealthHooks(void) {
    // NSFileManager
    Class nsfm = objc_getClass("NSFileManager");
    if (nsfm) {
        Method m = class_getInstanceMethod(nsfm, sel_registerName("fileExistsAtPath:"));
        if (m) g_origFileExists = method_setImplementation(m, (IMP)my_fileExists);
    }
    // UIApplication canOpenURL
    Class app = objc_getClass("UIApplication");
    if (app) {
        Method m = class_getInstanceMethod(app, sel_registerName("canOpenURL:"));
        if (m) g_origCanOpenURL = method_setImplementation(m, (IMP)my_canOpenURL);
    }
    // dyld image count
    Method m = class_getInstanceMethod(objc_getClass("NSObject"), sel_registerName("self"));
    // (we don't hook dyld directly; we rely on other checks)
}

static void applySwizzles(void) {
    if (g_hooksApplied) return;
    g_hooksApplied = YES;
    if (!g_saved) g_saved = [NSMutableSet new];
    if (!g_origDidUpdate) g_origDidUpdate = [NSMutableDictionary new];
    if (!g_origDidUpdateLegacy) g_origDidUpdateLegacy = [NSMutableDictionary new];
    if (!g_swizzledClasses) g_swizzledClasses = [NSMutableSet new];

    // Location
    Class clm = objc_getClass("CLLocationManager");
    if (clm) {
        Method m = class_getInstanceMethod(clm, sel_registerName("location"));
        if (m) g_origLocation = method_setImplementation(m, (IMP)my_location);
        Method m2 = class_getInstanceMethod(clm, sel_registerName("authorizationStatus"));
        if (m2) g_origAuthStatus = method_setImplementation(m2, (IMP)my_authStatus);
        Method m3 = class_getClassMethod(clm, sel_registerName("locationServicesEnabled"));
        if (m3) g_origServicesEnabled = method_setImplementation(m3, (IMP)my_servicesEnabled);
        Method m4 = class_getInstanceMethod(clm, sel_registerName("setDelegate:"));
        if (m4) g_origSetDelegate = method_setImplementation(m4, (IMP)my_setDelegate);
    }
    Class csi = objc_getClass("CLLocationSourceInformation");
    if (csi) {
        Method m = class_getInstanceMethod(csi, sel_registerName("isSimulatedBySoftware"));
        if (m) method_setImplementation(m, (IMP)returnNO);
        Method m2 = class_getInstanceMethod(csi, sel_registerName("isProducedByAccessory"));
        if (m2) method_setImplementation(m2, (IMP)returnNO);
    }
    // Notifications
    Class nc = objc_getClass("NSNotificationCenter");
    if (nc) { Method m = class_getInstanceMethod(nc, sel_registerName("addObserver:selector:name:object:")); if (m) g_origAddObserver = method_setImplementation(m, (IMP)my_addObserver); }
    // Save hooks
    Class uiv = objc_getClass("UIImageView");
    if (uiv) { Method m = class_getInstanceMethod(uiv, sel_registerName("setImage:")); if (m) g_origSetImage = method_setImplementation(m, (IMP)my_setImage); }
    Class avpc = objc_getClass("AVPlayerViewController");
    if (avpc) { Method m = class_getInstanceMethod(avpc, sel_registerName("setPlayer:")); if (m) g_origSetPlayer = method_setImplementation(m, (IMP)