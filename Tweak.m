#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <string.h>

static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers;
static NSLock *gLock;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidReceiveMap;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidCompleteMap;

static IMP orig_dataTaskWithRequest_block = NULL;
static IMP orig_dataTaskWithRequest_delegate = NULL;
static IMP orig_wsTaskWithRequest = NULL;
static IMP orig_wsTaskWithURL = NULL;
static IMP orig_sessionWithConfig = NULL;

#pragma mark - Логирование

static void WriteToLogFile(NSString *filename, NSString *line) {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (!paths.firstObject) return;
    NSString *logPath = [paths.firstObject stringByAppendingPathComponent:filename];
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

static void BypassLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void BypassLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
    WriteToLogFile(@"aifriend_bypass.log", line);
}

#pragma mark - Дамп классов, методов и строк приложения (Runtime + Mach-O)

static BOOL MatchesKeyword(NSString *str) {
    if (str.length == 0) return NO;
    NSString *low = [str lowercaseString];
    NSArray<NSString *> *keywords = @[
        @"subscrip", @"entitle", @"store", @"purchas", @"iap", @"receipt",
        @"premium", @"voice", @"chat", @"session", @"socket", @"livekit",
        @"webrtc", @"profile", @"auth", @"billing", @"plan", @"tier",
        @"active", @"access", @"token", @"member", @"manager", @"service"
    ];
    for (NSString *kw in keywords) {
        if ([low containsString:kw]) return YES;
    }
    return NO;
}

