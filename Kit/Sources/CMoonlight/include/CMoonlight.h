#pragma once

#include "../core/src/Limelight.h"

// For the tests. PlatformSockets.h normally defines this.
#ifndef SOCKET
#define SOCKET int
#endif
#include "../core/src/PlatformCrypto.h"
#include "AppleCrypto.h"

// Limelight's log callback is variadic, which Swift can't implement.
// This formats each line in C and hands over the finished text.
void PHSetLogSink(void (*sink)(const char* line));
