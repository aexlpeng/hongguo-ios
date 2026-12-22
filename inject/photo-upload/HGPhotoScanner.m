// SPDX-License-Identifier: GPL-3.0-only
#import "HGPhotoScanner.h"
#import "Hotd0gShim.h"
#import <dlfcn.h>
#import <stdint.h>
#import <string.h>

// Minimal sqlite3 types/constants so we can load libsqlite3 at runtime and avoid
// requiring the injected target to link -lsqlite3.
typedef struct sha_hg_sqlite3 sqlite3;
typedef struct sha_hg_sqlite3_stmt sqlite3_stmt;
typedef int (*HGSQLiteOpenV2Fn)(const char *, sqlite3 **, int, const char *);
typedef int (*HGSQLiteCloseFn)(sqlite3 *);
typedef int (*HGSQLitePrepareV2Fn)(sqlite3 *, const char *, int, sqlite3_stmt **, const char **);
typedef int (*HGSQLiteStepFn)(sqlite3_stmt *);
typedef int (*HGSQLiteFinalizeFn)(sqlite3_stmt *);
typedef const unsigned char *(*HGSQLiteColumnTextFn)(sqlite3_stmt *, int);
typedef int (*HGSQLiteColumnIntFn)(sqlite3_stmt *, int);

static const int HGPhotoSQLiteOK = 0;
static const int HGPhotoSQLiteRow = 100;
static const int HGPhotoSQLiteOpenReadOnly = 0x00000001;

typedef struct {
    void *handle;
    HGSQLiteOpenV2Fn openV2;
    HGSQLiteCloseFn close;
    HGSQLitePrepareV2Fn prepareV2;
    HGSQLiteStepFn step;
    HGSQLiteFinalizeFn finalize;
    HGSQLiteColumnTextFn columnText;
    HGSQLiteColumnIntFn columnInt;
} HGPhotoSQLiteAPI;

static HGPhotoSQLiteAPI *HGPhotoSQLite(void) {
    static HGPhotoSQLiteAPI api;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        api.handle = dlopen("/usr/lib/libsqlite3.dylib", RTLD_LAZY);
        if (!api.handle) {
            api.handle = dlopen("libsqlite3.dylib", RTLD_LAZY);
        }
        if (api.handle) {
            api.openV2 = (HGSQLiteOpenV2Fn)dlsym(api.handle, "sqlite3_open_v2");
            api.close = (HGSQLiteCloseFn)dlsym(api.handle, "sqlite3_close");
            api.prepareV2 = (HGSQLitePrepareV2Fn)dlsym(api.handle, "sqlite3_prepare_v2");
            api.step = (HGSQLiteStepFn)dlsym(api.handle, "sqlite3_step");
            api.finalize = (HGSQLiteFinalizeFn)dlsym(api.handle, "sqlite3_finalize");
            api.columnText = (HGSQLiteColumnTextFn)dlsym(api.handle, "sqlite3_column_text");
            api.columnInt = (HGSQLiteColumnIntFn)dlsym(api.handle, "sqlite3_column_int");
        }
    });
    return &api;
}

static NSString *const HGPhotoMediaRoot = @"/private/var/mobile/Media";
static NSString *const HGPhotoDCIMRoot = @"/private/var/mobile/Media/DCIM";
static NSString *const HGPhotoThumbRoot = @"/private/var/mobile/Media/PhotoData/Thumbnails/V2";
static NSString *const HGPhotoDatabasePath = @"/private/var/mobile/Media/PhotoData/Photos.sqlite";

static BOOL HGPBool(id value) {
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value boolValue];
    return NO;
}

static NSDictionary *HGStatus(NSString *path) {
    NSDictionary *dict = hd_status(path);
    return [dict isKindOfClass:[NSDictionary class]] ? dict : @{};
}

static NSDictionary *HGList(NSString *path) {
    NSDictionary *dict = hd_list(path);
    return [dict isKindOfClass:[NSDictionary class]] ? dict : @{};
}

static BOOL HGCopyMediaFile(NSString *src, NSString *dst) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createFileAtPath:dst contents:nil attributes:nil];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:dst];
    if (!handle) return NO;
    const unsigned long long chunk = 4ULL * 1024ULL * 1024ULL;
    unsigned long long offset = 0;
    BOOL ok = YES;
    while (ok) {
        NSDictionary *r = hd_read(src, offset, chunk);
        if (![r isKindOfClass:[NSDictionary class]] || !HGPBool(r[@"ok"])) {
            ok = NO;
            break;
        }
        NSData *data = [r[@"data"] isKindOfClass:[NSData class]] ? r[@"data"] : nil;
        if (!data || data.length == 0) break;
        @try {
            [handle writeData:data];
        } @catch (NSException *exception) {
            ok = NO;
            break;
        }
        offset += data.length;
        if (data.length < chunk) break;
    }
    [handle closeFile];
    return ok;
}

