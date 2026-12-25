//
//  MbedTLSHTTPClient.m
//  iOS6AIChat
//
//  v261223-1: unified exchange core for async SSE and sync tool/image/HTML IO.
//  - http:// (plain TCP) and https:// (mbedTLS) supported
//  - 301/302/303/307/308 redirects followed internally (up to 5 hops)
//  - IPv6 literals, non-default ports in Host header, fragment stripping,
//    non-ASCII / space percent-encoding in request path
//  - no duplicate Host / Content-Length / Accept-Encoding / Connection headers
//  - chunked decoding + Content-Length early completion + 1xx interim skip
//  - gzip decompression for sync responses (zlib)
//

#import "MbedTLSHTTPClient.h"

@interface MbedTLSHTTPClient ()
@property (nonatomic, retain) NSThread *networkThread;
@property (nonatomic, assign) volatile BOOL cancelled;
@property (nonatomic, assign) volatile int socketFd;
@property (nonatomic, retain) NSURL *requestURL;
@property (nonatomic, copy) NSString *requestMethod;
@property (nonatomic, retain) NSDictionary *requestHeaders;
@property (nonatomic, retain) NSData *requestBody;
+ (NSError *)_makeError:(NSString *)desc;
@end

#include <mbedtls/ssl.h>
#include <mbedtls/net_sockets.h>
#include <mbedtls/entropy.h>
#include <mbedtls/ctr_drbg.h>
#include <mbedtls/error.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <sys/time.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <fcntl.h>
#include <errno.h>
#include <unistd.h>
#include <string.h>
#include <math.h>
#include <zlib.h>

#define AI_BIO_ERR_CANCEL  (-0x7001)
#define AI_BIO_ERR_TIMEOUT (-0x7002)

typedef int (*AIHTTPSendFn)(void *ctx, const unsigned char *buf, size_t len);
typedef int (*AIHTTPRecvTimeoutFn)(void *ctx, unsigned char *buf, size_t len, uint32_t timeout);

static int ai_ssl_send_wrap(void *ctx, const unsigned char *buf, size_t len)
{
    return mbedtls_ssl_write((mbedtls_ssl_context *)ctx, buf, len);
}

static int ai_ssl_recv_wrap(void *ctx, unsigned char *buf, size_t len, uint32_t timeoutMs)
{
    (void)timeoutMs;
    return mbedtls_ssl_read((mbedtls_ssl_context *)ctx, buf, len);
}

static NSData *ai_inflate_data(NSData *data, BOOL gzip, NSUInteger limitBytes)
{
    if (!data || [data length] == 0) return data;
    NSUInteger cap = limitBytes > 0 ? limitBytes : (8 * 1024 * 1024);
    z_stream strm;
    memset(&strm, 0, sizeof(strm));
    if (inflateInit2(&strm, gzip ? (15 + 16) : (15 + 32)) != Z_OK) return nil;
    NSMutableData *out = [NSMutableData data];
    strm.next_in = (Bytef *)[data bytes];
    strm.avail_in = (uInt)[data length];
    unsigned char outBuf[32768];
    int ret = Z_OK;
    while (ret == Z_OK) {
        strm.next_out = outBuf;
        strm.avail_out = sizeof(outBuf);
        ret = inflate(&strm, Z_NO_FLUSH);
        NSUInteger produced = sizeof(outBuf) - strm.avail_out;
        if (produced > 0) {
            if ([out length] + produced > cap) {
                inflateEnd(&strm);
                return nil;
            }
            [out appendBytes:outBuf length:produced];
        }
        if (ret == Z_STREAM_END) break;
        if (ret != Z_OK) break;
    }
    inflateEnd(&strm);
    if (ret != Z_STREAM_END) return nil;
    return out;
}

typedef struct {
    int fd;
    MbedTLSHTTPClient *owner;
    NSTimeInterval idleTimeout;
    NSTimeInterval hardDeadline;
    NSTimeInterval lastProgress;
} AIBioCtx;

static int ai_bio_wait_fd(AIBioCtx *ctx, BOOL wantWrite)
{
    if (!ctx || ctx->fd < 0) return MBEDTLS_ERR_NET_INVALID_CONTEXT;
    while (1) {
        if (ctx->owner && ctx->owner.cancelled) return AI_BIO_ERR_CANCEL;
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        NSTimeInterval remain = 0.25;
        if (ctx->hardDeadline > 0) {
            NSTimeInterval r = ctx->hardDeadline - now;
            if (r <= 0) return AI_BIO_ERR_TIMEOUT;
            if (r < remain) remain = r;
        }
        if (ctx->idleTimeout > 0) {
            NSTimeInterval r = ctx->idleTimeout - (now - ctx->lastProgress);
            if (r <= 0) return AI_BIO_ERR_TIMEOUT;
            if (r < remain) remain = r;
        }
        if (remain < 0.005) remain = 0.005;

        fd_set rfds, wfds;
        FD_ZERO(&rfds);
        FD_ZERO(&wfds);
        FD_SET(ctx->fd, wantWrite ? &wfds : &rfds);
        struct timeval tv;
        tv.tv_sec = (time_t)remain;
        tv.tv_usec = (suseconds_t)((remain - (NSTimeInterval)tv.tv_sec) * 1000000.0);
        int sr = select(ctx->fd + 1, wantWrite ? NULL : &rfds, wantWrite ? &wfds : NULL, NULL, &tv);
        if (sr > 0) return 0;
        if (sr < 0 && errno != EINTR && errno != EAGAIN) {
            if (ctx->owner && ctx->owner.cancelled) return AI_BIO_ERR_CANCEL;
            return MBEDTLS_ERR_NET_POLL_FAILED;
        }
    }
}

static int ai_bio_send(void *vctx, const unsigned char *buf, size_t len)
{
    AIBioCtx *ctx = (AIBioCtx *)vctx;
    while (1) {
        int w = ai_bio_wait_fd(ctx, YES);
        if (w != 0) return w;
        size_t chunk = len > 16384 ? 16384 : len;
#ifdef MSG_NOSIGNAL
        int flags = MSG_NOSIGNAL;
#else
        int flags = 0;
#endif
        ssize_t n = send(ctx->fd, buf, chunk, flags);
        if (n > 0) {
            ctx->lastProgress = [NSDate timeIntervalSinceReferenceDate];
            return (int)n;
        }
        if (n == 0) return MBEDTLS_ERR_NET_SEND_FAILED;
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
        if (ctx->owner && ctx->owner.cancelled) return AI_BIO_ERR_CANCEL;
        if (errno == EPIPE || errno == ECONNRESET) return MBEDTLS_ERR_NET_CONN_RESET;
        return MBEDTLS_ERR_NET_SEND_FAILED;
    }
}

