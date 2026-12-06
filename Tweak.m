#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *DocumentsFilePath(NSString *filename) {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (paths.count > 0) {
        return [paths[0] stringByAppendingPathComponent:filename];
    }
    return nil;
}

static void RebaseLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSLog(@"[ClawdAIPass] %@", msg);

    static NSString *logPath = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logPath = DocumentsFilePath(@"rebase_clawd.log");
        if (logPath) {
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
// 1. Автоматическое пополнение кредитов через /admin/credits/add и /update
// ============================================================================

static NSString *gSavedAuthHeader = nil;
static NSString *gSavedUserID = nil;
static BOOL gCreditsTopupAttempted = NO;

static void SendCreditAdminRequest(NSString *endpoint, NSDictionary *payload, NSString *authHeader) {
    NSURL *url = [NSURL URLWithString:[@"https://deepclawdeai.rad-wi.com" stringByAppendingString:endpoint]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    if (authHeader.length > 0) {
        [req setValue:authHeader forHTTPHeaderField:@"Authorization"];
    }
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)resp;
        NSString *body = data.length > 0 ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"<empty>";
        RebaseLog(@"ADMIN CREDIT TEST [%@] payload=%@ -> HTTP %ld: %@", endpoint, payload, (long)http.statusCode, body);
    }];
    [task resume];
}

static void TriggerServerCreditsTopupIfReady(void) {
    if (gCreditsTopupAttempted) return;
    if (gSavedUserID.length == 0) {
        NSString *udUid = [[NSUserDefaults standardUserDefaults] stringForKey:@"clawd_user_id"];
        if (udUid.length > 0) gSavedUserID = udUid;
    }
    if (gSavedUserID.length == 0) return;

    gCreditsTopupAttempted = YES;
    RebaseLog(@"Запуск авто-пополнения кредитов для user_id=%@ (auth=%@)", gSavedUserID, gSavedAuthHeader ? @"YES" : @"NO");

    // Пробуем стандартные сигнатуры FastAPI для /admin/credits/add и /admin/credits/update
    SendCreditAdminRequest(@"/admin/credits/add", @{
        @"user_id": gSavedUserID,
        @"credits": @15000,
        @"amount": @15000
    }, gSavedAuthHeader);

    SendCreditAdminRequest(@"/admin/credits/update", @{
        @"user_id": gSavedUserID,
        @"image_credits": @15000,
        @"credits": @15000
    }, gSavedAuthHeader);
}

// ============================================================================
// 2. Дамп методов AdminService и OnboardingUPSellViewConrtroller
// ============================================================================

static void DumpTargetClassMethods(void) {
    for (NSString *clsName in @[@"Clawd_AI.AdminService", @"Clawd_AI.OnboardingUPSellViewConrtroller", @"Clawd_AI.ImageGenSheetVC"]) {
        Class cls = objc_getClass([clsName UTF8String]);
        if (!cls) continue;
        unsigned int mCount = 0;
        Method *methods = class_copyMethodList(cls, &mCount);
        NSMutableArray *list = [NSMutableArray array];
        for (unsigned int i = 0; i < mCount; i++) {
            [list addObject:NSStringFromSelector(method_getName(methods[i]))];
        }
        if (methods) free(methods);
        RebaseLog(@"METHODS %@ -> [%@]", clsName, [list componentsJoinedByString:@", "]);
    }
}

// ============================================================================
// 3. RevenueCat JSON (YearProAccess) + патч ответов сервера
// ============================================================================

static BOOL IsRevenueCatCustomerInfoURL(NSString *urlStr) {
    if (!urlStr) return NO;
    NSString *lower = [urlStr lowercaseString];
    if (![lower containsString:@"revenuecat.com"]) return NO;
    if ([lower containsString:@"/offerings"] || [lower containsString:@"/products"] || [lower containsString:@"/product_entitlement_mapping"]) {
        return NO;
    }
    return [lower containsString:@"/subscribers"] || [lower containsString:@"/receipts"];
}

static NSString *ExtractUserIDFromRCURL(NSString *urlStr) {
    NSRange r = [urlStr rangeOfString:@"/subscribers/"];
    if (r.location == NSNotFound) return nil;
    NSString *tail = [urlStr substringFromIndex:r.location + r.length];
    NSRange slash = [tail rangeOfString:@"/"];
    if (slash.location != NSNotFound) tail = [tail substringToIndex:slash.location];
    NSRange q = [tail rangeOfString:@"?"];
    if (q.location != NSNotFound) tail = [tail substringToIndex:q.location];
    NSString *decoded = [tail stringByRemovingPercentEncoding] ?: tail;
    if (decoded.length == 0 || [decoded isEqualToString:@"identify"]) return nil;
    return decoded;
}

