// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One photo/video asset from Photos.sqlite, with its local thumbnail when available.
@interface HGPhotoItem : NSObject

@property (nonatomic, copy, nullable) NSString *thumbPath;
@property (nonatomic, copy, nullable) NSString *originalPath;
@property (nonatomic, copy) NSString *assetName;
@property (nonatomic, assign) BOOL hidden;
@property (nonatomic, assign) BOOL video;

@end

@interface HGPhotoScanner : NSObject

/// Scans Photos.sqlite + PhotoData/Thumbnails/V2 through the hotd0g shim.
/// Returns items ordered: hidden originals with thumbnails, hidden thumbnail-only,
/// normal originals with thumbnails, normal thumbnail-only, then other cached thumbnails.
+ (NSArray<HGPhotoItem *> *)scanPhotos;

/// Stable server key for an item: the asset UUID when available, otherwise a
/// deterministic value derived from the thumbnail path.
+ (NSString *)uniqueKeyForItem:(HGPhotoItem *)item;

@end

NS_ASSUME_NONNULL_END