static int ai_bio_recv_timeout(void *vctx, unsigned char *buf, size_t len, uint32_t timeoutMs)
{
    (void)timeoutMs;
    AIBioCtx *ctx = (AIBioCtx *)vctx;
    while (1) {
        int w = ai_bio_wait_fd(ctx, NO);
        if (w != 0) return w;
        ssize_t n = recv(ctx->fd, buf, len, 0);
        if (n > 0) {
            ctx->lastProgress = [NSDate timeIntervalSinceReferenceDate];
            return (int)n;
        }
        if (n == 0) return 0;
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
        if (ctx->owner && ctx->owner.cancelled) return AI_BIO_ERR_CANCEL;
        return MBEDTLS_ERR_NET_CONN_RESET;
    }
}

static int ai_bio_recv_3(void *vctx, unsigned char *buf, size_t len)
{
    return ai_bio_recv_timeout(vctx, buf, len, 0);
}

static int ai_plain_recv_wrap(void *ctx, unsigned char *buf, size_t len, uint32_t timeoutMs)
{
    return ai_bio_recv_timeout(ctx, buf, len, timeoutMs);
}

static int ai_set_nonblock(int fd)
{
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0) return -1;
    return fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

static int ai_connect_nonblocking(const char *host, int port, NSTimeInterval budget,
                                  MbedTLSHTTPClient *owner, int *outFd, NSError **errOut)
{
    *outFd = -1;
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%d", port);

    struct addrinfo *res = NULL;
    int gai = getaddrinfo(host, portStr, &hints, &res);
    if (gai != 0 || !res) {
        if (errOut) *errOut = [MbedTLSHTTPClient _makeError:[NSString stringWithFormat:@"DNS resolve failed (%d) for %@", gai, [NSString stringWithUTF8String:host] ?: @""]];
        if (res) freeaddrinfo(res);
        return AI_BIO_ERR_TIMEOUT;
    }

    NSTimeInterval start = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval hardEnd = start + budget;
    int lastErr = 0;

    for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
        if (owner && owner.cancelled) { lastErr = AI_BIO_ERR_CANCEL; break; }
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (now >= hardEnd) { lastErr = AI_BIO_ERR_TIMEOUT; break; }

        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) { lastErr = MBEDTLS_ERR_NET_SOCKET_FAILED; continue; }
#ifdef SO_NOSIGPIPE
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        if (ai_set_nonblock(fd) != 0) {
            close(fd);
            continue;
        }

        int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc == 0) {
            *outFd = fd;
            break;
        }
        if (errno != EINPROGRESS && errno != EWOULDBLOCK) {
            lastErr = errno;
            close(fd);
            continue;
        }

        NSTimeInterval addrEnd = now + MIN(10.0, hardEnd - now);
        BOOL connected = NO;
        while (1) {
            if (owner && owner.cancelled) { lastErr = AI_BIO_ERR_CANCEL; break; }
            NSTimeInterval t = [NSDate timeIntervalSinceReferenceDate];
            if (t >= addrEnd || t >= hardEnd) { lastErr = AI_BIO_ERR_TIMEOUT; break; }
            NSTimeInterval slice = MIN(0.25, MIN(addrEnd, hardEnd) - t);
            if (slice < 0.005) slice = 0.005;
            fd_set wfds;
            FD_ZERO(&wfds);
            FD_SET(fd, &wfds);
            struct timeval tv;
            tv.tv_sec = (time_t)slice;
            tv.tv_usec = (suseconds_t)((slice - (NSTimeInterval)tv.tv_sec) * 1000000.0);
            int sr = select(fd + 1, NULL, &wfds, NULL, &tv);
            if (sr < 0) {
                if (errno == EINTR) continue;
                lastErr = errno;
                break;
            }
            if (sr == 0) continue;
            int soerr = 0;
            socklen_t slen = sizeof(soerr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &slen) != 0) {
                lastErr = errno;
                break;
            }
            if (soerr == 0) connected = YES;
            else lastErr = soerr;
            break;
        }
        if (connected) {
            *outFd = fd;
            break;
        }
        close(fd);
        if (lastErr == AI_BIO_ERR_CANCEL || (owner && owner.cancelled)) {
            lastErr = AI_BIO_ERR_CANCEL;
            break;
        }
    }

    freeaddrinfo(res);
    if (*outFd >= 0) return 0;
    if (owner && owner.cancelled) lastErr = AI_BIO_ERR_CANCEL;
    if (errOut) {
        NSString *msg = (lastErr == AI_BIO_ERR_CANCEL) ? @"connect cancelled" :
                        ([NSString stringWithFormat:@"connect failed/timed out (host=%s err=%d)", host, lastErr]);
        *errOut = [MbedTLSHTTPClient _makeError:msg];
    }
    return lastErr != 0 ? lastErr : -1;
}

static NSString *ai_percent_encode_path(NSString *path)
{
    if (!path) return @"/";
    NSData *utf8 = [path dataUsingEncoding:NSUTF8StringEncoding];
    const unsigned char *bytes = (const unsigned char *)[utf8 bytes];
    NSUInteger len = [utf8 length];
    NSMutableString *out = [NSMutableString stringWithCapacity:len + 16];
    const char *hex = "0123456789ABCDEF";
    const char *allowed = "-._~:/?[]@!$&'()*+,;=";
    for (NSUInteger i = 0; i < len; i++) {
        unsigned char c = bytes[i];
        BOOL keep = NO;
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
            keep = YES;
        } else if (c < 128 && strchr(allowed, c) != NULL) {
            keep = YES;
        } else if (c == '%' && i + 2 < len) {
            unsigned char h1 = bytes[i + 1], h2 = bytes[i + 2];
            BOOL hex1 = (h1 >= '0' && h1 <= '9') || (h1 >= 'a' && h1 <= 'f') || (h1 >= 'A' && h1 <= 'F');
            BOOL hex2 = (h2 >= '0' && h2 <= '9') || (h2 >= 'a' && h2 <= 'f') || (h2 >= 'A' && h2 <= 'F');
            keep = hex1 && hex2;
        }
        if (keep) [out appendFormat:@"%c", (char)c];
        else [out appendFormat:@"%%%c%c", hex[(c >> 4) & 0xF], hex[c & 0xF]];
    }
    return out;
}

#pragma mark - AIBodyDecoder

@interface AIBodyDecoder : NSObject {
@public
    BOOL _isChunked;
    BOOL _noBody;
    BOOL _done;
    long long _expectedLen;
    long long _received;
    NSInteger _state; // 0=size line, 1=chunk data, 2=chunk CRLF, 3=done
    long long _chunkRemaining;
    NSMutableData *_buf;
}
- (id)initWithHeaders:(NSDictionary *)headers status:(NSInteger)status;
- (BOOL)feedData:(NSData *)input output:(NSData **)output error:(NSError **)error;
- (BOOL)isComplete;
@end

