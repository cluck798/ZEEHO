#import "AppDelegate.h"
#import "WebViewController.h"

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    Class shortcutsBridge = NSClassFromString(@"ZeehoShortcutsBridge");
    SEL refreshSel = NSSelectorFromString(@"refreshShortcuts");
    if (shortcutsBridge && [shortcutsBridge respondsToSelector:refreshSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [shortcutsBridge performSelector:refreshSel];
#pragma clang diagnostic pop
    }

    return YES;
}

@end

@interface ZHSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation ZHSceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.backgroundColor = [UIColor colorWithRed:10/255.0 green:15/255.0 blue:30/255.0 alpha:1.0];
}

- (void)sceneWillEnterForeground:(UIScene *)scene {
    // 后台查询不加载面板，避免 panel-open 触发自动补签。
    if (self.window.rootViewController) return;
    self.window.rootViewController = [[WebViewController alloc] init];
    [self.window makeKeyAndVisible];

    // 诊断：上次启动若崩溃，会写入 Documents/crash.log，这里弹窗展示原因
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *crashLog = [docs stringByAppendingPathComponent:@"crash.log"];
    NSData *crashData = [NSData dataWithContentsOfFile:crashLog];
    if (crashData.length) {
        NSString *text = [[NSString alloc] initWithData:crashData encoding:NSUTF8StringEncoding] ?: @"(无法读取)";
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"上次启动发生崩溃"
                                                                           message:text
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [[NSFileManager defaultManager] removeItemAtPath:crashLog error:NULL];
            }]];
            [self.window.rootViewController presentViewController:alert animated:YES completion:nil];
        });
    }
}

@end
