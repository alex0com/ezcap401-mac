/*
 * ezcap-mac: talk to the ezcap401 (Realtek RTD-based) capture card from macOS.
 *
 * Commands
 *   status             Read-only. USB link speed macOS negotiated, and the Realtek
 *                      extension unit's location and control sizes.
 *   get-speed          Read-only. The card's force-speed setting and the host
 *                      protocol the card reports.
 *   set-speed N --yes  Writes the force-speed setting (vendor command 0x8E).
 *                      0 = auto (factory), 2 = USB 2 only, 3 = 10 Gb/s; 1 untested.
 *   edid-list          Read-only. Reads and decodes the card's 7 built-in EDIDs.
 *   edid-get           Read-only. Shows the active EDID table.
 *   edid-set N --yes   Makes EDID table N the active one (vendor command 0x55).
 *   edid-live [FILE]   Read-only. Shows (and optionally saves) the EDID the card is
 *                      serving to the source right now (vendor command 0x58).
 *   edid-save N FILE   Read-only. Saves flash table N to a file.
 *   edid-load FILE --yes  Serves FILE as the live EDID (vendor command 0x57). RAM only;
 *                      the flash tables are not changed. Pulses HDMI hot-plug
 *                      (vendor command 0x6F) so the source re-reads it.
 *   hpd-pulse          Pulses HDMI hot-plug so the source re-reads the EDID.
 *   probe --yes        Sends read-only firmware queries and prints the raw replies.
 *
 * Transport (from the vendor's RTK_IO_x86.dll / RTICE_SDK_x86.dll):
 *   UVC extension unit GUID {961073c7-49f7-44f2-ab42-e940405940c2}
 *   selector 2 = 16-bit length register, selector 1 = data buffer
 *   send:    SET_CUR sel2 = packet length, SET_CUR sel1 = packet
 *   receive: GET_CUR sel2 -> reply length, GET_CUR sel1 -> reply packet
 *   See the packet format comment above build_packet().
 *
 * Build:  clang -Wall -O2 -o ezcap-mac ezcap-mac.c -framework IOKit -framework CoreFoundation
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

#define EZ_VID 0x32ED
#define EZ_PID 0x0401

/* {961073c7-49f7-44f2-ab42-e940405940c2} as stored in a UVC descriptor (little-endian fields) */
static const uint8_t RTK_XU_GUID[16] = {
    0xc7, 0x73, 0x10, 0x96, 0xf7, 0x49, 0xf2, 0x44,
    0xab, 0x42, 0xe9, 0x40, 0x40, 0x59, 0x40, 0xc2
};

/* UVC class requests */
#define UVC_SET_CUR  0x01
#define UVC_GET_CUR  0x81
#define UVC_GET_LEN  0x85
#define UVC_GET_INFO 0x86
#define REQ_IN  0xA1   /* class, interface, device-to-host */
#define REQ_OUT 0x21   /* class, interface, host-to-device */

#define SEL_DATA 1
#define SEL_LEN  2

typedef IOUSBDeviceInterface320 **DevIf;

typedef struct {
    io_service_t service;
    DevIf dev;
    int opened;
    int vc_interface;   /* VideoControl interface number */
    int xu_unit;        /* bUnitID of the Realtek extension unit */
    int xu_controls;    /* bNumControls */
} Ezcap;

static const char *speed_name(UInt8 s) {
    switch (s) {
        case 0: return "Low speed (1.5 Mb/s)";
        case 1: return "Full speed (12 Mb/s)";
        case 2: return "High speed, USB 2 (480 Mb/s)";
        case 3: return "SuperSpeed, USB 3 Gen 1 (5 Gb/s)";
        case 4: return "SuperSpeed+, USB 3 Gen 2 (10 Gb/s)";
        case 5: return "SuperSpeed+ Gen 2x2 (20 Gb/s)";
        default: return "unknown";
    }
}

static io_service_t find_service(const char *cls) {
    CFMutableDictionaryRef match = IOServiceMatching(cls);
    if (!match) return IO_OBJECT_NULL;
    int vid = EZ_VID, pid = EZ_PID;
    CFNumberRef v = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &vid);
    CFNumberRef p = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &pid);
    CFDictionarySetValue(match, CFSTR("idVendor"), v);
    CFDictionarySetValue(match, CFSTR("idProduct"), p);
    CFRelease(v);
    CFRelease(p);
    /* IOServiceGetMatchingService consumes the dictionary reference */
    return IOServiceGetMatchingService(MACH_PORT_NULL, match);
}

static int open_card(Ezcap *ez) {
    memset(ez, 0, sizeof(*ez));
    ez->vc_interface = -1;
    ez->xu_unit = -1;

    ez->service = find_service("IOUSBHostDevice");
    if (!ez->service) ez->service = find_service("IOUSBDevice");
    if (!ez->service) {
        fprintf(stderr, "ezcap401 (%04X:%04X) not found. Is it plugged in?\n", EZ_VID, EZ_PID);
        return -1;
    }

    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(ez->service, kIOUSBDeviceUserClientTypeID,
                                                         kIOCFPlugInInterfaceID, &plugin, &score);
    if (kr != KERN_SUCCESS || !plugin) {
        fprintf(stderr, "Could not create a USB plug-in for the card (0x%08x).\n", kr);
        return -1;
    }
    HRESULT hr = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID320),
                                           (LPVOID *)&ez->dev);
    IODestroyPlugInInterface(plugin);
    if (hr || !ez->dev) {
        fprintf(stderr, "Could not get the USB device interface (0x%08x).\n", (unsigned)hr);
        return -1;
    }
    return 0;
}

static void close_card(Ezcap *ez) {
    if (ez->dev) {
        if (ez->opened) (*ez->dev)->USBDeviceClose(ez->dev);
        (*ez->dev)->Release(ez->dev);
    }
    if (ez->service) IOObjectRelease(ez->service);
}

