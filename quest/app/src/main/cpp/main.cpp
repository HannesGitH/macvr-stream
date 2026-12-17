// MacVR Stream, Quest side.
// Connects to the Mac streamer, sends head/controller tracking every frame, decodes the
// HEVC stereo video it gets back and submits each frame as an OpenXR projection layer
// posed exactly where the Mac rendered it, so the runtime's timewarp corrects for latency.
#include <android_native_app_glue.h>
#include <android/log.h>
#include <android/hardware_buffer.h>
#include <media/NdkMediaCodec.h>
#include <media/NdkImageReader.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <jni.h>
#define XR_USE_PLATFORM_ANDROID
#define XR_USE_GRAPHICS_API_OPENGL_ES
#define XR_USE_TIMESPEC
#include <openxr/openxr.h>
#include <openxr/openxr_platform.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/system_properties.h>
#include <sys/time.h>
#include <aaudio/AAudio.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "protocol.h"

#define TAG "MacVR"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)
#define XR(call) xrCheck((call), #call, __LINE__)

static bool xrCheck(XrResult r, const char* what, int line) {
    if (XR_FAILED(r)) { LOGE("%s failed: %d (line %d)", what, (int)r, line); return false; }
    return true;
}

static int64_t monoNs() {
    timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

static std::string prop(const char* name, const char* def) {
    char v[PROP_VALUE_MAX] = {};
    if (__system_property_get(name, v) > 0) return v;
    return def;
}

// ---------------------------------------------------------------- global state
static struct {
    android_app* app = nullptr;
    EGLDisplay dpy = EGL_NO_DISPLAY;
    EGLConfig cfg = nullptr;
    EGLContext ctx = EGL_NO_CONTEXT;
    EGLSurface surf = EGL_NO_SURFACE;

    XrInstance inst = XR_NULL_HANDLE;
    XrSystemId sys = XR_NULL_SYSTEM_ID;
    XrSession sess = XR_NULL_HANDLE;
    XrSpace space = XR_NULL_HANDLE;
    XrSessionState state = XR_SESSION_STATE_UNKNOWN;
    bool running = false;
    uint32_t eyeW = 0, eyeH = 0;
    std::atomic<float> hz{72.f};
    XrSwapchain sc[2] = {};
    std::vector<XrSwapchainImageOpenGLESKHR> scImg[2];
    std::vector<GLuint> fbo[2];
    bool srgb = false;

    XrActionSet aset = XR_NULL_HANDLE;
    XrAction aim, grip, trigger, squeeze, thumb, primary, secondary, menu, thumbClick, haptic;
    XrPath hand[2];
    XrSpace aimSpace[2], gripSpace[2];

    PFN_xrConvertTimespecTimeToTimeKHR convTime = nullptr;
    PFN_xrEnumerateDisplayRefreshRatesFB enumRates = nullptr;
    PFN_xrRequestDisplayRefreshRateFB requestRate = nullptr;
    PFN_xrGetDisplayRefreshRateFB getRate = nullptr;

    GLuint prog = 0, vao = 0, tex = 0;
    GLint uRect = -1, uLinearize = -1;
} g;

static PFNEGLCREATEIMAGEKHRPROC eglCreateImageKHR_;
static PFNEGLDESTROYIMAGEKHRPROC eglDestroyImageKHR_;
static PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC eglGetNativeClientBufferANDROID_;
static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC glEGLImageTargetTexture2DOES_;

static XrTime nowXr() {
    if (g.convTime) {
        timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        XrTime t;
        if (XR_SUCCEEDED(g.convTime(g.inst, &ts, &t))) return t;
    }
    return monoNs();
}

// ---------------------------------------------------------------- network
static bool sendAll(int fd, const void* p, size_t n) {
    auto* b = (const uint8_t*)p;
    while (n) {
        ssize_t r = ::send(fd, b, n, MSG_NOSIGNAL);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        b += r; n -= (size_t)r;
    }
    return true;
}
static bool recvAll(int fd, void* p, size_t n) {
    auto* b = (uint8_t*)p;
    while (n) {
        ssize_t r = ::recv(fd, b, n, 0);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        b += r; n -= (size_t)r;
    }
    return true;
}

static struct {
    std::mutex mu;
    int fd = -1;
    std::atomic<bool> connected{false};
    std::atomic<uint64_t> rxBytes{0};
    int64_t lastIdr = 0;

    bool send(uint32_t type, const void* p, uint32_t len) {
        std::vector<uint8_t> b(8 + len);
        proto::MsgHeader h{type, len};
        memcpy(b.data(), &h, 8);
        if (len) memcpy(b.data() + 8, p, len);
        std::lock_guard<std::mutex> l(mu);
        if (fd < 0) return false;
        return sendAll(fd, b.data(), b.size());
    }
    void requestIdr() {
        int64_t t = monoNs();
        if (t - lastIdr < 300000000LL) return;
        lastIdr = t;
        send(proto::IDR_REQUEST, nullptr, 0);
    }
} net;

struct FrameMeta { proto::VideoHeader hdr; int64_t arrival; uint32_t bytes; };
static std::mutex metaMu;
static FrameMeta meta[256];
static int64_t decodedAt[256];   // when the decoder output each frame (XrTime), by frameId % 256
static uint64_t decodedId[256];

// ---------------------------------------------------------------- decoded images
// Decoded images are taken from the AImageReader as soon as they are ready (listener thread) and queued here. Taking them
// only once per headset frame loses images: the decoder's output queue replaces an image that wasn't acquired in time.
static std::mutex imgMu;
static std::deque<std::pair<AImage*, AImageReader*>> pending;  // oldest first
static uint32_t imagesLost = 0;                                 // dropped from a too long queue, for feedback/stats

static void onImageAvailable(void*, AImageReader* r) {
    for (;;) {
        AImage* im = nullptr;
        if (AImageReader_acquireNextImage(r, &im) != AMEDIA_OK || !im) return;
        std::lock_guard<std::mutex> l(imgMu);
        pending.push_back({im, r});
        while (pending.size() > 3) { AImage_delete(pending.front().first); pending.pop_front(); imagesLost++; }
    }
}

// feedback for the Mac's adaptive bitrate, accumulated between Feedback messages
static struct { double decSum = 0, netSum = 0; int decN = 0, netN = 0; } fb;

// ---------------------------------------------------------------- decoder
static struct {
    AMediaCodec* codec = nullptr;
    int w = 0, h = 0;
    std::atomic<AImageReader*> reader{nullptr};
    std::atomic<bool> run{false};
    std::thread out;

    // stops the running codec; the old image reader is intentionally leaked, the render thread may still hold its images
    void stop() {
        if (!codec) return;
        run = false;
        if (out.joinable()) out.join();
        AMediaCodec_stop(codec);
        AMediaCodec_delete(codec);
        codec = nullptr;
    }

    bool start(int w_, int h_, const std::vector<uint8_t>& csd) {
        w = w_;
        h = h_;
        AImageReader* r = nullptr;
        if (AImageReader_newWithUsage(w, h, AIMAGE_FORMAT_PRIVATE, AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE, 8, &r) != AMEDIA_OK) {
            LOGE("AImageReader_newWithUsage failed");
            return false;
        }
        static AImageReader_ImageListener listener{nullptr, onImageAvailable};
        AImageReader_setImageListener(r, &listener);
        ANativeWindow* win = nullptr;
        AImageReader_getWindow(r, &win);
        std::string name = prop("debug.macvr.decoder", "c2.qti.hevc.decoder");
        codec = AMediaCodec_createCodecByName(name.c_str());
        if (!codec) codec = AMediaCodec_createDecoderByType("video/hevc");
        if (!codec) { LOGE("no HEVC decoder"); return false; }
        AMediaFormat* f = AMediaFormat_new();
        AMediaFormat_setString(f, AMEDIAFORMAT_KEY_MIME, "video/hevc");
        AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_WIDTH, w);
        AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_HEIGHT, h);
        AMediaFormat_setBuffer(f, "csd-0", csd.data(), csd.size());
        AMediaFormat_setInt32(f, "low-latency", 1);
        AMediaFormat_setInt32(f, "vendor.qti-ext-dec-low-latency.enable", 1);
        // output in decode order: without it the Qualcomm decoder holds every frame for ~9 ms more (measured, dectest)
        AMediaFormat_setInt32(f, "vendor.qti-ext-dec-picture-order.enable", 1);
        AMediaFormat_setInt32(f, "priority", 0);
        AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, 8 << 20);
        media_status_t st = AMediaCodec_configure(codec, f, win, nullptr, 0);
        AMediaFormat_delete(f);
        if (st != AMEDIA_OK) { LOGE("decoder configure failed: %d", st); return false; }
        if (AMediaCodec_start(codec) != AMEDIA_OK) { LOGE("decoder start failed"); return false; }
        char* cname = nullptr;
        AMediaCodec_getName(codec, &cname);
        LOGI("decoder %s started at %dx%d", cname ? cname : "?", w, h);
        if (cname) AMediaCodec_releaseName(codec, cname);
        run = true;
        out = std::thread([this] {
            while (run) {
                AMediaCodecBufferInfo info;
                ssize_t i = AMediaCodec_dequeueOutputBuffer(codec, &info, 10000);
                if (i >= 0) {
                    {
                        std::lock_guard<std::mutex> l(metaMu);
                        uint64_t fid = (uint64_t)info.presentationTimeUs;
                        decodedAt[fid % 256] = nowXr();
                        decodedId[fid % 256] = fid;
                        const FrameMeta& fm = meta[fid % 256];
                        if (fm.hdr.frameId == fid) { fb.decSum += (double)(decodedAt[fid % 256] - fm.arrival) / 1e6; fb.decN++; }
                    }
                    AMediaCodec_releaseOutputBuffer(codec, (size_t)i, info.size > 0);
                } else if (i == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
                    AMediaFormat* of = AMediaCodec_getOutputFormat(codec);
                    LOGI("decoder output format: %s", AMediaFormat_toString(of));
                    AMediaFormat_delete(of);
                }
            }
        });
        reader.store(r);
        return true;
    }

    bool feed(const uint8_t* d, size_t n, uint64_t pts) {
        ssize_t i = AMediaCodec_dequeueInputBuffer(codec, 50000);
        if (i < 0) { LOGE("decoder input full, dropping frame"); return false; }
        size_t cap = 0;
        uint8_t* buf = AMediaCodec_getInputBuffer(codec, (size_t)i, &cap);
        if (!buf || cap < n) {
            LOGE("input buffer too small (%zu < %zu)", cap, n);
            AMediaCodec_queueInputBuffer(codec, (size_t)i, 0, 0, pts, 0);
            return false;
        }
        memcpy(buf, d, n);
        return AMediaCodec_queueInputBuffer(codec, (size_t)i, 0, n, pts, 0) == AMEDIA_OK;
    }
} dec;

