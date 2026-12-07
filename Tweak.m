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

static void WriteFileInDocs(NSString *filename, NSString *text, BOOL append) {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (!paths.firstObject) return;
    NSString *fullPath = [paths.firstObject stringByAppendingPathComponent:filename];
    if (append) {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:fullPath];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
            return;
        }
    }
    [text writeToFile:fullPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void BypassLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void BypassLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
    WriteFileInDocs(@"aifriend_bypass.log", line, YES);
}

static void DumpNetworkClassesAndChatCode(void) {
    NSMutableString *report = [NSMutableString string];
    [report appendString:@"=== NATIVE NETWORK / WS / RTC CLASSES ===\n"];

    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    NSArray *filters = @[@"Socket", @"RTC", @"LiveKit", @"Expo", @"Fetch", @"WebSocket", @"OpenIap", @"Stream"];
    for (unsigned int i = 0; i < count; i++) {
        NSString *name = NSStringFromClass(classes[i]);
        for (NSString *f in filters) {
            if ([name rangeOfString:f options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [report appendFormat:@"  %@\n", name];
                break;
            }
        }
    }
    if (classes) free(classes);

    [report appendString:@"\n=== HERMES BUNDLE CONTEXT: CHAT & VOICE ===\n"];
    NSString *bundlePath = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"main.jsbundle"];
    NSData *data = [NSData dataWithContentsOfFile:bundlePath options:NSDataReadingMappedIfSafe error:nil];
    if (data.length > 0) {
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        size_t total = data.length;
        NSArray *targets = @[@"/api/chat/messages", @"/ws/voice", @"subscriptions/status", @"subscriptions/entitlements", @"bind-user"];

        size_t i = 0;
        while (i < total) {
            size_t start = i;
            while (i < total && bytes[i] >= 32 && bytes[i] <= 126) i++;
            size_t len = i - start;
            if (len >= 64) {
                NSString *chunk = [[NSString alloc] initWithBytes:(bytes + start) length:len encoding:NSASCIIStringEncoding];
                if (chunk) {
                    for (NSString *t in targets) {
                        NSRange r = [chunk rangeOfString:t];
                        while (r.location != NSNotFound) {
                            NSUInteger s = r.location > 250 ? r.location - 250 : 0;
                            NSUInteger e = MIN(chunk.length, r.location + r.length + 350);
                            [report appendFormat:@"\n[%@]\n%@\n", t, [chunk substringWithRange:NSMakeRange(s, e - s)]];
                            NSUInteger next = r.location + r.length;
                            r = [chunk rangeOfString:t options:0 range:NSMakeRange(next, chunk.length - next)];
                        }
                    }
                }
            }
            i++;
        }
    }

    WriteFileInDocs(@"aifriend_chat_code.log", report, NO);
    BypassLog(@"Saved aifriend_chat_code.log (%lu bytes)", (unsigned long)report.length);
}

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
    BypassLog(@"REQ [%@] %@ %@ | Body: %@", tag, request.HTTPMethod ?: @"GET", url.absoluteString, body ?: @"<binary>");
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

    BypassLog(@"=== AIFriend_Bypass v19 Loaded ===");

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        DumpNetworkClassesAndChatCode();
    });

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