/* Find the VideoControl interface and the Realtek extension unit in the configuration descriptor. */
static int find_extension_unit(Ezcap *ez) {
    IOUSBConfigurationDescriptorPtr cfg = NULL;
    IOReturn r = (*ez->dev)->GetConfigurationDescriptorPtr(ez->dev, 0, &cfg);
    if (r != kIOReturnSuccess || !cfg) {
        fprintf(stderr, "Could not read the configuration descriptor (0x%08x).\n", r);
        return -1;
    }
    const uint8_t *p = (const uint8_t *)cfg;
    int total = USBToHostWord(cfg->wTotalLength);
    int cur_if = -1, cur_class = -1, cur_sub = -1;

    for (int i = 0; i + 2 <= total; ) {
        int len = p[i], type = p[i + 1];
        if (len < 2 || i + len > total) break;
        if (type == 0x04 && len >= 9) {                 /* INTERFACE */
            cur_if = p[i + 2];
            cur_class = p[i + 5];
            cur_sub = p[i + 6];
            if (cur_class == 0x0E && cur_sub == 0x01 && ez->vc_interface < 0)
                ez->vc_interface = cur_if;
        } else if (type == 0x24 && len >= 24 && cur_class == 0x0E && cur_sub == 0x01) {
            if (p[i + 2] == 0x06 && memcmp(p + i + 4, RTK_XU_GUID, 16) == 0) {   /* VC_EXTENSION_UNIT */
                ez->xu_unit = p[i + 3];
                ez->xu_controls = p[i + 20];
                ez->vc_interface = cur_if;
            }
        }
        i += len;
    }
    if (ez->vc_interface < 0) {
        fprintf(stderr, "No UVC VideoControl interface found.\n");
        return -1;
    }
    if (ez->xu_unit < 0) {
        fprintf(stderr, "Realtek extension unit {961073c7-49f7-44f2-ab42-e940405940c2} not found.\n");
        return -1;
    }
    return 0;
}

static IOReturn xu_request(Ezcap *ez, uint8_t type, uint8_t req, int sel, void *buf, uint16_t len, uint32_t *done) {
    IOUSBDevRequestTO r;
    memset(&r, 0, sizeof(r));
    r.bmRequestType = type;
    r.bRequest = req;
    r.wValue = (uint16_t)(sel << 8);
    r.wIndex = (uint16_t)((ez->xu_unit << 8) | ez->vc_interface);
    r.wLength = len;
    r.pData = buf;
    r.noDataTimeout = 1000;
    r.completionTimeout = 2000;

    IOReturn rc = (*ez->dev)->DeviceRequestTO(ez->dev, &r);
    if (rc == kIOReturnNotOpen && !ez->opened) {
        IOReturn o = (*ez->dev)->USBDeviceOpen(ez->dev);
        if (o == kIOReturnSuccess) {
            ez->opened = 1;
            rc = (*ez->dev)->DeviceRequestTO(ez->dev, &r);
        }
    }
    if (done) *done = r.wLenDone;
    return rc;
}

static int xu_get_len(Ezcap *ez, int sel) {
    uint8_t b[2] = {0, 0};
    uint32_t done = 0;
    if (xu_request(ez, REQ_IN, UVC_GET_LEN, sel, b, 2, &done) != kIOReturnSuccess) return -1;
    return b[0] | (b[1] << 8);
}

static int xu_get_info(Ezcap *ez, int sel) {
    uint8_t b = 0;
    uint32_t done = 0;
    if (xu_request(ez, REQ_IN, UVC_GET_INFO, sel, &b, 1, &done) != kIOReturnSuccess) return -1;
    return b;
}

static int cmd_status(Ezcap *ez) {
    UInt8 speed = 0xFF;
    (*ez->dev)->GetDeviceSpeed(ez->dev, &speed);
    printf("ezcap401 found (%04X:%04X)\n", EZ_VID, EZ_PID);
    printf("  Link speed macOS negotiated: %s\n", speed_name(speed));

    CFTypeRef ls = IORegistryEntryCreateCFProperty(ez->service, CFSTR("UsbLinkSpeed"), kCFAllocatorDefault, 0);
    if (ls && CFGetTypeID(ls) == CFNumberGetTypeID()) {
        long long bps = 0;
        CFNumberGetValue((CFNumberRef)ls, kCFNumberLongLongType, &bps);
        printf("  UsbLinkSpeed: %lld bit/s\n", bps);
    }
    if (ls) CFRelease(ls);

    if (find_extension_unit(ez) != 0) return 1;
    printf("  VideoControl interface: %d\n", ez->vc_interface);
    printf("  Realtek extension unit: ID %d, %d controls\n", ez->xu_unit, ez->xu_controls);
    for (int sel = 1; sel <= 4; sel++) {
        int info = xu_get_info(ez, sel);
        int len = xu_get_len(ez, sel);
        if (info < 0 && len < 0)
            printf("    selector %d: no reply (macOS may not allow the request; see notes)\n", sel);
        else
            printf("    selector %d: GET_INFO=0x%02x  GET_LEN=%d\n", sel, info, len);
    }
    return 0;
}

/*
 * Realtek AT packet, reconstructed from RTK_IO_x86.dll (packet builder 0x6b38bc20,
 * checksum 0x6b3643f0, transport 0x6b3928a0):
 *   request: [hdr = flag - 0x60] [L] [00] [00] [u32 cmd LE] [payload] [sum]
 *            L = bytes after L (2 + 4 + payload); if that is > 0x80 the length is
 *            two bytes: [0x80 | (n >> 8)] [n & 0xff] followed by a single 00.
 *            sum makes all bytes add up to 0 (mod 256).
 *   reply:   [hdr] [L] [00] [00] [u32 value] [sum]                      (short)
 *            [hdr] [0x80 | Lhi] [Llo] [00] [u32 count] [count bytes] [sum] (long)
 *            [hdr] [00] [sum]                                          (acknowledgement)
 *            The ezcap401 echoes the request's hdr byte. The vendor transport also
 *            accepts ~hdr, so both are accepted here.
 * The SDK sends flag 1 (hdr 0xA1) for normal commands and flag 0 (hdr 0xA0) for 0x67.
 * Both travel through the extension unit: SET sel2 = length, SET sel1 = bytes;
 * GET sel2 = reply length, GET sel1 = reply bytes.
 */
