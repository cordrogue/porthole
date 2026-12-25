// Replaces moonlight-common-c's PlatformCrypto.c, which needs OpenSSL or mbedTLS.
// AES-CBC and random bytes come from CommonCrypto and Security. AES-GCM comes from CryptoKit.
// The replay window is upstream's, unchanged in behavior. GPL-3.0, like the file it replaces.
#include "Limelight-internal.h"
#include "AppleCrypto.h"

#include <CommonCrypto/CommonCryptor.h>
#include <Security/SecRandom.h>
#include <stdarg.h>

static PHSeal gcmSeal;
static PHOpen gcmOpen;

void PHSetGCM(PHSeal seal, PHOpen open) {
    gcmSeal = seal;
    gcmOpen = open;
}

// CBC chains across calls unless the IV is reset, so its cryptor lives in the context.
static bool cbc(PPLT_CRYPTO_CONTEXT ctx, CCOperation operation, int flags,
                const unsigned char* key, int keyLength, const unsigned char* iv,
                const unsigned char* input, int length,
                unsigned char* output, int capacity, int* outputLength) {
    CCCryptorRef cryptor = (CCCryptorRef)ctx->ctx;
    // A padding cryptor holds back state after finishing, so each finished message starts fresh.
    if (cryptor != NULL && (flags & CIPHER_FLAG_RESET_IV)) {
        CCCryptorRelease(cryptor);
        cryptor = NULL;
        ctx->ctx = NULL;
    }
    if (cryptor == NULL) {
        CCOptions options = (flags & CIPHER_FLAG_FINISH) ? kCCOptionPKCS7Padding : 0;
        if (CCCryptorCreate(operation, kCCAlgorithmAES, options, key, (size_t)keyLength, iv, &cryptor) != kCCSuccess) {
            return false;
        }
        ctx->ctx = (EVP_CIPHER_CTX*)cryptor;
        ctx->initialized = true;
    }

    size_t moved = 0;
    if (CCCryptorUpdate(cryptor, input, (size_t)length, output, (size_t)capacity, &moved) != kCCSuccess) {
        return false;
    }
    if (flags & CIPHER_FLAG_FINISH) {
        size_t tail = 0;
        if (CCCryptorFinal(cryptor, output + moved, (size_t)capacity - moved, &tail) != kCCSuccess) {
            return false;
        }
        moved += tail;
    }
    *outputLength = (int)moved;
    return true;
}

bool PltEncryptMessage(PPLT_CRYPTO_CONTEXT ctx, int algorithm, int flags,
                       unsigned char* key, int keyLength,
                       unsigned char* iv, int ivLength,
                       unsigned char* tag, int tagLength,
                       unsigned char* inputData, int inputDataLength,
                       unsigned char* outputData, int* outputDataLength) {
    if (algorithm == ALGORITHM_AES_GCM) {
        if (gcmSeal == NULL || !gcmSeal(key, iv, ivLength, inputData, inputDataLength, outputData, tag, tagLength)) {
            return false;
        }
        *outputDataLength = inputDataLength;
        return true;
    }

    if (flags & CIPHER_FLAG_PAD_TO_BLOCK_SIZE) {
        int padded = ROUND_TO_PKCS7_PADDED_LEN(inputDataLength);
        memset(&inputData[inputDataLength], padded - inputDataLength, (size_t)(padded - inputDataLength));
        inputDataLength = padded;
    }
    return cbc(ctx, kCCEncrypt, flags, key, keyLength, iv, inputData, inputDataLength,
               outputData, ROUND_TO_PKCS7_PADDED_LEN(inputDataLength), outputDataLength);
}

static bool isReplayed(PPLT_CRYPTO_CONTEXT ctx, unsigned char index, uint32_t sequence) {
    if (index >= ctx->replayWindowCount) {
        return true;
    }
    PREPLAY_WINDOW window = &ctx->replayWindows[index];
    if (!window->decryptedAuthedMessage) {
        return false;
    }
    uint32_t ahead = sequence - window->lastDecryptedAuthedSeqNum;
    if (ahead > 0 && ahead < 0x80000000) {
        return false;
    }
    uint32_t behind = window->lastDecryptedAuthedSeqNum - sequence;
    if (behind == 0 || behind >= REPLAY_WINDOW_SIZE) {
        return true;
    }
    return (window->replayWindow[behind / 64] & ((uint64_t)1 << (behind % 64))) != 0;
}

