// 临时二分探针：不含任何 Hook、不引用 substrate，仅在构造时写标记文件。
// 用于判断 dylib 未被加载是注入通道/签名问题，还是 substrate 链接问题。
#import <Foundation/Foundation.h>

%ctor {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/.session"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    FILE *f = fopen([dir stringByAppendingPathComponent:@"probe_alive.log"].UTF8String, "a");
    if (f) {
        fprintf(f, "alive: plain probe loaded\n");
        fclose(f);
    }
}