static int ez_quiet = 0;

static int build_packet(uint8_t flag, uint32_t cmd, const uint8_t *payload, uint16_t plen,
                        uint8_t *out, int cap) {
    int n = 0, body = 4 + plen;
    if (body + 8 > cap) return -1;
    out[n++] = (uint8_t)(flag - 0x60);
    if (body <= 0x7e) {
        out[n++] = (uint8_t)((body + 2) & 0x7f);
        out[n++] = 0;
        out[n++] = 0;
    } else {
        out[n++] = (uint8_t)(0x80 | ((body + 1) >> 8));
        out[n++] = (uint8_t)((body + 1) & 0xff);
        out[n++] = 0;
    }
    out[n++] = cmd & 0xff; out[n++] = (cmd >> 8) & 0xff; out[n++] = (cmd >> 16) & 0xff; out[n++] = (cmd >> 24) & 0xff;
    if (plen) { memcpy(out + n, payload, plen); n += plen; }
    uint8_t sum = 0;
    for (int i = 0; i < n; i++) sum += out[i];
    out[n++] = (uint8_t)(0x100 - sum);
    return n;
}

static void drain_reply(Ezcap *ez) {
    uint8_t rl[2] = {0, 0}, junk[1024];
    uint32_t done = 0;
    if (xu_request(ez, REQ_IN, UVC_GET_CUR, SEL_LEN, rl, 2, &done) != kIOReturnSuccess) return;
    int n = rl[0] | (rl[1] << 8);
    if (n > 0 && n <= (int)sizeof(junk)) xu_request(ez, REQ_IN, UVC_GET_CUR, SEL_DATA, junk, (uint16_t)n, &done);
}

/* Send one AT command. On success fills data/data_len with the reply's data bytes. */
static int at_command(Ezcap *ez, uint8_t flag, uint32_t cmd, const uint8_t *payload, uint16_t plen,
                      uint8_t *data, int data_cap, int *data_len) {
    uint8_t pkt[600];
    int n = build_packet(flag, cmd, payload, plen, pkt, sizeof(pkt));
    if (n < 0) return -1;
    if (!ez_quiet) {
        printf("      request:");
        for (int i = 0; i < n; i++) printf(" %02x", pkt[i]);
        printf("\n");
    }

    drain_reply(ez);

    uint8_t lb[2] = { (uint8_t)(n & 0xff), (uint8_t)(n >> 8) };
    uint32_t done = 0;
    IOReturn rc = xu_request(ez, REQ_OUT, UVC_SET_CUR, SEL_LEN, lb, 2, &done);
    if (rc != kIOReturnSuccess) { printf("      SET length failed (0x%08x)\n", rc); return -1; }
    rc = xu_request(ez, REQ_OUT, UVC_SET_CUR, SEL_DATA, pkt, (uint16_t)n, &done);
    if (rc != kIOReturnSuccess) { printf("      SET data failed (0x%08x)\n", rc); return -1; }

    int want = 0;
    for (int t = 0; t < 100; t++) {          /* up to ~1 s */
        usleep(10000);
        uint8_t rl[2] = {0, 0};
        rc = xu_request(ez, REQ_IN, UVC_GET_CUR, SEL_LEN, rl, 2, &done);
        if (rc != kIOReturnSuccess) { printf("      GET length failed (0x%08x)\n", rc); return -1; }
        want = rl[0] | (rl[1] << 8);
        if (want > 0) break;
    }
    if (want <= 0) { printf("      no reply\n"); return -1; }

    uint8_t rep[1024];
    if (want > (int)sizeof(rep)) want = sizeof(rep);
    memset(rep, 0, sizeof(rep));
    rc = xu_request(ez, REQ_IN, UVC_GET_CUR, SEL_DATA, rep, (uint16_t)want, &done);
    if (rc != kIOReturnSuccess) { printf("      GET data failed (0x%08x)\n", rc); return -1; }
    int got = (int)done;
    if (!ez_quiet) {
        printf("      reply:  ");
        for (int i = 0; i < got && i < 24; i++) printf(" %02x", rep[i]);
        printf("%s\n", got > 24 ? " ..." : "");
    }

    if (got < 3 || (rep[0] != pkt[0] && rep[0] != (uint8_t)~pkt[0])) {
        printf("      unexpected reply header\n");
        return -1;
    }
    /* [hdr][L][00][00][data...][sum]  or  [hdr][0x80|Lhi][Llo][00][data...][sum] */
    int L, total, dlen;
    if (rep[1] & 0x80) { L = ((rep[1] & 0x7f) << 8) | rep[2]; total = 3 + L + 1; dlen = L - 1; }
    else               { L = rep[1];                         total = 2 + L + 1; dlen = L >= 2 ? L - 2 : 0; }
    if (total > got || dlen < 0) { printf("      reply shorter than its length field\n"); return -1; }
    if (dlen == 0 && !ez_quiet) printf("      acknowledged (no data)\n");
    uint8_t sum = 0;
    for (int i = 0; i < total; i++) sum += rep[i];
    if (sum != 0) printf("      warning: reply checksum does not add up to 0\n");
    if (dlen > data_cap) dlen = data_cap;
    if (dlen) memcpy(data, rep + 4, dlen);
    *data_len = dlen;
    return 0;
}

static uint32_t le32(const uint8_t *p) { return p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24); }

/* Short replies carry one u32 value. Long replies carry [u32 count][count bytes]. */
static void print_result(const uint8_t *d, int n) {
    if (n == 4) { printf("      value = %u (0x%x)\n", le32(d), le32(d)); return; }
    if (n >= 4) {
        uint32_t cnt = le32(d);
        if (cnt > (uint32_t)(n - 4)) cnt = n - 4;
        printf("      %u data byte%s:", cnt, cnt == 1 ? "" : "s");
        for (uint32_t k = 0; k < cnt && k < 32; k++) printf(" %02x", d[4 + k]);
        printf("\n");
        return;
    }
    printf("      %d byte reply\n", n);
}

