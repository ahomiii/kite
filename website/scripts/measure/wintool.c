// Measurement helper for the website's browser comparison (no root, no Screen Recording needed).
//
//   wintool wait "<app name>" <timeout>
//       Waits until an app with that window-owner name ("Kite", "Safari", "Google Chrome",
//       "Brave Browser") has a normal window of 400 x 300 or more on screen. Prints, tab separated:
//       wall-clock time (epoch seconds), owner pid, x, y, width, height, window id (for
//       `screencapture -l`). Polls every 2 ms.
//   wintool procs <pid>
//       <pid> and every process it is the parent of (Chromium helpers) or responsible for
//       (WebKit's XPC helpers). Tab separated: pid, phys_footprint bytes, cpu ns, name.
//   wintool list <pid>
//       Every window of <pid>, on screen or not: id, layer, x, y, width, height.
//   wintool now
//       Wall-clock time, epoch seconds.
//
// Build: clang -O2 -framework CoreGraphics -framework CoreFoundation wintool.c -o wintool
#include <CoreGraphics/CoreGraphics.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <unistd.h>

extern pid_t responsibility_get_pid_responsible_for_pid(pid_t);

static double now(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1e6;
}

static int number(CFDictionaryRef dict, CFStringRef key, double *out) {
    CFNumberRef value = CFDictionaryGetValue(dict, key);
    return value && CFNumberGetValue(value, kCFNumberDoubleType, out);
}

static int wait_cmd(const char *name, double timeout) {
    double deadline = now() + timeout;
    CFStringRef wanted = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
    while (now() < deadline) {
        CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
        if (list) {
            for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
                CFDictionaryRef window = CFArrayGetValueAtIndex(list, i);
                CFStringRef owner = CFDictionaryGetValue(window, kCGWindowOwnerName);
                if (!owner || CFStringCompare(owner, wanted, 0) != kCFCompareEqualTo) continue;
                double layer = -1, pid = -1;
                if (!number(window, kCGWindowLayer, &layer) || layer != 0) continue;
                CGRect bounds;
                CFDictionaryRef b = CFDictionaryGetValue(window, kCGWindowBounds);
                if (!b || !CGRectMakeWithDictionaryRepresentation(b, &bounds)) continue;
                if (bounds.size.width < 400 || bounds.size.height < 300) continue;
                double id = 0;
                number(window, kCGWindowOwnerPID, &pid);
                number(window, kCGWindowNumber, &id);
                printf("%.6f\t%d\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\n", now(), (int)pid, bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height, id);
                CFRelease(list);
                return 0;
            }
            CFRelease(list);
        }
        usleep(2000);
    }
    return 1;
}

static int procs_cmd(pid_t target) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    int count = proc_listallpids(NULL, 0);
    if (count <= 0) return 1;
    pid_t *pids = calloc((size_t)count + 64, sizeof(pid_t));
    count = proc_listallpids(pids, (int)(((size_t)count + 64) * sizeof(pid_t)));
    for (int i = 0; i < count; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        struct proc_bsdinfo info;
        int ppid = -1;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) == (int)sizeof info) ppid = (int)info.pbi_ppid;
        if (pid != target && ppid != target && responsibility_get_pid_responsible_for_pid(pid) != target) continue;
        char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
        const char *name = path;
        if (proc_pidpath(pid, path, sizeof path) > 0) {
            const char *slash = strrchr(path, '/');
            if (slash) name = slash + 1;
        } else {
            proc_name(pid, path, sizeof path);
        }
        struct rusage_info_v6 ru;
        memset(&ru, 0, sizeof ru);
        if (proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&ru) != 0) continue;
        unsigned long long cpu = (ru.ri_user_time + ru.ri_system_time) * timebase.numer / timebase.denom;
        printf("%d\t%llu\t%llu\t%s\n", pid, (unsigned long long)ru.ri_phys_footprint, cpu, name);
    }
    free(pids);
    return 0;
}

// Every window of <pid>, on screen or not: id, layer, x, y, width, height.
static int list_cmd(pid_t target) {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    if (!list) return 1;
    for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
        CFDictionaryRef window = CFArrayGetValueAtIndex(list, i);
        double pid = -1, layer = -1, id = 0;
        if (!number(window, kCGWindowOwnerPID, &pid) || (pid_t)pid != target) continue;
        number(window, kCGWindowLayer, &layer); number(window, kCGWindowNumber, &id);
        CGRect bounds = CGRectZero;
        CFDictionaryRef b = CFDictionaryGetValue(window, kCGWindowBounds);
        if (b) CGRectMakeWithDictionaryRepresentation(b, &bounds);
        printf("%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\n", id, layer, bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height);
    }
    CFRelease(list);
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 3 && strcmp(argv[1], "list") == 0) return list_cmd((pid_t)atoi(argv[2]));
    if (argc >= 4 && strcmp(argv[1], "wait") == 0) return wait_cmd(argv[2], atof(argv[3]));
    if (argc >= 3 && strcmp(argv[1], "procs") == 0) return procs_cmd((pid_t)atoi(argv[2]));
    if (argc >= 2 && strcmp(argv[1], "now") == 0) { printf("%.6f\n", now()); return 0; }
    fprintf(stderr, "usage: wintool wait <app name> <timeout> | procs <pid> | now\n");
    return 2;
}
