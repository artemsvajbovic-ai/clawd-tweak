#import <Foundation/Foundation.h>
#import <objc/runtime.h>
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

// Оригинальные IMP для OpenIapModule
static IMP orig_iap_fetchProducts = NULL;
static IMP orig_iap_hasActiveSubs = NULL;
static IMP orig_iap_getActiveSubs = NULL;
static IMP orig_iap_getAvailPurchases = NULL;
static IMP orig_iap_getAvailPurchasesOpts = NULL;
static IMP orig_iap_subStatusSku = NULL;
static IMP orig_iap_entitlementSku = NULL;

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

#pragma mark - Извлечение строк из Hermes JS Bundle

static NSArray<NSString *> *ExtractPrintableStringsFromRange(const uint8_t *bytes, size_t start, size_t end, size_t minLen, size_t maxLen) {
    NSMutableArray<NSString *> *results = [NSMutableArray array];
    size_t i = start;
    while (i < end) {
        // Ищем непрерывные последовательности печатных ASCII / UTF-8 байтов
        size_t seqStart = i;
        while (i < end) {
            uint8_t c = bytes[i];
            if ((c >= 32 && c <= 126) || c >= 0xC2) {
                i++;
            } else {
                break;
            }
        }
        size_t len = i - seqStart;
        if (len >= minLen && len <= maxLen) {
            NSString *s = [[NSString alloc] initWithBytes:(bytes + seqStart) length:len encoding:NSUTF8StringEncoding];
            if (s.length >= minLen) {
                [results addObject:s];
            }
        }
        i++;
    }
    return results;
}

static void DumpHermesBundleStrings(void) {
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtPath:bundlePath];

    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"=== AIFriend Hermes JS Bundle Strings (%@) ===\n\n", [NSDate date]];

    NSString *relPath = nil;
    while ((relPath = [enumerator nextObject])) {
        if (![relPath.lowercaseString hasSuffix:@".jsbundle"] &&
            ![relPath.lowercaseString hasSuffix:@".bundle"] &&
            ![relPath.lowercaseString hasSuffix:@".hbc"]) {
            continue;
        }

        NSString *fullPath = [bundlePath stringByAppendingPathComponent:relPath];
        NSData *bundleData = [NSData dataWithContentsOfFile:fullPath options:NSDataReadingMappedIfSafe error:nil];
        if (!bundleData || bundleData.length == 0) continue;

        [out appendFormat:@"Found bundle: %@ (%lu bytes)\n\n", relPath, (unsigned long)bundleData.length];

        const uint8_t *bytes = (const uint8_t *)bundleData.bytes;
        size_t totalLen = bundleData.length;

        // 1. Ищем вхождение UTF-8 строки "Подписка не активна" и выгружаем ±32 КБ соседних строк из таблицы строк Hermes
        NSData *needleSub = [@"Подписка не активна" dataUsingEncoding:NSUTF8StringEncoding];
        NSRange foundRange = [bundleData rangeOfData:needleSub options:0 range:NSMakeRange(0, totalLen)];
        if (foundRange.location != NSNotFound) {
            size_t center = foundRange.location;
            size_t winStart = center > 32768 ? center - 32768 : 0;
            size_t winEnd = (center + 32768 < totalLen) ? (center + 32768) : totalLen;
            [out appendFormat:@"--- CONTEXT AROUND 'Подписка не активна' (offset %zu) ---\n", center];
            NSArray<NSString *> *ctxStrings = ExtractPrintableStringsFromRange(bytes, winStart, winEnd, 3, 240);
            for (NSString *s in ctxStrings) {
                [out appendFormat:@"  %@\n", s];
            }
            [out appendString:@"\n"];
        } else {
            [out appendString:@"Note: UTF-8 'Подписка не активна' not found directly (may be UTF-16LE in Hermes).\n\n"];
        }

        // 2. Проходим по всему бандлу и собираем уникальные API-эндпоинты, WS-ссылки, SKU и ключи подписки
        [out appendString:@"--- ALL API / WS / SUBSCRIPTION / VOICE / IAP STRINGS IN BUNDLE ---\n"];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        NSArray<NSString *> *allStrings = ExtractPrintableStringsFromRange(bytes, 0, totalLen, 4, 240);
        for (NSString *s in allStrings) {
            if ([seen containsObject:s]) continue;
            NSString *low = s.lowercaseString;
            if ([low containsString:@"/api/"] ||
                [low containsString:@"ws://"] ||
                [low containsString:@"wss://"] ||
                [low containsString:@"ai-friend"] ||
                [low containsString:@"livekit"] ||
                [low containsString:@"webrtc"] ||
                [low containsString:@"subscrip"] ||
                [low containsString:@"hasactive"] ||
                [low containsString:@"has_active"] ||
                [low containsString:@"is_pro"] ||
                [low containsString:@"ispro"] ||
                [low containsString:@"entitlement"] ||
                [low containsString:@"openiap"] ||
                [low containsString:@"expo-iap"] ||
                [low containsString:@"voice_"] ||
                [low containsString:@"can_use"] ||
                [low containsString:@"подписк"]) {
                [seen addObject:s];
                [out appendFormat:@"  \"%@\"\n", s];
            }
        }
    }

    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (paths.firstObject) {
        NSString *outPath = [paths.firstObject stringByAppendingPathComponent:@"aifriend_js_strings.log"];
        [out writeToFile:outPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        BypassLog(@"JS Bundle strings saved to aifriend_js_strings.log (%lu bytes)", (unsigned long)out.length);
    }
}