/* Returns the first data byte of a long reply, or the value of a short one; -1 on error. */
static long at_get_value(Ezcap *ez, uint32_t cmd) {
    uint8_t d[512]; int n = 0;
    if (at_command(ez, 1, cmd, NULL, 0, d, sizeof(d), &n) != 0) return -1;
    if (n == 4) return (long)le32(d);
    if (n >= 5 && le32(d) >= 1) return d[4];
    return -1;
}

static const char *force_name(long v) {
    switch (v) {
        case 0: return "auto (not forced)";
        case 1: return "untested (possibly 5 Gb/s)";
        case 2: return "USB 2 only (observed)";
        case 3: return "10 Gb/s (observed)";
        default: return "unknown";
    }
}

static int cmd_get_speed(Ezcap *ez) {
    if (find_extension_unit(ez) != 0) return 1;
    UInt8 speed = 0xFF;
    (*ez->dev)->GetDeviceSpeed(ez->dev, &speed);
    ez_quiet = 1;
    long fs = at_get_value(ez, 0x8D);
    long hp = at_get_value(ez, 0x40);
    printf("Link speed now:        %s\n", speed_name(speed));
    if (fs < 0) printf("Force-speed setting:   could not read\n");
    else        printf("Force-speed setting:   %ld = %s\n", fs, force_name(fs));
    if (hp >= 0) printf("Host protocol (card):  %ld%s\n", hp,
                        hp == 0 ? " (USB 2)" : hp == 1 ? " (5 Gb/s)" : hp == 2 ? " (10 Gb/s)" : "");
    return fs < 0;
}

static int cmd_set_speed(Ezcap *ez, int value) {
    if (find_extension_unit(ez) != 0) return 1;
    ez_quiet = 1;
    long before = at_get_value(ez, 0x8D);
    printf("Force-speed before: %ld (%s)\n", before, before < 0 ? "could not read" : force_name(before));
    ez_quiet = 0;
    uint8_t payload[8] = { 1, 0, 0, 0, (uint8_t)value, 0, 0, 0 };   /* same as AT_USB_Set_Force_Speed: {1, speed} */
    uint8_t d[512]; int n = 0;
    printf("  cmd 0x8E  AT_USB_Set_Force_Speed(%d)\n", value);
    if (at_command(ez, 1, 0x8E, payload, sizeof(payload), d, sizeof(d), &n) != 0) {
        printf("Set failed.\n");
        return 1;
    }
    if (n) print_result(d, n);
    if (before == value) {
        printf("The card already had this setting.\n");
        return 0;
    }
    /* A changed setting makes the card drop off the bus and reconnect at once,
       so it can't be read back here. */
    printf("\nThe card accepted the setting and is reconnecting.\n");
    printf("Unplug it, wait 5 seconds, plug it back in, then run: ./ezcap-mac get-speed\n");
    return 0;
}


/* ---------- EDID tables ----------
 * The card stores 7 EDIDs in flash, 0x200 bytes apart (firmware section EDID_Flash).
 * AT_EDID_Flash_Get_table:        cmd 0x54, payload {u16 offset, u16 count<=0x80}
 *                                 offset = table * 0x200 + chunk * 0x80
 * AT_EDID_Flash_Get_Default_table: cmd 0x56
 * AT_EDID_Flash_Set_Default_table: cmd 0x55, payload 1 byte (table index)
 * UVC Multi-Tool's EDID dialog reads the table, then calls Set_Default_table(index).
 */
#define EDID_TABLES 7

static int edid_read(Ezcap *ez, int table, uint8_t *out, int len) {
    uint8_t d[512];
    for (int off = 0; off < len; off += 0x80) {
        uint16_t addr = (uint16_t)(table * 0x200 + off);
        uint8_t payload[4] = { (uint8_t)(addr & 0xff), (uint8_t)(addr >> 8), 0x80, 0x00 };
        int n = 0;
        if (at_command(ez, 1, 0x54, payload, 4, d, sizeof(d), &n) != 0) return -1;
        const uint8_t *src;
        if (n >= 4 + 0x80 && le32(d) == 0x80) src = d + 4;      /* [u32 count][bytes] */
        else if (n >= 0x80) src = d;
        else return -1;
        memcpy(out + off, src, 0x80);
    }
    return 0;
}

static int edid_valid(const uint8_t *e) {
    static const uint8_t hdr[8] = {0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0};
    uint8_t sum = 0;
    for (int i = 0; i < 128; i++) sum += e[i];
    return memcmp(e, hdr, 8) == 0 && sum == 0;
}

typedef struct { int w, h; double hz; } Timing;

static int add_dtd(const uint8_t *t, Timing *list, int n) {
    int pc = (t[0] | (t[1] << 8)) * 10;                 /* kHz */
    if (pc == 0 || n >= 32) return n;
    int ha = t[2] | ((t[4] & 0xf0) << 4), hb = t[3] | ((t[4] & 0x0f) << 8);
    int va = t[5] | ((t[7] & 0xf0) << 4), vb = t[6] | ((t[7] & 0x0f) << 8);
    if ((ha + hb) == 0 || (va + vb) == 0) return n;
    list[n].w = ha; list[n].h = va; list[n].hz = pc * 1000.0 / ((ha + hb) * (double)(va + vb));
    return n + 1;
}

