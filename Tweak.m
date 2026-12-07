#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers;
static NSLock *gLock;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidReceiveMap;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidCompleteMap;

static IMP orig_dataTaskWithRequest_block = NULL;
static IMP orig_dataTaskWithRequest_delegate = NULL;
static IMP orig_wsTaskWithRequest = NULL;
static IMP orig_wsTaskWithURL = NULL;
static IMP orig_sessionWithConfig = NULL;
static IMP orig_wsConnect = NULL;
static IMP orig_wsSend = NULL;

static void BypassLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void BypassLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (!paths.firstObject) return;
    NSString *logPath = [paths.firstObject stringByAppendingPathComponent:@"aifriend_bypass.log"];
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

static void DumpMethodsForClass(const char *clsName) {
    Class cls = objc_getClass(clsName);
    if (!cls) {
        BypassLog(@"CLASS_DUMP: %s not found", clsName);
        return;
    }
    unsigned int mCount = 0;
    Method *methods = class_copyMethodList(cls, &mCount);
    NSMutableArray *names = [NSMutableArray array];
    for (unsigned int i = 0; i < mCount; i++) {
        [names addObject:NSStringFromSelector(method_getName(methods[i]))];
    }
    if (methods) free(methods);
    BypassLog(@"CLASS_DUMP %s (%u): %@", clsName, mCount, [names componentsJoinedByString:@", "]);
}

#pragma mark - Перехват RCTWebSocketModule (/ws/voice)

static void hook_wsConnect(id self, SEL _cmd, NSURL *URL, NSArray *protocols, NSDictionary *options, NSNumber *socketID) {
    BypassLog(@"WS_CONNECT [id=%@] URL=%@ | protocols=%@ | options=%@", socketID, URL.absoluteString, protocols, options);
    if (orig_wsConnect) {
        ((void (*)(id, SEL, id, id, id, id))orig_wsConnect)(self, _cmd, URL, protocols, options, socketID);
    }
}

static void hook_wsSend(id self, SEL _cmd, NSString *message, NSNumber *socketID) {
    BypassLog(@"WS_SEND [id=%@] %@", socketID, message);
    if (orig_wsSend) {
        ((void (*)(id, SEL, id, id))orig_wsSend)(self, _cmd, message, socketID);
    }
}

#pragma mark - Перехват HTTP & WebSocket NSURLSession

static BOOL IsNoisyPollingPath(NSString *path) {
    if (!path) return NO;
    return [path isEqualToString:@"/api/streak"] ||
           [path isEqualToString:@"/api/awareness/state"] ||
           [path isEqualToString:@"/api/profile"];
}

static void LogOutgoingRequest(NSURLRequest *request, NSString *tag) {
    NSURL *url = request.URL;
    if (!url.absoluteString) return;
    NSString *path = url.path ?: @"";
    if (IsNoisyPollingPath(path)) return;

    NSString *body = request.HTTPBody
        ? [[NSString alloc] initWithData:request.HTTPBody encoding:NSUTF8StringEncoding]
        : @"<empty>";
    BypassLog(@"REQ [%@] %@ %@ | Headers: %@ | Body: %@",
              tag,
              request.HTTPMethod ?: @"GET",
              url.absoluteString,
              request.allHTTPHeaderFields ?: @{},
              body ?: @"<binary>");
}