// VPS/SPS/PPS from an Annex-B access unit, as csd-0
static std::vector<uint8_t> extractParamSets(const uint8_t* d, size_t n) {
    auto findStart = [&](size_t from) -> size_t {
        for (size_t k = from; k + 3 <= n; k++)
            if (d[k] == 0 && d[k + 1] == 0 && d[k + 2] == 1) return k;
        return n;
    };
    std::vector<uint8_t> out;
    size_t s = findStart(0);
    while (s < n) {
        size_t p = s + 3, e = findStart(p), end = e;
        while (end > p && d[end - 1] == 0) end--;
        if (p < end) {
            int type = (d[p] >> 1) & 0x3f;
            if (type >= 32 && type <= 34) {
                const uint8_t sc[4] = {0, 0, 0, 1};
                out.insert(out.end(), sc, sc + 4);
                out.insert(out.end(), d + p, d + end);
            }
        }
        s = e;
    }
    return out;
}

static void handleVideo(const std::vector<uint8_t>& buf) {
    proto::VideoHeader vh;
    memcpy(&vh, buf.data(), sizeof vh);
    const uint8_t* bs = buf.data() + sizeof vh;
    size_t n = buf.size() - sizeof vh;
    {
        std::lock_guard<std::mutex> l(metaMu);
        meta[vh.frameId % 256] = {vh, nowXr(), (uint32_t)n};
    }
    bool sizeChanged = dec.codec && ((int)vh.width != dec.w || (int)vh.height != dec.h);
    if (!dec.codec || sizeChanged) {
        if (!(vh.flags & proto::VIDEO_KEYFRAME)) { net.requestIdr(); return; }
        auto csd = extractParamSets(bs, n);
        if (csd.empty()) { LOGE("keyframe without parameter sets"); return; }
        if (sizeChanged) { LOGI("stream size changed to %ux%u, restarting decoder", vh.width, vh.height); dec.stop(); }
        if (!dec.start((int)vh.width, (int)vh.height, csd)) return;
    }
    if (!dec.feed(bs, n, vh.frameId)) net.requestIdr();
}

static void handleHaptic(const std::vector<uint8_t>& buf) {
    proto::Haptic hp;
    memcpy(&hp, buf.data(), sizeof hp);
    if (hp.hand > 1 || g.sess == XR_NULL_HANDLE || !g.running) return;
    XrHapticVibration v{XR_TYPE_HAPTIC_VIBRATION};
    v.duration = (XrDuration)(std::max(hp.durationSeconds, 0.001f) * 1e9f);
    v.frequency = hp.frequency > 0 ? hp.frequency : XR_FREQUENCY_UNSPECIFIED;
    v.amplitude = std::clamp(hp.amplitude, 0.f, 1.f);
    XrHapticActionInfo hi{XR_TYPE_HAPTIC_ACTION_INFO};
    hi.action = g.haptic;
    hi.subactionPath = g.hand[hp.hand];
    xrApplyHapticFeedback(g.sess, &hi, (XrHapticBaseHeader*)&v);
}

