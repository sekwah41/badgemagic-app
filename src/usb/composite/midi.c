#include <string.h>
#include "CH58x_common.h"
#include "CH58xBLE_LIB.h"
#include "../utils.h"
#include "../usb.h"
#include "../../ble/setup.h"
#include "../../indexed.h"
#include "../../peer_sync.h"
#include "../../util/crc.h"

#define MIDI_EP 5
#define MIDI_CHUNK 1024
#define MIDI_BUFFER (MIDI_CHUNK + 14)
#define MIDI_IDLE_TICKS 16000u

/* AudioControl interface 2 and MIDIStreaming interface 3, one virtual cable. */
static const uint8_t descriptors[] = {
	9, 4, 2, 0, 0, 1, 1, 0, 0,
	9, 0x24, 1, 0, 1, 9, 0, 1, 3,
	9, 4, 3, 0, 2, 1, 3, 0, 0,
	7, 0x24, 1, 0, 1, 65, 0,
	6, 0x24, 2, 1, 1, 0,
	6, 0x24, 2, 2, 2, 0,
	9, 0x24, 3, 1, 3, 1, 2, 1, 0,
	9, 0x24, 3, 2, 4, 1, 1, 1, 0,
	9, 5, MIDI_EP, 2, 64, 0, 0, 0, 0,
	5, 0x25, 1, 1, 1,
	9, 5, 0x80 | MIDI_EP, 2, 64, 0, 0, 0, 0,
	5, 0x25, 1, 1, 3,
};
static const uint8_t prefix[] = {0xf0, 0x7d, 0x42, 0x4d, 1};
static uint8_t dma[128] __attribute__((aligned(4)));
static uint8_t receive[MIDI_BUFFER];
static volatile uint8_t rx_length, tx_busy, reset_pending;
static uint16_t length, prefix_pos;
static uint8_t mask, group_pos, in_message;
static uint32_t upload_session, last_activity;

static uint32_t get32(const uint8_t *src)
{
	return BUILD_UINT32(src[0], src[1], src[2], src[3]);
}

static void put32(uint8_t *dest, uint32_t value)
{
	for (unsigned i = 0; i < 4; i++)
		dest[i] = value >> (8 * i);
}

static void reply(uint8_t *data, unsigned count)
{
	/* A complete response fits in one 64-byte USB packet. */
	uint8_t message[40];
	unsigned used = sizeof(prefix);
	memcpy(message, prefix, used);
	data[count] = crc_cal(data, count);
	count++;
	for (unsigned pos = 0; pos < count;) {
		unsigned mask_at = used++;
		message[mask_at] = 0;
		for (unsigned bit = 0; bit < 7 && pos < count; bit++, pos++) {
			message[mask_at] |= (data[pos] >> 7) << bit;
			message[used++] = data[pos] & 0x7f;
		}
	}
	message[used++] = 0xf7;
	unsigned packet = 0;
	for (unsigned pos = 0; pos < used;) {
		unsigned n = MIN(3, used - pos);
		dma[64 + packet++] = used - pos > 3 ? 4 : 4 + n;
		for (unsigned i = 0; i < 3; i++)
			dma[64 + packet++] = i < n ? message[pos + i] : 0;
		pos += n;
	}
	R8_UEP5_T_LEN = packet;
	tx_busy = 1;
	R8_UEP5_CTRL = (R8_UEP5_CTRL & ~MASK_UEP_T_RES) | UEP_T_RES_ACK;
}

static void abort_upload(void)
{
	if (upload_session) {
		indexed_usb_abort();
		upload_session = 0;
	}
}

