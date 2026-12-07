#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers;
static NSLock *gLock;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidReceiveMap;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidCompleteMap;

static IMP orig_dataTaskWithRequest = NULL;
static IMP orig_sessionWithConfig = NULL;

#pragma mark - Логирование

static void BypassLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void BypassLog(NSString *format, ...) {
    static NSString *logPath = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        if (paths.firstObject) {
            logPath = [paths.firstObject stringByAppendingPathComponent:@"aifriend_bypass.log"];
        }
    });
    if (!logPath) return;

    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];

    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:data];
        [fh closeFile];
    } else {
        [line writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

#pragma mark - Патчинг и логирование всех ответов

static NSData *ProcessNetworkResponse(NSURL *url, NSInteger statusCode, NSData *originalData) {
    NSString *urlStr = url.absoluteString;
    if (!urlStr) return originalData;

    NSString *path = url.path ?: urlStr;
    NSString *rawBody = originalData.length > 0
        ? [[NSString alloc] initWithData:originalData encoding:NSUTF8StringEncoding]
        : @"<empty>";

    // Логируем все ответы, кроме длинного повторного /api/profile
    if (![path isEqualToString:@"/api/profile"]) {
        BypassLog(@"RESP [%ld] %@ -> %@", (long)statusCode, urlStr, rawBody ?: @"<binary>");
    }

    if (originalData.length == 0) return originalData;

    id jsonObj = [NSJSONSerialization JSONObjectWithData:originalData options:NSJSONReadingMutableContainers error:nil];
    if (![jsonObj isKindOfClass:[NSMutableDictionary class]]) return originalData;

    NSMutableDictionary *root = (NSMutableDictionary *)jsonObj;
    BOOL modified = NO;

    // 1. /api/check-auth
    if ([path containsString:@"/api/check-auth"]) {
        root[@"role"] = @"admin";
        root[@"tester_expires_on"] = @"2099-12-31T23:59:59.000000";
        modified = YES;
    }

    // 2. /v1/subscriptions/status (новый найденный эндпоинт)
    if ([path containsString:@"/subscriptions/status"]) {
        root[@"active"] = @YES;
        root[@"has_active_subscription"] = @YES;
        root[@"hasActiveSubscription"] = @YES;
        root[@"hasActiveSubscriptions"] = @YES;
        root[@"is_active"] = @YES;
        root[@"status"] = @"active";
        root[@"provider"] = @"app_store";
        root[@"started_at"] = @"2026-01-01T00:00:00.000000";
        root[@"ends_at"] = @"2099-12-31T23:59:59.000000";
        root[@"expires_at"] = @"2099-12-31T23:59:59.000000";
        root[@"auto_renew"] = @YES;
        root[@"days_left"] = @9999;
        modified = YES;
    }

    // 3. /api/profile
    if ([path containsString:@"/api/profile"] && ![path containsString:@"/voice"]) {
        root[@"role"] = @"admin";
        root[@"subscription"] = [@{
            @"active": @YES,
            @"status": @"active",
            @"started_at": @"2026-01-01T00:00:00.000000",
            @"ends_at": @"2099-12-31T23:59:59.000000",
            @"auto_renew": @YES,
            @"provider": @"app_store",
            @"days_left": @9999
        } mutableCopy];

        root[@"chars_remaining"] = @999999;
        root[@"char_limit"] = @999999;
        root[@"extra_tokens"] = @999999;
        root[@"bonus_points"] = @99999;
        root[@"tokens_frozen"] = @NO;
        root[@"can_purchase_tokens"] = @YES;

        if ([root[@"token_usage"] isKindOfClass:[NSMutableDictionary class]]) {
            NSMutableDictionary *tu = root[@"token_usage"];
            tu[@"used_tokens"] = @0;
            tu[@"limit_tokens"] = @999999;
        }

        if ([root[@"monthly_usage"] isKindOfClass:[NSMutableDictionary class]]) {
            NSMutableDictionary *mu = root[@"monthly_usage"];
            mu[@"month_key"] = @"2026-12";
            mu[@"used_tokens"] = @0;
            mu[@"total_pool"] = @999999;
            mu[@"rollover_tokens"] = @999999;
            mu[@"usage_percent"] = @0.0;
        }

        if ([root[@"subscription_plan"] isKindOfClass:[NSMutableDictionary class]]) {
            NSMutableDictionary *sp = root[@"subscription_plan"];
            sp[@"daily_token_limit"] = @999999;
            sp[@"daily_char_limit"] = @999999;
        }

        modified = YES;
    }

    if (modified) {
        NSData *patchedData = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
        if (patchedData) {
            if (![path isEqualToString:@"/api/profile"]) {
                BypassLog(@"PATCHED [%@] -> %@", urlStr, [[NSString alloc] initWithData:patchedData encoding:NSUTF8StringEncoding]);
            }
            return patchedData;
        }
    }

    return originalData;
}

#pragma mark - Перехват HTTP NSURLSession

static NSURLSessionDataTask *hook_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *request, void (^completionHandler)(NSData *, NSURLResponse *, NSError *)) {
    NSURL *url = request.URL;
    if (url.absoluteString && ![url.path isEqualToString:@"/api/profile"]) {
        NSString *body = request.HTTPBody ? [[NSString alloc] initWithData:request.HTTPBody encoding:NSUTF8StringEncoding] : @"<empty>";
        BypassLog(@"REQ %@ %@ | Body: %@", request.HTTPMethod, url.absoluteString, body);
    }

    if (completionHandler) {
        void (^wrappedHandler)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger code = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSData *finalData = ProcessNetworkResponse(url, code, data);
            completionHandler(finalData, response, error);
        };
        return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest)(self, _cmd, request, wrappedHandler);
    }

    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest)(self, _cmd, request, completionHandler);
}

