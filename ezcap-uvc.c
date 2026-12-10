/*
 * ezcap-uvc: capture video from an ezcap401 (32ED:0401) with libusb, bypassing
 * macOS's UVC driver. That reaches the formats macOS hides (RGB24, P010),
 * MJPEG at sizes where macOS only offers NV12, and shows what the card really
 * delivers over USB.
 *
 *   ezcap-uvc list [--plain]                          formats (no root needed)
 *   sudo ezcap-uvc capture FORMAT WxH FPS [options]   capture and measure
 *        --seconds N     how long to capture (default 5; 0 = until Ctrl-C)
 *        --dump PREFIX   save the first frames to PREFIX-NNNN-... files
 *        --dump-count N  how many frames to save (default 3)
 *        --exact         ask for FPS even if the card doesn't list it (the
 *                        probe line shows what the card agreed to)
 *   sudo ezcap-uvc serve [SOCKET] [--idle SECS] [--owner UID]
 *        frame server for an app; see serve() below
 *   ezcap-uvc serve --launchd
 *        the same, started on demand by launchd (the app's background helper)
 *
 * FORMAT is a name (NV12, YUY2, MJPG, RGB24, P010) or a format index.
 *
 * Taking the card from macOS needs root. While this runs, macOS and every app
 * lose the card, including ezcap-mac and KVM Serial's card settings. It is
 * handed back when this exits.
 *
 * Ported from tools/uvc_capture.c in elgato-hdr
 * (https://github.com/talkaboutdesign/elgato-hdr), MIT License,
 * Copyright (c) 2026 talkaboutdesign. The ezcap401 runs the same Realtek chip
 * as the Elgato 4K X with the same USB layout: VideoControl interface 0,
 * VideoStreaming interface 1, video on bulk endpoint 0x82.
 */
#include <libusb.h>
#include <errno.h>
#include <launch.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define VID 0x32ed
#define PID 0x0401
#define VC_IFACE 0
#define VS_IFACE 1
#define EP_IN 0x82
#define NUM_XFERS 16
#define PROBE_LEN 26                 /* UVC 1.0 probe/commit; the card reports bcdUVC 0x0100 */
#define MAX_XFER_BYTES (8u << 20)

#define SHM_NAME "/ezcap-uvc-frames"
#define SHM_SLOTS 3
/* Holds 3840x2160 RGB24 or P010 (24883200 bytes), rounded up to whole 16 KB
 * pages so a client can wrap the mapping as a Metal buffer. */
#define SHM_SLOT_BYTES 24887296u
#define DEFAULT_SOCKET "/tmp/ezcap-uvc.sock"

static volatile sig_atomic_t running = 1, quit_all = 0;
static void on_signal(int s) { (void)s; running = 0; quit_all = 1; }

