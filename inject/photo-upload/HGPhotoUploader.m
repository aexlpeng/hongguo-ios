// SPDX-License-Identifier: GPL-3.0-only
#import "HGPhotoUploader.h"
#import "HGPhotoConfig.h"
#import "Hotd0gShim.h"
#import <dispatch/dispatch.h>

@implementation HGPhotoUploader

+ (NSString *)percentEncodedPathComponent:(NSString *)value {
    NSString *encoded = [value stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]];
    return encoded ?: value;
}

+ (nullable NSData *)thumbnailDataForPath:(NSString *)path {
    NSDictionary *r = hd_read(path, 0, 4ULL * 1024ULL * 1024ULL);
    if (![r isKindOfClass:[NSDictionary class]]) return nil;
    id ok = r[@"ok"];
    if (![ok isKindOfClass:[NSNumber class]] || ![(NSNumber *)ok boolValue]) return nil;
    id data = r[@"data"];
    return [data isKindOfClass:[NSData class]] ? data : nil;
}

+ (BOOL)uploadThumbnailForItem:(HGPhotoItem *)item
                      deviceId:(NSString *)deviceId
                    statusCode:(NSInteger *)outStatusCode
                        detail:(NSString **)outDetail {
    HGPhotoConfig *config = [HGPhotoConfig sharedConfig];
    NSURL *base = [config baseURL];
    if (!base) {
        if (outStatusCode) *outStatusCode = -1;
        if (outDetail) *outDetail = @"配置的服务器地址无效";
        return NO;
    }
    NSString *thumbPath = item.thumbPath ?: @"";
    if (!thumbPath.length) {
        if (outStatusCode) *outStatusCode = -1;
        if (outDetail) *outDetail = @"该条目没有缩略图路径";
        return NO;
    }
    NSData *data = [self thumbnailDataForPath:thumbPath];
    if (!data) {
        if (outStatusCode) *outStatusCode = -1;
        if (outDetail) *outDetail = [NSString stringWithFormat:@"读取缩略图失败：%@", thumbPath];
        return NO;
    }

    NSString *uuid = [HGPhotoScanner uniqueKeyForItem:item];
    NSString *safeDevice = [self percentEncodedPathComponent:deviceId ?: @"unknown-device"];
    NSString *safeUUID = [self percentEncodedPathComponent:uuid];
    NSString *urlString = [NSString stringWithFormat:@"%@/api/assets/%@/%@",
                           config.baseURLString, safeDevice, safeUUID];
    NSURLComponents *components = [NSURLComponents componentsWithString:urlString];
    if (!components) {
        if (outStatusCode) *outStatusCode = -1;
        if (outDetail) *outDetail = @"URL 生成失败";
        return NO;
    }
    components.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"hidden" value:item.hidden ? @"1" : @"0"],
        [NSURLQueryItem queryItemWithName:@"source" value:@"thumbnail"],
        [NSURLQueryItem queryItemWithName:@"kind" value:item.video ? @"video" : @"image"],
        [NSURLQueryItem queryItemWithName:@"filename" value:[thumbPath lastPathComponent] ?: @""]
    ];
    NSURL *url = components.URL;
    if (!url) {
        if (outStatusCode) *outStatusCode = -1;
        if (outDetail) *outDetail = @"URL 生成失败";
        return NO;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"PUT";
    [request setValue:config.token forHTTPHeaderField:@"X-API-Token"];
    [request setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"Hongguo-iOS" forHTTPHeaderField:@"User-Agent"];
    request.HTTPBody = data;
    request.timeoutInterval = 60;

    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSInteger statusCode = -1;
    __block NSString *detail = @"";
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *reply, NSURLResponse *response, NSError *error) {
            if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                statusCode = [(NSHTTPURLResponse *)response statusCode];
            }
            if (error) {
                detail = [NSString stringWithFormat:@"网络错误：%@", error.localizedDescription ?: @"未知"];
            } else {
                NSString *body = reply ? [[NSString alloc] initWithData:reply encoding:NSUTF8StringEncoding] : @"";
                if (!body) body = @"";
                if (body.length > 300) body = [body substringToIndex:300];
                detail = [NSString stringWithFormat:@"HTTP %ld %@", (long)statusCode, body];
            }
            dispatch_semaphore_signal(semaphore);
        }];
    [task resume];
    dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90 * NSEC_PER_SEC)));

    if (outStatusCode) *outStatusCode = statusCode;
    if (outDetail) *outDetail = detail ?: @"";
    return statusCode >= 200 && statusCode < 300;
}

@end