#pragma mark - Перехват OpenIapModule (StoreKit / ExpoIAP)

static void hook_iap_fetchProducts(id self, SEL _cmd, id skus, id type, void (^completion)(id, id)) {
    BypassLog(@"IAP [fetchProducts] skus=%@ type=%@", skus, type);
    void (^wrapped)(id, id) = ^(id result, id error) {
        BypassLog(@"IAP [fetchProducts RESP] result=%@ error=%@", result, error);
        if (completion) completion(result, error);
    };
    if (orig_iap_fetchProducts) {
        ((void (*)(id, SEL, id, id, id))orig_iap_fetchProducts)(self, _cmd, skus, type, wrapped);
    }
}

static void hook_iap_hasActiveSubs(id self, SEL _cmd, void (^completion)(id, id)) {
    BypassLog(@"IAP [hasActiveSubscriptions] called!");
    void (^wrapped)(id, id) = ^(id result, id error) {
        BypassLog(@"IAP [hasActiveSubscriptions ORIG] result=%@ error=%@", result, error);
        if (completion) completion(result, error);
    };
    if (orig_iap_hasActiveSubs) {
        ((void (*)(id, SEL, id))orig_iap_hasActiveSubs)(self, _cmd, wrapped);
    }
}

static void hook_iap_getActiveSubs(id self, SEL _cmd, void (^completion)(id, id)) {
    BypassLog(@"IAP [getActiveSubscriptions] called!");
    void (^wrapped)(id, id) = ^(id result, id error) {
        BypassLog(@"IAP [getActiveSubscriptions ORIG] result=%@ error=%@", result, error);
        if (completion) completion(result, error);
    };
    if (orig_iap_getActiveSubs) {
        ((void (*)(id, SEL, id))orig_iap_getActiveSubs)(self, _cmd, wrapped);
    }
}

static void hook_iap_getAvailPurchases(id self, SEL _cmd, void (^completion)(id, id)) {
    BypassLog(@"IAP [getAvailablePurchases] called!");
    void (^wrapped)(id, id) = ^(id result, id error) {
        BypassLog(@"IAP [getAvailablePurchases ORIG] result=%@ error=%@", result, error);
        if (completion) completion(result, error);
    };
    if (orig_iap_getAvailPurchases) {
        ((void (*)(id, SEL, id))orig_iap_getAvailPurchases)(self, _cmd, wrapped);
    }
}

