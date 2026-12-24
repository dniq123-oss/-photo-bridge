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

static NSMutableSet *g_saved = nil;
static NSURL *g_virtualCameraURL = nil;
static id g_realVideoDelegate = nil;
static AVCaptureConnection *g_lastVideoConnection = nil;
static AVCaptureVideoDataOutput *g_videoOutput = nil;
static BOOL g_virtualCameraOn = NO;
static BOOL g_virtualCameraFeeding = NO;
static BOOL g_inited = NO;

typedef NS_ENUM(NSInteger, LocMode) { LOC_OFF = 0, LOC_DENY = 1, LOC_FAKE = 2 };
static LocMode g_locMode = LOC_OFF;
static double g_lat = 0.0;
static double g_lon = 0.0;

static void saveImage(UIImage *img);
static void saveVideo(NSURL *url);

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
static void noop0(id self, SEL _cmd) {}
static BOOL returnNO(id self, SEL _cmd) { return NO; }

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
    size_t w = (size_t)img.size.width, h = (size_t)img.size.height;
    if (w < 150 || h < 150) return;
    NSString *key = [NSString stringWithFormat:@"img_%zux%zu", w, h];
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

static IMP g_origLocation = NULL;
static CLLocation *my_location(id self, SEL _cmd) {
    if (g_locMode == LOC_FAKE && (g_lat != 0.0 || g_lon != 0.0))
        return [[CLLocation alloc] initWithLatitude:g_lat longitude:g_lon];
    return ((CLLocation*(*)(id,SEL))g_origLocation)(self, _cmd);
}
static IMP g_origAuthStatus = NULL;
static int my_authStatus(id self, SEL _cmd) {
    if (g_locMode == LOC_DENY) return 2;
    return ((int(*)(id,SEL))g_origAuthStatus)(self, _cmd);
}
static IMP g_origServicesEnabled = NULL;
static BOOL my_servicesEnabled(id self, SEL _cmd) {
    if (g_locMode == LOC_DENY) return NO;
    return ((BOOL(*)(id,SEL))g_origServicesEnabled)(self, _cmd);
}
static NSMutableDictionary *g_origDidUpdate = nil;
static NSMutableDictionary *g_origDidUpdateLegacy = nil;
static NSMutableSet *g_swizzledClasses = nil;

