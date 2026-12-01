// Smtc.cpp — Windows "Now Playing": is any app reporting playback to the system media
// controls (SMTC, GlobalSystemMediaTransportControlsSessionManager)?
//
// Music players and browsers (Chrome/Edge/Firefox via Media Session) register with SMTC while
// they play; idle DAWs, calls, games and KuroCat's own sounds do not.
//
// Uses the raw WinRT ABI and resolves combase.dll at runtime, so the exe has no static WinRT
// imports and still starts on Windows 7/8 (SMTC needs Windows 10 1809+; elsewhere -> -1).
// Separate translation unit because the ABI headers need a Windows 10 target, while main.cpp
// targets Windows 7 (_WIN32_WINNT=0x0601).
#include "Smtc.hpp"

#if defined(_MSC_VER)

#undef _WIN32_WINNT
#undef WINVER
#undef NTDDI_VERSION
#define _WIN32_WINNT 0x0A00
#define WINVER 0x0A00
#define NTDDI_VERSION 0x0A000006  // NTDDI_WIN10_RS5 (1809), first release with SMTC

#include <windows.h>
#include <winstring.h>
#include <windows.foundation.h>
#include <windows.foundation.collections.h>
#include <windows.media.control.h>

namespace {

using namespace ABI::Windows::Foundation;
using namespace ABI::Windows::Foundation::Collections;
using namespace ABI::Windows::Media::Control;

using RoGetActivationFactoryFn = HRESULT(WINAPI*)(HSTRING, REFIID, void**);
using WindowsCreateStringReferenceFn = HRESULT(WINAPI*)(PCWSTR, UINT32, HSTRING_HEADER*, HSTRING*);

template <typename T>
struct ComPtr {
    T* p = nullptr;
    ~ComPtr() { if (p) p->Release(); }
    T** put() { if (p) { p->Release(); p = nullptr; } return &p; }
    T* operator->() const { return p; }
    explicit operator bool() const { return p != nullptr; }
};

// Only touched from the single audio-polling thread (MTA).
bool g_initTried = false;
IGlobalSystemMediaTransportControlsSessionManager* g_manager = nullptr;

IGlobalSystemMediaTransportControlsSessionManager* acquireManager() {
    if (g_initTried) return g_manager;
    g_initTried = true;

    HMODULE combase = LoadLibraryW(L"combase.dll");
    if (!combase) return nullptr;
    auto getFactory = reinterpret_cast<RoGetActivationFactoryFn>(
        GetProcAddress(combase, "RoGetActivationFactory"));
    auto makeRef = reinterpret_cast<WindowsCreateStringReferenceFn>(
        GetProcAddress(combase, "WindowsCreateStringReference"));
    if (!getFactory || !makeRef) return nullptr;

    const wchar_t* cls = RuntimeClass_Windows_Media_Control_GlobalSystemMediaTransportControlsSessionManager;
    HSTRING_HEADER header{};
    HSTRING className = nullptr;
    if (FAILED(makeRef(cls, static_cast<UINT32>(wcslen(cls)), &header, &className))) return nullptr;

    ComPtr<IGlobalSystemMediaTransportControlsSessionManagerStatics> statics;
    if (FAILED(getFactory(className, __uuidof(IGlobalSystemMediaTransportControlsSessionManagerStatics),
                          reinterpret_cast<void**>(statics.put())))) {
        return nullptr;  // Windows older than 10 1809
    }

    ComPtr<IAsyncOperation<GlobalSystemMediaTransportControlsSessionManager*>> op;
    if (FAILED(statics->RequestAsync(op.put())) || !op) return nullptr;

    // Wait without a completion handler: poll the async status (this thread is a worker).
    ComPtr<IAsyncInfo> info;
    if (FAILED(op->QueryInterface(__uuidof(IAsyncInfo), reinterpret_cast<void**>(info.put())))) return nullptr;
    AsyncStatus status = AsyncStatus::Started;
    for (int i = 0; i < 300; ++i) {  // up to ~3 s, once per process
        if (FAILED(info->get_Status(&status)) || status != AsyncStatus::Started) break;
        Sleep(10);
    }
    if (status != AsyncStatus::Completed) return nullptr;

    IGlobalSystemMediaTransportControlsSessionManager* mgr = nullptr;
    if (FAILED(op->GetResults(&mgr)) || !mgr) return nullptr;
    g_manager = mgr;  // kept for the process lifetime
    return g_manager;
}

}  // namespace

int smtcAnyPlaying() {
    IGlobalSystemMediaTransportControlsSessionManager* mgr = acquireManager();
    if (!mgr) return -1;

    ComPtr<IVectorView<GlobalSystemMediaTransportControlsSession*>> sessions;
    if (FAILED(mgr->GetSessions(sessions.put())) || !sessions) return 0;
    unsigned int count = 0;
    sessions->get_Size(&count);
    for (unsigned int i = 0; i < count; ++i) {
        ComPtr<IGlobalSystemMediaTransportControlsSession> session;
        if (FAILED(sessions->GetAt(i, session.put())) || !session) continue;
        ComPtr<IGlobalSystemMediaTransportControlsSessionPlaybackInfo> playback;
        if (FAILED(session->GetPlaybackInfo(playback.put())) || !playback) continue;
        GlobalSystemMediaTransportControlsSessionPlaybackStatus st{};
        // Enumerator spelling differs across SDK header styles; Playing is 4 (Closed=0 ... Paused=5).
        if (SUCCEEDED(playback->get_PlaybackStatus(&st)) && static_cast<int>(st) == 4) {
            return 1;
        }
    }
    return 0;
}

#else  // MinGW: no WinRT ABI headers; callers fall back to the music-player list.

int smtcAnyPlaying() { return -1; }

#endif
