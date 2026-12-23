// Loads the built driver the way coreaudiod does and exercises it without installing anything.
//   Driver/test.sh
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <stdio.h>
#include <mach/mach_time.h>
#include <string.h>
#include <unistd.h>
static int bad;
#define CHECK(c, ...) do { if (!(c)) { bad++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); puts(""); } } while (0)

int main(int argc, char **argv) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (UInt8 *)argv[1], strlen(argv[1]), true);
    CFPlugInRef plug = CFPlugInCreate(NULL, url);
    if (!plug) { puts("FAIL: bundle does not load"); return 1; }
    CFArrayRef f = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plug);
    if (!f || CFArrayGetCount(f) != 1) { puts("FAIL: no factory"); return 1; }
    IUnknownVTbl **unk = CFPlugInInstanceCreate(NULL, CFArrayGetValueAtIndex(f, 0), kAudioServerPlugInTypeUUID);
    AudioServerPlugInDriverRef d = NULL;
    if (!unk || (*unk)->QueryInterface(unk, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), (LPVOID *)&d) || !d) { puts("FAIL: no interface"); return 1; }
    CHECK((*d)->Initialize(d, NULL) == 0, "initialize");

    // Everything the HAL requires of each object, with size and data agreeing.
    struct { AudioObjectID o; UInt32 s[24]; } need[] = {
        {1, {'bcls','clas','stdv','lmak','ownd','dev#','uidd','rsrc'}},
        {2, {'bcls','clas','stdv','lnam','lmak','ownd','uid ','muid','tran','akin','clkd','livn','goin','dflt','sflt','ltnc','stm#','ctrl','saft','nsrt','nsr#','hidn','ring','dch2'}},
        {3, {'bcls','clas','stdv','lnam','lmak','ownd','uid ','muid','tran','akin','clkd','livn','goin','dflt','sflt','ltnc','stm#','ctrl','saft','nsrt','nsr#','hidn','ring','dch2'}},
        {4, {'bcls','clas','stdv','ownd','sact','sdir','term','schn','ltnc','sfmt','pft ','sfma','pfta'}},
        {5, {'bcls','clas','stdv','ownd','sact','sdir','term','schn','ltnc','sfmt','pft ','sfma','pfta'}},
    };
    for (int i = 0; i < 5; i++) for (int k = 0; k < 24 && need[i].s[k]; k++) {
        AudioObjectPropertyAddress a = { need[i].s[k], kAudioObjectPropertyScopeGlobal, 0 };
        UInt32 size = 0, got = 0; char buf[512]; CFStringRef q = CFSTR("SoundzMic");
        UInt32 c = CFSwapInt32HostToBig(a.mSelector);
        CHECK((*d)->HasProperty(d, need[i].o, 0, &a), "object %u lacks '%.4s'", need[i].o, (char *)&c);
        OSStatus s1 = (*d)->GetPropertyDataSize(d, need[i].o, 0, &a, sizeof q, &q, &size);
        OSStatus s2 = (*d)->GetPropertyData(d, need[i].o, 0, &a, sizeof q, &q, sizeof buf, &got, buf);
        CHECK(!s1 && !s2 && size == got, "object %u '%.4s' status %d %d size %u %u", need[i].o, (char *)&c, s1, s2, size, got);
    }
    AudioObjectPropertyAddress junk = { 'zzzz', kAudioObjectPropertyScopeGlobal, 0 };
    CHECK(!(*d)->HasProperty(d, 2, 0, &junk), "claims unknown property");

    // Voice played into the feed comes out of the mic, sample for sample.
    AudioServerPlugInIOCycleInfo c = {0}; float w[512], r[512];
    CHECK(!(*d)->StartIO(d, 2, 1) && !(*d)->StartIO(d, 3, 2), "start");
    int wrong = 0;
    for (int n = 0; n < 1000; n++) {
        for (int i = 0; i < 512; i++) w[i] = (float)((n * 512 + i) % 1000 + 1);
        c.mOutputTime.mSampleTime = n * 512.0; c.mInputTime.mSampleTime = n * 512.0 - 1024;
        (*d)->DoIOOperation(d, 3, 5, 2, kAudioServerPlugInIOOperationWriteMix, 512, &c, w, NULL);
        (*d)->DoIOOperation(d, 2, 4, 1, kAudioServerPlugInIOOperationReadInput, 512, &c, r, NULL);
        for (int i = 0; i < 512; i++) { long t = (n - 2) * 512L + i; if (r[i] != (t < 0 ? 0 : (float)(t % 1000 + 1))) wrong++; }
    }
    CHECK(!wrong, "%d wrong samples", wrong);
    // When Soundz stops talking the mic goes silent instead of repeating itself, including after a pause.
    c.mInputTime.mSampleTime = 1000 * 512.0;
    (*d)->DoIOOperation(d, 2, 4, 1, kAudioServerPlugInIOOperationReadInput, 512, &c, r, NULL);
    for (int i = wrong = 0; i < 512; i++) wrong += r[i] != 0;
    CHECK(!wrong, "stale audio after stop");
    c.mOutputTime.mSampleTime = 1000 * 512.0 + 9000; c.mInputTime.mSampleTime = 1000 * 512.0 + 4000;
    (*d)->DoIOOperation(d, 3, 5, 2, kAudioServerPlugInIOOperationWriteMix, 512, &c, w, NULL);
    (*d)->DoIOOperation(d, 2, 4, 1, kAudioServerPlugInIOOperationReadInput, 512, &c, r, NULL);
    for (int i = wrong = 0; i < 512; i++) wrong += r[i] != 0;
    CHECK(!wrong, "stale audio in a gap");

    // The clock runs at 48 kHz.
    Float64 s0, s1; UInt64 h0, h1, seed;
    (*d)->GetZeroTimeStamp(d, 2, 1, &s0, &h0, &seed); usleep(800000); (*d)->GetZeroTimeStamp(d, 3, 2, &s1, &h1, &seed);
    mach_timebase_info_data_t t; mach_timebase_info(&t);
    double rate = (s1 - s0) / ((double)(h1 - h0) * t.numer / t.denom / 1e9);
    CHECK(s1 > s0 && rate > 47999 && rate < 48001, "clock rate %f", rate);
    CHECK(!(*d)->StopIO(d, 2, 1) && !(*d)->StopIO(d, 3, 2), "stop");
    puts(bad ? "driver test FAILED" : "driver test passed");
    return bad != 0;
}