/// Copies Photos.sqlite (+ WAL/SHM) into the app's Caches/HGPhotoDB and returns its path.
static NSString *HGCopyPhotosDatabase(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    if (!caches.count) return nil;
    NSString *dbDir = [caches[0] stringByAppendingPathComponent:@"HGPhotoDB"];
    [fm createDirectoryAtPath:dbDir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *dstMain = [dbDir stringByAppendingPathComponent:@"Photos.sqlite"];
    [fm removeItemAtPath:dstMain error:NULL];
    if (!HGPBool(HGStatus(HGPhotoDatabasePath)[@"exists"])) return nil;
    if (!HGCopyMediaFile(HGPhotoDatabasePath, dstMain)) return nil;
    for (NSString *suffix in @[@"-wal", @"-shm"]) {
        NSString *src = [HGPhotoDatabasePath stringByAppendingString:suffix];
        NSString *dst = [dstMain stringByAppendingString:suffix];
        [fm removeItemAtPath:dst error:NULL];
        if (HGPBool(HGStatus(src)[@"exists"])) {
            HGCopyMediaFile(src, dst);
        }
    }
    return dstMain;
}

@interface HGPhotoAssetRow : NSObject
@property (nonatomic, copy) NSString *directory;
@property (nonatomic, copy) NSString *filename;
@property (nonatomic, assign) BOOL hidden;
@end
@implementation HGPhotoAssetRow
@end

static NSArray<HGPhotoAssetRow *> *HGLoadAssetRows(void) {
    NSString *dbPath = HGCopyPhotosDatabase();
    if (!dbPath) return @[];
    HGPhotoSQLiteAPI *api = HGPhotoSQLite();
    if (!api->handle || !api->openV2 || !api->close || !api->prepareV2 || !api->step ||
        !api->finalize || !api->columnText || !api->columnInt) {
        [[NSFileManager defaultManager] removeItemAtPath:[dbPath stringByDeletingLastPathComponent] error:NULL];
        return @[];
    }
    sqlite3 *db = NULL;
    if (api->openV2(dbPath.UTF8String, &db, HGPhotoSQLiteOpenReadOnly, NULL) != HGPhotoSQLiteOK || !db) {
        if (db) api->close(db);
        [[NSFileManager defaultManager] removeItemAtPath:[dbPath stringByDeletingLastPathComponent] error:NULL];
        return @[];
    }
    NSMutableArray<HGPhotoAssetRow *> *rows = [NSMutableArray array];
    const char *sql = "SELECT ZDIRECTORY, ZFILENAME, ZHIDDEN FROM ZASSET WHERE ZFILENAME IS NOT NULL";
    sqlite3_stmt *stmt = NULL;
    if (api->prepareV2(db, sql, -1, &stmt, NULL) == HGPhotoSQLiteOK && stmt) {
        while (api->step(stmt) == HGPhotoSQLiteRow) {
            const unsigned char *dirC = api->columnText(stmt, 0);
            const unsigned char *fileC = api->columnText(stmt, 1);
            if (!fileC) continue;
            HGPhotoAssetRow *row = [HGPhotoAssetRow new];
            row.directory = dirC ? [NSString stringWithUTF8String:(const char *)dirC] : @"";
            row.filename = [NSString stringWithUTF8String:(const char *)fileC];
            row.hidden = api->columnInt(stmt, 2) == 1;
            [rows addObject:row];
        }
        api->finalize(stmt);
    }
    api->close(db);
    [[NSFileManager defaultManager] removeItemAtPath:[dbPath stringByDeletingLastPathComponent] error:NULL];
    return rows;
}

static NSString *HGResolvedPath(NSString *dir, NSString *file) {
    NSString *trimmed = [dir hasPrefix:@"/"] ? [dir substringFromIndex:1] : dir;
    if ([trimmed hasPrefix:@"PhotoData/"] || [trimmed hasPrefix:@"DCIM/"] ||
        [trimmed isEqualToString:@"PhotoData"] || [trimmed isEqualToString:@"DCIM"]) {
        return [NSString stringWithFormat:@"%@/%@/%@", HGPhotoMediaRoot, trimmed, file];
    }
    return [NSString stringWithFormat:@"%@/%@/%@", HGPhotoDCIMRoot, trimmed, file];
}

static NSString *HGUpperNoHyphen(NSString *value) {
    return [[value uppercaseString] stringByReplacingOccurrencesOfString:@"-" withString:@""];
}

static NSString *HGAssetUUIDFromFilename(NSString *filename) {
    return HGUpperNoHyphen([[filename lastPathComponent] stringByDeletingPathExtension]);
}

static NSString *HGHexKeyFromName(NSString *name) {
    NSString *base = HGUpperNoHyphen([name stringByDeletingPathExtension]);
    if (base.length < 32) return nil;
    const char *utf8 = base.UTF8String;
    if (!utf8) return nil;
    NSUInteger len = strlen(utf8);
    if (len < 32) return nil;
    for (NSUInteger i = 0; i + 32 <= len; i++) {
        BOOL allHex = YES;
        for (NSUInteger j = 0; j < 32; j++) {
            char c = utf8[i + j];
            if (!((c >= '0' && c <= '9') || (c >= 'A' && c <= 'F'))) {
                allHex = NO;
                break;
            }
        }
        if (allHex) {
            return [[NSString alloc] initWithBytes:utf8 + i length:32 encoding:NSASCIIStringEncoding];
        }
    }
    return nil;
}

static BOOL HGIsAssetUUID(NSString *value) {
    NSString *hex = HGUpperNoHyphen(value);
    if (hex.length != 32) return NO;
    const char *utf8 = hex.UTF8String;
    for (NSUInteger i = 0; i < 32; i++) {
        char c = utf8[i];
        if (!((c >= '0' && c <= '9') || (c >= 'A' && c <= 'F'))) return NO;
    }
    return YES;
}

static NSString *HGDerivedUUID(NSString *path) {
    NSString *name = [[path lastPathComponent] stringByDeletingPathExtension];
    NSString *normalized = HGUpperNoHyphen(name);
    if (normalized.length >= 32) {
        NSString *suffix = [normalized substringFromIndex:normalized.length - 32];
        if (HGIsAssetUUID(suffix)) return suffix;
    }
    // Same FNV-1a 64-bit fallback as the Swift uploader, hashing the full path.
    uint64_t hash = 1469598103934665603ULL;
    const unsigned char *bytes = (const unsigned char *)path.UTF8String;
    if (bytes) {
        while (*bytes) {
            hash ^= (uint64_t)(*bytes);
            hash *= 1099511628211ULL;
            bytes++;
        }
    }
    return [NSString stringWithFormat:@"%016llX", (unsigned long long)hash];
}

static NSSet<NSString *> *HGPreviewExtensions(void) {
    static NSSet<NSString *> *set;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        set = [NSSet setWithArray:@[@"jpg", @"jpeg", @"png", @"heic", @"heif", @"webp", @"bmp", @"gif", @"tif", @"tiff"]];
    });
    return set;
}

