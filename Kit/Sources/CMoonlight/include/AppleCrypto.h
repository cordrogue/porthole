#pragma once

#include <stdbool.h>

// AES-128-GCM is public on Apple platforms only through CryptoKit, which is Swift.
// PortholeKit supplies both halves here before a stream starts.
typedef bool (*PHSeal)(const unsigned char* key, const unsigned char* iv, int ivLength,
                       const unsigned char* input, int length,
                       unsigned char* output, unsigned char* tag, int tagLength);
typedef bool (*PHOpen)(const unsigned char* key, const unsigned char* iv, int ivLength,
                       const unsigned char* tag, int tagLength,
                       const unsigned char* input, int length, unsigned char* output);

void PHSetGCM(PHSeal seal, PHOpen open);