static void my_didUpdateLocations(id self, SEL _cmd, CLLocationManager *manager, NSArray *locations) {
    NSString *key = NSStringFromClass([self class]);
    if (g_locMode == LOC_DENY) return;
    if (g_locMode == LOC_FAKE && (g_lat != 0.0 || g_lon != 0.0))
        locations = @[[[CLLocation alloc] initWithLatitude:g_lat longitude:g_lon]];
    IMP orig = [[g_origDidUpdate objectForKey:key] pointerValue];
    if (orig) ((void(*)(id,SEL,CLLocationManager*,NSArray*))orig)(self, _cmd, manager, locations);
}
static void my_didUpdateLegacy(id self, SEL _cmd, CLLocationManager *manager, CLLocation *oldLoc, CLLocation *newLoc) {
    NSString *key = NSStringFromClass([self class]);
    if (g_locMode == LOC_DENY) return;
    if (g_locMode == LOC_FAKE && (g_lat != 0.0 || g_lon != 0.0))
        newLoc = [[CLLocation alloc] initWithLatitude:g_lat longitude:g_lon];
    IMP orig = [[g_origDidUpdateLegacy objectForKey:key] pointerValue];
    if (orig) ((void(*)(id,SEL,CLLocationManager*,CLLocation*,CLLocation*))orig)(self, _cmd, manager, oldLoc, newLoc);
}
static void swizzleDelegate(id delegate) {
    if (!delegate) return;
    Class cls = [delegate class];
    NSString *clsName = NSStringFromClass(cls);
    if ([g_swizzledClasses containsObject:clsName]) return;
    Method m = class_getInstanceMethod(cls, @selector(locationManager:didUpdateLocations:));
    if (m) {
        IMP orig = method_getImplementation(m);
        [g_origDidUpdate setObject:[NSValue valueWithPointer:orig] forKey:clsName];
        method_setImplementation(m, (IMP)my_didUpdateLocations);
        [g_swizzledClasses addObject:clsName];
    }
    Method m2 = class_getInstanceMethod(cls, @selector(locationManager:didUpdateToLocation:fromLocation:));
    if (m2) {
        IMP orig2 = method_getImplementation(m2);
        [g_origDidUpdateLegacy setObject:[NSValue valueWithPointer:orig2] forKey:clsName];
        method_setImplementation(m2, (IMP)my_didUpdateLegacy);
        [g_swizzledClasses addObject:clsName];
    }
}
static IMP g_origSetDelegate = NULL;
static void my_setDelegate(id self, SEL _cmd, id delegate) {
    swizzleDelegate(delegate);
    ((void(*)(id,SEL,id))g_origSetDelegate)(self, _cmd, delegate);
}
static IMP g_origIsSimulated = NULL;
static BOOL my_isSimulated(id self, SEL _cmd) { return NO; }
static IMP g_origIsProducedByAccessory = NULL;
static BOOL my_isProducedByAccessory(id self, SEL _cmd) { return NO; }
static IMP g_origTimerFire = NULL;
static void my_timerFire(id self, SEL _cmd) {}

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
    CGFloat sw = [UIScreen mainScreen].bounds.size.width;
    CGFloat w = sw - 40;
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
    b1.frame = CGRectMake(20, y, w, 50);
    b1.backgroundColor = [UIColor systemBlueColor];
    [b1 setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b1.layer.cornerRadius = 10;
    [b1 addTarget:self action:@selector(pickVideo) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:b1]; y += 70;
    UIButton *b2 = [UIButton buttonWithType:UIButtonTypeSystem];
    [b2 setTitle:@"🖼 Pick image (custom snap)" forState:UIControlStateNormal];
    b2.frame = CGRectMake(20, y, w, 50);
    b2.backgroundColor = [UIColor systemGreenColor];
    [b2 setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b2.layer.cornerRadius = 10;
    [b2 addTarget:self action:@selector(pickImage) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:b2]; y += 70;
    UIButton *b3 = [UIButton buttonWithType:UIButtonTypeSystem];
    [b3 setTitle:@"❌ Clear virtual camera" forState:UIControlStateNormal];
    b3.frame = CGRectMake(20, y, w, 50);
    b3.backgroundColor = [UIColor systemRedColor];
    [b3 setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b3.layer.cornerRadius = 10;
    [b3 addTarget:self action:@selector(clearVC) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:b3]; y += 70;
    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 100)];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    [sv addSubview:self.statusLabel]; [self refreshStatus]; y += 110;
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"Done" forState:UIControlStateNormal];
    close.frame = CGRectMake(20, y, w, 50);
    close.backgroundColor = [UIColor darkGrayColor];
    [close setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    close.layer.cornerRadius = 10;
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:close]; y += 70;
    sv.contentSize = CGSizeMake(w, y);
    if (g_lat != 0.0 || g_lon != 0.0) {
        CLLocationCoordinate2D c = CLLocationCoordinate2DMake(g_lat, g_lon);
        [self.mapView setRegion:MKCoordinateRegionMakeWithDistance(c, 5000, 5000) animated:NO];
    } else { self.mapView.showsUserLocation = YES; }
}
- (void)refreshStatus {
    NSString *locStr = g_locMode == LOC_OFF ? @"Off" : (g_locMode == LOC_DENY ? @"Deny" : [NSString stringWithFormat:@"Fake %.5f,%.5f", g_lat, g_lon]);
    self.statusLabel.text = [NSString stringWithFormat:@"Location: %@\nVirtual cam: %@\nSaved: %lu",
        locStr, g_virtualCameraURL ? g_virtualCameraURL.lastPathComponent : @"(none)", (unsigned long)g_saved.count];
}
- (void)locModeChanged {
    g_locMode = (LocMode)self.locModeSeg.selectedSegmentIndex;
    saveLocPrefs(); [self refreshStatus];
}
- (void)useMapCenter {
    CLLocationCoordinate2D c = self.mapView.centerCoordinate;
    g_lat = c.latitude; g_lon = c.longitude;
    g_locMode = LOC_FAKE; self.locModeSeg.selectedSegmentIndex = LOC_FAKE;
    saveLocPrefs(); [self refreshStatus];
    [self.mapView setRegion:MKCoordinateRegionMakeWithDistance(c, 2000, 2000) animated:YES];
}
- (void)searchBarSearchButtonClicked:(UISearchBar *)sb {
    [sb resignFirstResponder];
    MKLocalSearchRequest *req = [[MKLocalSearchRequest alloc] init];
    req.naturalLanguageQuery = sb.text;
    MKLocalSearch *search = [[MKLocalSearch alloc] initWithRequest:req];
    [search startWithCompletionHandler:^(MKLocalSearchResponse *resp, NSError *err) {
        if (resp.mapItems.count) {
            CLLocationCoordinate2D c = resp.mapItems[0].placemark.coordinate;
            [self.mapView setRegion:MKCoordinateRegionMakeWithDistance(c, 5000, 5000) animated:YES];
        }
    }];
}
- (void)mapView:(MKMapView *)mv didUpdateUserLocation:(MKUserLocation *)userLoc {
    if (g_lat == 0.0 && g_lon == 0.0)
        [mv setRegion:MKCoordinateRegionMakeWithDistance(userLoc.coordinate, 5000, 5000) animated:NO];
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
    if (results.count == 0) return;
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
            if (!data) return;
            UIImage *img = [UIImage imageWithData:data]; if (!img) return;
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
        SnapXSettingsVC *vc = [SnapXSettingsVC new];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        UIViewController *root = [UIApplication sharedApplication].keyWindow.rootViewController;
        while (root.presentedViewController) root = root.presentedViewController;
        if (root) [root presentViewController:nav animated:YES completion:nil];
    });
}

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

