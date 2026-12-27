//
//  Logger.m
//  iOS6AIChat
//
//  v261025-1 CRASH-LOGGER REWRITE.
//
//  Root causes found in v261024-17..19 crash saga (both are now fixed):
//
//  BUG A (v15..v18): `static NSArray *levelTags` was assigned an
//    AUTORELEASED array inside dispatch_once. After the first runloop
//    drain the static pointed at freed memory; every later log call
//    was a use-after-free lottery → random SIGSEGV, no NSException →
//    NSSetUncaughtExceptionHandler never fired → empty crash logs.
//    (This caused the 75%/90%/90% crashes on history / activate-char /
//    delete-model — every hotspot logged right before dying.)
//
//  BUG B (v261024-19): I added `[fh release]` after
//    +[NSFileHandle fileHandleForWritingAtPath:] — a CONVENIENCE
//    constructor that returns an AUTORELEASED (+0) object. The release
//    was an over-release: every log write deallocated the file handle,
//    then the autorelease pool popped and released the zombie again →
//    every action that logged ANY line crashed ~1ms later on the logger
//    thread. That's why v19 crashes on send / activate / delete-model /
//    history-menu / new-chat / EVERY tap on the character page — all of
//    those log.
//
//  New in this rewrite:
//    1. Normal writes stay async on a serial queue (ordered, off-main),
//       with an explicit [levelTags retain] (BUG A fix) and NO release
//       of convenience-constructor objects (BUG B fix).
//    2. CRASH path writes SYNCHRONOUSLY with C-level open()/write() —
//       dispatch_async would never complete before the process dies
//       (that's why crash info was never recorded!).
//    3. POSIX signal handlers (SIGSEGV/SIGBUS/SIGABRT/SIGILL/SIGFPE)
//       + the NSException uncaught handler both dump into the log via
//       the C-level writer, with backtrace() frames when available.
//       → The user's requirement "闪退报错也记录" (crashes logged too).
//    4. The iOS6LoggerDidWriteNotification is now posted ON THE MAIN
//       QUEUE so LogViewController's live refresh actually works (the
//       old code posted from the logger thread; performSelector:
//       afterDelay: on a GCD thread never fires → page never updated).
//

#import "Logger.h"
#import <stdio.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>
#import <errno.h>
#import <execinfo.h>
#import <signal.h>
#import <stdint.h>
#import <pthread.h>
#import <sys/ucontext.h>
#import <sys/time.h>
#import <time.h>

NSString *const iOS6LoggerDidWriteNotification = @"iOS6LoggerDidWrite";
NSString *const SettingsKeyLoggingEnabled = @"loggingEnabled";

// 1 MB hard cap — past this the file is rotated (renamed to .old, fresh
// file starts). Keeps the log readable on device without eating all
// of the (small, on iOS 6 devices) flash storage.
static const NSUInteger kLogMaxBytes = 1 * 1024 * 1024;

// ---------------------------------------------------------------------------
// C-level crash writer state. Kept in plain C so BOTH the signal handler
// and the exception handler can use it without any ObjC messaging once
// the process is dying.
// ---------------------------------------------------------------------------
static char gCrashLogPath[1024] = {0};   // filled once at Logger init
static char gLogOldPath[1024] = {0};
static volatile sig_atomic_t gInCrashHandler = 0;
static pthread_t gMainThread;            // for crash-time thread labeling

// Serial-queue-only file state (never touched from other threads).
static int gLogFD = -1;
static off_t gLogSize = 0;
static double gLastNotifyTs = 0;