static void recordSequence(PPLT_CRYPTO_CONTEXT ctx, unsigned char index, uint32_t sequence) {
    PREPLAY_WINDOW window = &ctx->replayWindows[index];
    uint32_t ahead = sequence - window->lastDecryptedAuthedSeqNum;
    if (!window->decryptedAuthedMessage || (ahead < 0x80000000 && ahead >= REPLAY_WINDOW_SIZE)) {
        memset(window->replayWindow, 0, sizeof(window->replayWindow));
        window->replayWindow[0] = 1;
        window->decryptedAuthedMessage = true;
        window->lastDecryptedAuthedSeqNum = sequence;
    }
    else if (ahead > 0 && ahead < 0x80000000) {
        int words = (int)(ahead / 64), bits = (int)(ahead % 64);
        for (int i = REPLAY_WINDOW_WORDS - 1; i >= 0; i--) {
            uint64_t value = 0;
            if (i >= words) {
                value = window->replayWindow[i - words] << bits;
                if (bits > 0 && i > words) {
                    value |= window->replayWindow[i - words - 1] >> (64 - bits);
                }
            }
            window->replayWindow[i] = value;
        }
        window->replayWindow[0] |= 1;
        window->lastDecryptedAuthedSeqNum = sequence;
    }
    else if (ahead != 0) {
        uint32_t behind = window->lastDecryptedAuthedSeqNum - sequence;
        window->replayWindow[behind / 64] |= (uint64_t)1 << (behind % 64);
    }
}

bool PltDecryptMessage(PPLT_CRYPTO_CONTEXT ctx, int algorithm, int flags,
                       unsigned char replayWindowIndex,
                       unsigned int sequenceNumber,
                       unsigned char* key, int keyLength,
                       unsigned char* iv, int ivLength,
                       unsigned char* tag, int tagLength,
                       unsigned char* inputData, int inputDataLength,
                       unsigned char* outputData, int* outputDataLength) {
    if (algorithm == ALGORITHM_AES_GCM) {
        bool checked = !(flags & CIPHER_FLAG_NO_REPLAY_CHECK);
        if (checked && isReplayed(ctx, replayWindowIndex, sequenceNumber)) {
            return false;
        }
        if (gcmOpen == NULL || !gcmOpen(key, iv, ivLength, tag, tagLength, inputData, inputDataLength, outputData)) {
            return false;
        }
        *outputDataLength = inputDataLength;
        if (checked) {
            recordSequence(ctx, replayWindowIndex, sequenceNumber);
        }
        return true;
    }
    return cbc(ctx, kCCDecrypt, flags, key, keyLength, iv, inputData, inputDataLength,
               outputData, ROUND_TO_PKCS7_PADDED_LEN(inputDataLength), outputDataLength);
}

PPLT_CRYPTO_CONTEXT PltCreateCryptoContext(unsigned char replayWindowCount) {
    PPLT_CRYPTO_CONTEXT ctx = calloc(1, sizeof(*ctx) + replayWindowCount * sizeof(REPLAY_WINDOW));
    if (ctx != NULL) {
        ctx->replayWindowCount = replayWindowCount;
    }
    return ctx;
}

void PltDestroyCryptoContext(PPLT_CRYPTO_CONTEXT ctx) {
    if (ctx == NULL) {
        return;
    }
    if (ctx->ctx != NULL) {
        CCCryptorRelease((CCCryptorRef)ctx->ctx);
    }
    free(ctx);
}

bool PltGenerateRandomData(unsigned char* data, int length) {
    return length == 0 || (length > 0 && SecRandomCopyBytes(kSecRandomDefault, (size_t)length, data) == errSecSuccess);
}

void PltSecureZero(void* ptr, size_t len) {
    if (ptr != NULL && len > 0) {
        memset_s(ptr, len, 0, len);
    }
}

static void (*logSink)(const char* line);

static void formatLog(const char* format, ...) {
    char line[1024];
    va_list args;
    va_start(args, format);
    vsnprintf(line, sizeof(line), format, args);
    va_end(args);
    if (logSink != NULL) {
        logSink(line);
    }
}

void PHSetLogSink(void (*sink)(const char* line)) {
    logSink = sink;
    LiSetLoggingCallback(formatLog);
}
