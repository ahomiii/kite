// Small measurement helper for scripts/bench-*.sh (no root needed).
//
//   benchtool spawn <log> <cmd> [args...]
//       Starts cmd as its own "responsible" process (as Launch Services does
//       for apps), so WebKit's XPC helpers are attributed to it and not to the
//       terminal. stdout/stderr go to <log>. Prints the child pid.
//
//   benchtool procs <pid>
//       Lists <pid> and every process it is responsible for (WebKit's XPC
//       helpers have launchd as parent) or is the parent of (Chromium helpers).
//       Tab separated: pid phys_footprint_bytes cpu_ns pkg_idle_wakeups
//       interrupt_wakeups energy_nj start (epoch seconds, µs precision) name (executable file name)
//
//   benchtool info <pid>
//       One line for a live process: ppid, responsible pid, start (epoch seconds), executable path.
//
//   benchtool owned <pid>
//       The processes the kernel attributes to <pid> right now, one per line: pid, "child"
//       (its parent PID is <pid>) or "responsible" (an XPC service <pid> is responsible for),
//       start, executable path. The harness's cleanup uses this, never process names.
//
//   benchtool winwait <pid> <timeout>
//       Waits until <pid> owns a normal/floating ordered-in window >= 400x300, prints the
//       wall-clock time (epoch seconds, float) and, tab separated, 1 if any part of that
//       window is on a display (0: fully off-screen). Polls every 2 ms. Reads only
//       owner/bounds/layer, which needs no Screen Recording permission.
//
// Build: clang -O2 -framework CoreGraphics -framework CoreFoundation benchtool.c -o benchtool
#include <CoreGraphics/CoreGraphics.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <unistd.h>

extern char **environ;
extern pid_t responsibility_get_pid_responsible_for_pid(pid_t);
extern int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t *attrs, int disclaim);

static double now(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1e6;
}

static int spawn_cmd(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: benchtool spawn <log> <cmd> [args...]\n"); return 2; }
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    responsibility_spawnattrs_setdisclaim(&attr, 1);
    // New process group: the harness can signal the app without hitting itself.
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, 1, argv[2], O_WRONLY | O_CREAT | O_APPEND, 0644);
    posix_spawn_file_actions_adddup2(&actions, 1, 2);
    pid_t pid;
    int rc = posix_spawn(&pid, argv[3], &actions, &attr, &argv[3], environ);
    if (rc != 0) { fprintf(stderr, "spawn failed: %s\n", strerror(rc)); return 1; }
    printf("%d\n", pid);
    return 0;
}

static int procs_cmd(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: benchtool procs <pid>\n"); return 2; }
    pid_t target = (pid_t)atoi(argv[2]);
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
        double started = 0;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) == (int)sizeof info) {
            ppid = (int)info.pbi_ppid;
            started = (double)info.pbi_start_tvsec + (double)info.pbi_start_tvusec / 1e6;
        }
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
        printf("%d\t%llu\t%llu\t%llu\t%llu\t%llu\t%.6f\t%s\n", pid, (unsigned long long)ru.ri_phys_footprint, cpu,
               (unsigned long long)ru.ri_pkg_idle_wkups, (unsigned long long)ru.ri_interrupt_wkups,
               (unsigned long long)ru.ri_energy_nj, started, name);
    }
    free(pids);
    return 0;
}

// ppid, start time and path of a live process; 0 when it doesn't exist (any more).
static int describe(pid_t pid, int *ppid, double *started, char *path, size_t size) {
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) != (int)sizeof info) return 0;
    *ppid = (int)info.pbi_ppid;
    *started = (double)info.pbi_start_tvsec + (double)info.pbi_start_tvusec / 1e6;
    path[0] = 0;
    proc_pidpath(pid, path, (uint32_t)size);
    return 1;
}

