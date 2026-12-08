#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

// ============================================================================
// 1. Потокобезопасный логгер в Documents/traffic_dump.txt
// ============================================================================

static NSString *GetDumpFilePath(void) {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return [paths.firstObject stringByAppendingPathComponent:@"traffic_dump.txt"];
}

static void AppendTrafficLog(NSString *block) {
    static dispatch_queue_t logQueue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQueue = dispatch_queue_create("com.rebase.traffic.logger", DISPATCH_QUEUE_SERIAL);
    });

    dispatch_async(logQueue, ^{
        NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss.SSS";
        NSString *ts = [fmt stringFromDate:[NSDate date]];

        NSString *formatted = [NSString stringWithFormat:@"[%@] %@\n========================================\n", ts, block];
        NSData *data = [formatted dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) return;

        NSString *path = GetDumpFilePath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) {
            [data writeToFile:path atomically:YES];
        } else {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (fh) {
                @try {
                    [fh seekToEndOfFile];
                    [fh writeData:data];
                } @catch (NSException *e) {
                    (void)e;
                } @finally {
                    [fh closeFile];
                }
            }
        }
    });
}

static BOOL ShouldIgnoreURL(NSString *urlStr) {
    if (!urlStr) return NO;
    return [urlStr containsString:@"clickstream.sberbank.ru"] ||
           [urlStr containsString:@"/api/televizor/"] ||
           [urlStr containsString:@"cdn.sberbank.ru/designcards/"];
}