/* Name, detailed timings (base, CTA and DisplayID type VII) and the HDMI 2.1 FRL rate. */
static void edid_describe(const uint8_t *e, int len, char *name, Timing *t, int *nt, int *frl) {
    *nt = 0; *frl = 0; strcpy(name, "?");
    for (int k = 0; k < 4; k++) {
        const uint8_t *x = e + 54 + 18 * k;
        if (x[0] == 0 && x[1] == 0 && x[3] == 0xfc) {
            int i = 0;
            for (; i < 13 && x[5 + i] != '\n'; i++) name[i] = (char)x[5 + i];
            name[i] = 0;
            while (i > 0 && name[i - 1] == ' ') name[--i] = 0;
        } else if (x[0] || x[1]) {
            *nt = add_dtd(x, t, *nt);
        }
    }
    int blocks = 1 + e[126];
    for (int b = 1; b < blocks && (b + 1) * 128 <= len; b++) {
        const uint8_t *x = e + 128 * b;
        if (x[0] == 0x02) {                               /* CTA-861 */
            int dto = x[2], p = 4;
            while (p < dto && p < 127) {
                int tag = x[p] >> 5, ln = x[p] & 31;
                const uint8_t *blk = x + p + 1;
                if (tag == 3 && ln >= 7 && blk[0] == 0xd8 && blk[1] == 0x5d && blk[2] == 0xc4)
                    *frl = blk[6] >> 4;                   /* HDMI Forum VSDB: Max_FRL_Rate */
                p += 1 + ln;
            }
            for (int q = dto; dto >= 4 && q + 18 <= 127; q += 18) {
                if (!x[q] && !x[q + 1]) break;
                *nt = add_dtd(x + q, t, *nt);
            }
        } else if (x[0] == 0x70) {                        /* DisplayID */
            int ln = x[2], p = 5;
            while (p + 3 <= 5 + ln && p + 3 < 127) {
                int tag = x[p], l = x[p + 2];
                if (tag == 0 && l == 0) break;
                if (tag == 0x03 || tag == 0x22) {         /* type I (10 kHz) / type VII (1 kHz) timings, 20 bytes each */
                    double unit = (tag == 0x03) ? 10.0 : 1.0;
                    for (int k = 0; k + 20 <= l && *nt < 32; k += 20) {
                        const uint8_t *d = x + p + 3 + k;
                        double pc = ((d[0] | (d[1] << 8) | (d[2] << 16)) + 1) * unit;   /* kHz */
                        int ha = (d[4] | (d[5] << 8)) + 1, hb = (d[6] | (d[7] << 8)) + 1;
                        int va = (d[12] | (d[13] << 8)) + 1, vb = (d[14] | (d[15] << 8)) + 1;
                        t[*nt].w = ha; t[*nt].h = va;
                        t[*nt].hz = pc * 1000.0 / ((ha + hb) * (double)(va + vb));
                        (*nt)++;
                    }
                }
                p += 3 + l;
            }
        }
    }
}

static const char *frl_name(int f) {
    static const char *n[] = { "no (TMDS only)", "3 Gbps x3", "6 Gbps x3", "6 Gbps x4",
                               "8 Gbps x4", "10 Gbps x4", "12 Gbps x4 (48 Gbps)" };
    return (f >= 0 && f <= 6) ? n[f] : "unknown";
}

static int cmd_edid_list(Ezcap *ez) {
    if (find_extension_unit(ez) != 0) return 1;
    ez_quiet = 1;
    long cur = at_get_value(ez, 0x56);
    printf("Active EDID table: %ld\n\n", cur);
    for (int i = 0; i < EDID_TABLES; i++) {
        uint8_t e[512];
        if (edid_read(ez, i, e, sizeof(e)) != 0) { printf("  %d  could not read\n", i); continue; }
        if (!edid_valid(e)) { printf("  %d  (empty or invalid)\n", i); continue; }
        char name[16]; Timing t[32]; int nt = 0, frl = 0;
        edid_describe(e, sizeof(e), name, t, &nt, &frl);
        printf("%s %d  %-9s FRL: %-22s modes:", i == cur ? "*" : " ", i, name, frl_name(frl));
        int shown = 0;
        for (int k = 0; k < nt; k++) {
            int dup = 0;
            for (int j = 0; j < k; j++)
                if (t[j].w == t[k].w && t[j].h == t[k].h && (int)(t[j].hz + .5) == (int)(t[k].hz + .5)) dup = 1;
            if (dup) continue;
            printf("%s %dx%d@%d", shown ? "," : "", t[k].w, t[k].h, (int)(t[k].hz + .5));
            shown++;
        }
        printf("\n");
    }
    printf("\n* = active. Change it with: ./ezcap-mac edid-set N --yes\n");
    return 0;
}

static int cmd_edid_get(Ezcap *ez) {
    if (find_extension_unit(ez) != 0) return 1;
    ez_quiet = 1;
    long cur = at_get_value(ez, 0x56);
    if (cur < 0) { printf("Could not read the active EDID table.\n"); return 1; }
    printf("Active EDID table: %ld\n", cur);
    uint8_t e[512];
    if (edid_read(ez, (int)cur, e, sizeof(e)) == 0 && edid_valid(e)) {
        char name[16]; Timing t[32]; int nt = 0, frl = 0;
        edid_describe(e, sizeof(e), name, t, &nt, &frl);
        printf("Name: %s   FRL: %s\n", name, frl_name(frl));
    }
    long mode = at_get_value(ez, 0x4E);     /* AT_EDID_Get_EDID_mode; meaning not documented */
    if (mode >= 0) printf("EDID mode (raw, from command 0x4E): %ld\n", mode);
    return 0;
}

static int cmd_edid_set(Ezcap *ez, int table) {
    if (find_extension_unit(ez) != 0) return 1;
    ez_quiet = 1;
    long cur = at_get_value(ez, 0x56);
    uint8_t e[512];
    if (edid_read(ez, table, e, sizeof(e)) != 0 || !edid_valid(e)) {
        printf("Table %d doesn't read back as a valid EDID, so it was not selected.\n", table);
        return 1;
    }
    char name[16]; Timing t[32]; int nt = 0, frl = 0;
    edid_describe(e, sizeof(e), name, t, &nt, &frl);
    printf("Active EDID table before: %ld\n", cur);
    printf("Selecting table %d (%s, FRL: %s)\n", table, name, frl_name(frl));
    if (cur == table) printf("It's already active; sending it again so the card reloads it.\n");
    ez_quiet = 0;
    uint8_t payload[1] = { (uint8_t)table };
    uint8_t d[512]; int n = 0;
    if (at_command(ez, 1, 0x55, payload, 1, d, sizeof(d), &n) != 0) { printf("Set failed.\n"); return 1; }
    ez_quiet = 1;
    usleep(300000);
    long after = at_get_value(ez, 0x56);
    printf("Active EDID table after:  %ld\n", after);
    printf("\nUnplug and replug the HDMI cable from the source so it reads the new EDID.\n");
    return after != table;
}

