#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <substrate.h>

%hook RCEntitlementInfo

- (BOOL)isActive {
    return YES;
}

- (BOOL)willRenew {
    return YES;
}

- (NSDate *)expirationDate {
    return [NSDate dateWithTimeIntervalSince1970:4070908800];
}

%end

%hook RCCustomerInfo

- (NSSet *)activeSubscriptions {
    return [NSSet setWithObjects:@"pro_yearly", @"pro_monthly", @"premium", nil];
}

%end

%hook NSUserDefaults

- (BOOL)boolForKey:(NSString *)defaultName {
    NSString *lowerKey = [defaultName lowercaseString];
    if ([lowerKey containsString:@"pro"] || 
        [lowerKey containsString:@"premium"] || 
        [lowerKey containsString:@"subscribed"] || 
        [lowerKey containsString:@"vip"]) {
        return YES;
    }
    return %orig;
}

%end

static BOOL (*orig_swift_isActive)(id self, SEL _cmd);
static BOOL hooked_swift_isActive(id self, SEL _cmd) {
    return YES;
}

%ctor {
    const char *swiftClasses[] = {
        "RevenueCat.EntitlementInfo",
        "_TtC10RevenueCat15EntitlementInfo"
    };
    
    for (int i = 0; i < 2; i++) {
        Class cls = objc_getClass(swiftClasses[i]);
        if (cls) {
            SEL sel = sel_registerName("isActive");
            if (class_getInstanceMethod(cls, sel)) {
                MSHookMessageEx(cls, sel, (IMP)hooked_swift_isActive, (IMP *)&orig_swift_isActive);
            }
        }
    }
}
