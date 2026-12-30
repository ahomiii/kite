#import "ChromiumShims.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <objc/objc-exception.h>

NSObject *KiteMakeEngineWindow(NSRect rect) {
    Class cls = NSClassFromString(@"ArdiaCoreWindow");
    SEL sel = NSSelectorFromString(@"initWithContentRect:");
    if (!cls || ![cls instancesRespondToSelector:sel]) return nil;
    id allocated = [cls alloc];
    return ((id (*)(id, SEL, NSRect))objc_msgSend)(allocated, sel, rect);
}

const char *KiteLoadEngine(const char *path) {
    void *handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL | 0x100 /* RTLD_FIRST */);
    return handle ? NULL : dlerror();
}

int KiteRunEngine(int argc, const char **argv, id delegate) {
    Class cls = NSClassFromString(@"ArdiaCoreEngine");
    SEL sel = NSSelectorFromString(@"runWithArgc:argv:delegate:");
    if (!cls || ![cls respondsToSelector:sel]) return -1;
    return ((int (*)(id, SEL, int, const char **, id))objc_msgSend)(cls, sel, argc, argv, delegate);
}

int KiteRunEngineChild(int argc, const char **argv) {
    int (*chromeMain)(int, const char **) = (int (*)(int, const char **))dlsym(RTLD_DEFAULT, "ChromeMain");
    if (!chromeMain) return 1;
    return chromeMain(argc, argv);
}

IMP KiteSwizzle(Class cls, SEL selector, id block) {
    IMP replacement = imp_implementationWithBlock(block);
    Method own = class_getInstanceMethod(cls, selector);
    if (!own) return NULL;
    const char *types = method_getTypeEncoding(own);
    // Add to the class itself first, so an inherited method is overridden, not replaced for every class.
    IMP previous = method_getImplementation(own);
    if (!class_addMethod(cls, selector, replacement, types)) {
        previous = method_setImplementation(class_getInstanceMethod(cls, selector), replacement);
    }
    return previous;
}

static objc_exception_preprocessor previousPreprocessor;

static id KiteExceptionPreprocessor(id exception) {
    @autoreleasepool {
        NSArray<NSString *> *stack = [NSThread callStackSymbols];
        NSRange range = NSMakeRange(0, MIN((NSUInteger)24, stack.count));
        NSLog(@"Kite: Objective-C exception thrown: %@: %@\n%@", [exception name], [exception reason],
              [[stack subarrayWithRange:range] componentsJoinedByString:@"\n"]);
    }
    return previousPreprocessor ? previousPreprocessor(exception) : exception;
}

void KiteLogThrownExceptions(void) {
    previousPreprocessor = objc_setExceptionPreprocessor(KiteExceptionPreprocessor);
}
