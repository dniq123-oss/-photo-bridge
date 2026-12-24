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

# ─────────────── الأيقونات (الأساسية بنفسجية)
RUN python3 - << 'PY'
from PIL import Image, ImageDraw
import os
os.makedirs("build/JailbreakWatch.app", exist_ok=True)
colors = {
    "": (175, 82, 222),          # primary = purple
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
        if name:
            fname = f"build/JailbreakWatch.app/{name}-60{suffix}.png"
        else:
            fname = f"build/JailbreakWatch.app/Icon-60{suffix}.png"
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

# ─────────────── AppDelegate.h
RUN cat > AppDelegate.h << 'H_EOF'
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
@interface AppDelegate : UIResponder <UIApplicationDelegate, UNUserNotificationCenterDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
H_EOF

# ─────────────── AppDelegate.m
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

# ─────────────── ViewController.h
RUN cat > ViewController.h << 'H_EOF'
#import <UIKit/UIKit.h>
@interface ViewController : UIViewController
@end
H_EOF

# ─────────────── ViewController.m
RUN cat > ViewController.m << 'M_EOF'
#import "ViewController.h"
#import "ReposViewController.h"
#import <UserNotifications/UserNotifications.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface ViewController () <PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIImageView *headerImage;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) NSMutableSet *seenItems;
@property (nonatomic, strong) NSMutableArray *foundRepos;
@end

@implementation ViewController

- (NSString *)savedName {
    NSString *n = [[NSUserDefaults standardUserDefaults] stringForKey:@"app_title"];
    return n.length > 0 ? n : @"مراقب الجيلبريك";
}
- (NSString *)savedNotifTitle {
    NSString *n = [[NSUserDefaults standardUserDefaults] stringForKey:@"notif_title"];
    return n.length > 0 ? n : @"مراقب الجيلبريك";
}
- (NSString *)savedNotifBody {
    NSString *n = [[NSUserDefaults standardUserDefaults] stringForKey:@"notif_body"];
    return n.length > 0 ? n : @"تم العثور على ريبو جديد";
}
- (NSString *)imagePath {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/JBWatch"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"custom.png"];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.navigationController.navigationBar.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    self.view.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;

    self.seenItems = [NSMutableSet new];
    NSArray *savedSeen = [[NSUserDefaults standardUserDefaults] arrayForKey:@"seen"];
    if (savedSeen) [self.seenItems addObjectsFromArray:savedSeen];

    self.foundRepos = [NSMutableArray new];
    NSArray *savedRepos = [[NSUserDefaults standardUserDefaults] arrayForKey:@"found_repos"];
    if (savedRepos) [self.foundRepos addObjectsFromArray:savedRepos];

    self.scrollView = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    self.scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.scrollView];

    CGFloat w = self.view.bounds.size.width - 40;
    CGFloat y = 20;

    self.headerImage = [[UIImageView alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - 100)/2, y, 100, 100)];
    self.headerImage.contentMode = UIViewContentModeScaleAspectFill;
    self.headerImage.layer.cornerRadius = 22;
    self.headerImage.clipsToBounds = YES;
    self.headerImage.backgroundColor = [UIColor systemGray5Color];
    UIImage *custom = [UIImage imageWithContentsOfFile:[self imagePath]];
    self.headerImage.image = custom ?: [UIImage systemImageNamed:@"magnifyingglass.circle.fill"];
    self.headerImage.tintColor = [UIColor systemBlueColor];
    [self.scrollView addSubview:self.headerImage];
    y += 120;

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 70)];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.font = [UIFont systemFontOfSize:14];
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
    self.statusLabel.text = @"اضغط «فحص الآن» للبحث عن أحدث ريبوهات جيلبريك iOS 27";
    [self.scrollView addSubview:self.statusLabel];
    y += 90;

    NSArray *titles = @[
        @"🔍 فحص الآن",
        @"📋 الريبوهات المكتشفة",
        @"🔔 تجربة إشعار",
        @"⚙️ تعديل نص الإشعار",
        @"✏️ تغيير الاسم",
        @"🎨 تغيير الأيقونة (ألوان)",
        @"🖼️ تغيير الصورة"
    ];
    NSArray *colors = @[
        [UIColor systemBlueColor],
        [UIColor systemIndigoColor],
        [UIColor systemGreenColor],
        [UIColor systemGrayColor],
        [UIColor systemPurpleColor],
        [UIColor systemTealColor],
        [UIColor systemOrangeColor]
    ];
    SEL actions[7] = {
        @selector(checkNow),
        @selector(showRepos),
        @selector(testNotif),
        @selector(editNotifText),
        @selector(promptName),
        @selector(promptIcon),
        @selector(promptPicture)
    };

    for (int i = 0; i < 7; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:titles[i] forState:UIControlStateNormal];
        b.frame = CGRectMake(20, y, w, 55);
        b.backgroundColor = colors[i];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        b.layer.cornerRadius = 12;
        [b addTarget:self action:actions[i] forControlEvents:UIControlEventTouchUpInside];
        [self.scrollView addSubview:b];
        y += 70;
    }

    self.scrollView.contentSize = CGSizeMake(self.view.bounds.size.width, y + 40);
    self.title = [self savedName];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.title = [self savedName];
}

