// SPDX-License-Identifier: GPL-3.0-only
#import "HGPhotoConfig.h"

NSString *const HGPhotoDefaultBaseURL = @"https://aexl.top:2083";
NSString *const HGPhotoDefaultToken = @"/O31ZGHHqSLpsPJyZCuPBqx5O8M/WtnKiRwe7b11viU=";

@interface HGPhotoConfig ()
- (void)loadBundleConfig;
@end

@implementation HGPhotoConfig

+ (instancetype)sharedConfig {
    static HGPhotoConfig *config;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        config = [[HGPhotoConfig alloc] init];
    });
    return config;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _baseURLString = [HGPhotoDefaultBaseURL copy];
    _token = [HGPhotoDefaultToken copy];
    _wifiOnly = NO;
    [self loadBundleConfig];
    return self;
}

- (void)loadBundleConfig {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"PhotoUploadConfig" ofType:@"plist"];
    if (!path.length) return;
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![plist isKindOfClass:[NSDictionary class]]) return;
    id base = plist[@"baseURL"];
    if ([base isKindOfClass:[NSString class]] && [(NSString *)base length] > 0) {
        _baseURLString = [(NSString *)base copy];
    }
    id token = plist[@"token"];
    if ([token isKindOfClass:[NSString class]] && [(NSString *)token length] > 0) {
        _token = [(NSString *)token copy];
    }
    id wifi = plist[@"wifiOnly"];
    if ([wifi isKindOfClass:[NSNumber class]]) {
        _wifiOnly = [(NSNumber *)wifi boolValue];
    }
}

- (NSURL *)baseURL {
    NSString *s = self.baseURLString;
    while ([s hasSuffix:@"/"]) {
        s = [s substringToIndex:s.length - 1];
    }
    return [NSURL URLWithString:s];
}

@end
