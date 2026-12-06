#import <Foundation/Foundation.h>
#import <objc/runtime.h>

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

@implementation NSURLSession (ImageDebugLog)

+ (void)load {
    AppendImageLog(@"=== DYLIB LOADED ===");
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [NSURLSession class];
        
        // 1. Вариант с completionHandler
        Method m1 = class_getInstanceMethod(cls, @selector(dataTaskWithRequest:completionHandler:));
        Method s1 = class_getInstanceMethod(cls, @selector(dbg_dataTaskWithRequest:completionHandler:));
        if (m1 && s1) method_exchangeImplementations(m1, s1);
        
        // 2. Вариант для Swift async/await и делегатов (Alamofire / URLSessionDataDelegate)
        Method m2 = class_getInstanceMethod(cls, @selector(dataTaskWithRequest:));
        Method s2 = class_getInstanceMethod(cls, @selector(dbg_dataTaskWithRequest:));
        if (m2 && s2) method_exchangeImplementations(m2, s2);
    });
}

- (NSURLSessionDataTask *)dbg_dataTaskWithRequest:(NSURLRequest *)request {
    NSString *urlStr = request.URL.absoluteString ?: @"<nil>";
    AppendImageLog([NSString stringWithFormat:@"DELEGATE REQ %@ %@", request.HTTPMethod, urlStr]);
    return [self dbg_dataTaskWithRequest:request];
}

- (NSURLSessionDataTask *)dbg_dataTaskWithRequest:(NSURLRequest *)request
                                completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    NSString *urlStr = request.URL.absoluteString ?: @"<nil>";
    AppendImageLog([NSString stringWithFormat:@"BLOCK REQ %@ %@", request.HTTPMethod, urlStr]);
    
    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger code = [(NSHTTPURLResponse *)response statusCode];
        NSString *body = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"<no data>";
        AppendImageLog([NSString stringWithFormat:@"RES [%ld] %@ -> %@", (long)code, urlStr, body]);
        if (completionHandler) completionHandler(data, response, error);
    };
    return [self dbg_dataTaskWithRequest:request completionHandler:wrapped];
}

@end
