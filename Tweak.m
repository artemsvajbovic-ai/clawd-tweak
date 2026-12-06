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
// 1. Пополнение кредитов на сервере через /admin/credits/add
// ============================================================================

static NSString *gSavedUserID = nil;
static BOOL gCreditsAdded = NO;

static void TriggerServerCreditsAddIfReady(void) {
    if (gCreditsAdded) return;
    if (gSavedUserID.length == 0) {
        NSString *udUid = [[NSUserDefaults standardUserDefaults] stringForKey:@"clawd_user_id"];
        if (udUid.length > 0) gSavedUserID = udUid;
    }
    if (gSavedUserID.length == 0) return;

    gCreditsAdded = YES;
    NSURL *url = [NSURL URLWithString:@"https://deepclawdeai.rad-wi.com/admin/credits/add"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    NSDictionary *payload = @{
        @"user_id": gSavedUserID,
        @"amount": @15000
    };
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)resp;
        NSString *body = data.length > 0 ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"<empty>";
        RebaseLog(@"CREDITS ADDED -> HTTP %ld: %@", (long)http.statusCode, body);
    }];
    [task resume];
}

// ============================================================================
// 2. RevenueCat JSON (YearProAccess) + диагностика трафика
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
           [lower containsString:@"/images/styles"] ||
           [lower containsString:@"/admin/credits/"];
}

static NSData *ExtractRequestBodySnapshot(NSURLRequest *req) {
    if (!req) return nil;
    if (req.HTTPBody.length > 0) {
        return req.HTTPBody;
    }
    if (req.HTTPBodyStream) {
        NSURLRequest *copied = [req copy];
        NSInputStream *stream = copied.HTTPBodyStream;
        if (!stream) return nil;
        [stream open];
        NSMutableData *acc = [NSMutableData data];
        uint8_t buffer[4096];
        while ([stream hasBytesAvailable]) {
            NSInteger readBytes = [stream read:buffer maxLength:sizeof(buffer)];
            if (readBytes > 0) {
                [acc appendBytes:buffer length:(NSUInteger)readBytes];
            } else {
                break;
            }
            if (acc.length > 32768) break;
        }
        [stream close];
        if (acc.length > 0) return acc;
    }
    return nil;
}

static void LogBackendRequestStart(NSURLRequest *req, NSData *bodySnapshot) {
    NSString *urlStr = req.URL.absoluteString ?: @"";
    if (![urlStr containsString:@"deepclawdeai.rad-wi.com"]) return;
    if ([urlStr containsString:@"/media/"]) return;
    if (![req.HTTPMethod isEqualToString:@"POST"] && ![req.HTTPMethod isEqualToString:@"PUT"] && ![req.HTTPMethod isEqualToString:@"PATCH"]) {
        return;
    }

    NSString *reqBody = @"<empty>";
    if (bodySnapshot.length > 0) {
        NSString *str = [[NSString alloc] initWithData:bodySnapshot encoding:NSUTF8StringEncoding];
        reqBody = str ?: [NSString stringWithFormat:@"<binary %lu bytes>", (unsigned long)bodySnapshot.length];
    }
    if (reqBody.length > 2000) {
        reqBody = [[reqBody substringToIndex:2000] stringByAppendingString:@"..."];
    }
    RebaseLog(@"OUT %@ %@ | BODY: %@", req.HTTPMethod, urlStr, reqBody);
}

static void LogBackendTraffic(NSURLRequest *req, NSData *cachedReqBody, NSURLResponse *resp, NSData *respData) {
    NSString *urlStr = req.URL.absoluteString ?: @"";
    if (![urlStr containsString:@"deepclawdeai.rad-wi.com"]) return;
    if ([urlStr containsString:@"/media/"]) return;

    NSData *effectiveReqBody = cachedReqBody.length > 0 ? cachedReqBody : req.HTTPBody;
    NSString *reqBody = @"<empty>";
    if (effectiveReqBody.length > 0) {
        NSString *str = [[NSString alloc] initWithData:effectiveReqBody encoding:NSUTF8StringEncoding];
        reqBody = str ?: [NSString stringWithFormat:@"<binary %lu bytes>", (unsigned long)effectiveReqBody.length];
    }
    if (reqBody.length > 1500) {
        reqBody = [[reqBody substringToIndex:1500] stringByAppendingString:@"..."];
    }

    NSHTTPURLResponse *http = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)resp : nil;
    NSString *respBody = respData.length > 0
        ? [[NSString alloc] initWithData:respData encoding:NSUTF8StringEncoding]
        : @"<empty>";

    BOOL isModelsEndpoint = [urlStr hasSuffix:@"/models"] || [urlStr containsString:@"/models/"];
    NSUInteger maxRespLen = isModelsEndpoint ? 12000 : 1200;
    if (respBody.length > maxRespLen) {
        respBody = [[respBody substringToIndex:maxRespLen] stringByAppendingString:@"..."];
    }

    RebaseLog(@"API %@ %@ | REQ: %@ | HTTP %ld | RESP: %@",
              req.HTTPMethod ?: @"GET",
              urlStr,
              reqBody,
              (long)http.statusCode,
              respBody);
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
        TriggerServerCreditsAddIfReady();
    }

    BOOL modified = NO;
    if ([root[@"is_pro"] isKindOfClass:[NSNumber class]]) {
        root[@"is_pro"] = @YES;
        modified = YES;
    }
    if ([urlStr containsString:@"/auth/"] || [urlStr containsString:@"/set-plan"]) {
        root[@"is_pro"] = @YES;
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
// 3. Перехват NSURLSession
// ============================================================================

typedef NSURLSessionDataTask *(*DataTaskReqImp)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));
static DataTaskReqImp orig_dataTaskWithRequest = NULL;

