#ifndef SAH_CRASH_MARKER_H
#define SAH_CRASH_MARKER_H

/// Writes one byte to `fileDescriptor` when this process crashes. The crash itself, including the
/// system's crash report, continues as usual. Call on the main thread. -1 turns the marker off.
void SAHSetCrashMarker(int fileDescriptor);

#endif
