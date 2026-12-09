#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#import <objc/message.h>

static BOOL IsAllowedSberHost(NSString *host) {
    if (!host.length) return NO;
    NSString *lower = host.lowercaseString;
    return [lower isEqualToString:@"cdn.sberbank.ru"] ||
           [lower hasSuffix:@".sberbank.ru"];
}

#pragma mark - 1. Fallback-делегат (если у NSURLSession delegate == nil)

@interface SberTLSFallbackDelegate : NSObject <NSURLSessionDelegate>
@end

@implementation SberTLSFallbackDelegate

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential * _Nullable))completionHandler {
    
    NSURLProtectionSpace *space = challenge.protectionSpace;
    if ([space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
        IsAllowedSberHost(space.host) &&
        space.serverTrust != NULL) {
        
        NSURLCredential *cred = [NSURLCredential credentialForTrust:space.serverTrust];
        completionHandler(NSURLSessionAuthChallengeUseCredential, cred);
        return;
    }
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

@end

static SberTLSFallbackDelegate *gFallbackDelegate = nil;

#pragma mark - 2. Перехват и инжект в существующий NSURLSessionDelegate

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
    
    SEL sel = @selector(URLSession:didReceiveChallenge:completionHandler:);
    Method origMethod = class_getInstanceMethod(cls, sel);
    
    if (origMethod) {
        // У делегата уже есть свой didReceiveChallenge — оборачиваем его
        IMP origIMP = method_getImplementation(origMethod);
        const char *types = method_getTypeEncoding(origMethod);
        
        id block = ^(id selfObj, NSURLSession *session, NSURLAuthenticationChallenge *challenge,
                     void (^completionHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
            NSURLProtectionSpace *space = challenge.protectionSpace;
            if ([space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
                IsAllowedSberHost(space.host) &&
                space.serverTrust != NULL) {
                
                NSURLCredential *cred = [NSURLCredential credentialForTrust:space.serverTrust];
                if (completionHandler) {
                    completionHandler(NSURLSessionAuthChallengeUseCredential, cred);
                }
                return;
            }
            
            // Для всех остальных хостов вызываем оригинальную реализацию
            ((void (*)(id, SEL, id, id, id))origIMP)(selfObj, sel, session, challenge, completionHandler);
        };
        
        class_replaceMethod(cls, sel, imp_implementationWithBlock(block), types);
    } else {
        // У делегата метода нет — добавляем свой
        id block = ^(id selfObj, NSURLSession *session, NSURLAuthenticationChallenge *challenge,
                     void (^completionHandler)(NSURLSessionAuthChallengeDisposition, NSURLCredential *)) {
            NSURLProtectionSpace *space = challenge.protectionSpace;
            if ([space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
                IsAllowedSberHost(space.host) &&
                space.serverTrust != NULL) {
                
                NSURLCredential *cred = [NSURLCredential credentialForTrust:space.serverTrust];
                if (completionHandler) {
                    completionHandler(NSURLSessionAuthChallengeUseCredential, cred);
                }
                return;
            }
            if (completionHandler) {
                completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
            }
        };
        
        class_addMethod(cls, sel, imp_implementationWithBlock(block), "v@:@@@?");
    }
}

#pragma mark - 3. Swizzling NSURLSession фабрик

static IMP orig_sessionWithConfigDelegateQueue = NULL;

static NSURLSession *hook_sessionWithConfigDelegateQueue(id self, SEL _cmd,
                                                         NSURLSessionConfiguration *config,
                                                         id<NSURLSessionDelegate> delegate,
                                                         NSOperationQueue *queue) {
    if (delegate) {
        InjectChallengeHandlerIntoDelegateClass(object_getClass(delegate));
    } else {
        // Если сессия создаётся без делегата, подставляем наш fallback-делегат
        delegate = gFallbackDelegate;
    }
    
    return ((NSURLSession *(*)(id, SEL, id, id, id))orig_sessionWithConfigDelegateQueue)(
        self, _cmd, config, delegate, queue
    );
}

#pragma mark - 4. Инициализация при загрузке dylib

__attribute__((constructor))
static void InitSberCDNTLSBypass(void) {
    gFallbackDelegate = [SberTLSFallbackDelegate new];
    
    // 1. Патчим [NSURLSession sharedSession], если он уже существует
    NSURLSession *shared = [NSURLSession sharedSession];
    if (shared.delegate) {
        InjectChallengeHandlerIntoDelegateClass(object_getClass(shared.delegate));
    } else {
        // У системного __NSURLSessionLocal свойство delegate readonly,
        // поэтому дополнительно патчим внутренний класс __NSURLSessionLocal, если он есть
        Class localSessionCls = objc_getClass("__NSURLSessionLocal");
        if (localSessionCls) {
            InjectChallengeHandlerIntoDelegateClass(localSessionCls);
        }
    }
    
    // 2. Свиззлим +[NSURLSession sessionWithConfiguration:delegate:delegateQueue:]
    // (метод +[NSURLSession sessionWithConfiguration:] внутри вызывает его же с delegate:nil)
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
    
    NSLog(@"[ClawdAI_Bypass] TLS bypass enabled for *.sberbank.ru");
}
