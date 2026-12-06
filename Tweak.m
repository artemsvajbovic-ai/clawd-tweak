#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// Пишем лог и в системный NSLog, и в Documents/rebase_clawd.log (видно в приложении "Файлы")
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
// 1. Патч JSON-ответа RevenueCat и кастомного API
// ============================================================================

static BOOL IsInterestingURL(NSString *urlStr) {
    if (!urlStr || urlStr.length == 0) return NO;
    NSString *lower = [urlStr lowercaseString];
    return [lower containsString:@"revenuecat"] ||
           [lower containsString:@"subscribers"] ||
           [lower containsString:@"offerings"] ||
           [lower containsString:@"receipt"] ||
           [lower containsString:@"entitle"] ||
           [lower containsString:@"subscri"] ||
           [lower containsString:@"premium"] ||
           [lower containsString:@"clawd"] ||
           [lower containsString:@"user"] ||
           [lower containsString:@"account"] ||
           [lower containsString:@"quota"] ||
           [lower containsString:@"limit"] ||
           [lower containsString:@"plan"];
}

static NSData *PatchSubscriptionJSON(NSData *originalData, NSString *urlStr) {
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

    // 1) Стандартный ответ RevenueCat (/v1/subscribers/<app_user_id>)
    if ([root[@"subscriber"] isKindOfClass:[NSMutableDictionary class]]) {
        NSMutableDictionary *subscriber = root[@"subscriber"];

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

        NSMutableDictionary *subs = [subscriber[@"subscriptions"] isKindOfClass:[NSMutableDictionary class]]
            ? subscriber[@"subscriptions"] : [NSMutableDictionary dictionary];
        subs[@"pro_yearly"] = fakeSub;
        subs[@"pro_monthly"] = fakeSub;
        subscriber[@"subscriptions"] = subs;

        NSMutableDictionary *entitlements = [subscriber[@"entitlements"] isKindOfClass:[NSMutableDictionary class]]
            ? subscriber[@"entitlements"] : [NSMutableDictionary dictionary];

        NSArray *existingKeys = [entitlements allKeys];
        for (NSString *key in existingKeys) {
            entitlements[key] = fakeEntitlement;
        }
        entitlements[@"pro"] = fakeEntitlement;
        entitlements[@"premium"] = fakeEntitlement;
        entitlements[@"plus"] = fakeEntitlement;
        entitlements[@"unlimited"] = fakeEntitlement;
        subscriber[@"entitlements"] = entitlements;

        modified = YES;
        RebaseLog(@"Патч RevenueCat JSON применён: %@", urlStr);
    }

    // 2) Поля собственного бэкенда Clawd AI (если проверка дублируется на сервере приложения)
    NSArray *boolKeys = @[
        @"is_pro", @"isPro", @"is_premium", @"isPremium",
        @"has_subscription", @"hasSubscription", @"active",
        @"subscribed", @"is_subscribed", @"isSubscribed", @"vip", @"is_vip"
    ];
    for (NSString *bKey in boolKeys) {
        if (root[bKey] != nil) {
            root[bKey] = @YES;
            modified = YES;
        }
    }
    if ([root[@"data"] isKindOfClass:[NSMutableDictionary class]]) {
        NSMutableDictionary *dataDict = root[@"data"];
        for (NSString *bKey in boolKeys) {
            if (dataDict[bKey] != nil) {
                dataDict[bKey] = @YES;
                modified = YES;
            }
        }
    }
    if ([root[@"user"] isKindOfClass:[NSMutableDictionary class]]) {
        NSMutableDictionary *userDict = root[@"user"];
        for (NSString *bKey in boolKeys) {
            if (userDict[bKey] != nil) {
                userDict[bKey] = @YES;
                modified = YES;
            }
        }
    }

    if (!modified) {
        NSString *raw = [[NSString alloc] initWithData:originalData encoding:NSUTF8StringEncoding];
        if (raw.length > 1000) raw = [[raw substringToIndex:1000] stringByAppendingString:@"..."];
        RebaseLog(@"API ответ без патча [%@]: %@", urlStr, raw);
        return originalData;
    }

    NSData *newData = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
    return newData ?: originalData;
}

// ============================================================================
// 2. Перехват NSURLSession (completionHandler + delegate для RevenueCat/Alamofire)
// ============================================================================

typedef NSURLSessionDataTask *(*DataTaskReqImp)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));
static DataTaskReqImp orig_dataTaskWithRequest = NULL;

static NSURLSessionDataTask *hook_dataTaskWithRequest(
    id self, SEL _cmd, NSURLRequest *request,
    void (^completionHandler)(NSData *, NSURLResponse *, NSError *)
) {
    NSString *urlStr = request.URL.absoluteString ?: @"";
    if (!completionHandler || !IsInterestingURL(urlStr)) {
        return orig_dataTaskWithRequest(self, _cmd, request, completionHandler);
    }

    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSData *patched = PatchSubscriptionJSON(data, urlStr);
        completionHandler(patched, resp, err);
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
    if (!completionHandler || !IsInterestingURL(urlStr)) {
        return orig_dataTaskWithURL(self, _cmd, url, completionHandler);
    }

    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSData *patched = PatchSubscriptionJSON(data, urlStr);
        completionHandler(patched, resp, err);
    };
    return orig_dataTaskWithURL(self, _cmd, url, wrapped);
}