/* ---------- Live (DDC) EDID ----------
 * The EDID the card actually serves to the source over HDMI DDC lives in RAM.
 * From RTICE_SDK_x86.dll:
 *   AT_EDID_DDC_Set_RX_table (0x10004700): cmd 0x57, sent in 0x80-byte chunks,
 *       payload [last][00][u16 chunk_len][u16 total_len][chunk bytes]
 *   AT_EDID_DDC_Get_RX_table (0x10004880): cmd 0x58, same chunking,
 *       payload [last][00][u16 chunk_len][u16 total_len]
 *   last = 1 on the final chunk. There is no offset field: the firmware keeps
 *   its own position. total_len must be a multiple of 32.
 * This doesn't touch the 7 tables in flash. UVC Multi-Tool never calls it; its
 * flash writer (AT_EDID_Flash_Set_table) rewrites the whole EDID flash area
 * through rtk_burnEDID instead, which this tool doesn't do.
 */
#define EDID_MAX 512

static void put16(uint8_t *p, int v) { p[0] = (uint8_t)(v & 0xff); p[1] = (uint8_t)(v >> 8); }

static int rx_read(Ezcap *ez, uint8_t *out, int total) {
    uint8_t d[600];
    for (int off = 0; off < total; off += 0x80) {
        int chunk = total - off < 0x80 ? total - off : 0x80;
        uint8_t payload[6] = { (uint8_t)(off + chunk >= total), 0 };
        put16(payload + 2, chunk); put16(payload + 4, total);
        int n = 0;
        if (at_command(ez, 1, 0x58, payload, 6, d, sizeof(d), &n) != 0) return -1;
        const uint8_t *src;
        if (n >= 4 + chunk && le32(d) == (uint32_t)chunk) src = d + 4;   /* [u32 count][bytes] */
        else if (n >= chunk) src = d;
        else return -1;
        memcpy(out + off, src, chunk);
    }
    return 0;
}

static int rx_write(Ezcap *ez, const uint8_t *e, int total) {
    uint8_t payload[6 + 0x80], d[600];
    for (int off = 0; off < total; off += 0x80) {
        int chunk = total - off < 0x80 ? total - off : 0x80;
        payload[0] = (uint8_t)(off + chunk >= total); payload[1] = 0;
        put16(payload + 2, chunk); put16(payload + 4, total);
        memcpy(payload + 6, e + off, chunk);
        int n = 0;
        if (at_command(ez, 1, 0x57, payload, (uint16_t)(6 + chunk), d, sizeof(d), &n) != 0) return -1;
    }
    return 0;
}

/* Size of a complete EDID (base + extensions), or 0 if any block is malformed. */
static int edid_size(const uint8_t *e, int avail) {
    if (avail < 128 || !edid_valid(e)) return 0;
    int size = 128 * (1 + e[126]);
    if (size > EDID_MAX || size > avail) return 0;
    for (int b = 1; b < size / 128; b++) {
        uint8_t sum = 0;
        for (int i = 0; i < 128; i++) sum += e[128 * b + i];
        if (sum) return 0;
    }
    return size;
}

/* HDMI Forum VSDB VRR range and AMD FreeSync block presence. */
static void edid_vrr(const uint8_t *e, int len, int *vmin, int *vmax, int *freesync) {
    *vmin = *vmax = *freesync = 0;
    for (int b = 1; b < 1 + e[126] && (b + 1) * 128 <= len; b++) {
        const uint8_t *x = e + 128 * b;
        if (x[0] != 0x02) continue;
        for (int p = 4; p < x[2] && p < 127; p += 1 + (x[p] & 31)) {
            int tag = x[p] >> 5, ln = x[p] & 31;
            const uint8_t *blk = x + p + 1;
            if (tag != 3 || ln < 3) continue;
            if (blk[0] == 0xd8 && blk[1] == 0x5d && blk[2] == 0xc4 && ln >= 10) {
                *vmin = blk[8] & 0x3f;
                *vmax = ((blk[8] >> 6) << 8) | blk[9];
            }
            if (blk[0] == 0x1a && blk[1] == 0x00 && blk[2] == 0x00) *freesync = 1;
        }
    }
}

static void edid_print(const uint8_t *e, int len) {
    char name[16]; Timing t[32]; int nt = 0, frl = 0, vmin, vmax, fs;
    edid_describe(e, len, name, t, &nt, &frl);
    edid_vrr(e, len, &vmin, &vmax, &fs);
    printf("  Name:  %s (%d bytes)\n", name, 128 * (1 + e[126]));
    printf("  FRL:   %s\n", frl_name(frl));
    if (vmax) printf("  VRR:   %d-%d Hz%s\n", vmin, vmax, fs ? " (plus AMD FreeSync block)" : "");
    else      printf("  VRR:   none%s\n", fs ? " (but has an AMD FreeSync block)" : "");
    printf("  Modes:");
    int shown = 0;
    for (int k = 0; k < nt; k++) {
        int dup = 0;
        for (int j = 0; j < k; j++)
            if (t[j].w == t[k].w && t[j].h == t[k].h && (int)(t[j].hz + .5) == (int)(t[k].hz + .5)) dup = 1;
        if (dup) continue;
        printf("%s %dx%d@%d", shown ? "," : "", t[k].w, t[k].h, (int)(t[k].hz + .5));
        shown++;
    }
    printf("\n");
}

static int read_live(Ezcap *ez, uint8_t *e) {
    memset(e, 0, EDID_MAX);
    if (rx_read(ez, e, 256) != 0) return 0;
    int size = 128 * (1 + e[126]);
    if (size > 256 && size <= EDID_MAX && rx_read(ez, e, size) != 0) return 0;
    return edid_size(e, EDID_MAX);
}

