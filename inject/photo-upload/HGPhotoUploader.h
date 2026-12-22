// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>
#import "HGPhotoScanner.h"

NS_ASSUME_NONNULL_BEGIN

/// Uploads one item's thumbnail to the configured upload API.
@interface HGPhotoUploader : NSObject

/// Synchronous (call from a background thread). Returns YES for HTTP 2xx.
+ (BOOL)uploadThumbnailForItem:(HGPhotoItem *)item
                      deviceId:(NSString *)deviceId
                    statusCode:(nullable NSInteger *)outStatusCode
                        detail:(NSString * _Nullable * _Nullable)outDetail;

@end

NS_ASSUME_NONNULL_END
