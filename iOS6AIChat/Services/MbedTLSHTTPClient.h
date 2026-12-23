//
//  MbedTLSHTTPClient.h
//  iOS6AIChat
//
//  mbedTLS HTTP/HTTPS client — bypasses iOS 5/6 SecureTransport TLS limits.
//  Supports SSE streaming, plain http://, redirects, chunked + Content-Length.
//

#import <Foundation/Foundation.h>

@protocol MbedTLSHTTPDelegate;

@interface MbedTLSHTTPClient : NSObject
{
    // HTTP chunked decoding state (used on the request thread only)
    BOOL  _chunked;
    NSInteger _chunkRemaining;
    NSMutableData *_chunkBuf;
    NSMutableData *_pendingOut;
    BOOL _flushScheduled;
}

@property (nonatomic, assign) id<MbedTLSHTTPDelegate> delegate;
@property (nonatomic, assign) NSTimeInterval timeoutInterval; // default 300s

// Async request (TLS runs on a background thread; delegate called on main thread)
- (void)startRequest:(NSURL *)url
              method:(NSString *)method
             headers:(NSDictionary *)headers
                body:(NSData *)body;

- (void)cancel;

// Blocking request on the CURRENT thread (no runloop required).
// Follows up to 5 redirects. Decompresses gzip responses.
// maxBytes: 0 = unlimited; otherwise fails if decoded body exceeds maxBytes.
// Returns nil on failure and sets *error (if error != NULL).
+ (NSData *)syncDataWithURL:(NSURL *)url
                    method:(NSString *)method
                   headers:(NSDictionary *)headers
                      body:(NSData *)body
                   timeout:(NSTimeInterval)timeout
                  maxBytes:(NSUInteger)maxBytes
           responseHeaders:(NSDictionary **)responseHeaders
                statusCode:(NSInteger *)statusCode
                     error:(NSError **)error;

@end

@protocol MbedTLSHTTPDelegate <NSObject>
- (void)httpClient:(MbedTLSHTTPClient *)client didReceiveData:(NSData *)data;
- (void)httpClient:(MbedTLSHTTPClient *)client didReceiveStatusCode:(NSInteger)statusCode;
- (void)httpClientDidFinish:(MbedTLSHTTPClient *)client;
- (void)httpClient:(MbedTLSHTTPClient *)client didFailWithError:(NSError *)error;
@end
