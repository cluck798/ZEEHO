// ZHDispatcher.m — JavaScriptCore 引擎
// 每次请求创建独立 JSContext，注入 $loon/$request/$done/$persistentStore/$httpClient/
// 定时器/atob 等 shim，原封不动运行 zeeho_box_enhanced.js（Loon 分支）。
// 语义与桌面版 desktop/engine.js 保持一致：
//   - 持久化：Documents/store.json，结构 {"kv": {...}}
//   - HTTP：NSURLSession（原生发出，天然绕过 CORS）
//   - $done({response:{status,headers,body}}) → 响应回 WKURLSchemeTask
//   - 180s 兜底超时
#import "ZHDispatcher.h"
#import <JavaScriptCore/JavaScriptCore.h>
#import <UserNotifications/UserNotifications.h>

static const NSTimeInterval kDispatchGuardTimeout = 180.0;
#ifdef SINGLE_EDITION
static NSString * const kZHWidgetAppGroup = @"group.com.zeeho.signpanel.single";
#else
static NSString * const kZHWidgetAppGroup = @"group.com.zeeho.signpanel";
#endif

@interface ZHDispatcher ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *kv;
@property (nonatomic, copy) NSString *storePath;
@property (nonatomic, copy) NSString *scriptSource;
@property (nonatomic, copy) NSString *shimSource;
@property (nonatomic, copy) NSString *panelHTMLCache;
@property (nonatomic, copy) NSString *singleHTMLCache;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, assign) BOOL signinInFlight;
@property (nonatomic, copy, nullable) NSString *signinInFlightBody;
@property (nonatomic, strong) NSMutableArray<ZHDispatchCompletion> *pendingSigninCompletions;
@end

@implementation ZHDispatcher

+ (instancetype)sharedDispatcher {
    static ZHDispatcher *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        _storePath = [docs stringByAppendingPathComponent:@"store.json"];
        _kv = [self loadStore];
        _scriptSource = [self loadBundleText:@"zeeho_box_enhanced" ofType:@"js"];
        _shimSource = [self loadBundleText:@"shim" ofType:@"js"];
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = 60;
        config.timeoutIntervalForResource = 180;
        _session = [NSURLSession sessionWithConfiguration:config];
        _pendingSigninCompletions = [NSMutableArray array];
    }
    return self;
}

#pragma mark - 持久化（与桌面版 store.json 同结构）

- (NSMutableDictionary<NSString *, NSString *> *)loadStore {
    NSData *data = [NSData dataWithContentsOfFile:self.storePath];
    if (data) {
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        id kv = [obj isKindOfClass:[NSDictionary class]] ? obj[@"kv"] : nil;
        if ([kv isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *out = [NSMutableDictionary dictionary];
            [kv enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
                if ([key isKindOfClass:[NSString class]]) out[key] = [NSString stringWithFormat:@"%@", value];
            }];
            return out;
        }
    }
    return [NSMutableDictionary dictionary];
}

- (void)saveStore {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{ @"kv": self.kv }
                                                  options:NSJSONWritingPrettyPrinted
                                                    error:NULL];
    if (data) [data writeToFile:self.storePath atomically:YES];
}

- (NSString *)loadBundleText:(NSString *)name ofType:(NSString *)ext {
    NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:ext];
    if (!path) return nil;
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
}

// v2.15.5 首屏快路径：面板 HTML 原生直出（带缓存）
// 从核心脚本内嵌的 __APP_HTML_B64 提取 Base64 → 原生解码（毫秒级）→ 拼上 __PANEL_MODE__ 前缀。
// 相比走引擎：省掉「JSContext 创建 + 466KB 脚本求值 + JS 侧 atob/UTF-8 解码」，首屏明显更快。
- (NSString *)decodePanelHTMLWithAnchor:(NSString *)anchor {
    NSString *src = self.scriptSource;
    if (!src.length) return nil;
    NSRange r = [src rangeOfString:anchor];
    if (r.location == NSNotFound) return nil;
    NSUInteger start = r.location + r.length;
    NSRange end = [src rangeOfString:@"\";" options:0 range:NSMakeRange(start, src.length - start)];
    if (end.location == NSNotFound) return nil;
    NSString *b64 = [src substringWithRange:NSMakeRange(start, end.location - start)];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:b64
                                                       options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!data.length) return nil;
    NSString *html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!html.length) return nil;
    // 与脚本侧 `'<script>window.__PANEL_MODE__=1<\/script>' + __APP_HTML()` 输出保持一致
    return [@"<script>window.__PANEL_MODE__=1</script>" stringByAppendingString:html];
}