- (void)checkNow {
    self.statusLabel.text = @"جاري الفحص...";
    NSURL *url = [NSURL URLWithString:@"https://api.github.com/search/repositories?q=ios+27+jailbreak+in:name,description&sort=updated&order=desc&per_page=15"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"JBWatch" forHTTPHeaderField:@"User-Agent"];

    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                self.statusLabel.text = [NSString stringWithFormat:@"خطأ: %@", error.localizedDescription];
                return;
            }
            NSError *jsonErr = nil;
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
            NSArray *items = json[@"items"];
            if (![items isKindOfClass:[NSArray class]] || items.count == 0) {
                self.statusLabel.text = @"لا توجد نتائج";
                return;
            }
            [self.foundRepos removeAllObjects];
            NSInteger newCount = 0;
            for (NSDictionary *item in items) {
                NSString *fn = item[@"full_name"] ?: @"";
                NSString *desc = item[@"description"] ?: @"";
                NSString *html = item[@"html_url"] ?: @"";
                [self.foundRepos addObject:@{
                    @"name": fn,
                    @"desc": desc,
                    @"url": html
                }];
                if (fn.length > 0 && ![self.seenItems containsObject:fn]) {
                    [self.seenItems addObject:fn];
                    newCount++;
                }
            }
            [[NSUserDefaults standardUserDefaults] setObject:[self.seenItems allObjects] forKey:@"seen"];
            [[NSUserDefaults standardUserDefaults] setObject:self.foundRepos forKey:@"found_repos"];
            [[NSUserDefaults standardUserDefaults] synchronize];

            self.statusLabel.text = [NSString stringWithFormat:@"تم العثور على %ld ريبو — منها %ld جديد",
                                     (long)items.count, (long)newCount];
            if (newCount > 0) {
                [self fireNotification:[self savedNotifTitle]
                                  body:[NSString stringWithFormat:@"%ld ريبو جديد على GitHub", (long)newCount]];
            }
        });
    }] resume];
}

- (void)showRepos {
    ReposViewController *vc = [ReposViewController new];
    vc.repos = self.foundRepos;
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)testNotif {
    [self fireNotification:[self savedNotifTitle] body:[self savedNotifBody]];
    self.statusLabel.text = @"تم إرسال إشعار تجريبي";
}

- (NSURL *)attachmentImageURL {
    NSString *custom = [self imagePath];
    NSString *src = nil;
    if ([[NSFileManager defaultManager] fileExistsAtPath:custom]) src = custom;
    else src = [[NSBundle mainBundle] pathForResource:@"Icon-60@3x" ofType:@"png"];
    if (!src) return nil;
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"notif_img.png"];
    [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
    [[NSFileManager defaultManager] copyItemAtPath:src toPath:tmp error:nil];
    return [NSURL fileURLWithPath:tmp];
}

- (void)fireNotification:(NSString *)title body:(NSString *)body {
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        if (settings.authorizationStatus != UNAuthorizationStatusAuthorized) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIAlertController *al = [UIAlertController alertControllerWithTitle:@"الإشعارات مغلقة"
                    message:@"فعّل الإشعارات من الإعدادات"
                    preferredStyle:UIAlertControllerStyleAlert];
                [al addAction:[UIAlertAction actionWithTitle:@"فتح الإعدادات" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:UIApplicationOpenSettingsURLString] options:@{} completionHandler:nil];
                }]];
                [al addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:nil]];
                [self presentViewController:al animated:YES completion:nil];
            });
            return;
        }
        UNMutableNotificationContent *content = [UNMutableNotificationContent new];
        content.title = title;
        content.body = body;
        content.sound = [UNNotificationSound defaultSound];

        NSURL *attURL = [self attachmentImageURL];
        if (attURL) {
            NSError *attErr = nil;
            UNNotificationAttachment *att = [UNNotificationAttachment attachmentWithIdentifier:@"snapx_img" URL:attURL options:nil error:&attErr];
            if (att) content.attachments = @[att];
        }

        UNTimeIntervalNotificationTrigger *trigger = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:1.0 repeats:NO];
        UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:[NSUUID UUID].UUIDString content:content trigger:trigger];
        [center addNotificationRequest:req withCompletionHandler:^(NSError *e) {
            if (e) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"خطأ في الإشعار"
                        message:e.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
                    [al addAction:[UIAlertAction actionWithTitle:@"حسناً" style:UIAlertActionStyleDefault handler:nil]];
                    [self presentViewController:al animated:YES completion:nil];
                });
            }
        }];
    }];
}