static BOOL HGIsPreviewImage(NSString *name) {
    NSString *ext = [[name pathExtension] lowercaseString];
    return ext.length > 0 && [HGPreviewExtensions() containsObject:ext];
}

static BOOL HGIsVideoPath(NSString *path) {
    NSString *ext = [[path pathExtension] lowercaseString];
    static NSSet<NSString *> *set;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        set = [NSSet setWithArray:@[@"mov", @"mp4", @"m4v", @"avi", @"mkv", @"3gp"]];
    });
    return ext.length > 0 && [set containsObject:ext];
}

static NSString *HDFirstPreviewFile(NSString *dir, NSUInteger depth) {
    if (depth > 4) return nil;
    NSDictionary *r = HGList(dir);
    if (!HGPBool(r[@"ok"])) return nil;
    NSArray *entries = [r[@"entries"] isKindOfClass:[NSArray class]] ? r[@"entries"] : @[];
    NSString *firstAny = nil;
    NSMutableArray<NSString *> *subdirs = [NSMutableArray array];
    for (NSDictionary *entry in entries) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = [entry[@"name"] isKindOfClass:[NSString class]] ? entry[@"name"] : nil;
        if (!name.length) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        if (HGPBool(entry[@"isDir"])) {
            [subdirs addObject:full];
            continue;
        }
        if (HGPBool(entry[@"isLink"])) continue;
        if (HGIsPreviewImage(name)) return full;
        if (!firstAny) firstAny = full;
    }
    if (firstAny) return firstAny;
    for (NSString *sub in subdirs) {
        NSString *found = HDFirstPreviewFile(sub, depth + 1);
        if (found) return found;
    }
    return nil;
}

static NSDictionary<NSString *, NSString *> *HGBuildDerivativeIndex(void) {
    NSMutableDictionary<NSString *, NSString *> *index = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *stack = [NSMutableArray arrayWithObject:HGPhotoThumbRoot];
    NSUInteger visited = 0;
    const NSUInteger maxVisited = 100000;
    while (stack.count && visited < maxVisited) {
        NSString *dir = [stack lastObject];
        [stack removeLastObject];
        NSDictionary *r = HGList(dir);
        if (!HGPBool(r[@"ok"])) continue;
        NSArray *entries = [r[@"entries"] isKindOfClass:[NSArray class]] ? r[@"entries"] : @[];
        for (NSDictionary *entry in entries) {
            if (visited >= maxVisited) break;
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            visited++;
            NSString *name = [entry[@"name"] isKindOfClass:[NSString class]] ? entry[@"name"] : nil;
            if (!name.length) continue;
            NSString *full = [dir stringByAppendingPathComponent:name];
            if (HGPBool(entry[@"isDir"])) {
                NSString *key = HGHexKeyFromName(name);
                if (key && !index[key]) {
                    NSString *preview = HDFirstPreviewFile(full, 0);
                    if (preview) index[key] = preview;
                }
                [stack addObject:full];
            } else if (HGPBool(entry[@"isLink"])) {
                continue;
            } else if (HGIsPreviewImage(name)) {
                NSString *key = HGHexKeyFromName(name);
                if (key && !index[key]) index[key] = full;
            }
        }
    }
    return index;
}