// ---------------------------------------------------------------- audio
// game audio from the Mac, played with AAudio from a jitter buffer (~50 ms)
static struct {
    std::mutex mu;
    std::vector<int16_t> ring = std::vector<int16_t>(48000 * 2);  // 1 s stereo
    size_t readPos = 0, writePos = 0, fill = 0;                     // in frames
    bool primed = false;
    AAudioStream* stream = nullptr;
    int64_t lastStartTry = 0;
} au;
constexpr size_t AUDIO_TARGET = 2400, AUDIO_MAX = 7200;  // 50 ms target, trim above 150 ms

static aaudio_data_callback_result_t audioCallback(AAudioStream*, void*, void* data, int32_t frames) {
    auto* out = (int16_t*)data;
    std::lock_guard<std::mutex> l(au.mu);
    size_t cap = au.ring.size() / 2;
    if (!au.primed && au.fill >= AUDIO_TARGET) au.primed = true;
    for (int32_t i = 0; i < frames; i++) {
        if (au.primed && au.fill > 0) {
            out[2 * i] = au.ring[2 * au.readPos];
            out[2 * i + 1] = au.ring[2 * au.readPos + 1];
            au.readPos = (au.readPos + 1) % cap;
            au.fill--;
        } else {
            out[2 * i] = out[2 * i + 1] = 0;
            au.primed = false;  // underrun: wait until the buffer is filled again
        }
    }
    return AAUDIO_CALLBACK_RESULT_CONTINUE;
}

static void audioError(AAudioStream*, void*, aaudio_result_t err) {
    LOGI("audio stream error %d, reopening", err);
    std::lock_guard<std::mutex> l(au.mu);
    au.stream = nullptr;  // leaked on purpose, closing it from the error callback is not allowed
}

static void ensureAudioStream() {
    if (au.stream) return;
    int64_t now = (int64_t)time(nullptr);
    if (now - au.lastStartTry < 1) return;
    au.lastStartTry = now;
    AAudioStreamBuilder* b = nullptr;
    if (AAudio_createStreamBuilder(&b) != AAUDIO_OK) return;
    AAudioStreamBuilder_setSampleRate(b, 48000);
    AAudioStreamBuilder_setChannelCount(b, 2);
    AAudioStreamBuilder_setFormat(b, AAUDIO_FORMAT_PCM_I16);
    AAudioStreamBuilder_setPerformanceMode(b, AAUDIO_PERFORMANCE_MODE_LOW_LATENCY);
    AAudioStreamBuilder_setUsage(b, AAUDIO_USAGE_GAME);
    AAudioStreamBuilder_setDataCallback(b, audioCallback, nullptr);
    AAudioStreamBuilder_setErrorCallback(b, audioError, nullptr);
    AAudioStream* s = nullptr;
    if (AAudioStreamBuilder_openStream(b, &s) == AAUDIO_OK && AAudioStream_requestStart(s) == AAUDIO_OK) {
        au.stream = s;
        LOGI("audio: %d Hz, %d ch, burst %d frames", AAudioStream_getSampleRate(s), AAudioStream_getChannelCount(s),
             AAudioStream_getFramesPerBurst(s));
    } else if (s) {
        AAudioStream_close(s);
    }
    AAudioStreamBuilder_delete(b);
}

static void handleAudio(const std::vector<uint8_t>& buf) {
    proto::AudioHeader h;
    memcpy(&h, buf.data(), sizeof h);
    if (h.channels != 2 || buf.size() < sizeof h + (size_t)h.frames * 4) return;
    ensureAudioStream();
    const auto* pcm = (const int16_t*)(buf.data() + sizeof h);
    std::lock_guard<std::mutex> l(au.mu);
    size_t cap = au.ring.size() / 2;
    for (uint32_t i = 0; i < h.frames; i++) {
        au.ring[2 * au.writePos] = pcm[2 * i];
        au.ring[2 * au.writePos + 1] = pcm[2 * i + 1];
        au.writePos = (au.writePos + 1) % cap;
        if (au.fill < cap) au.fill++; else au.readPos = (au.readPos + 1) % cap;
    }
    if (au.fill > AUDIO_MAX) {  // too much latency built up (clock drift, a stall): skip ahead
        size_t skip = au.fill - AUDIO_TARGET;
        au.readPos = (au.readPos + skip) % cap;
        au.fill -= skip;
    }
}

// asks the local network for a Mac with Wi-Fi streaming switched on ("MACVR?" broadcast, answer "MACVR!" + u16 port)
static bool discoverMac(int port, std::string& host, int& tcpPort) {
    int u = socket(AF_INET, SOCK_DGRAM, 0);
    if (u < 0) return false;
    int one = 1;
    setsockopt(u, SOL_SOCKET, SO_BROADCAST, &one, sizeof one);
    timeval tv{0, 500000};
    setsockopt(u, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    sockaddr_in b{};
    b.sin_family = AF_INET;
    b.sin_port = htons((uint16_t)port);
    b.sin_addr.s_addr = htonl(INADDR_BROADCAST);
    bool found = false;
    if (sendto(u, "MACVR?", 6, 0, (sockaddr*)&b, sizeof b) == 6) {
        uint8_t r[16];
        sockaddr_in from{};
        socklen_t fl = sizeof from;
        ssize_t n = recvfrom(u, r, sizeof r, 0, (sockaddr*)&from, &fl);
        if (n >= 8 && memcmp(r, "MACVR!", 6) == 0) {
            char ip[INET_ADDRSTRLEN];
            inet_ntop(AF_INET, &from.sin_addr, ip, sizeof ip);
            host = ip;
            tcpPort = r[6] | (r[7] << 8);
            found = true;
        }
    }
    close(u);
    return found;
}

static int connectTo(const std::string& host, int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in a{};
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)port);
    inet_pton(AF_INET, host.c_str(), &a.sin_addr);
    if (connect(fd, (sockaddr*)&a, sizeof a) != 0) { close(fd); return -1; }
    return fd;
}

static void netThread() {
    // debug.macvr.host pins the Mac; else USB (adb reverse on localhost) first, then Wi-Fi discovery
    std::string pinned = prop("debug.macvr.host", "");
    int port = atoi(prop("debug.macvr.port", "9944").c_str());
    LOGI("network: %s", pinned.empty() ? "USB, then Wi-Fi discovery" : ("pinned to " + pinned).c_str());
    std::vector<uint8_t> buf;
    for (;;) {
        std::string host = pinned.empty() ? "127.0.0.1" : pinned;
        int fd = connectTo(host, port);
        if (fd < 0 && pinned.empty()) {
            std::string found;
            int foundPort = port;
            if (discoverMac(port, found, foundPort)) {
                host = found;
                fd = connectTo(host, foundPort);
            }
        }
        if (fd < 0) { usleep(1000000); continue; }
        int one = 1, rcv = 4 << 20;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof rcv);
        { std::lock_guard<std::mutex> l(net.mu); net.fd = fd; }
        proto::Hello h{proto::VERSION, g.eyeW, g.eyeH, g.hz.load()};
        net.send(proto::HELLO, &h, sizeof h);
        net.lastIdr = 0;
        net.requestIdr();
        net.connected = true;
        bool announced = false;
        for (;;) {
            proto::MsgHeader mh;
            if (!recvAll(fd, &mh, sizeof mh) || mh.length > (32u << 20)) break;
            buf.resize(mh.length);
            if (!recvAll(fd, buf.data(), mh.length)) break;
            if (!announced) { LOGI("connected to Mac streamer at %s", host.c_str()); announced = true; }
            net.rxBytes += 8 + mh.length;
            if (mh.type == proto::VIDEO && mh.length > sizeof(proto::VideoHeader)) handleVideo(buf);
            else if (mh.type == proto::HAPTIC && mh.length >= sizeof(proto::Haptic)) handleHaptic(buf);
            else if (mh.type == proto::AUDIO && mh.length >= sizeof(proto::AudioHeader)) handleAudio(buf);
        }
        net.connected = false;
        { std::lock_guard<std::mutex> l(net.mu); net.fd = -1; }
        close(fd);
        if (announced) LOGI("disconnected from Mac streamer");
        usleep(1000000);
    }
}

