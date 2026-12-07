#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers;
static NSLock *gLock;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidReceiveMap;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidCompleteMap;
static NSMutableArray<NSString *> *gKnownSkus;

static IMP orig_dataTaskWithRequest_block = NULL;
static IMP orig_dataTaskWithRequest_delegate = NULL;
static IMP orig_wsTaskWithRequest = NULL;
static IMP orig_wsTaskWithURL = NULL;
static IMP orig_sessionWithConfig = NULL;
static IMP orig_rctSendRequest = NULL;

static IMP orig_iap_fetchProducts = NULL;
static IMP orig_iap_hasActiveSubs = NULL;
static IMP orig_iap_getActiveSubs = NULL;
static IMP orig_iap_getAvailPurchases = NULL;
static IMP orig_iap_getAvailPurchasesOpts = NULL;
static IMP orig_iap_subStatusSku = NULL;
static IMP orig_iap_entitlementSku = NULL;

#pragma mark - Логирование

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

static BOOL IsNoisyPollingPath(NSString *path) {
    if (!path) return NO;
    return [path isEqualToString:@"/api/streak"] ||
           [path isEqualToString:@"/api/awareness/state"] ||
           [path isEqualToString:@"/api/profile"];
}

#pragma mark - Подмена OpenIapModule (StoreKit / ExpoIAP)

static NSArray<NSDictionary *> *BuildFakePurchasesArray(void) {
    NSArray<NSString *> *skus = gKnownSkus.count > 0
        ? [gKnownSkus copy]
        : @[@"com.aifriend.pro.monthly", @"pro_monthly", @"ai_friend_monthly"];

    NSMutableArray<NSDictionary *> *list = [NSMutableArray array];
    for (NSString *sku in skus) {
        [list addObject:@{
            @"id": @"2000000999999999",
            @"productId": sku,
            @"transactionId": @"2000000999999999",
            @"originalTransactionIdentifierIOS": @"2000000999999999",
            @"transactionDate": @(1767225600000.0),
            @"expirationDateIOS": @(4102444799000.0),
            @"isAutoRenewing": @YES,
            @"autoRenewingAndroid": @YES,
            @"purchaseState": @"purchased",
            @"platform": @"ios",
            @"environmentIOS": @"Production",
            @"isActive": @YES
        }];
    }
    return list;
}

static void hook_iap_fetchProducts(id self, SEL _cmd, id skus, id type, void (^completion)(id, id)) {
    BypassLog(@"IAP [fetchProducts] skus=%@ type=%@", skus, type);
    if ([skus isKindOfClass:[NSArray class]]) {
        [gLock lock];
        for (id item in (NSArray *)skus) {
            if ([item isKindOfClass:[NSString class]] && ![gKnownSkus containsObject:item]) {
                [gKnownSkus addObject:item];
            }
        }
        [gLock unlock];
    }
    void (^wrapped)(id, id) = ^(id result, id error) {
        BypassLog(@"IAP [fetchProducts RESP] result=%@ error=%@", result, error);
        if (completion) completion(result, error);
    };
    if (orig_iap_fetchProducts) ((void (*)(id, SEL, id, id, id))orig_iap_fetchProducts)(self, _cmd, skus, type, wrapped);
}

static void hook_iap_hasActiveSubs(id self, SEL _cmd, void (^completion)(id, id)) {
    BypassLog(@"IAP [hasActiveSubscriptions] -> FORCING @YES");
    if (completion) {
        completion(@YES, nil);
        return;
    }
    if (orig_iap_hasActiveSubs) ((void (*)(id, SEL, id))orig_iap_hasActiveSubs)(self, _cmd, completion);
}

static void hook_iap_getActiveSubs(id self, SEL _cmd, void (^completion)(id, id)) {
    NSArray *fake = BuildFakePurchasesArray();
    BypassLog(@"IAP [getActiveSubscriptions] -> FORCING %lu items", (unsigned long)fake.count);
    if (completion) {
        completion(fake, nil);
        return;
    }
    if (orig_iap_getActiveSubs) ((void (*)(id, SEL, id))orig_iap_getActiveSubs)(self, _cmd, completion);
}

static void hook_iap_getAvailPurchases(id self, SEL _cmd, void (^completion)(id, id)) {
    NSArray *fake = BuildFakePurchasesArray();
    BypassLog(@"IAP [getAvailablePurchases] -> FORCING %lu items", (unsigned long)fake.count);
    if (completion) {
        completion(fake, nil);
        return;
    }
    if (orig_iap_getAvailPurchases) ((void (*)(id, SEL, id))orig_iap_getAvailPurchases)(self, _cmd, completion);
}

static void hook_iap_getAvailPurchasesOpts(id self, SEL _cmd, id options, void (^completion)(id, id)) {
    NSArray *fake = BuildFakePurchasesArray();
    BypassLog(@"IAP [getAvailablePurchasesWithOptions] opts=%@ -> FORCING %lu items", options, (unsigned long)fake.count);
    if (completion) {
        completion(fake, nil);
        return;
    }
    if (orig_iap_getAvailPurchasesOpts) ((void (*)(id, SEL, id, id))orig_iap_getAvailPurchasesOpts)(self, _cmd, options, completion);
}