static NSData *ProcessNetworkResponse(NSURL *url, NSInteger statusCode, NSData *originalData, NSError *error) {
    NSString *urlStr = url.absoluteString;
    if (!urlStr) return originalData;
    NSString *path = url.path ?: urlStr;

    if (!IsNoisyPollingPath(path)) {
        NSString *rawBody = originalData.length > 0
            ? [[NSString alloc] initWithData:originalData encoding:NSUTF8StringEncoding]
            : @"<empty>";
        BypassLog(@"RESP [%ld] %@ -> %@", (long)statusCode, urlStr, rawBody ?: @"<binary>");
    }

    if (originalData.length == 0) return originalData;
    id jsonObj = [NSJSONSerialization JSONObjectWithData:originalData options:NSJSONReadingMutableContainers error:nil];
    if (![jsonObj isKindOfClass:[NSMutableDictionary class]]) return originalData;

    NSMutableDictionary *root = (NSMutableDictionary *)jsonObj;
    BOOL modified = NO;

    if ([path containsString:@"check-auth"]) {
        root[@"role"] = @"admin";
        root[@"tester_expires_on"] = @"2099-12-31T23:59:59.000000";
        modified = YES;
    }

    if ([path containsString:@"subscriptions/status"] || [path containsString:@"subscriptions/entitlements"]) {
        root[@"active"] = @YES;
        root[@"is_active"] = @YES;
        root[@"has_active_subscription"] = @YES;
        root[@"hasActiveSubscription"] = @YES;
        root[@"status"] = @"active";
        root[@"ends_at"] = @"2099-12-31T23:59:59.000000";
        root[@"expires_at"] = @"2099-12-31T23:59:59.000000";
        root[@"days_left"] = @9999;
        modified = YES;
    }

    if ([path containsString:@"/api/profile"] && ![path containsString:@"/voice"]) {
        root[@"role"] = @"admin";
        root[@"is_pro"] = @YES;
        root[@"has_active_subscription"] = @YES;
        root[@"subscription_active"] = @YES;
        root[@"voice_enabled"] = @YES;
        root[@"can_use_voice"] = @YES;
        root[@"chars_remaining"] = @999999;
        root[@"char_limit"] = @999999;
        root[@"extra_tokens"] = @999999;

        NSMutableDictionary *sub = [root[@"subscription"] isKindOfClass:[NSMutableDictionary class]]
            ? root[@"subscription"] : [NSMutableDictionary new];
        sub[@"active"] = @YES;
        sub[@"is_active"] = @YES;
        sub[@"status"] = @"active";
        sub[@"ends_at"] = @"2099-12-31T23:59:59.000000";
        sub[@"days_left"] = @9999;
        root[@"subscription"] = sub;
        modified = YES;
    }

    if (modified) {
        NSData *patched = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
        if (patched) return patched;
    }
    return originalData;
}

static NSURLSessionDataTask *hook_dataTaskWithRequest_block(id self, SEL _cmd, NSURLRequest *request, void (^completionHandler)(NSData *, NSURLResponse *, NSError *)) {
    LogOutgoingRequest(request, @"BLOCK");
    NSURL *url = request.URL;
    if (completionHandler) {
        void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger code = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            completionHandler(ProcessNetworkResponse(url, code, data, error), response, error);
        };
        return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest_block)(self, _cmd, request, wrapped);
    }
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest_block)(self, _cmd, request, completionHandler);
}

static NSURLSessionDataTask *hook_dataTaskWithRequest_delegate(id self, SEL _cmd, NSURLRequest *request) {
    LogOutgoingRequest(request, @"DELEGATE");
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *))orig_dataTaskWithRequest_delegate)(self, _cmd, request);
}

static id hook_wsTaskWithRequest(id self, SEL _cmd, NSURLRequest *request) {
    LogOutgoingRequest(request, @"WS-TASK");
    return ((id (*)(id, SEL, NSURLRequest *))orig_wsTaskWithRequest)(self, _cmd, request);
}

static id hook_wsTaskWithURL(id self, SEL _cmd, NSURL *url) {
    BypassLog(@"REQ [WS-URL] %@", url.absoluteString);
    return ((id (*)(id, SEL, NSURL *))orig_wsTaskWithURL)(self, _cmd, url);
}

static void hook_didReceiveData(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *dataTask, NSData *data) {
    if (dataTask.currentRequest.URL || dataTask.originalRequest.URL) {
        [gLock lock];
        NSNumber *k = @(dataTask.taskIdentifier);
        NSMutableData *buf = gTaskBuffers[k] ?: [NSMutableData data];
        gTaskBuffers[k] = buf;
        [buf appendData:data];
        [gLock unlock];
        return;
    }
    NSValue *clsKey = [NSValue valueWithPointer:(__bridge const void *)object_getClass(self)];
    IMP orig = (IMP)[gOrigDidReceiveMap[clsKey] pointerValue];
    if (orig) ((void (*)(id, SEL, id, id, id))orig)(self, _cmd, session, dataTask, data);
}

