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
