// MacVR stream protocol, shared by the Quest app (C++) and documented for the Mac side.
// Transport: one TCP connection, Quest = client, Mac = server (default port 9944).
// Every message: u32 type, u32 payload length, payload. Everything little-endian.
#pragma once
#include <cstdint>

namespace proto {

constexpr uint32_t VERSION = 2;
constexpr uint16_t PORT = 9944;

enum MsgType : uint32_t {
    HELLO = 1,        // Quest -> Mac: Hello
    TRACKING = 2,     // Quest -> Mac: Tracking, once per headset frame
    VIDEO = 3,        // Mac -> Quest: VideoHeader followed by an HEVC Annex-B access unit
    IDR_REQUEST = 4,  // Quest -> Mac: empty, asks for a keyframe
    STATS = 5,        // Quest -> Mac: UTF-8 text, once per second
    HAPTIC = 6,       // Mac -> Quest: Haptic
    AUDIO = 7,        // Mac -> Quest: AudioHeader followed by interleaved signed 16 bit PCM
    FEEDBACK = 8,     // Quest -> Mac: Feedback, ~10 times a second, drives the adaptive bitrate
};

struct MsgHeader { uint32_t type; uint32_t length; };

struct Hello { uint32_t version; uint32_t eyeWidth; uint32_t eyeHeight; float refreshHz; };

struct Pose { float qx, qy, qz, qw; float px, py, pz; };      // OpenXR convention, metres
struct Fov { float left, right, up, down; };                   // radians, left/down negative
struct View { Pose pose; Fov fov; };

enum ButtonBits : uint32_t { BTN_PRIMARY = 1, BTN_SECONDARY = 2, BTN_MENU = 4, BTN_THUMBSTICK = 8 };
enum ControllerFlags : uint32_t { CTRL_AIM_VALID = 1, CTRL_GRIP_VALID = 2 };

struct Controller {
    uint32_t flags;
    Pose aim;
    Pose grip;
    uint32_t buttons;  // A/X = primary, B/Y = secondary
    float trigger, squeeze, thumbX, thumbY;
};

struct Tracking {
    uint64_t seq;
    int64_t sampleTimeNs;         // Quest XrTime when sampled
    int64_t targetDisplayTimeNs;  // XrTime the poses were predicted for
    View views[2];
    Controller controllers[2];    // 0 = left, 1 = right
};

enum VideoFlags : uint32_t { VIDEO_KEYFRAME = 1, VIDEO_FLIP_Y = 2 };  // FLIP_Y: rows are stored bottom-up (OpenGL readback)

struct VideoHeader {
    uint64_t frameId;      // strictly increasing, used as decoder timestamp (microseconds)
    uint64_t trackingSeq;  // Tracking.seq the frame was rendered for
    uint32_t flags;
    uint32_t macRenderUs;  // Mac: tracking arrived -> image handed to the encoder (waiting for the game, rendering, readback)
    uint32_t macEncodeUs;  // time to encode it
    uint32_t macTotalUs;   // Mac: tracking arrived -> VIDEO sent
    View views[2];         // the exact views the frame was rendered with
    uint32_t width;        // size of the side-by-side image (both eyes)
    uint32_t height;
};

struct Feedback {
    float decodeMs;    // average decoder time (input -> output) since the last Feedback
    float networkMs;   // average Quest -> Mac -> Quest transfer time, excluding time spent on the Mac
    uint32_t frames;   // frames decoded since the last Feedback
    uint32_t lost;     // frames dropped on the Quest (backlog) since the last Feedback
};

struct AudioHeader { uint32_t sampleRate; uint32_t channels; uint32_t frames; };

struct Haptic { uint32_t hand; float durationSeconds; float frequency; float amplitude; };  // hand: 0 = left, 1 = right

static_assert(sizeof(Pose) == 28, "layout");
static_assert(sizeof(View) == 44, "layout");
static_assert(sizeof(Controller) == 80, "layout");
static_assert(sizeof(Tracking) == 272, "layout");
static_assert(sizeof(VideoHeader) == 128, "layout");

}  // namespace proto