static int info_cmd(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: benchtool info <pid>\n"); return 2; }
    pid_t pid = (pid_t)atoi(argv[2]);
    int ppid; double started; char path[PROC_PIDPATHINFO_MAXSIZE];
    if (pid <= 0 || !describe(pid, &ppid, &started, path, sizeof path)) return 1;
    printf("%d\t%d\t%.6f\t%s\n", ppid, (int)responsibility_get_pid_responsible_for_pid(pid), started, path);
    return 0;
}

static int owned_cmd(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: benchtool owned <pid>\n"); return 2; }
    pid_t target = (pid_t)atoi(argv[2]);
    if (target <= 1) return 2;   // never "everything launchd started"
    int count = proc_listallpids(NULL, 0);
    if (count <= 0) return 1;
    pid_t *pids = calloc((size_t)count + 64, sizeof(pid_t));
    count = proc_listallpids(pids, (int)(((size_t)count + 64) * sizeof(pid_t)));
    for (int i = 0; i < count; i++) {
        pid_t pid = pids[i];
        if (pid <= 1 || pid == target) continue;
        int ppid; double started; char path[PROC_PIDPATHINFO_MAXSIZE];
        if (!describe(pid, &ppid, &started, path, sizeof path)) continue;
        const char *relation = ppid == target ? "child"
            : responsibility_get_pid_responsible_for_pid(pid) == target ? "responsible" : NULL;
        if (relation) printf("%d\t%s\t%.6f\t%s\n", pid, relation, started, path);
    }
    free(pids);
    return 0;
}

static int number(CFDictionaryRef dict, CFStringRef key, double *out) {
    CFNumberRef value = CFDictionaryGetValue(dict, key);
    return value && CFNumberGetValue(value, kCFNumberDoubleType, out);
}

static int winwait_cmd(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: benchtool winwait <pid> <timeout>\n"); return 2; }
    double pid = atof(argv[2]);
    double deadline = now() + atof(argv[3]);
    while (now() < deadline) {
        CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
                                                     kCGNullWindowID);
        if (list) {
            for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
                CFDictionaryRef window = CFArrayGetValueAtIndex(list, i);
                double owner = -1, layer = -1;
                if (!number(window, kCGWindowOwnerPID, &owner) || owner != pid) continue;
                if (!number(window, kCGWindowLayer, &layer) || layer < 0 || layer >= 20) continue;  // normal or floating
                CGRect bounds;
                CFDictionaryRef b = CFDictionaryGetValue(window, kCGWindowBounds);
                if (!b || !CGRectMakeWithDictionaryRepresentation(b, &bounds)) continue;
                if (bounds.size.width < 400 || bounds.size.height < 300) continue;
                // Second field: 1 when any part of the window is on a display (the harness
                // refuses to go on then: benchmark windows must be fully off-screen).
                CGDirectDisplayID displays[32];
                uint32_t displayCount = 0, shown = 0;
                CGGetActiveDisplayList(32, displays, &displayCount);
                for (uint32_t d = 0; d < displayCount; d++) {
                    if (CGRectIntersectsRect(CGDisplayBounds(displays[d]), bounds)) shown = 1;
                }
                printf("%.6f\t%u\n", now(), shown);
                CFRelease(list);
                return 0;
            }
            CFRelease(list);
        }
        usleep(2000);
    }
    return 1;
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "spawn") == 0) return spawn_cmd(argc, argv);
    if (argc >= 2 && strcmp(argv[1], "procs") == 0) return procs_cmd(argc, argv);
    if (argc >= 2 && strcmp(argv[1], "info") == 0) return info_cmd(argc, argv);
    if (argc >= 2 && strcmp(argv[1], "owned") == 0) return owned_cmd(argc, argv);
    if (argc >= 2 && strcmp(argv[1], "winwait") == 0) return winwait_cmd(argc, argv);
    fprintf(stderr, "usage: benchtool spawn|procs|info|owned|winwait ...\n");
    return 2;
}