// ---------------------------------------------------------------- EGL / GL
static bool initEgl() {
    g.dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    eglInitialize(g.dpy, nullptr, nullptr);
    const EGLint attr[] = {EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT_KHR, EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
                           EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
    EGLint n = 0;
    if (!eglChooseConfig(g.dpy, attr, &g.cfg, 1, &n) || n == 0) { LOGE("eglChooseConfig failed"); return false; }
    const EGLint cattr[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    g.ctx = eglCreateContext(g.dpy, g.cfg, EGL_NO_CONTEXT, cattr);
    const EGLint sattr[] = {EGL_WIDTH, 16, EGL_HEIGHT, 16, EGL_NONE};
    g.surf = eglCreatePbufferSurface(g.dpy, g.cfg, sattr);
    if (!eglMakeCurrent(g.dpy, g.surf, g.surf, g.ctx)) { LOGE("eglMakeCurrent failed"); return false; }
    eglCreateImageKHR_ = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    eglDestroyImageKHR_ = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    eglGetNativeClientBufferANDROID_ = (PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC)eglGetProcAddress("eglGetNativeClientBufferANDROID");
    glEGLImageTargetTexture2DOES_ = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    return eglCreateImageKHR_ && eglDestroyImageKHR_ && eglGetNativeClientBufferANDROID_ && glEGLImageTargetTexture2DOES_;
}

static GLuint compile(GLenum type, const char* src) {
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, nullptr);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) { char log[1024]; glGetShaderInfoLog(s, sizeof log, nullptr, log); LOGE("shader: %s", log); }
    return s;
}

static void initGl() {
    const char* vs = R"(#version 300 es
uniform vec4 uRect; // u0, vTop, u1, vBottom
out vec2 vUV;
void main() {
    vec2 p = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2));
    gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
    vUV = vec2(mix(uRect.x, uRect.z, p.x), mix(uRect.w, uRect.y, p.y));
})";
    const char* fs = R"(#version 300 es
#extension GL_OES_EGL_image_external_essl3 : require
precision mediump float;
uniform samplerExternalOES uTex;
uniform float uLinearize;
in vec2 vUV;
out vec4 o;
void main() {
    vec3 c = texture(uTex, vUV).rgb;
    o = vec4(mix(c, pow(c, vec3(2.2)), uLinearize), 1.0);
})";
    g.prog = glCreateProgram();
    glAttachShader(g.prog, compile(GL_VERTEX_SHADER, vs));
    glAttachShader(g.prog, compile(GL_FRAGMENT_SHADER, fs));
    glLinkProgram(g.prog);
    GLint ok = 0;
    glGetProgramiv(g.prog, GL_LINK_STATUS, &ok);
    if (!ok) { char log[1024]; glGetProgramInfoLog(g.prog, sizeof log, nullptr, log); LOGE("link: %s", log); }
    g.uRect = glGetUniformLocation(g.prog, "uRect");
    g.uLinearize = glGetUniformLocation(g.prog, "uLinearize");
    glGenVertexArrays(1, &g.vao);
    glGenTextures(1, &g.tex);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, g.tex);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
}