static size_t iOS6LoggerWriteAll(int fd, const void *bytes, size_t len)
{
    const char *p = (const char *)bytes;
    size_t done = 0;
    while (done < len) {
        ssize_t w = write(fd, p + done, len - done);
        if (w < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (w == 0) break;
        done += (size_t)w;
    }
    return done;
}

static NSData *iOS6LoggerReadTail(const char *path, off_t maxBytes)
{
    if (!path || maxBytes <= 0) return nil;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return nil;
    off_t fsize = lseek(fd, 0, SEEK_END);
    if (fsize <= 0) { close(fd); return nil; }
    off_t start = (fsize > maxBytes) ? (fsize - maxBytes) : 0;
    size_t toRead = (size_t)(fsize - start);
    char *buf = (char *)malloc(toRead);
    if (!buf) { close(fd); return nil; }
    size_t got = 0;
    while (got < toRead) {
        ssize_t r = pread(fd, buf + got, toRead - got, start + (off_t)got);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        got += (size_t)r;
    }
    close(fd);
    size_t offset = 0;
    if (start > 0) {
        // Drop the first partial line so decoding always begins on a clean
        // UTF-8 character boundary.
        size_t scanLimit = got < 1024 ? got : 1024;
        for (size_t i = 0; i < scanLimit; i++) {
            if (buf[i] == '\n') { offset = i + 1; break; }
        }
    }
    NSData *out = nil;
    if (got > offset) {
        out = [[[NSData alloc] initWithBytes:buf + offset length:got - offset] autorelease];
    }
    free(buf);
    return out;
}

// Raw C append — the ONLY writer allowed on the crash path.
// O_APPEND keeps concurrent appends from the async queue and the crash
// writer from clobbering each other (each write is atomic-enough for a
// log file on iOS 6; the serial queue's writes are small too).
static void iOS6LoggerWriteRaw(const char *utf8, size_t len)
{
    if (!utf8 || len == 0) return;
    if (gCrashLogPath[0] == '\0') return;
    int fd = open(gCrashLogPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    ssize_t w1 = write(fd, utf8, (size_t)len);
    ssize_t w2 = write(fd, "\n", 1);
    (void)w1; (void)w2;   // best-effort; can't do anything on failure
    close(fd);
}

// ---------------------------------------------------------------------------
// POSIX signal handler — catches the SIGSEGV/SIGABRT-class deaths (the
// ones that NEVER appear in the log because they aren't NSExceptions).
// Writes a header + backtrace frames with C calls only, then re-raises
// with the default disposition so the system crash reporter still runs.
// ---------------------------------------------------------------------------
static const char *iOS6LoggerSignalName(int sig)
{
    switch (sig) {
        case SIGSEGV: return "SIGSEGV (segmentation fault — bad memory access)";
        case SIGBUS:  return "SIGBUS (bus error — misaligned/bad address)";
        case SIGABRT: return "SIGABRT (abort — uncaught exception or assert)";
        case SIGILL:  return "SIGILL (illegal instruction)";
        case SIGFPE:  return "SIGFPE (arithmetic error)";
        default:      return "UNKNOWN SIGNAL";
    }
}

static void iOS6AIChatSignalHandler(int sig, siginfo_t *info, void *context)
{
    if (gInCrashHandler == 0) {
        gInCrashHandler = 1;

        char header[512];
        int n = snprintf(header, sizeof(header),
            "\n=== FATAL SIGNAL %d: %s ===", sig, iOS6LoggerSignalName(sig));
        if (n > 0) iOS6LoggerWriteRaw(header, (size_t)n);

        // v261217-CRASH: 记录出错地址/fault PC。只打 raw frames 无法判断是
        // 野指针访问还是布局重入踩坏对象，这两个地址能直接定位崩溃指令。
        unsigned long faultAddr = info ? (unsigned long)(uintptr_t)info->si_addr : 0;
        unsigned long faultPC = 0;
#if defined(__arm__)
        if (context) {
            const ucontext_t *uc = (const ucontext_t *)context;
            if (uc->uc_mcontext) {
                faultPC = (unsigned long)(uintptr_t)uc->uc_mcontext->__ss.__pc;
            }
        }
#endif
        char addrLine[256];
        int an = snprintf(addrLine, sizeof(addrLine),
            "faultAddr=0x%lx  pc=0x%lx  thread=%s",
            faultAddr, faultPC,
            (pthread_equal(pthread_self(), gMainThread) != 0) ? "main" : "bg");
        if (an > 0) iOS6LoggerWriteRaw(addrLine, (size_t)an);

        // Best-effort backtrace. backtrace_symbols_fd writes straight to
        // the fd without the malloc that backtrace_symbols would do.
        if (gCrashLogPath[0] != '\0') {
            void *frames[24];
            int nFrames = backtrace(frames, 24);
            if (nFrames > 0) {
                int fd = open(gCrashLogPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
                if (fd >= 0) {
                    const char *bt = "callStack (raw frames):\n";
                    write(fd, bt, strlen(bt));
                    backtrace_symbols_fd(frames, nFrames, fd);
                    const char *end = "\n==========================\n";
                    write(fd, end, strlen(end));
                    close(fd);
                }
            } else {
                const char *nobt = "(no backtrace available)\n==========================\n";
                iOS6LoggerWriteRaw(nobt, strlen(nobt));
            }
        }
    }
    // Restore default handling and re-raise so the crash is delivered
    // exactly as it would have been without us.
    signal(sig, SIG_DFL);
    raise(sig);
}

// ---------------------------------------------------------------------------
// NSException uncaught handler — ObjC exceptions land here. Format the
// message FIRST (while the runtime is still healthy), then write via the
// C-level writer SYNCHRONOUSLY. The old async dispatch meant the process
// died before the write ever ran — which is why the user never saw
// exception info in the log either.
// ---------------------------------------------------------------------------
static void iOS6AIChatUncaughtExceptionHandler(NSException *exception)
{
    if (gInCrashHandler != 0) return;   // already dying — don't recurse
    gInCrashHandler = 1;

    NSString *name = [exception.name isKindOfClass:[NSString class]] ? exception.name : nil;
    if (name.length == 0) name = @"(no name)";
    NSString *reason = [exception.reason isKindOfClass:[NSString class]] ? exception.reason : nil;
    if (reason.length == 0) reason = @"(no reason)";

    // v261125-7 (bug4 fix): 先把最关键的 name/reason 用 C writer 同步落盘，
    // 再做 callStackSymbols 符号化。原代码把两者拼成一个字符串一次性写——
    // 若崩溃源于堆损坏，callStackSymbols 的 dyld 符号化会 malloc/加锁而挂起，
    // 导致整条日志（连 name/reason）都写不出去，进程卡在 handler 里被看门狗
    // 杀死 → 用户看到"黑屏一段时间后闪退，日志里啥都没有"。
    // 先写核心信息保证 bug4「崩溃报错能记录」，再尽力补堆栈。
    NSString *head = [NSString stringWithFormat:
        @"\n=== UNCAUGHT EXCEPTION ===\nname: %@\nreason: %@", name, reason];
    const char *headUtf8 = [head UTF8String];
    if (headUtf8) iOS6LoggerWriteRaw(headUtf8, strlen(headUtf8));

    // Avoid callStackSymbols (malloc/dyld lock on a possibly corrupted heap).
    // Write frames straight to fd via backtrace_symbols_fd like the signal path.
    if (gCrashLogPath[0] != '\0') {
        void *frames[32];
        int nf = backtrace(frames, 32);
        if (nf > 0) {
            int fd = open(gCrashLogPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
            if (fd >= 0) {
                const char *btHdr = "\ncallStack (raw):\n";
                ssize_t w = write(fd, btHdr, sizeof(btHdr) - 1);
                (void)w;
                backtrace_symbols_fd(frames, nf, fd);
                const char *btEnd = "\n==========================\n";
                w = write(fd, btEnd, sizeof(btEnd) - 1);
                (void)w;
                close(fd);
            }
        }
    }

    // Leave the flag set — the runtime will call abort() right after
    // this handler returns; the SIGABRT handler will see the flag and
    // skip double-logging, then re-raise.
}

@interface Logger ()
// `queue` MUST be `assign`, NOT `retain`. On iOS 6 dispatch_queue_t is
// NOT an NSObject; a synthesised (retain) accessor would objc_msgSend a
// struct pointer. `assign` keeps it a plain pointer copy.
@property (nonatomic, assign) dispatch_queue_t queue;
@property (nonatomic, retain) NSString *logPath;
@end

@implementation Logger

@synthesize queue=_queue, logPath=_logPath;

+ (Logger *)sharedLogger
{
    static Logger *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[Logger alloc] init];
    });
    return instance;
}

- (id)init
{
    if (self = [super init]) {
        // Serial queue — guarantees ordered writes from multiple threads.
        // dispatch_queue_create returns a queue we own (+1); we store it
        // directly in the ivar and dispatch_release it in dealloc.
        _queue = dispatch_queue_create("awa.qwq672.iosonlineai.logger", NULL);
        dispatch_set_target_queue(_queue, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0));
        gMainThread = pthread_self();   // Logger init runs on main thread (AppDelegate)

        NSArray *dirs = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *docs = [dirs count] > 0 ? [dirs objectAtIndex:0] : NSTemporaryDirectory();
        _logPath = [[docs stringByAppendingPathComponent:@"iOS6AIChat.log"] retain];

        // Cache the path as C string for the signal-handler writer.
        const char *cpath = [_logPath UTF8String];
        if (cpath && strlen(cpath) < sizeof(gCrashLogPath)) {
            strlcpy(gCrashLogPath, cpath, sizeof(gCrashLogPath));
            snprintf(gLogOldPath, sizeof(gLogOldPath), "%s.old", gCrashLogPath);
        }

        // Crash hooks. NSExceptions → handler above; hard signals →
        // handler above. Together these cover both crash classes the
        // user has been hitting (memory faults AND ObjC exceptions).
        NSSetUncaughtExceptionHandler(iOS6AIChatUncaughtExceptionHandler);
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_sigaction = iOS6AIChatSignalHandler;
        sigemptyset(&sa.sa_mask);
        // v261217-CRASH: SA_SIGINFO 拿 siginfo(出错地址) + ucontext(fault PC)
        sa.sa_flags = SA_SIGINFO | SA_RESETHAND;   // auto-reset so re-raise works
        sigaction(SIGSEGV, &sa, NULL);
        sigaction(SIGBUS,  &sa, NULL);
        sigaction(SIGABRT, &sa, NULL);
        sigaction(SIGILL,  &sa, NULL);
        sigaction(SIGFPE,  &sa, NULL);
    }
    return self;
}

