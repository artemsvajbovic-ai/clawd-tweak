#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers;
static NSLock *gLock;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidReceiveMap;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidCompleteMap;

static NSString *gDetectedProductID = @"com.aifrd.aifriendmobile.yearly";
static NSString *gDetectedEntitlementID = @"pro";

static IMP orig_dataTaskWithRequest = NULL;
static IMP orig_sessionWithConfig = NULL;

#pragma mark - Логирование в папку "Файлы" (Documents/aifriend_bypass.log)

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

#pragma mark - Очистка кэша биллинга

static void ClearBillingCache(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDictionary<NSString *, id> *dict = [defaults dictionaryRepresentation];
    for (NSString *key in dict.allKeys) {
        NSString *lower = [key lowercaseString];
        if ([lower containsString:@"revenuecat"] ||
            [lower containsString:@"adapty"] ||
            [lower containsString:@"superwall"] ||
            [lower containsString:@"purchases"]) {
            [defaults removeObjectForKey:key];
        }
    }
    [defaults synchronize];
}

#pragma mark - Автоопределение Product ID и Entitlements из трафика

static void SniffIdentifiersFromJSON(id jsonObj) {
    if (![jsonObj isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *dict = (NSDictionary *)jsonObj;

    NSDictionary *mapping = dict[@"product_entitlement_mapping"];
    if ([mapping isKindOfClass:[NSDictionary class]] && mapping.count > 0) {
        NSString *firstProd = mapping.allKeys.firstObject;
        if ([firstProd isKindOfClass:[NSString class]] && firstProd.length > 0) {
            gDetectedProductID = firstProd;
            NSDictionary *info = mapping[firstProd];
            if ([info isKindOfClass:[NSDictionary class]]) {
                NSArray *ents = info[@"entitlements"];
                if ([ents isKindOfClass:[NSArray class]] && ents.count > 0) {
                    gDetectedEntitlementID = ents.firstObject;
                }
            }
            BypassLog(@"Sniffed RC Mapping -> Product: %@, Entitlement: %@", gDetectedProductID, gDetectedEntitlementID);
        }
    }

    NSArray *offerings = dict[@"offerings"];
    if ([offerings isKindOfClass:[NSArray class]] && offerings.count > 0) {
        NSDictionary *firstOffer = offerings.firstObject;
        if ([firstOffer isKindOfClass:[NSDictionary class]]) {
            NSArray *packages = firstOffer[@"packages"];
            if ([packages isKindOfClass:[NSArray class]] && packages.count > 0) {
                for (NSDictionary *pkg in packages) {
                    if (![pkg isKindOfClass:[NSDictionary class]]) continue;
                    NSString *prodID = pkg[@"platform_product_identifier"];
                    if ([prodID isKindOfClass:[NSString class]] && prodID.length > 0) {
                        gDetectedProductID = prodID;
                        if ([prodID containsString:@"year"] || [prodID containsString:@"annual"]) break;
                    }
                }
                BypassLog(@"Sniffed RC Offering Product -> %@", gDetectedProductID);
            }
        }
    }
}

#pragma mark - Генерация фейкового ответа RevenueCat

static NSString *ExtractUserIDFromRCURL(NSString *urlString) {
    NSRange range = [urlString rangeOfString:@"/subscribers/"];
    if (range.location == NSNotFound) return nil;
    NSString *sub = [urlString substringFromIndex:NSMaxRange(range)];
    NSRange slash = [sub rangeOfString:@"/"];
    if (slash.location != NSNotFound) sub = [sub substringToIndex:slash.location];
    NSRange query = [sub rangeOfString:@"?"];
    if (query.location != NSNotFound) sub = [sub substringToIndex:query.location];
    return [sub stringByRemovingPercentEncoding];
}

static NSDictionary *BuildFakeSubscriberDict(NSString *userID) {
    NSString *appUserID = userID.length > 0 ? userID : @"$RCAnonymousID:aifriend_unlocked";
    NSString *expires = @"2099-12-31T23:59:59Z";

    NSDictionary *subData = @{
        @"expires_date": expires,
        @"original_purchase_date": @"2024-01-01T00:00:00Z",
        @"purchase_date": @"2024-01-01T00:00:00Z",
        @"store": @"app_store",
        @"is_sandbox": @NO,
        @"period_type": @"normal",
        @"store_transaction_id": @"2000000849123456",
        @"original_transaction_id": @"2000000849123456",
        @"unsubscribe_detected_at": [NSNull null],
        @"billing_issues_detected_at": [NSNull null],
        @"grace_period_expires_date": [NSNull null]
    };

    NSDictionary *entData = @{
        @"expires_date": expires,
        @"purchase_date": @"2024-01-01T00:00:00Z",
        @"product_identifier": gDetectedProductID,
        @"grace_period_expires_date": [NSNull null]
    };

    return @{
        @"request_date": @"2026-12-06T00:00:00Z",
        @"request_date_ms": @1796515200000,
        @"subscriber": @{
            @"original_app_user_id": appUserID,
            @"first_seen": @"2024-01-01T00:00:00Z",
            @"subscriptions": @{
                gDetectedProductID: subData
            },
            @"entitlements": @{
                gDetectedEntitlementID: entData,
                @"pro": entData,
                @"premium": entData,
                @"plus": entData,
                @"vip": entData
            }
        }
    };
}

#pragma mark - Рекурсивный патчинг JSON-ответов

static id DeepPatchJSONObject(id obj) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *mut = [(NSDictionary *)obj mutableCopy];
        for (NSString *key in [mut allKeys]) {
            NSString *lower = [key lowercaseString];
            id val = mut[key];

            if ([val isKindOfClass:[NSNumber class]]) {
                if ([lower isEqualToString:@"is_pro"] ||
                    [lower isEqualToString:@"ispro"] ||
                    [lower isEqualToString:@"is_premium"] ||
                    [lower isEqualToString:@"ispremium"] ||
                    [lower isEqualToString:@"is_vip"] ||
                    [lower isEqualToString:@"has_subscription"] ||
                    [lower isEqualToString:@"subscribed"] ||
                    [lower isEqualToString:@"is_active"] ||
                    [lower isEqualToString:@"is_unlimited"] ||
                    [lower isEqualToString:@"is_unlimited_messages"]) {
                    mut[key] = @YES;
                    continue;
                }
                if ([lower containsString:@"credit"] ||
                    [lower containsString:@"balance"] ||
                    [lower containsString:@"tokens"] ||
                    [lower containsString:@"coins"] ||
                    [lower containsString:@"remaining_messages"]) {
                    if ([val integerValue] < 10000) {
                        mut[key] = @99999;
                        continue;
                    }
                }
            }
            mut[key] = DeepPatchJSONObject(val);
        }
        return mut;
    } else if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *arr = [NSMutableArray array];
        for (id item in (NSArray *)obj) {
            [arr addObject:DeepPatchJSONObject(item)];
        }
        return arr;
    }
    return obj;
}