static NSMutableDictionary<NSString *, NSValue *> *gOrigDidReceiveMap = nil;
static NSMutableDictionary<NSString *, NSValue *> *gOrigDidCompleteMap = nil;
static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers = nil;
static NSMutableDictionary<NSNumber *, NSData *> *gTaskReqBodies = nil;
static NSLock *gLock = nil;

static NSURLSessionDataTask *hook_dataTaskWithRequest(
    id self, SEL _cmd, NSURLRequest *request,
    void (^completionHandler)(NSData *, NSURLResponse *, NSError *)
) {
    NSString *urlStr = request.URL.absoluteString ?: @"";
    if (ShouldSkipURL(urlStr)) {
        return orig_dataTaskWithRequest(self, _cmd, request, completionHandler);
    }

    NSData *reqBodySnap = ExtractRequestBodySnapshot(request);
    LogBackendRequestStart(request, reqBodySnap);

    if (!completionHandler) {
        NSURLSessionDataTask *task = orig_dataTaskWithRequest(self, _cmd, request, nil);
        if (task && reqBodySnap.length > 0) {
            [gLock lock];
            gTaskReqBodies[@(task.taskIdentifier)] = reqBodySnap;
            [gLock unlock];
        }
        return task;
    }

    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *resp, NSError *err) {
        LogBackendTraffic(request, reqBodySnap, resp, data);
        NSURLResponse *finalResp = PatchHTTPResponseIfNeeded(resp, urlStr);
        NSData *patched = PatchSubscriptionJSON(data, urlStr);
        completionHandler(patched, finalResp, err);
    };
    return orig_dataTaskWithRequest(self, _cmd, request, wrapped);
}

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

    [gLock lock];
    NSValue *recvVal = gOrigDidReceiveMap[clsKey];
    NSValue *compVal = gOrigDidCompleteMap[clsKey];
    NSNumber *tKey = @(task.taskIdentifier);
    NSMutableData *buf = gTaskBuffers[tKey];
    NSData *cachedReqBody = gTaskReqBodies[tKey];
    [gTaskBuffers removeObjectForKey:tKey];
    [gTaskReqBodies removeObjectForKey:tKey];
    [gLock unlock];

    if (!ShouldSkipURL(urlStr) && (buf.length > 0 || IsRevenueCatCustomerInfoURL(urlStr)) &&
        recvVal && [task isKindOfClass:[NSURLSessionDataTask class]]) {
        LogBackendTraffic(req, cachedReqBody, task.response, buf);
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
        gTaskReqBodies = [NSMutableDictionary dictionary];
        gLock = [[NSLock alloc] init];

        RebaseLog(@"=== ClawdAI_Bypass v14 (Diag Stream & Models) загружен ===");
        ClearRevenueCatCache();

        Class sessionCls = objc_getClass("NSURLSession");
        if (sessionCls) {
            Method m1 = class_getInstanceMethod(sessionCls, @selector(dataTaskWithRequest:completionHandler:));
            if (m1) {
                orig_dataTaskWithRequest = (DataTaskReqImp)method_getImplementation(m1);
                method_setImplementation(m1, (IMP)hook_dataTaskWithRequest);
            }

            Class sessionMeta = object_getClass((id)sessionCls);
            Method m3 = class_getClassMethod(sessionMeta, @selector(sessionWithConfiguration:delegate:delegateQueue:));
            if (m3) {
                orig_sessionWithConfig = (SessionWithConfigImp)method_getImplementation(m3);
                method_setImplementation(m3, (IMP)hook_sessionWithConfig);
            }
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            TriggerServerCreditsAddIfReady();
        });
    }
}