- (NSString *)panelHTMLLocal {
    if (self.panelHTMLCache) return self.panelHTMLCache;
    self.panelHTMLCache = [self decodePanelHTMLWithAnchor:@"const __APP_HTML_B64 = \""];
    return self.panelHTMLCache;
}

// v2.16.14 单账号版首屏：解码 __SINGLE_HTML_B64（脚本根路由 ?single=1 的同一份 HTML）
- (NSString *)singlePanelHTMLLocal {
    if (self.singleHTMLCache) return self.singleHTMLCache;
    self.singleHTMLCache = [self decodePanelHTMLWithAnchor:@"const __SINGLE_HTML_B64 = \""];
    return self.singleHTMLCache;
}

#pragma mark - 分发

- (BOOL)isRunSigninURL:(NSString *)url method:(NSString *)method {
    if (![[method uppercaseString] isEqualToString:@"POST"]) return NO;
    NSURLComponents *comps = url.length ? [NSURLComponents componentsWithString:url] : nil;
    return [comps.path isEqualToString:@"/api/run-signin"];
}

- (void)dispatchURL:(NSString *)url
             method:(NSString *)method
            headers:(NSDictionary *)headers
               body:(NSString *)body
         completion:(ZHDispatchCompletion)completion {
    dispatch_block_t work = ^{
        [self _dispatchURLOnMainQueue:url method:method headers:headers body:body completion:completion];
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)_dispatchURLOnMainQueue:(NSString *)url
                         method:(NSString *)method
                        headers:(NSDictionary *)headers
                           body:(NSString *)body
                     completion:(ZHDispatchCompletion)completion {
    if (!self.scriptSource.length) {
        if (completion) completion(500, @{ @"Content-Type": @"text/plain; charset=utf-8" }, @"未找到核心脚本");
        return;
    }

    BOOL isSignin = [self isRunSigninURL:url method:method];
    NSString *normalizedBody = body ?: @"";
    if (isSignin) {
        if (self.signinInFlight) {
            if ([normalizedBody isEqualToString:(self.signinInFlightBody ?: @"")]) {
                // 相同签到请求正在执行中：合并回调，避免重复发帖/点赞/签到
                if (completion) [self.pendingSigninCompletions addObject:[completion copy]];
            } else {
                completion(409,
                           @{ @"Content-Type": @"application/json" },
                           @"{\"ok\":false,\"error\":\"签到任务正在执行中，请稍候\"}");
            }
            return;
        }
        self.signinInFlight = YES;
        self.signinInFlightBody = normalizedBody;
        if (completion) [self.pendingSigninCompletions addObject:[completion copy]];
    }

    JSContext *ctx = [[JSContext alloc] init];
    __block BOOL finished = NO;
    void (^finish)(NSInteger, NSDictionary *, NSString *) = ^(NSInteger status, NSDictionary *respHeaders, NSString *respBody) {
        if (finished) return;
        finished = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSDictionary *safeHeaders = respHeaders ?: @{};
            NSString *safeBody = respBody ?: @"";
            if (isSignin) {
                NSArray<ZHDispatchCompletion> *callbacks = [self.pendingSigninCompletions copy];
                [self.pendingSigninCompletions removeAllObjects];
                self.signinInFlight = NO;
                self.signinInFlightBody = nil;
                for (ZHDispatchCompletion cb in callbacks) {
                    cb(status, safeHeaders, safeBody);
                }
            } else {
                if (completion) completion(status, safeHeaders, safeBody);
            }
        });
    };

    ctx.exceptionHandler = ^(JSContext *context, JSValue *exception) {
        NSString *msg = [exception toString] ?: @"未知JS异常";
        NSLog(@"[ZH] JS 异常: %@", msg);
        finish(500, @{ @"Content-Type": @"text/plain; charset=utf-8" }, [@"脚本执行异常: " stringByAppendingString:msg]);
    };

    NSMutableDictionary *timers = [NSMutableDictionary dictionary];
    __block NSInteger nextTimerId = 1;

    // ---- console ----
    ctx[@"__log"] = ^(NSString *message) {
        NSLog(@"[panel] %@", message);
    };

    // ---- $done 后端 ----
    ctx[@"__finish"] = ^(NSInteger status, NSString *headersJson, NSString *respBody) {
        NSDictionary *respHeaders = @{};
        NSData *data = [headersJson dataUsingEncoding:NSUTF8StringEncoding];
        if (data) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([obj isKindOfClass:[NSDictionary class]]) respHeaders = obj;
        }
        finish(status, respHeaders, respBody);
    };

    // ---- $persistentStore 后端 ----
    ctx[@"__storeRead"] = ^id(NSString *key) {
        NSString *value = self.kv[key];
        return value ? (id)value : (id)[NSNull null];
    };
    ctx[@"__storeWrite"] = ^(NSString *value, NSString *key) {
        self.kv[key] = value;
        [self saveStore];
    };

    // ---- $httpClient 后端（NSURLSession） ----
    ctx[@"__http"] = ^(NSString *httpMethod, NSString *optsJson, JSValue *callback) {
        NSDictionary *opts = @{};
        NSData *data = [optsJson dataUsingEncoding:NSUTF8StringEncoding];
        if (data) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([obj isKindOfClass:[NSDictionary class]]) opts = obj;
        }
        NSString *urlString = [opts[@"url"] isKindOfClass:[NSString class]] ? opts[@"url"] : nil;
        NSURL *target = urlString.length ? [NSURL URLWithString:urlString] : nil;
        if (!target) {
            [callback callWithArguments:@[ @"无效的请求URL", @0, @"{}", @"" ]];
            return;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:target];
        request.HTTPMethod = httpMethod.length ? httpMethod : @"GET";
        NSDictionary *reqHeaders = [opts[@"headers"] isKindOfClass:[NSDictionary class]] ? opts[@"headers"] : nil;
        [reqHeaders enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
            if ([key isKindOfClass:[NSString class]]) {
                [request setValue:[NSString stringWithFormat:@"%@", value] forHTTPHeaderField:key];
            }
        }];
        id bodyValue = opts[@"body"];
        if (bodyValue && ![request.HTTPMethod isEqualToString:@"GET"] && ![request.HTTPMethod isEqualToString:@"HEAD"]) {
            NSString *bodyString = [bodyValue isKindOfClass:[NSString class]] ? bodyValue : [NSString stringWithFormat:@"%@", bodyValue];
            request.HTTPBody = [bodyString dataUsingEncoding:NSUTF8StringEncoding];
        }
        if ([opts[@"timeout"] isKindOfClass:[NSNumber class]] && [opts[@"timeout"] doubleValue] > 0) {
            request.timeoutInterval = [opts[@"timeout"] doubleValue];
        }
        NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request
                                                     completionHandler:^(NSData *respData, NSURLResponse *response, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) {
                    [callback callWithArguments:@[ error.localizedDescription ?: @"网络请求失败", @0, @"{}", @"" ]];
                    return;
                }
                NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
                NSString *respBody = @"";
                if (respData) {
                    NSString *text = [[NSString alloc] initWithData:respData encoding:NSUTF8StringEncoding];
                    respBody = text ?: @"";
                }
                NSString *respHeadersJson = @"{}";
                NSDictionary *allHeaders = [httpResponse isKindOfClass:[NSHTTPURLResponse class]] ? httpResponse.allHeaderFields : @{};
                NSData *headerData = [NSJSONSerialization dataWithJSONObject:allHeaders options:0 error:NULL];
                if (headerData) {
                    respHeadersJson = [[NSString alloc] initWithData:headerData encoding:NSUTF8StringEncoding] ?: @"{}";
                }
                [callback callWithArguments:@[ [NSNull null], @(httpResponse.statusCode), respHeadersJson, respBody ]];
            });
        }];
        [task resume];
    };

    // ---- 定时器 ----
    ctx[@"__setTimeout"] = ^id(JSValue *fn, double delayMs) {
        NSInteger timerId = nextTimerId++;
        NSNumber *key = @(timerId);
        dispatch_block_t block = dispatch_block_create(0, ^{
            [timers removeObjectForKey:key];
            if (fn && ![fn isUndefined]) [fn callWithArguments:@[]];
        });
        timers[key] = block;
        int64_t delay = (int64_t)(MAX(delayMs, 0.0) * NSEC_PER_MSEC);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), dispatch_get_main_queue(), block);
        return @(timerId);
    };

    ctx[@"__setInterval"] = ^id(JSValue *fn, double delayMs) {
        NSInteger timerId = nextTimerId++;
        NSNumber *key = @(timerId);
        int64_t delay = (int64_t)(MAX(delayMs, 1.0) * NSEC_PER_MSEC);
        __block void (^scheduleNext)(void);
        scheduleNext = ^{
            dispatch_block_t block = dispatch_block_create(0, ^{
                if (fn && ![fn isUndefined]) [fn callWithArguments:@[]];
                if (timers[key]) scheduleNext();
            });
            timers[key] = block;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), dispatch_get_main_queue(), block);
        };
        scheduleNext();
        return @(timerId);
    };

    ctx[@"__clearTimer"] = ^(double timerId) {
        NSNumber *key = @((NSInteger)timerId);
        dispatch_block_t block = timers[key];
        if (block) {
            dispatch_block_cancel(block);
            [timers removeObjectForKey:key];
        }
    };

    // ---- atob / btoa（二进制字符串语义，逐字节对应） ----
    ctx[@"__atob"] = ^NSString *(NSString *base64) {
        NSData *data = [[NSData alloc] initWithBase64EncodedString:base64
                                                           options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (!data) return @"";
        return [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] ?: @"";
    };
    ctx[@"__btoa"] = ^NSString *(NSString *binary) {
        NSData *data = [binary dataUsingEncoding:NSISOLatin1StringEncoding allowLossyConversion:YES];
        return [data base64EncodedStringWithOptions:0] ?: @"";
    };

    // ---- v2.14.9 本地通知（UNUserNotificationCenter） ----
    // 脚本侧 notifyPush() 调 $notification.post(title, subtitle, body) → shim 转发到此
    ctx[@"__notify"] = ^(NSString *title, NSString *subtitle, NSString *body) {
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        void (^schedule)(void) = ^{
            UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
            content.title = title.length ? title : @"极核签到面板";
            if (subtitle.length) content.subtitle = subtitle;
            content.body = body.length ? body : @"";
            content.sound = [UNNotificationSound defaultSound];
            NSString *identifier = [NSString stringWithFormat:@"zeeho.%f", [[NSDate date] timeIntervalSince1970]];
            UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:identifier
                                                                                  content:content
                                                                                  trigger:nil];
            [center addNotificationRequest:request withCompletionHandler:^(NSError *err) {
                if (err) NSLog(@"[ZH] 本地通知失败: %@", err.localizedDescription);
            }];
        };
        [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
            if (settings.authorizationStatus == UNAuthorizationStatusAuthorized ||
                settings.authorizationStatus == UNAuthorizationStatusProvisional) {
                schedule();
            } else {
                [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                                      completionHandler:^(BOOL granted, NSError *err) {
                    if (granted) schedule();
                    else NSLog(@"[ZH] 通知权限未授予");
                }];
            }
        }];
    };

    // ---- 安装信息（读取 embedded.mobileprovision，判断当前安装包的签名方式） ----
    ctx[@"__installInfo"] = ^NSDictionary *{
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        NSString *provPath = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
        if (!provPath.length) {
            // 无描述文件：TrollStore / 免签
            info[@"signMethod"] = @"trollstore";
            info[@"hasProvision"] = @NO;
            return info;
        }
        NSString *raw = [NSString stringWithContentsOfFile:provPath encoding:NSUTF8StringEncoding error:NULL];
        NSRange start = [raw rangeOfString:@"<?xml"];
        NSRange end = [raw rangeOfString:@"</plist>"];
        if (!raw.length || start.location == NSNotFound || end.location == NSNotFound) {
            info[@"signMethod"] = @"unknown";
            info[@"hasProvision"] = @YES;
            return info;
        }
        NSRange plistRange = NSMakeRange(start.location, end.location + end.length - start.location);
        NSString *plistStr = [raw substringWithRange:plistRange];
        NSData *plistData = [plistStr dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:plistData options:NSPropertyListImmutable format:NULL error:NULL];
        if (![plist isKindOfClass:[NSDictionary class]]) {
            info[@"signMethod"] = @"unknown";
            info[@"hasProvision"] = @YES;
            return info;
        }
        info[@"hasProvision"] = @YES;
        // 团队标识（TeamIdentifier 为数组）
        NSArray *teamArr = plist[@"TeamIdentifier"];
        if ([teamArr isKindOfClass:[NSArray class]] && teamArr.count && [teamArr[0] isKindOfClass:[NSString class]]) {
            info[@"teamId"] = teamArr[0];
        }
        if ([plist[@"TeamName"] isKindOfClass:[NSString class]]) info[@"teamName"] = plist[@"TeamName"];
        // 过期时间（ISO，UTC）
        NSDate *exp = plist[@"ExpirationDate"];
        if ([exp isKindOfClass:[NSDate class]]) {
            NSDateFormatter *df = [[NSDateFormatter alloc] init];
            df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            df.timeZone = [NSTimeZone timeZoneWithName:@"UTC"];
            df.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
            info[@"expiration"] = [df stringFromDate:exp];
            info[@"expirationUnix"] = @((long long)[exp timeIntervalSince1970]);
            info[@"daysRemain"] = @((NSInteger)([exp timeIntervalSinceNow] / 86400.0));
        }
        // 是否企业分发（ProvisionsAllDevices=true）
        id allDev = plist[@"ProvisionsAllDevices"];
        BOOL provAll = [allDev isKindOfClass:[NSNumber class]] && [allDev boolValue];
        info[@"provisionsAllDevices"] = @(provAll);
        // 设备数（ProvisionedDevices）
        NSArray *devs = plist[@"ProvisionedDevices"];
        if ([devs isKindOfClass:[NSArray class]]) info[@"deviceCount"] = @(devs.count);
        // 判定签名方式
        if (provAll) {
            info[@"signMethod"] = @"enterprise";
        } else {
            NSTimeInterval remain = [exp isKindOfClass:[NSDate class]] ? [exp timeIntervalSinceNow] : 0;
            info[@"signMethod"] = (remain <= 86400.0 * 15) ? @"sideload" : @"developer";
        }
        return info;
    };

    // ---- 注入 $request，运行 shim + 核心脚本 ----
    NSMutableDictionary *request = [NSMutableDictionary dictionary];
    request[@"url"] = url ?: @"";
    request[@"method"] = method.length ? method : @"GET";
    request[@"headers"] = headers ?: @{};
    if (body) request[@"body"] = body;
    ctx[@"$request"] = request;

    [ctx evaluateScript:self.shimSource];
    [ctx evaluateScript:self.scriptSource];

    // 兜底超时（与桌面版一致）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDispatchGuardTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        finish(500, @{ @"Content-Type": @"text/plain; charset=utf-8" }, @"脚本执行超时(180s)");
    });
}