static void command(void)
{
	if (length < 6 || crc_cal(receive, length - 1) != receive[length - 1] || tx_busy)
		return;
	unsigned size = length - 6;
	uint8_t *args = receive + 5;
	uint8_t response[20];
	memcpy(response, receive, 5); // request token and opcode
	response[5] = 1;
	unsigned response_size = 6;
	uint32_t session = size >= 4 ? get32(args) : 0;
	switch (receive[4]) {
	case 1: // Capabilities: MAC, capacity, supported indexed versions, max chunk.
		if (size)
			break;
		ble_get_mac_address(response + 6);
		put32(response + 12, indexed_storage_capacity_v2());
		response[16] = 0x0c;
		response[17] = MIDI_CHUNK & 255;
		response[18] = MIDI_CHUNK >> 8;
		response_size = 19;
		response[5] = 0;
		break;
	case 2: // Session, indexed version, header, size/role, leader address.
		if (size != 29 || !session)
			break;
		abort_upload();
		if (indexed_usb_begin(session, args[4], args + 5, args[21], args[22], args + 23)) {
			upload_session = session;
			response[5] = 0;
		}
		break;
	case 3: // Session, offset, data.
		if (!upload_session || session != upload_session || size <= 8 || size > 8 + MIDI_CHUNK)
			break;
		if (indexed_usb_append(get32(args + 4), args + 8, size - 8)) {
			put32(response + 6, get32(args + 4) + size - 8);
			response_size = 10;
			response[5] = 0;
		}
		break;
	case 4: // Validate and commit, keeping playback idle.
		if (size == 4 && upload_session && session == upload_session && indexed_usb_commit(session)) {
			upload_session = 0;
			response[5] = 0;
		}
		break;
	case 5:
		if (size == 4 && session == upload_session) {
			abort_upload();
			response[5] = 0;
		}
		break;
	case 6: // Read the current peer sync state and BLE results.
		if (!size) {
			peer_sync_diagnostics(response + 6);
			response_size = 19;
			response[5] = 0;
		}
		break;
	}
	last_activity = TMOS_GetSystemClock();
	reply(response, response_size);
}

static void receive_byte(uint8_t byte)
{
	if (byte == 0xf0) {
		in_message = 1;
		prefix_pos = 1;
		length = group_pos = 0;
		return;
	}
	if (!in_message)
		return;
	if (byte == 0xf7) {
		in_message = 0;
		if (prefix_pos == sizeof(prefix) && group_pos != 1)
			command();
		return;
	}
	if (byte >= 0x80) {
		in_message = 0;
		return;
	}
	if (prefix_pos < sizeof(prefix)) {
		if (byte != prefix[prefix_pos++])
			in_message = 0;
		return;
	}
	if (!group_pos) {
		mask = byte;
		group_pos = 1;
	} else if (length < sizeof(receive)) {
		receive[length++] = byte | ((mask & 1) << 7);
		mask >>= 1;
		group_pos = (group_pos + 1) % 8;
	} else {
		in_message = 0;
	}
}

static void midi_endpoint(void)
{
	switch (R8_USB_INT_ST & MASK_UIS_TOKEN) {
	case UIS_TOKEN_OUT:
		if (R8_USB_INT_ST & RB_UIS_TOG_OK) {
			R8_UEP5_CTRL = ((R8_UEP5_CTRL ^ RB_UEP_R_TOG) & ~MASK_UEP_R_RES) | UEP_R_RES_NAK;
			rx_length = R8_USB_RX_LEN;
			if (!rx_length)
				R8_UEP5_CTRL &= ~MASK_UEP_R_RES;
		}
		break;
	case UIS_TOKEN_IN:
		R8_UEP5_CTRL = ((R8_UEP5_CTRL ^ RB_UEP_T_TOG) & ~MASK_UEP_T_RES) | UEP_T_RES_NAK;
		tx_busy = 0;
		break;
	}
}

void usb_midi_reset(void)
{
	rx_length = tx_busy = 0;
	reset_pending = 1;
}

void usb_midi_poll(void)
{
	if (reset_pending) {
		reset_pending = 0;
		in_message = 0;
		abort_upload();
	}
	if (upload_session && TMOS_GetSystemClock() - last_activity > MIDI_IDLE_TICKS)
		abort_upload();
	unsigned count = rx_length;
	if (!count)
		return;
	for (unsigned i = 0; i + 3 < count && i < 64; i += 4) {
		uint8_t cin = dma[i];
		unsigned bytes = cin == 4 ? 3 : cin >= 5 && cin <= 7 ? cin - 4 : 0;
		for (unsigned b = 0; b < bytes; b++)
			receive_byte(dma[i + 1 + b]);
	}
	PFIC_DisableIRQ(USB_IRQn);
	rx_length = 0;
	R8_UEP5_CTRL &= ~MASK_UEP_R_RES;
	PFIC_EnableIRQ(USB_IRQn);
}

void usb_midi_init(void)
{
	for (unsigned pos = 0; pos < sizeof(descriptors); pos += descriptors[pos])
		cfg_desc_append(descriptors + pos);
	ep_cb_register(MIDI_EP, midi_endpoint);
	dma_register(MIDI_EP, dma);
}
