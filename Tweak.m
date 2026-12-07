#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers;
static NSLock *gLock;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidReceiveMap;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidCompleteMap;

static IMP orig_dataTaskWithRequest = NULL;
static IMP orig_sessionWithConfig = NULL;
static IMP orig_wsTaskWithRequest = NULL;
static IMP orig_wsTaskWithURL = NULL;
static IMP orig_wsSendMessage = NULL;
static IMP orig_wsReceiveMessage = NULL;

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

static void LogRequestDetails(NSURLRequest *request) {
    NSString *urlStr = request.URL.absoluteString;
    if (!urlStr || ![urlStr containsString:@"ai-friend.io"]) return;

    NSString *method = request.HTTPMethod ?: @"GET";
    if (request.HTTPBody.length > 0) {
        NSString *bodyStr = [[NSString alloc] initWithData:request.HTTPBody encoding:NSUTF8StringEncoding];
        if (!bodyStr) {
            bodyStr = [NSString stringWithFormat:@"<binary %lu bytes>", (unsigned long)request.HTTPBody.length];
        }
        BypassLog(@"REQ %@ [%@] BODY -> %@", method, request.URL.path, bodyStr);
    } else if (![method isEqualToString:@"GET"]) {
        BypassLog(@"REQ %@ [%@] <no body>", method, request.URL.path);
    }
}

#pragma mark - Точечный патчинг ответов api.ai-friend.io

static NSData *PatchAIFriendJSON(NSURL *url, NSInteger statusCode, NSData *originalData) {
    NSString *urlStr = url.absoluteString;
    if (!urlStr) return originalData;
    if (![urlStr containsString:@"ai-friend.io"]) return originalData;

    NSString *path = url.path ?: urlStr;
    NSString *rawStr = originalData.length > 0 ? [[NSString alloc] initWithData:originalData encoding:NSUTF8StringEncoding] : @"<empty>";

    if ([path containsString:@"legal-documents"] || [path containsString:@"onboarding-tips"]) {
        BypassLog(@"HTTP %ld [%@]", (long)statusCode, path);
    } else {
        BypassLog(@"HTTP %ld [%@] -> %@", (long)statusCode, path, rawStr);
    }

    if (originalData.length == 0) return originalData;

    id jsonObj = [NSJSONSerialization JSONObjectWithData:originalData options:NSJSONReadingMutableContainers error:nil];
    if (![jsonObj isKindOfClass:[NSMutableDictionary class]]) return originalData;

    NSMutableDictionary *root = (NSMutableDictionary *)jsonObj;
    BOOL modified = NO;

    // 1. /api/check-auth
    if ([path containsString:@"/api/check-auth"]) {
        root[@"role"] = @"tester";
        root[@"tester_expires_on"] = @"2099-12-31T23:59:59.000000";
        modified = YES;
    }

    // 2. /api/profile
    if ([path containsString:@"/api/profile"] && ![path containsString:@"/voice"]) {
        root[@"role"] = @"tester";
        root[@"subscription"] = [@{
            @"active": @YES,
            @"status": @"active",
            @"started_at": @"2026-01-01T00:00:00.000000",
            @"ends_at": @"2099-12-31T23:59:59.000000",
            @"auto_renew": @YES,
            @"provider": @"apple",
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

    // 3. /api/streak
    if ([path containsString:@"/api/streak"]) {
        root[@"extra_tokens"] = @999999;
        modified = YES;
    }

    if (modified) {
        NSData *patchedData = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
        if (patchedData) {
            BypassLog(@"PATCHED [%@] OK", path);
            return patchedData;
        }
    }

    return originalData;
}

#pragma mark - Перехват WebSocket

static NSURLSessionWebSocketTask *hook_wsTaskWithRequest(id self, SEL _cmd, NSURLRequest *request) {
    BypassLog(@"WS CONNECT REQ -> %@ | Headers: %@", request.URL.absoluteString, request.allHTTPHeaderFields);
    return ((NSURLSessionWebSocketTask *(*)(id, SEL, NSURLRequest *))orig_wsTaskWithRequest)(self, _cmd, request);
}

static NSURLSessionWebSocketTask *hook_wsTaskWithURL(id self, SEL _cmd, NSURL *url) {
    BypassLog(@"WS CONNECT URL -> %@", url.absoluteString);
    return ((NSURLSessionWebSocketTask *(*)(id, SEL, NSURL *))orig_wsTaskWithURL)(self, _cmd, url);
}

static void hook_wsSendMessage(id self, SEL _cmd, NSURLSessionWebSocketMessage *message, void (^completionHandler)(NSError *)) {
    if (message.type == NSURLSessionWebSocketMessageTypeString) {
        BypassLog(@"WS SEND STR -> %@", message.string);
    } else {
        BypassLog(@"WS SEND BIN -> %lu bytes", (unsigned long)message.data.length);
    }
    ((void (*)(id, SEL, id, id))orig_wsSendMessage)(self, _cmd, message, completionHandler);
}

static void hook_wsReceiveMessage(id self, SEL _cmd, void (^completionHandler)(NSURLSessionWebSocketMessage *, NSError *)) {
    if (completionHandler) {
        void (^wrapped)(NSURLSessionWebSocketMessage *, NSError *) = ^(NSURLSessionWebSocketMessage *msg, NSError *err) {
            if (err) {
                BypassLog(@"WS RECV ERR -> %@", err.localizedDescription);
            } else if (msg.type == NSURLSessionWebSocketMessageTypeString) {
                BypassLog(@"WS RECV STR -> %@", msg.string);
            } else {
                BypassLog(@"WS RECV BIN -> %lu bytes", (unsigned long)msg.data.length);
            }
            completionHandler(msg, err);
        };
        ((void (*)(id, SEL, id))orig_wsReceiveMessage)(self, _cmd, wrapped);
        return;
    }
    ((void (*)(id, SEL, id))orig_wsReceiveMessage)(self, _cmd, completionHandler);
}

#pragma mark - Перехват HTTP NSURLSession и Delegates

static NSURLSessionDataTask *hook_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *request, void (^completionHandler)(NSData *, NSURLResponse *, NSError *)) {
    NSURL *url = request.URL;
    LogRequestDetails(request);

    if (completionHandler) {
        void (^wrappedHandler)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger code = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSData *finalData = PatchAIFriendJSON(url, code, data);
            completionHandler(finalData, response, error);
        };
        return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest)(self, _cmd, request, wrappedHandler);
    }

    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest)(self, _cmd, request, completionHandler);
}

