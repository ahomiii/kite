#import <WebKit/WebKit.h>

typedef NS_ENUM(NSInteger, KiteFullscreenPhase) {
    KiteFullscreenPhasePrepareEnter, KiteFullscreenPhaseDidLayoutEnter,
    KiteFullscreenPhasePrepareExit, KiteFullscreenPhaseDidLayoutExit,
};

typedef void (*KiteFullscreenCallback)(WKWebView * _Nonnull, KiteFullscreenPhase, CGRect, CGRect);

void KiteInstallFullscreenVideoStyle(WKUserContentController * _Nonnull controller);
BOOL KiteInstallFullscreenClient(WKWebView * _Nonnull view, KiteFullscreenCallback _Nonnull callback);
BOOL KiteHasFullscreenClient(WKWebView * _Nonnull view);
void KiteRequestFullscreenExit(WKWebView * _Nonnull view);
