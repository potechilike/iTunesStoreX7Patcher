#import "ASFXFileLog.h"

#import <fcntl.h>
#import <stdarg.h>
#import <string.h>
#import <sys/stat.h>
#import <time.h>
#import <unistd.h>

// v0.3.0: write to every candidate path that succeeds. v0.2.0's single
// /var/mobile path never produced a file on the test device (unknown:
// sandbox write denial vs. no injection), so fall back to world-writable
// temp dirs as well. Whichever file appears is itself diagnostic.
// v0.5.0: v0.4.0 (XML filter) still produced no file at any fixed path.
// Binary inspection found no load blocker (libs/symbols/signing all
// iOS 7-safe, same toolchain as working SpotipadSpoof), so the leading
// hypothesis is now sandbox write denial in MobileStore/itunesstored:
// system-app sandboxes typically deny /var/mobile root and /tmp, but
// allow the app container. Add container-relative paths (Documents and
// NSTemporaryDirectory) plus /var/mobile/Library and /var/mobile/Media.
static const char *ASFXLogPaths[] = {
    "/var/mobile/iTunesStoreFix7.log",
    "/tmp/iTunesStoreFix7.log",
    "/var/tmp/iTunesStoreFix7.log",
    "/var/mobile/Library/iTunesStoreFix7.log",
    "/var/mobile/Media/iTunesStoreFix7.log",
};

static NSArray *ASFXDynamicLogPaths(void) {
    NSMutableArray *paths = [NSMutableArray array];
    NSString *home = NSHomeDirectory();
    if (home.length > 0) {
        [paths addObject:[home stringByAppendingPathComponent:
            @"Documents/iTunesStoreFix7.log"]];
        [paths addObject:[home stringByAppendingPathComponent:
            @"Library/iTunesStoreFix7.log"]];
        [paths addObject:[home stringByAppendingPathComponent:
            @"iTunesStoreFix7.log"]];
    }
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length > 0) {
        [paths addObject:[tmp stringByAppendingPathComponent:
            @"iTunesStoreFix7.log"]];
    }
    return paths;
}

void ASFXFileLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format
                                               arguments:args];
    va_end(args);

    NSLog(@"%@", message);

    // Timestamp prefix, local time: "2026-12-18 13:07:45 [pid] message"
    char stamp[32];
    time_t now = time(NULL);
    struct tm tmv;
    if (localtime_r(&now, &tmv) != NULL) {
        strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", &tmv);
    } else {
        stamp[0] = '\0';
    }

    NSString *line = [NSString stringWithFormat:@"%s [%d] %@\n",
                      stamp, (int)getpid(), message];
    const char *utf8 = [line UTF8String];
    if (utf8 == NULL)
        return;

    // Open per line with O_APPEND: no shared state, safe across threads
    // and processes, and the file appears even if we are the first writer.
    // Try every candidate path; failures are silent.
    size_t length = strlen(utf8);
    NSMutableArray *allPaths = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(ASFXLogPaths) / sizeof(ASFXLogPaths[0]); i++) {
        [allPaths addObject:[NSString stringWithUTF8String:ASFXLogPaths[i]]];
    }
    [allPaths addObjectsFromArray:ASFXDynamicLogPaths()];
    // v0.22.0: dedupe — on device home=/var/mobile, so the dynamic
    // ~/iTunesStoreFix7.log is the same file as the fixed
    // /var/mobile/iTunesStoreFix7.log and every line was written twice.
    NSMutableArray *uniquePaths = [NSMutableArray array];
    for (NSString *path in allPaths) {
        NSString *standardized = [path stringByStandardizingPath];
        if (![uniquePaths containsObject:standardized])
            [uniquePaths addObject:standardized];
    }
    for (NSString *path in uniquePaths) {
        int fd = open([path fileSystemRepresentation],
                      O_WRONLY | O_CREAT | O_APPEND, 0666);
        if (fd < 0)
            continue;
        // In case the file already existed with tighter permissions
        // (created by the other process / an older build), loosen it so
        // both MobileStore and itunesstored can always append.
        fchmod(fd, 0666);
        size_t remaining = length;
        const char *p = utf8;
        while (remaining > 0) {
            ssize_t written = write(fd, p, remaining);
            if (written <= 0)
                break;
            p += written;
            remaining -= (size_t)written;
        }
        close(fd);
    }
}
