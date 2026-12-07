#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <objc/runtime.h>
#import <dlfcn.h>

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

#pragma mark - Дамп релевантных ObjC/Swift классов приложения

static void DumpAppClasses(void) {
    unsigned int numClasses = 0;
    Class *classes = objc_copyClassList(&numClasses);
    if (!classes) return;

    NSBundle *mainBundle = [NSBundle mainBundle];
    NSMutableArray<NSString *> *matched = [NSMutableArray array];

    for (unsigned int i = 0; i < numClasses; i++) {
        Class cls = classes[i];
        if ([NSBundle bundleForClass:cls] != mainBundle) continue;

        NSString *name = NSStringFromClass(cls);
        NSString *lower = name.lowercaseString;
        if ([lower containsString:@"sub"] ||
            [lower containsString:@"iap"] ||
            [lower containsString:@"store"] ||
            [lower containsString:@"purch"] ||
            [lower containsString:@"receipt"] ||
            [lower containsString:@"socket"] ||
            [lower containsString:@"ws"] ||
            [lower containsString:@"voice"] ||
            [lower containsString:@"call"] ||
            [lower containsString:@"chat"] ||
            [lower containsString:@"auth"] ||
            [lower containsString:@"profile"] ||
            [lower containsString:@"api"]) {
            
            NSMutableArray<NSString *> *methodsList = [NSMutableArray array];
            unsigned int mCount = 0;
            Method *methods = class_copyMethodList(cls, &mCount);
            for (unsigned int j = 0; j < mCount; j++) {
                [methodsList addObject:NSStringFromSelector(method_getName(methods[j]))];
            }
            free(methods);

            [matched addObject:[NSString stringWithFormat:@"CLASS %@ -> [%@]", name, [methodsList componentsJoinedByString:@", "]]];
        }
    }
    free(classes);

    BypassLog(@"=== DUMPED %lu APP CLASSES ===", (unsigned long)matched.count);
    for (NSString *entry in matched) {
        BypassLog(@"%@", entry);
    }
}

__attribute__((constructor))
static void InitAIFriendProbe(void) {
    BypassLog(@"=== AIFriend_Probe v7 Loaded ===");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        DumpAppClasses();
    });
}