@implementation AIBodyDecoder

- (id)initWithHeaders:(NSDictionary *)headers status:(NSInteger)status
{
    self = [super init];
    if (self) {
        NSString *te = [headers objectForKey:@"transfer-encoding"];
        _isChunked = [te rangeOfString:@"chunked" options:NSCaseInsensitiveSearch].location != NSNotFound;
        _noBody = (status == 204 || status == 304);
        _expectedLen = -1;
        if (!_isChunked) {
            NSString *cl = [headers objectForKey:@"content-length"];
            if (cl) {
                long long v = [cl longLongValue];
                if (v >= 0 && v <= 1024LL * 1024 * 1024) _expectedLen = v;
            }
        }
        _state = 0;
        _chunkRemaining = -1;
        _received = 0;
        _done = (_noBody || (!_isChunked && _expectedLen == 0));
        _buf = [[NSMutableData alloc] init];
    }
    return self;
}

- (BOOL)isComplete
{
    if (_done || _noBody) return YES;
    if (_isChunked) return NO;
    if (_expectedLen >= 0) return _received >= _expectedLen;
    return NO;
}

- (BOOL)feedData:(NSData *)input output:(NSData **)output error:(NSError **)error
{
    if (output) *output = nil;
    if (_noBody || _done || [input length] == 0) return YES;

    if (!_isChunked) {
        NSData *emit = input;
        if (_expectedLen >= 0 && _received + (long long)[input length] > _expectedLen) {
            NSUInteger keepN = (NSUInteger)(_expectedLen - _received);
            if (keepN > 0) emit = [input subdataWithRange:NSMakeRange(0, keepN)];
            else emit = nil;
        }
        if (emit && [emit length] > 0) {
            _received += (long long)[emit length];
            if (output) *output = emit;
        }
        if (_expectedLen >= 0 && _received >= _expectedLen) _done = YES;
        return YES;
    }

    [_buf appendData:input];
    const char *p = (const char *)[_buf bytes];
    NSUInteger len = [_buf length];
    NSUInteger consumed = 0;
    NSMutableData *decoded = [NSMutableData data];

    while (consumed < len && !_done) {
        if (_state == 0) {
            NSUInteger lineEnd = consumed;
            BOOL found = NO;
            while (lineEnd < len) {
                if (p[lineEnd] == '\n') { found = YES; break; }
                lineEnd++;
            }
            if (!found) {
                if (len - consumed > 8192) {
                    if (error) *error = [NSError errorWithDomain:@"MbedTLSHTTP" code:-10 userInfo:@{NSLocalizedDescriptionKey: @"chunk size line too long"}];
                    return NO;
                }
                break;
            }
            NSString *line = [[[NSString alloc] initWithBytes:p + consumed length:lineEnd - consumed encoding:NSUTF8StringEncoding] autorelease];
            NSRange semi = [line rangeOfString:@";"];
            NSString *hex = semi.location != NSNotFound ? [line substringToIndex:semi.location] : line;
            hex = [hex stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            unsigned long long csz = 0;
            NSScanner *scan = [NSScanner scannerWithString:hex];
            BOOL okScan = [hex length] > 0 && [scan scanHexLongLong:&csz] && [scan isAtEnd];
            consumed = lineEnd + 1;
            if (!okScan) {
                if (error) *error = [NSError errorWithDomain:@"MbedTLSHTTP" code:-11 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"bad chunk size: %@", hex]}];
                return NO;
            }
            if (csz == 0) {
                _done = YES;
                _state = 3;
                break;
            }
            if (csz > 64ULL * 1024 * 1024) {
                if (error) *error = [NSError errorWithDomain:@"MbedTLSHTTP" code:-12 userInfo:@{NSLocalizedDescriptionKey: @"chunk too large"}];
                return NO;
            }
            _chunkRemaining = (long long)csz;
            _state = 1;
        } else if (_state == 1) {
            NSUInteger avail = len - consumed;
            NSUInteger take = avail < (NSUInteger)_chunkRemaining ? avail : (NSUInteger)_chunkRemaining;
            [decoded appendBytes:p + consumed length:take];
            consumed += take;
            _chunkRemaining -= (long long)take;
            if (_chunkRemaining == 0) _state = 2;
        } else if (_state == 2) {
            unsigned char c0 = (unsigned char)p[consumed];
            if (c0 == '\n') {
                consumed += 1;
                _state = 0;
            } else if (c0 == '\r') {
                if (consumed + 1 >= len) break;
                consumed += 2;
                _state = 0;
            } else {
                consumed += 1;
                _state = 0;
            }
        } else {
            _done = YES;
            break;
        }
    }

    if (consumed > 0) {
        [_buf replaceBytesInRange:NSMakeRange(0, consumed) withBytes:NULL length:0];
    }
    if ([decoded length] > 0) {
        _received += (long long)[decoded length];
        if (output) *output = decoded;
    }
    return YES;
}

- (void)dealloc
{
    [_buf release];
    [super dealloc];
}

@end

#pragma mark - MbedTLSHTTPClient

@implementation MbedTLSHTTPClient

- (id)init
{
    self = [super init];
    if (self) {
        _timeoutInterval = 300.0;
        _socketFd = 0;
    }
    return self;
}

- (void)startRequest:(NSURL *)url method:(NSString *)method headers:(NSDictionary *)headers body:(NSData *)body
{
    self.requestURL = url;
    self.requestMethod = method;
    self.requestHeaders = headers;
    self.requestBody = body;
    self.cancelled = NO;
    if (_pendingOut) { [_pendingOut release]; _pendingOut = nil; }
    _pendingOut = [[NSMutableData alloc] init];
    _flushScheduled = NO;

    self.networkThread = [[[NSThread alloc] initWithTarget:self
                                                  selector:@selector(_runRequest)
                                                    object:nil] autorelease];
    [self.networkThread start];
}

- (void)cancel
{
    // Only flip the atomic flag. Never shutdown/close the fd from another thread:
    // the network thread owns the fd and closes it in its own cleanup, so cross-thread
    // shutdown cannot hit a recycled fd belonging to an unrelated socket.
    self.cancelled = YES;
}

- (void)_setActiveSocketFd:(int)fd
{
    @synchronized(self) {
        self.socketFd = fd;
    }
}

