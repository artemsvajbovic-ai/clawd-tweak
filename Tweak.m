#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static NSMutableDictionary<NSNumber *, NSMutableData *> *gTaskBuffers;
static NSLock *gBufferLock;

static void AppendImageLog(NSString *entry) {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *logPath = [paths.firstObject stringByAppendingPathComponent:@"images_debug.log"];
    
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    [fmt setDateFormat:@"HH:mm:ss.SSS"];
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n",
                      [fmt stringFromDate:[NSDate date]], entry];
    
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:data];
        [fh closeFile];
    } else {
        [data writeToFile:logPath atomically:YES];
    }
}

@implementation NSObject (DelegateSniffer)

+ (void)load {
    gTaskBuffers = [NSMutableDictionary dictionary];
    gBufferLock = [[NSLock alloc] init];
    AppendImageLog(@"=== DELEGATE BODY SNIFFER LOADED ===");
    
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Перехватываем создание session с делегатом, чтобы обернуть класс делегата
        Class sessionCls = [NSURLSession class];
        SEL origSel = @selector(sessionWithConfiguration:delegate:delegateQueue:);
        SEL swizSel = @selector(dbg_sessionWithConfiguration:delegate:delegateQueue:);
        Method m = class_getClassMethod(sessionCls, origSel);
        Method s = class_getClassMethod(sessionCls, swizSel);
        if (m && s) method_exchangeImplementations(m, s);
    });
}

+ (NSURLSession *)dbg_sessionWithConfiguration:(NSURLSessionConfiguration *)config
                                      delegate:(id<NSURLSessionDelegate>)delegate
                                 delegateQueue:(NSOperationQueue *)queue {
    if (delegate) {
        Class delCls = [delegate class];
        static NSMutableSet *hookedClasses;
        static dispatch_once_t onceSet;
        dispatch_once(&onceSet, ^{ hookedClasses = [NSMutableSet set]; });
        
        NSString *clsName = NSStringFromClass(delCls);
        if (![hookedClasses containsObject:clsName]) {
            [hookedClasses addObject:clsName];
            
            SEL dataSel = @selector(URLSession:dataTask:didReceiveData:);
            if ([delCls instancesRespondToSelector:dataSel]) {
                Method origData = class_getInstanceMethod(delCls, dataSel);
                IMP origDataIMP = method_getImplementation(origData);
                
                id dataBlock = ^(id selfObj, NSURLSession *session, NSURLSessionDataTask *task, NSData *data) {
                    NSString *urlStr = task.currentRequest.URL.absoluteString ?: @"";
                    if ([urlStr containsString:@"/images/"]) {
                        [gBufferLock lock];
                        NSMutableData *buf = gTaskBuffers[@(task.taskIdentifier)];
                        if (!buf) {
                            buf = [NSMutableData data];
                            gTaskBuffers[@(task.taskIdentifier)] = buf;
                        }
                        [buf appendData:data];
                        [gBufferLock unlock];
                    }
                    ((void (*)(id, SEL, NSURLSession *, NSURLSessionDataTask *, NSData *))origDataIMP)(selfObj, dataSel, session, task, data);
                };
                method_setImplementation(origData, imp_implementationWithBlock(dataBlock));
            }
            
            SEL compSel = @selector(URLSession:task:didCompleteWithError:);
            if ([delCls instancesRespondToSelector:compSel]) {
                Method origComp = class_getInstanceMethod(delCls, compSel);
                IMP origCompIMP = method_getImplementation(origComp);
                
                id compBlock = ^(id selfObj, NSURLSession *session, NSURLSessionTask *task, NSError *error) {
                    NSString *urlStr = task.currentRequest.URL.absoluteString ?: @"";
                    if ([urlStr containsString:@"/images/"]) {
                        [gBufferLock lock];
                        NSMutableData *buf = gTaskBuffers[@(task.taskIdentifier)];
                        [gTaskBuffers removeObjectForKey:@(task.taskIdentifier)];
                        [gBufferLock unlock];
                        
                        NSInteger code = [(NSHTTPURLResponse *)task.response statusCode];
                        NSString *json = buf ? [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding] : @"<empty>";
                        AppendImageLog([NSString stringWithFormat:@"IMG RES [%ld] %@\nJSON: %@", (long)code, urlStr, json]);
                    }
                    ((void (*)(id, SEL, NSURLSession *, NSURLSessionTask *, NSError *))origCompIMP)(selfObj, compSel, session, task, error);
                };
                method_setImplementation(origComp, imp_implementationWithBlock(compBlock));
            }
        }
    }
    return [self dbg_sessionWithConfiguration:config delegate:delegate delegateQueue:queue];
}

@end