static NSString *FormatBodyData(NSData *data) {
    if (!data || data.length == 0) return @"<empty>";
    NSString *utf8 = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (utf8) {
        if (utf8.length > 32768) {
            return [NSString stringWithFormat:@"%@\n... [TRUNCATED %lu chars]",
                    [utf8 substringToIndex:32768], (unsigned long)utf8.length];
        }
        return utf8;
    }
    NSUInteger previewLen = MIN(data.length, (NSUInteger)256);
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSMutableString *hex = [NSMutableString stringWithCapacity:previewLen * 2];
    for (NSUInteger i = 0; i < previewLen; i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return [NSString stringWithFormat:@"<BINARY %lu bytes, hex[0..%lu]: %@>",
            (unsigned long)data.length, (unsigned long)previewLen, hex];
}

static void LogRequest(NSString *tag, NSURLRequest *request, NSData *explicitBody) {
    if (!request) return;
    NSString *urlStr = request.URL.absoluteString ?: @"<nil>";
    if (ShouldIgnoreURL(urlStr)) return;

    NSData *body = explicitBody ?: request.HTTPBody;
    NSMutableString *out = [NSMutableString stringWithFormat:@">>> [%@] %@ %@\nHeaders: %@\n",
                            tag,
                            request.HTTPMethod ?: @"GET",
                            urlStr,
                            request.allHTTPHeaderFields ?: @{}];
    if (body.length > 0) {
        [out appendFormat:@"Body:\n%@\n", FormatBodyData(body)];
    }
    AppendTrafficLog(out);
}

static void LogResponse(NSString *tag, NSURLResponse *response, NSURLRequest *origReq, NSData *data, NSError *error) {
    NSString *urlStr = response.URL.absoluteString ?: origReq.URL.absoluteString ?: @"<nil>";
    if (ShouldIgnoreURL(urlStr)) return;

    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
    NSMutableString *out = [NSMutableString stringWithFormat:@"<<< [%@] STATUS %ld | %@\n",
                            tag,
                            (long)(http ? http.statusCode : 0),
                            urlStr];
    if (http.allHeaderFields) {
        [out appendFormat:@"Headers: %@\n", http.allHeaderFields];
    }
    if (data.length > 0) {
        [out appendFormat:@"Body:\n%@\n", FormatBodyData(data)];
    }
    if (error) {
        [out appendFormat:@"Error: %@ (code %ld)\n", error.localizedDescription, (long)error.code];
    }
    AppendTrafficLog(out);
}

// ============================================================================
// 2. Буфер для задач (по указателю задачи) + дедупликация логов ответа
// ============================================================================

static NSMutableDictionary<NSString *, NSMutableData *> *gTaskBuffers;
static NSMutableSet<NSString *> *gLoggedResponses;
static dispatch_queue_t gBufferQueue;

static NSString *TaskKey(id task) {
    return [NSString stringWithFormat:@"%p", (void *)task];
}

static void BufferAppendData(id task, NSData *chunk) {
    if (!task || !chunk.length) return;
    NSString *key = TaskKey(task);
    dispatch_sync(gBufferQueue, ^{
        NSMutableData *buf = gTaskBuffers[key];
        if (!buf) {
            buf = [NSMutableData data];
            gTaskBuffers[key] = buf;
        }
        [buf appendData:chunk];
    });
}

static NSData *BufferPopDataOnce(id task, BOOL *alreadyLogged) {
    if (!task) {
        if (alreadyLogged) *alreadyLogged = YES;
        return nil;
    }
    NSString *key = TaskKey(task);
    __block NSData *result = nil;
    __block BOOL seen = NO;
    dispatch_sync(gBufferQueue, ^{
        if ([gLoggedResponses containsObject:key]) {
            seen = YES;
        } else {
            [gLoggedResponses addObject:key];
            result = [gTaskBuffers[key] copy];
            [gTaskBuffers removeObjectForKey:key];
        }
    });
    if (alreadyLogged) *alreadyLogged = seen;
    return result;
}

// ============================================================================
// 3. SSL-делегат для пробития TLS-пининга (без линковки Security.framework)
// ============================================================================

static id CreateCredentialForTrust(SecTrustRef trust) {
    if (!trust) return nil;
    Class credCls = NSClassFromString(@"NSURLCredential");
    SEL sel = NSSelectorFromString(@"credentialForTrust:");
    if (credCls && [credCls respondsToSelector:sel]) {
        return ((id (*)(id, SEL, SecTrustRef))objc_msgSend)(credCls, sel, trust);
    }
    return nil;
}

@interface RebaseFallbackDelegate : NSObject <NSURLSessionDelegate, NSURLSessionTaskDelegate>
+ (instancetype)shared;
@end

@implementation RebaseFallbackDelegate

+ (instancetype)shared {
    static RebaseFallbackDelegate *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[RebaseFallbackDelegate alloc] init];
    });
    return inst;
}

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    (void)session;
    if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
        challenge.protectionSpace.serverTrust != NULL) {
        id cred = CreateCredentialForTrust(challenge.protectionSpace.serverTrust);
        if (cred) {
            completionHandler(NSURLSessionAuthChallengeUseCredential, cred);
            return;
        }
    }
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    (void)session;
    (void)task;
    if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
        challenge.protectionSpace.serverTrust != NULL) {
        id cred = CreateCredentialForTrust(challenge.protectionSpace.serverTrust);
        if (cred) {
            completionHandler(NSURLSessionAuthChallengeUseCredential, cred);
            return;
        }
    }
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

@end