// Для delegate-запросов (Alamofire / URLSessionDataDelegate)
static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers = nil;
static NSLock *gBufferLock = nil;

typedef void (*DidReceiveDataImp)(id, SEL, NSURLSession *, NSURLSessionDataTask *, NSData *);
static DidReceiveDataImp orig_didReceiveData = NULL;

static void hook_didReceiveData(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *dataTask, NSData *data) {
    NSString *urlStr = dataTask.currentRequest.URL.absoluteString ?: dataTask.originalRequest.URL.absoluteString ?: @"";
    if (IsInterestingURL(urlStr) && data.length > 0) {
        [gBufferLock lock];
        NSNumber *key = @(dataTask.taskIdentifier);
        NSMutableData *buf = gTaskBuffers[key];
        if (!buf) {
            buf = [NSMutableData data];
            gTaskBuffers[key] = buf;
        }
        [buf appendData:data];
        [gBufferLock unlock];
        return; // Отдадим пропатченный буфер в didCompleteWithError
    }
    if (orig_didReceiveData) {
        orig_didReceiveData(self, _cmd, session, dataTask, data);
    }
}

typedef void (*DidCompleteImp)(id, SEL, NSURLSession *, NSURLSessionTask *, NSError *);
static DidCompleteImp orig_didComplete = NULL;

static void hook_didComplete(id self, SEL _cmd, NSURLSession *session, NSURLSessionTask *task, NSError *error) {
    NSString *urlStr = task.currentRequest.URL.absoluteString ?: task.originalRequest.URL.absoluteString ?: @"";
    if (IsInterestingURL(urlStr)) {
        [gBufferLock lock];
        NSNumber *key = @(task.taskIdentifier);
        NSMutableData *buf = gTaskBuffers[key];
        [gTaskBuffers removeObjectForKey:key];
        [gBufferLock unlock];

        if (buf.length > 0 && orig_didReceiveData && [task isKindOfClass:[NSURLSessionDataTask class]]) {
            NSData *patched = PatchSubscriptionJSON(buf, urlStr);
            orig_didReceiveData(self, @selector(URLSession:dataTask:didReceiveData:), session, (NSURLSessionDataTask *)task, patched);
        }
    }
    if (orig_didComplete) {
        orig_didComplete(self, _cmd, session, task, error);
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
        Method mData = class_getInstanceMethod(delCls, @selector(URLSession:dataTask:didReceiveData:));
        Method mDone = class_getInstanceMethod(delCls, @selector(URLSession:task:didCompleteWithError:));
        if (mData && !orig_didReceiveData) {
            orig_didReceiveData = (DidReceiveDataImp)method_getImplementation(mData);
            method_setImplementation(mData, (IMP)hook_didReceiveData);
            RebaseLog(@"Hooked delegate didReceiveData on %s", class_getName(delCls));
        }
        if (mDone && !orig_didComplete) {
            orig_didComplete = (DidCompleteImp)method_getImplementation(mDone);
            method_setImplementation(mDone, (IMP)hook_didComplete);
            RebaseLog(@"Hooked delegate didComplete on %s", class_getName(delCls));
        }
    }
    return orig_sessionWithConfig(self, _cmd, config, delegate, queue);
}

// ============================================================================
// 3. Очистка кэша RevenueCat и хуки ObjC-методов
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

static BOOL swizzled_returnYES(id self, SEL _cmd) { return YES; }
static NSDate *swizzled_expDate(id self, SEL _cmd) { return [NSDate dateWithTimeIntervalSinceNow:315360000.0]; }

static void PatchObjCMethod(Class cls, SEL sel, IMP newImp) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (m) {
        method_setImplementation(m, newImp);
        RebaseLog(@"Hooked [%s %s]", class_getName(cls), sel_getName(sel));
    }
}

__attribute__((constructor))
static void InitClawdAIPass(void) {
    @autoreleasepool {
        gTaskBuffers = [NSMutableDictionary dictionary];
        gBufferLock = [[NSLock alloc] init];

        RebaseLog(@"=== ClawdAI_Bypass загружен в %@ ===", [[NSBundle mainBundle] bundleIdentifier]);

        ClearRevenueCatCache();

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
            RebaseLog(@"Сетевые перехватчики установлены");
        }

        for (NSString *clsName in @[@"RCEntitlementInfo", @"RevenueCat.EntitlementInfo"]) {
            Class cls = objc_getClass([clsName UTF8String]);
            if (cls) {
                PatchObjCMethod(cls, @selector(isActive), (IMP)swizzled_returnYES);
                PatchObjCMethod(cls, @selector(willRenew), (IMP)swizzled_returnYES);
                PatchObjCMethod(cls, @selector(expirationDate), (IMP)swizzled_expDate);
            }
        }
    }
}
