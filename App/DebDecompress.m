#import "DebDecompress.h"
#import "Backend/C Contrib/decompression.h"

#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <stdio.h>
#import <sys/types.h>
#import <unistd.h>

// Minimal libarchive ABI. We only need the streaming "raw" reader: it applies
// every compiled-in decompression filter (gzip, bzip2, xz/lzma, zstd, ...)
// and hands back the decompressed byte stream as one entry. Tar parsing is
// done in Swift so archive paths are never extracted onto the filesystem.
typedef struct archive aoa_archive;
typedef struct archive_entry aoa_archive_entry;
typedef aoa_archive *(*aoa_read_new_fn)(void);
typedef int (*aoa_support_fn)(aoa_archive *);
typedef int (*aoa_open_memory_fn)(aoa_archive *, const void *, size_t);
typedef int (*aoa_next_header_fn)(aoa_archive *, aoa_archive_entry **);
typedef ssize_t (*aoa_read_data_fn)(aoa_archive *, void *, size_t);
typedef int (*aoa_read_free_fn)(aoa_archive *);
typedef const char *(*aoa_error_string_fn)(aoa_archive *);

typedef struct {
    void *handle;
    aoa_read_new_fn read_new;
    aoa_support_fn support_filter_all;
    aoa_support_fn support_format_raw;
    aoa_open_memory_fn open_memory;
    aoa_next_header_fn next_header;
    aoa_read_data_fn read_data;
    aoa_read_free_fn read_free;
    aoa_error_string_fn error_string;
    char loadError[256];
} AOALibArchive;

static AOALibArchive gLibArchive;
static dispatch_once_t gLibArchiveOnce;

static BOOL AOALoadLibArchive(void) {
    dispatch_once(&gLibArchiveOnce, ^{
        const char *paths[] = {
            "/usr/lib/libarchive.2.dylib",
            "/usr/lib/libarchive.dylib",
            "/usr/lib/libarchive.2.dylib",
            "libarchive.2.dylib",
            "libarchive.dylib",
            NULL
        };
        void *handle = NULL;
        for (int i = 0; paths[i]; i++) {
            handle = dlopen(paths[i], RTLD_LAZY | RTLD_LOCAL);
            if (handle) break;
        }
        if (!handle) {
            const char *err = dlerror();
            snprintf(gLibArchive.loadError, sizeof(gLibArchive.loadError),
                     "libarchive unavailable: %s", err ? err : "dlopen failed");
            return;
        }
        gLibArchive.handle = handle;
        gLibArchive.read_new = (aoa_read_new_fn)dlsym(handle, "archive_read_new");
        gLibArchive.support_filter_all = (aoa_support_fn)dlsym(handle, "archive_read_support_filter_all");
        gLibArchive.support_format_raw = (aoa_support_fn)dlsym(handle, "archive_read_support_format_raw");
        gLibArchive.open_memory = (aoa_open_memory_fn)dlsym(handle, "archive_read_open_memory");
        gLibArchive.next_header = (aoa_next_header_fn)dlsym(handle, "archive_read_next_header");
        gLibArchive.read_data = (aoa_read_data_fn)dlsym(handle, "archive_read_data");
        gLibArchive.read_free = (aoa_read_free_fn)dlsym(handle, "archive_read_free");
        gLibArchive.error_string = (aoa_error_string_fn)dlsym(handle, "archive_error_string");
        if (!gLibArchive.read_new || !gLibArchive.support_filter_all ||
            !gLibArchive.support_format_raw || !gLibArchive.open_memory ||
            !gLibArchive.next_header || !gLibArchive.read_data ||
            !gLibArchive.read_free || !gLibArchive.error_string) {
            snprintf(gLibArchive.loadError, sizeof(gLibArchive.loadError),
                     "libarchive is missing required decode symbols");
            dlclose(handle);
            gLibArchive.handle = NULL;
        }
    });
    return gLibArchive.handle != NULL;
}

static void AOASetError(NSError **error, NSString *message) {
    if (!error) return;
    *error = [NSError errorWithDomain:@"SileoJailed.DebDecompress"
                                 code:1
                             userInfo:@{NSLocalizedDescriptionKey: message ?: @"Decompression failed"}];
}

