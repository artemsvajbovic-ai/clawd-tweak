#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static void AppendImageLog(NSString *entry) {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *logPath = [paths.firstObject stringByAppendingPathComponent:@"images_debug.log"];
    
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    [fmt setDateFormat:@"HH:mm:ss.SSS"];
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n----------------------------------------\n",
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
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [NSURLSession class];
        SEL origSel = @selector(dataTaskWithRequest:completionHandler:);
        SEL swizSel = @selector(dbg_dataTaskWithRequest:completionHandler:);
        
        Method origMethod = class_getInstanceMethod(cls, origSel);
        Method swizMethod = class_getInstanceMethod(cls, swizSel);
        method_exchangeImplementations(origMethod, swizMethod);
    });
}

- (NSURLSessionDataTask *)dbg_dataTaskWithRequest:(NSURLRequest *)request
                                completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    NSString *urlStr = request.URL.absoluteString ?: @"";
    
    // Фильтруем только эндпоинты генерации и проверки статуса изображений
    if ([urlStr containsString:@"/images/"]) {
        NSString *reqBody = request.HTTPBody ? [[NSString alloc] initWithData:request.HTTPBody encoding:NSUTF8StringEncoding] : @"<empty>";
        AppendImageLog([NSString stringWithFormat:@"REQ %@ %@\nBody: %@", request.HTTPMethod, urlStr, reqBody]);
        
        void (^wrappedHandler)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger statusCode = [(NSHTTPURLResponse *)response statusCode];
            NSString *respBody = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"<no data>";
            
            AppendImageLog([NSString stringWithFormat:@"RES [%ld] %@\nError: %@\nJSON: %@",
                            (long)statusCode, urlStr, error.localizedDescription ?: @"none", respBody]);
            
            if (completionHandler) {
                completionHandler(data, response, error);
            }
        };
        
        return [self dbg_dataTaskWithRequest:request completionHandler:wrappedHandler];
    }
    
    return [self dbg_dataTaskWithRequest:request completionHandler:completionHandler];
}

@end
