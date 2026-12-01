// Smtc.hpp — see Smtc.cpp.
#pragma once

// 1 = some app reports Playing to the system media controls, 0 = none,
// -1 = SMTC unavailable (Windows < 10 1809, MinGW build). Call from the audio-polling thread only.
int smtcAnyPlaying();