// ---------------------------------------------------------------- OpenXR
static bool initXr() {
    PFN_xrInitializeLoaderKHR initLoader = nullptr;
    xrGetInstanceProcAddr(XR_NULL_HANDLE, "xrInitializeLoaderKHR", (PFN_xrVoidFunction*)&initLoader);
    if (!initLoader) { LOGE("no xrInitializeLoaderKHR"); return false; }
    XrLoaderInitInfoAndroidKHR li{XR_TYPE_LOADER_INIT_INFO_ANDROID_KHR};
    li.applicationVM = g.app->activity->vm;
    li.applicationContext = g.app->activity->clazz;
    if (!XR(initLoader((XrLoaderInitInfoBaseHeaderKHR*)&li))) return false;

    uint32_t n = 0;
    xrEnumerateInstanceExtensionProperties(nullptr, 0, &n, nullptr);
    std::vector<XrExtensionProperties> props(n, {XR_TYPE_EXTENSION_PROPERTIES});
    xrEnumerateInstanceExtensionProperties(nullptr, n, &n, props.data());
    auto has = [&](const char* e) {
        for (auto& p : props) if (!strcmp(p.extensionName, e)) return true;
        return false;
    };
    std::vector<const char*> exts = {XR_KHR_ANDROID_CREATE_INSTANCE_EXTENSION_NAME, XR_KHR_OPENGL_ES_ENABLE_EXTENSION_NAME};
    bool hasTime = has(XR_KHR_CONVERT_TIMESPEC_TIME_EXTENSION_NAME), hasRate = has(XR_FB_DISPLAY_REFRESH_RATE_EXTENSION_NAME);
    if (hasTime) exts.push_back(XR_KHR_CONVERT_TIMESPEC_TIME_EXTENSION_NAME);
    if (hasRate) exts.push_back(XR_FB_DISPLAY_REFRESH_RATE_EXTENSION_NAME);

    XrInstanceCreateInfoAndroidKHR ai{XR_TYPE_INSTANCE_CREATE_INFO_ANDROID_KHR};
    ai.applicationVM = g.app->activity->vm;
    ai.applicationActivity = g.app->activity->clazz;
    XrInstanceCreateInfo ci{XR_TYPE_INSTANCE_CREATE_INFO};
    ci.next = &ai;
    strcpy(ci.applicationInfo.applicationName, "MacVR Stream");
    ci.applicationInfo.applicationVersion = 1;
    strcpy(ci.applicationInfo.engineName, "none");
    ci.applicationInfo.apiVersion = XR_API_VERSION_1_0;
    ci.enabledExtensionCount = (uint32_t)exts.size();
    ci.enabledExtensionNames = exts.data();
    if (!XR(xrCreateInstance(&ci, &g.inst))) return false;

    if (hasTime) xrGetInstanceProcAddr(g.inst, "xrConvertTimespecTimeToTimeKHR", (PFN_xrVoidFunction*)&g.convTime);
    if (hasRate) {
        xrGetInstanceProcAddr(g.inst, "xrEnumerateDisplayRefreshRatesFB", (PFN_xrVoidFunction*)&g.enumRates);
        xrGetInstanceProcAddr(g.inst, "xrRequestDisplayRefreshRateFB", (PFN_xrVoidFunction*)&g.requestRate);
        xrGetInstanceProcAddr(g.inst, "xrGetDisplayRefreshRateFB", (PFN_xrVoidFunction*)&g.getRate);
    }

    XrSystemGetInfo sgi{XR_TYPE_SYSTEM_GET_INFO};
    sgi.formFactor = XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY;
    if (!XR(xrGetSystem(g.inst, &sgi, &g.sys))) return false;

    PFN_xrGetOpenGLESGraphicsRequirementsKHR getReq = nullptr;
    xrGetInstanceProcAddr(g.inst, "xrGetOpenGLESGraphicsRequirementsKHR", (PFN_xrVoidFunction*)&getReq);
    XrGraphicsRequirementsOpenGLESKHR req{XR_TYPE_GRAPHICS_REQUIREMENTS_OPENGL_ES_KHR};
    XR(getReq(g.inst, g.sys, &req));

    XrGraphicsBindingOpenGLESAndroidKHR gb{XR_TYPE_GRAPHICS_BINDING_OPENGL_ES_ANDROID_KHR};
    gb.display = g.dpy;
    gb.config = g.cfg;
    gb.context = g.ctx;
    XrSessionCreateInfo si{XR_TYPE_SESSION_CREATE_INFO};
    si.next = &gb;
    si.systemId = g.sys;
    if (!XR(xrCreateSession(g.inst, &si, &g.sess))) return false;

    // reference space: stage (floor level) if available
    xrEnumerateReferenceSpaces(g.sess, 0, &n, nullptr);
    std::vector<XrReferenceSpaceType> spaces(n);
    xrEnumerateReferenceSpaces(g.sess, n, &n, spaces.data());
    XrReferenceSpaceCreateInfo rs{XR_TYPE_REFERENCE_SPACE_CREATE_INFO};
    rs.referenceSpaceType = std::find(spaces.begin(), spaces.end(), XR_REFERENCE_SPACE_TYPE_STAGE) != spaces.end()
                                ? XR_REFERENCE_SPACE_TYPE_STAGE : XR_REFERENCE_SPACE_TYPE_LOCAL;
    rs.poseInReferenceSpace.orientation.w = 1;
    if (!XR(xrCreateReferenceSpace(g.sess, &rs, &g.space))) return false;
    LOGI("reference space: %s", rs.referenceSpaceType == XR_REFERENCE_SPACE_TYPE_STAGE ? "STAGE" : "LOCAL");

    // per-eye swapchains
    XrViewConfigurationView vcv[2] = {{XR_TYPE_VIEW_CONFIGURATION_VIEW}, {XR_TYPE_VIEW_CONFIGURATION_VIEW}};
    XR(xrEnumerateViewConfigurationViews(g.inst, g.sys, XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO, 2, &n, vcv));
    float scale = (float)atof(prop("debug.macvr.scale", "1.0").c_str());
    g.eyeW = ((uint32_t)(vcv[0].recommendedImageRectWidth * scale) + 15) & ~15u;
    g.eyeH = ((uint32_t)(vcv[0].recommendedImageRectHeight * scale) + 15) & ~15u;
    LOGI("eye resolution %ux%u (recommended %ux%u, scale %.2f)", g.eyeW, g.eyeH,
         vcv[0].recommendedImageRectWidth, vcv[0].recommendedImageRectHeight, scale);

    xrEnumerateSwapchainFormats(g.sess, 0, &n, nullptr);
    std::vector<int64_t> fmts(n);
    xrEnumerateSwapchainFormats(g.sess, n, &n, fmts.data());
    int64_t fmt = fmts[0];
    if (std::find(fmts.begin(), fmts.end(), (int64_t)GL_SRGB8_ALPHA8) != fmts.end()) fmt = GL_SRGB8_ALPHA8;
    else if (std::find(fmts.begin(), fmts.end(), (int64_t)GL_RGBA8) != fmts.end()) fmt = GL_RGBA8;
    g.srgb = fmt == GL_SRGB8_ALPHA8;
    for (int e = 0; e < 2; e++) {
        XrSwapchainCreateInfo sci{XR_TYPE_SWAPCHAIN_CREATE_INFO};
        sci.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT | XR_SWAPCHAIN_USAGE_SAMPLED_BIT;
        sci.format = fmt;
        sci.sampleCount = 1;
        sci.width = g.eyeW;
        sci.height = g.eyeH;
        sci.faceCount = 1;
        sci.arraySize = 1;
        sci.mipCount = 1;
        if (!XR(xrCreateSwapchain(g.sess, &sci, &g.sc[e]))) return false;
        xrEnumerateSwapchainImages(g.sc[e], 0, &n, nullptr);
        g.scImg[e].assign(n, {XR_TYPE_SWAPCHAIN_IMAGE_OPENGL_ES_KHR});
        xrEnumerateSwapchainImages(g.sc[e], n, &n, (XrSwapchainImageBaseHeader*)g.scImg[e].data());
        g.fbo[e].resize(n);
        glGenFramebuffers((GLsizei)n, g.fbo[e].data());
        for (uint32_t i = 0; i < n; i++) {
            glBindFramebuffer(GL_FRAMEBUFFER, g.fbo[e][i]);
            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, g.scImg[e][i].image, 0);
        }
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);

    // controller actions
    XrActionSetCreateInfo asci{XR_TYPE_ACTION_SET_CREATE_INFO};
    strcpy(asci.actionSetName, "main");
    strcpy(asci.localizedActionSetName, "Main");
    XR(xrCreateActionSet(g.inst, &asci, &g.aset));
    xrStringToPath(g.inst, "/user/hand/left", &g.hand[0]);
    xrStringToPath(g.inst, "/user/hand/right", &g.hand[1]);
    auto mk = [&](XrActionType t, const char* name, XrAction* a) {
        XrActionCreateInfo ac{XR_TYPE_ACTION_CREATE_INFO};
        ac.actionType = t;
        strcpy(ac.actionName, name);
        strcpy(ac.localizedActionName, name);
        ac.countSubactionPaths = 2;
        ac.subactionPaths = g.hand;
        XR(xrCreateAction(g.aset, &ac, a));
    };
    mk(XR_ACTION_TYPE_POSE_INPUT, "aim", &g.aim);
    mk(XR_ACTION_TYPE_POSE_INPUT, "grip", &g.grip);
    mk(XR_ACTION_TYPE_FLOAT_INPUT, "trigger", &g.trigger);
    mk(XR_ACTION_TYPE_FLOAT_INPUT, "squeeze", &g.squeeze);
    mk(XR_ACTION_TYPE_VECTOR2F_INPUT, "thumbstick", &g.thumb);
    mk(XR_ACTION_TYPE_BOOLEAN_INPUT, "primary", &g.primary);
    mk(XR_ACTION_TYPE_BOOLEAN_INPUT, "secondary", &g.secondary);
    mk(XR_ACTION_TYPE_BOOLEAN_INPUT, "menu", &g.menu);
    mk(XR_ACTION_TYPE_BOOLEAN_INPUT, "thumbclick", &g.thumbClick);
    mk(XR_ACTION_TYPE_VIBRATION_OUTPUT, "haptic", &g.haptic);
    std::vector<XrActionSuggestedBinding> b;
    auto bind = [&](XrAction a, const char* path) {
        XrPath p;
        xrStringToPath(g.inst, path, &p);
        b.push_back({a, p});
    };
    for (const char* h : {"left", "right"}) {
        std::string base = std::string("/user/hand/") + h + "/input/";
        bind(g.aim, (base + "aim/pose").c_str());
        bind(g.grip, (base + "grip/pose").c_str());
        bind(g.trigger, (base + "trigger/value").c_str());
        bind(g.squeeze, (base + "squeeze/value").c_str());
        bind(g.thumb, (base + "thumbstick").c_str());
        bind(g.thumbClick, (base + "thumbstick/click").c_str());
        bind(g.haptic, (std::string("/user/hand/") + h + "/output/haptic").c_str());
    }
    bind(g.primary, "/user/hand/left/input/x/click");
    bind(g.secondary, "/user/hand/left/input/y/click");
    bind(g.menu, "/user/hand/left/input/menu/click");
    bind(g.primary, "/user/hand/right/input/a/click");
    bind(g.secondary, "/user/hand/right/input/b/click");
    XrInteractionProfileSuggestedBinding sb{XR_TYPE_INTERACTION_PROFILE_SUGGESTED_BINDING};
    xrStringToPath(g.inst, "/interaction_profiles/oculus/touch_controller", &sb.interactionProfile);
    sb.suggestedBindings = b.data();
    sb.countSuggestedBindings = (uint32_t)b.size();
    XR(xrSuggestInteractionProfileBindings(g.inst, &sb));
    for (int h = 0; h < 2; h++) {
        XrActionSpaceCreateInfo asc{XR_TYPE_ACTION_SPACE_CREATE_INFO};
        asc.subactionPath = g.hand[h];
        asc.poseInActionSpace.orientation.w = 1;
        asc.action = g.aim;
        XR(xrCreateActionSpace(g.sess, &asc, &g.aimSpace[h]));
        asc.action = g.grip;
        XR(xrCreateActionSpace(g.sess, &asc, &g.gripSpace[h]));
    }
    XrSessionActionSetsAttachInfo att{XR_TYPE_SESSION_ACTION_SETS_ATTACH_INFO};
    att.countActionSets = 1;
    att.actionSets = &g.aset;
    XR(xrAttachSessionActionSets(g.sess, &att));
    return true;
}

