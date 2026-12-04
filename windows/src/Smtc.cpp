// Smtc.cpp — Windows "Now Playing": does any app report Playing to the system media controls
// (GlobalSystemMediaTransportControlsSessionManager)? Music players and browsers do; idle DAWs,
// calls and KuroCat do not.
//
// Raw WinRT ABI with combase.dll resolved at runtime: no static WinRT imports, so the exe still
// starts on Windows 7/8 (SMTC needs 10 1809+). Own translation unit because the ABI headers need
// a Windows 10 target while main.cpp targets Windows 7.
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
#include <wrl/client.h>
#include <windows.foundation.h>
#include <windows.foundation.collections.h>
#include <windows.media.control.h>

namespace {

using Microsoft::WRL::ComPtr;
using namespace ABI::Windows::Foundation;
using namespace ABI::Windows::Foundation::Collections;
using namespace ABI::Windows::Media::Control;

using RoGetActivationFactoryFn = HRESULT(WINAPI*)(HSTRING, REFIID, void**);
using WindowsCreateStringReferenceFn = HRESULT(WINAPI*)(PCWSTR, UINT32, HSTRING_HEADER*, HSTRING*);
using ManagerRequest = IAsyncOperation<GlobalSystemMediaTransportControlsSessionManager*>;

// GlobalSystemMediaTransportControlsSessionPlaybackStatus::Playing (Closed=0 ... Playing=4, Paused=5).
// Compared as int because the enumerator's spelling differs across SDK header styles.
constexpr int kPlaybackStatusPlaying = 4;

// Only touched from the single audio-polling thread (MTA); released there by smtcShutdown().
bool g_unsupported = false;  // SMTC doesn't exist on this system: stop trying
ComPtr<IGlobalSystemMediaTransportControlsSessionManagerStatics> g_statics;
ComPtr<ManagerRequest> g_request;  // pending RequestAsync, checked once per poll
ComPtr<IGlobalSystemMediaTransportControlsSessionManager> g_manager;

enum class Load { Ok, Retry, Unsupported };

Load loadStatics() {
    // Windows 8+. System32 only: Windows 7 has no combase.dll, and a plain LoadLibraryW would then
    // look in the exe's folder (DLL planting). Every Windows with combase.dll supports this flag.
    static const HMODULE combase = LoadLibraryExW(L"combase.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!combase) return Load::Unsupported;
    auto getFactory = reinterpret_cast<RoGetActivationFactoryFn>(
        GetProcAddress(combase, "RoGetActivationFactory"));
    auto makeRef = reinterpret_cast<WindowsCreateStringReferenceFn>(
        GetProcAddress(combase, "WindowsCreateStringReference"));
    if (!getFactory || !makeRef) return Load::Unsupported;

    const wchar_t* cls = RuntimeClass_Windows_Media_Control_GlobalSystemMediaTransportControlsSessionManager;
    HSTRING_HEADER header{};
    HSTRING className = nullptr;
    if (FAILED(makeRef(cls, static_cast<UINT32>(wcslen(cls)), &header, &className))) return Load::Retry;
    const HRESULT hr = getFactory(className, __uuidof(IGlobalSystemMediaTransportControlsSessionManagerStatics),
                                  reinterpret_cast<void**>(g_statics.ReleaseAndGetAddressOf()));
    if (SUCCEEDED(hr)) return Load::Ok;
    // Class missing = Windows 10 before 1809. Anything else (e.g. COM not ready yet) is retried.
    return hr == REGDB_E_CLASSNOTREG ? Load::Unsupported : Load::Retry;
}

// The session manager, or null while it is still being requested (e.g. slow right after login).
IGlobalSystemMediaTransportControlsSessionManager* manager() {
    if (g_manager) return g_manager.Get();
    if (g_unsupported) return nullptr;
    if (!g_statics) {
        const Load load = loadStatics();
        if (load == Load::Unsupported) g_unsupported = true;
        if (load != Load::Ok) return nullptr;
    }
    if (!g_request) {
        if (FAILED(g_statics->RequestAsync(g_request.ReleaseAndGetAddressOf()))) g_request.Reset();
        return nullptr;  // check the result on the next poll
    }
    ComPtr<IAsyncInfo> info;
    AsyncStatus status = AsyncStatus::Started;
    if (FAILED(g_request.As(&info)) || FAILED(info->get_Status(&status))) {
        g_request.Reset();
        return nullptr;
    }
    if (status == AsyncStatus::Started) return nullptr;
    if (status == AsyncStatus::Completed) g_request->GetResults(g_manager.ReleaseAndGetAddressOf());
    g_request.Reset();  // done; on error or cancel, the next poll asks again
    return g_manager.Get();
}

}  // namespace

bool smtcAnyPlaying() {
    IGlobalSystemMediaTransportControlsSessionManager* mgr = manager();
    if (!mgr) return false;

    ComPtr<IVectorView<GlobalSystemMediaTransportControlsSession*>> sessions;
    if (FAILED(mgr->GetSessions(&sessions)) || !sessions) return false;
    unsigned int count = 0;
    sessions->get_Size(&count);
    for (unsigned int i = 0; i < count; ++i) {
        ComPtr<IGlobalSystemMediaTransportControlsSession> session;
        if (FAILED(sessions->GetAt(i, &session)) || !session) continue;
        ComPtr<IGlobalSystemMediaTransportControlsSessionPlaybackInfo> playback;
        if (FAILED(session->GetPlaybackInfo(&playback)) || !playback) continue;
        GlobalSystemMediaTransportControlsSessionPlaybackStatus st{};
        if (SUCCEEDED(playback->get_PlaybackStatus(&st)) && static_cast<int>(st) == kPlaybackStatusPlaying) {
            return true;
        }
    }
    return false;
}

void smtcShutdown() {
    g_manager.Reset();
    g_request.Reset();
    g_statics.Reset();
}

#else  // MinGW: no WinRT ABI headers; callers fall back to the music-player list.

bool smtcAnyPlaying() { return false; }
void smtcShutdown() {}

#endif