static void hook_didReceiveData(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *dataTask, NSData *data) {
    NSString *urlStr = dataTask.currentRequest.URL.absoluteString ?: dataTask.originalRequest.URL.absoluteString;
    if (urlStr) {
        [gLock lock];
        NSNumber *taskKey = @(dataTask.taskIdentifier);
        NSMutableData *buffer = gTaskBuffers[taskKey];
        if (!buffer) {
            buffer = [NSMutableData data];
            gTaskBuffers[taskKey] = buffer;
        }
        [buffer appendData:data];
        [gLock unlock];
        return;
    }

    NSValue *clsKey = [NSValue valueWithPointer:(__bridge const void *)object_getClass(self)];
    IMP orig = (IMP)[gOrigDidReceiveMap[clsKey] pointerValue];
    if (orig) ((void (*)(id, SEL, id, id, id))orig)(self, _cmd, session, dataTask, data);
}

static void hook_didComplete(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *dataTask, NSError *error) {
    NSURL *url = dataTask.currentRequest.URL ?: dataTask.originalRequest.URL;
    NSString *urlStr = url.absoluteString;
    NSValue *clsKey = [NSValue valueWithPointer:(__bridge const void *)object_getClass(self)];

    if (urlStr) {
        [gLock lock];
        NSNumber *taskKey = @(dataTask.taskIdentifier);
        NSMutableData *buffer = gTaskBuffers[taskKey];
        [gTaskBuffers removeObjectForKey:taskKey];
        [gLock unlock];

        NSInteger code = [dataTask.response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)dataTask.response).statusCode : 0;
        NSData *patchedData = ProcessNetworkResponse(url, code, buffer);
        IMP origReceive = (IMP)[gOrigDidReceiveMap[clsKey] pointerValue];
        if (origReceive && patchedData) {
            ((void (*)(id, SEL, id, id, id))origReceive)(self, @selector(URLSession:dataTask:didReceiveData:), session, dataTask, patchedData);
        }
    }

    IMP origComplete = (IMP)[gOrigDidCompleteMap[clsKey] pointerValue];
    if (origComplete) ((void (*)(id, SEL, id, id, id))origComplete)(self, _cmd, session, dataTask, error);
}

static NSURLSession *hook_sessionWithConfig(id self, SEL _cmd, NSURLSessionConfiguration *config, id delegate, NSOperationQueue *queue) {
    if (delegate) {
        Class delClass = object_getClass(delegate);
        NSValue *clsKey = [NSValue valueWithPointer:(__bridge const void *)delClass];

        [gLock lock];
        if (!gOrigDidReceiveMap[clsKey]) {
            Method mReceive = class_getInstanceMethod(delClass, @selector(URLSession:dataTask:didReceiveData:));
            if (mReceive) {
                gOrigDidReceiveMap[clsKey] = [NSValue valueWithPointer:(void *)method_getImplementation(mReceive)];
                method_setImplementation(mReceive, (IMP)hook_didReceiveData);
            }
        }
        if (!gOrigDidCompleteMap[clsKey]) {
            Method mComplete = class_getInstanceMethod(delClass, @selector(URLSession:task:didCompleteWithError:));
            if (mComplete) {
                gOrigDidCompleteMap[clsKey] = [NSValue valueWithPointer:(void *)method_getImplementation(mComplete)];
                method_setImplementation(mComplete, (IMP)hook_didComplete);
            }
        }
        [gLock unlock];
    }
    return ((NSURLSession *(*)(id, SEL, id, id, id))orig_sessionWithConfig)(self, _cmd, config, delegate, queue);
}

#pragma mark - Инициализация

__attribute__((constructor))
static void InitAIFriendBypass(void) {
    gTaskBuffers = [NSMutableDictionary new];
    gLock = [NSLock new];
    gOrigDidReceiveMap = [NSMutableDictionary new];
    gOrigDidCompleteMap = [NSMutableDictionary new];

    BypassLog(@"=== AIFriend_Bypass v9 Loaded ===");

    Method mSessionConfig = class_getClassMethod(objc_getClass("NSURLSession"), @selector(sessionWithConfiguration:delegate:delegateQueue:));
    if (mSessionConfig) {
        orig_sessionWithConfig = method_getImplementation(mSessionConfig);
        method_setImplementation(mSessionConfig, (IMP)hook_sessionWithConfig);
    }

    Class sessionClass = objc_getClass("__NSURLSessionLocal") ?: objc_getClass("NSURLSession");
    Method mDataTask = class_getInstanceMethod(sessionClass, @selector(dataTaskWithRequest:completionHandler:));
    if (mDataTask) {
        orig_dataTaskWithRequest = method_getImplementation(mDataTask);
        method_setImplementation(mDataTask, (IMP)hook_dataTaskWithRequest);
    }
}