static void hook_iap_subStatusSku(id self, SEL _cmd, id sku, void (^completion)(id, id)) {
    BypassLog(@"IAP [subscriptionStatusIOSWithSku] sku=%@ -> FORCING subscribed", sku);
    if (completion) {
        completion(@[@{@"state": @"subscribed", @"platform": @"ios"}], nil);
        return;
    }
    if (orig_iap_subStatusSku) ((void (*)(id, SEL, id, id))orig_iap_subStatusSku)(self, _cmd, sku, completion);
}

static void hook_iap_entitlementSku(id self, SEL _cmd, id sku, void (^completion)(id, id)) {
    BypassLog(@"IAP [currentEntitlementIOSWithSku] sku=%@ -> FORCING active entitlement", sku);
    NSArray *fake = BuildFakePurchasesArray();
    if (completion) {
        completion(fake.firstObject, nil);
        return;
    }
    if (orig_iap_entitlementSku) ((void (*)(id, SEL, id, id))orig_iap_entitlementSku)(self, _cmd, sku, completion);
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

    BypassLog(@"IAP: OpenIapModule active bypass hooks installed");
}

#pragma mark - Перехват RCTNetworking

static void hook_rctSendRequest(id self, SEL _cmd, NSDictionary *query, id responseSender) {
    NSString *urlStr = query[@"url"] ?: @"<no-url>";
    NSString *method = query[@"method"] ?: @"GET";
    if (![urlStr containsString:@"/api/streak"] &&
        ![urlStr containsString:@"/api/awareness/state"] &&
        ![urlStr containsString:@"/api/profile"]) {
        BypassLog(@"RCT_NET %@ %@", method, urlStr);
    }
    if (orig_rctSendRequest) {
        ((void (*)(id, SEL, id, id))orig_rctSendRequest)(self, _cmd, query, responseSender);
    }
}

#pragma mark - Перехват HTTP & WebSocket NSURLSession

static void LogOutgoingRequest(NSURLRequest *request, NSString *tag) {
    NSURL *url = request.URL;
    if (!url.absoluteString) return;

    NSString *path = url.path ?: @"";
    if (IsNoisyPollingPath(path)) return;

    NSString *upgrade = [request valueForHTTPHeaderField:@"Upgrade"];
    BOOL isWS = (upgrade && [[upgrade lowercaseString] containsString:@"websocket"]) ||
                [url.scheme.lowercaseString hasPrefix:@"ws"] ||
                [path containsString:@"/ws/"];

    NSString *wsMarker = isWS ? @" [WS-HANDSHAKE]" : @"";
    NSString *body = request.HTTPBody
        ? [[NSString alloc] initWithData:request.HTTPBody encoding:NSUTF8StringEncoding]
        : @"<empty>";

    BypassLog(@"REQ [%@]%@ %@ %@ | Body: %@",
              tag,
              wsMarker,
              request.HTTPMethod ?: @"GET",
              url.absoluteString,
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

    if (!IsNoisyPollingPath(path)) {
        if (statusCode >= 400 && statusCode <= 599) {
            BypassLog(@"ERR_RESP [%ld] %@ -> %@", (long)statusCode, urlStr, rawBody ?: @"<binary>");
        } else {
            BypassLog(@"RESP [%ld] %@ -> %@", (long)statusCode, urlStr, rawBody ?: @"<binary>");
        }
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

    if ([path containsString:@"subscriptions/entitlements"]) {
        NSString *sku = gKnownSkus.firstObject ?: @"com.aifriend.pro.monthly";
        NSDictionary *entitlementItem = @{
            @"id": @"pro_monthly",
            @"entitlement": @"pro",
            @"product_id": sku,
            @"active": @YES,
            @"is_active": @YES,
            @"status": @"active",
            @"provider": @"app_store",
            @"started_at": @"2026-01-01T00:00:00.000000",
            @"ends_at": @"2099-12-31T23:59:59.000000",
            @"expires_at": @"2099-12-31T23:59:59.000000",
            @"auto_renew": @YES,
            @"days_left": @9999
        };
        root[@"active"] = @YES;
        root[@"is_active"] = @YES;
        root[@"has_active_subscription"] = @YES;
        root[@"hasActiveSubscription"] = @YES;
        root[@"entitlements"] = @[entitlementItem];
        root[@"items"] = @[entitlementItem];
        root[@"subscriptions"] = @[entitlementItem];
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
    gKnownSkus = [NSMutableArray new];

    BypassLog(@"=== AIFriend_Bypass v18 (Active OpenIAP + RCTNetworking) Loaded ===");

    InstallOpenIapHooks();

    Class rctNetCls = objc_getClass("RCTNetworking");
    if (rctNetCls) {
        Method mRct = class_getInstanceMethod(rctNetCls, @selector(sendRequest:responseSender:));
        if (mRct) {
            orig_rctSendRequest = method_getImplementation(mRct);
            method_setImplementation(mRct, (IMP)hook_rctSendRequest);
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
