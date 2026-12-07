#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// Поставь YES, если захочешь проверить выдачу pending_grant на новом user_id
static const BOOL kResetUserIDOnLaunch = NO;

static NSString *gSavedUserID = nil;
static NSMutableDictionary<NSString *, NSValue *> *gOrigDidReceiveMap = nil;
static NSMutableDictionary<NSString *, NSValue *> *gOrigDidCompleteMap = nil;
static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers = nil;
static NSMutableSet<NSString *> *gSwizzledDelegateClasses = nil;
static NSLock *gLock = nil;
static BOOL gCreditsAdded = NO;

static id (*orig_dataTaskWithRequest)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));
static id (*orig_sessionWithConfig)(id, SEL, NSURLSessionConfiguration *, id, NSOperationQueue *);
static id (*orig_wsTaskWithURL)(id, SEL, NSURL *);
static id (*orig_wsTaskWithRequest)(id, SEL, NSURLRequest *);
static void (*orig_wsSendMessage)(id, SEL, NSURLSessionWebSocketMessage *, void (^)(NSError *));
static void (*orig_wsReceiveMessage)(id, SEL, void (^)(NSURLSessionWebSocketMessage *, NSError *));

// MARK: - Логирование

static NSString *DocumentsFilePath(NSString *filename) {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docsDir = [paths firstObject];
    return [docsDir stringByAppendingPathComponent:filename];
}

static void RebaseLog(NSString *format, ...) {
    static NSString *logPath = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logPath = DocumentsFilePath(@"rebase_clawd.log");
        [@"" writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });

    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSLog(@"[ClawdAIPass] %@", msg);

    [gLock lock];
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
    [gLock unlock];
}

static NSString *SafeUTF8String(NSData *data, NSUInteger maxLen) {
    if (!data || data.length == 0) return @"<empty>";
    NSData *slice = data.length > maxLen ? [data subdataWithRange:NSMakeRange(0, maxLen)] : data;
    NSString *str = [[NSString alloc] initWithData:slice encoding:NSUTF8StringEncoding];
    if (!str) {
        return [NSString stringWithFormat:@"<binary %lu bytes>", (unsigned long)data.length];
    }
    if (data.length > maxLen) {
        return [str stringByAppendingFormat:@"... <truncated, total %lu bytes>", (unsigned long)data.length];
    }
    return str;
}

static void LogHTTPExchange(NSString *tag, NSURLRequest *request, NSURLResponse *response, NSData *rawData, NSData *patchedData, NSError *error) {
    NSString *urlStr = request.URL.absoluteString ?: response.URL.absoluteString ?: @"<no-url>";
    NSString *method = request.HTTPMethod ?: @"GET";
    NSDictionary *headers = request.allHTTPHeaderFields ?: @{};
    NSString *reqBody = SafeUTF8String(request.HTTPBody, 4096);

    NSInteger status = 0;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        status = [(NSHTTPURLResponse *)response statusCode];
    }

    NSString *respBody = SafeUTF8String(rawData, 8192);
    BOOL wasPatched = (patchedData && rawData && ![patchedData isEqualToData:rawData]);

    NSMutableString *dump = [NSMutableString string];
    [dump appendFormat:@"\n--- [%@] %@ %@ (HTTP %ld) ---\n", tag, method, urlStr, (long)status];
    [dump appendFormat:@"REQ HEADERS: %@\n", headers];
    if (request.HTTPBody.length > 0) {
        [dump appendFormat:@"REQ BODY: %@\n", reqBody];
    }
    if (error) {
        [dump appendFormat:@"ERROR: %@\n", error.localizedDescription];
    }
    [dump appendFormat:@"RESP BODY (RAW): %@\n", respBody];
    if (wasPatched) {
        [dump appendFormat:@"RESP BODY (PATCHED): %@\n", SafeUTF8String(patchedData, 8192)];
    }
    [dump appendString:@"----------------------------------------"];

    RebaseLog(@"%@", dump);
}

// MARK: - Очистка кэша

static void ClearRevenueCatCache(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDictionary<NSString *, id> *dict = [defaults dictionaryRepresentation];
    for (NSString *key in [dict allKeys]) {
        NSString *lower = [key lowercaseString];
        if ([lower containsString:@"revenuecat"] || [lower containsString:@"rc_"]) {
            [defaults removeObjectForKey:key];
        }
    }
    if (kResetUserIDOnLaunch) {
        [defaults removeObjectForKey:@"clawd_user_id"];
        RebaseLog(@"Сброшен clawd_user_id из NSUserDefaults");
    }
    [defaults synchronize];
}

