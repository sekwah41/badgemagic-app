## Badge Data Format for BLE

### Connection Information

#### OEM Firmware

The pixel data is transferred to the badge via BLE. The OEM firmware advertises
the name 'LSLED' and a 16-bit vendor-specific service/characteristic pair:

- Service-UUID: 0xFEE0 (128-bit equivalent:
  0000fee0-0000-1000-8000-00805f9b34fb)
- Characteristic: 0xFEE1 (128-bit equivalent:
  0000fee1-0000-1000-8000-00805f9b34fb)

The characteristic of the OEM firmware has Read/Write/Notify properties. It
accepts 16 byte long data packets on writing. Its Read/Notify behavior is
currently unknown and needs to be investigated.

#### Open Firmware

This open firmware advertises the service/characteristic pair 0xFEE0/0xFEE1 in
the same way as the OEM firmware and uses the name "LED Badge Magic" which can
be renamed via the [next-gen profile](#next-gen-profile). The characteristic
0xFEE1, marked as the legacy profile, is write-only. Read/Notify functionality
will be supported once its behavior is fully understood.

An additional custom profile has been implemented, enabling more remote features
and configuration over the BLE connection, see the [next-gen
profile](#next-gen-profile) for details.

### Data Format (Legacy)

The badge supports up to 8 bitmaps which can have various features enabled.

| offset    | byte-size | format       | name       | description  |
| --------- | --------- | ------------ | ---------- | ------------ |
| 00h       | 6         | uint8[6]     | header     | "wang\0\0" - magic number to indicate a new data frame begin |
| 06h       | 1         | uint8        | flash      | bitfield describing which of the 8 bitmaps are flashing |
| 07h       | 1         | uint8        | marquee    | bitfield describing which of the 8 bitmaps feature an animated border |
| 08h       | 8         | uint8[8]     | modes      | speed+mode for each of the 8 bitmaps. See below. |
| 10h       | 16        | uint16[8]    | sizes      | count of 8 pixel wide chunks for each bitmap (Big endian) |
| 20h       | 6         | uint8[6]     | padding    | 6 bytes zeroes of padding
| 26h       | 6         | uint8[6]     | timestamp  | one byte each for (year % 256), month, day, hour, minute, second. Purpose unclear.
| 2Ch       | 4         | uint8[4]     | padding    | 4 bytes zeroes of padding
| 30h       | 16        | uint8[16]    | separator  | zeroes to separate header from bitmap data |
| 40h       | 11*N      | uint8[11\*N] | bitmapdata | image data for all bitmaps. Each bitmap consists of a number of 11 byte chunks describing an 8x11 bitmap, each byte describes 8 pixels, starting with the most significant bit. The number of chunks is listed in the "sizes" fields above, N = sum(sizes). |
| 40h+11*N  | ?         | uint8[?]     | padding    | the last 16-byte block of bitmap data is padded with zeroes if necessary. |

Because the characteristic data value is fixed at 16 bytes, it only be able to
receive 16 bytes once each time, so the big fat data frame will be split into
16-byte chunks and will be sent out in sequence. For example, 16 bytes from
offset 00h-0Fh will be sent first, followed by the next 16 bytes from offset
10h-1Fh, and so on. For the last 16-byte of bitmap data, there would be some
cases, where some last bytes were not used, these should be filled with zeros.

#### Modes

The "mode" bytes are a combination of two 4 bit values. The high nibble describes the animation speed in the range from 0 (slowest) to 7 (highest). The low nibble describes the animation to use:

| mode | animation         |
|------|-------------------|
| 0x00 | scroll leftwards  |
| 0x01 | scroll rightwards |
| 0x02 | scroll up         |
| 0x03 | scroll down       |
| 0x04 | fixed             |
| 0x05 | "animation"       |
| 0x06 | "snowflake"       |
| 0x07 | "picture"         |
| 0x08 | "laser"           |

#### Authentication (Optional)

By default, BLE security is disabled (`SECURITY` -> `DISABLE` in the badge menu) and legacy data frames starting with `wang` are accepted directly without requiring a PIN, preserving full compatibility with the OEM protocol.

When BLE security is enabled (`SECURITY` -> `ENABLE`), a 4-digit PIN is displayed on the badge upon entering `BT-PAIRING` mode. Clients must write this 4-digit PIN (as ASCII characters padded with zeros to 16 bytes) to `0xFEE1` before sending data frames; unauthenticated `wang` packets are rejected with `ATT_ERR_UNLIKELY` (`0x0E`). Authorization remains active for the duration of the BLE connection and resets upon disconnect. See [BLE Security](src/BLEsecurity.md) for full details.

### Next-Gen profile

 16-bit Service/characteristic:

- Service-UUID: 0xF055 (128-bit equivalent:
  0000f055-0000-1000-8000-00805f9b34fb)
- Characteristic: 0xF057 (128-bit equivalent:
  0000f057-0000-1000-8000-00805f9b34fb)
  - Write property: to receive controls and configs
- Characteristic: 0xF056 (128-bit equivalent:
  0000f056-0000-1000-8000-00805f9b34fb)
  - Notify property: to return error codes
  - Read property: to be implemented
- Characteristic: 0xF05D (128-bit equivalent:
  0000f05d-0000-1000-8000-00805f9b34fb)
  - Read property: returns the six bytes from `GetMACAddress()` in the same
    order used to configure the controller address.
- Characteristic: 0xF05E (128-bit equivalent:
  0000f05e-0000-1000-8000-00805f9b34fb)
  - Read property: peer-playback state, session ID, controller clock, and
    start clock or current playback position. Values are little-endian.

##### Peer-synchronized playback

Indexed command `0x0D` configures one saved-upload session with the following
13-byte request: command, 4-byte little-endian session ID, group size (2-4),
role (`1` for leader or `2` for follower), and six-byte leader address. A
leader sends its own address; each follower sends the leader's address. Command
`0x0E` starts discovery for the configured session and takes the command plus
the four-byte session ID.

The leader accepts follower connections until `group size - 1` peers are
connected. Characteristic `0xF05E` returns 13 bytes: state (`1` waiting, `2`
scheduled, `3` failed, `4` playing), session ID, the current BLE clock, and
the start clock. In state `4`, the final field instead gives the position
within the animation loop in BLE clock ticks. Followers poll it every two
seconds during playback and adjust their frame timing.

If the full group does not join within 30 seconds on the first attempt, it
does not start. After the phone hands off the group, each badge saves its
role and session alongside the animation. On reboot, a follower can rejoin
the leader's current playback. A rebooted leader waits for its followers
and schedules a fresh start. Update all badges and save the animation to
the group once to enable recovery.

#### Protocol

The next-gen characteristic accepts messages of varying lengths (0 to 512
bytes). The first byte represents the function/command code, while the remaining
bytes contain parameters for the corresponding function/command.

![next-gen message format](/assets/ng-protocol.svg)

Supported functions/commands:

- power_setting
- streaming_setting
- stream_bitmap
- ble_setting
- flash_splash_screen
- save_cfg
- load_fallback_cfg
- Miscellaneous configs

The client app should enable notifications for the characteristic to receive the
returned error code (e.g., by using setCharacteristicNotification() on Android).

##### power_setting

Function/Command code: `0x01`.

Parameters:

- Power off: `0x00`.
- Enable resetting after uploading is done: `[0x01, 0x00]`. Note: call
  the [save_cfg](#save_cfg) command to save this config.
- Disable resetting after uploading is done: `[0x01, 0x01]`. Note: call
  the [save_cfg](#save_cfg) command to save this config.
- Power off: `0x02`.

Returns:

- Parameters out of range: `0xff`.
- Success: `0x00`.

##### streaming_setting

Function/Command code: `0x02`.

Parameters:

- Enter streaming mode `0x00`. This command stops all animations, clears the
  screen, and switches the device to streaming mode.
- Leave streaming mode `0x01`. This command resumes all normal operations.

Returns:

- Parameters out of range: `0xff`.
- Success: `0x00`.

##### stream_bitmap

Function/Command code: `0x03`.

Parameters:

- Array of bitmap in word (16-bit). Each word represents a column. The
  least-significant bit of each word represents the top pixel of each column.
  The length of the word array must be less than the number of columns on the
  screen; otherwise, any overflow pixels will be ignored.

Returns:

- Parameters out of range or streaming not enabled: `0xff`.
- Success: `0x00`.

##### ble_setting

Function/Command code: `0x04`.

Parameters:

- Disable always-on BLE: `[0x00, 0x00]`. Note: Call the save_cfg command to save
  this configuration.
- Enable always-on BLE: `[0x00, 0x01]`. Note: Call the save_cfg command to save
  this configuration.
- Change BLE device name: `[0x01, "This is name"]`. The name must be less than
  or equal to 20 characters. Note: Call the save_cfg command to save this
  configuration.

Returns:

- Parameters out of range: `0xff`.
- Success: `0x00`.

##### flash_splash_screen

Function/Command code: `0x05`.

Parameters:

- The first byte describes the width of the image.
- The second byte describes the height of the image.
- The third byte describes the frame height that will be displayed on the
  screen.
- The rest are pixel content in `xbm` format.

Returns:

- Parameters out of range: `0xff`.
- The width is larger than the maximum allowed (currently 48 pixels): `0xff`.
- The height is larger than the maximum allowed (currently 44 pixels): `0xfe`.
- Message length is not matched (currently 44 pixels): `0xfd`.
- Missing pixel contents: `0xfc`.
- Success: `0x00`.

##### save_cfg

Save configs to flash.

Command code: `0x06`.

Returns:

- Parameters out of range: `0xff`.
- Flash writing error: `0x01`.
- Success: `0x00`.

##### load_fallback_cfg

Load firmware default configuration. Note: call the [save_cfg](#save_cfg)
command to save this config.

Function/Command code: `0x07`.

Returns:

- Success: `0x00`.

##### Miscellaneous configs

Function/Command code: `0x08`.

Parameters:

- Adjust splash screen speed: `[0x00, speed_ms]`. `speed_ms` (16-bit) is the delay of each frame in milliseconds and must not be lower than 10 ms.
- Adjust LED brightness: `[0x01, brightness_level]`. `brightness_level` has a value from 0 to 3.

Returns:

- Parameters out of range: `0xff`.
- `speed_ms` or `brightness_level` is out of allowed range: `0x02`.
- Success: `0x00`.

#### Example

There were some examples created for a better understanding of this next-gen protocol. This requires expect and bluez to be installed.

Put the badge in Bluetooth mode, or enable the always-on BLE. Identify the badge’s MAC address. Put it in the script. Then, in the project root directory, for example, run `./example/streaming.sh` to test the streaming feature.

### Indexed stored animations

Custom firmware exposes the write-with-response characteristic `0xF058`
under service `0xF055` when indexed uploads are supported. It uses the same
PIN authorization as the legacy receiver if that setting is enabled.

The flash image starts with a 20-byte header. All integers are little-endian.
The header contains the four bytes `BMI1`, then four 16-bit integers for
timeline frame count, unique frame count, frame duration in milliseconds, and
bytes per frame (61). Two 32-bit integers give the payload size and its CRC-32
(ISO-HDLC). The payload contains the unique 44 × 11 images in row-major bit
order, most significant bit first, followed by one 16-bit dictionary index
per timeline frame. The final four bits of each image are padding. The entire
image must fit below EEPROM offset `0x7000`.

Each write is acknowledged by ATT. An error stops the transfer.

| Byte 0 | Remaining bytes | Action |
| --- | --- | --- |
| 1 | Header bytes 4–19 | Begin and invalidate the previous stored message |
| 2 | 16-bit payload offset, then 1–16 data bytes | Append at the next expected offset |
| 3 | None | Verify the persisted payload and every timeline reference |
| 4 | None | Commit the header marker and schedule playback |
| 5 | None | Cancel the pending upload |

Stage and verify both badges before committing either. A failed transfer can
be retried from byte zero. An uncommitted animation is ignored on restart.

#### BMI2 storage and XOR compression

Read `0xF059` for the BMI1 capacity or `0xF05A` for the BMI2 capacity.
Both return a four-byte little-endian count including the header. Discovery
of `0xF05A` indicates BMI2 support. Write both versions through `0xF058`.

| BMI2 opcode | Remaining bytes |
| --- | --- |
| 6 | Header bytes 4–19 |
| 7 | 32-bit little-endian payload offset, then 1–15 data bytes |
| 3, 4, 5 | Same verify, commit, and cancel commands as BMI1 |

BMI2 uses the same header fields and CRC as BMI1, with magic `BMI2`.
A frame size of 61 selects the existing packed dictionary and timeline layout.
A frame size of zero selects an XOR dictionary. Its payload is:

1. One 32-bit offset per unique frame, plus a final end offset. These are
   relative to the start of the dictionary records.
2. The dictionary records. A 61-byte record is a full frame. Shorter records
   contain the XOR against the preceding dictionary frame. Each token gives
   a run length in the low seven bits plus one. The high bit selects a run
   of literal XOR bytes following the token. Clear selects a run of zeroes.
   Every delta expands to exactly 61 bytes. Every sixteenth dictionary entry
   starting with entry zero is a full frame.
3. The timeline of 16-bit dictionary references, in display order.

A standalone build stores BMI2 in code flash from the first 4 KiB boundary
after the firmware load image to the end of code flash. OTA slot builds store
BMI2 in the existing data-flash region. Updating standalone firmware can
move or overwrite the BMI2 region. Keep the animation source for re-upload.

#### BMI3 brightness levels

Read `0xF05B` for the four-byte little-endian BMI3 capacity, including the
header. Discovery of that characteristic indicates support for 2- and 3-bit
brightness. Use opcode 8 to begin BMI3. Append, verify, commit, and cancel use
the same opcodes and packet lengths as BMI2.

The header uses magic `BMI3`. The frame-size field is 122 for 2-bit brightness
or 183 for 3-bit brightness. Bit 15 of that field selects XOR compression.
Each image is made of 61-byte bit planes in order from least significant to
most significant. Within each plane, keep the same row-major pixel and padding
order as BMI2. The scan driver maps pixel levels through a gamma 3.0 curve
within the column's brightness window.

For XOR records, the length of a full frame is the frame-size field with bit
15 cleared. Shorter records use the BMI2 run format and expand to that many
bytes. Runs are limited to 128 bytes per token. The offset table, full-frame
checkpoints and timeline are shared with BMI2.

#### Sequential group upload sessions

Discovery of readable characteristic `0xF05C` under service `0xF055` indicates
session protocol version 1. Its 20-byte value uses little-endian integers and
the same PIN authorization as indexed writes.

| Offset | Size | Value |
| --- | --- | --- |
| 0 | 1 | Protocol version, currently 1 |
| 1 | 1 | Flags, receiving=1, validated=2, saved in session=4, restart pending=8, finished=16 |
| 2 | 2 | Reserved, zero |
| 4 | 4 | Current TMOS clock, in 625 microsecond ticks |
| 8 | 4 | Upload session ID |
| 12 | 4 | Last accepted restart ID |
| 16 | 4 | Last accepted restart deadline in local clock ticks |

Additional commands are written with response to `0xF058`.

| Opcode | Remaining bytes | Action |
| --- | --- | --- |
| 9 | Nonzero 32-bit session ID | Open a session and keep Bluetooth available |
| 10 | Session ID | Commit validated data and start playing while connected |
| 11 | Session ID, nonzero 32-bit restart ID, 32-bit local deadline | Restart saved playback at the deadline |
| 12 | Session ID, final restart ID | Signal all-ready and allow Bluetooth shutdown |

Open the same fresh session on every badge, then upload, validate and commit
each badge in selection order. After every commit, schedule a restart of all
completed badges. Restart deadlines must be 50 milliseconds to 10 seconds
ahead, using unsigned 32-bit clock wrap. Restart IDs increase within a session.
Clock reads can estimate the offset from a shared phone clock. Task delays
are accounted for in the animation timeline after the requested deadline.

Verify every badge's saved state, session ID, restart ID, deadline and cleared
restart-pending flag after the final restart. Only then send opcode 12 to each
badge. It suppresses advertising and disconnects after 500 milliseconds to
allow the response through. Opcode 10 keeps Bluetooth available. The original
opcode 4 still commits and schedules Bluetooth shutdown for older callers.

Repeated session commits, identical restarts and finish commands are safe.
Opening a different session clears session readiness. Session state is volatile
and animation data remains persistent. Cancellation discards staging state and
keeps previously committed animations. An interrupted badge upload must be
retried from byte zero. A failure during finish can leave a subset of badges
with Bluetooth disabled, so clients must report the affected badge and let the
user reenable Bluetooth before retrying.

### USB software ISP entry

Normal firmware exposes device-recipient vendor request `0x52` on endpoint 0,
with `wValue=0x424D` and `wIndex=0x4953`:

- `bmRequestType=0xC0`, `wLength=16` queries support without changing state.
  The reply is `BMISP`, version byte `1`, flags byte `1`, reserved byte `0`,
  then the eight application-ID bytes from `GET_UNIQUE_ID()`. This ID differs
  from the configuration UID printed by `wchisp`; match the physical USB port
  across reboot, then use the ISP UID during flashing.
  Flag 1 means entry clears the first 4 KiB of code flash.
- `bmRequestType=0x40`, `wLength=0` acknowledges and queues ISP entry for
  100 ms later. Other request fields or lengths are rejected.

The deferred task executes from RAM, erases the first code block, and performs
the CH58x software boot reset sequence. This requires a subsequent firmware
flash; it does not erase saved animation data or chip configuration. The PC
must prepare the replacement image before requesting entry. Older firmware
requires manual ISP entry once to install this support.

#### USB MIDI animation upload

The USB configuration exposes one MIDI 1.0 cable on bulk endpoint 5.
Badge Magic SysEx messages use `F0 7D 42 4D 01`, then a 7-bit-packed body,
then `F7`. Each group is a high-bit mask followed by up to seven low
7-bit bytes. The body starts with a four-byte little-endian request token and
one opcode, and ends with a CRC-8 (polynomial 0x07, initial value zero).
Replies repeat the token and opcode, followed by a status byte (zero on
success), optional result data, and CRC. Only one request is in flight.

| Opcode | Request fields after opcode | Successful result |
| --- | --- | --- |
| 1 | none | MAC (6), indexed capacity (4), version bitmask (1), maximum chunk (2) |
| 2 | session (4), indexed version (1), header without magic (16), group size (1), role (1), leader MAC (6) | none |
| 3 | session (4), document payload offset (4), up to 1024 bytes | next payload offset (4) |
| 4 | session (4) | validated, saved, awaiting Bluetooth handoff |
| 5 | session (4) | transfer canceled |

USB disconnect/reset or ten seconds without a valid command clears an
unfinished upload. The flash writer shares the existing indexed animation
storage. Starting a new upload can replace the previous stored animation.
For a saved USB session, indexed BLE command `0x0F` registers a single MAC
using session (4), zero-based panel slot (1), and MAC (6). Send the entire
ordered roster to each badge before sending the existing `0x0E` start commands,
followers first. The leader checks the link's MAC and a four-byte session ID
written by each follower to `0xF05E` before counting it as ready. The existing
USB ISP vendor request and Bluetooth-only upload use their existing commands.
