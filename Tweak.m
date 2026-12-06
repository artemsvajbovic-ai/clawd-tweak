#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static void RebaseLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSLog(@"[ClawdAIPass] %@", msg);

    static NSString *logPath = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        if (paths.count > 0) {
            logPath = [paths[0] stringByAppendingPathComponent:@"rebase_clawd.log"];
            [@"" writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    });

    if (logPath) {
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    }
}

// ============================================================================
// 1. Генерация полного ответа RevenueCat
// ============================================================================

static NSMutableDictionary *BuildFakeSubscriberDict(NSDictionary *existingSubscriber) {
    NSMutableDictionary *subscriber = existingSubscriber
        ? [existingSubscriber mutableCopy]
        : [NSMutableDictionary dictionary];

    NSDictionary *fakeSub = @{
        @"expires_date": @"2099-12-31T23:59:59Z",
        @"original_purchase_date": @"2024-01-01T00:00:00Z",
        @"purchase_date": @"2024-01-01T00:00:00Z",
        @"store": @"app_store",
        @"is_sandbox": @NO,
        @"period_type": @"normal",
        @"unsubscribe_detected_at": [NSNull null],
        @"billing_issues_detected_at": [NSNull null]
    };

    NSDictionary *fakeEntitlement = @{
        @"expires_date": @"2099-12-31T23:59:59Z",
        @"purchase_date": @"2024-01-01T00:00:00Z",
        @"product_identifier": @"pro_yearly",
        @"grace_period_expires_date": [NSNull null]
    };

    NSMutableDictionary *subs = [subscriber[@"subscriptions"] isKindOfClass:[NSDictionary class]]
        ? [subscriber[@"subscriptions"] mutableCopy] : [NSMutableDictionary dictionary];
    subs[@"pro_yearly"] = fakeSub;
    subs[@"pro_monthly"] = fakeSub;
    subs[@"pro_weekly"] = fakeSub;
    subscriber[@"subscriptions"] = subs;

    NSMutableDictionary *entitlements = [subscriber[@"entitlements"] isKindOfClass:[NSDictionary class]]
        ? [subscriber[@"entitlements"] mutableCopy] : [NSMutableDictionary dictionary];

    for (NSString *key in [entitlements allKeys]) {
        entitlements[key] = fakeEntitlement;
    }
    for (NSString *k in @[@"pro", @"premium", @"plus", @"unlimited", @"Pro", @"Premium", @"all_access"]) {
        entitlements[k] = fakeEntitlement;
    }
    subscriber[@"entitlements"] = entitlements;

    if (!subscriber[@"original_app_user_id"]) {
        subscriber[@"original_app_user_id"] = @"$RCAnonymousID:rebase_unlocked";
    }
    if (!subscriber[@"first_seen"]) {
        subscriber[@"first_seen"] = @"2024-01-01T00:00:00Z";
    }
    return subscriber;
}

static BOOL IsRevenueCatSubscriberOrReceiptURL(NSString *urlStr) {
    NSString *lower = [urlStr lowercaseString];
    return [lower containsString:@"revenuecat.com"] &&
           ([lower containsString:@"/subscribers"] || [lower containsString:@"/receipts"]);
}

static BOOL ShouldSkipURL(NSString *urlStr) {
    if (!urlStr || urlStr.length == 0) return YES;
    NSString *lower = [urlStr lowercaseString];
    // Игнорируем только телеметрию Google/Crashlytics, всё остальное логируем и проверяем
    return [lower containsString:@"google-analytics"] ||
           [lower containsString:@"crashlytics"] ||
           [lower containsString:@"app-measurement.com"] ||
           [lower containsString:@"firebaselogging"];
}