// MARK: - Фильтрация URL

static BOOL ShouldSkipURL(NSString *urlStr) {
    if (!urlStr || urlStr.length == 0) return YES;
    NSString *lower = [urlStr lowercaseString];

    NSArray<NSString *> *skipList = @[
        @"google-analytics",
        @"crashlytics",
        @"app-measurement.com",
        @"firebaselogging",
        @"/admin/credits/",
        @".png",
        @".jpg",
        @".jpeg",
        @".webp"
    ];

    for (NSString *pattern in skipList) {
        if ([lower containsString:pattern]) {
            return YES;
        }
    }
    return NO;
}

static BOOL IsRevenueCatCustomerInfoURL(NSString *urlStr) {
    NSString *lower = [urlStr lowercaseString];
    if (![lower containsString:@"revenuecat.com"]) return NO;
    return ([lower containsString:@"/subscribers"] || [lower containsString:@"/receipts"]);
}

static NSString *ExtractUserIDFromRCURL(NSString *urlStr) {
    NSRange range = [urlStr rangeOfString:@"/subscribers/"];
    if (range.location == NSNotFound) return nil;

    NSString *sub = [urlStr substringFromIndex:range.location + range.length];
    NSRange slashRange = [sub rangeOfString:@"/"];
    if (slashRange.location != NSNotFound) {
        sub = [sub substringToIndex:slashRange.location];
    }
    NSRange queryRange = [sub rangeOfString:@"?"];
    if (queryRange.location != NSNotFound) {
        sub = [sub substringToIndex:queryRange.location];
    }

    NSString *decoded = [sub stringByRemovingPercentEncoding];
    if (decoded.length > 0 && ![decoded isEqualToString:@"$RCAnonymousID:rebase_unlocked"]) {
        return decoded;
    }
    return nil;
}

// MARK: - Серверный запрос начисления кредитов

static void TriggerServerCreditsAddIfReady(void) {
    [gLock lock];
    if (gCreditsAdded) {
        [gLock unlock];
        return;
    }

    NSString *uid = gSavedUserID;
    if (uid.length == 0) {
        uid = [[NSUserDefaults standardUserDefaults] stringForKey:@"clawd_user_id"];
    }
    if (uid.length == 0) {
        [gLock unlock];
        return;
    }

    gCreditsAdded = YES;
    [gLock unlock];

    NSURL *url = [NSURL URLWithString:@"https://deepclawdeai.rad-wi.com/admin/credits/add"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setHTTPMethod:@"POST"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    NSDictionary *payload = @{
        @"user_id": uid,
        @"amount": @100
    };
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    [req setHTTPBody:body];

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        (void)error;
        NSInteger code = 0;
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            code = [(NSHTTPURLResponse *)response statusCode];
        }
        NSString *respStr = SafeUTF8String(data, 4096);
        RebaseLog(@"CREDITS ADDED -> HTTP %ld: %@", (long)code, respStr);
    }];
    [task resume];
}

// MARK: - Подмена JSON подписки

static NSDictionary *BuildFakeSubscriberDict(NSString *userId) {
    NSString *effectiveId = userId.length > 0 ? userId : @"$RCAnonymousID:rebase_unlocked";

    NSDictionary *entitlement = @{
        @"expires_date": @"2099-12-31T23:59:59Z",
        @"grace_period_expires_date": [NSNull null],
        @"product_identifier": @"com.deepclawdai.clawdai.yearly",
        @"purchase_date": @"2024-01-01T00:00:00Z"
    };

    NSDictionary *subscription = @{
        @"billing_issues_detected_at": [NSNull null],
        @"expires_date": @"2099-12-31T23:59:59Z",
        @"grace_period_expires_date": [NSNull null],
        @"is_sandbox": @NO,
        @"original_purchase_date": @"2024-01-01T00:00:00Z",
        @"period_type": @"normal",
        @"product_identifier": @"com.deepclawdai.clawdai.yearly",
        @"purchase_date": @"2024-01-01T00:00:00Z",
        @"store": @"app_store",
        @"store_transaction_id": @"2000000849123456",
        @"original_transaction_id": @"2000000849123456",
        @"unsubscribe_detected_at": [NSNull null]
    };

    return @{
        @"request_date": @"2026-12-06T00:00:00Z",
        @"request_date_ms": @1796515200000,
        @"subscriber": @{
            @"entitlements": @{
                @"YearProAccess": entitlement
            },
            @"first_seen": @"2024-01-01T00:00:00Z",
            @"original_app_user_id": effectiveId,
            @"subscriptions": @{
                @"com.deepclawdai.clawdai.yearly": subscription
            }
        }
    };
}