static void DumpAppClassesAndStrings(void) {
    NSMutableString *dump = [NSMutableString string];
    [dump appendFormat:@"=== AIFriend Runtime & Mach-O Dump (%@) ===\n\n", [NSDate date]];

    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    const char *mainExec = [[[NSBundle mainBundle] executablePath] UTF8String];

    // 1. Сканируем все Objective-C и Swift классы из главного бандла приложения
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    [dump appendFormat:@"Total loaded classes: %u\n\n--- APP CLASSES & METHODS ---\n", classCount];

    for (unsigned int i = 0; i < classCount; i++) {
        Class cls = classes[i];
        const char *imgName = class_getImageName(cls);
        if (!imgName) continue;

        NSString *imgStr = [NSString stringWithUTF8String:imgName];
        // Берём только классы из самого приложения и его встроенных фреймворков
        if (![imgStr hasPrefix:bundlePath]) continue;

        NSString *clsName = NSStringFromClass(cls);
        // Пропускаем стандартные системные обертки SwiftUI/UIKit если имя не содержит ключевых слов
        BOOL classInteresting = MatchesKeyword(clsName);

        NSMutableArray<NSString *> *interestingProps = [NSMutableArray array];
        unsigned int propCount = 0;
        objc_property_t *props = class_copyPropertyList(cls, &propCount);
        for (unsigned int p = 0; p < propCount; p++) {
            NSString *pName = [NSString stringWithUTF8String:property_getName(props[p])];
            if (classInteresting || MatchesKeyword(pName)) {
                const char *attrs = property_getAttributes(props[p]);
                [interestingProps addObject:[NSString stringWithFormat:@"  @property %@ (%s)", pName, attrs ? attrs : ""]];
            }
        }
        if (props) free(props);

        NSMutableArray<NSString *> *interestingMethods = [NSMutableArray array];
        unsigned int methCount = 0;
        Method *methods = class_copyMethodList(cls, &methCount);
        for (unsigned int m = 0; m < methCount; m++) {
            NSString *mName = NSStringFromSelector(method_getName(methods[m]));
            if (classInteresting || MatchesKeyword(mName)) {
                const char *typeEnc = method_getTypeEncoding(methods[m]);
                [interestingMethods addObject:[NSString stringWithFormat:@"  - %@ [%s]", mName, typeEnc ? typeEnc : ""]];
            }
        }
        if (methods) free(methods);

        // Также проверяем метакласс (методы класса +)
        Class metaCls = object_getClass(cls);
        unsigned int metaMethCount = 0;
        Method *metaMethods = class_copyMethodList(metaCls, &metaMethCount);
        for (unsigned int m = 0; m < metaMethCount; m++) {
            NSString *mName = NSStringFromSelector(method_getName(metaMethods[m]));
            if (classInteresting || MatchesKeyword(mName)) {
                const char *typeEnc = method_getTypeEncoding(metaMethods[m]);
                [interestingMethods addObject:[NSString stringWithFormat:@"  + %@ [%s]", mName, typeEnc ? typeEnc : ""]];
            }
        }
        if (metaMethods) free(metaMethods);

        if (classInteresting || interestingProps.count > 0 || interestingMethods.count > 0) {
            [dump appendFormat:@"\n[Class] %@ (in %@)\n", clsName, [imgStr lastPathComponent]];
            for (NSString *pr in interestingProps) [dump appendFormat:@"%@\n", pr];
            for (NSString *me in interestingMethods) [dump appendFormat:@"%@\n", me];
        }
    }
    if (classes) free(classes);

    // 2. Извлекаем строки (__TEXT, __cstring) из главного бинарника (URL-пути, ключи подписки, ошибки)
    [dump appendString:@"\n--- INTERESTING C-STRINGS IN MAIN BINARY ---\n"];
    uint32_t imgCount = _dyld_image_count();
    for (uint32_t idx = 0; idx < imgCount; idx++) {
        const char *name = _dyld_get_image_name(idx);
        if (!name || !mainExec || strcmp(name, mainExec) != 0) continue;

        const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(idx);
        intptr_t slide = _dyld_get_image_vmaddr_slide(idx);

        uintptr_t cur = (uintptr_t)header + sizeof(struct mach_header_64);
        for (uint32_t c = 0; c < header->ncmds; c++) {
            const struct load_command *lc = (const struct load_command *)cur;
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)cur;
                if (strcmp(seg->segname, SEG_TEXT) == 0) {
                    const struct section_64 *sect = (const struct section_64 *)(cur + sizeof(struct segment_command_64));
                    for (uint32_t s = 0; s < seg->nsects; s++) {
                        if (strcmp(sect[s].sectname, "__cstring") == 0) {
                            const char *strStart = (const char *)(sect[s].addr + slide);
                            const char *strEnd = strStart + sect[s].size;
                            const char *ptr = strStart;
                            while (ptr < strEnd) {
                                size_t len = strnlen(ptr, strEnd - ptr);
                                if (len >= 4 && len <= 220) {
                                    NSString *ns = [[NSString alloc] initWithBytes:ptr length:len encoding:NSUTF8StringEncoding];
                                    if (ns && ([ns containsString:@"/api"] ||
                                               [ns containsString:@"ws://"] ||
                                               [ns containsString:@"wss://"] ||
                                               [ns containsString:@"http"] ||
                                               [ns containsString:@"subscrip"] ||
                                               [ns containsString:@"Подписка"] ||
                                               [ns containsString:@"active"] ||
                                               [ns containsString:@"entitlement"] ||
                                               [ns containsString:@"voice"] ||
                                               [ns containsString:@"livekit"])) {
                                        [dump appendFormat:@"  \"%@\"\n", ns];
                                    }
                                }
                                ptr += len + 1;
                            }
                        }
                    }
                }
            }
            cur += lc->cmdsize;
        }
    }

    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (paths.firstObject) {
        NSString *dumpPath = [paths.firstObject stringByAppendingPathComponent:@"aifriend_classes.log"];
        [dump writeToFile:dumpPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        BypassLog(@"Runtime dump saved to aifriend_classes.log (%lu bytes)", (unsigned long)dump.length);
    }
}

#pragma mark - Перехват HTTP & WebSocket NSURLSession