static void applyRefreshRate() {
    if (!g.enumRates || !g.requestRate) return;
    uint32_t n = 0;
    g.enumRates(g.sess, 0, &n, nullptr);
    std::vector<float> rates(n);
    g.enumRates(g.sess, n, &n, rates.data());
    float want = (float)atof(prop("debug.macvr.hz", "72").c_str()), best = rates.empty() ? 72.f : rates[0];
    for (float r : rates) if (fabsf(r - want) < fabsf(best - want)) best = r;
    XR(g.requestRate(g.sess, best));
    float cur = best;
    if (g.getRate) g.getRate(g.sess, &cur);
    g.hz = cur;
    LOGI("display refresh rate %.0f Hz (requested %.0f)", cur, best);
    proto::Hello h{proto::VERSION, g.eyeW, g.eyeH, cur};
    net.send(proto::HELLO, &h, sizeof h);
}

// ---------------------------------------------------------------- per-frame
static proto::Pose toProto(const XrPosef& p) {
    return {p.orientation.x, p.orientation.y, p.orientation.z, p.orientation.w, p.position.x, p.position.y, p.position.z};
}
static XrPosef fromProto(const proto::Pose& p) {
    XrPosef r;
    r.orientation = {p.qx, p.qy, p.qz, p.qw};
    r.position = {p.px, p.py, p.pz};
    return r;
}

struct Sample { uint64_t seq; int64_t sample, target; };
static Sample samples[512];
static uint64_t trackingSeq = 0;
static double lookaheadNs = 30e6;

static void sendTracking(XrTime displayTime, XrTime now, bool focused) {
    if (!net.connected) return;
    XrTime target = displayTime + (XrTime)lookaheadNs;
    XrViewLocateInfo vli{XR_TYPE_VIEW_LOCATE_INFO};
    vli.viewConfigurationType = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO;
    vli.displayTime = target;
    vli.space = g.space;
    XrViewState vs{XR_TYPE_VIEW_STATE};
    XrView views[2] = {{XR_TYPE_VIEW}, {XR_TYPE_VIEW}};
    uint32_t n = 0;
    if (XR_FAILED(xrLocateViews(g.sess, &vli, &vs, 2, &n, views))) return;
    if (!(vs.viewStateFlags & XR_VIEW_STATE_ORIENTATION_VALID_BIT)) return;

    proto::Tracking t{};
    t.seq = ++trackingSeq;
    t.sampleTimeNs = now;
    t.targetDisplayTimeNs = target;
    for (int e = 0; e < 2; e++) {
        t.views[e].pose = toProto(views[e].pose);
        t.views[e].fov = {views[e].fov.angleLeft, views[e].fov.angleRight, views[e].fov.angleUp, views[e].fov.angleDown};
    }
    if (focused) {
        for (int h = 0; h < 2; h++) {
            auto& c = t.controllers[h];
            XrSpaceLocation loc{XR_TYPE_SPACE_LOCATION};
            const XrSpaceLocationFlags ok = XR_SPACE_LOCATION_ORIENTATION_VALID_BIT | XR_SPACE_LOCATION_POSITION_VALID_BIT;
            if (XR_SUCCEEDED(xrLocateSpace(g.aimSpace[h], g.space, target, &loc)) && (loc.locationFlags & ok) == ok) {
                c.flags |= proto::CTRL_AIM_VALID;
                c.aim = toProto(loc.pose);
            }
            loc = {XR_TYPE_SPACE_LOCATION};
            if (XR_SUCCEEDED(xrLocateSpace(g.gripSpace[h], g.space, target, &loc)) && (loc.locationFlags & ok) == ok) {
                c.flags |= proto::CTRL_GRIP_VALID;
                c.grip = toProto(loc.pose);
            }
            XrActionStateGetInfo gi{XR_TYPE_ACTION_STATE_GET_INFO};
            gi.subactionPath = g.hand[h];
            XrActionStateFloat f{XR_TYPE_ACTION_STATE_FLOAT};
            gi.action = g.trigger;
            if (XR_SUCCEEDED(xrGetActionStateFloat(g.sess, &gi, &f))) c.trigger = f.currentState;
            f = {XR_TYPE_ACTION_STATE_FLOAT};
            gi.action = g.squeeze;
            if (XR_SUCCEEDED(xrGetActionStateFloat(g.sess, &gi, &f))) c.squeeze = f.currentState;
            XrActionStateVector2f v{XR_TYPE_ACTION_STATE_VECTOR2F};
            gi.action = g.thumb;
            if (XR_SUCCEEDED(xrGetActionStateVector2f(g.sess, &gi, &v))) { c.thumbX = v.currentState.x; c.thumbY = v.currentState.y; }
            const std::pair<XrAction, uint32_t> btns[] = {{g.primary, proto::BTN_PRIMARY}, {g.secondary, proto::BTN_SECONDARY},
                                                          {g.menu, proto::BTN_MENU}, {g.thumbClick, proto::BTN_THUMBSTICK}};
            for (auto& [a, bit] : btns) {
                XrActionStateBoolean bs{XR_TYPE_ACTION_STATE_BOOLEAN};
                gi.action = a;
                if (XR_SUCCEEDED(xrGetActionStateBoolean(g.sess, &gi, &bs)) && bs.currentState) c.buttons |= bit;
            }
        }
    }
    samples[t.seq % 512] = {t.seq, now, target};
    net.send(proto::TRACKING, &t, sizeof t);
}

