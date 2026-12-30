// Headless check of ChromiumBlocker's uBlock Origin driver against the real engine (scripts/chromium-blocker-check/run.sh).
// Boots ArdiaCore in this tiny host (window off-screen and transparent, no Dock icon, muted, own profile), holds page
// loads, loads uBlock Origin as a component extension, runs the driver's calls from js/*.js in its page, and loads a
// local test page under each setting. Every line it logs starts with "BLK"; check.py reads them.
#import <AppKit/AppKit.h>
#import <dlfcn.h>
#import <objc/message.h>

static NSString *gDir, *gPort, *gExt; static id gEngine, gProfile, gCore, gPage; static NSMutableArray *gKeep; static CFAbsoluteTime gT0;
#define LOG(fmt, ...) NSLog(@"BLK %.2f " fmt, CFAbsoluteTimeGetCurrent() - gT0, ##__VA_ARGS__)
@interface Watch : NSObject @property int blocked; @property NSString *name; @end
@implementation Watch
- (void)tab:(id)tab didBlockRequests:(int)count lastURL:(NSString *)url { self.blocked += count; LOG(@"%@ blocked +%d (%@)", self.name, count, url); }
- (void)tabDidCommitDocument:(id)tab { LOG(@"%@ commit %@", self.name, [tab valueForKey:@"url"]); }
@end
static void After(double s, dispatch_block_t b) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(s * NSEC_PER_SEC)), dispatch_get_main_queue(), b); }
static void Eval(id tab, NSString *code, void (^cb)(NSString *)) {
  ((void (*)(id, SEL, NSString *, void (^)(NSString *)))objc_msgSend)(tab, @selector(evaluate:completion:), code, ^(NSString *j) { dispatch_async(dispatch_get_main_queue(), ^{ cb(j); }); });
}
static void EvalFile(NSString *name, void (^cb)(NSString *)) {
  NSString *code = [NSString stringWithContentsOfFile:[gDir stringByAppendingPathComponent:name] encoding:NSUTF8StringEncoding error:nil];
  CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
  Eval(gPage, code, ^(NSString *j) { LOG(@"%@ (%.0f ms) -> %@", name, (CFAbsoluteTimeGetCurrent() - t) * 1000, j.length > 1500 ? [j substringToIndex:1500] : j); cb(j); });
}
static id Open(NSString *url, Watch *w) {
  id tab = ((id (*)(id, SEL, NSString *, id, BOOL))objc_msgSend)(gCore, @selector(openTab:profile:foreground:), url, gProfile, NO);
  [gKeep addObject:tab]; if (w) { [gKeep addObject:w]; [tab setValue:w forKey:@"delegate"]; }
  [tab setValue:@YES forKey:@"muted"];
  return tab;
}
static void PageCheck(NSString *name, NSString *url, void (^next)(void)) {
  Watch *w = [Watch new]; w.name = name; id tab = Open(url, w);
  After(5, ^{
    Eval(tab, @"post('result', JSON.stringify({url: location.href, r: window.r, ad: getComputedStyle(document.getElementById('ad1')||document.body).display, ok: getComputedStyle(document.getElementById('ok1')||document.body).display, hide: getComputedStyle(document.getElementById('hide1')||document.body).display}))", ^(NSString *j) {
      LOG(@"PAGE %@ blocked=%d url=%@ page=%@", name, w.blocked, [tab valueForKey:@"url"], j);
      [tab performSelector:@selector(close)];
      next();
    });
  });
}
@interface D : NSObject @end
@implementation D
- (void)engineDidStart {
  [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
  gEngine = [NSClassFromString(@"ArdiaCoreEngine") valueForKey:@"sharedEngine"];
  gProfile = [gEngine valueForKey:@"defaultProfile"];
  LOG(@"chromium %@", [gEngine valueForKey:@"chromiumVersion"]);
  gCore = ((id (*)(id, SEL, NSRect))objc_msgSend)([NSClassFromString(@"ArdiaCoreWindow") alloc], @selector(initWithContentRect:), NSMakeRect(-30000, -30000, 800, 600));
  [gKeep addObject:gCore];
  NSWindow *cw = [gCore valueForKey:@"window"]; cw.alphaValue = 0; cw.ignoresMouseEvents = YES; [cw setFrameOrigin:NSMakePoint(-30000, -30000)];
  NSString *pid = NSProcessInfo.processInfo.environment[@"SPIKE_ID"];
  ((void (*)(id, SEL, NSString *))objc_msgSend)(gProfile, @selector(holdNavigationsUntilRulesetsOf:), pid);
  gExt = ((NSString *(*)(id, SEL, NSString *))objc_msgSend)(gProfile, @selector(loadComponentExtension:), NSProcessInfo.processInfo.environment[@"SPIKE_EXT"]);
  LOG(@"extension %@ (expected %@)", gExt, pid);
  NSString *base = [NSString stringWithFormat:@"http://127.0.0.1:%@", gPort];
  Watch *held = [Watch new]; held.name = @"HELD"; Open([base stringByAppendingString:@"/page.html"], held);
  gPage = Open([NSString stringWithFormat:@"chrome-extension://%@/blank.html", gExt], nil);
  __block void (^wait)(void) = nil; __block int tries = 0; // retained until the page loads (released below)
  wait = ^{
    if ([[gPage valueForKey:@"loading"] boolValue] || ![[gPage valueForKey:@"url"] hasPrefix:@"chrome-extension://"]) { if (++tries < 200) After(0.03, wait); return; }
    LOG(@"extension page loaded");
    EvalFile(@"state.js", ^(NSString *a) {
    EvalFile(@"apply.js", ^(NSString *b) {
      ((void (*)(id, SEL))objc_msgSend)(gProfile, @selector(releaseNavigationHoldReady)); LOG(@"hold released");
      After(4, ^{ LOG(@"HELD tab blocked=%d", held.blocked);
      EvalFile(@"state.js", ^(NSString *c) {
      EvalFile(@"lint.js", ^(NSString *c2) {
      PageCheck(@"T1-params", [base stringByAppendingString:@"/page.html?fbclid=kite&utm_source=kite&id=1"], ^{
      PageCheck(@"T2-debounce", [NSString stringWithFormat:@"http://go.redirectingat.com/?id=1&url=%@", [[base stringByAppendingString:@"/dest.html"] stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet]], ^{
      EvalFile(@"apply-allow.js", ^(NSString *d) {
      PageCheck(@"T3-allowed", [base stringByAppendingString:@"/page.html"], ^{
      EvalFile(@"apply-on.js", ^(NSString *e) {
      PageCheck(@"T4-on", [base stringByAppendingString:@"/page.html"], ^{
      EvalFile(@"apply-off.js", ^(NSString *f) {
      PageCheck(@"T5-off", [base stringByAppendingString:@"/page.html"], ^{
      EvalFile(@"apply-again.js", ^(NSString *g) {
      PageCheck(@"T6-on-again", [base stringByAppendingString:@"/page.html"], ^{
      EvalFile(@"inject.js", ^(NSString *h) {
      EvalFile(@"apply-external.js", ^(NSString *i) {
      EvalFile(@"apply-again.js", ^(NSString *k) {
      EvalFile(@"apply-again.js", ^(NSString *l) {
      EvalFile(@"state.js", ^(NSString *m) {
        LOG(@"DONE"); [gEngine performSelector:@selector(quit)];
      }); }); }); }); }); }); }); }); }); }); }); }); }); }); }); }); }); }); }); });
  };
  After(0.1, wait);
}
- (void)engineWillShutDown {}
- (void)engineQuitCancelled {}
- (id)engineWindowForNewBrowserOfProfile:(id)p type:(NSString *)t { return nil; }
- (BOOL)engineIsReservedKeyEvent:(NSEvent *)e { return NO; }
@end
int main(int argc, const char **argv) { @autoreleasepool {
  gKeep = [NSMutableArray array]; gT0 = CFAbsoluteTimeGetCurrent();
  NSDictionary *env = NSProcessInfo.processInfo.environment; gDir = env[@"SPIKE_SCRIPTS"]; gPort = env[@"SPIKE_PORT"];
  NSString *bin = [env[@"SPIKE_FRAMEWORK"] stringByAppendingPathComponent:@"Chromium Framework"];
  if (!dlopen(bin.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL)) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 2; }
  NSArray *a = @[@(argv[0]), [@"--user-data-dir=" stringByAppendingString:env[@"SPIKE_DATA"]], @"--use-mock-keychain", @"--no-first-run", @"--no-default-browser-check", @"--mute-audio", @"--disable-backgrounding-occluded-windows"];
  const char **cargv = calloc(a.count + 1, sizeof(char *)); for (NSUInteger i = 0; i < a.count; i++) cargv[i] = strdup([a[i] UTF8String]);
  return ((int (*)(id, SEL, int, const char **, id))objc_msgSend)(NSClassFromString(@"ArdiaCoreEngine"), @selector(runWithArgc:argv:delegate:), (int)a.count, cargv, [D new]);
}}