static void HookDelegateClass(Class delegateClass) {
    if (!delegateClass || delegateClass == [RebaseFallbackDelegate class]) return;

    static NSMutableSet<NSString *> *hookedClasses;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        hookedClasses = [NSMutableSet set];
    });

    NSString *clsName = NSStringFromClass(delegateClass);
    @synchronized (hookedClasses) {
        if ([hookedClasses containsObject:clsName]) return;
        [hookedClasses addObject:clsName];
    }

    SEL sessionChallengeSel = @selector(URLSession:didReceiveChallenge:completionHandler:);
    IMP sessionChallengeIMP = imp_implementationWithBlock(^(id self, NSURLSession *session, NSURLAuthenticationChallenge *challenge, void (^completionHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
        (void)self;
        (void)session;
        if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
            challenge.protectionSpace.serverTrust != NULL) {
            id cred = CreateCredentialForTrust(challenge.protectionSpace.serverTrust);
            if (cred) {
                completionHandler(NSURLSessionAuthChallengeUseCredential, cred);
                return;
            }
        }
        completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
    });
    class_replaceMethod(delegateClass, sessionChallengeSel, sessionChallengeIMP, "v@:@@@?");

    SEL taskChallengeSel = @selector(URLSession:task:didReceiveChallenge:completionHandler:);
    IMP taskChallengeIMP = imp_implementationWithBlock(^(id self, NSURLSession *session, NSURLSessionTask *task, NSURLAuthenticationChallenge *challenge, void (^completionHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
        (void)self;
        (void)session;
        (void)task;
        if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
            challenge.protectionSpace.serverTrust != NULL) {
            id cred = CreateCredentialForTrust(challenge.protectionSpace.serverTrust);
            if (cred) {
                completionHandler(NSURLSessionAuthChallengeUseCredential, cred);
                return;
            }
        }
        completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
    });
    class_replaceMethod(delegateClass, taskChallengeSel, taskChallengeIMP, "v@:@@@@?");

    SEL didReceiveDataSel = @selector(URLSession:dataTask:didReceiveData:);
    Method origReceiveMethod = class_getInstanceMethod(delegateClass, didReceiveDataSel);
    IMP origReceiveIMP = origReceiveMethod ? method_getImplementation(origReceiveMethod) : NULL;

    IMP hookedReceiveIMP = imp_implementationWithBlock(^(id self, NSURLSession *session, NSURLSessionDataTask *dataTask, NSData *data) {
        BufferAppendData(dataTask, data);
        if (origReceiveIMP) {
            ((void (*)(id, SEL, NSURLSession *, NSURLSessionDataTask *, NSData *))origReceiveIMP)(self, didReceiveDataSel, session, dataTask, data);
        }
    });
    class_replaceMethod(delegateClass, didReceiveDataSel, hookedReceiveIMP, "v@:@@@");

    SEL didCompleteSel = @selector(URLSession:task:didCompleteWithError:);
    Method origCompleteMethod = class_getInstanceMethod(delegateClass, didCompleteSel);
    IMP origCompleteIMP = origCompleteMethod ? method_getImplementation(origCompleteMethod) : NULL;

    IMP hookedCompleteIMP = imp_implementationWithBlock(^(id self, NSURLSession *session, NSURLSessionTask *task, NSError *error) {
        BOOL seen = NO;
        NSData *fullBody = BufferPopDataOnce(task, &seen);
        if (!seen) {
            NSURLRequest *req = task.currentRequest ?: task.originalRequest;
            LogResponse(@"DELEGATE", task.response, req, fullBody, error);
        }
        if (origCompleteIMP) {
            ((void (*)(id, SEL, NSURLSession *, NSURLSessionTask *, NSError *))origCompleteIMP)(self, didCompleteSel, session, task, error);
        }
    });
    class_replaceMethod(delegateClass, didCompleteSel, hookedCompleteIMP, "v@:@@@");
}

// ============================================================================
// 4. Свизлинг NSURLSession и внутренних колбэков __NSCFLocalDataTask
// ============================================================================

static void SwizzleMethod(Class cls, SEL origSel, SEL swizSel, BOOL isClassMethod) {
    if (!cls) return;
    Class targetCls = isClassMethod ? object_getClass(cls) : cls;
    Method origMethod = class_getInstanceMethod(targetCls, origSel);
    Method swizMethod = class_getInstanceMethod(targetCls, swizSel);
    if (!origMethod || !swizMethod) return;

    if (class_addMethod(targetCls, origSel, method_getImplementation(swizMethod), method_getTypeEncoding(swizMethod))) {
        class_replaceMethod(targetCls, swizSel, method_getImplementation(origMethod), method_getTypeEncoding(origMethod));
    } else {
        method_exchangeImplementations(origMethod, swizMethod);
    }
}

