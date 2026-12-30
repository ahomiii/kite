#import "FullscreenClient.h"
#import <dlfcn.h>
#import <objc/runtime.h>

@interface NSObject (KiteFullscreenStyle)
- (instancetype)initWithSource:(NSString *)source forMainFrameOnly:(BOOL)mainFrame;
- (void)_addUserStyleSheet:(id)style;
@end

void KiteInstallFullscreenVideoStyle(WKUserContentController *controller)
{
    Class sheet = NSClassFromString(@"_WKUserStyleSheet");
    if (![sheet instancesRespondToSelector:@selector(initWithSource:forMainFrameOnly:)] ||
        ![controller respondsToSelector:@selector(_addUserStyleSheet:)]) return;
    // The true fullscreen element alone. Inline player sizing and fullscreen
    // documents with ordinary, independently positioned videos keep their CSS.
    NSString *css = @"video:fullscreen { object-fit: contain !important; object-position: 50% 50% !important; transform: none !important; }";
    [controller _addUserStyleSheet:[[sheet alloc] initWithSource:css forMainFrameOnly:NO]];
}

// WebKit's WKPageFullScreenClientV0, from WKPageFullScreenClient.h. WKRect is
// two double pairs, identical to CGRect on the 64-bit platforms supported by Kite.
// This client replaces the animated AppKit window at the UI process boundary.
// WebCore still performs the DOM operation, including activation and iframe policy.
typedef const void *Page;
typedef const void *Listener;
typedef struct {
    int version;
    const void *info;
    void (*willEnter)(Page, Listener, const void *);
    void (*beganEnter)(Page, CGRect, CGRect, const void *);
    void (*willExit)(Page, const void *);
    void (*beganExit)(Page, CGRect, CGRect, Listener, const void *);
} FullscreenClient;

static void (*install)(Page, const FullscreenClient *);
static void (*completeWithResult)(Listener, const void *);
static void (*completeWithoutResult)(Listener);
static void complete(Listener listener)
{
    if (completeWithResult) completeWithResult(listener, NULL);
    else completeWithoutResult(listener);
}
static void (*requestExit)(Page);
static KiteFullscreenCallback notify;
static NSMapTable<NSValue *, WKWebView *> *views;
static char pageKey;

static void phase(Page page, KiteFullscreenPhase phase, CGRect before, CGRect after)
{
    WKWebView *view = [views objectForKey:[NSValue valueWithPointer:page]];
    if (view) notify(view, phase, before, after);
}

static void willEnter(Page page, Listener listener, const void *info)
{
    phase(page, KiteFullscreenPhasePrepareEnter, CGRectZero, CGRectZero);
    complete(listener);
}

static void beganEnter(Page page, CGRect before, CGRect after, const void *info)
{
    phase(page, KiteFullscreenPhaseDidLayoutEnter, before, after);
}

static void willExit(Page page, const void *info)
{
    phase(page, KiteFullscreenPhasePrepareExit, CGRectZero, CGRectZero);
}

static void beganExit(Page page, CGRect before, CGRect after, Listener listener, const void *info)
{
    complete(listener);
    phase(page, KiteFullscreenPhaseDidLayoutExit, before, after);
}

BOOL KiteInstallFullscreenClient(WKWebView *view, KiteFullscreenCallback callback)
{
    // The March 2025 client changed its callback table without a version bump.
    // The WKScriptMessage API arrived with the two-argument completion listener.
    // Safari updates independently of macOS; look up the installed WebKit ABI.
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const BOOL newerABI = dlsym(RTLD_DEFAULT, "WKScriptMessageGetBody") != NULL;
        if (!newerABI && ![NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){26, 0, 0}])
            return;
        install = dlsym(RTLD_DEFAULT, "WKPageSetFullScreenClientForTesting");
        if (newerABI) completeWithResult = dlsym(RTLD_DEFAULT, "WKCompletionListenerComplete");
        else completeWithoutResult = dlsym(RTLD_DEFAULT, "WKCompletionListenerComplete");
        requestExit = dlsym(RTLD_DEFAULT, "WKPageRequestExitFullScreen");
        views = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsWeakMemory
                                         valueOptions:NSPointerFunctionsWeakMemory capacity:0];
    });
    SEL selector = NSSelectorFromString(@"_pageForTesting");
    if (!install || (!completeWithResult && !completeWithoutResult) || !requestExit || ![view respondsToSelector:selector]) return NO;
    Page page = ((Page (*)(id, SEL))[view methodForSelector:selector])(view, selector);
    if (!page) return NO;
    NSValue *key = [NSValue valueWithPointer:page];
    objc_setAssociatedObject(view, &pageKey, key, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [views setObject:view forKey:key];
    notify = callback;
    const FullscreenClient client = { 0, NULL, willEnter, beganEnter, willExit, beganExit };
    install(page, &client);
    return YES;
}

BOOL KiteHasFullscreenClient(WKWebView *view) { return objc_getAssociatedObject(view, &pageKey) != nil; }

void KiteRequestFullscreenExit(WKWebView *view)
{
    NSValue *key = objc_getAssociatedObject(view, &pageKey);
    if (key) requestExit(key.pointerValue);
    else [view evaluateJavaScript:@"document.fullscreenElement && document.exitFullscreen()" completionHandler:nil];
}
