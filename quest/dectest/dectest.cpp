// Decoder latency test for the Quest: plays a recorded stream ([u32 len][Annex-B AU]...) into the hardware HEVC
// decoder at a fixed rate and reports per frame input -> decoder output -> AImageReader image latency.
// Build: see build.sh. Run: adb shell /data/local/tmp/dectest <stream> [options]
//   fps=72 frames=600 ll=1 qti=1 order=1 rate=0 surface=1 prio=0
#include <media/NdkMediaCodec.h>
#include <media/NdkImageReader.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <thread>
#include <vector>

static int64_t nowUs() { timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000000LL + t.tv_nsec / 1000; }

static std::vector<uint8_t> paramSets(const uint8_t* d, size_t n) {
    auto start = [&](size_t from) { for (size_t k = from; k + 3 <= n; k++) if (d[k] == 0 && d[k + 1] == 0 && d[k + 2] == 1) return k; return n; };
    std::vector<uint8_t> out;
    for (size_t s = start(0); s < n;) {
        size_t p = s + 3, e = start(p), end = e;
        while (end > p && d[end - 1] == 0) end--;
        int type = p < end ? (d[p] >> 1) & 0x3f : -1;
        if (type >= 32 && type <= 34) { const uint8_t sc[4] = {0, 0, 0, 1}; out.insert(out.end(), sc, sc + 4); out.insert(out.end(), d + p, d + end); }
        s = e;
    }
    return out;
}