- (BOOL)isEnabled
{
    // Default ON unless explicitly disabled.
    NSNumber *v = [[NSUserDefaults standardUserDefaults] objectForKey:SettingsKeyLoggingEnabled];
    if (!v) return YES;
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES;
}

- (void)setEnabled:(BOOL)enabled
{
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:SettingsKeyLoggingEnabled];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

- (void)debug:(NSString *)msg { [self logWithLevel:kLogLevelDebug message:msg]; }
- (void)info:(NSString *)msg  { [self logWithLevel:kLogLevelInfo message:msg]; }
- (void)warn:(NSString *)msg  { [self logWithLevel:kLogLevelWarn message:msg]; }
- (void)error:(NSString *)msg { [self logWithLevel:kLogLevelError message:msg]; }

- (void)logWithLevel:(LogLevel)level message:(NSString *)msg
{
    if (![self isEnabled]) return;
    if (!msg || ![msg isKindOfClass:[NSString class]] || msg.length == 0) return;
    if (!_queue || gCrashLogPath[0] == '\0') return;

    // Under MRC, Block_copy retains ordinary ObjC captures automatically and
    // Block_dispose releases them once. Capture `msg` directly; do NO manual
    // retain/release on it inside or outside the block. All timestamp and
    // formatting work happens on the low-priority serial queue, never on the
    // caller (usually main) thread.
    dispatch_async(_queue, ^{
        @autoreleasepool {
            char levelCh = 'I';
            if (level == kLogLevelDebug) levelCh = 'D';
            else if (level == kLogLevelInfo) levelCh = 'I';
            else if (level == kLogLevelWarn) levelCh = 'W';
            else if (level == kLogLevelError) levelCh = 'E';

            struct timeval tv;
            gettimeofday(&tv, NULL);
            time_t secs = (time_t)tv.tv_sec;
            struct tm tmv;
            memset(&tmv, 0, sizeof(tmv));
            localtime_r(&secs, &tmv);
            char tsBuf[32];
            strftime(tsBuf, sizeof(tsBuf), "%Y-%m-%d %H:%M:%S", &tmv);
            char prefix[64];
            int pn = snprintf(prefix, sizeof(prefix), "%s.%03d [%c] ",
                              tsBuf, (int)(tv.tv_usec / 1000), levelCh);
            if (pn < 0) return;
            if (pn >= (int)sizeof(prefix)) pn = (int)sizeof(prefix) - 1;

            NSData *msgData = [msg dataUsingEncoding:NSUTF8StringEncoding];
            if (!msgData) return;
            NSUInteger msgLen = [msgData length];

            if (gLogFD < 0) {
                gLogFD = open(gCrashLogPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
                gLogSize = 0;
                if (gLogFD >= 0) {
                    off_t endOff = lseek(gLogFD, 0, SEEK_END);
                    if (endOff > 0) gLogSize = endOff;
                }
            }
            if (gLogFD >= 0) {
                size_t written = iOS6LoggerWriteAll(gLogFD, prefix, (size_t)pn);
                written += iOS6LoggerWriteAll(gLogFD, [msgData bytes], msgLen);
                written += iOS6LoggerWriteAll(gLogFD, "\n", 1);
                gLogSize += (off_t)written;

                if (gLogSize > (off_t)kLogMaxBytes) {
                    close(gLogFD);
                    gLogFD = -1;
                    gLogSize = 0;
                    if (gLogOldPath[0] != '\0') {
                        rename(gCrashLogPath, gLogOldPath);
                    }
                }
            }

            // Throttle main-queue notifications: at most one every 0.5s during
            // log bursts instead of flooding the main runloop per log line.
            double now = (double)tv.tv_sec + (double)tv.tv_usec * 0.000001;
            if (now - gLastNotifyTs >= 0.5 || gLastNotifyTs == 0) {
                gLastNotifyTs = now;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter]
                        postNotificationName:iOS6LoggerDidWriteNotification object:nil];
                });
            }
        }
    });
}