static NSData *PatchSubscriptionJSON(NSData *rawData, NSString *urlStr) {
    if (!rawData || rawData.length == 0) return rawData;

    id jsonObj = [NSJSONSerialization JSONObjectWithData:rawData options:NSJSONReadingMutableContainers error:nil];
    if (![jsonObj isKindOfClass:[NSMutableDictionary class]]) return rawData;

    NSMutableDictionary *dict = (NSMutableDictionary *)jsonObj;

    NSString *extracted = ExtractUserIDFromRCURL(urlStr);
    if (!extracted && [dict[@"user_id"] isKindOfClass:[NSString class]]) {
        extracted = dict[@"user_id"];
    }
    if (extracted.length > 0) {
        gSavedUserID = extracted;
        [[NSUserDefaults standardUserDefaults] setObject:extracted forKey:@"clawd_user_id"];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }

    if (IsRevenueCatCustomerInfoURL(urlStr)) {
        NSDictionary *fake = BuildFakeSubscriberDict(gSavedUserID);
        TriggerServerCreditsAddIfReady();
        return [NSJSONSerialization dataWithJSONObject:fake options:0 error:nil];
    }

    NSString *lower = [urlStr lowercaseString];
    if ([lower containsString:@"/auth/"] || [lower containsString:@"/set-plan"] || [lower containsString:@"identify"]) {
        dict[@"is_pro"] = @YES;
        dict[@"plan"] = @"YearProAccess";
        dict[@"is_unlimited_messages"] = @YES;
        dict[@"image_credits_granted"] = @YES;
        dict[@"expires_date"] = @"2099-12-31T23:59:59Z";
        dict[@"id"] = @"e15c9244-e374-4a66-a50e-e1ec9bdebf57";
        dict[@"name"] = @"YearProAccess";
        dict[@"price"] = @"0.00";

        TriggerServerCreditsAddIfReady();
        return [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    }

    return rawData;
}

static NSData *PatchHTTPResponseIfNeeded(NSData *data, NSURLResponse *response, NSURLRequest *request) {
    NSString *urlStr = request.URL.absoluteString ?: response.URL.absoluteString;
    if (ShouldSkipURL(urlStr)) return data;
    return PatchSubscriptionJSON(data, urlStr);
}

// MARK: - Хуки NSURLSession (HTTP Block + Delegate)

static id hook_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *request, void (^completionHandler)(NSData *, NSURLResponse *, NSError *)) {
    NSString *urlStr = request.URL.absoluteString;
    if (ShouldSkipURL(urlStr) || !completionHandler) {
        return orig_dataTaskWithRequest(self, _cmd, request, completionHandler);
    }

    void (^wrappedHandler)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
        NSData *patched = PatchHTTPResponseIfNeeded(data, response, request);
        LogHTTPExchange(@"HTTP-BLOCK", request, response, data, patched, error);

        NSURLResponse *finalResp = response;
        if ([response isKindOfClass:[NSHTTPURLResponse class]] && IsRevenueCatCustomerInfoURL(urlStr)) {
            NSHTTPURLResponse *httpResp = (NSHTTPURLResponse *)response;
            if (httpResp.statusCode != 200) {
                finalResp = [[NSHTTPURLResponse alloc] initWithURL:httpResp.URL
                                                        statusCode:200
                                                       HTTPVersion:@"HTTP/1.1"
                                                      headerFields:httpResp.allHeaderFields];
            }
        }
        completionHandler(patched, finalResp, error);
    };

    return orig_dataTaskWithRequest(self, _cmd, request, wrappedHandler);
}

