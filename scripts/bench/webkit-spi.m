// Checks, with the ObjC runtime, that the WebKit SPI Kite relies on (or might)
// still exists in the installed WebKit. Private headers are not in the SDK.
// Build + run: scripts/bench-spi.sh
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

static void check(Class c, NSString *sel) {
    Method m = c ? class_getInstanceMethod(c, NSSelectorFromString(sel)) : NULL;
    printf("%-72s %-3s %s\n", [[NSString stringWithFormat:@"-[%@ %@]", c ? NSStringFromClass(c) : @"(missing)", sel] UTF8String],
           m ? "YES" : "no", m ? method_getTypeEncoding(m) : "");
}

static void checkProtocol(NSString *protocolName, NSString *sel) {
    Protocol *p = NSProtocolFromString(protocolName);
    struct objc_method_description d = {0};
    if (p) {
        d = protocol_getMethodDescription(p, NSSelectorFromString(sel), NO, YES);
        if (!d.name) d = protocol_getMethodDescription(p, NSSelectorFromString(sel), YES, YES);
    }
    printf("%-72s %-3s %s\n", [[NSString stringWithFormat:@"<%@> %@", protocolName, sel] UTF8String],
           d.name ? "YES" : "no", d.types ? d.types : "");
}

int main(void) {
    @autoreleasepool {
        printf("== Used by Kite today ==\n");
        check([WKWebView class], @"_isPlayingAudio");
        check([WKWebView class], @"_setPageMuted:");
        check([WKWebView class], @"_mediaMutedState");
        checkProtocol(@"WKUIDelegatePrivate", @"_webView:mouseDidMoveOverElement:withFlags:userInfo:");
        checkProtocol(@"WKNavigationDelegatePrivate", @"_webView:contentRuleListWithIdentifier:performedAction:forURL:");
        check([WKWebView class], @"_preconnectToServer:");          // Web/Preconnect.swift
        check([WKBackForwardList class], @"_clear");                // spare web view (WebEngine, Tab.didCommit)
        check([WKWebView class], @"_clearBackForwardCache");         // TabLifecycle.trimBackForwardCaches
        check([WKWebView class], @"_processWillSuspendForTesting:"); // TabLifecycle.releaseHiddenTabMemory
        check([WKWebView class], @"_processDidResumeForTesting");
        check([WKWebViewConfiguration class], @"_setWaitsForPaintAfterViewDidMoveToWindow:");   // WebEngine: tab switch never waits for the page

        printf("\n== Candidates (performance / lifecycle) ==\n");
        for (NSString *s in @[@"_webProcessIdentifier", @"_killWebContentProcess", @"_close", @"_isClosed",
                              @"_setObservedRenderingProgressEvents:", @"_observedRenderingProgressEvents",
                              @"_isSuspended", @"_networkProcessIdentifier", @"_gpuProcessIdentifier",
                              @"_webProcessIsResponsive", @"_isBeingInspected"])
            check([WKWebView class], s);
        checkProtocol(@"WKNavigationDelegatePrivate", @"_webView:renderingProgressDidChange:");
        for (NSString *s in @[@"_setHiddenPageDOMTimerThrottlingEnabled:", @"_setHiddenPageDOMTimerThrottlingAutoIncreases:",
                              @"_setPageVisibilityBasedProcessSuppressionEnabled:", @"_setShouldTakeNearSuspendedAssertions:",
                              @"_setBackgroundWebContentRunningBoardThrottlingEnabled:", @"_setLowPowerVideoAudioBufferSizeEnabled:",
                              @"_setDeveloperExtrasEnabled:", @"_setMediaSourceEnabled:"])
            check([WKPreferences class], s);
        for (NSString *s in @[@"_setRelatedWebView:", @"_setClientNavigationsRunAtForegroundPriority:",
                              @"_setWaitsForPaintAfterViewDidMoveToWindow:", @"_setDrawsBackground:"])
            check([WKWebViewConfiguration class], s);
        Class pool = NSClassFromString(@"WKProcessPool");
        for (NSString *s in @[@"_warmInitialProcess", @"_prewarmedProcessCount", @"_webProcessCount",
                              @"_webProcessCountIgnoringPrewarmed", @"_setAutomaticProcessWarming:", @"_automaticProcessWarming",
                              @"_configuration"])
            check(pool, s);
        Class ppc = NSClassFromString(@"_WKProcessPoolConfiguration");
        for (NSString *s in @[@"prewarmsProcessesAutomatically", @"setPrewarmsProcessesAutomatically:", @"setMaximumProcessCount:",
                              @"usesWebProcessCache", @"setUsesWebProcessCache:", @"setProcessSwapsOnNavigation:",
                              @"setUsesSingleWebProcess:"])
            check(ppc, s);
        for (NSString *s in @[@"_terminateNetworkProcess", @"_setResourceLoadStatisticsEnabled:"])
            check([WKWebsiteDataStore class], s);

        // Runtime default of the prewarm switch (on the shared pool every web view uses).
        id sharedPool = [[NSClassFromString(@"WKProcessPool") alloc] init];
        SEL cfgSel = NSSelectorFromString(@"_configuration");
        if ([sharedPool respondsToSelector:cfgSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id cfg = [sharedPool performSelector:cfgSel];
#pragma clang diagnostic pop
            if ([cfg respondsToSelector:NSSelectorFromString(@"prewarmsProcessesAutomatically")])
                printf("\nprewarmsProcessesAutomatically (new pool default): %s\n",
                       [[cfg valueForKey:@"prewarmsProcessesAutomatically"] boolValue] ? "YES" : "NO");
            if ([cfg respondsToSelector:NSSelectorFromString(@"usesWebProcessCache")])
                printf("usesWebProcessCache (new pool default): %s\n",
                       [[cfg valueForKey:@"usesWebProcessCache"] boolValue] ? "YES" : "NO");
        }
    }
    return 0;
}