static NSData *PatchSubscriptionJSON(NSData *originalData, NSString *urlStr) {
    if (ShouldSkipURL(urlStr)) return originalData;

    if (IsRevenueCatSubscriberOrReceiptURL(urlStr)) {
        NSDictionary *origDict = nil;
        if (originalData.length > 0) {
            id parsed = [NSJSONSerialization JSONObjectWithData:originalData options:0 error:nil];
            if ([parsed isKindOfClass:[NSDictionary class]]) {
                origDict = (NSDictionary *)parsed;
            }
        }
        NSMutableDictionary *root = origDict ? [origDict mutableCopy] : [NSMutableDictionary dictionary];
        [root removeObjectForKey:@"code"];
        [root removeObjectForKey:@"message"];
        root[@"request_date"] = @"2026-12-06T00:00:00Z";
        root[@"request_date_ms"] = @1796515200000;
        root[@"subscriber"] = BuildFakeSubscriberDict(origDict[@"subscriber"]);

        NSData *patched = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
        RebaseLog(@"RC PATCH -> %@", urlStr);
        return patched ?: originalData;
    }

    if (!originalData || originalData.length == 0) return originalData;

    NSError *jsonErr = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:originalData
                                                options:NSJSONReadingMutableContainers
                                                  error:&jsonErr];
    if (jsonErr || ![parsed isKindOfClass:[NSMutableDictionary class]]) {
        return originalData;
    }

    NSMutableDictionary *root = (NSMutableDictionary *)parsed;
    BOOL modified = NO;

    NSArray *boolKeys = @[
        @"is_pro", @"isPro", @"is_premium", @"isPremium",
        @"has_subscription", @"hasSubscription", @"active",
        @"subscribed", @"is_subscribed", @"isSubscribed", @"vip", @"is_vip", @"pro"
    ];
    for (NSString *bKey in boolKeys) {
        if ([root[bKey] isKindOfClass:[NSNumber class]]) {
            root[bKey] = @YES;
            modified = YES;
        }
    }
    for (NSString *nestedKey in @[@"data", @"user", @"subscription", @"status", @"profile"]) {
        if ([root[nestedKey] isKindOfClass:[NSMutableDictionary class]]) {
            NSMutableDictionary *subDict = root[nestedKey];
            for (NSString *bKey in boolKeys) {
                if ([subDict[bKey] isKindOfClass:[NSNumber class]]) {
                    subDict[bKey] = @YES;
                    modified = YES;
                }
            }
        }
    }

    NSString *raw = [[NSString alloc] initWithData:originalData encoding:NSUTF8StringEncoding];
    if (raw.length > 600) raw = [[raw substringToIndex:600] stringByAppendingString:@"..."];
    RebaseLog(@"NET [%@] (mod=%d): %@", urlStr, modified, raw);

    if (!modified) return originalData;
    NSData *newData = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
    return newData ?: originalData;
}

static NSURLResponse *PatchHTTPResponseIfNeeded(NSURLResponse *response, NSString *urlStr) {
    if (!IsRevenueCatSubscriberOrReceiptURL(urlStr)) return response;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        NSHTTPURLResponse *httpResp = (NSHTTPURLResponse *)response;
        if (httpResp.statusCode >= 400 && httpResp.URL) {
            RebaseLog(@"HTTP %ld -> 200 для %@", (long)httpResp.statusCode, urlStr);
            return [[NSHTTPURLResponse alloc] initWithURL:httpResp.URL
                                               statusCode:200
                                              HTTPVersion:@"HTTP/1.1"
                                             headerFields:httpResp.allHeaderFields];
        }
    }
    return response;
}

// ============================================================================
// 2. Перехват NSURLSession (все методы + многоклассовые делегаты)
// ============================================================================

typedef NSURLSessionDataTask *(*DataTaskReqImp)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));
static DataTaskReqImp orig_dataTaskWithRequest = NULL;

static NSURLSessionDataTask *hook_dataTaskWithRequest(
    id self, SEL _cmd, NSURLRequest *request,
    void (^completionHandler)(NSData *, NSURLResponse *, NSError *)
) {
    NSString *urlStr = request.URL.absoluteString ?: @"";
    if (!completionHandler || ShouldSkipURL(urlStr)) {
        return orig_dataTaskWithRequest(self, _cmd, request, completionHandler);
    }

    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSURLResponse *finalResp = PatchHTTPResponseIfNeeded(resp, urlStr);
        NSData *patched = PatchSubscriptionJSON(data, urlStr);
        completionHandler(patched, finalResp, err);
    };
    return orig_dataTaskWithRequest(self, _cmd, request, wrapped);
}

typedef NSURLSessionDataTask *(*DataTaskURLImp)(id, SEL, NSURL *, void (^)(NSData *, NSURLResponse *, NSError *));
static DataTaskURLImp orig_dataTaskWithURL = NULL;

static NSURLSessionDataTask *hook_dataTaskWithURL(
    id self, SEL _cmd, NSURL *url,
    void (^completionHandler)(NSData *, NSURLResponse *, NSError *)
) {
    NSString *urlStr = url.absoluteString ?: @"";
    if (!completionHandler || ShouldSkipURL(urlStr)) {
        return orig_dataTaskWithURL(self, _cmd, url, completionHandler);
    }

    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSURLResponse *finalResp = PatchHTTPResponseIfNeeded(resp, urlStr);
        NSData *patched = PatchSubscriptionJSON(data, urlStr);
        completionHandler(patched, finalResp, err);
    };
    return orig_dataTaskWithURL(self, _cmd, url, wrapped);
}