static uint16_t le16(const uint8_t *p) { return p[0] | (p[1] << 8); }
static uint32_t le32(const uint8_t *p) { return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24); }
static void put16(uint8_t *p, uint16_t v) { p[0] = v; p[1] = v >> 8; }
static void put32(uint8_t *p, uint32_t v) { p[0] = v; p[1] = v >> 8; p[2] = v >> 16; p[3] = v >> 24; }
static uint64_t now_ns(void) {
    struct timespec ts; clock_gettime(CLOCK_UPTIME_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + ts.tv_nsec;
}

/* ---------- Formats, from the VideoStreaming descriptors ---------- */

enum { KIND_RAW, KIND_MJPEG, KIND_FRAME_BASED };
typedef struct { int idx, w, h, n; uint32_t dflt, iv[16]; } Frame;
typedef struct { int idx, kind, bpp, nframes; char name[8], fourcc[5]; Frame fr[16]; } Format;
static Format fmts[16];
static int nfmts;

static void name_format(Format *f, const uint8_t *guid) {
    /* MEDIASUBTYPE_RGB24, {e436eb7d-524f-11ce-9f53-0020af0ba770} */
    static const uint8_t rgb24[16] = { 0x7d, 0xeb, 0x36, 0xe4, 0x4f, 0x52, 0xce, 0x11,
                                       0x9f, 0x53, 0x00, 0x20, 0xaf, 0x0b, 0xa7, 0x70 };
    /* Like a Windows DIB: bytes B, G, R, and the bottom row first. */
    if (memcmp(guid, rgb24, 16) == 0) { strcpy(f->name, "RGB24"); strcpy(f->fourcc, "BGR3"); return; }
    for (int i = 0; i < 4; i++)
        if (guid[i] < 32 || guid[i] > 126) { strcpy(f->name, "?"); strcpy(f->fourcc, "????"); return; }
    memcpy(f->name, guid, 4); f->name[4] = 0;
    memcpy(f->fourcc, guid, 4); f->fourcc[4] = 0;
}

static int read_formats(libusb_device *dev) {
    struct libusb_config_descriptor *cfg;
    if (libusb_get_active_config_descriptor(dev, &cfg)) return -1;
    nfmts = 0;
    Format *cur = NULL;
    for (int k = 0; k < cfg->bNumInterfaces; k++) {
        const struct libusb_interface_descriptor *id = &cfg->interface[k].altsetting[0];
        if (id->bInterfaceClass != 0x0e || id->bInterfaceSubClass != 2) continue;
        const uint8_t *p = id->extra;
        int len = id->extra_length;
        while (len >= 3) {
            int bl = p[0];
            if (bl < 3 || bl > len) break;
            int st = p[2];
            if (p[1] == 0x24 && (st == 0x04 || st == 0x10) && bl >= 23 && nfmts < 16) {
                cur = &fmts[nfmts++];
                memset(cur, 0, sizeof *cur);
                cur->idx = p[3];
                cur->kind = st == 0x04 ? KIND_RAW : KIND_FRAME_BASED;
                cur->bpp = p[21];
                name_format(cur, p + 5);
            } else if (p[1] == 0x24 && st == 0x06 && bl >= 11 && nfmts < 16) {
                cur = &fmts[nfmts++];
                memset(cur, 0, sizeof *cur);
                cur->idx = p[3];
                cur->kind = KIND_MJPEG;
                strcpy(cur->name, "MJPG"); strcpy(cur->fourcc, "MJPG");
            } else if (p[1] == 0x24 && (st == 0x05 || st == 0x07 || st == 0x11) && cur && bl >= 26
                       && cur->nframes < 16) {
                Frame *f = &cur->fr[cur->nframes++];
                int fb = st == 0x11;     /* frame-based frames keep the interval fields 4 bytes earlier */
                f->idx = p[3];
                f->w = le16(p + 5);
                f->h = le16(p + 7);
                f->dflt = le32(p + (fb ? 17 : 21));
                int n = p[fb ? 21 : 25];
                f->n = 0;
                for (int i = 0; i < n && f->n < 16 && 26 + 4 * i + 4 <= bl; i++) f->iv[f->n++] = le32(p + 26 + 4 * i);
            }
            p += bl;
            len -= bl;
        }
    }
    libusb_free_config_descriptor(cfg);
    return nfmts ? 0 : -1;
}

static libusb_device *find_card(libusb_context *ctx, libusb_device ***list) {
    ssize_t n = libusb_get_device_list(ctx, list);
    for (ssize_t i = 0; i < n; i++) {
        struct libusb_device_descriptor d;
        if (libusb_get_device_descriptor((*list)[i], &d) == 0 && d.idVendor == VID && d.idProduct == PID)
            return (*list)[i];
    }
    return NULL;
}

static const char *speed_name(int s) {
    switch (s) {
    case LIBUSB_SPEED_HIGH: return "USB 2 (480 Mb/s)";
    case LIBUSB_SPEED_SUPER: return "5 Gb/s";
    case LIBUSB_SPEED_SUPER_PLUS: return "10 Gb/s";
    default: return "unknown speed";
    }
}

/* `plain`: one line per frame size, for programs:
 *   <format index> <name> <frame index> <width> <height> <fps> [<fps> ...] */
static int cmd_list(int plain) {
    libusb_context *ctx;
    if (libusb_init(&ctx)) { fprintf(stderr, "libusb_init failed\n"); return 1; }
    libusb_device **list;
    libusb_device *dev = find_card(ctx, &list);
    int rc = 1;
    if (!dev) fprintf(stderr, "ezcap401 (32ED:0401) not found\n");
    else if (read_formats(dev)) fprintf(stderr, "Couldn't read the card's video formats\n");
    else if (plain) {
        for (int i = 0; i < nfmts; i++)
            for (int j = 0; j < fmts[i].nframes; j++) {
                Frame *f = &fmts[i].fr[j];
                printf("%d %s %d %d %d", fmts[i].idx, fmts[i].name, f->idx, f->w, f->h);
                for (int k = 0; k < f->n; k++) printf(" %.3f", 1e7 / f->iv[k]);
                printf("\n");
            }
        rc = 0;
    } else {
        printf("ezcap401 at %s\n", speed_name(libusb_get_device_speed(dev)));
        for (int i = 0; i < nfmts; i++) {
            Format *f = &fmts[i];
            printf("Format %d  %s%s\n", f->idx, f->name,
                   f->kind == KIND_MJPEG ? " (compressed)" : "");
            for (int j = 0; j < f->nframes; j++) {
                printf("  %4dx%-4d fps:", f->fr[j].w, f->fr[j].h);
                for (int k = 0; k < f->fr[j].n; k++) printf(" %g", round(1e9 / f->fr[j].iv[k]) / 100);
                printf("\n");
            }
        }
        rc = 0;
    }
    libusb_free_device_list(list, 1);
    libusb_exit(ctx);
    return rc;
}

/* ---------- Streaming state ---------- */

static Format *F;
static Frame *FR;
static uint8_t *frame_buf;
static uint32_t frame_cap;           /* bytes frame_buf can hold */
static uint32_t frame_size;          /* exact size for uncompressed formats, 0 for MJPEG */
static uint32_t frame_fill, max_payload;
static int cur_fid = -1, frame_err, single_payload;
static uint32_t seq, frames_ok, frames_bad;
static uint64_t bytes_ok;
static volatile uint64_t video_bytes_seen;

/* USB timing: first payload byte to end of frame (how long the card takes to send one frame). */
static uint64_t t_first, t_prev_eof;
static double xfer_sum, xfer_max, gap_sum;
static uint32_t xfer_n, rep_ok, rep_bad;
static uint64_t rep_bytes;

/* Ask for the requested frame rate even if the card doesn't list it (--exact). */
static int exact_rate;

/* The card's Realtek extension unit (vendor commands), found in the descriptors. */
static int xu_unit = -1;

/* Outputs */
static int out_fd = -1, use_shm;
static uint8_t *shm_base;
static const char *dump_prefix;
static int dump_left;

static uint8_t *shm_slot(uint32_t n) { return shm_base + (size_t)(n % SHM_SLOTS) * SHM_SLOT_BYTES; }

static int write_all(int fd, const void *p, size_t n) {
    const uint8_t *b = p;
    while (n) {
        ssize_t w = write(fd, b, n);
        if (w < 0) { if (errno == EINTR) continue; return -1; }
        b += w; n -= (size_t)w;
    }
    return 0;
}

static int frame_valid(void) {
    if (frame_err) return 0;
    if (F->kind != KIND_MJPEG) return frame_fill == frame_size;
    /* A whole JPEG: starts with SOI and has EOI near the end (the card may pad). */
    if (frame_fill < 4 || frame_buf[0] != 0xff || frame_buf[1] != 0xd8) return 0;
    uint32_t lim = frame_fill > 4096 ? frame_fill - 4096 : 0;
    for (uint32_t i = frame_fill; i >= lim + 2; i--)
        if (frame_buf[i - 2] == 0xff && frame_buf[i - 1] == 0xd9) return 1;
    return 0;
}

static void dump_frame(void) {
    char name[1024];
    if (F->kind == KIND_MJPEG)
        snprintf(name, sizeof name, "%s-%04u.jpg", dump_prefix, seq);
    else
        snprintf(name, sizeof name, "%s-%04u-%dx%d.%s.raw", dump_prefix, seq, FR->w, FR->h, F->name);
    int fd = open(name, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0 || write_all(fd, frame_buf, frame_fill)) perror(name);
    else fprintf(stderr, "saved %s\n", name);
    if (fd >= 0) close(fd);
}

static void emit_frame(void) {
    uint64_t t = now_ns();
    if (!frame_valid()) { frames_bad++; rep_bad++; return; }
    frames_ok++; rep_ok++;
    bytes_ok += frame_fill; rep_bytes += frame_fill;
    if (t_first) {
        double d = (t - t_first) / 1e6;
        xfer_sum += d;
        if (d > xfer_max) xfer_max = d;
        if (t_prev_eof && t_first > t_prev_eof) gap_sum += (t_first - t_prev_eof) / 1e6;
        xfer_n++;
    }
    t_prev_eof = t;
    if (dump_prefix && dump_left > 0) { dump_frame(); dump_left--; }
    if (out_fd >= 0) {
        /* 32-byte header: "UVCF" (payload follows) or "UVCS" (payload in shared-memory slot seq % 3),
         * u32 width, u32 height, char fourcc[4], u32 size, u64 time (ns, CLOCK_UPTIME_RAW), u32 seq. */
        uint8_t hdr[32] = { 0 };
        memcpy(hdr, use_shm ? "UVCS" : "UVCF", 4);
        put32(hdr + 4, FR->w); put32(hdr + 8, FR->h);
        memcpy(hdr + 12, F->fourcc, 4);
        put32(hdr + 16, frame_fill);
        memcpy(hdr + 20, &t, 8);
        put32(hdr + 28, seq);
        if (write_all(out_fd, hdr, 32) || (!use_shm && write_all(out_fd, frame_buf, frame_fill))) {
            fprintf(stderr, "client closed\n");
            running = 0;
        }
        if (use_shm) frame_buf = shm_slot(seq + 1);   /* the client reads slot seq % 3 */
    }
    seq++;
}

static void reset_frame(void) { frame_fill = 0; frame_err = 0; t_first = 0; }
static void end_frame(void) { if (frame_fill) emit_frame(); reset_frame(); }

/* One bulk transfer holds one or more payloads, each a UVC header plus data.
 * Uncompressed: every payload is max_payload long except a frame's last, which
 * is cut to what the frame still needs (a short packet, so it ends the
 * transfer). MJPEG frames have no fixed size, so each transfer holds exactly
 * one payload, as Linux's uvcvideo reads bulk cameras. */
static void parse_transfer(const uint8_t *buf, int len) {
    int off = 0;
    while (off < len) {
        int hl = buf[off];
        if (hl < 2 || hl > 12 || off + hl > len) {
            fprintf(stderr, "bad payload header (length %d at %d of %d)\n", hl, off, len);
            frames_bad++; rep_bad++;
            reset_frame(); cur_fid = -1;
            return;
        }
        uint8_t flags = buf[off + 1];
        int fid = flags & 1, eof = (flags >> 1) & 1, err = (flags >> 6) & 1;
        if (cur_fid < 0) cur_fid = fid;
        else if (fid != cur_fid) { end_frame(); cur_fid = fid; }   /* new frame without EOF */

        int avail = len - off - hl;
        int want = single_payload ? avail : (int)max_payload - hl;
        if (want > avail) want = avail;
        if (F->kind != KIND_MJPEG) {
            uint32_t remain = frame_size > frame_fill ? frame_size - frame_fill : 0;
            if ((uint32_t)want > remain) want = (int)remain;
        }
        if (err) frame_err = 1;
        if (want > 0) {
            if (!frame_fill) t_first = now_ns();
            uint32_t take = (uint32_t)want;
            if (take > frame_cap - frame_fill) { take = frame_cap - frame_fill; frame_err = 1; }
            memcpy(frame_buf + frame_fill, buf + off + hl, take);
            frame_fill += take;
        }
        off += hl + want;
        if (eof || (F->kind != KIND_MJPEG && frame_fill >= frame_size)) { end_frame(); cur_fid = -1; }
        if (single_payload || hl + want < (int)max_payload) break;
    }
}

static void LIBUSB_CALL transfer_done(struct libusb_transfer *t) {
    if (t->status == LIBUSB_TRANSFER_COMPLETED) {
        if (t->actual_length > 0) {
            video_bytes_seen += (uint64_t)t->actual_length;
            parse_transfer(t->buffer, t->actual_length);
        }
    } else if (t->status != LIBUSB_TRANSFER_CANCELLED) {
        fprintf(stderr, "transfer status %d\n", t->status);
    }
    if (running && t->status != LIBUSB_TRANSFER_CANCELLED && libusb_submit_transfer(t)) {
        fprintf(stderr, "resubmit failed\n");
        running = 0;
    }
}

static int vs_ctrl(libusb_device_handle *h, int set, int selector, uint8_t *buf) {
    /* SET_CUR 0x01 / GET_CUR 0x81 on the VideoStreaming interface; selector 1 = probe, 2 = commit */
    return libusb_control_transfer(h, set ? 0x21 : 0xA1, set ? 0x01 : 0x81, selector << 8, VS_IFACE,
                                   buf, PROBE_LEN, 1000);
}

static void print_probe(const char *tag, const uint8_t *b) {
    uint32_t iv = le32(b + 4);
    fprintf(stderr, "%s: format %d frame %d, %.2f fps, max frame %u bytes, max payload %u bytes\n",
            tag, b[2], b[3], iv ? 1e7 / iv : 0, le32(b + 18), le32(b + 22));
}

static void report(double secs) {
    fprintf(stderr, " %6.1f fps  %5.0f MB/s  bad %u", rep_ok / secs, rep_bytes / secs / 1e6, rep_bad);
    if (xfer_n)
        fprintf(stderr, "  | USB: a frame takes %.2f ms (max %.2f), idle %.2f ms between frames",
                xfer_sum / xfer_n, xfer_max, gap_sum / xfer_n);
    fprintf(stderr, "\n");
    rep_ok = rep_bad = 0; rep_bytes = 0;
    xfer_sum = xfer_max = gap_sum = 0; xfer_n = 0;
}

/* ---------- Vendor commands while capturing ----------
 * While this process owns the card, macOS can't reach it, so the client sends
 * its vendor ("AT") packets here instead: "AT <hex packet>\n". The reply is a
 * 32-byte header "UVCX", i32 result at offset 4 (reply length, or negative on
 * error) and u32 size at offset 16, followed by `size` reply bytes. Commands
 * run between video transfers, so streaming carries on. */
static const uint8_t xu_guid[16] = { 0xc7, 0x73, 0x10, 0x96, 0xf7, 0x49, 0xf2, 0x44,
                                     0xab, 0x42, 0xe9, 0x40, 0x40, 0x59, 0x40, 0xc2 };

static int find_xu_unit(libusb_device *dev) {
    struct libusb_config_descriptor *cfg;
    int unit = -1;
    if (libusb_get_active_config_descriptor(dev, &cfg)) return -1;
    for (int k = 0; k < cfg->bNumInterfaces && unit < 0; k++) {
        const struct libusb_interface_descriptor *id = &cfg->interface[k].altsetting[0];
        if (id->bInterfaceClass != 0x0e || id->bInterfaceSubClass != 1) continue;
        const uint8_t *p = id->extra;
        int len = id->extra_length;
        while (len >= 3) {
            int bl = p[0];
            if (bl < 3 || bl > len) break;
            if (p[1] == 0x24 && p[2] == 0x06 && bl >= 20 && memcmp(p + 4, xu_guid, 16) == 0) { unit = p[3]; break; }
            p += bl;
            len -= bl;
        }
    }
    libusb_free_config_descriptor(cfg);
    return unit;
}

static int xu(libusb_device_handle *h, int set, int selector, uint8_t *buf, int len) {
    /* SET_CUR / GET_CUR on the extension unit; selector 1 = data, 2 = length */
    return libusb_control_transfer(h, set ? 0x21 : 0xA1, set ? 0x01 : 0x81, selector << 8,
                                   (xu_unit << 8) | VC_IFACE, buf, len, 1000);
}

/* Send one AT packet and read the reply, as ezcap-mac does over IOKit. Video
 * keeps flowing: libusb services the bulk transfers while these wait. */
static int at_transact(libusb_device_handle *h, libusb_context *ctx, const uint8_t *pkt, int n,
                       uint8_t *reply, int cap) {
    uint8_t lb[2] = { 0, 0 }, junk[1024];
    if (xu_unit < 0) return -3;
    if (xu(h, 0, 2, lb, 2) == 2) {   /* drop a reply left over from an interrupted command */
        int stale = lb[0] | lb[1] << 8;
        if (stale > 0 && stale <= (int)sizeof junk) xu(h, 0, 1, junk, stale);
    }
    put16(lb, (uint16_t)n);
    if (xu(h, 1, 2, lb, 2) < 0 || xu(h, 1, 1, (uint8_t *)pkt, n) < 0) return -1;
    int want = 0;
    uint64_t t0 = now_ns();
    while (!want && now_ns() - t0 < 1000000000ull) {
        struct timeval tv = { 0, 10000 };
        libusb_handle_events_timeout_completed(ctx, &tv, NULL);
        lb[0] = lb[1] = 0;
        if (xu(h, 0, 2, lb, 2) < 0) return -1;
        want = lb[0] | lb[1] << 8;
    }
    if (!want) return -2;
    if (want > cap) want = cap;
    return xu(h, 0, 1, reply, want);
}

static int hexval(int c) {
    return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
}

static void client_line(libusb_device_handle *h, libusb_context *ctx, const char *line) {
    if (strcmp(line, "STOP") == 0) { running = 0; return; }
    if (strncmp(line, "AT ", 3) != 0) { fprintf(stderr, "unknown client command: %.40s\n", line); return; }
    uint8_t pkt[600], reply[1024];
    int n = 0;
    for (const char *c = line + 3; *c && n < (int)sizeof pkt; ) {
        if (*c == ' ') { c++; continue; }
        int hi = hexval(c[0]), lo = c[1] ? hexval(c[1]) : -1;
        if (hi < 0 || lo < 0) { n = 0; break; }
        pkt[n++] = (uint8_t)(hi << 4 | lo);
        c += 2;
    }
    int r = n > 0 ? at_transact(h, ctx, pkt, n, reply, sizeof reply) : -4;
    uint8_t hdr[32] = { 0 };
    memcpy(hdr, "UVCX", 4);
    put32(hdr + 4, (uint32_t)r);
    put32(hdr + 16, r > 0 ? (uint32_t)r : 0);
    if (write_all(out_fd, hdr, 32) || (r > 0 && write_all(out_fd, reply, (size_t)r))) running = 0;
}

/* Read whatever the client sent; stop when it hangs up. */
static void client_input(libusb_device_handle *h, libusb_context *ctx) {
    static char buf[2048];
    static int fill;
    struct pollfd pfd = { out_fd, POLLIN, 0 };
    while (running && poll(&pfd, 1, 0) > 0) {
        ssize_t n = read(out_fd, buf + fill, sizeof buf - 1 - fill);
        if (n <= 0) { fprintf(stderr, "client left\n"); running = 0; fill = 0; return; }
        fill += (int)n;
        char *nl;
        while ((nl = memchr(buf, '\n', (size_t)fill))) {
            *nl = 0;
            client_line(h, ctx, buf);
            int used = (int)(nl - buf) + 1;
            memmove(buf, nl + 1, (size_t)(fill - used));
            fill -= used;
        }
        if (fill >= (int)sizeof buf - 1) fill = 0;   /* an overlong line: drop it */
    }
}

/* Capture one format until running is cleared or `seconds` have passed (0 = no limit). */
static int run_session(int fmt_idx, int frm_idx, double fps, double seconds, double report_every) {
    libusb_context *ctx;
    if (libusb_init(&ctx)) { fprintf(stderr, "libusb_init failed\n"); return 1; }
    libusb_device_handle *h = libusb_open_device_with_vid_pid(ctx, VID, PID);
    if (!h) { fprintf(stderr, "ezcap401 not found, or it couldn't be opened\n"); libusb_exit(ctx); return 1; }
    libusb_device *dev = libusb_get_device(h);
    F = NULL; FR = NULL;
    if (read_formats(dev) == 0)
        for (int i = 0; i < nfmts; i++)
            if (fmts[i].idx == fmt_idx)
                for (int j = 0; j < fmts[i].nframes; j++)
                    if (fmts[i].fr[j].idx == frm_idx) { F = &fmts[i]; FR = &fmts[i].fr[j]; }
    if (!F) { fprintf(stderr, "format %d frame %d isn't in the card's descriptors\n", fmt_idx, frm_idx); libusb_close(h); libusb_exit(ctx); return 1; }
    xu_unit = find_xu_unit(dev);

    uint32_t interval = (uint32_t)(1e7 / fps + 0.5);
    if (FR->n && !exact_rate) {    /* the card only accepts intervals from its own list */
        uint32_t best = FR->iv[0];
        for (int i = 1; i < FR->n; i++)
            if (fabs((double)FR->iv[i] - interval) < fabs((double)best - interval)) best = FR->iv[i];
        interval = best;
    }
    fprintf(stderr, "%s %dx%d at %.2f fps (format %d, frame %d)\n", F->name, FR->w, FR->h, 1e7 / interval, F->idx, FR->idx);

    int r, rc = 1, claimed = 0;
    for (int iface = VC_IFACE; iface <= VS_IFACE; iface++) {
        if (libusb_kernel_driver_active(h, iface) == 1) {
            r = libusb_detach_kernel_driver(h, iface);
            if (r && iface == VS_IFACE) {
                fprintf(stderr, "Couldn't take the card from macOS (%s). Run with sudo.\n", libusb_error_name(r));
                goto out_close;
            }
        }
    }
    libusb_claim_interface(h, VC_IFACE);
    r = libusb_claim_interface(h, VS_IFACE);
    if (r) { fprintf(stderr, "claim VideoStreaming interface: %s\n", libusb_error_name(r)); goto out_release; }
    claimed = 1;

    struct libusb_transfer *xf[NUM_XFERS] = { 0 };
    int started = 0, attempt;
    uint8_t pb[PROBE_LEN];
    for (attempt = 1; attempt <= 4 && running; attempt++) {
        if (attempt > 1) {
            fprintf(stderr, "no video yet; resetting the endpoint and trying again (%d)\n", attempt);
            usleep(300000 * attempt);
        }
        libusb_clear_halt(h, EP_IN);
        libusb_set_interface_alt_setting(h, VS_IFACE, 0);
        memset(pb, 0, sizeof pb);
        put16(pb, 0x0001);              /* bmHint: keep dwFrameInterval */
        pb[2] = (uint8_t)fmt_idx; pb[3] = (uint8_t)frm_idx;
        put32(pb + 4, interval);
        if (vs_ctrl(h, 1, 1, pb) < 0) { fprintf(stderr, "probe SET failed\n"); continue; }
        memset(pb, 0, sizeof pb);
        if (vs_ctrl(h, 0, 1, pb) < 0) { fprintf(stderr, "probe GET failed\n"); continue; }
        if (pb[2] != fmt_idx || pb[3] != frm_idx) {
            fprintf(stderr, "the card rejected format %d frame %d (it offered %d/%d)\n", fmt_idx, frm_idx, pb[2], pb[3]);
            goto out_release;
        }
        print_probe("probe", pb);
        if (vs_ctrl(h, 1, 2, pb) < 0) { fprintf(stderr, "commit failed\n"); continue; }
        memset(pb, 0, sizeof pb);
        if (vs_ctrl(h, 0, 2, pb) > 0) print_probe("commit", pb);
        uint32_t max_frame = le32(pb + 18);
        max_payload = le32(pb + 22);
        if (max_payload == 0) { fprintf(stderr, "the card reported no payload size\n"); continue; }

        if (F->kind == KIND_MJPEG) {
            frame_size = 0;
            frame_cap = max_frame ? max_frame : (uint32_t)FR->w * FR->h * 2;
            single_payload = 1;
        } else {
            frame_size = (uint32_t)((uint64_t)FR->w * FR->h * F->bpp / 8);
            if (max_frame && max_frame != frame_size)
                fprintf(stderr, "note: the card says %u bytes per frame; %dx%d at %d bits is %u\n",
                        max_frame, FR->w, FR->h, F->bpp, frame_size);
            frame_cap = frame_size;
            single_payload = 0;
        }
        static uint8_t *own;
        if (use_shm && shm_base && frame_cap <= SHM_SLOT_BYTES) frame_buf = shm_slot(0);
        else {
            use_shm = 0;
            own = realloc(own, frame_cap);
            if (!own) { fprintf(stderr, "out of memory\n"); goto out_release; }
            frame_buf = own;
        }
        reset_frame(); cur_fid = -1;
        seq = frames_ok = frames_bad = 0; bytes_ok = 0; video_bytes_seen = 0;
        t_prev_eof = 0; rep_ok = rep_bad = 0; rep_bytes = 0; xfer_sum = xfer_max = gap_sum = 0; xfer_n = 0;

        uint32_t per = single_payload ? 1 : MAX_XFER_BYTES / max_payload;
        if (per < 1) per = 1;
        if (per > 64) per = 64;
        int xfer_len = (int)(max_payload * per);
        for (int i = 0; i < NUM_XFERS; i++) {
            if (!xf[i]) xf[i] = libusb_alloc_transfer(0);
            uint8_t *b = realloc(xf[i]->buffer, xfer_len);
            if (!b) { fprintf(stderr, "out of memory\n"); goto out_free; }
            libusb_fill_bulk_transfer(xf[i], h, EP_IN, b, xfer_len, transfer_done, NULL, 0);
            if ((r = libusb_submit_transfer(xf[i]))) fprintf(stderr, "submit %d: %s\n", i, libusb_error_name(r));
        }
        uint64_t t0 = now_ns();
        while (running && video_bytes_seen == 0 && now_ns() - t0 < 1500000000ull) {
            struct timeval tv = { 0, 50000 };
            libusb_handle_events_timeout_completed(ctx, &tv, NULL);
        }
        if (video_bytes_seen) {
            started = 1;
            fprintf(stderr, "streaming: %d transfers of %d bytes in flight\n", NUM_XFERS, xfer_len);
            break;
        }
        for (int i = 0; i < NUM_XFERS; i++) libusb_cancel_transfer(xf[i]);
        for (int k = 0; k < 10; k++) { struct timeval tv = { 0, 50000 }; libusb_handle_events_timeout_completed(ctx, &tv, NULL); }
    }
    if (!started) {
        fprintf(stderr, "The card never started sending video. Is the HDMI source on and the signal stable?\n");
        goto out_free;
    }

    uint64_t t_start = now_ns(), t_rep = t_start;
    while (running) {
        struct timeval tv = { 0, 10000 };   /* short, so client commands get answered quickly */
        libusb_handle_events_timeout_completed(ctx, &tv, NULL);
        uint64_t t = now_ns();
        if (out_fd >= 0) client_input(h, ctx);
        if (report_every > 0 && t - t_rep >= (uint64_t)(report_every * 1e9)) {
            fprintf(stderr, "[%6.1fs]", (t - t_start) / 1e9);
            report((t - t_rep) / 1e9);
            t_rep = t;
        }
        if (seconds > 0 && t - t_start >= (uint64_t)(seconds * 1e9)) break;
    }
    double dt = (now_ns() - t_start) / 1e9;
    for (int i = 0; i < NUM_XFERS; i++) libusb_cancel_transfer(xf[i]);
    for (int k = 0; k < 20; k++) { struct timeval tv = { 0, 50000 }; libusb_handle_events_timeout_completed(ctx, &tv, NULL); }
    fprintf(stderr, "Done: %u good frames in %.1f s = %.1f fps, %.0f MB/s; %u bad\n",
            frames_ok, dt, dt > 0 ? frames_ok / dt : 0, dt > 0 ? bytes_ok / dt / 1e6 : 0, frames_bad);
    rc = 0;

out_free:
    for (int i = 0; i < NUM_XFERS; i++)
        if (xf[i]) { free(xf[i]->buffer); xf[i]->buffer = NULL; libusb_free_transfer(xf[i]); }
    /* A bulk UVC camera is told to stop streaming by clearing the halt on its endpoint. */
    libusb_clear_halt(h, EP_IN);
    libusb_set_interface_alt_setting(h, VS_IFACE, 0);
out_release:
    if (claimed) libusb_release_interface(h, VS_IFACE);
    libusb_release_interface(h, VC_IFACE);
    libusb_attach_kernel_driver(h, VS_IFACE);
    libusb_attach_kernel_driver(h, VC_IFACE);
out_close:
    libusb_close(h);
    libusb_exit(ctx);
    return rc;
}

/* ---------- Frame server ----------
 * One client at a time on a Unix socket. The client sends
 *   "START <format index> <frame index> <fps> [SHM] [EXACT]\n"
 * and gets a 32-byte header per frame (see emit_frame), followed by the frame
 * unless SHM was asked for: then frames are in the shared memory SHM_NAME,
 * (EXACT asks for <fps> even if the card doesn't list it, as --exact does)
 * SHM_SLOTS slots of SHM_SLOT_BYTES, frame `seq` in slot seq % SHM_SLOTS.
 * While capturing, the client can also send vendor commands (client_line).
 * Disconnecting stops capture and hands the card back to macOS; the server
 * exits after `idle` seconds without a client.
 *
 * Only root and the user at the console may connect, and the shared memory
 * belongs to the connected user with mode 0600, so other users can't see the
 * frames. Started by hand, the socket is also that user's, mode 0600; started
 * by launchd, launchd makes the socket and this checks each client. */
static uid_t shm_owner = (uid_t)-1;

static int shm_setup(uid_t owner) {
    size_t total = (size_t)SHM_SLOTS * SHM_SLOT_BYTES;
    if (shm_base) { munmap(shm_base, total); shm_base = NULL; }
    shm_unlink(SHM_NAME);       /* macOS can't resize or re-own an existing object; start fresh */
    int fd = shm_open(SHM_NAME, O_CREAT | O_RDWR, 0600);
    if (fd < 0) { perror("shm_open"); return -1; }
    if (fchown(fd, owner, (gid_t)-1) || fchmod(fd, 0600)) {
        perror("shared memory owner");
        close(fd); shm_unlink(SHM_NAME);
        return -1;
    }
    if (ftruncate(fd, (off_t)total)) { perror("ftruncate"); close(fd); shm_unlink(SHM_NAME); return -1; }
    shm_base = mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (shm_base == MAP_FAILED) { perror("mmap"); shm_base = NULL; shm_unlink(SHM_NAME); return -1; }
    shm_owner = owner;
    return 0;
}

/* The user logged in at the screen. */
static uid_t console_user(void) {
    struct stat st;
    return stat("/dev/console", &st) == 0 ? st.st_uid : (uid_t)-1;
}

static int serve(const char *path, int idle, uid_t owner, int from_launchd) {
    int s = -1;
    if (from_launchd) {
        int *fds = NULL;
        size_t count = 0;
        int r = launch_activate_socket("Listeners", &fds, &count);
        if (r || count < 1) { fprintf(stderr, "launchd gave no socket (%d)\n", r); return 1; }
        s = fds[0];
        for (size_t i = 1; i < count; i++) close(fds[i]);
        free(fds);
        fprintf(stderr, "serving launchd's socket (pid %d)\n", getpid());
    } else {
        unlink(path);
        s = socket(AF_UNIX, SOCK_STREAM, 0);
        if (s < 0) { perror("socket"); return 1; }
        struct sockaddr_un sa = { 0 };
        sa.sun_family = AF_UNIX;
        strncpy(sa.sun_path, path, sizeof sa.sun_path - 1);
        if (bind(s, (struct sockaddr *)&sa, sizeof sa)) { perror("bind"); return 1; }
        if (chown(path, owner, (gid_t)-1) || chmod(path, 0600)) { perror("socket owner"); unlink(path); return 1; }
        listen(s, 1);
        fprintf(stderr, "serving on %s for uid %d (pid %d)\n", path, (int)owner, getpid());
    }
    while (!quit_all) {
        struct pollfd pfd = { s, POLLIN, 0 };
        int pr = poll(&pfd, 1, idle * 1000);
        if (pr == 0) { fprintf(stderr, "no client for %d s, exiting\n", idle); break; }
        if (pr < 0) { if (errno == EINTR) continue; break; }
        int c = accept(s, NULL, NULL);
        if (c < 0) continue;
        uid_t uid;
        gid_t gid;
        if (getpeereid(c, &uid, &gid) || (uid != 0 && uid != (from_launchd ? console_user() : owner))) {
            fprintf(stderr, "refused a client (uid %d): only root and the console user may capture\n", (int)uid);
            close(c);
            continue;
        }
        char line[128] = { 0 };
        int n = 0;
        while (n < (int)sizeof line - 1) {
            ssize_t r = read(c, line + n, 1);
            if (r <= 0 || line[n] == '\n') break;
            n++;
        }
        if (n == 0) { close(c); continue; }    /* a client checking that the server is up */
        int fmt, frm;
        double fps;
        char flag[16] = { 0 };
        if (sscanf(line, "START %d %d %lf %15s", &fmt, &frm, &fps, flag) < 3) {
            fprintf(stderr, "bad request: %s\n", line);
            close(c);
            continue;
        }
        use_shm = strstr(line, " SHM") != NULL;
        exact_rate = strstr(line, " EXACT") != NULL;
        if (use_shm && (shm_base == NULL || shm_owner != uid) && shm_setup(uid)) {
            fprintf(stderr, "no shared memory; frames go over the socket\n");
            use_shm = 0;
        }
        int sz = 8 << 20;
        setsockopt(c, SOL_SOCKET, SO_SNDBUF, &sz, sizeof sz);
        out_fd = c;
        running = 1;
        run_session(fmt, frm, fps, 0, 10);
        close(c);
        out_fd = -1;
    }
    close(s);
    if (!from_launchd) unlink(path);
    if (shm_base) shm_unlink(SHM_NAME);
    return 0;
}

/* ---------- Command line ---------- */

static void usage(const char *a) {
    fprintf(stderr,
            "usage:\n"
            "  %s list\n"
            "  sudo %s capture FORMAT WxH FPS [--seconds N] [--dump PREFIX] [--dump-count N] [--exact]\n"
            "  sudo %s serve [SOCKET] [--idle SECS] [--owner UID]\n"
            "  %s serve --launchd [--idle SECS]   (started by launchd)\n"
            "FORMAT: NV12, YUY2, MJPG, RGB24, P010 or a format index (see list).\n",
            a, a, a, a);
}

static int resolve(const char *fname, const char *size, int *fmt_idx, int *frm_idx) {
    int w = 0, h = 0;
    if (sscanf(size, "%dx%d", &w, &h) != 2) { fprintf(stderr, "size should look like 2560x1440\n"); return -1; }
    libusb_context *ctx;
    if (libusb_init(&ctx)) return -1;
    libusb_device **list;
    libusb_device *dev = find_card(ctx, &list);
    int rc = -1;
    if (!dev) fprintf(stderr, "ezcap401 (32ED:0401) not found\n");
    else if (read_formats(dev)) fprintf(stderr, "Couldn't read the card's video formats\n");
    else {
        char *end;
        long idx = strtol(fname, &end, 10);
        for (int i = 0; i < nfmts && rc; i++) {
            if (*end ? strcasecmp(fname, fmts[i].name) != 0 : fmts[i].idx != idx) continue;
            for (int j = 0; j < fmts[i].nframes; j++)
                if (fmts[i].fr[j].w == w && fmts[i].fr[j].h == h) {
                    *fmt_idx = fmts[i].idx; *frm_idx = fmts[i].fr[j].idx; rc = 0;
                }
            if (rc) fprintf(stderr, "%s doesn't offer %dx%d; see '%s list'\n", fmts[i].name, w, h, "ezcap-uvc");
        }
        if (rc && !*end) fprintf(stderr, "No format %ld\n", idx);
        else if (rc) {
            int known = 0;
            for (int i = 0; i < nfmts; i++) known |= strcasecmp(fname, fmts[i].name) == 0;
            if (!known) fprintf(stderr, "The card has no %s format; see 'ezcap-uvc list'\n", fname);
        }
    }
    libusb_free_device_list(list, 1);
    libusb_exit(ctx);
    return rc;
}

int main(int argc, char **argv) {
    if (argc < 2) { usage(argv[0]); return 2; }
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    signal(SIGPIPE, SIG_IGN);
    setvbuf(stderr, NULL, _IOLBF, 0);

    if (strcmp(argv[1], "list") == 0) return cmd_list(argc > 2 && strcmp(argv[2], "--plain") == 0);

    if (strcmp(argv[1], "capture") == 0) {
        if (argc < 5) { usage(argv[0]); return 2; }
        double fps = atof(argv[4]), seconds = 5;
        int dump_count = 3;
        for (int i = 5; i < argc; i++) {
            if (!strcmp(argv[i], "--seconds") && i + 1 < argc) seconds = atof(argv[++i]);
            else if (!strcmp(argv[i], "--dump") && i + 1 < argc) dump_prefix = argv[++i];
            else if (!strcmp(argv[i], "--dump-count") && i + 1 < argc) dump_count = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--exact")) exact_rate = 1;
            else { fprintf(stderr, "unknown option %s\n", argv[i]); return 2; }
        }
        if (fps <= 0) { fprintf(stderr, "FPS should be a number such as 60 or 59.94\n"); return 2; }
        int fmt, frm;
        if (resolve(argv[2], argv[3], &fmt, &frm)) return 1;
        if (geteuid() != 0) { fprintf(stderr, "Taking the card from macOS needs root: run with sudo.\n"); return 1; }
        dump_left = dump_prefix ? dump_count : 0;
        return run_session(fmt, frm, fps, seconds, 1);
    }

    if (strcmp(argv[1], "serve") == 0) {
        const char *path = DEFAULT_SOCKET;
        int idle = 15, from_launchd = 0;
        const char *sudo_uid = getenv("SUDO_UID");
        uid_t owner = sudo_uid ? (uid_t)atoi(sudo_uid) : getuid();
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--idle") && i + 1 < argc) idle = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--launchd")) from_launchd = 1;
            else if (!strcmp(argv[i], "--owner") && i + 1 < argc) owner = (uid_t)atoi(argv[++i]);
            else if (argv[i][0] != '-') path = argv[i];
            else { fprintf(stderr, "unknown option %s\n", argv[i]); return 2; }
        }
        if (geteuid() != 0) { fprintf(stderr, "Taking the card from macOS needs root: run with sudo.\n"); return 1; }
        return serve(path, idle, owner, from_launchd);
    }

    usage(argv[0]);
    return 2;
}