- (void)_runRequest
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSString *currentURLStr = [[self.requestURL absoluteString] copy];
    NSString *method = [self.requestMethod length] > 0 ? [self.requestMethod copy] : [@"POST" copy];
    NSData *body = [self.requestBody retain];
    NSDictionary *reqHeaders = [self.requestHeaders retain];
    NSTimeInterval timeout = self.timeoutInterval > 0 ? self.timeoutInterval : 300.0;

    NSError *lastError = nil;
    BOOL finishedOK = NO;

    for (int hop = 0; hop <= 5; hop++) {
        if (self.cancelled) break;
        NSAutoreleasePool *hopPool = [[NSAutoreleasePool alloc] init];
        NSMutableDictionary *result = [NSMutableDictionary dictionary];

        NSError *hopErr = nil;
        BOOL ok = [MbedTLSHTTPClient _executeExchangeWithURLString:currentURLStr
                                                            method:method
                                                           headers:reqHeaders
                                                              body:body
                                                           timeout:timeout
                                                         allowGzip:NO
                                                           maxBytes:0
                                                             owner:self
                                                    statusCallback:^(NSInteger code) {
            // Must hop to main thread: data/finish/error callbacks all arrive on main.
            // Calling delegate status directly here raced on the network thread against
            // main-thread data parsing (caller mutates shared buffers -> EXC_BAD_ACCESS).
            [self performSelectorOnMainThread:@selector(_deliverStatusCode:)
                                   withObject:[NSNumber numberWithInteger:code]
                                waitUntilDone:NO];
        }
                                                      dataCallback:^(NSData *chunk) {
            [self _queueDataForMainThread:chunk];
        }
                                                            result:result
                                                          errorOut:&hopErr];

        if (self.cancelled) {
            [hopPool drain];
            break;
        }

        if (!ok) {
            lastError = [hopErr retain] ?: [[NSError errorWithDomain:@"MbedTLSHTTP" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"network error"}] retain];
            [hopPool drain];
            break;
        }

        NSString *redirectLoc = [result objectForKey:@"redirectLocation"];
        if ([redirectLoc isKindOfClass:[NSString class]] && redirectLoc.length > 0 && hop < 5) {
            NSURL *baseURL = [NSURL URLWithString:currentURLStr];
            NSURL *nextURL = [NSURL URLWithString:redirectLoc relativeToURL:baseURL];
            NSString *nextStr = [[nextURL absoluteString] copy];
            if (!nextStr || nextStr.length == 0) {
                [nextStr release];
                lastError = [[NSError errorWithDomain:@"MbedTLSHTTP" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"bad redirect Location"}] retain];
                [hopPool drain];
                break;
            }
            [currentURLStr release];
            currentURLStr = nextStr;

            NSInteger code = [[result objectForKey:@"statusCode"] integerValue];
            if (code == 303 || ((code == 301 || code == 302) && [method caseInsensitiveCompare:@"POST"] == NSOrderedSame)) {
                [method release];
                method = [@"GET" copy];
                [body release];
                body = nil;
            }
            [hopPool drain];
            continue;
        }

        finishedOK = YES;
        [hopPool drain];
        break;
    }

    [currentURLStr release];
    [method release];
    [body release];
    [reqHeaders release];

    if (finishedOK && !self.cancelled) {
        [self performSelectorOnMainThread:@selector(_deliverFinish) withObject:nil waitUntilDone:NO];
    } else if (lastError && !self.cancelled) {
        [self performSelectorOnMainThread:@selector(_deliverError:) withObject:lastError waitUntilDone:NO];
    }
    [lastError release];

    [self performSelectorOnMainThread:@selector(_clearNetworkThread) withObject:nil waitUntilDone:NO];
    [pool drain];
}

- (void)_clearNetworkThread
{
    self.networkThread = nil;
}

+ (NSData *)syncDataWithURL:(NSURL *)url
                    method:(NSString *)method
                   headers:(NSDictionary *)headers
                      body:(NSData *)body
                   timeout:(NSTimeInterval)timeout
                  maxBytes:(NSUInteger)maxBytes
           responseHeaders:(NSDictionary **)responseHeaders
                statusCode:(NSInteger *)statusCode
                     error:(NSError **)error
{
    if (error) *error = nil;
    if (responseHeaders) *responseHeaders = nil;
    if (statusCode) *statusCode = 0;
    if (![url isKindOfClass:[NSURL class]]) {
        if (error) *error = [NSError errorWithDomain:@"MbedTLSHTTP" code:-4 userInfo:@{NSLocalizedDescriptionKey: @"nil URL"}];
        return nil;
    }

    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSString *currentURLStr = [[url absoluteString] copy];
    NSString *reqMethod = [method length] > 0 ? [method copy] : (body ? [@"POST" copy] : [@"GET" copy]);
    NSData *reqBody = [body retain];
    NSMutableData *finalBody = nil;
    NSDictionary *finalHeaders = nil;
    NSInteger finalStatus = 0;
    NSError *lastErr = nil;

    for (int hop = 0; hop <= 5; hop++) {
        NSAutoreleasePool *hopPool = [[NSAutoreleasePool alloc] init];
        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        NSError *hopErr = nil;

        BOOL ok = [MbedTLSHTTPClient _executeExchangeWithURLString:currentURLStr
                                                            method:reqMethod
                                                           headers:headers
                                                              body:reqBody
                                                           timeout:timeout
                                                         allowGzip:YES
                                                           maxBytes:maxBytes
                                                             owner:nil
                                                    statusCallback:nil
                                                      dataCallback:nil
                                                            result:result
                                                          errorOut:&hopErr];
        if (!ok) {
            lastErr = [hopErr retain];
            [hopPool drain];
            break;
        }

        NSString *redirectLoc = [result objectForKey:@"redirectLocation"];
        if ([redirectLoc isKindOfClass:[NSString class]] && redirectLoc.length > 0 && hop < 5) {
            NSURL *baseURL = [NSURL URLWithString:currentURLStr];
            NSURL *nextURL = [NSURL URLWithString:redirectLoc relativeToURL:baseURL];
            NSString *nextStr = [[nextURL absoluteString] copy];
            if (!nextStr || nextStr.length == 0) {
                [nextStr release];
                lastErr = [[NSError errorWithDomain:@"MbedTLSHTTP" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"bad redirect URL"}] retain];
                [hopPool drain];
                break;
            }
            [currentURLStr release];
            currentURLStr = nextStr;
            NSInteger code = [[result objectForKey:@"statusCode"] integerValue];
            if (code == 303 || ((code == 301 || code == 302) && [reqMethod caseInsensitiveCompare:@"POST"] == NSOrderedSame)) {
                [reqMethod release];
                reqMethod = [@"GET" copy];
                [reqBody release];
                reqBody = nil;
            }
            [hopPool drain];
            continue;
        }

        finalBody = [[result objectForKey:@"bodyData"] retain];
        if (!finalBody) finalBody = [[NSMutableData alloc] init];
        finalHeaders = [[result objectForKey:@"headers"] retain];
        finalStatus = [[result objectForKey:@"statusCode"] integerValue];
        [hopPool drain];
        break;
    }

    [currentURLStr release];
    [reqMethod release];
    [reqBody release];

    if (!finalBody) {
        if (error) *error = lastErr ?: [NSError errorWithDomain:@"MbedTLSHTTP" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"request failed"}];
        [lastErr release];
        [pool drain];
        return nil;
    }
    [lastErr release];

    // Handle gzip content-encoding
    NSString *encoding = [finalHeaders objectForKey:@"content-encoding"];
    if ([encoding isKindOfClass:[NSString class]] &&
        [encoding rangeOfString:@"gzip" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        NSData *inflated = ai_inflate_data(finalBody, YES, maxBytes > 0 ? maxBytes : (8 * 1024 * 1024));
        [finalBody release];
        if (!inflated) {
            if (error) *error = [NSError errorWithDomain:@"MbedTLSHTTP" code:-5 userInfo:@{NSLocalizedDescriptionKey: @"gzip decode failed"}];
            [pool drain];
            return nil;
        }
        finalBody = [inflated mutableCopy];
    }

    if (maxBytes > 0 && [finalBody length] > maxBytes) {
        if (error) *error = [NSError errorWithDomain:@"MbedTLSHTTP" code:-6 userInfo:@{NSLocalizedDescriptionKey: @"response exceeds maxBytes"}];
        [finalBody release];
        [finalHeaders release];
        [pool drain];
        return nil;
    }

    if (responseHeaders) *responseHeaders = [finalHeaders autorelease];
    else [finalHeaders release];
    if (statusCode) *statusCode = finalStatus;

    NSData *retData = [NSData dataWithData:finalBody];
    [retData retain];
    [finalBody release];
    [pool drain];
    return [retData autorelease];
}

