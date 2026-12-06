#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#define LOG(fmt, ...) NSLog(@"[ClawdAIPass] " fmt, ##__VA_ARGS__)

// --- 1. Хуки на Objective-C / @objc классы RevenueCat (если присутствуют в бинарнике) ---

static BOOL swizzled_isActive(id self, SEL _cmd) {
    return YES;
}

static BOOL swizzled_willRenew(id self, SEL _cmd) {
    return YES;
}

static NSDate *swizzled_expirationDate(id self, SEL _cmd) {
    return [NSDate dateWithTimeIntervalSinceNow:315360000.0]; // +10 лет
}

static NSString *swizzled_productIdentifier(id self, SEL _cmd) {
    return @"pro_yearly";
}

static id swizzled_objectForKeyedSubscript(id self, SEL _cmd, id key) {
    if ([key isKindOfClass:[NSString class]]) {
        NSString *k = [(NSString *)key lowercaseString];
        if ([k containsString:@"pro"] || [k containsString:@"premium"] ||
            [k containsString:@"plus"] || [k containsString:@"vip"] ||
            [k containsString:@"clawd"]) {
            Class entitlementClass = objc_getClass("RCEntitlementInfo") ?: objc_getClass("RevenueCat.EntitlementInfo");
            if (entitlementClass) {
                id obj = [entitlementClass alloc];
                if ([obj respondsToSelector:@selector(init)]) {
                    return [obj init];
                }
            }
        }
    }
    return nil;
}

static NSDictionary *swizzled_active(id self, SEL _cmd) {
    Class entitlementClass = objc_getClass("RCEntitlementInfo") ?: objc_getClass("RevenueCat.EntitlementInfo");
    if (!entitlementClass) return @{};
    id info = [[entitlementClass alloc] init];
    if (!info) return @{};
    return @{
        @"pro": info,
        @"premium": info,
        @"plus": info
    };
}

static void hookMethod(Class cls, SEL sel, IMP newImp, const char *types) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (m) {
        method_setImplementation(m, newImp);
        LOG(@"Hooked [%s %s]", class_getName(cls), sel_getName(sel));
    } else {
        class_addMethod(cls, sel, newImp, types);
        LOG(@"Added [%s %s]", class_getName(cls), sel_getName(sel));
    }
}

// --- 2. Перехват и патч JSON-ответа RevenueCat / кастомного API подписки ---

typedef NSURLSessionDataTask *(*DataTaskImp)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));
static DataTaskImp orig_dataTaskWithRequest = NULL;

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

    // Стандартная структура ответа RevenueCat (/v1/subscribers/...)
    if ([root[@"subscriber"] isKindOfClass:[NSMutableDictionary class]]) {
        NSMutableDictionary *subscriber = root[@"subscriber"];

        NSDictionary *fakeSub = @{
            @"expires_date": @"2099-12-31T23:59:59Z",
            @"original_purchase_date": @"2024-01-01T00:00:00Z",
            @"purchase_date": @"2024-01-01T00:00:00Z",
            @"store": @"app_store",
            @"is_sandbox": @NO,
            @"period_type": @"normal"
        };

        NSDictionary *fakeEntitlement = @{
            @"expires_date": @"2099-12-31T23:59:59Z",
            @"purchase_date": @"2024-01-01T00:00:00Z",
            @"product_identifier": @"pro_yearly"
        };

        NSMutableDictionary *subs = [subscriber[@"subscriptions"] isKindOfClass:[NSMutableDictionary class]]
            ? subscriber[@"subscriptions"] : [NSMutableDictionary dictionary];
        subs[@"pro_yearly"] = fakeSub;
        subscriber[@"subscriptions"] = subs;

        NSMutableDictionary *entitlements = [subscriber[@"entitlements"] isKindOfClass:[NSMutableDictionary class]]
            ? subscriber[@"entitlements"] : [NSMutableDictionary dictionary];

        // Подменяем все существующие ключи entitlements + добавляем стандартные имена
        NSArray *existingKeys = [entitlements allKeys];
        for (NSString *key in existingKeys) {
            entitlements[key] = fakeEntitlement;
        }
        entitlements[@"pro"] = fakeEntitlement;
        entitlements[@"premium"] = fakeEntitlement;
        entitlements[@"plus"] = fakeEntitlement;
        subscriber[@"entitlements"] = entitlements;

        modified = YES;
        LOG(@"Патч RevenueCat JSON применён для %@", urlStr);
    }

    // Если приложение использует свой бэкенд вместо RevenueCat
    NSArray *boolKeys = @[@"is_pro", @"isPro", @"is_premium", @"isPremium", @"has_subscription", @"hasSubscription", @"active", @"subscribed"];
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

    if (!modified) {
        NSString *raw = [[NSString alloc] initWithData:originalData encoding:NSUTF8StringEncoding];
        LOG(@"Ответ API без патча [%@]: %@", urlStr, raw);
        return originalData;
    }

    NSData *newData = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
    return newData ?: originalData;
}

