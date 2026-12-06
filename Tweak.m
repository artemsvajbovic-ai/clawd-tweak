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
// 1. Сканер всех API-строк из главного бинарника Clawd AI
// ============================================================================

static void ScanMainBinaryAPIStrings(void) {
    NSString *execPath = [[NSBundle mainBundle] executablePath];
    NSString *outPath = DocumentsFilePath(@"api_strings.txt");
    if (!execPath || !outPath) return;

    NSData *binData = [NSData dataWithContentsOfFile:execPath];
    if (!binData || binData.length == 0) {
        RebaseLog(@"Не удалось прочитать бинарник: %@", execPath);
        return;
    }

    const uint8_t *bytes = (const uint8_t *)binData.bytes;
    NSUInteger len = binData.length;

    NSMutableOrderedSet<NSString *> *apiStrings = [NSMutableOrderedSet orderedSet];
    NSMutableData *current = [NSMutableData data];

    NSArray *keywords = @[
        @"rad-wi", @"admin", @"credit", @"plan", @"user", @"image",
        @"generate", @"auth", @"subscri", @"purchas", @"receipt",
        @"webhook", @"grant", @"balance", @"token", @"quota", @"limit",
        @"topup", @"pack", @"iap", @"store", @"verify", @"sync"
    ];

    for (NSUInteger i = 0; i < len; i++) {
        uint8_t c = bytes[i];
        if (c >= 0x20 && c <= 0x7E) {
            [current appendBytes:&c length:1];
        } else {
            if (current.length >= 4 && current.length <= 240) {
                NSString *s = [[NSString alloc] initWithData:current encoding:NSUTF8StringEncoding];
                if (s && ![s containsString:@" "]) {
                    NSString *lower = [s lowercaseString];
                    BOOL isPath = ([s hasPrefix:@"/"] && s.length > 2 && ![s hasPrefix:@"//"] &&
                                   ![lower hasPrefix:@"/usr/"] && ![lower hasPrefix:@"/system/"] &&
                                   ![lower hasPrefix:@"/library/"] && ![lower hasPrefix:@"/private/"] &&
                                   ![lower hasPrefix:@"/var/"] && ![lower hasPrefix:@"/dev/"]);
                    BOOL hasHttp = [lower hasPrefix:@"http://"] || [lower hasPrefix:@"https://"];
                    BOOL hasKeyword = NO;
                    for (NSString *kw in keywords) {
                        if ([lower containsString:kw] && ([s containsString:@"/"] || [s containsString:@"_"])) {
                            hasKeyword = YES;
                            break;
                        }
                    }

                    if (isPath || hasHttp || hasKeyword) {
                        [apiStrings addObject:s];
                    }
                }
            }
            [current setLength:0];
        }
    }

    NSMutableString *report = [NSMutableString stringWithFormat:@"=== API & Endpoint Scan (%lu строк) ===\n\n", (unsigned long)apiStrings.count];
    for (NSString *item in apiStrings) {
        [report appendFormat:@"%@\n", item];
    }

    [report writeToFile:outPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    RebaseLog(@"Сканирование завершено: найдено %lu строк, сохранено в api_strings.txt", (unsigned long)apiStrings.count);

    // Дополнительно проверяем, открыт ли /openapi.json на бэкенде
    NSURL *openApiURL = [NSURL URLWithString:@"https://deepclawdeai.rad-wi.com/openapi.json"];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:openApiURL completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)resp;
        RebaseLog(@"Проверка /openapi.json -> HTTP %ld (bytes=%lu)", (long)http.statusCode, (unsigned long)data.length);
        if (http.statusCode == 200 && data.length > 0) {
            NSString *schemaPath = DocumentsFilePath(@"openapi_schema.json");
            if (schemaPath) {
                [data writeToFile:schemaPath atomically:YES];
                RebaseLog(@"Схема OpenAPI сохранена в openapi_schema.json!");
            }
        }
    }];
    [task resume];
}

// ============================================================================
// 2. RevenueCat JSON (YearProAccess) + патч клиентского UI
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
           [lower containsString:@"openapi.json"];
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
// 3. Перехват NSURLSession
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

        RebaseLog(@"=== ClawdAI_Bypass v8 (API Scanner) загружен ===");
        ClearRevenueCatCache();
        ScanMainBinaryAPIStrings();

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
    }
}