static void hook_didComplete(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *dataTask, NSError *error) {
    NSURL *url = dataTask.currentRequest.URL ?: dataTask.originalRequest.URL;
    NSValue *clsKey = [NSValue valueWithPointer:(__bridge const void *)object_getClass(self)];
    if (url) {
        [gLock lock];
        NSNumber *k = @(dataTask.taskIdentifier);
        NSMutableData *buf = gTaskBuffers[k];
        [gTaskBuffers removeObjectForKey:k];
        [gLock unlock];

        NSInteger code = [dataTask.response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)dataTask.response).statusCode : 0;
        NSData *patched = ProcessNetworkResponse(url, code, buf, error);
        IMP origRec = (IMP)[gOrigDidReceiveMap[clsKey] pointerValue];
        if (origRec && patched) {
            ((void (*)(id, SEL, id, id, id))origRec)(self, @selector(URLSession:dataTask:didReceiveData:), session, dataTask, patched);
        }
    }
    IMP origComp = (IMP)[gOrigDidCompleteMap[clsKey] pointerValue];
    if (origComp) ((void (*)(id, SEL, id, id, id))origComp)(self, _cmd, session, dataTask, error);
}

static NSURLSession *hook_sessionWithConfig(id self, SEL _cmd, NSURLSessionConfiguration *config, id delegate, NSOperationQueue *queue) {
    if (delegate) {
        Class delClass = object_getClass(delegate);
        NSValue *clsKey = [NSValue valueWithPointer:(__bridge const void *)delClass];
        [gLock lock];
        if (!gOrigDidReceiveMap[clsKey]) {
            Method mR = class_getInstanceMethod(delClass, @selector(URLSession:dataTask:didReceiveData:));
            if (mR) {
                gOrigDidReceiveMap[clsKey] = [NSValue valueWithPointer:(void *)method_getImplementation(mR)];
                method_setImplementation(mR, (IMP)hook_didReceiveData);
            }
        }
        if (!gOrigDidCompleteMap[clsKey]) {
            Method mC = class_getInstanceMethod(delClass, @selector(URLSession:task:didCompleteWithError:));
            if (mC) {
                gOrigDidCompleteMap[clsKey] = [NSValue valueWithPointer:(void *)method_getImplementation(mC)];
                method_setImplementation(mC, (IMP)hook_didComplete);
            }
        }
        [gLock unlock];
    }
    return ((NSURLSession *(*)(id, SEL, id, id, id))orig_sessionWithConfig)(self, _cmd, config, delegate, queue);
}

__attribute__((constructor))
static void InitAIFriendBypass(void) {
    gTaskBuffers = [NSMutableDictionary new];
    gLock = [NSLock new];
    gOrigDidReceiveMap = [NSMutableDictionary new];
    gOrigDidCompleteMap = [NSMutableDictionary new];

    BypassLog(@"=== AIFriend_Bypass v20 (RCTWebSocket + ExpoFetch/ExpoIap Inspector) Loaded ===");

    DumpMethodsForClass("ExpoIap.ExpoIapModule");
    DumpMethodsForClass("Expo.ExpoFetchModule");

    Class wsCls = objc_getClass("RCTWebSocketModule");
    if (wsCls) {
        Method mConn = class_getInstanceMethod(wsCls, @selector(connect:protocols:options:socketID:));
        if (mConn) {
            orig_wsConnect = method_getImplementation(mConn);
            method_setImplementation(mConn, (IMP)hook_wsConnect);
        }
        Method mSend = class_getInstanceMethod(wsCls, @selector(send:forSocketID:));
        if (mSend) {
            orig_wsSend = method_getImplementation(mSend);
            method_setImplementation(mSend, (IMP)hook_wsSend);
        }
    }

    Method mSessionConfig = class_getClassMethod(objc_getClass("NSURLSession"), @selector(sessionWithConfiguration:delegate:delegateQueue:));
    if (mSessionConfig) {
        orig_sessionWithConfig = method_getImplementation(mSessionConfig);
        method_setImplementation(mSessionConfig, (IMP)hook_sessionWithConfig);
    }

    Class sessionClass = objc_getClass("__NSURLSessionLocal") ?: objc_getClass("NSURLSession");
    Method mDataTaskBlock = class_getInstanceMethod(sessionClass, @selector(dataTaskWithRequest:completionHandler:));
    if (mDataTaskBlock) {
        orig_dataTaskWithRequest_block = method_getImplementation(mDataTaskBlock);
        method_setImplementation(mDataTaskBlock, (IMP)hook_dataTaskWithRequest_block);
    }
    Method mDataTaskDel = class_getInstanceMethod(sessionClass, @selector(dataTaskWithRequest:));
    if (mDataTaskDel) {
        orig_dataTaskWithRequest_delegate = method_getImplementation(mDataTaskDel);
        method_setImplementation(mDataTaskDel, (IMP)hook_dataTaskWithRequest_delegate);
    }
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
}