+ (BOOL)_executeExchangeWithURLString:(NSString *)rawURLString
                               method:(NSString *)method
                              headers:(NSDictionary *)headers
                                 body:(NSData *)body
                              timeout:(NSTimeInterval)timeout
                            allowGzip:(BOOL)allowGzip
                             maxBytes:(NSUInteger)maxBytes
                                owner:(MbedTLSHTTPClient *)owner
                       statusCallback:(void (^)(NSInteger statusCode))statusCallback
                         dataCallback:(void (^)(NSData *chunk))dataCallback
                               result:(NSMutableDictionary *)result
                              errorOut:(NSError **)errorOut
{
    if (errorOut) *errorOut = nil;
    if (timeout <= 0) timeout = 60.0;
    // Idle (no-progress) timeout is decoupled from total stream duration so a long,
    // active SSE stream is never killed merely for lasting a long time.
    NSTimeInterval idleLimit = owner ? MIN(timeout, 90.0) : MIN(timeout, 150.0);
    if (idleLimit < 20.0) idleLimit = 20.0;

    NSString *urlStr = [rawURLString isKindOfClass:[NSString class]]
        ? [rawURLString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        : @"";
    NSRange fragRange = [urlStr rangeOfString:@"#"];
    if (fragRange.location != NSNotFound) urlStr = [urlStr substringToIndex:fragRange.location];

    NSRange colonRange = [urlStr rangeOfString:@":"];
    if (urlStr.length == 0 || colonRange.location == NSNotFound) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"MbedTLSHTTP" code:-4 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"invalid URL: %@", rawURLString ?: @""]}];
        return NO;
    }
    NSString *scheme = [[urlStr substringToIndex:colonRange.location] lowercaseString];
    BOOL useTLS = [scheme isEqualToString:@"https"];
    if (!useTLS && ![scheme isEqualToString:@"http"]) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"MbedTLSHTTP" code:-4 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"unsupported URL scheme: %@", scheme]}];
        return NO;
    }
    NSInteger defaultPort = useTLS ? 443 : 80;

    NSUInteger hostStart = colonRange.location + 1;
    NSUInteger urlLen = [urlStr length];
    while (hostStart < urlLen && [urlStr characterAtIndex:hostStart] == '/') hostStart++;
    if (hostStart >= urlLen) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"MbedTLSHTTP" code:-4 userInfo:@{NSLocalizedDescriptionKey: @"URL missing host"}];
        return NO;
    }

    NSUInteger hostEnd = urlLen;
    BOOL isIPv6 = ([urlStr characterAtIndex:hostStart] == '[');
    if (isIPv6) {
        NSRange closeBracket = [urlStr rangeOfString:@"]" options:0 range:NSMakeRange(hostStart + 1, urlLen - hostStart - 1)];
        if (closeBracket.location == NSNotFound) {
            if (errorOut) *errorOut = [NSError errorWithDomain:@"MbedTLSHTTP" code:-4 userInfo:@{NSLocalizedDescriptionKey: @"bad IPv6 literal"}];
            return NO;
        }
        hostEnd = closeBracket.location + 1;
    } else {
        for (NSUInteger i = hostStart; i < urlLen; i++) {
            unichar c = [urlStr characterAtIndex:i];
            if (c == '/' || c == ':' || c == '?') { hostEnd = i; break; }
        }
    }
    if (hostEnd <= hostStart) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"MbedTLSHTTP" code:-4 userInfo:@{NSLocalizedDescriptionKey: @"empty host"}];
        return NO;
    }
    NSString *host = [urlStr substringWithRange:NSMakeRange(hostStart, hostEnd - hostStart)];
    if (isIPv6) host = [host substringWithRange:NSMakeRange(1, host.length - 2)];
    if (host.length == 0) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"MbedTLSHTTP" code:-4 userInfo:@{NSLocalizedDescriptionKey: @"empty host"}];
        return NO;
    }

    NSInteger port = defaultPort;
    if (hostEnd < urlLen && [urlStr characterAtIndex:hostEnd] == ':') {
        NSUInteger portStart = hostEnd + 1;
        NSUInteger portEnd = portStart;
        while (portEnd < urlLen) {
            unichar c = [urlStr characterAtIndex:portEnd];
            if (c < '0' || c > '9') break;
            portEnd++;
        }
        if (portEnd == portStart) {
            if (errorOut) *errorOut = [NSError errorWithDomain:@"MbedTLSHTTP" code:-4 userInfo:@{NSLocalizedDescriptionKey: @"invalid port"}];
            return NO;
        }
        port = [[urlStr substringWithRange:NSMakeRange(portStart, portEnd - portStart)] integerValue];
        if (port <= 0 || port > 65535) {
            if (errorOut) *errorOut = [NSError errorWithDomain:@"MbedTLSHTTP" code:-4 userInfo:@{NSLocalizedDescriptionKey: @"port out of range"}];
            return NO;
        }
        hostEnd = portEnd;
    }

    NSString *rawPath = @"/";
    if (hostEnd < urlLen) {
        NSString *rest = [urlStr substringFromIndex:hostEnd];
        if ([rest hasPrefix:@"?"]) rest = [@"/" stringByAppendingString:rest];
        if (rest.length > 0) rawPath = rest;
    }
    NSString *path = ai_percent_encode_path(rawPath);
    NSString *methodStr = [method length] > 0 ? method : (body ? @"POST" : @"GET");

    NSMutableString *httpReq = [NSMutableString string];
    [httpReq appendFormat:@"%@ %@ HTTP/1.1\r\n", methodStr, path];
    NSString *hostForHeader = isIPv6 ? [NSString stringWithFormat:@"[%@]", host] : host;
    if (port != defaultPort) [httpReq appendFormat:@"Host: %@:%ld\r\n", hostForHeader, (long)port];
    else [httpReq appendFormat:@"Host: %@\r\n", hostForHeader];

    for (id keyObj in headers) {
        if (![keyObj isKindOfClass:[NSString class]]) continue;
        NSString *key = (NSString *)keyObj;
        id valObj = [headers objectForKey:key];
        NSString *val = [valObj isKindOfClass:[NSString class]] ? (NSString *)valObj : [valObj description];
        if (!val) continue;
        NSString *lk = [key lowercaseString];
        if ([lk isEqualToString:@"host"] || [lk isEqualToString:@"content-length"] ||
            [lk isEqualToString:@"accept-encoding"] || [lk isEqualToString:@"connection"]) {
            continue;
        }
        if (!body && [lk isEqualToString:@"content-type"]) continue;
        [httpReq appendFormat:@"%@: %@\r\n", key, val];
    }
    [httpReq appendFormat:@"Accept-Encoding: %@\r\n", allowGzip ? @"gzip" : @"identity"];
    if (body) [httpReq appendFormat:@"Content-Length: %lu\r\n", (unsigned long)[body length]];
    [httpReq appendString:@"Connection: close\r\n\r\n"];

    NSMutableData *fullRequest = [NSMutableData dataWithData:[httpReq dataUsingEncoding:NSUTF8StringEncoding]];
    if (body) [fullRequest appendData:body];

    mbedtls_net_context server_fd;
    mbedtls_ssl_context ssl;
    mbedtls_ssl_config conf;
    mbedtls_entropy_context entropy;
    mbedtls_ctr_drbg_context ctr_drbg;

    mbedtls_net_init(&server_fd);
    mbedtls_ssl_init(&ssl);
    mbedtls_ssl_config_init(&conf);
    mbedtls_entropy_init(&entropy);
    mbedtls_ctr_drbg_init(&ctr_drbg);

    AIBodyDecoder *decoder = nil;
    NSMutableData *collectedBody = dataCallback ? nil : [[NSMutableData alloc] init];
    NSMutableData *hdrBuf = [[NSMutableData alloc] init];
    BOOL okResult = NO;
    BOOL fdRegistered = NO;
    NSError *failErr = nil;
    int ret = 0;
    NSTimeInterval nowStart = [NSDate timeIntervalSinceReferenceDate];

    if (useTLS) {
        const char *pers = "iOS6AIChat";
        ret = mbedtls_ctr_drbg_seed(&ctr_drbg, mbedtls_entropy_func, &entropy,
                                    (const unsigned char *)pers, strlen(pers));
        if (ret != 0) { failErr = [self _makeError:[NSString stringWithFormat:@"rng seed failed: %d", ret]]; goto cleanup; }
        ret = mbedtls_ssl_config_defaults(&conf, MBEDTLS_SSL_IS_CLIENT,
                                          MBEDTLS_SSL_TRANSPORT_STREAM,
                                          MBEDTLS_SSL_PRESET_DEFAULT);
        if (ret != 0) { failErr = [self _makeError:[NSString stringWithFormat:@"ssl_config_defaults failed: %d", ret]]; goto cleanup; }
        mbedtls_ssl_conf_authmode(&conf, MBEDTLS_SSL_VERIFY_NONE);
        mbedtls_ssl_conf_rng(&conf, mbedtls_ctr_drbg_random, &ctr_drbg);
        mbedtls_ssl_conf_read_timeout(&conf, 0);
        ret = mbedtls_ssl_setup(&ssl, &conf);
        if (ret != 0) { failErr = [self _makeError:[NSString stringWithFormat:@"ssl_setup failed: %d", ret]]; goto cleanup; }
        ret = mbedtls_ssl_set_hostname(&ssl, [host UTF8String]);
        if (ret != 0) { failErr = [self _makeError:[NSString stringWithFormat:@"set_hostname failed: %d", ret]]; goto cleanup; }
    }

    AIBioCtx bioCtx;
    memset(&bioCtx, 0, sizeof(bioCtx));
    bioCtx.fd = -1;
    bioCtx.owner = owner;
    bioCtx.idleTimeout = idleLimit;
    bioCtx.lastProgress = nowStart;

    {
        int connectedFd = -1;
        NSError *connErr = nil;
        NSTimeInterval connectBudget = MIN(timeout, 20.0);
        if (connectBudget < 8.0) connectBudget = 8.0;
        ret = ai_connect_nonblocking([host UTF8String], (int)port, connectBudget,
                                     owner, &connectedFd, &connErr);
        if (ret != 0 || connectedFd < 0) {
            failErr = (owner && owner.cancelled) ? nil :
                      (connErr ?: [self _makeError:[NSString stringWithFormat:@"connect failed (%d)", ret]]);
            goto cleanup;
        }
        server_fd.fd = connectedFd;
        bioCtx.fd = connectedFd;
        fdRegistered = YES;
        if (owner) [owner _setActiveSocketFd:server_fd.fd];
    }

    if (useTLS) {
        bioCtx.idleTimeout = 25.0;
        bioCtx.hardDeadline = [NSDate timeIntervalSinceReferenceDate] + 25.0;
        bioCtx.lastProgress = [NSDate timeIntervalSinceReferenceDate];
        mbedtls_ssl_set_bio(&ssl, &bioCtx, ai_bio_send, ai_bio_recv_3, ai_bio_recv_timeout);
        while ((ret = mbedtls_ssl_handshake(&ssl)) != 0) {
            if (ret == AI_BIO_ERR_CANCEL || (owner && owner.cancelled)) goto cleanup;
            if (ret == AI_BIO_ERR_TIMEOUT) {
                failErr = [self _makeError:@"TLS handshake timeout"];
                goto cleanup;
            }
            if (ret != MBEDTLS_ERR_SSL_WANT_READ && ret != MBEDTLS_ERR_SSL_WANT_WRITE && ret != MBEDTLS_ERR_SSL_TIMEOUT) {
                failErr = [self _makeError:[NSString stringWithFormat:@"TLS handshake failed: %d", ret]];
                goto cleanup;
            }
            if ([NSDate timeIntervalSinceReferenceDate] > bioCtx.hardDeadline) {
                failErr = [self _makeError:@"TLS handshake timeout"];
                goto cleanup;
            }
        }
    }

    {
        AIHTTPSendFn sendFn = useTLS ? ai_ssl_send_wrap : ai_bio_send;
        AIHTTPRecvTimeoutFn recvFn = useTLS ? ai_ssl_recv_wrap : ai_plain_recv_wrap;
        void *ioCtx = useTLS ? (void *)&ssl : (void *)&bioCtx;

        bioCtx.idleTimeout = MIN(idleLimit, 60.0);
        bioCtx.hardDeadline = [NSDate timeIntervalSinceReferenceDate] + 60.0;
        bioCtx.lastProgress = [NSDate timeIntervalSinceReferenceDate];

        size_t written = 0;
        while (written < [fullRequest length]) {
            if (owner && owner.cancelled) goto cleanup;
            ret = sendFn(ioCtx, (const unsigned char *)[fullRequest bytes] + written, [fullRequest length] - written);
            if (ret == AI_BIO_ERR_CANCEL) goto cleanup;
            if (ret == AI_BIO_ERR_TIMEOUT) {
                failErr = [self _makeError:@"request write timeout"];
                goto cleanup;
            }
            if (ret == MBEDTLS_ERR_SSL_WANT_WRITE || ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_TIMEOUT) {
                continue;
            }
            if (ret <= 0) {
                if (owner && owner.cancelled) goto cleanup;
                failErr = [self _makeError:[NSString stringWithFormat:@"write failed: %d", ret]];
                goto cleanup;
            }
            written += ret;
        }

        unsigned char readBuf[16384];
        BOOL headersParsed = NO;
        bioCtx.idleTimeout = idleLimit;
        bioCtx.hardDeadline = [NSDate timeIntervalSinceReferenceDate] + MIN(idleLimit, 90.0);
        bioCtx.lastProgress = [NSDate timeIntervalSinceReferenceDate];

        while (1) {
            if (owner && owner.cancelled) goto cleanup;

            if (headersParsed && [decoder isComplete]) {
                if (collectedBody) [result setObject:collectedBody forKey:@"bodyData"];
                okResult = YES;
                break;
            }

            if (!headersParsed) {
                const char *hb = (const char *)[hdrBuf bytes];
                NSUInteger hl = [hdrBuf length];
                NSUInteger bodyStart = 0, sepLen = 0;
                for (NSUInteger i = 0; i + 1 < hl; i++) {
                    if (i + 3 < hl && hb[i] == '\r' && hb[i+1] == '\n' && hb[i+2] == '\r' && hb[i+3] == '\n') {
                        bodyStart = i + 4; sepLen = 4; break;
                    }
                    if (hb[i] == '\n' && hb[i+1] == '\n') {
                        bodyStart = i + 2; sepLen = 2; break;
                    }
                }

                if (bodyStart == 0) {
                    ret = recvFn(ioCtx, readBuf, sizeof(readBuf), 10000);
                    if (ret > 0) {
                        [hdrBuf appendBytes:readBuf length:ret];
                        if ([hdrBuf length] > 128 * 1024) {
                            failErr = [self _makeError:@"response headers too large"];
                            goto cleanup;
                        }
                        continue;
                    }
                    if (ret == AI_BIO_ERR_CANCEL) goto cleanup;
                    if (ret == AI_BIO_ERR_TIMEOUT) {
                        failErr = [self _makeError:[NSString stringWithFormat:@"response header timeout (%.0fs idle)", idleLimit]];
                        goto cleanup;
                    }
                    if (ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_WANT_WRITE || ret == MBEDTLS_ERR_SSL_TIMEOUT) {
                        continue;
                    }
                    if (ret == 0 || ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY || ret == MBEDTLS_ERR_SSL_CONN_EOF) {
                        failErr = [self _makeError:@"server closed before response headers"];
                    } else {
                        failErr = [self _makeError:[NSString stringWithFormat:@"read headers failed: %d", ret]];
                    }
                    goto cleanup;
                }

                NSString *headerStr = [[[NSString alloc] initWithBytes:hb length:bodyStart - sepLen encoding:NSUTF8StringEncoding] autorelease];
                if (!headerStr) headerStr = [[[NSString alloc] initWithBytes:hb length:bodyStart - sepLen encoding:NSISOLatin1StringEncoding] autorelease];
                NSArray *rawLines = [headerStr componentsSeparatedByString:@"\n"];
                NSInteger sc = 0;
                if ([rawLines count] > 0) {
                    NSString *line0 = [[rawLines objectAtIndex:0] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    NSRange sp = [line0 rangeOfString:@" "];
                    if (sp.location != NSNotFound && sp.location + 1 < [line0 length]) {
                        sc = [[line0 substringFromIndex:sp.location + 1] integerValue];
                    }
                }
                if (sc >= 100 && sc < 200) {
                    NSData *rest = [hdrBuf subdataWithRange:NSMakeRange(bodyStart, hl - bodyStart)];
                    [hdrBuf setData:rest];
                    continue;
                }

                NSMutableDictionary *respHeaders = [NSMutableDictionary dictionary];
                for (NSUInteger li = 1; li < [rawLines count]; li++) {
                    NSString *line = [[rawLines objectAtIndex:li] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    NSRange colon = [line rangeOfString:@":"];
                    if (colon.location == NSNotFound || colon.location == 0) continue;
                    NSString *k = [[line substringToIndex:colon.location] lowercaseString];
                    NSString *v = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    [respHeaders setObject:v forKey:k];
                }

                BOOL isRedir = (sc == 301 || sc == 302 || sc == 303 || sc == 307 || sc == 308)
                               && ([respHeaders objectForKey:@"location"] != nil);

                [result setObject:[NSNumber numberWithInteger:sc] forKey:@"statusCode"];
                [result setObject:respHeaders forKey:@"headers"];

                if (isRedir) {
                    [result setObject:[respHeaders objectForKey:@"location"] forKey:@"redirectLocation"];
                    okResult = YES;
                    break;
                }

                [decoder release];
                decoder = [[AIBodyDecoder alloc] initWithHeaders:respHeaders status:sc];
                headersParsed = YES;
                // Headers received: active body stream is bounded by idle timeout only.
                bioCtx.hardDeadline = 0;
                bioCtx.idleTimeout = idleLimit;
                bioCtx.lastProgress = [NSDate timeIntervalSinceReferenceDate];

                if (statusCallback) statusCallback(sc);

                NSData *bodyRemainder = [hdrBuf subdataWithRange:NSMakeRange(bodyStart, hl - bodyStart)];
                [hdrBuf setLength:0];
                if ([bodyRemainder length] > 0) {
                    NSData *decodedOut = nil;
                    NSError *decErr = nil;
                    if (![decoder feedData:bodyRemainder output:&decodedOut error:&decErr]) {
                        failErr = decErr ?: [self _makeError:@"body decode error"];
                        goto cleanup;
                    }
                    if (decodedOut && [decodedOut length] > 0) {
                        if (dataCallback) dataCallback(decodedOut);
                        else if (collectedBody) [collectedBody appendData:decodedOut];
                    }
                    if (maxBytes > 0 && collectedBody && [collectedBody length] > maxBytes) {
                        failErr = [self _makeError:@"response exceeds maxBytes limit"];
                        goto cleanup;
                    }
                }
                continue;
            }

            ret = recvFn(ioCtx, readBuf, sizeof(readBuf), 10000);
            if (ret > 0) {
                NSData *out = nil;
                NSError *decErr = nil;
                if (![decoder feedData:[NSData dataWithBytes:readBuf length:ret] output:&out error:&decErr]) {
                    failErr = decErr ?: [self _makeError:@"body decode error"];
                    goto cleanup;
                }
                if (out && [out length] > 0) {
                    if (dataCallback) dataCallback(out);
                    else if (collectedBody) [collectedBody appendData:out];
                }
                if (maxBytes > 0 && collectedBody && [collectedBody length] > maxBytes) {
                    failErr = [self _makeError:@"response exceeds maxBytes limit"];
                    goto cleanup;
                }
                continue;
            }
            if (ret == AI_BIO_ERR_CANCEL) goto cleanup;
            if (ret == AI_BIO_ERR_TIMEOUT) {
                failErr = [self _makeError:[NSString stringWithFormat:@"response idle timeout (%.0fs)", idleLimit]];
                goto cleanup;
            }
            if (ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_WANT_WRITE || ret == MBEDTLS_ERR_SSL_TIMEOUT) {
                continue;
            }
            if (ret == 0 || ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY || ret == MBEDTLS_ERR_SSL_CONN_EOF ||
                ret == MBEDTLS_ERR_NET_CONN_RESET) {
                if ([decoder isComplete] || (!decoder->_isChunked && decoder->_received > 0)) {
                    if (collectedBody) [result setObject:collectedBody forKey:@"bodyData"];
                    okResult = YES;
                } else {
                    failErr = [self _makeError:@"connection closed before body complete"];
                }
                break;
            }
            failErr = [self _makeError:[NSString stringWithFormat:@"read failed: %d", ret]];
            goto cleanup;
        }
    }

cleanup:
    if (owner && fdRegistered) [owner _setActiveSocketFd:0];
    [decoder release];
    [collectedBody release];
    [hdrBuf release];
    mbedtls_ssl_free(&ssl);
    mbedtls_ssl_config_free(&conf);
    mbedtls_entropy_free(&entropy);
    mbedtls_ctr_drbg_free(&ctr_drbg);
    mbedtls_net_free(&server_fd);

    if (!okResult && errorOut) {
        *errorOut = failErr ?: [self _makeError:@"request cancelled"];
    }
    return okResult;
}

+ (NSError *)_makeError:(NSString *)desc
{
    return [NSError errorWithDomain:@"MbedTLSHTTP" code:-1
                           userInfo:@{NSLocalizedDescriptionKey: desc ?: @"unknown error"}];
}

#pragma mark - Main-thread delivery & coalescing

- (void)_queueDataForMainThread:(NSData *)data
{
    if (!data || [data length] == 0) return;
    BOOL needSchedule = NO;
    @synchronized(self) {
        if (!_pendingOut) _pendingOut = [[NSMutableData alloc] init];
        [_pendingOut appendData:data];
        if (!_flushScheduled) {
            _flushScheduled = YES;
            needSchedule = YES;
        }
    }
    if (needSchedule) {
        [self performSelectorOnMainThread:@selector(_drainPendingOut) withObject:nil waitUntilDone:NO];
    }
}

- (void)_drainPendingOutOnce
{
    NSData *batch = nil;
    @synchronized(self) {
        if (_pendingOut && [_pendingOut length] > 0) {
            batch = [NSData dataWithData:_pendingOut];
            [_pendingOut setLength:0];
        }
    }
    if (batch && !self.cancelled) {
        [self _deliverData:batch];
    }
}

- (void)_drainPendingOut
{
    [self _drainPendingOutOnce];
    BOOL more = NO;
    @synchronized(self) {
        if (self.cancelled) {
            [_pendingOut setLength:0];
            _flushScheduled = NO;
        } else {
            more = (_pendingOut && [_pendingOut length] > 0);
            if (!more) _flushScheduled = NO;
        }
    }
    if (more) {
        [self performSelectorOnMainThread:@selector(_drainPendingOut) withObject:nil waitUntilDone:NO];
    }
}

- (void)_deliverStatusCode:(NSNumber *)statusCode
{
    if (self.cancelled) return;
    if ([self.delegate respondsToSelector:@selector(httpClient:didReceiveStatusCode:)]) {
        [self.delegate httpClient:self didReceiveStatusCode:[statusCode integerValue]];
    }
}

- (void)_deliverData:(NSData *)data
{
    if (self.cancelled) return;
    if ([self.delegate respondsToSelector:@selector(httpClient:didReceiveData:)]) {
        [self.delegate httpClient:self didReceiveData:data];
    }
}

- (void)_deliverFinish
{
    [self _drainPendingOutOnce];
    if (self.cancelled) return;
    if ([self.delegate respondsToSelector:@selector(httpClientDidFinish:)]) {
        [self.delegate httpClientDidFinish:self];
    }
}

- (void)_deliverError:(NSError *)error
{
    if (self.cancelled) return;
    if ([self.delegate respondsToSelector:@selector(httpClient:didFailWithError:)]) {
        [self.delegate httpClient:self didFailWithError:error];
    }
}

- (void)dealloc
{
    self.cancelled = YES;
    [_requestURL release];
    [_requestMethod release];
    [_requestHeaders release];
    [_requestBody release];
    [_networkThread release];
    [_chunkBuf release];
    [_pendingOut release];
    [super dealloc];
}

@end