struct Held { AImage* img = nullptr; EGLImageKHR egl = EGL_NO_IMAGE_KHR; };
static Held cur, prev;
static bool haveFrame = false;
static proto::VideoHeader curHdr;
static float rect[2][4];

static void releaseHeld(Held& h) {
    if (h.egl != EGL_NO_IMAGE_KHR) eglDestroyImageKHR_(g.dpy, h.egl);
    if (h.img) AImage_delete(h.img);
    h = {};
}

static struct {
    int64_t start = 0;
    int xrFrames = 0, newFrames = 0;
    double m2pSum = 0, m2pMax = 0, netSum = 0, macSum = 0, gameSum = 0, decSum = 0, waitSum = 0;
    int skipped = 0;
    uint64_t lastRx = 0;
} st;

static int backlogFrames = 0;

// takes the next decoded frame, if any; returns true when there is one. One per headset frame, oldest first, evens out
// frames that arrive bunched together; a backlog that persists is dropped so it doesn't add latency for good.
static bool pollNewImage(XrTime displayTime) {
    AImageReader* r = dec.reader.load();
    if (!r) return false;
    AImage* img = nullptr;
    {
        std::lock_guard<std::mutex> l(imgMu);
        while (!pending.empty() && pending.front().second != r) { AImage_delete(pending.front().first); pending.pop_front(); }  // decoder restarted
        while (pending.size() > 2) { AImage_delete(pending.front().first); pending.pop_front(); st.skipped++; imagesLost++; }
        if (pending.size() == 2) {
            if (++backlogFrames > 36) { AImage_delete(pending.front().first); pending.pop_front(); st.skipped++; imagesLost++; backlogFrames = 0; }
        } else {
            backlogFrames = 0;
        }
        if (pending.empty()) return false;
        img = pending.front().first;
        pending.pop_front();
    }
    int64_t ts = 0;
    AImage_getTimestamp(img, &ts);
    uint64_t fid = (uint64_t)(ts / 1000);
    FrameMeta m;
    {
        std::lock_guard<std::mutex> l(metaMu);
        m = meta[fid % 256];
    }
    if (m.hdr.frameId != fid) { LOGE("no metadata for frame %llu", (unsigned long long)fid); AImage_delete(img); return false; }
    AHardwareBuffer* hb = nullptr;
    AImage_getHardwareBuffer(img, &hb);
    AHardwareBuffer_Desc d;
    AHardwareBuffer_describe(hb, &d);
    const EGLint attrs[] = {EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE};
    EGLImageKHR ei = eglCreateImageKHR_(g.dpy, EGL_NO_CONTEXT, EGL_NATIVE_BUFFER_ANDROID, eglGetNativeClientBufferANDROID_(hb), attrs);
    if (ei == EGL_NO_IMAGE_KHR) { LOGE("eglCreateImageKHR failed"); AImage_delete(img); return false; }
    releaseHeld(prev);
    prev = cur;
    cur = {img, ei};
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, g.tex);
    glEGLImageTargetTexture2DOES_(GL_TEXTURE_EXTERNAL_OES, (GLeglImageOES)ei);
    AImageCropRect c;
    AImage_getCropRect(img, &c);
    float W = (float)d.width, H = (float)d.height, mid = (c.left + c.right) * 0.5f;
    float top = c.top / H, bottom = c.bottom / H;
    if (m.hdr.flags & proto::VIDEO_FLIP_Y) std::swap(top, bottom);  // rows stored bottom-up
    float l[4] = {c.left / W, top, mid / W, bottom}, rr[4] = {mid / W, top, c.right / W, bottom};
    memcpy(rect[0], l, sizeof l);
    memcpy(rect[1], rr, sizeof rr);
    curHdr = m.hdr;
    haveFrame = true;

    const Sample& s = samples[m.hdr.trackingSeq % 512];
    if (s.seq == m.hdr.trackingSeq) {
        double m2p = (double)(displayTime - s.sample) / 1e6;
        st.newFrames++;
        st.m2pSum += m2p;
        st.m2pMax = std::max(st.m2pMax, m2p);
        st.macSum += m.hdr.macTotalUs / 1000.0;
        double netMs = (double)(m.arrival - s.sample) / 1e6 - m.hdr.macTotalUs / 1000.0;
        st.netSum += netMs;
        {
            std::lock_guard<std::mutex> l(metaMu);
            fb.netSum += netMs;
            fb.netN++;
        }
        st.gameSum += m.hdr.macRenderUs / 1000.0;
        int64_t decoded = m.arrival;
        {
            std::lock_guard<std::mutex> l(metaMu);
            if (decodedId[fid % 256] == fid) decoded = decodedAt[fid % 256];
        }
        st.decSum += (double)(decoded - m.arrival) / 1e6;
        st.waitSum += (double)(nowXr() - decoded) / 1e6;
        double err = (double)(displayTime - s.target);  // >0: shown later than predicted for
        lookaheadNs = std::clamp(lookaheadNs + 0.1 * err, 0.0, 100e6);
    }
    return true;
}

static void feedbackTick() {
    static int64_t last = 0;
    int64_t t = monoNs();
    if (t - last < 100000000LL || !net.connected) return;
    last = t;
    proto::Feedback f{};
    {
        std::lock_guard<std::mutex> l(metaMu);
        f.decodeMs = fb.decN ? (float)(fb.decSum / fb.decN) : 0;
        f.networkMs = fb.netN ? (float)(fb.netSum / fb.netN) : 0;
        f.frames = (uint32_t)fb.decN;
        fb = {};
    }
    {
        std::lock_guard<std::mutex> l(imgMu);
        f.lost = imagesLost;
        imagesLost = 0;
    }
    net.send(proto::FEEDBACK, &f, sizeof f);
}