static void applySwizzles(void) {
    if (g_inited) return; g_inited = YES;
    if (!g_saved) g_saved = [NSMutableSet new];
    if (!g_origDidUpdate) g_origDidUpdate = [NSMutableDictionary new];
    if (!g_origDidUpdateLegacy) g_origDidUpdateLegacy = [NSMutableDictionary new];
    if (!g_swizzledClasses) g_swizzledClasses = [NSMutableSet new];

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
        if (m) g_origIsSimulated = method_setImplementation(m, (IMP)my_isSimulated);
        Method m2 = class_getInstanceMethod(csi, sel_registerName("isProducedByAccessory"));
        if (m2) g_origIsProducedByAccessory = method_setImplementation(m2, (IMP)my_isProducedByAccessory);
    }
    Class nc = objc_getClass("NSNotificationCenter");
    if (nc) { Method m = class_getInstanceMethod(nc, sel_registerName("addObserver:selector:name:object:")); if (m) g_origAddObserver = method_setImplementation(m, (IMP)my_addObserver); }
    Class uiv = objc_getClass("UIImageView");
    if (uiv) { Method m = class_getInstanceMethod(uiv, sel_registerName("setImage:")); if (m) g_origSetImage = method_setImplementation(m, (IMP)my_setImage); }
    Class avpc = objc_getClass("AVPlayerViewController");
    if (avpc) { Method m = class_getInstanceMethod(avpc, sel_registerName("setPlayer:")); if (m) g_origSetPlayer = method_setImplementation(m, (IMP)my_setPlayer); }
    Class uir = objc_getClass("UIResponder");
    if (uir) { Method m = class_getInstanceMethod(uir, sel_registerName("motionEnded:withEvent:")); if (m) g_origMotionEnded = method_setImplementation(m, (IMP)my_motionEnded); }

    Class uis = objc_getClass("UIScreen");
    if (uis) {
        Method m = class_getInstanceMethod(uis, sel_registerName("isCaptured"));
        if (m) method_setImplementation(m, (IMP)returnNO);
    }
    Class nst = objc_getClass("NSTimer");
    if (nst) {
        Method m = class_getInstanceMethod(nst, sel_registerName("fire"));
        if (m) g_origTimerFire = method_setImplementation(m, (IMP)my_timerFire);
    }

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
    logLine(@"SnapX init");
}

