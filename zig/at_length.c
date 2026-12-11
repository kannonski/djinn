// A file's length in frames as Core Audio reads it from the container,
// priming and padding left out, without decoding: for the files ffmpeg
// streams onto a deck.
#include <AudioToolbox/AudioToolbox.h>
#include <stdint.h>
#include <string.h>

int seyir_at_length(const char *path, uint64_t *frames, double *rate) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    if (!url) return -1;
    ExtAudioFileRef f = NULL;
    OSStatus st = ExtAudioFileOpenURL(url, &f);
    CFRelease(url);
    if (st != noErr) return -1;
    SInt64 n = 0;
    UInt32 size = sizeof n;
    st = ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileLengthFrames, &size, &n);
    AudioStreamBasicDescription d;
    memset(&d, 0, sizeof d);
    size = sizeof d;
    if (st == noErr) st = ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &size, &d);
    ExtAudioFileDispose(f);
    if (st != noErr || n <= 0 || !(d.mSampleRate > 0)) return -1;
    *frames = (uint64_t)n;
    *rate = d.mSampleRate;
    return 0;
}
