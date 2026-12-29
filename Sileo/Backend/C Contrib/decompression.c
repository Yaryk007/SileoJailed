//
//  Decompression.c
//  Sileo
//
//  Created by Amy While on 23/03/2023.
//  Copyright © 2023 Sileo Team. All rights reserved.
//

#include <stdio.h>
#include <stdint.h>
#include <string.h>

#import <bzlib.h>
#import <stdint.h>
#import <zlib.h>


uint8_t decompressGzip(FILE *input, FILE *output) {
    uint8_t inBuf[16384];
    uint8_t outBuf[16384];
    memset(inBuf, 0, sizeof(inBuf));
    memset(outBuf, 0, sizeof(outBuf));
    uint32_t have = 0;
    
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    
    int32_t status = inflateInit2_(&stream, MAX_WBITS + 32, ZLIB_VERSION, sizeof(stream));
    if (status != Z_OK) {
        return 2;
    }
    uint8_t error = 0;
    do {
        stream.avail_in = (unsigned int)fread(inBuf, 1, 16384, input);
        if (ferror(input)) {
            error = 3;
            goto cleanup;
        }
        if (!stream.avail_in)
            break;
        stream.next_in = inBuf;
        do {
            stream.avail_out = 16384;
            stream.next_out = outBuf;
            status = inflate(&stream, Z_NO_FLUSH);
            switch (status) {
                case Z_NEED_DICT:
                    error = 4;
                    goto cleanup;
                case Z_DATA_ERROR:
                    error = 5;
                    goto cleanup;
                case Z_MEM_ERROR:
                    error = 6;
                    goto cleanup;
                case Z_STREAM_ERROR:
                    error = 7;
                    goto cleanup;
                default:
                    break;
            }
            have = 16384 - stream.avail_out;
            size_t wrote = fwrite(outBuf, 1, have, output);
            if (wrote != have) {
                error = 8;
                goto cleanup;
            }
        } while (stream.avail_out == 0);
    } while (status != Z_STREAM_END);
    
    if (status != Z_STREAM_END) {
        error = 9;
    }
cleanup:
    inflateEnd(&stream);
    return error;
}

uint8_t decompressXz(FILE *input, FILE *output, uint8_t type) {
    (void)input; (void)output; (void)type;
    return 3;
}

uint8_t decompressBzip(FILE *input, FILE *output) {
    uint8_t error = 0;
    uint8_t buf[4096];
    memset(buf, 0, sizeof(buf));
    
    int bzError = 0;
    BZFILE *bzf = BZ2_bzReadOpen(&bzError, input, 0, 0, NULL, 0);
    if (bzError != BZ_OK) {
        error = 1;
        goto cleanup;
    }
    while (bzError == BZ_OK) {
        int read = BZ2_bzRead(&bzError, bzf, buf, sizeof(buf));
        if (bzError == BZ_OK || bzError == BZ_STREAM_END) {
            size_t wrote = fwrite(buf, 1, read, output);
            if (wrote != read) {
                error = 2;
                goto cleanup;
            }
        }
    }
    if (bzError != BZ_STREAM_END) {
        error = 3;
    }
cleanup:
    BZ2_bzReadClose(NULL, bzf);
    return error;
}

uint8_t decompressZst(FILE *input, FILE *output) {
    (void)input; (void)output;
    return 3;
}