__attribute__((constructor))
static void snapx_init(void) {
    loadLocPrefs();
    NSString *p = docPath(@"vircam.mp4");
    if ([[NSFileManager defaultManager] fileExistsAtPath:p])
        g_virtualCameraURL = [NSURL fileURLWithPath:p];
    else {
        NSString *p2 = docPath(@"vircam.mov");
        if ([[NSFileManager defaultManager] fileExistsAtPath:p2])
            g_virtualCameraURL = [NSURL fileURLWithPath:p2];
    }
    applySwizzles();
}
M_EOF

# ─────────────────────────────── build dylib (universal)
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

# ─────────────────────────────── inject.py (تنظيف كامل)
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

        # 1) تنظيف كامل: توقيعات، إضافات، ملحقات، metadata
        for root, dirs, files in os.walk(tmp):
            for f in list(files):
                if f in ('iTunesMetadata.plist', 'embedded.mobileprovision'):
                    try: os.remove(os.path.join(root, f))
                    except: pass
            for d in list(dirs):
                if d in ('SC_Info', '_CodeSignature', 'Watch', 'WatchKit', 'PlugIns',
                         'Extensions', 'AppClips', 'SharedFrameworks'):
                    shutil.rmtree(os.path.join(root, d), ignore_errors=True)

        app_dir = find_app(tmp)
        if not app_dir:
            raise RuntimeError('No .app bundle')

        # 2) حذف أي extensions داخل التطبيق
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

        # 5) إزالة التوقيع القديم + حقن الـ dylib
        main_bin = find_binary(app_dir)
        binary = lief.parse(main_bin)
        if binary is None:
            raise RuntimeError('lief parse failed')
        try:
            binary.remove_signature()
            print('[+] old signature removed')
        except Exception as e:
            print(f'[!] remove_signature: {e}')
        binary.add_library('@executable_path/SnapX.dylib')
        binary.write(main_bin)
        print('[+] dylib injected')

        # 6) حذف أي _CodeSignature متبقي
        for root, dirs, files in os.walk(app_dir):
            if '_CodeSignature' in dirs:
                shutil.rmtree(os.path.join(root, '_CodeSignature'), ignore_errors=True)

        # 7) ضغط IPA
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

# ─────────────────────────────── fetch.py
RUN cat > fetch.py << 'PY_EOF'
import os, sys, json, subprocess, urllib.request, zipfile, shutil

OUT = "/app/out"
DYLIB = "/app/SnapX.dylib"
TMP = "/tmp/sc.ipa"
OUT_IPA = os.path.join(OUT, "SnapX-Clone.ipa")
os.makedirs(OUT, exist_ok=True)
if os.path.exists(DYLIB):
    shutil.copy2(DYLIB, os.path.join(OUT, "SnapX.dylib"))

def dl(url):
    print("[try]", url)
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=600) as r, open(TMP, "wb") as f:
            shutil.copyfileobj(r, f, 1 << 20)
        if zipfile.is_zipfile(TMP):
            print("[ok]", url)
            return True
        print("[!] not zip")
    except Exception as e:
        print("[!]", e)
    try:
        if os.path.exists(TMP): os.remove(TMP)
    except: pass
    return False