static void HookInternalCFNetworkTaskClasses(void) {
    NSArray<NSString *> *classNames = @[
        @"__NSCFLocalDataTask",
        @"__NSCFLocalSessionTask",
        @"__NSCFURLSessionTask"
    ];

    SEL onQueueDataSel = NSSelectorFromString(@"_onqueue_didReceiveData:");
    SEL onQueueFinishSel = NSSelectorFromString(@"_onqueue_didFinishWithError:");

    for (NSString *clsName in classNames) {
        Class cls = NSClassFromString(clsName);
        if (!cls) continue;

        Method mData = class_getInstanceMethod(cls, onQueueDataSel);
        if (mData) {
            IMP origDataIMP = method_getImplementation(mData);
            IMP newDataIMP = imp_implementationWithBlock(^(id self, NSData *data) {
                BufferAppendData(self, data);
                ((void (*)(id, SEL, NSData *))origDataIMP)(self, onQueueDataSel, data);
            });
            method_setImplementation(mData, newDataIMP);
        }

        Method mFinish = class_getInstanceMethod(cls, onQueueFinishSel);
        if (mFinish) {
            IMP origFinishIMP = method_getImplementation(mFinish);
            IMP newFinishIMP = imp_implementationWithBlock(^(id self, NSError *error) {
                BOOL seen = NO;
                NSData *fullBody = BufferPopDataOnce(self, &seen);
                if (!seen && [self isKindOfClass:[NSURLSessionTask class]]) {
                    NSURLSessionTask *task = (NSURLSessionTask *)self;
                    NSURLRequest *req = task.currentRequest ?: task.originalRequest;
                    LogResponse(@"TASK-RESP", task.response, req, fullBody, error);
                }
                ((void (*)(id, SEL, NSError *))origFinishIMP)(self, onQueueFinishSel, error);
            });
            method_setImplementation(mFinish, newFinishIMP);
        }
    }
}

@interface NSURLSession (RebaseSniffer)
@end

@implementation NSURLSession (RebaseSniffer)

+ (NSURLSession *)rebase_sharedSession {
    static NSURLSession *customShared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        customShared = [self rebase_sessionWithConfiguration:cfg
                                                    delegate:[RebaseFallbackDelegate shared]
                                               delegateQueue:nil];
    });
    return customShared;
}

+ (NSURLSession *)rebase_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration {
    return [self rebase_sessionWithConfiguration:configuration
                                        delegate:[RebaseFallbackDelegate shared]
                                   delegateQueue:nil];
}

+ (NSURLSession *)rebase_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                         delegate:(id<NSURLSessionDelegate>)delegate
                                    delegateQueue:(NSOperationQueue *)queue {
    id<NSURLSessionDelegate> effectiveDelegate = delegate ?: [RebaseFallbackDelegate shared];
    if (delegate) {
        HookDelegateClass([delegate class]);
    }
    return [self rebase_sessionWithConfiguration:configuration delegate:effectiveDelegate delegateQueue:queue];
}

- (NSURLSessionDataTask *)rebase_dataTaskWithRequest:(NSURLRequest *)request {
    if (self.delegate) {
        HookDelegateClass([self.delegate class]);
    }
    LogRequest(@"SWIFT-ASYNC", request, nil);
    return [self rebase_dataTaskWithRequest:request];
}

- (NSURLSessionDataTask *)rebase_dataTaskWithURL:(NSURL *)url {
    if (self.delegate) {
        HookDelegateClass([self.delegate class]);
    }
    NSURLRequest *req = url ? [NSURLRequest requestWithURL:url] : nil;
    LogRequest(@"SWIFT-URL", req, nil);
    return [self rebase_dataTaskWithURL:url];
}