static NSData *AOALibArchiveRawInflate(NSData *compressed, NSError **error) {
    if (!AOALoadLibArchive()) {
        NSString *message = [NSString stringWithUTF8String:gLibArchive.loadError];
        AOASetError(error, message.length ? message : @"libarchive unavailable");
        return nil;
    }

    aoa_archive *archive = gLibArchive.read_new();
    if (!archive) {
        AOASetError(error, @"libarchive could not allocate a reader");
        return nil;
    }

    gLibArchive.support_filter_all(archive);
    gLibArchive.support_format_raw(archive);
    if (gLibArchive.open_memory(archive, compressed.bytes, compressed.length) != 0) {
        NSString *message = @"libarchive could not read the compressed stream";
        const char *detail = gLibArchive.error_string(archive);
        if (detail && detail[0]) message = [NSString stringWithUTF8String:detail];
        gLibArchive.read_free(archive);
        AOASetError(error, message);
        return nil;
    }

    aoa_archive_entry *entry = NULL;
    int headerResult = gLibArchive.next_header(archive, &entry);
    if (headerResult != 0 && headerResult != -20 /* ARCHIVE_WARN */) {
        NSString *message = @"compressed stream has no decodable payload";
        const char *detail = gLibArchive.error_string(archive);
        if (detail && detail[0]) message = [NSString stringWithUTF8String:detail];
        gLibArchive.read_free(archive);
        AOASetError(error, message);
        return nil;
    }

    NSMutableData *output = [NSMutableData data];
    uint8_t buffer[65536];
    ssize_t count = 0;
    while ((count = gLibArchive.read_data(archive, buffer, sizeof(buffer))) > 0) {
        [output appendBytes:buffer length:(NSUInteger)count];
        if (output.length > 256ULL * 1024ULL * 1024ULL) {
            gLibArchive.read_free(archive);
            AOASetError(error, @"decompressed archive exceeds the 256 MB safety limit");
            return nil;
        }
    }
    if (count < 0) {
        NSString *message = @"compressed stream is corrupt or truncated";
        const char *detail = gLibArchive.error_string(archive);
        if (detail && detail[0]) message = [NSString stringWithUTF8String:detail];
        gLibArchive.read_free(archive);
        AOASetError(error, message);
        return nil;
    }

    gLibArchive.read_free(archive);
    return output;
}

static NSData *AOAFallbackGzipOrBzip2(NSData *compressed, NSString *ext, NSError **error) {
    BOOL isGzip = [ext isEqualToString:@"gz"];
    BOOL isBzip = [ext isEqualToString:@"bz2"] || [ext isEqualToString:@"bzip2"];
    if (!isGzip && !isBzip) return nil;

    NSString *token = [[NSUUID UUID] UUIDString];
    NSString *tmp = NSTemporaryDirectory() ?: @"/tmp";
    NSString *inputPath = [tmp stringByAppendingPathComponent:[NSString stringWithFormat:@"aoa-deb-%@.in", token]];
    NSString *outputPath = [tmp stringByAppendingPathComponent:[NSString stringWithFormat:@"aoa-deb-%@.out", token]];
    if (![compressed writeToFile:inputPath atomically:YES]) {
        AOASetError(error, @"could not stage the compressed archive for decoding");
        return nil;
    }

    FILE *input = fopen(inputPath.fileSystemRepresentation, "rb");
    FILE *output = fopen(outputPath.fileSystemRepresentation, "wb");
    if (!input || !output) {
        if (input) fclose(input);
        if (output) fclose(output);
        [[NSFileManager defaultManager] removeItemAtPath:inputPath error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:outputPath error:nil];
        AOASetError(error, @"could not open temporary files for decompression");
        return nil;
    }

    uint8_t status = isGzip ? decompressGzip(input, output) : decompressBzip(input, output);
    fclose(input);
    fclose(output);

    NSData *result = status == 0 ? [NSData dataWithContentsOfFile:outputPath] : nil;
    [[NSFileManager defaultManager] removeItemAtPath:inputPath error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:outputPath error:nil];
    if (status != 0 || !result) {
        AOASetError(error, [NSString stringWithFormat:@"%@ decoder failed (code %u)",
                           isGzip ? @"gzip" : @"bzip2", (unsigned)status]);
        return nil;
    }
    return result;
}

NSData * _Nullable AOADebDecompress(NSData *compressed,
                                    NSString * _Nullable extension,
                                    NSError * _Nullable * _Nullable error) {
    if (![compressed isKindOfClass:NSData.class] || compressed.length == 0) {
        AOASetError(error, @"empty compressed archive");
        return nil;
    }
    NSString *normalized = [(extension ?: @"") lowercaseString];
    if (normalized.length == 0 || [normalized isEqualToString:@"tar"]) {
        return compressed;
    }

    NSError *libarchiveError = nil;
    NSData *inflated = AOALibArchiveRawInflate(compressed, &libarchiveError);
    if (inflated) return inflated;

    NSError *fallbackError = nil;
    NSData *fallback = AOAFallbackGzipOrBzip2(compressed, normalized, &fallbackError);
    if (fallback) return fallback;

    AOASetError(error, fallbackError.localizedDescription ?: libarchiveError.localizedDescription ?: @"Unsupported compression format");
    return nil;
}
