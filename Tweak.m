#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#import <objc/message.h>

// Если в проекте есть fishhook.h, раскомментируйте строку ниже:
// #import "fishhook.h"

static BOOL IsAllowedSberHost(NSString *host) {
    if (!host.length) return NO;
    NSString *lower = host.lowercaseString;
    return [lower isEqualToString:@"cdn.sberbank.ru"] ||
           [lower hasSuffix:@".sberbank.ru"];
}

#pragma mark - 1. Fallback-делегат (для сессий с delegate == nil)

@interface SberTLSFallbackDelegate : NSObject <NSURLSessionDelegate, NSURLSessionTaskDelegate, NSURLSessionDataDelegate, NSURLSessionDownloadDelegate>
@end

@implementation SberTLSFallbackDelegate

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential * _Nullable))completionHandler {
    NSURLProtectionSpace *space = challenge.protectionSpace;
    if ([space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
        IsAllowedSberHost(space.host) &&
        space.serverTrust != NULL) {
        completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:space.serverTrust]);
        return;
    }
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential * _Nullable))completionHandler {
    NSURLProtectionSpace *space = challenge.protectionSpace;
    if ([space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
        IsAllowedSberHost(space.host) &&
        space.serverTrust != NULL) {
        completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:space.serverTrust]);
        return;
    }
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

@end

static SberTLSFallbackDelegate *gFallbackDelegate = nil;

#pragma mark - 2. Инжект в существующие классы делегатов

static void PatchSelectorOnClass(Class cls, SEL sel, const char *typeEncoding, BOOL isTaskLevel) {
    Method origMethod = class_getInstanceMethod(cls, sel);
    
    if (origMethod) {
        IMP origIMP = method_getImplementation(origMethod);
        const char *types = method_getTypeEncoding(origMethod);
        
        if (isTaskLevel) {
            id block = ^(id selfObj, NSURLSession *session, NSURLSessionTask *task, NSURLAuthenticationChallenge *challenge,
                         void (^completionHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
                NSURLProtectionSpace *space = challenge.protectionSpace;
                if ([space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
                    IsAllowedSberHost(space.host) &&
                    space.serverTrust != NULL) {
                    if (completionHandler) {
                        completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:space.serverTrust]);
                    }
                    return;
                }
                ((void (*)(id, SEL, id, id, id, id))origIMP)(selfObj, sel, session, task, challenge, completionHandler);
            };
            class_replaceMethod(cls, sel, imp_implementationWithBlock(block), types);
        } else {
            id block = ^(id selfObj, NSURLSession *session, NSURLAuthenticationChallenge *challenge,
                         void (^completionHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
                NSURLProtectionSpace *space = challenge.protectionSpace;
                if ([space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
                    IsAllowedSberHost(space.host) &&
                    space.serverTrust != NULL) {
                    if (completionHandler) {
                        completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:space.serverTrust]);
                    }
                    return;
                }
                ((void (*)(id, SEL, id, id, id))origIMP)(selfObj, sel, session, challenge, completionHandler);
            };
            class_replaceMethod(cls, sel, imp_implementationWithBlock(block), types);
        }
    } else {
        if (isTaskLevel) {
            id block = ^(id selfObj, NSURLSession *session, NSURLSessionTask *task, NSURLAuthenticationChallenge *challenge,
                         void (^completionHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
                NSURLProtectionSpace *space = challenge.protectionSpace;
                if ([space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
                    IsAllowedSberHost(space.host) &&
                    space.serverTrust != NULL) {
                    if (completionHandler) {
                        completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:space.serverTrust]);
                    }
                    return;
                }
                if (completionHandler) {
                    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
                }
            };
            class_addMethod(cls, sel, imp_implementationWithBlock(block), typeEncoding);
        } else {
            id block = ^(id selfObj, NSURLSession *session, NSURLAuthenticationChallenge *challenge,
                         void (^completionHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
                NSURLProtectionSpace *space = challenge.protectionSpace;
                if ([space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
                    IsAllowedSberHost(space.host) &&
                    space.serverTrust != NULL) {
                    if (completionHandler) {
                        completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:space.serverTrust]);
                    }
                    return;
                }
                if (completionHandler) {
                    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
                }
            };
            class_addMethod(cls, sel, imp_implementationWithBlock(block), typeEncoding);
        }
    }
}

static void InjectChallengeHandlerIntoDelegateClass(Class cls) {
    if (!cls) return;
    
    static NSMutableSet<NSString *> *patchedClasses = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        patchedClasses = [NSMutableSet new];
    });
    
    NSString *className = NSStringFromClass(cls);
    @synchronized (patchedClasses) {
        if ([patchedClasses containsObject:className]) return;
        [patchedClasses addObject:className];
    }
    
    PatchSelectorOnClass(cls, @selector(URLSession:didReceiveChallenge:completionHandler:), "v@:@@@?", NO);
    PatchSelectorOnClass(cls, @selector(URLSession:task:didReceiveChallenge:completionHandler:), "v@:@@@@?", YES);
}

#pragma mark - 3. Swizzling NSURLSession

static IMP orig_sessionWithConfigDelegateQueue = NULL;

static NSURLSession *hook_sessionWithConfigDelegateQueue(id self, SEL _cmd,
                                                         NSURLSessionConfiguration *config,
                                                         id<NSURLSessionDelegate> delegate,
                                                         NSOperationQueue *queue) {
    if (delegate) {
        InjectChallengeHandlerIntoDelegateClass(object_getClass(delegate));
    } else {
        delegate = gFallbackDelegate;
    }
    return ((NSURLSession *(*)(id, SEL, id, id, id))orig_sessionWithConfigDelegateQueue)(self, _cmd, config, delegate, queue);
}

#pragma mark - 4. Инициализация

__attribute__((constructor))
static void InitSberCDNTLSBypass(void) {
    gFallbackDelegate = [SberTLSFallbackDelegate new];
    
    // Патчим внутренние классы URLSession для sharedSession и Swift async/await
    const char *internalClasses[] = {
        "__NSURLSessionLocal",
        "__NSCFURLLocalSessionConnection",
        "_NSURLSessionDataTaskDelegate",
        NULL
    };
    for (int i = 0; internalClasses[i] != NULL; i++) {
        Class c = objc_getClass(internalClasses[i]);
        if (c) InjectChallengeHandlerIntoDelegateClass(c);
    }
    
    NSURLSession *shared = [NSURLSession sharedSession];
    if (shared.delegate) {
        InjectChallengeHandlerIntoDelegateClass(object_getClass(shared.delegate));
    }
    
    Class metaCls = object_getClass([NSURLSession class]);
    SEL factorySel = @selector(sessionWithConfiguration:delegate:delegateQueue:);
    Method factoryMethod = class_getClassMethod([NSURLSession class], factorySel);
    
    if (factoryMethod) {
        orig_sessionWithConfigDelegateQueue = method_getImplementation(factoryMethod);
        class_replaceMethod(metaCls,
                            factorySel,
                            (IMP)hook_sessionWithConfigDelegateQueue,
                            method_getTypeEncoding(factoryMethod));
    }
}