static NSURLSessionDataTask *swizzled_dataTaskWithRequest(
    id self,
    SEL _cmd,
    NSURLRequest *request,
    void (^completionHandler)(NSData *data, NSURLResponse *response, NSError *error)
) {
    NSString *urlStr = request.URL.absoluteString ?: @"";
    NSString *lower = [urlStr lowercaseString];

    BOOL shouldInspect = [lower containsString:@"revenuecat"] ||
                         [lower containsString:@"subscribers"] ||
                         [lower containsString:@"receipt"] ||
                         [lower containsString:@"entitle"] ||
                         [lower containsString:@"subscri"] ||
                         [lower containsString:@"premium"] ||
                         [lower containsString:@"user"] ||
                         [lower containsString:@"account"] ||
                         [lower containsString:@"plan"];

    if (!completionHandler || !shouldInspect) {
        return orig_dataTaskWithRequest(self, _cmd, request, completionHandler);
    }

    void (^wrappedHandler)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
        NSData *finalData = PatchSubscriptionJSON(data, urlStr);
        completionHandler(finalData, response, error);
    };

    return orig_dataTaskWithRequest(self, _cmd, request, wrappedHandler);
}

static void installNetworkHook(void) {
    Class sessionCls = objc_getClass("NSURLSession");
    if (!sessionCls) return;
    Method m = class_getInstanceMethod(sessionCls, @selector(dataTaskWithRequest:completionHandler:));
    if (!m) return;
    orig_dataTaskWithRequest = (DataTaskImp)method_getImplementation(m);
    method_setImplementation(m, (IMP)swizzled_dataTaskWithRequest);
    LOG(@"NSURLSession hook installed");
}

// --- 3. Точка входа: синхронно при загрузке образа, БЕЗ задержки 0.5 сек ---

__attribute__((constructor))
static void initBypass(void) {
    @autoreleasepool {
        LOG(@"Loaded into %@", [[NSBundle mainBundle] bundleIdentifier]);

        installNetworkHook();

        NSArray *classes = @[@"RCEntitlementInfo", @"RevenueCat.EntitlementInfo"];
        for (NSString *clsName in classes) {
            Class cls = objc_getClass([clsName UTF8String]);
            if (cls) {
                hookMethod(cls, @selector(isActive), (IMP)swizzled_isActive, "B@:");
                hookMethod(cls, @selector(willRenew), (IMP)swizzled_willRenew, "B@:");
                hookMethod(cls, @selector(expirationDate), (IMP)swizzled_expirationDate, "@@:");
                hookMethod(cls, @selector(productIdentifier), (IMP)swizzled_productIdentifier, "@@:");
            }
        }

        Class dictCls = objc_getClass("RCEntitlementInfos") ?: objc_getClass("RevenueCat.EntitlementInfos");
        if (dictCls) {
            hookMethod(dictCls, @selector(objectForKeyedSubscript:), (IMP)swizzled_objectForKeyedSubscript, "@@:@");
            hookMethod(dictCls, @selector(active), (IMP)swizzled_active, "@@:");
        }
    }
}
