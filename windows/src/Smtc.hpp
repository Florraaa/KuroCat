// Smtc.hpp — see Smtc.cpp.
#pragma once

// True when some app reports Playing to the system media controls. False on Windows < 10 1809,
// in MinGW builds, and while the session manager is still being requested.
// Call from the audio-polling thread only. Never blocks.
bool smtcAnyPlaying();

// Releases the SMTC objects. Call on the audio-polling thread before it calls CoUninitialize().
void smtcShutdown();