- (NSString *)readAllLog
{
    // Read only the tail (~32KB max) instead of loading 2MB of text into memory
    // and decoding it on the main thread.
    if (gCrashLogPath[0] == '\0') return @"(no log yet)";
    NSData *cur = iOS6LoggerReadTail(gCrashLogPath, 24 * 1024);
    NSData *old = nil;
    if ([cur length] < 8 * 1024 && gLogOldPath[0] != '\0') {
        old = iOS6LoggerReadTail(gLogOldPath, 8 * 1024);
    }
    NSMutableData *combined = [NSMutableData data];
    if (old) {
        [combined appendData:old];
        if (cur) {
            const char *sep = "\n---- (rotated) ----\n";
            [combined appendBytes:sep length:sizeof(sep) - 1];
            [combined appendData:cur];
        }
    } else if (cur) {
        [combined appendData:cur];
    }
    NSString *text = combined.length > 0
        ? [[[NSString alloc] initWithData:combined encoding:NSUTF8StringEncoding] autorelease]
        : nil;
    return text ?: @"(no log yet)";
}

- (BOOL)clearLog
{
    if (!_queue) return NO;
    __block BOOL ok = NO;
    dispatch_sync(_queue, ^{
        if (gLogFD >= 0) {
            close(gLogFD);
            gLogFD = -1;
        }
        gLogSize = 0;
        if (gCrashLogPath[0] != '\0') unlink(gCrashLogPath);
        if (gLogOldPath[0] != '\0') unlink(gLogOldPath);
        ok = YES;
    });
    return ok;
}

- (NSString *)logFilePath { return _logPath; }

- (void)dealloc
{
    if (_queue) {
        dispatch_sync(_queue, ^{
            if (gLogFD >= 0) { close(gLogFD); gLogFD = -1; }
        });
        dispatch_sync(_queue, ^{});
        #if !__has_feature(objc_arc)
        dispatch_release(_queue);
        #endif
    }
    [_logPath release];
    [super dealloc];
}

@end
