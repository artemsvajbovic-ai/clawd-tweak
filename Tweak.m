#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers;
static NSLock *gLock;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidReceiveMap;
static NSMutableDictionary<NSValue *, NSValue *> *gOrigDidCompleteMap;

static IMP orig_dataTaskWithRequest = NULL;
static IMP orig_sessionWithConfig = NULL;

#pragma mark - Логирование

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

#pragma mark - Рекурсивный патчинг JSON (булевые, числовые и строковые тарифы)

static id DeepPatchJSONObject(id obj, BOOL *didModify) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *mut = [(NSDictionary *)obj mutableCopy];
        for (NSString *key in [mut allKeys]) {
            NSString *lower = [key lowercaseString];
            id val = mut[key];

            // 1. Булевые / числовые флаги
            if ([val isKindOfClass:[NSNumber class]]) {
                if ([lower isEqualToString:@"is_pro"] ||
                    [lower isEqualToString:@"ispro"] ||
                    [lower isEqualToString:@"is_premium"] ||
                    [lower isEqualToString:@"ispremium"] ||
                    [lower isEqualToString:@"is_vip"] ||
                    [lower isEqualToString:@"has_subscription"] ||
                    [lower isEqualToString:@"has_active_subscription"] ||
                    [lower isEqualToString:@"subscribed"] ||
                    [lower isEqualToString:@"is_subscribed"] ||
                    [lower isEqualToString:@"is_active"] ||
                    [lower isEqualToString:@"is_paid"] ||
                    [lower isEqualToString:@"is_unlimited"] ||
                    [lower isEqualToString:@"is_unlimited_messages"] ||
                    [lower isEqualToString:@"unlocked"] ||
                    [lower isEqualToString:@"is_unlocked"]) {
                    if (![val boolValue]) {
                        mut[key] = @YES;
                        if (didModify) *didModify = YES;
                    }
                    continue;
                }
                if ([lower containsString:@"credit"] ||
                    [lower containsString:@"balance"] ||
                    [lower containsString:@"tokens"] ||
                    [lower containsString:@"coins"] ||
                    [lower containsString:@"quota"] ||
                    [lower containsString:@"limit"] ||
                    [lower containsString:@"remaining"]) {
                    if ([val integerValue] >= 0 && [val integerValue] < 10000) {
                        mut[key] = @99999;
                        if (didModify) *didModify = YES;
                    }
                    continue;
                }
            }

            // 2. Строковые поля тарифа / статуса подписки
            if ([val isKindOfClass:[NSString class]]) {
                NSString *valLower = [(NSString *)val lowercaseString];
                if ([lower isEqualToString:@"plan"] ||
                    [lower isEqualToString:@"tier"] ||
                    [lower isEqualToString:@"subscription_tier"] ||
                    [lower isEqualToString:@"subscription_plan"] ||
                    [lower isEqualToString:@"plan_type"] ||
                    [lower isEqualToString:@"account_type"]) {
                    if ([valLower isEqualToString:@"free"] || [valLower isEqualToString:@"basic"] || [valLower isEqualToString:@"none"]) {
                        mut[key] = @"pro";
                        if (didModify) *didModify = YES;
                        continue;
                    }
                }
                if ([lower isEqualToString:@"subscription_status"] ||
                    [lower isEqualToString:@"sub_status"]) {
                    if ([valLower isEqualToString:@"inactive"] || [valLower isEqualToString:@"expired"] || [valLower isEqualToString:@"none"] || [valLower isEqualToString:@"free"]) {
                        mut[key] = @"active";
                        if (didModify) *didModify = YES;
                        continue;
                    }
                }
            }

            mut[key] = DeepPatchJSONObject(val, didModify);
        }
        return mut;
    } else if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *arr = [NSMutableArray array];
        for (id item in (NSArray *)obj) {
            [arr addObject:DeepPatchJSONObject(item, didModify)];
        }
        return arr;
    }
    return obj;
}

static NSData *PatchHTTPResponseIfNeeded(NSURL *url, NSData *originalData) {
    NSString *urlStr = url.absoluteString;
    if (!urlStr || originalData.length == 0) return originalData;

    if (![urlStr containsString:@"ai-friend.io"]) {
        return originalData;
    }

    NSString *rawStr = [[NSString alloc] initWithData:originalData encoding:NSUTF8StringEncoding];
    
    // Логируем ключевые ответы сервера для анализа структуры JSON
    if ([urlStr containsString:@"/api/profile"] ||
        [urlStr containsString:@"/api/check-auth"] ||
        [urlStr containsString:@"/api/subscription"] ||
        [urlStr containsString:@"/api/billing"] ||
        [urlStr containsString:@"/api/plans"] ||
        [urlStr containsString:@"/api/awareness/state"]) {
        BypassLog(@"RAW [%@] -> %@", url.path, rawStr);
    } else {
        BypassLog(@"HTTP [%@]", url.path);
    }

    id jsonObj = [NSJSONSerialization JSONObjectWithData:originalData options:0 error:nil];
    if (jsonObj) {
        BOOL modified = NO;
        id patchedObj = DeepPatchJSONObject(jsonObj, &modified);
        if (modified) {
            NSData *patchedData = [NSJSONSerialization dataWithJSONObject:patchedObj options:0 error:nil];
            if (patchedData) {
                NSString *patchedStr = [[NSString alloc] initWithData:patchedData encoding:NSUTF8StringEncoding];
                BypassLog(@"PATCHED [%@] -> %@", url.path, patchedStr);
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
            completionHandler(finalData, response, error);
        };
        return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest)(self, _cmd, request, wrappedHandler);
    }

    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequest)(self, _cmd, request, completionHandler);
}

static void hook_didReceiveData(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *dataTask, NSData *data) {
    NSString *urlStr = dataTask.currentRequest.URL.absoluteString ?: dataTask.originalRequest.URL.absoluteString;
    if (urlStr && [urlStr containsString:@"ai-friend.io"]) {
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

    if (urlStr && [urlStr containsString:@"ai-friend.io"]) {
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

    BypassLog(@"=== AIFriend_Bypass v2 Loaded ===");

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
