#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>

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

static void SafeDumpAppClasses(void) {
    const char *mainExecPath = _dyld_get_image_name(0);
    if (!mainExecPath) return;

    unsigned int numClasses = 0;
    Class *classes = objc_copyClassList(&numClasses);
    if (!classes) return;

    NSMutableArray<NSString *> *matched = [NSMutableArray array];

    for (unsigned int i = 0; i < numClasses; i++) {
        Class cls = classes[i];
        const char *imgName = class_getImageName(cls);
        if (!imgName || strcmp(imgName, mainExecPath) != 0) continue;

        const char *rawName = class_getName(cls);
        if (!rawName) continue;

        NSString *name = [NSString stringWithUTF8String:rawName];
        if (!name) continue;

        [matched addObject:name];
    }
    free(classes);

    BypassLog(@"=== SAFE DUMP: %lu MAIN BINARY CLASSES ===", (unsigned long)matched.count);
    for (NSString *clsName in matched) {
        BypassLog(@"CLS -> %@", clsName);
    }
}

__attribute__((constructor))
static void InitAIFriendProbe(void) {
    BypassLog(@"=== AIFriend_Probe v8 Loaded ===");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SafeDumpAppClasses();
    });
}
