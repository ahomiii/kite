#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

/// `[[ArdiaCoreWindow alloc] initWithContentRect:rect]`, or nil when the engine isn't loaded.
/// (An `init…` call has to be made from Objective-C to get its ownership rules right.)
NSObject *_Nullable KiteMakeEngineWindow(NSRect rect);

/// dlopen()s the engine framework binary at `path`. Returns NULL on success, else dlerror()'s text.
const char *_Nullable KiteLoadEngine(const char *path);

/// `+[ArdiaCoreEngine runWithArgc:argv:delegate:]`: runs Chromium (and the app) until it quits.
/// Returns -1 when the class or method is missing.
int KiteRunEngine(int argc, const char *_Nonnull *_Nonnull argv, id delegate);

/// Calls `ChromeMain` for a Chromium child process started with Kite's executable (`--type=…`).
int KiteRunEngineChild(int argc, const char *_Nonnull *_Nonnull argv);

/// Replaces `selector`'s implementation on `cls` with `block` (an `imp_implementationWithBlock` block taking
/// the receiver first), returning the previous implementation (or NULL when `cls` had none of its own and
/// none inherited).
IMP _Nullable KiteSwizzle(Class cls, SEL selector, id block);

/// Debug: logs every Objective-C exception as it is thrown (name, reason, the thrower's stack), caught or not.
void KiteLogThrownExceptions(void);

NS_ASSUME_NONNULL_END
