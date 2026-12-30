#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Decompresses a single compressed tar stream (`.tar.gz`, `.tar.bz2`,
/// `.tar.xz`, `.tar.zst`, or `.tar.zstd`) without extracting any files.
///
/// Uses the system libarchive dylib through dlopen so the app does not gain a
/// hard link-time dependency on an @rpath library that is not bundled. Gzip
/// and bzip2 fall back to Sileo's compiled-in zlib/bz2 helpers if libarchive
/// is unavailable. Pass an empty or "tar" extension to receive the input
/// unchanged.
FOUNDATION_EXPORT NSData * _Nullable AOADebDecompress(NSData *compressed,
                                                     NSString * _Nullable extension,
                                                     NSError * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