static int write_file(const char *path, const uint8_t *e, int len) {
    FILE *f = fopen(path, "wb");
    if (!f) { perror(path); return 1; }
    int ok = fwrite(e, 1, len, f) == (size_t)len;
    if (fclose(f) != 0) ok = 0;
    if (!ok) { perror(path); return 1; }
    printf("Saved %d bytes to %s\n", len, path);
    return 0;
}

static int cmd_edid_live(Ezcap *ez, const char *save) {
    if (find_extension_unit(ez) != 0) return 1;
    ez_quiet = 1;
    uint8_t e[EDID_MAX];
    int size = read_live(ez, e);
    if (!size) { printf("Could not read the live EDID (or it isn't valid).\n"); return 1; }
    printf("EDID the card is serving to the source right now:\n");
    edid_print(e, size);
    return save ? write_file(save, e, size) : 0;
}

static int cmd_edid_save(Ezcap *ez, int table, const char *path) {
    if (find_extension_unit(ez) != 0) return 1;
    ez_quiet = 1;
    uint8_t e[EDID_MAX];
    int size;
    if (edid_read(ez, table, e, EDID_MAX) != 0 || !(size = edid_size(e, EDID_MAX))) {
        printf("Table %d doesn't read back as a valid EDID.\n", table);
        return 1;
    }
    printf("Table %d:\n", table);
    edid_print(e, size);
    return write_file(path, e, size);
}

/* AT_HdmiRX_Set_HPD (0x10005520): cmd 0x6F, 1 byte. AT_HdmiRX_Get_Cable_Connect: cmd 0x36.
 * Hot-plug detect is the HDMI pin the card uses to tell the source "re-read my EDID".
 * Pulsing it from the card makes the source re-read the live EDID without a cable
 * replug (a real replug makes the firmware reload the active flash table). */
static int hdmi_hpd(Ezcap *ez, int level) {
    uint8_t payload[1] = { (uint8_t)level }, d[64];
    int n = 0;
    return at_command(ez, 1, 0x6F, payload, 1, d, sizeof(d), &n);
}

static int cmd_edid_load(Ezcap *ez, const char *path) {
    uint8_t e[EDID_MAX + 1], back[EDID_MAX];
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); return 1; }
    int len = (int)fread(e, 1, sizeof(e), f);
    fclose(f);
    int size = edid_size(e, len);
    if (!size || size != len) {
        printf("%s isn't a complete EDID: it needs the EDID header, correct checksums on every\n"
               "128-byte block, and a file size matching its extension count (max %d bytes).\n", path, EDID_MAX);
        return 1;
    }
    if (find_extension_unit(ez) != 0) return 1;
    ez_quiet = 1;
    printf("Loading %s:\n", path);
    edid_print(e, size);

    int hpd_ok = hdmi_hpd(ez, 0) == 0;          /* source sees a disconnect */
    if (!hpd_ok) printf("\n(The card didn't accept the hot-plug command; continuing without it.)\n");
    usleep(500000);
    if (rx_write(ez, e, size) != 0) {
        if (hpd_ok) hdmi_hpd(ez, 1);
        printf("\nThe card didn't accept the EDID. Nothing in flash was changed.\n");
        return 1;
    }
    usleep(200000);
    memset(back, 0, sizeof(back));
    int rd = rx_read(ez, back, size);
    if (hpd_ok) {
        usleep(800000);
        hdmi_hpd(ez, 1);                           /* source reconnects and reads the new EDID */
    }
    if (rd != 0) { printf("\nSent, but couldn't read it back to check.\n"); return 1; }
    if (memcmp(back, e, size) != 0) {
        int first = 0;
        while (first < size && back[first] == e[first]) first++;
        printf("\nSent, but the read-back differs from the file (first difference at byte %d).\n", first);
        return 1;
    }
    printf("\nThe card is now serving this EDID (read back and verified).\n");
    if (hpd_ok) {
        printf("It pulsed hot-plug, so the source should re-read it now. Don't replug the HDMI\n");
        printf("cable: a real replug makes the card reload its active flash table.\n");
        sleep(3);
        uint8_t now[EDID_MAX];
        int sz = read_live(ez, now);
        if (sz == size && memcmp(now, e, size) == 0)
            printf("Still serving it 3 seconds after the hot-plug pulse.\n");
        else
            printf("The card went back to a different EDID after the hot-plug pulse; run edid-live.\n");
    } else {
        printf("Unplug and replug the HDMI cable at the source, then check with edid-live.\n");
    }
    printf("\nMemory only: the 7 flash tables are unchanged. 'edid-set N --yes' or unplugging\n");
    printf("the card from USB brings back a flash table.\n");
    return 0;
}

static int cmd_hpd_pulse(Ezcap *ez) {
    if (find_extension_unit(ez) != 0) return 1;
    ez_quiet = 1;
    if (hdmi_hpd(ez, 0) != 0) { printf("The card didn't accept the hot-plug command.\n"); return 1; }
    usleep(1000000);
    hdmi_hpd(ez, 1);
    printf("Pulsed HDMI hot-plug; the source should re-read the EDID.\n");
    return 0;
}

static int cmd_probe(Ezcap *ez) {
    if (find_extension_unit(ez) != 0) return 1;
    UInt8 speed = 0xFF;
    (*ez->dev)->GetDeviceSpeed(ez->dev, &speed);
    printf("ezcap401: %s; extension unit ID %d on interface %d\n\n", speed_name(speed), ez->xu_unit, ez->vc_interface);

    static const struct { uint8_t flag; uint32_t cmd; const char *name; } cmds[] = {
        { 0, 0x67, "protocol check (SDK sends this first; expects 02)" },
        { 1, 0x17, "AT_USB_Get_VendorID (expect 32ED)" },
        { 1, 0x19, "AT_USB_Get_ProductID (expect 0401)" },
        { 1, 0x8D, "AT_USB_Get_Force_Speed" },
        { 1, 0x40, "AT_USB_Get_Host_Protocol" },
        { 1, 0x6E, "AT_USB_Get_VID_PID_By_Speed" },
        { 1, 0x8C, "AT_USB_Get_Link_State_Count" },
    };
    uint8_t data[512];
    for (size_t i = 0; i < sizeof(cmds) / sizeof(cmds[0]); i++) {
        int n = 0;
        printf("  cmd 0x%02X  %s\n", cmds[i].cmd, cmds[i].name);
        if (at_command(ez, cmds[i].flag, cmds[i].cmd, NULL, 0, data, sizeof(data), &n) == 0)
            print_result(data, n);
        printf("\n");
    }
    return 0;
}