static void hook_iap_getAvailPurchasesOpts(id self, SEL _cmd, id options, void (^completion)(id, id)) {
    BypassLog(@"IAP [getAvailablePurchasesWithOptions] opts=%@", options);
    void (^wrapped)(id, id) = ^(id result, id error) {
        BypassLog(@"IAP [getAvailablePurchasesWithOptions ORIG] result=%@ error=%@", result, error);
        if (completion) completion(result, error);
    };
    if (orig_iap_getAvailPurchasesOpts) {
        ((void (*)(id, SEL, id, id))orig_iap_getAvailPurchasesOpts)(self, _cmd, options, wrapped);
    }
}

static void hook_iap_subStatusSku(id self, SEL _cmd, id sku, void (^completion)(id, id)) {
    BypassLog(@"IAP [subscriptionStatusIOSWithSku] sku=%@", sku);
    void (^wrapped)(id, id) = ^(id result, id error) {
        BypassLog(@"IAP [subscriptionStatusIOSWithSku ORIG] sku=%@ result=%@ error=%@", sku, result, error);
        if (completion) completion(result, error);
    };
    if (orig_iap_subStatusSku) {
        ((void (*)(id, SEL, id, id))orig_iap_subStatusSku)(self, _cmd, sku, wrapped);
    }
}

static void hook_iap_entitlementSku(id self, SEL _cmd, id sku, void (^completion)(id, id)) {
    BypassLog(@"IAP [currentEntitlementIOSWithSku] sku=%@", sku);
    void (^wrapped)(id, id) = ^(id result, id error) {
        BypassLog(@"IAP [currentEntitlementIOSWithSku ORIG] sku=%@ result=%@ error=%@", sku, result, error);
        if (completion) completion(result, error);
    };
    if (orig_iap_entitlementSku) {
        ((void (*)(id, SEL, id, id))orig_iap_entitlementSku)(self, _cmd, sku, wrapped);
    }
}

static void InstallOpenIapHooks(void) {
    Class iapCls = objc_getClass("OpenIapModule");
    if (!iapCls) {
        BypassLog(@"IAP: OpenIapModule class not found");
        return;
    }

    Method m1 = class_getInstanceMethod(iapCls, @selector(fetchProductsWithSkus:type:completion:));
    if (m1) { orig_iap_fetchProducts = method_getImplementation(m1); method_setImplementation(m1, (IMP)hook_iap_fetchProducts); }

    Method m2 = class_getInstanceMethod(iapCls, @selector(hasActiveSubscriptionsWithCompletion:));
    if (m2) { orig_iap_hasActiveSubs = method_getImplementation(m2); method_setImplementation(m2, (IMP)hook_iap_hasActiveSubs); }

    Method m3 = class_getInstanceMethod(iapCls, @selector(getActiveSubscriptionsWithCompletion:));
    if (m3) { orig_iap_getActiveSubs = method_getImplementation(m3); method_setImplementation(m3, (IMP)hook_iap_getActiveSubs); }

    Method m4 = class_getInstanceMethod(iapCls, @selector(getAvailablePurchasesWithCompletion:));
    if (m4) { orig_iap_getAvailPurchases = method_getImplementation(m4); method_setImplementation(m4, (IMP)hook_iap_getAvailPurchases); }

    Method m5 = class_getInstanceMethod(iapCls, @selector(getAvailablePurchasesWithOptions:completion:));
    if (m5) { orig_iap_getAvailPurchasesOpts = method_getImplementation(m5); method_setImplementation(m5, (IMP)hook_iap_getAvailPurchasesOpts); }

    Method m6 = class_getInstanceMethod(iapCls, @selector(subscriptionStatusIOSWithSku:completion:));
    if (m6) { orig_iap_subStatusSku = method_getImplementation(m6); method_setImplementation(m6, (IMP)hook_iap_subStatusSku); }

    Method m7 = class_getInstanceMethod(iapCls, @selector(currentEntitlementIOSWithSku:completion:));
    if (m7) { orig_iap_entitlementSku = method_getImplementation(m7); method_setImplementation(m7, (IMP)hook_iap_entitlementSku); }

    BypassLog(@"IAP: OpenIapModule hooks installed");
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
        if (patchedData) return patchedData;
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

    BypassLog(@"=== AIFriend_Bypass v14 (OpenIAP Hook + Hermes Bundle Scanner) Loaded ===");

    InstallOpenIapHooks();

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        DumpHermesBundleStrings();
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