static void hook_didReceiveData(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *dataTask, NSData *data) {
    NSString *clsName = NSStringFromClass([self class]);
    NSNumber *taskKey = @(dataTask.taskIdentifier);

    [gLock lock];
    NSMutableData *buf = gTaskBuffers[taskKey];
    if (!buf) {
        buf = [NSMutableData data];
        gTaskBuffers[taskKey] = buf;
    }
    [buf appendData:data];
    IMP origIMP = [gOrigDidReceiveMap[clsName] pointerValue];
    [gLock unlock];

    NSString *urlStr = dataTask.currentRequest.URL.absoluteString ?: dataTask.originalRequest.URL.absoluteString;
    NSString *lower = [urlStr lowercaseString];
    BOOL shouldBufferOnly = (IsRevenueCatCustomerInfoURL(urlStr) ||
                             [lower containsString:@"/auth/"] ||
                             [lower containsString:@"/set-plan"] ||
                             [lower containsString:@"identify"]);

    if (!shouldBufferOnly && origIMP) {
        ((void (*)(id, SEL, NSURLSession *, NSURLSessionDataTask *, NSData *))origIMP)(self, _cmd, session, dataTask, data);
    }
}

static void hook_didComplete(id self, SEL _cmd, NSURLSession *session, NSURLSessionTask *task, NSError *error) {
    NSString *clsName = NSStringFromClass([self class]);
    NSNumber *taskKey = @(task.taskIdentifier);

    [gLock lock];
    NSData *rawData = [gTaskBuffers[taskKey] copy];
    [gTaskBuffers removeObjectForKey:taskKey];
    IMP origReceiveIMP = [gOrigDidReceiveMap[clsName] pointerValue];
    IMP origCompleteIMP = [gOrigDidCompleteMap[clsName] pointerValue];
    [gLock unlock];

    NSURLRequest *req = task.currentRequest ?: task.originalRequest;
    NSString *urlStr = req.URL.absoluteString;

    if (!ShouldSkipURL(urlStr)) {
        NSData *patched = PatchHTTPResponseIfNeeded(rawData, task.response, req);
        LogHTTPExchange(@"HTTP-DELEGATE", req, task.response, rawData, patched, error);

        NSString *lower = [urlStr lowercaseString];
        BOOL wasBufferedOnly = (IsRevenueCatCustomerInfoURL(urlStr) ||
                                [lower containsString:@"/auth/"] ||
                                [lower containsString:@"/set-plan"] ||
                                [lower containsString:@"identify"]);

        if (wasBufferedOnly && origReceiveIMP && patched.length > 0) {
            ((void (*)(id, SEL, NSURLSession *, NSURLSessionDataTask *, NSData *))origReceiveIMP)(
                self, @selector(URLSession:dataTask:didReceiveData:), session, (NSURLSessionDataTask *)task, patched
            );
        }
    }

    if (origCompleteIMP) {
        ((void (*)(id, SEL, NSURLSession *, NSURLSessionTask *, NSError *))origCompleteIMP)(self, _cmd, session, task, error);
    }
}

static void SwizzleSessionDelegateIfNeeded(id delegate) {
    if (!delegate) return;
    Class cls = object_getClass(delegate);
    NSString *clsName = NSStringFromClass(cls);

    [gLock lock];
    if ([gSwizzledDelegateClasses containsObject:clsName]) {
        [gLock unlock];
        return;
    }
    [gSwizzledDelegateClasses addObject:clsName];

    SEL selReceive = @selector(URLSession:dataTask:didReceiveData:);
    Method mReceive = class_getInstanceMethod(cls, selReceive);
    if (mReceive) {
        IMP orig = method_getImplementation(mReceive);
        gOrigDidReceiveMap[clsName] = [NSValue valueWithPointer:orig];
        method_setImplementation(mReceive, (IMP)hook_didReceiveData);
    }

    SEL selComplete = @selector(URLSession:task:didCompleteWithError:);
    Method mComplete = class_getInstanceMethod(cls, selComplete);
    if (mComplete) {
        IMP orig = method_getImplementation(mComplete);
        gOrigDidCompleteMap[clsName] = [NSValue valueWithPointer:orig];
        method_setImplementation(mComplete, (IMP)hook_didComplete);
    }
    [gLock unlock];
}

static id hook_sessionWithConfig(id self, SEL _cmd, NSURLSessionConfiguration *config, id delegate, NSOperationQueue *queue) {
    SwizzleSessionDelegateIfNeeded(delegate);
    return orig_sessionWithConfig(self, _cmd, config, delegate, queue);
}

// MARK: - Хуки WebSocket (NSURLSessionWebSocketTask)

static NSString *FormatWSMessage(NSURLSessionWebSocketMessage *message) {
    if (!message) return @"<nil>";
    if (message.type == NSURLSessionWebSocketMessageTypeString) {
        return message.string ?: @"<empty-string>";
    }
    return SafeUTF8String(message.data, 4096);
}