static NSMutableDictionary<NSString *, NSValue *> *gOrigDidReceiveMap = nil;
static NSMutableDictionary<NSString *, NSValue *> *gOrigDidCompleteMap = nil;
static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers = nil;
static NSLock *gLock = nil;

typedef void (*DidReceiveDataImp)(id, SEL, NSURLSession *, NSURLSessionDataTask *, NSData *);
typedef void (*DidCompleteImp)(id, SEL, NSURLSession *, NSURLSessionTask *, NSError *);

static void hook_didReceiveData(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *dataTask, NSData *data) {
    NSString *urlStr = dataTask.currentRequest.URL.absoluteString ?: dataTask.originalRequest.URL.absoluteString ?: @"";
    NSString *clsKey = NSStringFromClass(object_getClass(self));

    [gLock lock];
    NSValue *impVal = gOrigDidReceiveMap[clsKey];
    if (!ShouldSkipURL(urlStr) && data.length > 0) {
        NSNumber *tKey = @(dataTask.taskIdentifier);
        NSMutableData *buf = gTaskBuffers[tKey];
        if (!buf) {
            buf = [NSMutableData data];
            gTaskBuffers[tKey] = buf;
        }
        [buf appendData:data];
        [gLock unlock];
        return;
    }
    [gLock unlock];

    if (impVal) {
        DidReceiveDataImp orig = (DidReceiveDataImp)[impVal pointerValue];
        orig(self, _cmd, session, dataTask, data);
    }
}

static void hook_didComplete(id self, SEL _cmd, NSURLSession *session, NSURLSessionTask *task, NSError *error) {
    NSString *urlStr = task.currentRequest.URL.absoluteString ?: task.originalRequest.URL.absoluteString ?: @"";
    NSString *clsKey = NSStringFromClass(object_getClass(self));

    [gLock lock];
    NSValue *recvVal = gOrigDidReceiveMap[clsKey];
    NSValue *compVal = gOrigDidCompleteMap[clsKey];
    NSNumber *tKey = @(task.taskIdentifier);
    NSMutableData *buf = gTaskBuffers[tKey];
    [gTaskBuffers removeObjectForKey:tKey];
    [gLock unlock];

    if (!ShouldSkipURL(urlStr) && (buf.length > 0 || IsRevenueCatSubscriberOrReceiptURL(urlStr)) &&
        recvVal && [task isKindOfClass:[NSURLSessionDataTask class]]) {
        NSData *patched = PatchSubscriptionJSON(buf, urlStr);
        DidReceiveDataImp origRecv = (DidReceiveDataImp)[recvVal pointerValue];
        origRecv(self, @selector(URLSession:dataTask:didReceiveData:), session, (NSURLSessionDataTask *)task, patched);
    }

    if (compVal) {
        DidCompleteImp origComp = (DidCompleteImp)[compVal pointerValue];
        origComp(self, _cmd, session, task, error);
    }
}

typedef NSURLSession *(*SessionWithConfigImp)(id, SEL, NSURLSessionConfiguration *, id<NSURLSessionDelegate>, NSOperationQueue *);
static SessionWithConfigImp orig_sessionWithConfig = NULL;

static NSURLSession *hook_sessionWithConfig(
    id self, SEL _cmd,
    NSURLSessionConfiguration *config,
    id<NSURLSessionDelegate> delegate,
    NSOperationQueue *queue
) {
    if (delegate) {
        Class delCls = object_getClass(delegate);
        NSString *clsKey = NSStringFromClass(delCls);

        [gLock lock];
        BOOL alreadyHooked = (gOrigDidReceiveMap[clsKey] != nil || gOrigDidCompleteMap[clsKey] != nil);
        if (!alreadyHooked) {
            Method mData = class_getInstanceMethod(delCls, @selector(URLSession:dataTask:didReceiveData:));
            Method mDone = class_getInstanceMethod(delCls, @selector(URLSession:task:didCompleteWithError:));
            if (mData) {
                IMP origD = method_getImplementation(mData);
                gOrigDidReceiveMap[clsKey] = [NSValue valueWithPointer:origD];
                method_setImplementation(mData, (IMP)hook_didReceiveData);
            }
            if (mDone) {
                IMP origC = method_getImplementation(mDone);
                gOrigDidCompleteMap[clsKey] = [NSValue valueWithPointer:origC];
                method_setImplementation(mDone, (IMP)hook_didComplete);
            }
            if (mData || mDone) {
                RebaseLog(@"Hooked URLSessionDelegate: %@", clsKey);
            }
        }
        [gLock unlock];
    }
    return orig_sessionWithConfig(self, _cmd, config, delegate, queue);
}