def archive_search():
    print("[search] archive.org")
    try:
        q = "https://archive.org/advancedsearch.php?q=snapchat+ipa&fl[]=identifier&rows=15&output=json"
        with urllib.request.urlopen(q, timeout=30) as r:
            data = json.load(r)
        ids = [d["identifier"] for d in data.get("response", {}).get("docs", [])]
    except Exception as e:
        print("[!] search failed:", e); return []
    results = []
    for ident in ids:
        try:
            meta = f"https://archive.org/metadata/{ident}"
            with urllib.request.urlopen(meta, timeout=30) as r:
                md = json.load(r)
            for f in md.get("files", []):
                name = f.get("name", "")
                low = name.lower()
                if low.endswith(".ipa") and "snapchat" in low:
                    results.append(f"https://archive.org/download/{ident}/{name}")
                    if len(results) >= 5: return results
        except Exception:
            continue
    return results

def do_inject(src):
    p = subprocess.run([sys.executable, "/app/inject.py", src, DYLIB, OUT_IPA])
    return p.returncode == 0 and os.path.exists(OUT_IPA)

done = False
direct_urls = [
    "https://github.com/reversionet/Snapchat-iOS-SSL-Pinning-Bypass/releases/download/v13.85/Snapchat13.85.ipa",
    "https://archive.org/download/snapchat-decrypted-ipa/Snapchat.ipa",
    "https://archive.org/download/snapchat-ipa/Snapchat.ipa",
    "https://archive.org/download/ios-ipa-collection/Snapchat.ipa",
]
for u in direct_urls:
    if dl(u):
        if do_inject(TMP):
            done = True; break
    if os.path.exists(TMP): os.remove(TMP)

if not done:
    for u in archive_search():
        if dl(u):
            if do_inject(TMP):
                done = True; break
        if os.path.exists(TMP): os.remove(TMP)

if os.path.exists(TMP): os.remove(TMP)

print("[+] SnapX-Clone.ipa ready" if done else "[!] NO_IPA_AVAILABLE")
PY_EOF

RUN python3 /app/fetch.py

# ─────────────────────────────── server.py
RUN cat > server.py << 'PY_EOF'
import http.server, socketserver, os, urllib.parse
PORT = int(os.environ.get("PORT", "8080"))
DIRS = ["/app/out", "/app"]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        p = urllib.parse.urlparse(self.path).path
        if p in ("/", ""):
            files = []
            for d in DIRS:
                if not os.path.isdir(d): continue
                for f in sorted(os.listdir(d)):
                    if f.endswith((".ipa", ".dylib", ".zip")):
                        files.append((d, f))
            body = "<html><body style='font-family:sans-serif;padding:20px;background:#111;color:#eee'><h1>SnapX Clone</h1>"
            for d, f in files:
                sz = os.path.getsize(os.path.join(d, f)) // 1024
                body += f'<p><a href="/dl?d={urllib.parse.quote(d)}&f={urllib.parse.quote(f)}" style="color:#0a84ff">{f}</a> — {sz} KB</p>'
            body += "</body></html>"
            self.send_response(200); self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body))); self.end_headers()
            self.wfile.write(body.encode())
        elif p == "/dl":
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            d = qs.get("d", [""])[0]; f = qs.get("f", [""])[0]
            if not d or not f or ".." in d or ".." in f:
                self.send_response(400); self.end_headers(); return
            fp = os.path.join(d, f)
            if not os.path.isfile(fp):
                self.send_response(404); self.end_headers(); return
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(os.path.getsize(fp)))
            self.send_header("Content-Disposition", f'attachment; filename="{f}"')
            self.end_headers()
            with open(fp, "rb") as fh:
                while True:
                    c = fh.read(65536)
                    if not c: break
                    self.wfile.write(c)
        else:
            self.send_response(404); self.end_headers()
    def log_message(self, *a): pass
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("0.0.0.0", PORT), H) as s:
    s.serve_forever()
PY_EOF

EXPOSE 8080
CMD ["python3", "/app/server.py"]