static void statsTick() {
    int64_t t = monoNs();
    if (!st.start) { st.start = t; return; }
    if (t - st.start < 1000000000LL) return;
    double secs = (double)(t - st.start) / 1e9;
    uint64_t rx = net.rxBytes.load();
    int nf = std::max(st.newFrames, 1);
    char line[512];
    snprintf(line, sizeof line,
             "quest: %d new / %d headset frames, %d skipped | motion-to-photon %.1f ms avg, %.1f max | network %.1f ms, "
             "mac %.1f ms (game %.1f) | decode %.1f ms, wait %.1f ms | lookahead %.1f ms | %.0f Mbit/s",
             st.newFrames, st.xrFrames, st.skipped, st.m2pSum / nf, st.m2pMax, st.netSum / nf, st.macSum / nf,
             st.gameSum / nf, st.decSum / nf, st.waitSum / nf, lookaheadNs / 1e6, (double)(rx - st.lastRx) * 8 / 1e6 / secs);
    LOGI("%s", line);
    net.send(proto::STATS, line, (uint32_t)strlen(line));
    st = {};
    st.start = t;
    st.lastRx = rx;
}

static void renderFrame() {
    XrFrameWaitInfo wi{XR_TYPE_FRAME_WAIT_INFO};
    XrFrameState fs{XR_TYPE_FRAME_STATE};
    if (!XR(xrWaitFrame(g.sess, &wi, &fs))) return;
    XrFrameBeginInfo bi{XR_TYPE_FRAME_BEGIN_INFO};
    if (!XR(xrBeginFrame(g.sess, &bi))) return;

    bool focused = g.state == XR_SESSION_STATE_FOCUSED;
    if (focused) {
        XrActiveActionSet as{g.aset, XR_NULL_PATH};
        XrActionsSyncInfo si{XR_TYPE_ACTIONS_SYNC_INFO};
        si.countActiveActionSets = 1;
        si.activeActionSets = &as;
        xrSyncActions(g.sess, &si);
    }
    sendTracking(fs.predictedDisplayTime, nowXr(), focused);
    pollNewImage(fs.predictedDisplayTime);
    st.xrFrames++;

    XrCompositionLayerProjectionView pv[2] = {{XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW}, {XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW}};
    XrCompositionLayerProjection layer{XR_TYPE_COMPOSITION_LAYER_PROJECTION};
    const XrCompositionLayerBaseHeader* layers[1] = {(XrCompositionLayerBaseHeader*)&layer};
    bool submit = fs.shouldRender && haveFrame;
    if (submit) {
        glUseProgram(g.prog);
        glBindVertexArray(g.vao);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_EXTERNAL_OES, g.tex);
        glUniform1f(g.uLinearize, g.srgb ? 1.f : 0.f);
        glDisable(GL_DEPTH_TEST);
        glDisable(GL_BLEND);
        for (int e = 0; e < 2; e++) {
            uint32_t idx = 0;
            XrSwapchainImageAcquireInfo ai{XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO};
            XR(xrAcquireSwapchainImage(g.sc[e], &ai, &idx));
            XrSwapchainImageWaitInfo swi{XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO};
            swi.timeout = XR_INFINITE_DURATION;
            XR(xrWaitSwapchainImage(g.sc[e], &swi));
            glBindFramebuffer(GL_FRAMEBUFFER, g.fbo[e][idx]);
            glViewport(0, 0, (GLsizei)g.eyeW, (GLsizei)g.eyeH);
            glUniform4fv(g.uRect, 1, rect[e]);
            glDrawArrays(GL_TRIANGLES, 0, 3);
            glBindFramebuffer(GL_FRAMEBUFFER, 0);
            XrSwapchainImageReleaseInfo ri{XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO};
            XR(xrReleaseSwapchainImage(g.sc[e], &ri));

            pv[e].pose = fromProto(curHdr.views[e].pose);
            const auto& f = curHdr.views[e].fov;
            pv[e].fov = {f.left, f.right, f.up, f.down};
            pv[e].subImage.swapchain = g.sc[e];
            pv[e].subImage.imageRect = {{0, 0}, {(int32_t)g.eyeW, (int32_t)g.eyeH}};
        }
        layer.space = g.space;
        layer.viewCount = 2;
        layer.views = pv;
    }
    XrFrameEndInfo ei{XR_TYPE_FRAME_END_INFO};
    ei.displayTime = fs.predictedDisplayTime;
    ei.environmentBlendMode = XR_ENVIRONMENT_BLEND_MODE_OPAQUE;
    ei.layerCount = submit ? 1 : 0;
    ei.layers = layers;
    XR(xrEndFrame(g.sess, &ei));
    statsTick();
    feedbackTick();
}

static void pollXrEvents() {
    XrEventDataBuffer ev{XR_TYPE_EVENT_DATA_BUFFER};
    while (xrPollEvent(g.inst, &ev) == XR_SUCCESS) {
        if (ev.type == XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED) {
            auto* s = (XrEventDataSessionStateChanged*)&ev;
            g.state = s->state;
            LOGI("session state %d", (int)s->state);
            if (s->state == XR_SESSION_STATE_READY) {
                XrSessionBeginInfo bi{XR_TYPE_SESSION_BEGIN_INFO};
                bi.primaryViewConfigurationType = XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO;
                if (XR(xrBeginSession(g.sess, &bi))) { g.running = true; applyRefreshRate(); }
            } else if (s->state == XR_SESSION_STATE_STOPPING) {
                XR(xrEndSession(g.sess));
                g.running = false;
            } else if (s->state == XR_SESSION_STATE_EXITING || s->state == XR_SESSION_STATE_LOSS_PENDING) {
                g.running = false;
                ANativeActivity_finish(g.app->activity);
            }
        } else if (ev.type == XR_TYPE_EVENT_DATA_INSTANCE_LOSS_PENDING) {
            ANativeActivity_finish(g.app->activity);
        }
        ev = {XR_TYPE_EVENT_DATA_BUFFER};
    }
}

static void onCmd(android_app*, int32_t) {}

void android_main(android_app* app) {
    g.app = app;
    app->onAppCmd = onCmd;
    JNIEnv* env = nullptr;
    app->activity->vm->AttachCurrentThread(&env, nullptr);

    bool ok = initEgl() && initXr();
    if (ok) {
        initGl();
        std::thread(netThread).detach();
    } else {
        LOGE("initialisation failed");
        ANativeActivity_finish(app->activity);
    }
    while (!app->destroyRequested) {
        for (;;) {
            int events = 0;
            android_poll_source* src = nullptr;
            int timeout = (ok && g.running) ? 0 : 100;
            if (ALooper_pollOnce(timeout, nullptr, &events, (void**)&src) < 0) break;
            if (src) src->process(app, src);
            if (app->destroyRequested) break;
        }
        if (!ok) continue;
        pollXrEvents();
        if (g.running) renderFrame();
    }
    // Android may reuse this process for the next launch; OpenXR can't be initialised twice in one process,
    // so end it here and let the next launch start fresh.
    LOGI("activity destroyed, exiting process");
    app->activity->vm->DetachCurrentThread();
    _exit(0);
}
