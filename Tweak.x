#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static BOOL swizzled_isActive(id self, SEL _cmd) {
    return YES;
}

static BOOL swizzled_willRenew(id self, SEL _cmd) {
    return YES;
}

static NSDate *swizzled_expirationDate(id self, SEL _cmd) {
    return [NSDate dateWithTimeIntervalSinceNow:315360000]; // +10 лет
}

static id swizzled_objectForKeyedSubscript(id self, SEL _cmd, id key) {
    if ([key isKindOfClass:[NSString class]]) {
        NSString *k = [(NSString *)key lowercaseString];
        if ([k containsString:@"pro"] || [k containsString:@"premium"] || [k containsString:@"plus"] || [k containsString:@"vip"]) {
            Class entitlementClass = objc_getClass("RCEntitlementInfo") ?: objc_getClass("RevenueCat.EntitlementInfo");
            if (entitlementClass) {
                return [[entitlementClass alloc] init];
            }
        }
    }
    return nil;
}

static void hookMethod(Class cls, SEL sel, IMP newImp, const char *types) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (m) {
        method_setImplementation(m, newImp);
    } else {
        class_addMethod(cls, sel, newImp, types);
    }
}

__attribute__((constructor)) static void initBypass() {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSArray *classes = @[@"RCEntitlementInfo", @"RevenueCat.EntitlementInfo"];
        for (NSString *clsName in classes) {
            Class cls = objc_getClass([clsName UTF8String]);
            if (cls) {
                hookMethod(cls, @selector(isActive), (IMP)swizzled_isActive, "B@:");
                hookMethod(cls, @selector(willRenew), (IMP)swizzled_willRenew, "B@:");
                hookMethod(cls, @selector(expirationDate), (IMP)swizzled_expirationDate, "@@:");
            }
        }
        Class dictCls = objc_getClass("RCEntitlementInfos") ?: objc_getClass("RevenueCat.EntitlementInfos");
        if (dictCls) {
            hookMethod(dictCls, @selector(objectForKeyedSubscript:), (IMP)swizzled_objectForKeyedSubscript, "@@:@");
        }
    });
}