int main(int argc, char** argv) {
    if (argc < 2) { fprintf(stderr, "usage: dectest stream [key=value...]\n"); return 1; }
    std::map<std::string, int> o = {{"fps", 72}, {"frames", 600}, {"ll", 1}, {"qti", 1}, {"order", 0}, {"rate", 0}, {"surface", 1}, {"prio", 0}, {"skip", 0}, {"pollus", 300}, {"listener", 0}};
    for (int i = 2; i < argc; i++) { std::string a = argv[i]; auto eq = a.find('='); if (eq != std::string::npos) o[a.substr(0, eq)] = atoi(a.c_str() + eq + 1); }
    int fd = open(argv[1], O_RDONLY);
    struct stat st; fstat(fd, &st);
    auto* data = (const uint8_t*)mmap(nullptr, st.st_size, PROT_READ, MAP_SHARED, fd, 0);
    std::vector<std::pair<const uint8_t*, uint32_t>> aus;
    for (size_t off = 0; off + 4 <= (size_t)st.st_size;) { uint32_t len; memcpy(&len, data + off, 4); off += 4; if (off + len > (size_t)st.st_size) break; aus.push_back({data + off, len}); off += len; }
    int N = std::min<int>((int)aus.size(), o["frames"]);
    auto csd = paramSets(aus[0].first, aus[0].second);
    int W = 3360, H = 1760;
    double avgKB = 0; for (int i = 0; i < N; i++) avgKB += aus[i].second / 1024.0; avgKB /= N;

    AImageReader* reader = nullptr;
    ANativeWindow* win = nullptr;
    if (o["surface"]) {
        AImageReader_newWithUsage(W, H, AIMAGE_FORMAT_PRIVATE, AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE, 6, &reader);
        AImageReader_getWindow(reader, &win);
    }
    AMediaCodec* c = AMediaCodec_createCodecByName("c2.qti.hevc.decoder");
    AMediaFormat* f = AMediaFormat_new();
    AMediaFormat_setString(f, AMEDIAFORMAT_KEY_MIME, "video/hevc");
    AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_WIDTH, W);
    AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_HEIGHT, H);
    AMediaFormat_setBuffer(f, "csd-0", csd.data(), csd.size());
    AMediaFormat_setInt32(f, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, 8 << 20);
    if (o["ll"]) AMediaFormat_setInt32(f, "low-latency", 1);
    if (o["qti"]) AMediaFormat_setInt32(f, "vendor.qti-ext-dec-low-latency.enable", 1);
    if (o["order"]) AMediaFormat_setInt32(f, "vendor.qti-ext-dec-picture-order.enable", 1);
    if (o["rate"]) AMediaFormat_setFloat(f, "operating-rate", (float)o["rate"]);
    if (o["prio"] >= 0) AMediaFormat_setInt32(f, "priority", o["prio"]);
    if (AMediaCodec_configure(c, f, win, nullptr, 0) != AMEDIA_OK || AMediaCodec_start(c) != AMEDIA_OK) { fprintf(stderr, "configure/start failed\n"); return 1; }

    std::vector<int64_t> tin(N, 0), tout(N, 0), timg(N, 0);
    std::atomic<bool> done{false};
    std::thread out([&] {
        while (!done) {
            AMediaCodecBufferInfo info;
            ssize_t i = AMediaCodec_dequeueOutputBuffer(c, &info, 2000);
            if (i >= 0) {
                int64_t pts = info.presentationTimeUs;
                if (pts >= 0 && pts < N) tout[pts] = nowUs();
                AMediaCodec_releaseOutputBuffer(c, (size_t)i, o["surface"] && info.size > 0);
            }
        }
    });
    // listener mode: like the app, the AImageReader callback acquires images as soon as they are ready
    struct Ctx { std::vector<int64_t>* timg; int N; } ctx{&timg, N};
    AImageReader_ImageListener lis{&ctx, [](void* c, AImageReader* r) {
        auto* x = (Ctx*)c;
        AImage* im = nullptr;
        while (AImageReader_acquireNextImage(r, &im) == AMEDIA_OK && im) {
            int64_t ts = 0; AImage_getTimestamp(im, &ts);
            int64_t pts = ts / 1000;
            if (pts >= 0 && pts < x->N) (*x->timg)[pts] = nowUs();
            AImage_delete(im);
        }
    }};
    if (reader && o["listener"]) AImageReader_setImageListener(reader, &lis);
    std::thread img([&] {
        while (!done && reader && !o["listener"]) {
            AImage* im = nullptr;
            if (AImageReader_acquireNextImage(reader, &im) == AMEDIA_OK && im) {
                int64_t ts = 0; AImage_getTimestamp(im, &ts);
                int64_t pts = ts / 1000;
                if (pts >= 0 && pts < N) timg[pts] = nowUs();
                AImage_delete(im);
                if (o["pollus"] > 1000) usleep(o["pollus"]);  // like a render loop: at most one image per interval
            } else usleep(o["pollus"]);
        }
    });
    int64_t t0 = nowUs(), period = 1000000 / o["fps"];
    int dropped = 0;
    for (int i = 0; i < N; i++) {
        int64_t due = t0 + i * period;
        while (nowUs() < due) usleep(200);
        ssize_t b = AMediaCodec_dequeueInputBuffer(c, 30000);
        if (b < 0) { dropped++; continue; }
        size_t cap; uint8_t* p = AMediaCodec_getInputBuffer(c, (size_t)b, &cap);
        memcpy(p, aus[i].first, aus[i].second);
        tin[i] = nowUs();
        AMediaCodec_queueInputBuffer(c, (size_t)b, 0, aus[i].second, i, 0);
    }
    usleep(300000);
    done = true;
    out.join(); img.join();
    std::vector<double> dOut, dImg;
    int lostOut = 0, lostImg = 0;
    for (int i = o["skip"] + 10; i < N; i++) {
        if (!tin[i]) continue;
        if (tout[i]) dOut.push_back((tout[i] - tin[i]) / 1000.0); else lostOut++;
        if (reader) { if (timg[i]) dImg.push_back((timg[i] - tin[i]) / 1000.0); else lostImg++; }
    }
    auto pct = [](std::vector<double> v, double q) { if (v.empty()) return -1.0; std::sort(v.begin(), v.end()); return v[(size_t)(q * (v.size() - 1))]; };
    printf("listener=%d pollus=%d ll=%d qti=%d order=%d rate=%d surface=%d prio=%d fps=%d | %d frames, %.0f KB avg | in->out median %.1f p95 %.1f | in->image median %.1f p95 %.1f | lost out %d, lost image %d, input full %d\n",
           o["listener"], o["pollus"], o["ll"], o["qti"], o["order"], o["rate"], o["surface"], o["prio"], o["fps"], N, avgKB, pct(dOut, .5), pct(dOut, .95), pct(dImg, .5), pct(dImg, .95), lostOut, lostImg, dropped);
    AMediaCodec_stop(c);
    AMediaCodec_delete(c);
    return 0;
}