// ============================================================================
// 3. Очистка кэша RevenueCat + дамп классов приложения
// ============================================================================

static void ClearRevenueCatCache(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDictionary *dict = [defaults dictionaryRepresentation];
    NSUInteger removed = 0;
    for (NSString *key in dict.allKeys) {
        if ([key containsString:@"revenuecat"] || [key containsString:@"RevenueCat"]) {
            [defaults removeObjectForKey:key];
            removed++;
        }
    }
    if (removed > 0) {
        [defaults synchronize];
        RebaseLog(@"Очищено %lu ключей кэша RevenueCat", (unsigned long)removed);
    }
}

static void DumpMainBinaryClasses(void) {
    NSString *execPath = [[NSBundle mainBundle] executablePath];
    if (!execPath) return;

    unsigned int count = 0;
    const char **classes = objc_copyClassNamesForImage([execPath UTF8String], &count);
    if (!classes) return;

    RebaseLog(@"Всего классов в главном бинарнике: %u", count);
    for (unsigned int i = 0; i < count; i++) {
        NSString *clsName = [NSString stringWithUTF8String:classes[i]];
        NSString *lower = [clsName lowercaseString];
        if ([lower containsString:@"sub"] || [lower containsString:@"pro"] ||
            [lower containsString:@"prem"] || [lower containsString:@"upsell"] ||
            [lower containsString:@"purchas"] || [lower containsString:@"entitle"] ||
            [lower containsString:@"manager"] || [lower containsString:@"user"] ||
            [lower containsString:@"setting"] || [lower containsString:@"viewcontroller"]) {
            Class cls = objc_getClass(classes[i]);
            unsigned int mCount = 0;
            Method *methods = class_copyMethodList(cls, &mCount);
            NSMutableArray *mNames = [NSMutableArray array];
            for (unsigned int m = 0; m < mCount; m++) {
                [mNames addObject:NSStringFromSelector(method_getName(methods[m]))];
            }
            if (methods) free(methods);
            RebaseLog(@"CLASS %@ -> [%@]", clsName, [mNames componentsJoinedByString:@", "]);
        }
    }
    free(classes);
}

__attribute__((constructor))
static void InitClawdAIPass(void) {
    @autoreleasepool {
        gOrigDidReceiveMap = [NSMutableDictionary dictionary];
        gOrigDidCompleteMap = [NSMutableDictionary dictionary];
        gTaskBuffers = [NSMutableDictionary dictionary];
        gLock = [[NSLock alloc] init];

        RebaseLog(@"=== ClawdAI_Bypass v3 загружен в %@ ===", [[NSBundle mainBundle] bundleIdentifier]);

        ClearRevenueCatCache();
        DumpMainBinaryClasses();

        Class sessionCls = objc_getClass("NSURLSession");
        if (sessionCls) {
            Method m1 = class_getInstanceMethod(sessionCls, @selector(dataTaskWithRequest:completionHandler:));
            if (m1) {
                orig_dataTaskWithRequest = (DataTaskReqImp)method_getImplementation(m1);
                method_setImplementation(m1, (IMP)hook_dataTaskWithRequest);
            }

            Method m2 = class_getInstanceMethod(sessionCls, @selector(dataTaskWithURL:completionHandler:));
            if (m2) {
                orig_dataTaskWithURL = (DataTaskURLImp)method_getImplementation(m2);
                method_setImplementation(m2, (IMP)hook_dataTaskWithURL);
            }

            Class sessionMeta = object_getClass((id)sessionCls);
            Method m3 = class_getClassMethod(sessionMeta, @selector(sessionWithConfiguration:delegate:delegateQueue:));
            if (m3) {
                orig_sessionWithConfig = (SessionWithConfigImp)method_getImplementation(m3);
                method_setImplementation(m3, (IMP)hook_sessionWithConfig);
            }
            RebaseLog(@"Сетевые перехватчики v3 установлены");
        }
    }
}