static NSMutableDictionary *BuildFakeSubscriberDict(NSDictionary *existingSubscriber, NSString *urlStr) {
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
        @"store_transaction_id": @"2000000849123456",
        @"original_transaction_id": @"2000000849123456",
        @"unsubscribe_detected_at": [NSNull null],
        @"billing_issues_detected_at": [NSNull null]
    };

    NSDictionary *fakeYearEnt = @{
        @"expires_date": @"2099-12-31T23:59:59Z",
        @"purchase_date": @"2024-01-01T00:00:00Z",
        @"product_identifier": @"com.deepclawdai.clawdai.yearly",
        @"grace_period_expires_date": [NSNull null]
    };

    subscriber[@"subscriptions"] = [@{
        @"com.deepclawdai.clawdai.yearly": fakeSub
    } mutableCopy];

    subscriber[@"entitlements"] = [@{
        @"YearProAccess": fakeYearEnt
    } mutableCopy];

    if (!subscriber[@"original_app_user_id"]) {
        NSString *uid = ExtractUserIDFromRCURL(urlStr) ?: @"$RCAnonymousID:rebase_unlocked";
        subscriber[@"original_app_user_id"] = uid;
    }
    if (!subscriber[@"first_seen"]) {
        subscriber[@"first_seen"] = @"2024-01-01T00:00:00Z";
    }
    return subscriber;
}

static BOOL ShouldSkipURL(NSString *urlStr) {
    if (!urlStr || urlStr.length == 0) return YES;
    NSString *lower = [urlStr lowercaseString];
    return [lower containsString:@"google-analytics"] ||
           [lower containsString:@"crashlytics"] ||
           [lower containsString:@"app-measurement.com"] ||
           [lower containsString:@"firebaselogging"] ||
           [lower containsString:@"/media/"] ||
           [lower containsString:@"/models"] ||
           [lower containsString:@"/images/styles"] ||
           [lower containsString:@"/admin/credits/"];
}

static NSData *PatchSubscriptionJSON(NSData *originalData, NSString *urlStr) {
    if (ShouldSkipURL(urlStr)) return originalData;

    if (IsRevenueCatCustomerInfoURL(urlStr)) {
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
        root[@"subscriber"] = BuildFakeSubscriberDict(origDict[@"subscriber"], urlStr);

        NSData *patched = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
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
    if ([root[@"user_id"] isKindOfClass:[NSString class]]) {
        gSavedUserID = root[@"user_id"];
        TriggerServerCreditsTopupIfReady();
    }

    BOOL modified = NO;
    if ([root[@"is_pro"] isKindOfClass:[NSNumber class]]) {
        root[@"is_pro"] = @YES;
        modified = YES;
    }
    if (root[@"image_credits"] != nil) {
        root[@"image_credits"] = @15000;
        modified = YES;
    }
    if (root[@"messages_remaining"] != nil) {
        root[@"messages_remaining"] = @9999;
        modified = YES;
    }
    if ([urlStr containsString:@"/auth/"] || [urlStr containsString:@"/credits"] || [urlStr containsString:@"/set-plan"]) {
        root[@"is_pro"] = @YES;
        root[@"image_credits"] = @15000;
        root[@"plan"] = @{
            @"id": @"e15c9244-e374-4a66-a50e-e1ec9bdebf57",
            @"name": @"YearProAccess",
            @"image_credits_granted": @15000,
            @"is_unlimited_messages": @YES,
            @"price": @"0.00"
        };
        modified = YES;
    }

    if (!modified) return originalData;
    NSData *newData = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
    return newData ?: originalData;
}

static NSURLResponse *PatchHTTPResponseIfNeeded(NSURLResponse *response, NSString *urlStr) {
    if (!IsRevenueCatCustomerInfoURL(urlStr)) return response;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        NSHTTPURLResponse *httpResp = (NSHTTPURLResponse *)response;
        if (httpResp.statusCode >= 400 && httpResp.URL) {
            return [[NSHTTPURLResponse alloc] initWithURL:httpResp.URL
                                               statusCode:200
                                              HTTPVersion:@"HTTP/1.1"
                                             headerFields:httpResp.allHeaderFields];
        }
    }
    return response;
}

// ============================================================================
// 4. Перехват NSURLSession + захват Authorization заголовка
// ============================================================================

static void CaptureAuthAndLogRequest(NSURLRequest *request, NSData *explicitBody) {
    NSString *urlStr = request.URL.absoluteString ?: @"";
    if (![urlStr containsString:@"rad-wi.com"]) return;

    NSString *auth = request.allHTTPHeaderFields[@"Authorization"];
    if (auth.length > 0 && !gSavedAuthHeader) {
        gSavedAuthHeader = [auth copy];
        RebaseLog(@"Захвачен Authorization токен!");
        TriggerServerCreditsTopupIfReady();
    }

    if ([urlStr containsString:@"/admin/credits/"] || [urlStr containsString:@"/set-plan"]) {
        NSData *bodyData = explicitBody ?: request.HTTPBody;
        NSString *bodyStr = bodyData.length > 0 ? [[NSString alloc] initWithData:bodyData encoding:NSUTF8StringEncoding] : @"<empty>";
        RebaseLog(@"OUT %@ %@ | BODY: %@", request.HTTPMethod ?: @"GET", urlStr, bodyStr);
    }
}

