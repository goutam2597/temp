#ifndef RUNNER_PLATFORM_CHANNEL_H_
#define RUNNER_PLATFORM_CHANNEL_H_

#include <flutter/binary_messenger.h>
#include <windows.h>

// Registers the `teampulse/platform` method channel and the tray icon.
void RegisterPlatformChannel(flutter::BinaryMessenger* messenger, HWND window);

// Gives the platform layer first look at window messages (tray icon, hide on
// close). Returns true when the message was handled; the result goes in *out.
bool HandlePlatformMessage(HWND hwnd, UINT message, WPARAM wparam,
                           LPARAM lparam, LRESULT* out);

#endif  // RUNNER_PLATFORM_CHANNEL_H_