static void hook_didReceiveData(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *dataTask, NSData *data) {
    NSString *urlStr = dataTask.currentRequest.URL.absoluteString ?: dataTask.originalRequest.URL.absoluteString;
    if (urlStr && [urlStr containsString:@"ai-friend.io"]) {
        [gLock lock];
        NSNumber *taskKey = @(dataTask.taskIdentifier);
        NSMutableData *buffer = gTaskBuffers[taskKey];
        if (!buffer) {
            buffer = [NSMutableData data];
            gTaskBuffers[taskKey] = buffer;
            LogRequestDetails(dataTask.currentRequest ?: dataTask.originalRequest);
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

    if (urlStr && [urlStr containsString:@"ai-friend.io"]) {
        [gLock lock];
        NSNumber *taskKey = @(dataTask.taskIdentifier);
        NSMutableData *buffer = gTaskBuffers[taskKey];
        [gTaskBuffers removeObjectForKey:taskKey];
        [gLock unlock];

        NSInteger code = [dataTask.response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)dataTask.response).statusCode : 0;
        NSData *patchedData = PatchAIFriendJSON(url, code, buffer);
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

    BypassLog(@"=== AIFriend_Bypass v5 Loaded ===");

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

    // Хуки WebSocket на NSURLSession
    Method mWsReq = class_getInstanceMethod(sessionClass, @selector(webSocketTaskWithRequest:));
    if (mWsReq) {
        orig_wsTaskWithRequest = method_getImplementation(mWsReq);
        method_setImplementation(mWsReq, (IMP)hook_wsTaskWithRequest);
    }
    Method mWsUrl = class_getInstanceMethod(sessionClass, @selector(webSocketTaskWithURL:));
    if (mWsUrl) {
        orig_wsTaskWithURL = method_getImplementation(mWsUrl);
        method_setImplementation(mWsUrl, (IMP)hook_wsTaskWithURL);
    }

    // Хуки отправки/приёма сообщений WebSocket
    Class wsTaskClass = objc_getClass("__NSURLSessionWebSocketTask") ?: objc_getClass("NSURLSessionWebSocketTask");
    if (wsTaskClass) {
        Method mSend = class_getInstanceMethod(wsTaskClass, @selector(sendMessage:completionHandler:));
        if (mSend) {
            orig_wsSendMessage = method_getImplementation(mSend);
            method_setImplementation(mSend, (IMP)hook_wsSendMessage);
        }
        Method mRecv = class_getInstanceMethod(wsTaskClass, @selector(receiveMessageWithCompletionHandler:));
        if (mRecv) {
            orig_wsReceiveMessage = method_getImplementation(mRecv);
            method_setImplementation(mRecv, (IMP)hook_wsReceiveMessage);
        }
    }
}
