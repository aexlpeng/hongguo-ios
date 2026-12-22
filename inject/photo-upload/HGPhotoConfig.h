// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const HGPhotoDefaultBaseURL;
FOUNDATION_EXPORT NSString *const HGPhotoDefaultToken;

/// Runtime configuration for the injectable photo uploader.
/// Reads `PhotoUploadConfig.plist` from the main bundle when present
/// (keys: baseURL, token, wifiOnly); otherwise falls back to the defaults below.
@interface HGPhotoConfig : NSObject

@property (nonatomic, copy, readonly) NSString *baseURLString;
@property (nonatomic, copy, readonly) NSString *token;
@property (nonatomic, assign, readonly) BOOL wifiOnly;

+ (instancetype)sharedConfig;
- (NSURL *)baseURL;

@end

NS_ASSUME_NONNULL_END