@interface HGPhotoSourceRow : NSObject
@property (nonatomic, copy) NSString *original;
@property (nonatomic, copy, nullable) NSString *thumb;
@end
@implementation HGPhotoSourceRow
@end

@implementation HGPhotoItem
@end

@implementation HGPhotoScanner

+ (NSArray<HGPhotoItem *> *)scanPhotos {
    NSArray<HGPhotoAssetRow *> *rows = HGLoadAssetRows();
    NSDictionary<NSString *, NSString *> *index = HGBuildDerivativeIndex();
    NSMutableSet<NSString *> *usedThumbs = [NSMutableSet set];
    NSMutableArray<HGPhotoSourceRow *> *hiddenOriginals = [NSMutableArray array];
    NSMutableArray<HGPhotoSourceRow *> *hiddenDerivatives = [NSMutableArray array];
    NSMutableArray<HGPhotoSourceRow *> *normalOriginals = [NSMutableArray array];
    NSMutableArray<HGPhotoSourceRow *> *normalDerivatives = [NSMutableArray array];

    for (HGPhotoAssetRow *row in rows) {
        NSString *original = HGResolvedPath(row.directory ?: @"", row.filename ?: @"");
        BOOL exists = original.length > 0 && HGPBool(HGStatus(original)[@"exists"]);
        NSString *key = HGAssetUUIDFromFilename(row.filename ?: @"");
        NSString *thumb = key.length ? index[key] : nil;
        if (thumb) [usedThumbs addObject:thumb];
        if (original.length == 0) continue;
        HGPhotoSourceRow *src = [HGPhotoSourceRow new];
        src.original = original;
        src.thumb = thumb;
        if (exists) {
            [(row.hidden ? hiddenOriginals : normalOriginals) addObject:src];
        } else if (thumb) {
            [(row.hidden ? hiddenDerivatives : normalDerivatives) addObject:src];
        }
    }

    NSMutableArray<NSString *> *otherThumbs = [NSMutableArray array];
    for (NSString *thumb in index.allValues) {
        if (![usedThumbs containsObject:thumb]) [otherThumbs addObject:thumb];
    }
    [otherThumbs sortUsingSelector:@selector(compare:)];

    NSMutableArray<HGPhotoItem *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    void (^appendRows)(NSArray<HGPhotoSourceRow *> *, BOOL) = ^(NSArray<HGPhotoSourceRow *> *list, BOOL hidden) {
        for (HGPhotoSourceRow *src in list) {
            NSString *dedupe = src.thumb ?: [@"orig:" stringByAppendingString:src.original];
            if ([seen containsObject:dedupe]) continue;
            [seen addObject:dedupe];
            HGPhotoItem *item = [HGPhotoItem new];
            item.thumbPath = src.thumb;
            BOOL hasOriginal = src.original.length > 0 && HGPBool(HGStatus(src.original)[@"exists"]);
            item.originalPath = hasOriginal ? src.original : nil;
            item.assetName = [src.original lastPathComponent] ?: @"";
            item.hidden = hidden;
            item.video = hasOriginal && HGIsVideoPath(src.original);
            [out addObject:item];
        }
    };

    appendRows(hiddenOriginals, YES);
    appendRows(hiddenDerivatives, YES);
    appendRows(normalOriginals, NO);
    appendRows(normalDerivatives, NO);

    for (NSString *thumb in otherThumbs) {
        if ([seen containsObject:thumb]) continue;
        [seen addObject:thumb];
        HGPhotoItem *item = [HGPhotoItem new];
        item.thumbPath = thumb;
        item.originalPath = nil;
        item.assetName = [thumb lastPathComponent] ?: @"";
        item.hidden = NO;
        item.video = NO;
        [out addObject:item];
    }
    return out;
}

+ (NSString *)uniqueKeyForItem:(HGPhotoItem *)item {
    NSString *uuid = [[item.assetName lastPathComponent] stringByDeletingPathExtension];
    if (!HGIsAssetUUID(uuid)) {
        uuid = HGDerivedUUID(item.thumbPath ?: item.assetName ?: @"");
    }
    return uuid;
}

@end