- (void)editNotifText {
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"تعديل نص الإشعار"
        message:@"اكتب العنوان والنص اللي تبغاهم في الإشعار"
        preferredStyle:UIAlertControllerStyleAlert];
    [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"العنوان (فوق)";
        tf.text = [self savedNotifTitle];
        tf.textAlignment = NSTextAlignmentRight;
    }];
    [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"النص (تحت)";
        tf.text = [self savedNotifBody];
        tf.textAlignment = NSTextAlignmentRight;
    }];
    [al addAction:[UIAlertAction actionWithTitle:@"حفظ" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *t = al.textFields[0].text;
        NSString *b = al.textFields[1].text;
        [[NSUserDefaults standardUserDefaults] setObject:t forKey:@"notif_title"];
        [[NSUserDefaults standardUserDefaults] setObject:b forKey:@"notif_body"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        self.statusLabel.text = @"تم حفظ نص الإشعار";
    }]];
    [al addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:al animated:YES completion:nil];
}

- (void)promptName {
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"تغيير الاسم"
        message:@"اكتب اسم التطبيق الجديد" preferredStyle:UIAlertControllerStyleAlert];
    [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = [self savedName];
        tf.textAlignment = NSTextAlignmentRight;
    }];
    [al addAction:[UIAlertAction actionWithTitle:@"حفظ" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *n = al.textFields.firstObject.text;
        if (n.length > 0) {
            [[NSUserDefaults standardUserDefaults] setObject:n forKey:@"app_title"];
            [[NSUserDefaults standardUserDefaults] synchronize];
            self.title = n;
            self.statusLabel.text = @"تم تغيير الاسم";
        }
    }]];
    [al addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:al animated:YES completion:nil];
}

- (void)promptIcon {
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"تغيير الأيقونة"
        message:@"اختر لون الأيقونة (الإشعار يستخدم الأساسية البنفسجية)" preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray *names = @[@"بنفسجي (افتراضي)", @"أزرق", @"أخضر", @"أحمر"];
    NSArray *ids = @[@"", @"IconBlue", @"IconGreen", @"IconRed"];
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *label = names[i];
        NSString *ident = ids[i];
        [al addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSString *identToUse = ident.length > 0 ? ident : nil;
            [[UIApplication sharedApplication] setAlternateIconName:identToUse completionHandler:^(NSError *err) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (err) {
                        UIAlertController *e = [UIAlertController alertControllerWithTitle:@"خطأ"
                            message:err.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
                        [e addAction:[UIAlertAction actionWithTitle:@"حسناً" style:UIAlertActionStyleDefault handler:nil]];
                        [self presentViewController:e animated:YES completion:nil];
                    } else {
                        self.statusLabel.text = @"تم تغيير الأيقونة";
                    }
                });
            }];
        }]];
    }
    [al addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:nil]];
    if (al.popoverPresentationController) {
        al.popoverPresentationController.sourceView = self.view;
        al.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width/2, self.view.bounds.size.height/2, 1, 1);
    }
    [self presentViewController:al animated:YES completion:nil];
}

- (void)promptPicture {
    UIAlertController *al = [UIAlertController alertControllerWithTitle:@"تغيير الصورة"
        message:@"اختر مصدر الصورة" preferredStyle:UIAlertControllerStyleActionSheet];
    [al addAction:[UIAlertAction actionWithTitle:@"من الصور" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self pickFromPhotos];
    }]];
    [al addAction:[UIAlertAction actionWithTitle:@"من الملفات" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self pickFromFiles];
    }]];
    [al addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:nil]];
    if (al.popoverPresentationController) {
        al.popoverPresentationController.sourceView = self.view;
        al.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width/2, self.view.bounds.size.height/2, 1, 1);
    }
    [self presentViewController:al animated:YES completion:nil];
}