- (void)runOneClickSigninWithCompletion:(void (^)(BOOL ok, NSString *summary))completion {
    dispatch_block_t work = ^{
        [self dispatchURL:@"http://zeeho.box/api/run-signin"
                   method:@"POST"
                  headers:@{ @"Content-Type": @"application/json" }
                     body:@"{\"all\":true}"
               completion:^(NSInteger status, NSDictionary *respHeaders, NSString *respBody) {
            if (status < 200 || status >= 300 || !respBody.length) {
                NSString *msg = respBody.length ? respBody : [NSString stringWithFormat:@"请求失败 (HTTP %ld)", (long)status];
                if (completion) completion(NO, msg);
                return;
            }
            NSData *data = [respBody dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            NSArray *results = ([json isKindOfClass:[NSDictionary class]] && [json[@"results"] isKindOfClass:[NSArray class]])
                ? json[@"results"] : nil;
            if (!results || results.count == 0) {
                if (completion) completion(NO, @"未找到已登录账号，请先打开 App 登录");
                return;
            }

            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            BOOL allOk = YES;
            for (id item in results) {
                if (![item isKindOfClass:[NSDictionary class]]) {
                    allOk = NO;
                    [lines addObject:@"签到结果格式异常"];
                    continue;
                }
                NSDictionary *r = (NSDictionary *)item;
                NSString *name = [r[@"userName"] isKindOfClass:[NSString class]] ? r[@"userName"] : @"";
                NSString *prefix = name.length ? [name stringByAppendingString:@"："] : @"";
                NSString *err = ([r[@"error"] isKindOfClass:[NSString class]] && [r[@"error"] length]) ? r[@"error"] : nil;

                // 结合 steps 校验真实签到状态，避免核心脚本签到失败后仍置 result.success = true 导致误报
                NSArray *steps = [r[@"steps"] isKindOfClass:[NSArray class]] ? r[@"steps"] : nil;
                BOOL hasExplicitSigninOk = NO;
                NSString *signinFailStep = nil;
                for (id s in steps) {
                    if (![s isKindOfClass:[NSString class]]) continue;
                    NSString *step = (NSString *)s;
                    if ([step hasPrefix:@"签到成功"] || [step hasPrefix:@"今日已签到"]) {
                        hasExplicitSigninOk = YES;
                    } else if ([step hasPrefix:@"签到失败"] || [step hasPrefix:@"签到异常"] || [step hasPrefix:@"执行异常"]) {
                        if (!signinFailStep) signinFailStep = step;
                    }
                }

                BOOL ok = [r[@"success"] boolValue] && !err && !signinFailStep && hasExplicitSigninOk;
                if (ok) {
                    NSInteger gain = [r[@"totalGain"] integerValue];
                    NSInteger days = [r[@"continueDays"] integerValue];
                    [lines addObject:[NSString stringWithFormat:@"%@签到成功，今日 +%ld 分，连签 %ld 天", prefix, (long)gain, (long)days]];
                } else {
                    allOk = NO;
                    NSString *reason = err ?: (signinFailStep ?: @"未确认签到成功");
                    [lines addObject:[NSString stringWithFormat:@"%@签到失败（%@）", prefix, reason]];
                }
            }

            if (allOk && lines.count > 0) {
                NSDateFormatter *df = [[NSDateFormatter alloc] init];
                df.dateFormat = @"yyyy-MM-dd";
                df.timeZone = [NSTimeZone systemTimeZone];
                df.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
                [[NSUserDefaults standardUserDefaults] setObject:[df stringFromDate:[NSDate date]]
                                                          forKey:@"zeeho_last_signin_date"];
            }
            NSString *summary = lines.count ? [lines componentsJoinedByString:@"\n"] : @"未获取到有效签到结果";
            if (completion) completion(allOk && lines.count > 0, summary);
        }];
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)queryTodaySignInStatusWithCompletion:(void (^)(BOOL ok, BOOL signedToday, NSString * _Nullable errorMessage))completion {
    dispatch_block_t work = ^{
        [self dispatchURL:@"http://zeeho.box/api/accounts"
                   method:@"GET"
                  headers:@{}
                     body:nil
               completion:^(NSInteger status, NSDictionary *respHeaders, NSString *respBody) {
            if (status < 200 || status >= 300 || !respBody.length) {
                NSString *msg = respBody.length ? respBody : [NSString stringWithFormat:@"获取账号列表失败 (HTTP %ld)", (long)status];
                if (completion) completion(NO, NO, msg);
                return;
            }
            NSData *data = [respBody dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            BOOL okFlag = [json isKindOfClass:[NSDictionary class]]
                && [json[@"ok"] isKindOfClass:[NSNumber class]]
                && [json[@"ok"] boolValue];
            NSArray *accounts = (okFlag && [json[@"accounts"] isKindOfClass:[NSArray class]]) ? json[@"accounts"] : nil;
            if (!accounts) {
                if (completion) completion(NO, NO, @"账号列表数据解析失败");
                return;
            }
            if (accounts.count == 0) {
                if (completion) completion(NO, NO, @"未找到已登录账号，请先打开 App 登录");
                return;
            }

            // 本地时区今日日期（YYYY-MM-DD）与当月（YYYY-MM）
            NSDate *now = [NSDate date];
            NSDateFormatter *dayFmt = [[NSDateFormatter alloc] init];
            dayFmt.dateFormat = @"yyyy-MM-dd";
            dayFmt.timeZone = [NSTimeZone systemTimeZone];
            dayFmt.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
            NSString *today = [dayFmt stringFromDate:now];

            NSDateFormatter *monthFmt = [[NSDateFormatter alloc] init];
            monthFmt.dateFormat = @"yyyy-MM";
            monthFmt.timeZone = [NSTimeZone systemTimeZone];
            monthFmt.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
            NSString *month = [monthFmt stringFromDate:now];

            // 任一账号明确未签即可返回 false。其余账号都已签时，才需要处理查询错误。
            NSMutableArray<NSString *> *errors = [NSMutableArray array];

            __block void (^queryAtIndex)(NSUInteger);
            queryAtIndex = ^(NSUInteger idx) {
                if (idx >= accounts.count) {
                    if (errors.count > 0) {
                        if (completion) completion(NO, NO, [errors componentsJoinedByString:@"\n"]);
                    } else {
                        if (completion) completion(YES, YES, nil);
                    }
                    queryAtIndex = nil;
                    return;
                }

                NSDictionary *acc = [accounts[idx] isKindOfClass:[NSDictionary class]] ? accounts[idx] : nil;
                id rawUid = acc[@"userId"];
                NSString *uid = [rawUid isKindOfClass:[NSString class]] ? (NSString *)rawUid
                    : ([rawUid isKindOfClass:[NSNumber class]] ? [(NSNumber *)rawUid stringValue] : nil);
                if (!uid.length) {
                    [errors addObject:@"账号缺少 userId，请重新登录后重试"];
                    queryAtIndex(idx + 1);
                    return;
                }
                NSString *name = [acc[@"userName"] isKindOfClass:[NSString class]] ? acc[@"userName"] : @"";
                NSString *prefix = name.length ? [name stringByAppendingString:@"："] : @"";

                NSURLComponents *uc = [NSURLComponents componentsWithString:@"http://zeeho.box/api/supplement"];
                uc.queryItems = @[
                    [NSURLQueryItem queryItemWithName:@"action" value:@"month"],
                    [NSURLQueryItem queryItemWithName:@"month" value:month],
                    [NSURLQueryItem queryItemWithName:@"userId" value:uid]
                ];
                NSString *reqURL = uc.URL.absoluteString ?: @"";

                [self dispatchURL:reqURL
                           method:@"GET"
                          headers:@{}
                             body:nil
                       completion:^(NSInteger st, NSDictionary *hdrs, NSString *bodyStr) {
                    if (st < 200 || st >= 300 || !bodyStr.length) {
                        NSString *reason = bodyStr.length ? bodyStr : [NSString stringWithFormat:@"网络或接口异常 (HTTP %ld)", (long)st];
                        [errors addObject:[NSString stringWithFormat:@"%@查询签到状态失败（%@）", prefix, reason]];
                        queryAtIndex(idx + 1);
                        return;
                    }
                    NSData *bData = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];
                    NSDictionary *resp = bData ? [NSJSONSerialization JSONObjectWithData:bData options:0 error:NULL] : nil;
                    if (![resp isKindOfClass:[NSDictionary class]]) {
                        [errors addObject:[NSString stringWithFormat:@"%@签到状态响应解析失败", prefix]];
                        queryAtIndex(idx + 1);
                        return;
                    }
                    BOOL respOk = [resp[@"ok"] isKindOfClass:[NSNumber class]] && [resp[@"ok"] boolValue];
                    if (!respOk) {
                        NSString *errMsg = ([resp[@"error"] isKindOfClass:[NSString class]] && [resp[@"error"] length]) ? resp[@"error"] : nil;
                        if (!errMsg && [resp[@"message"] isKindOfClass:[NSString class]] && [resp[@"message"] length]) {
                            errMsg = resp[@"message"];
                        }
                        if (!errMsg) {
                            id codeVal = resp[@"code"];
                            NSString *codeStr = [codeVal isKindOfClass:[NSString class]] ? codeVal
                                : ([codeVal isKindOfClass:[NSNumber class]] ? [(NSNumber *)codeVal stringValue] : @"");
                            errMsg = codeStr.length ? [NSString stringWithFormat:@"接口返回错误码 %@", codeStr] : @"接口返回异常或 Token 已失效";
                        }
                        [errors addObject:[NSString stringWithFormat:@"%@查询签到状态失败（%@）", prefix, errMsg]];
                        queryAtIndex(idx + 1);
                        return;
                    }

                    NSDictionary *respData = [resp[@"data"] isKindOfClass:[NSDictionary class]] ? resp[@"data"] : nil;
                    NSArray *detailVos = [respData[@"nowSignDetailVos"] isKindOfClass:[NSArray class]] ? respData[@"nowSignDetailVos"] : nil;
                    if (!detailVos) {
                        [errors addObject:[NSString stringWithFormat:@"%@签到日历数据缺失", prefix]];
                        queryAtIndex(idx + 1);
                        return;
                    }

                    NSDictionary *todayEntry = nil;
                    for (id entry in detailVos) {
                        if (![entry isKindOfClass:[NSDictionary class]]) continue;
                        if ([entry[@"createDate"] isKindOfClass:[NSString class]] && [entry[@"createDate"] isEqualToString:today]) {
                            todayEntry = (NSDictionary *)entry;
                            break;
                        }
                    }
                    if (!todayEntry) {
                        [errors addObject:[NSString stringWithFormat:@"%@签到日历中未找到今日（%@）记录", prefix, today]];
                        queryAtIndex(idx + 1);
                        return;
                    }

                    // JSON 布尔值也是 NSNumber。直接取 integerValue 会把 false 和小数误判为签到状态。
                    id raw = todayEntry[@"signStatue"];
                    NSString *code = [raw isKindOfClass:[NSString class]] ? raw : nil;
                    if ([raw isKindOfClass:[NSNumber class]] &&
                        CFGetTypeID((__bridge CFTypeRef)raw) != CFBooleanGetTypeID()) {
                        code = [raw stringValue];
                    }
                    if ([code isEqualToString:@"1"] || [code isEqualToString:@"4"]) {
                        queryAtIndex = nil;
                        if (completion) completion(YES, NO, nil);
                        return;
                    }
                    // 0 为已开盲盒，3/5 为已签。未来日期或未知状态不足以判断今日是否已签。
                    if (![code isEqualToString:@"0"] && ![code isEqualToString:@"3"] && ![code isEqualToString:@"5"]) {
                        [errors addObject:[NSString stringWithFormat:@"%@无法确认今日签到状态", prefix]];
                    }
                    queryAtIndex(idx + 1);
                }];
            };

            queryAtIndex(0);
        }];
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)refreshWidgetSnapshotWithCompletion:(void (^)(BOOL ok))completion {
    dispatch_block_t work = ^{
        [self dispatchURL:@"http://zeeho.box/api/widget-snapshot"
                   method:@"GET"
                  headers:@{}
                     body:nil
               completion:^(NSInteger status, NSDictionary *respHeaders, NSString *respBody) {
            if (status != 200 || !respBody.length) {
                if (completion) completion(NO);
                return;
            }
            NSData *jsonData = [respBody dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *snap = jsonData ? [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:NULL] : nil;
            BOOL snapOk = [snap isKindOfClass:[NSDictionary class]]
                && [snap[@"ok"] isKindOfClass:[NSNumber class]]
                && [snap[@"ok"] boolValue];
            if (!snapOk) {
                // 业务失败或 JSON 解析失败时保留已有有效快照，不覆盖缓存
                if (completion) completion(NO);
                return;
            }
            NSURL *dir = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:kZHWidgetAppGroup];
            if (!dir) {
                if (completion) completion(NO);
                return;
            }
            NSURL *file = [dir URLByAppendingPathComponent:@"widget_snapshot.json"];
            BOOL written = [respBody writeToFile:file.path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            if (completion) completion(written);
        }];
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

@end
