# ezcap-mac

Get the **ezcap401 (GameDock Extreme Pro)** USB capture card to connect at
**10 Gb/s** on a Mac, and talk to its Realtek firmware from macOS.

Out of the box, the ezcap401 connects to Apple Silicon Macs at **5 Gb/s**. That's
the reason it won't give 4K144 there, even though the same card runs at 10 Gb/s on
Windows. The card's firmware has a hidden "force speed" setting. This tool sets it
over the card's own UVC control channel, from macOS, with no driver and no Windows.

```
$ ./ezcap-mac get-speed
Link speed now:        SuperSpeed+, USB 3 Gen 2 (10 Gb/s)
Force-speed setting:   3 = 10 Gb/s (observed)
Host protocol (card):  2 (10 Gb/s)
```

**There's also a Mac app.** [`app/`](app) is **ezcap-mac.app**: every setting
below with an explanation next to it (USB link, EDID presets and tables, the
HDMI input), the card's hidden video formats at full rate in a live preview, and
an "ezcap401 (raw)" virtual camera for other apps. See [app/README.md](app/README.md)
for more screenshots.

![ezcap-mac's Overview: firmware, USB link, HDMI input and the EDID the source sees](screenshots/overview.png)

> **Use at your own risk.** `set-speed` writes a setting into the card's
> non-volatile storage, using a protocol reconstructed from the vendor's Windows
> libraries. It has been tested on **one** card (firmware `2422.02.02.01`). Not
> affiliated with ezcap/Shenzhen Forwardvideo or Realtek.

### What's in this repo

| File | What it is |
|---|---|
| `app/` | **ezcap-mac.app**, the Mac app ([details](app/README.md)) |
| `ezcap-mac.c` | The macOS tool (one C file) |
| `ezcap-uvc.c` | Captures video with libusb, including the formats macOS hides ([details](#capturing-the-formats-macos-hides-ezcap-uvc)) |
| `build.sh` | Builds `ezcap-mac`, and `ezcap-uvc` if libusb is installed |
| `extract-uvc-dlls.py` | Fixes the UVC Multi-Tool crash on Windows ([details](#fixing-the-uvc-multi-tool-crash-windows)) |
| `edid/ezcap-novrr.bin` | The Default EDID with VRR removed ([details](#loading-a-custom-edid-4k144-without-vrr)) |
| `edid/ezcap-novrr-frl40/32/24.bin` | Same, with HDMI 2.1 FRL capped at 40/32/24 Gbps |
| `edid/ezcap-tmds.bin` | Every Default mode that fits classic HDMI (no FRL): up to 1440p144, 1080p240, 4K60 |
| `edid/ezcap-tmds-1440.bin` | Same, with 2560x1440@144 as the native mode so macOS sends 1440p, not 4K60 |
| `edid/ezcap-tmds-1440-rgb.bin` | Same again, 8-bit RGB only (no deep colour or HDR), like the card's own TMDS tables |
| `edid/make-novrr.py` | Builds these from your card's Default EDID, and decodes any EDID file |

---

## Quick start

Requirements: an Apple Silicon or Intel Mac, the Xcode command line tools
(`xcode-select --install`), and an ezcap401 (USB ID `32ED:0401`) plugged straight
into a 10 Gb/s USB-C or Thunderbolt port with the cable that came with it.

```sh
sh build.sh                       # builds ./ezcap-mac

./ezcap-mac status                # read-only: link speed and control unit info
./ezcap-mac get-speed             # read-only: current force-speed setting

./ezcap-mac set-speed 3 --yes     # force 10 Gb/s
# unplug the card, wait 5 seconds, plug it back in
./ezcap-mac get-speed             # should now say 10 Gb/s
```

To undo it and go back to the factory setting:

```sh
./ezcap-mac set-speed 0 --yes
```

The setting is stored on the card, so it survives unplugging and power cycles. If
you move the card to a computer without a 10 Gb/s port, set it back to `0` first.

### Commands

| Command | Writes to the card? | What it does |
|---|---|---|
| `status` | No | Link speed macOS negotiated; finds the Realtek extension unit and reads its control sizes |
| `get-speed` | No | Force-speed setting and the host protocol the card reports |
| `set-speed N --yes` | **Yes** | Sets force speed (vendor command `0x8E`) |
| `edid-list` | No | Reads and decodes the card's 7 built-in EDIDs |
| `edid-get` | No | Shows which EDID table is active |
| `edid-set N --yes` | **Yes** | Makes EDID table N active (vendor command `0x55`), like UVC Multi-Tool's EDID dialog |
| `edid-live [FILE]` | No | Shows the EDID the card is serving to the source right now; optionally saves it |
| `edid-save N FILE` | No | Saves flash table N to a `.bin` file |
| `edid-load FILE --yes` | **Yes, memory only** | Serves `FILE` as the live EDID (vendor command `0x57`) and pulses hot-plug so the source re-reads it. The flash tables aren't touched |
| `hpd-pulse` | No | Pulses HDMI hot-plug so the source re-reads the EDID without a cable replug |
| `probe --yes` | No (queries only) | Sends read-only firmware queries and prints raw packets, for troubleshooting |

### Force-speed values

| Value | Result on an M-series Mac | Status |
|---|---|---|
| `0` | Auto. Connects at 5 Gb/s on macOS | Factory default (observed) |
| `1` | Unknown, possibly 5 Gb/s | **Untested** |
| `2` | USB 2 only (480 Mb/s) | Observed |
| `3` | 10 Gb/s (SuperSpeed+) | Observed |

The card's "host protocol" readout matched the link every time: `0` = USB 2,
`1` = 5 Gb/s, `2` = 10 Gb/s.

### Choosing the card's EDID from the Mac

The EDID is what the card tells your source (PC, console, other Mac) it can
display. The card has seven built in. UVC Multi-Tool's "Setting Default EDID"
dialog picks one; `edid-set` does the same from macOS.

```
$ ./ezcap-mac edid-list
Active EDID table: 0

* 0  Default   FRL: 12 Gbps x4 (48 Gbps)   modes: 3840x2160@60, 2560x1440@120, ..., 3840x2160@144, 1920x1080@360, ...
  1  HDMI-CAP  FRL: no (TMDS only)         modes: 1920x1080@120
  2  HDMI-CAP  FRL: no (TMDS only)         modes: 2560x1440@120
  3  HDMI-CAP  FRL: no (TMDS only)         modes: 1920x1080@144
  4  HDMI-CAP  FRL: no (TMDS only)         modes: 2560x1440@144
  5  HDMI-CAP  FRL: no (TMDS only)         modes: 1920x1080@165
  6  HDMI-CAP  FRL: no (TMDS only)         modes: 1920x1080@240
```

(Decoded from firmware `2422.02.02.01`. `edid-list` reads what's actually on your card. On at least one card, tables 5 and 6 were empty, so 1080p165 and 1080p240 weren't available. `edid-set` refuses to select an empty table.)

```
./ezcap-mac edid-set 4 --yes      # 1440p144, classic HDMI signalling only
./ezcap-mac edid-set 0 --yes      # back to Default
```

After changing it, unplug and replug the HDMI cable at the source.

**Only Default advertises HDMI 2.1 features**: FRL signalling (needed for 4K
above 60 Hz) and variable refresh rate (HDMI VRR 48–360 Hz plus an AMD FreeSync
block). The other six use classic TMDS signalling with neither. That makes them a
useful test when a source works at 60 Hz but loses the picture at higher refresh
rates through a USB-C to HDMI 2.1 adapter: if a TMDS table works, the adapter is
tripping over FRL or VRR. To find out which, and to keep 4K144, see the next
section.

### Loading a custom EDID (4K144 without VRR)

The card can serve an EDID from a file instead of one of its seven tables. It's
held in the card's memory only (vendor command `0x57`), so the flash is never
written. `edid-set N --yes` brings back a flash table, and unplugging the card
from USB should do the same.

**Don't replug the HDMI cable afterwards.** A physical replug makes the firmware
reload the active flash table, which wipes the loaded EDID. Instead, `edid-load`
pulses the HDMI hot-plug line from the card (vendor command `0x6F`), which makes
the source re-read the EDID with the cable left in. `hpd-pulse` does just the
pulse.

`edid/` has two versions of the Default EDID with VRR removed. All of Default's
modes, including 4K144, are kept:

| File | VRR | FRL | Shows up in macOS as |
|---|---|---|---|
| `ezcap-novrr.bin` | removed | 12 Gbps x4 (48 Gbps), as Default | `EZ-NOVRR` |
| `ezcap-novrr-frl40.bin` | removed | capped at 10 Gbps x4 (40 Gbps), still enough for 4K144 8-bit | `EZ-NOVRR40` |
| `ezcap-novrr-frl32.bin` | removed | capped at 8 Gbps x4 (32 Gbps); diagnostic, too slow for 4K144 RGB | `EZ-NOVRR32` |
| `ezcap-novrr-frl24.bin` | removed | capped at 6 Gbps x4 (24 Gbps); diagnostic | `EZ-NOVRR24` |
| `ezcap-tmds.bin` | removed | none; keeps every Default mode up to 600 MHz (1440p144, 1080p240, 4K60, 3440x1440@60) | `EZ-TMDS` |
| `ezcap-tmds-1440.bin` | removed | none; as `ezcap-tmds.bin` with 2560x1440@144 as the native mode | `EZ-1440` |
| `ezcap-tmds-1440-rgb.bin` | removed | none; as `ezcap-tmds-1440.bin`, 8-bit RGB only | `EZ-1440RGB` |

```
./ezcap-mac edid-load edid/ezcap-novrr.bin --yes    # leave the HDMI cable plugged in
./ezcap-mac edid-live        # check what the card is serving
```

If anything above 60 Hz drops out, work down the FRL caps (40, then 32, then 24)
testing a 1080p or 1440p mode above 60 Hz: some adapters fail at the top FRL rate
but train at a lower one. If none of them works, the adapter can't establish FRL
with the card at all. `ezcap-tmds.bin` is then the best EDID for it: no FRL, but
a full refresh-rate menu up to 1440p144 and 1080p240.

On a MacBook Air M5 through a UGREEN 11-in-1 USB4 dock's HDMI 2.1 port (macOS
reports the dock's DisplayPort-to-HDMI converter as `BranchDeviceID = "cHDMIb"`):

| EDID | Result |
|---|---|
| Default | 60 Hz only; anything higher loses the picture |
| `ezcap-novrr.bin` (48 Gbps FRL) | Refresh-rate menu appears; still 60 Hz only |
| `ezcap-novrr-frl40.bin` | Same |
| `ezcap-novrr-frl32.bin`, `-frl24.bin` | The display disappears from the Mac entirely |
| Table 4 (TMDS, 1440p144) | 1440p144 works |

So VRR wasn't the cause: that dock can't establish FRL with the card at any
rate. TMDS EDIDs are the ceiling with it: 4K60, or 1440p144.

With `ezcap-tmds.bin`, macOS still offered only 60 Hz: its native mode is 4K60, so
every scaled resolution in Displays is sent as a 4K60 signal. `ezcap-tmds-1440.bin`
makes 2560x1440@144 the native mode, so the default and scaled resolutions go out
as 1440p and the refresh-rate menu reaches 144 Hz. In that test 120 Hz worked
but 144 Hz had no signal, although table 4 (same 1440p144 timing) works. The
difference is that Default, and so `EZ-1440`, advertises deep colour and HDR:
1440p144 at 10-bit needs about 744 MHz, past the 600 MHz classic HDMI limit.
`ezcap-tmds-1440-rgb.bin` removes those so the source sends 8-bit RGB.

To build the files from your own card instead of using the prebuilt ones:

```
./ezcap-mac edid-save 0 default.bin
python3 edid/make-novrr.py default.bin
python3 edid/make-novrr.py --dump ezcap-novrr.bin    # decode any EDID file
```

Each file's name and product code differ from Default's, so macOS treats it as a
new display and offers its full mode list instead of reusing saved settings.

### Getting 4K144 into the card from a Mac source

This is a separate issue from the USB link, but people hit it right after fixing
the link:

- **macOS sends 4K above 60 Hz over HDMI only through a real HDMI 2.1 path.** Most
  generic USB-C to HDMI adapters use the Parade **PS176**, an HDMI 2.0 converter
  that stops at 4K60. macOS reports the converter in `ioreg` as
  `BranchDeviceID = "176GB0"`, `BranchDeviceOUI = <001cf8>`.
- **HiDPI ("looks like") modes send a 4K signal.** "1920×1080" in the default
  list is 4K scaled, so it is capped by the adapter too. Turn on **Show all
  resolutions** and choose the *low resolution* 1920×1080 or 2560×1440 to get
  120/144 Hz through an HDMI 2.0 adapter.
- **Docks don't help with this card either.** A dock rated for 4K240 still went
  no higher than 4K60 into the ezcap401 (see the table above). The card's EDID
  advertises HDMI 2.1 FRL but not DSC compression, which such docks rely on for
  their highest modes; and that dock's converter didn't establish FRL with the
  card at any rate.
- With a source that really outputs 4K144 (for example a Windows PC on HDMI 2.1),
  the card captures 3840×2160 @ 144 fps on the Mac once the link is at 10 Gb/s.
  On the USB side, 4K144 is delivered as MJPG.

### Capturing the formats macOS hides (`ezcap-uvc`)

The card offers five video formats over USB. macOS's UVC driver shows apps only
three of them, and MJPEG only at sizes where it beats NV12:

| Format | Largest modes at 10 Gb/s | Visible to macOS apps |
|---|---|---|
| NV12 (4:2:0) | 1080p240, 1440p144, 4K60 | yes, as `420v` |
| YUY2 (4:2:2) | 1080p120, 1440p60, 4K50 | yes, as `yuvs` |
| MJPEG | up to 4K144 | only 3440×1440 and 4K above 60 Hz, decoded to `420v` |
| RGB24 (4:4:4) | 1080p120, 1440p60, 4K30 | no |
| P010 (10-bit 4:2:0) | 1440p120, 4K30 | no |

The card also accepts some rates it doesn't list. At 2560×1440 it takes 120 and
144 fps for YUY2 and RGB24 and sends as many frames as its USB output (about
1 GB/s) allows; 100 fps isn't accepted (it falls back to 30):

| Asked for | Sent | Colour |
|---|---|---|
| NV12 2560×1440 at 144 (listed) | 144 fps | 4:2:0 |
| YUY2 2560×1440 at 144 | 132 fps | 4:2:2 |
| YUY2 2560×1440 at 120 | 120 fps | 4:2:2 |
| RGB24 2560×1440 at 120 | 89 fps | 4:4:4, full colour |

MJPEG doesn't add colour: the card's MJPEG at 2560×1440 is 4:2:0 too, at about
JPEG quality 77, and takes longer per frame over USB than NV12.

Through macOS's driver, uncompressed video also stops at about 505 MB/s
(measured with the card plugged straight into the Mac): 1440p144 NV12 arrives
at 91 fps and 4K60 NV12 at 41 fps. The card itself isn't the limit: read with
`ezcap-uvc`, 4K60 NV12 arrives at the full 60 fps (746 MB/s) and 4K30 RGB24 at
30 fps, and each frame crosses USB at about 1 GB/s with time to spare.

`ezcap-uvc` takes the card from macOS with libusb and talks USB Video Class
itself, so any format and size can be captured. It needs libusb
(`brew install libusb pkg-config`) and root. While it runs, macOS and every app
(including `ezcap-mac`) lose the card; it's handed back when it exits.

```sh
./ezcap-uvc list                                       # every format, size and rate
sudo ./ezcap-uvc capture nv12 3840x2160 60             # 5 s; prints fps, MB/s and USB timing each second
sudo ./ezcap-uvc capture rgb24 2560x1440 60 --dump /tmp/rgb   # also saves the first 3 frames
sudo ./ezcap-uvc capture rgb24 2560x1440 120 --exact    # ask for a rate the card doesn't list
sudo ./ezcap-uvc serve                                  # frame server for an app (see the source)
```

Frames from `--dump` are raw (`.raw`) or JPEG (`.jpg` for MJPEG). RGB24 frames
are laid out like a Windows bitmap: bytes in B, G, R order and the bottom row
first. To view one:
`ffmpeg -f rawvideo -pix_fmt bgr24 -s 3840x2160 -i FILE -vf vflip out.png`.
The first frame or two after starting can be black while the card switches
format. Whether RGB24 carries full 4:4:4 colour detail hasn't been checked yet;
that needs a test pattern with 1-pixel colour detail.

The app uses the same program as its background helper (`serve --launchd`),
and sends the card's vendor commands through it while it owns the card.

`ezcap-uvc` is ported from `tools/uvc_capture.c` in
[elgato-hdr](https://github.com/talkaboutdesign/elgato-hdr) (MIT): the Elgato
4K X uses the same Realtek chip and USB layout. The audio capture is left out.

### Fixing the UVC Multi-Tool crash (Windows)

ezcap's Windows utility, **UVC Multi-Tool**, is used for firmware updates and EDID
presets. It's also how the cause of the Mac problem was found. Many people find it
crashes or won't stay open. The symptoms:

- In a WinPE environment such as Hiren's BootCD PE, an error box:
  *"The exception unknown software exception (0xc06d007e) occurred in the
  application at location 0x00000000754990E2."*
- On normal Windows 10/11 it opens fine **with the card unplugged**, then closes
  without any message **as soon as it finds the card**. The older V3.3.4 in the
  same download also exits without a message.

**Cause:** the tool carries two Realtek DLLs inside its .exe and is meant to
unpack them next to itself when it starts. If that unpack fails, it doesn't notice
until it first talks to the card, and then it crashes. Details are in the deep
dive below.

**Fix:**

1. Extract the two DLLs from the .exe with the script in this repo. It needs
   Python 3 and runs on Windows, macOS or Linux:

   ```
   python3 extract-uvc-dlls.py "UVC Multi-Tool-V3.6.9-20261123.exe"
   ```

   On Windows use `py` instead of `python3` if that's what you have.
2. Check that `RTK_IO_x86.dll` and `RTICE_SDK_x86.dll` are now in the same folder
   as the .exe. If you ran the script on another computer, copy both DLLs next to
   the .exe on the Windows PC.
3. Close OBS and anything else using the card, plug the card in, and start UVC
   Multi-Tool. It now opens and shows the card (`Device0: 32ed-0401`).

Notes:

- **Use a full Windows install, not WinPE.** The Realtek library also needs
  Windows' 32-bit Media Foundation files, which WinPE builds like Hiren's leave out.
- **Windows may show an "Open File – Security Warning"** the first time. The file
  is signed by Shenzhen Forwardvideo Technology Co., Limited. Click **Run**.
- **Leave the two DLLs next to the .exe.** Without them it crashes again.
- **Check before flashing.** In this case the Firmware tab showed the card already
  had the version being offered (`2422.02.02.01`). ezcap's own note says not to
  update a card that's working.

The EDID screen is in Chinese:

| On screen | Meaning |
|---|---|
| 提示：设置 EDID 或修改名称前，请先关闭 OBS 等采集 | Close OBS and other capture software before changing the EDID or the name |
| 修改显示器名称 | Change the monitor name your source device sees |
| 确定 / 取消 | OK / Cancel |

---

## Deep dive

This started as "the firmware updater crashes" and ended as "the Mac link speed is
a firmware setting". Below is what was found, in order, with what was observed
and what was inferred kept separate.

### 1. The symptom: 5 Gb/s on macOS

On an M5 Max MacBook Pro, System Information showed the ezcap401 at **5 Gb/s**. The
card is USB 3.2 Gen 2 (10 Gb/s), and ezcap's own FAQ says 4K144 capture needs
a 10 Gb/s connection.

Linux has the same problem. [Bugzilla 221216](https://bugzilla.kernel.org/show_bug.cgi?id=221216)
reports that `32ed:0401` hangs when the host asks for its **BOS descriptor** at
SuperSpeed Plus. The kernel logs `unable to get BOS descriptor or descriptor too
short`, and the card falls back to 5 Gb/s. The Linux fix is a host-side quirk,
`USB_QUIRK_NO_BOS`: the kernel simply doesn't ask. The same quirk exists for the
Elgato 4K X, ASUS TUF 4K Pro, AVerMedia GC553G2 and UGREEN 35871. macOS has no
equivalent switch, so the fix has to come from the card's side.

Elgato ships a "USB 10Gbps" toggle for the 4K X on Mac in its own software. That
hinted at a setting inside the card. This project found the ezcap401's equivalent.
That the two are the same mechanism is a guess, not something confirmed.

### 2. The firmware updater crashes (Windows side)

The first plan was to update the firmware with ezcap's **UVC Multi-Tool**
(`UVC Multi-Tool-V3.6.9-20261123.exe`, 9,709,880 bytes). It crashed in Hiren's
BootCD PE x64, and on full Windows 11 Pro it closed without any message.

**What Windows recorded.** Event Viewer runs elevated, and the WER report files
under `C:\ProgramData\Microsoft\Windows\WER\ReportArchive` are admin-only.
Reliability Monitor (Control Panel → Security and Maintenance → Maintenance →
View reliability history) shows the same data without admin rights. Dozens of
"UVC Multi-Tool – Stopped working" entries all looked like this:

| Field | Value |
|---|---|
| Problem event | `APPCRASH` |
| Application version | `3.6.0.0` |
| Fault module | `KERNELBASE.dll` `10.0.26100.9444` |
| Exception code | `c06d007e` |
| Exception offset | `0016aed4` |
| OS version | `10.0.26200.2.0.0.256.48` |

`0xC06D007E` is the Visual C++ delay-load "module not found" exception, raised
with `RaiseException` inside `KERNELBASE.dll`. The crash address in the WinPE
dialog (`0x754990E2`) is in the 32-bit range, which fits a 32-bit program.

**Ruled out:** Smart App Control and SmartScreen ("Check apps and files") were
off, Windows Security's Protection history showed no blocks, and the tool doesn't
request admin rights (`requestedExecutionLevel asInvoker`).

**How the tool loads its Realtek code**, found by disassembling the .exe:

1. It's a 32-bit, statically linked MFC program, signed by Shenzhen Forwardvideo
   Technology Co., Limited.
2. It **delay-loads** `RTICE_SDK_x86.dll`. Nothing is resolved at startup; the
   first call into the SDK triggers the load. The first SDK call happens when a
   card is detected, so the tool runs without the card and crashes once one appears.
3. Both Realtek DLLs are **embedded as resources** of type `"DLL"`:

   | Resource ID | File | Size | SHA-256 |
   |---|---|---|---|
   | `0x97` | `RTK_IO_x86.dll` (transport) | 5,820,416 | `0c0bd80ec6905c49448f3fe4b8fddff32d7fb8f7fb57e10dbb9002688deb359a` |
   | `0x99` | `RTICE_SDK_x86.dll` (API) | 193,536 | `3fea44034f9f8b0cf00fc996a330b361fb6bbab3a2a169377eb7d59b3d806715` |

   Resource `0x9F` is a 130-byte blob that isn't a DLL. The hashes are for V3.6.9-20261123.
4. At startup the tool calls `PathFileExistsW` for each DLL. If a DLL is missing,
   it `FindResourceW`s it and writes it with `CreateFileW(GENERIC_WRITE,
   CREATE_ALWAYS)` using the **bare file name**, so it lands in the *current
   directory*. It then calls `SetDllDirectoryW("")` and `LoadLibraryW` on both
   names, ignoring every return value.
5. `RTK_IO_x86.dll` is a MinGW/Qt build and imports **Media Foundation**
   (`MF.dll`, `MFPlat.DLL`, `MFReadWrite.dll`) besides the usual system DLLs.
   `RTICE_SDK_x86.dll` imports `RTK_IO_x86.dll`.

So the crash happens when either the unpack or the load fails:

- **WinPE:** no 32-bit Media Foundation, so `RTK_IO_x86.dll` and then
  `RTICE_SDK_x86.dll` can't load.
- **Full Windows 11:** the DLLs never appeared next to the .exe, so the unpack
  failed. Copies of the same files written into the folder from outside stayed
  put, so nothing was deleting them, and the exact reason the tool's own write
  failed wasn't found. Once the files were there, the tool skipped the unpack,
  loaded them, and worked with the card connected.

**Fix:** put both DLLs next to the .exe (`extract-uvc-dlls.py` does this). The
Firmware tab then showed the card already had the version being offered
(`2422.02.02.01`), so a firmware update was never going to change the Mac link
speed. The tool also showed the card *could* receive 3840×2160 @ 143.99 Hz
(YUV444, 10-bit) from a Windows source, which ruled out the card's input and EDID.

### 3. The firmware image

`ezcap401_2422_8EC9E032_20260625.img` is a `DTUPIMG` container. The header is
followed by 0x80-byte section entries, each holding a name, offset, size and a
32-byte value (probably a hash):

| Section | Contents |
|---|---|
| `fw` (2.2 MB) | Main code. **Encrypted** (entropy 7.97, no repeated blocks other than `0xFF` padding, doesn't decompress). |
| `SQE*Tbl` | Picture/colour tables |
| `No_Signal`, `Not_Support`, `HDCP_*` | JPEG splash screens |
| `SW_CFG`, `USER_DEFAULT`, `EM_MAP` | Configuration |
| `USB_DT_SSP` / `USB_DT_SS` / `USB_DT_HS` | Plain USB descriptor sets for 10 Gb/s, 5 Gb/s and USB 2, each starting `USBD` with speed tags `03`/`02`/`01` |
| `USB_INFO` | VID/PID and strings. Same `32ED:0401` at every speed |
| `EDID_Flash` | Seven EDIDs: `Default` plus the presets offered in UVC Multi-Tool (1080p120/144/165/240, 1440p120/144) |
| `CUSTOMER_VER` | `2422.02.02.01.250618.NKOV.EC4010001` |

None of the descriptor sets contains a BOS descriptor, so the firmware code
builds it at runtime. The code is encrypted, so the BOS bug can't be patched in
the image.

### 4. The control channel

Both vendor DLLs (`RTICE_SDK_x86.dll`, the API, and `RTK_IO_x86.dll`, the
transport) talk to the card through a **UVC extension unit** via
`IKsControl::KsProperty`:

- GUID `{961073c7-49f7-44f2-ab42-e940405940c2}`. On the ezcap401 this is unit
  **ID 4** on VideoControl interface 0, with 17 controls.
- **Selector 2**: 16-bit length register.
- **Selector 1**: data buffer. Its `GET_LEN` follows the value last written to
  selector 2.
- Selectors 3 (150 bytes) and 4 (525 bytes) also exist but aren't used here.

macOS lets a normal user-space program send these class requests to endpoint 0
with `IOUSBDeviceInterface::DeviceRequestTO`, so no driver or entitlement is needed.

### 5. Packet format

Each command is one packet written to selector 1, after its length is written to
selector 2. The reply is read the same way.

```
request   [hdr] [L] [00] [00] [u32 cmd, LE] [payload ...] [sum]
          hdr = flag - 0x60: 0xA1 for normal commands, 0xA0 for 0x67
          L   = number of bytes after L (2 + 4 + payload). If 4 + payload is over
                0x7E, the length is two bytes instead:
                [0x80 | n>>8] [n & 0xFF] [00], with n = 1 + 4 + payload
          sum = makes all bytes add up to 0 (mod 256)

reply     [hdr] [L] [00] [00] [u32 value] [sum]                         short
          [hdr] [0x80 | Lhi] [Llo] [00] [u32 count] [count bytes] [sum] long
          [hdr] [00] [sum]                                              acknowledgement
```

Examples captured from the card:

```
get force speed   a1 06 00 00 8d 00 00 00 cc
  -> reply        a1 80 85 00 01 00 00 00 00 ...        (1 byte: 00 = auto)
set force speed 3 a1 0e 00 00 8e 00 00 00 01 00 00 00 03 00 00 00 bf
  -> reply        a1 00 5f                               (acknowledged)
protocol check    a0 06 00 00 67 00 00 00 f3
  -> reply        a0 06 00 00 02 00 00 00 58             (version 2)
```

A packet sent without the header and checksum doesn't crash anything. If the
first byte has its top bit set, the card answers with a short error packet whose
header is the inverse of that byte, for example `72 01 02 8b` for a bare `8d`.

### 6. Commands

From `RTICE_SDK_x86.dll`. All commands go through `rtk_sendATCommand(cmd, in, out, inlen, flag)`.

| Cmd | SDK function | Payload | Reply on ezcap401 |
|---|---|---|---|
| `0x67` | protocol check (flag 0) | none | `2` |
| `0x17` | `AT_USB_Get_VendorID` | none | `ED 32` |
| `0x19` | `AT_USB_Get_ProductID` | none | `01 04` |
| `0x50` | `AT_USB_Get_SerialNum` | not checked | not tested |
| `0x5F` | `AT_USB_Get_iManufacturer` | not checked | not tested |
| `0x40` | `AT_USB_Get_Host_Protocol` | none | `0` USB 2, `1` 5 Gb/s, `2` 10 Gb/s |
| `0x4C` | `AT_USB_Get_PowerStatus` | none | not tested |
| `0x6E` | `AT_USB_Get_VID_PID_By_Speed` | none | `32ED:0401` ×3 |
| `0x8C` | `AT_USB_Get_Link_State_Count` | none | `0` |
| `0x8D` | `AT_USB_Get_Force_Speed` | none | 1 byte |
| `0x8E` | `AT_USB_Set_Force_Speed` | `u32 1, u32 speed` | acknowledgement |
| `0x54` | `AT_EDID_Flash_Get_table` | `u16 offset, u16 count` (≤ 0x80); offset = table × 0x200 + chunk × 0x80 | EDID bytes |
| `0x55` | `AT_EDID_Flash_Set_Default_table` | 1 byte: table index | acknowledgement |
| `0x56` | `AT_EDID_Flash_Get_Default_table` | none | active table index |
| `0x57` | `AT_EDID_DDC_Set_RX_table` | `u8 last, u8 0, u16 chunk_len, u16 total_len, chunk` (chunks of 0x80, no offset field; total a multiple of 32) | acknowledgement |
| `0x58` | `AT_EDID_DDC_Get_RX_table` | `u8 last, u8 0, u16 chunk_len, u16 total_len` | EDID bytes |
| `0x6F` | `AT_HdmiRX_Set_HPD` | 1 byte: 0 = low, 1 = high (as used here) | acknowledgement |
| `0x36` | `AT_HdmiRX_Get_Cable_Connect` | none | not tested |
| `0x4D` / `0x4E` | `AT_EDID_Set/Get_EDID_mode` | `u32 mode` / none | meaning not known; `edid-get` prints the raw value |

`AT_EDID_Flash_Set_table` (writing a table into flash) is not a single command: the
SDK reads all seven tables, patches one and rewrites the whole `0xE00`-byte area
through `rtk_burnEDID`. This tool doesn't implement it.

### 7. Where it is in the vendor code

For anyone continuing this work, these addresses are in the copies of the DLLs
embedded in UVC Multi-Tool V3.6.9-20261123. Image bases: `RTK_IO_x86.dll`
`0x6B340000`, `RTICE_SDK_x86.dll` `0x10000000`.

| Address | What |
|---|---|
| RTK_IO `0x6b407e10` | `KsProperty` wrapper: `KSP_NODE` with node 3, selector, flags |
| RTK_IO `0x6b408630` / `0x6b408160` | extension unit write (sel2 then sel1) / read |
| RTK_IO `0x6b4413e0` | `CIoInstance` AT command entry (`CUVCExtensionPort` path) |
| RTK_IO `0x6b437cf0` | protocol-object factory, chosen by chip ID |
| RTK_IO `0x6b38bc20` | packet builder (header, length, payload) |
| RTK_IO `0x6b3643f0` | checksum: sum of bytes, negated |
| RTK_IO `0x6b3928a0` | transport, retry and timeout loop |
| RTICE_SDK `0x100062a0` / `0x10006360` | `AT_USB_Get_Force_Speed` / `AT_USB_Set_Force_Speed` |

The vendor DLLs aren't included in this repository.

### 8. What happened when the setting was changed

1. `set-speed 2`: the card acknowledged, reconnected straight away at **USB 2**,
   and stayed at USB 2 after a physical replug. Host protocol read `0`.
2. `set-speed 3`: the card acknowledged and reconnected at **10 Gb/s**
   (`UsbLinkSpeed 10000000000`). Host protocol read `2`. It stayed at 10 Gb/s
   across replugs.
3. With a 4K144 HDMI source, the Mac then captured 3840×2160 at about 144 fps.

The force-speed setting avoids the BOS-related fallback on macOS. The exact reason
isn't known, because the firmware code is encrypted.

---

## Building from source

```sh
clang -Wall -O2 -o ezcap-mac ezcap-mac.c -framework IOKit -framework CoreFoundation
```

One C file, no dependencies beyond the macOS SDK.

## Troubleshooting

- **`ezcap401 (32ED:0401) not found`**: plug the card in directly, not through a
  hub. Check System Information → USB.
- **`no reply` / `GET length failed`**: quit OBS or other capture apps and try
  again. Right after `set-speed`, the card is reconnecting, which is expected.
- **Stuck at USB 2 after a change**: `./ezcap-mac set-speed 0 --yes` works over
  USB 2 as well.
- **Other ezcap or Realtek-based cards**: the extension unit GUID is Realtek's,
  but the VID/PID in the tool is fixed to `32ED:0401`. Try `status` and `probe`
  before anything that writes.

## Credits

- Linux kernel bug 221216 and the `USB_QUIRK_NO_BOS` patches, which pointed at
  the BOS descriptor.
- ezcap and Realtek for the hardware and SDK this interoperates with.
  Trademarks belong to their owners.