- (NSURLSessionDataTask *)rebase_dataTaskWithRequest:(NSURLRequest *)request
                                   completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    if (!completionHandler) {
        if (self.delegate) HookDelegateClass([self.delegate class]);
        LogRequest(@"DATA-DELEGATE", request, nil);
        return [self rebase_dataTaskWithRequest:request completionHandler:nil];
    }

    LogRequest(@"DATA-BLOCK", request, nil);
    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
        LogResponse(@"DATA-BLOCK", response, request, data, error);
        completionHandler(data, response, error);
    };
    return [self rebase_dataTaskWithRequest:request completionHandler:wrapped];
}

- (NSURLSessionUploadTask *)rebase_uploadTaskWithRequest:(NSURLRequest *)request
                                                fromData:(NSData *)bodyData
                                       completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    LogRequest(@"UPLOAD-BLOCK", request, bodyData);
    if (!completionHandler) {
        if (self.delegate) HookDelegateClass([self.delegate class]);
        return [self rebase_uploadTaskWithRequest:request fromData:bodyData completionHandler:nil];
    }
    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
        LogResponse(@"UPLOAD-BLOCK", response, request, data, error);
        completionHandler(data, response, error);
    };
    return [self rebase_uploadTaskWithRequest:request fromData:bodyData completionHandler:wrapped];
}

@end

@interface NSURLSessionTask (RebaseResumeHook)
@end

@implementation NSURLSessionTask (RebaseResumeHook)

- (void)rebase_resume {
    static NSMutableSet<NSString *> *loggedTasks;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        loggedTasks = [NSMutableSet set];
    });

    NSString *key = TaskKey(self);
    BOOL shouldLog = NO;
    @synchronized (loggedTasks) {
        if (![loggedTasks containsObject:key]) {
            [loggedTasks addObject:key];
            shouldLog = YES;
        }
    }

    if (shouldLog) {
        NSURLRequest *req = self.currentRequest ?: self.originalRequest;
        LogRequest(@"TASK-RESUME", req, nil);
    }

    [self rebase_resume];
}

@end

// ============================================================================
// 5. Точка входа при загрузке dylib
// ============================================================================

__attribute__((constructor))
static void RebaseSnifferInit(void) {
    @autoreleasepool {
        gTaskBuffers = [NSMutableDictionary dictionary];
        gLoggedResponses = [NSMutableSet set];
        gBufferQueue = dispatch_queue_create("com.rebase.traffic.buffers", DISPATCH_QUEUE_SERIAL);

        HookInternalCFNetworkTaskClasses();

        Class sessionCls = [NSURLSession class];
        SwizzleMethod(sessionCls,
                      @selector(sharedSession),
                      @selector(rebase_sharedSession),
                      YES);
        SwizzleMethod(sessionCls,
                      @selector(sessionWithConfiguration:),
                      @selector(rebase_sessionWithConfiguration:),
                      YES);
        SwizzleMethod(sessionCls,
                      @selector(sessionWithConfiguration:delegate:delegateQueue:),
                      @selector(rebase_sessionWithConfiguration:delegate:delegateQueue:),
                      YES);
        SwizzleMethod(sessionCls,
                      @selector(dataTaskWithRequest:),
                      @selector(rebase_dataTaskWithRequest:),
                      NO);
        SwizzleMethod(sessionCls,
                      @selector(dataTaskWithURL:),
                      @selector(rebase_dataTaskWithURL:),
                      NO);
        SwizzleMethod(sessionCls,
                      @selector(dataTaskWithRequest:completionHandler:),
                      @selector(rebase_dataTaskWithRequest:completionHandler:),
                      NO);
        SwizzleMethod(sessionCls,
                      @selector(uploadTaskWithRequest:fromData:completionHandler:),
                      @selector(rebase_uploadTaskWithRequest:fromData:completionHandler:),
                      NO);

        SwizzleMethod([NSURLSessionTask class],
                      @selector(resume),
                      @selector(rebase_resume),
                      NO);

        NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"unknown";
        AppendTrafficLog([NSString stringWithFormat:@"ClawdAI_Bypass.dylib v5 initialized. Bundle: %@", bundleId]);
    }
}
