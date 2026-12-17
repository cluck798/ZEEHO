#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^ZHDispatchCompletion)(NSInteger status, NSDictionary *headers, NSString *body);

/// JavaScriptCore 引擎：每次请求创建独立 JSContext 运行核心脚本（Loon 环境），
/// 与桌面版 desktop/engine.js 的语义保持一致。
@interface ZHDispatcher : NSObject

+ (instancetype)sharedDispatcher;

- (void)dispatchURL:(NSString *)url
             method:(NSString *)method
            headers:(NSDictionary *)headers
               body:(nullable NSString *)body
         completion:(ZHDispatchCompletion)completion;

/// 供快捷指令（App Intents）与后台定时签到复用的统一一键签到入口
- (void)runOneClickSigninWithCompletion:(void (^)(BOOL ok, NSString *summary))completion;

/// 供快捷指令只读查询今日真实签到状态（不触发签到或任何社区任务）
- (void)queryTodaySignInStatusWithCompletion:(void (^)(BOOL ok, BOOL signedToday, NSString * _Nullable errorMessage))completion;

/// 拉取 /api/widget-snapshot 并校验业务 ok=true 后写入 App Group 的 widget_snapshot.json
- (void)refreshWidgetSnapshotWithCompletion:(nullable void (^)(BOOL ok))completion;

/// 面板 HTML 原生直出（带缓存）：从核心脚本内嵌的 __APP_HTML_B64 原生解码并拼上
/// __PANEL_MODE__ 前缀，供 App 首屏快路径使用，避免首屏等待一整轮脚本求值。
/// 脚本结构变化导致提取失败时返回 nil（调用方回退引擎通道）。
- (nullable NSString *)panelHTMLLocal;

/// 单账号版面板 HTML 原生直出（带缓存）：解码脚本内嵌的 __SINGLE_HTML_B64，
/// 供单账号 target（?single=1）首屏快路径使用。
- (nullable NSString *)singlePanelHTMLLocal;

@end

NS_ASSUME_NONNULL_END