typedef NSURLSessionDataTask *(*DataTaskReqImp)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));
static DataTaskReqImp orig_dataTaskWithRequest = NULL;

static NSURLSessionDataTask *hook_dataTaskWithRequest(
    id self, SEL _cmd, NSURLRequest *request,
    void (^completionHandler)(NSData *, NSURLResponse *, NSError *)
) {
    NSString *urlStr = request.URL.absoluteString ?: @"";
    CaptureAuthAndLogRequest(request, nil);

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

typedef NSURLSessionDataTask *(*DataTaskReqOnlyImp)(id, SEL, NSURLRequest *);
static DataTaskReqOnlyImp orig_dataTaskWithRequestOnly = NULL;

static NSURLSessionDataTask *hook_dataTaskWithRequestOnly(id self, SEL _cmd, NSURLRequest *request) {
    CaptureAuthAndLogRequest(request, nil);
    return orig_dataTaskWithRequestOnly(self, _cmd, request);
}

typedef NSURLSessionUploadTask *(*UploadTaskDataImp)(id, SEL, NSURLRequest *, NSData *);
static UploadTaskDataImp orig_uploadTaskWithRequestFromData = NULL;

static NSURLSessionUploadTask *hook_uploadTaskWithRequestFromData(id self, SEL _cmd, NSURLRequest *request, NSData *bodyData) {
    CaptureAuthAndLogRequest(request, bodyData);
    return orig_uploadTaskWithRequestFromData(self, _cmd, request, bodyData);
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
    NSURLRequest *req = task.currentRequest ?: task.originalRequest;
    NSString *urlStr = req.URL.absoluteString ?: @"";
    NSString *clsKey = NSStringFromClass(object_getClass(self));

    if (req) CaptureAuthAndLogRequest(req, nil);

    [gLock lock];
    NSValue *recvVal = gOrigDidReceiveMap[clsKey];
    NSValue *compVal = gOrigDidCompleteMap[clsKey];
    NSNumber *tKey = @(task.taskIdentifier);
    NSMutableData *buf = gTaskBuffers[tKey];
    [gTaskBuffers removeObjectForKey:tKey];
    [gLock unlock];

    if (!ShouldSkipURL(urlStr) && (buf.length > 0 || IsRevenueCatCustomerInfoURL(urlStr)) &&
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
        }
        [gLock unlock];
    }
    return orig_sessionWithConfig(self, _cmd, config, delegate, queue);
}

static void ClearRevenueCatCache(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDictionary *dict = [defaults dictionaryRepresentation];
    for (NSString *key in dict.allKeys) {
        if ([key containsString:@"revenuecat"] || [key containsString:@"RevenueCat"]) {
            [defaults removeObjectForKey:key];
        }
    }
    [defaults synchronize];
}

__attribute__((constructor))
static void InitClawdAIPass(void) {
    @autoreleasepool {
        gOrigDidReceiveMap = [NSMutableDictionary dictionary];
        gOrigDidCompleteMap = [NSMutableDictionary dictionary];
        gTaskBuffers = [NSMutableDictionary dictionary];
        gLock = [[NSLock alloc] init];

        RebaseLog(@"=== ClawdAI_Bypass v9 (Admin Credits) загружен ===");
        ClearRevenueCatCache();
        DumpTargetClassMethods();

        Class sessionCls = objc_getClass("NSURLSession");
        if (sessionCls) {
            Method m1 = class_getInstanceMethod(sessionCls, @selector(dataTaskWithRequest:completionHandler:));
            if (m1) {
                orig_dataTaskWithRequest = (DataTaskReqImp)method_getImplementation(m1);
                method_setImplementation(m1, (IMP)hook_dataTaskWithRequest);
            }

            Method m1Only = class_getInstanceMethod(sessionCls, @selector(dataTaskWithRequest:));
            if (m1Only) {
                orig_dataTaskWithRequestOnly = (DataTaskReqOnlyImp)method_getImplementation(m1Only);
                method_setImplementation(m1Only, (IMP)hook_dataTaskWithRequestOnly);
            }

            Method mUp = class_getInstanceMethod(sessionCls, @selector(uploadTaskWithRequest:fromData:));
            if (mUp) {
                orig_uploadTaskWithRequestFromData = (UploadTaskDataImp)method_getImplementation(mUp);
                method_setImplementation(mUp, (IMP)hook_uploadTaskWithRequestFromData);
            }

            Class sessionMeta = object_getClass((id)sessionCls);
            Method m3 = class_getClassMethod(sessionMeta, @selector(sessionWithConfiguration:delegate:delegateQueue:));
            if (m3) {
                orig_sessionWithConfig = (SessionWithConfigImp)method_getImplementation(m3);
                method_setImplementation(m3, (IMP)hook_sessionWithConfig);
            }
        }

        // Если user_id уже сохранён в UserDefaults с прошлого входа, пробуем пополнить сразу через 2 секунды
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            TriggerServerCreditsTopupIfReady();
        });
    }
}