static void LogOutgoingRequest(NSURLRequest *request, NSString *tag) {
    NSURL *url = request.URL;
    if (!url.absoluteString) return;

    NSString *upgrade = [request valueForHTTPHeaderField:@"Upgrade"];
    BOOL isWS = (upgrade && [[upgrade lowercaseString] containsString:@"websocket"]) ||
                [url.scheme.lowercaseString hasPrefix:@"ws"];

    NSString *wsMarker = isWS ? @" [WS-HANDSHAKE]" : @"";
    NSString *body = request.HTTPBody
        ? [[NSString alloc] initWithData:request.HTTPBody encoding:NSUTF8StringEncoding]
        : @"<empty>";

    BypassLog(@"REQ [%@]%@ %@ %@ | Headers: %@ | Body: %@",
              tag,
              wsMarker,
              request.HTTPMethod ?: @"GET",
              url.absoluteString,
              request.allHTTPHeaderFields ?: @{},
              body ?: @"<binary>");
}

static NSData *ProcessNetworkResponse(NSURL *url, NSInteger statusCode, NSData *originalData, NSError *error) {
    NSString *urlStr = url.absoluteString;
    if (!urlStr) return originalData;

    NSString *path = url.path ?: urlStr;
    NSString *rawBody = originalData.length > 0
        ? [[NSString alloc] initWithData:originalData encoding:NSUTF8StringEncoding]
        : @"<empty>";

    if (error) {
        BypassLog(@"NET_ERR [%ld] %@ -> %@", (long)error.code, urlStr, error.localizedDescription);
    }

    if (statusCode >= 400 && statusCode <= 599) {
        BypassLog(@"ERR_RESP [%ld] %@ -> %@", (long)statusCode, urlStr, rawBody ?: @"<binary>");
    } else if (![path isEqualToString:@"/api/profile"]) {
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
        root[@"subscription_expires_at"] = @"2099-12-31T23:59:59Z";
        modified = YES;
    }

    if ([path containsString:@"subscriptions/status"]) {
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

    if ([path containsString:@"/api/profile"] && ![path containsString:@"/voice"]) {
        root[@"role"] = @"admin";
        root[@"is_pro"] = @YES;
        root[@"has_active_subscription"] = @YES;
        root[@"subscription_active"] = @YES;
        root[@"voice_enabled"] = @YES;
        root[@"can_use_voice"] = @YES;

        NSMutableDictionary *sub = [root[@"subscription"] isKindOfClass:[NSMutableDictionary class]]
            ? root[@"subscription"]
            : [NSMutableDictionary new];

        sub[@"active"] = @YES;
        sub[@"is_active"] = @YES;
        sub[@"status"] = @"active";
        sub[@"plan"] = @"pro";
        sub[@"tier"] = @"pro";
        sub[@"started_at"] = @"2026-01-01T00:00:00.000000";
        sub[@"ends_at"] = @"2099-12-31T23:59:59.000000";
        sub[@"expires_at"] = @"2099-12-31T23:59:59.000000";
        sub[@"auto_renew"] = @YES;
        sub[@"provider"] = @"app_store";
        sub[@"days_left"] = @9999;
        root[@"subscription"] = sub;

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
            return patchedData;
        }
    }

    return originalData;
}

static NSURLSessionDataTask *hook_dataTaskWithRequest_block(id self, SEL _cmd, NSURLRequest *request, void (^completionHandler)(NSData *, NSURLResponse *, NSError *)) {
    LogOutgoingRequest(request, @"BLOCK");
    NSURL *url = request.URL;

    if (completionHandler) {
        void (^wrappedHandler)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger code = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSData *finalData = ProcessNetworkResponse(url, code, data, error);
            completionHandler(finalData, response, error);
        };
        return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest_block)(self, _cmd, request, wrappedHandler);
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
    BypassLog(@"REQ [WS-URL] [WS-HANDSHAKE] %@", url.absoluteString);
    return ((id (*)(id, SEL, NSURL *))orig_wsTaskWithURL)(self, _cmd, url);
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
        NSData *patchedData = ProcessNetworkResponse(url, code, buffer, error);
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

    BypassLog(@"=== AIFriend_Bypass v13 (Runtime & Mach-O Scanner) Loaded ===");

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        DumpAppClassesAndStrings();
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