- (void)pickFromPhotos {
    PHPickerConfiguration *cfg = [PHPickerConfiguration new];
    cfg.filter = [PHPickerFilter imagesFilter];
    cfg.selectionLimit = 1;
    PHPickerViewController *p = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    p.delegate = self;
    [self presentViewController:p animated:YES completion:nil];
}

- (void)pickFromFiles {
    UIDocumentPickerViewController *dp = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeImage]];
    dp.delegate = self;
    dp.allowsMultipleSelection = NO;
    [self presentViewController:dp animated:YES completion:nil];
}

- (void)handlePickedImage:(UIImage *)img {
    if (!img) return;
    NSData *png = UIImagePNGRepresentation(img);
    [png writeToFile:[self imagePath] atomically:YES];
    self.headerImage.image = img;
    self.statusLabel.text = @"تم حفظ الصورة";
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) return;
    NSItemProvider *prov = results[0].itemProvider;
    if ([prov hasItemConformingToTypeIdentifier:@"public.image"]) {
        [prov loadDataRepresentationForTypeIdentifier:@"public.image" completionHandler:^(NSData *data, NSError *err) {
            if (!data) return;
            UIImage *img = [UIImage imageWithData:data];
            dispatch_async(dispatch_get_main_queue(), ^{ [self handlePickedImage:img]; });
        }];
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (urls.count == 0) return;
    NSURL *url = urls.firstObject;
    BOOL access = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (access) [url stopAccessingSecurityScopedResource];
    UIImage *img = [UIImage imageWithData:data];
    [self handlePickedImage:img];
}
@end
M_EOF

# ─────────────── ReposViewController.h
RUN cat > ReposViewController.h << 'H_EOF'
#import <UIKit/UIKit.h>
@interface ReposViewController : UITableViewController
@property (nonatomic, strong) NSArray *repos;
@end
H_EOF

# ─────────────── ReposViewController.m
RUN cat > ReposViewController.m << 'M_EOF'
#import "ReposViewController.h"

@implementation ReposViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"الريبوهات المكتشفة";
    self.tableView.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.repos.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellId = @"repoCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellId];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.textLabel.textAlignment = NSTextAlignmentRight;
        cell.detailTextLabel.textAlignment = NSTextAlignmentRight;
        cell.detailTextLabel.numberOfLines = 2;
    }
    NSDictionary *repo = self.repos[indexPath.row];
    cell.textLabel.text = repo[@"name"];
    cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    cell.detailTextLabel.text = repo[@"desc"];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *repo = self.repos[indexPath.row];
    NSString *urlStr = repo[@"url"];
    if (urlStr.length > 0) {
        NSURL *url = [NSURL URLWithString:urlStr];
        if (url) [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    }
}
@end
M_EOF

# ─────────────── compile ObjC
RUN set -eux; \
    clang -target arm64-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk -fobjc-arc -fblocks -c main.m -o main.o; \
    clang -target arm64-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk -fobjc-arc -fblocks -c AppDelegate.m -o AppDelegate.o; \
    clang -target arm64-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk -fobjc-arc -fblocks -c ViewController.m -o ViewController.o; \
    clang -target arm64-apple-ios15.0 -isysroot /opt/sdk/iPhoneOS.sdk -fobjc-arc -fblocks -c ReposViewController.m -o ReposViewController.o

# ─────────────── link
RUN set -eux; \
    LD=$(command -v ld64.lld || command -v ld64.lld-14); \
    $LD -arch arm64 -platform_version ios 15.0 15.0 -execute \
        -syslibroot /opt/sdk/iPhoneOS.sdk -L/opt/sdk/iPhoneOS.sdk/usr/lib \
        -framework UIKit -framework Foundation -framework UserNotifications \
        -framework PhotosUI -framework UniformTypeIdentifiers \
        -lobjc -lSystem -undefined dynamic_lookup -e _main \
        -o build/JailbreakWatch.app/JailbreakWatch \
        main.o AppDelegate.o ViewController.o ReposViewController.o; \
    chmod +x build/JailbreakWatch.app/JailbreakWatch; \
    file build/JailbreakWatch.app/JailbreakWatch

# ─────────────── Info.plist
RUN cat > build/JailbreakWatch.app/Info.plist << 'P_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>ar</string>
    <key>CFBundleExecutable</key><string>JailbreakWatch</string>
    <key>CFBundleIdentifier</key><string>com.nyx.jbwatch</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>JailbreakWatch</string>
    <key>CFBundleDisplayName</key><string>مراقب الجيلبريك</string>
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
    rm -f /app/JailbreakWatch.ipa; \
    zip -qr /app/JailbreakWatch.ipa Payload; \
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