static NSData *PatchHTTPResponseIfNeeded(NSURL *url, NSData *originalData) {
    NSString *urlStr = url.absoluteString;
    if (!urlStr) return originalData;

    if ([urlStr containsString:@"google-analytics"] ||
        [urlStr containsString:@"crashlytics"] ||
        [urlStr containsString:@"app-measurement.com"] ||
        [urlStr containsString:@"firebaselogging"]) {
        return originalData;
    }

    BypassLog(@"HTTP -> %@", urlStr);

    if ([urlStr containsString:@"revenuecat.com"]) {
        if (originalData.length > 0) {
            id rawJson = [NSJSONSerialization JSONObjectWithData:originalData options:0 error:nil];
            SniffIdentifiersFromJSON(rawJson);
        }
        if ([urlStr containsString:@"/subscribers"] || [urlStr containsString:@"/receipts"]) {
            NSString *userID = ExtractUserIDFromRCURL(urlStr);
            NSDictionary *fakeDict = BuildFakeSubscriberDict(userID);
            NSData *patched = [NSJSONSerialization dataWithJSONObject:fakeDict options:0 error:nil];
            BypassLog(@"Patched RC Subscriber (Prod: %@, Ent: %@)", gDetectedProductID, gDetectedEntitlementID);
            if (patched) return patched;
        }
    }

    if (originalData.length > 0) {
        id jsonObj = [NSJSONSerialization JSONObjectWithData:originalData options:0 error:nil];
        if (jsonObj) {
            id patchedObj = DeepPatchJSONObject(jsonObj);
            NSData *patchedData = [NSJSONSerialization dataWithJSONObject:patchedObj options:0 error:nil];
            if (patchedData && ![patchedData isEqualToData:originalData]) {
                BypassLog(@"Patched Custom API JSON for %@", urlStr);
                return patchedData;
            }
        }
    }

    return originalData;
}

#pragma mark - Перехват NSURLSession и Delegates

static NSURLSessionDataTask *hook_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *request, void (^completionHandler)(NSData *, NSURLResponse *, NSError *)) {
    NSURL *url = request.URL;

    if (completionHandler) {
        void (^wrappedHandler)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
            NSData *finalData = PatchHTTPResponseIfNeeded(url, data);
            NSURLResponse *finalResponse = response;

            if ([url.absoluteString containsString:@"revenuecat.com"] && [response isKindOfClass:[NSHTTPURLResponse class]]) {
                NSHTTPURLResponse *httpResp = (NSHTTPURLResponse *)response;
                if (httpResp.statusCode != 200) {
                    finalResponse = [[NSHTTPURLResponse alloc] initWithURL:url
                                                                statusCode:200
                                                               HTTPVersion:@"HTTP/1.1"
                                                              headerFields:httpResp.allHeaderFields];
                }
            }
            completionHandler(finalData, finalResponse, error);
        };
        return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest)(self, _cmd, request, wrappedHandler);
    }

    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest)(self, _cmd, request, completionHandler);
}

static void hook_didReceiveData(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *dataTask, NSData *data) {
    NSString *urlStr = dataTask.currentRequest.URL.absoluteString ?: dataTask.originalRequest.URL.absoluteString;
    if (urlStr && ![urlStr containsString:@"google-analytics"] && ![urlStr containsString:@"firebase"]) {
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

    if (urlStr && ![urlStr containsString:@"google-analytics"] && ![urlStr containsString:@"firebase"]) {
        [gLock lock];
        NSNumber *taskKey = @(dataTask.taskIdentifier);
        NSMutableData *buffer = gTaskBuffers[taskKey];
        [gTaskBuffers removeObjectForKey:taskKey];
        [gLock unlock];

        NSData *patchedData = PatchHTTPResponseIfNeeded(url, buffer);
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

    ClearBillingCache();
    BypassLog(@"=== AIFriend_Bypass Loaded ===");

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