static void usage(const char *argv0) {
    printf("Usage:\n");
    printf("  %s status        read-only: link speed and extension unit info\n", argv0);
    printf("  %s probe --yes   send read-only firmware queries and print replies\n", argv0);
    printf("  %s get-speed     read the card's force-speed setting (read-only)\n", argv0);
    printf("  %s set-speed N --yes   N: 0 = auto (factory), 2 = USB 2 only, 3 = 10 Gb/s, 1 = untested\n", argv0);
    printf("  %s edid-list     read and decode the card's 7 built-in EDIDs (read-only)\n", argv0);
    printf("  %s edid-get      show the active EDID table (read-only)\n", argv0);
    printf("  %s edid-set N --yes   make EDID table N (0-6) the active one; 0 = Default\n", argv0);
    printf("  %s edid-live [FILE]   show the EDID the card is serving right now; optionally save it\n", argv0);
    printf("  %s edid-save N FILE   save flash table N to a .bin file (read-only on the card)\n", argv0);
    printf("  %s edid-load FILE --yes   serve FILE as the live EDID (memory only, flash untouched)\n", argv0);
    printf("  %s hpd-pulse     make the source re-read the EDID without replugging HDMI\n", argv0);
}

int main(int argc, char **argv) {
    const char *cmd = argc > 1 ? argv[1] : "status";
    if (strcmp(cmd, "-h") == 0 || strcmp(cmd, "--help") == 0 || strcmp(cmd, "help") == 0) {
        usage(argv[0]);
        return 0;
    }

    Ezcap ez;
    if (open_card(&ez) != 0) { close_card(&ez); return 1; }

    int rc;
    if (strcmp(cmd, "status") == 0) {
        rc = cmd_status(&ez);
    } else if (strcmp(cmd, "probe") == 0) {
        if (argc < 3 || strcmp(argv[2], "--yes") != 0) {
            printf("probe writes query commands into the card's command buffer.\n");
            printf("It sends only the firmware's \"get\" commands, but the framing is reconstructed,\n");
            printf("not documented. Run '%s probe --yes' to go ahead.\n", argv[0]);
            rc = 2;
        } else {
            rc = cmd_probe(&ez);
        }
    } else if (strcmp(cmd, "edid-list") == 0) {
        rc = cmd_edid_list(&ez);
    } else if (strcmp(cmd, "edid-get") == 0) {
        rc = cmd_edid_get(&ez);
    } else if (strcmp(cmd, "edid-set") == 0) {
        char *end = NULL;
        long v = argc > 2 ? strtol(argv[2], &end, 10) : -1;
        if (argc < 3 || !end || *end || v < 0 || v >= EDID_TABLES) {
            printf("edid-set needs a table number 0-%d. Run '%s edid-list' to see them.\n", EDID_TABLES - 1, argv[0]);
            rc = 2;
        } else if (argc < 4 || strcmp(argv[3], "--yes") != 0) {
            printf("This changes which EDID the card shows your source. 'edid-set 0 --yes' goes back to Default.\n");
            printf("Run '%s edid-set %ld --yes' to go ahead.\n", argv[0], v);
            rc = 2;
        } else {
            rc = cmd_edid_set(&ez, (int)v);
        }
    } else if (strcmp(cmd, "hpd-pulse") == 0) {
        rc = cmd_hpd_pulse(&ez);
    } else if (strcmp(cmd, "edid-live") == 0) {
        rc = cmd_edid_live(&ez, argc > 2 ? argv[2] : NULL);
    } else if (strcmp(cmd, "edid-save") == 0) {
        char *end = NULL;
        long v = argc > 2 ? strtol(argv[2], &end, 10) : -1;
        if (argc < 4 || !end || *end || v < 0 || v >= EDID_TABLES) {
            printf("Usage: %s edid-save N FILE   (N = 0-%d)\n", argv[0], EDID_TABLES - 1);
            rc = 2;
        } else {
            rc = cmd_edid_save(&ez, (int)v, argv[3]);
        }
    } else if (strcmp(cmd, "edid-load") == 0) {
        if (argc < 3) {
            printf("Usage: %s edid-load FILE --yes\n", argv[0]);
            rc = 2;
        } else if (argc < 4 || strcmp(argv[3], "--yes") != 0) {
            printf("This replaces the EDID the card serves to your source, in the card's memory only.\n");
            printf("Flash isn't touched; unplugging the card from USB or 'edid-set N --yes' should undo it.\n");
            printf("The source will briefly lose the picture while the card pulses HDMI hot-plug.\n");
            printf("Run '%s edid-load %s --yes' to go ahead.\n", argv[0], argv[2]);
            rc = 2;
        } else {
            rc = cmd_edid_load(&ez, argv[2]);
        }
    } else if (strcmp(cmd, "get-speed") == 0) {
        rc = cmd_get_speed(&ez);
    } else if (strcmp(cmd, "set-speed") == 0) {
        char *end = NULL;
        long v = argc > 2 ? strtol(argv[2], &end, 10) : -1;
        if (argc < 3 || !end || *end || v < 0 || v > 3) {
            printf("set-speed needs a value: 0 = auto (factory), 2 = USB 2 only, 3 = 10 Gb/s, 1 = untested\n");
            rc = 2;
        } else if (argc < 4 || strcmp(argv[3], "--yes") != 0) {
            printf("This writes a setting to the card. 0 puts it back to auto (the factory value).\n");
            printf("Run '%s set-speed %ld --yes' to go ahead.\n", argv[0], v);
            rc = 2;
        } else {
            rc = cmd_set_speed(&ez, (int)v);
        }
    } else {
        usage(argv[0]);
        rc = 2;
    }
    close_card(&ez);
    return rc;
}