static id hook_wsTaskWithURL(id self, SEL _cmd, NSURL *url) {
    RebaseLog(@"[WS-CONNECT-URL] %@", url.absoluteString);
    return orig_wsTaskWithURL(self, _cmd, url);
}

static id hook_wsTaskWithRequest(id self, SEL _cmd, NSURLRequest *request) {
    RebaseLog(@"[WS-CONNECT-REQ] %@ | HEADERS: %@", request.URL.absoluteString, request.allHTTPHeaderFields);
    return orig_wsTaskWithRequest(self, _cmd, request);
}

static void hook_wsSendMessage(id self, SEL _cmd, NSURLSessionWebSocketMessage *message, void (^completionHandler)(NSError *)) {
    RebaseLog(@"[WS-SEND] %@", FormatWSMessage(message));
    orig_wsSendMessage(self, _cmd, message, completionHandler);
}

static void hook_wsReceiveMessage(id self, SEL _cmd, void (^completionHandler)(NSURLSessionWebSocketMessage *, NSError *)) {
    if (!completionHandler) {
        orig_wsReceiveMessage(self, _cmd, completionHandler);
        return;
    }
    void (^wrapped)(NSURLSessionWebSocketMessage *, NSError *) = ^(NSURLSessionWebSocketMessage *message, NSError *error) {
        if (error) {
            RebaseLog(@"[WS-RECV-ERR] %@", error.localizedDescription);
        } else {
            RebaseLog(@"[WS-RECV] %@", FormatWSMessage(message));
        }
        completionHandler(message, error);
    };
    orig_wsReceiveMessage(self, _cmd, wrapped);
}

// MARK: - Точка входа

__attribute__((constructor))
static void InitClawdAIPass(void) {
    gLock = [[NSLock alloc] init];
    gOrigDidReceiveMap = [NSMutableDictionary dictionary];
    gOrigDidCompleteMap = [NSMutableDictionary dictionary];
    gTaskBuffers = [NSMutableDictionary dictionary];
    gSwizzledDelegateClasses = [NSMutableSet set];

    RebaseLog(@"=== ClawdAI_Bypass v11 (HTTP + WS Diagnostic) загружен ===");
    ClearRevenueCatCache();

    Class sessionCls = objc_getClass("NSURLSession");

    Method mDataTask = class_getInstanceMethod(sessionCls, @selector(dataTaskWithRequest:completionHandler:));
    if (mDataTask) {
        orig_dataTaskWithRequest = (void *)method_getImplementation(mDataTask);
        method_setImplementation(mDataTask, (IMP)hook_dataTaskWithRequest);
    }

    Method mSessionCfg = class_getClassMethod(sessionCls, @selector(sessionWithConfiguration:delegate:delegateQueue:));
    if (mSessionCfg) {
        orig_sessionWithConfig = (void *)method_getImplementation(mSessionCfg);
        method_setImplementation(mSessionCfg, (IMP)hook_sessionWithConfig);
    }

    Method mWsURL = class_getInstanceMethod(sessionCls, @selector(webSocketTaskWithURL:));
    if (mWsURL) {
        orig_wsTaskWithURL = (void *)method_getImplementation(mWsURL);
        method_setImplementation(mWsURL, (IMP)hook_wsTaskWithURL);
    }

    Method mWsReq = class_getInstanceMethod(sessionCls, @selector(webSocketTaskWithRequest:));
    if (mWsReq) {
        orig_wsTaskWithRequest = (void *)method_getImplementation(mWsReq);
        method_setImplementation(mWsReq, (IMP)hook_wsTaskWithRequest);
    }

    Class wsTaskCls = objc_getClass("NSURLSessionWebSocketTask");
    if (wsTaskCls) {
        Method mSend = class_getInstanceMethod(wsTaskCls, @selector(sendMessage:completionHandler:));
        if (mSend) {
            orig_wsSendMessage = (void *)method_getImplementation(mSend);
            method_setImplementation(mSend, (IMP)hook_wsSendMessage);
        }

        Method mRecv = class_getInstanceMethod(wsTaskCls, @selector(receiveMessageWithCompletionHandler:));
        if (mRecv) {
            orig_wsReceiveMessage = (void *)method_getImplementation(mRecv);
            method_setImplementation(mRecv, (IMP)hook_wsReceiveMessage);
        }
    }
}
