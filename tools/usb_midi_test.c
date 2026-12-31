/* Host test for the firmware parser and USB-MIDI ACK packetization.
 * cc -std=gnu11 -fsanitize=address,undefined \
 *   -I CH5xx_ble_firmware_library/StdPeriphDriver/inc \
 *   -I CH5xx_ble_firmware_library/RVMSIS -I CH5xx_ble_firmware_library/BLE \
 *   tools/usb_midi_test.c -o /tmp/badge-usb-midi-test && /tmp/badge-usb-midi-test
 */
#include <assert.h>
#include <stdio.h>
#include <stdint.h>
#include "CH583SFR.h"
#define __CH58x_COMM_H__
#define MIN(a, b) ((a) < (b) ? (a) : (b))
static void PFIC_DisableIRQ(int irq) {}
static void PFIC_EnableIRQ(int irq) {}

static volatile uint8_t test_control, test_tx_len;
#undef R8_UEP5_CTRL
#undef R8_UEP5_T_LEN
#define R8_UEP5_CTRL test_control
#define R8_UEP5_T_LEN test_tx_len

#include "../src/usb/composite/midi.c"
#include "../src/util/crc.c"

static unsigned begin_count, chunk_count, abort_count;

uint32_t TMOS_GetSystemClock(void) { return 1000; }
void ble_get_mac_address(uint8_t mac[6]) { memset(mac, 0xaa, 6); }
uint32_t indexed_storage_capacity_v2(void) { return 4096; }
uint8_t indexed_usb_begin(uint32_t session, uint8_t version, const uint8_t *header,
                          uint8_t count, uint8_t role, const uint8_t *leader)
{
	assert(session == 42 && version == 3 && count == 2 && role == 1);
	begin_count++;
	return 1;
}
uint8_t indexed_usb_append(uint32_t offset, const uint8_t *bytes, uint16_t count)
{
	assert(offset == 0 && count == MIDI_CHUNK);
	for (unsigned i = 0; i < count; i++)
		assert(bytes[i] == (uint8_t)i);
	chunk_count++;
	return 1;
}
uint8_t indexed_usb_commit(uint32_t session) { return 0; }
void indexed_usb_abort(void) { abort_count++; }
void peer_sync_diagnostics(uint8_t value[13]) { memset(value, 0xa5, 13); }
void cfg_desc_append(const void *desc) {}
int ep_cb_register(int ep, void (*cb)(void)) { return 0; }
void dma_register(uint8_t ep, void *buf) {}

static void send_frame(uint8_t *raw, unsigned size, unsigned corrupt)
{
	raw[size] = crc_cal(raw, size) ^ corrupt;
	size++;
	tx_busy = 0;
	for (unsigned i = 0; i < sizeof(prefix); i++)
		receive_byte(prefix[i]);
	for (unsigned i = 0; i < size;) {
		unsigned count = MIN(7, size - i);
		uint8_t mask = 0;
		for (unsigned bit = 0; bit < count; bit++)
			mask |= (raw[i + bit] >> 7) << bit;
		receive_byte(mask);
		for (unsigned byte = 0; byte < count; byte++)
			receive_byte(raw[i++] & 0x7f);
	}
	receive_byte(0xf7);
}

static void check_ack(unsigned opcode, unsigned expected_status)
{
	uint8_t sysex[48], decoded[24];
	unsigned size = 0, count = 0;
	assert(tx_busy && test_tx_len <= 64 && !(test_tx_len % 4));
	for (unsigned i = 0; i < test_tx_len; i += 4) {
		unsigned cin = dma[64 + i];
		unsigned bytes = cin == 4 ? 3 : cin - 4;
		for (unsigned b = 0; b < bytes; b++)
			sysex[size++] = dma[64 + i + 1 + b];
	}
	assert(!memcmp(sysex, prefix, sizeof(prefix)) && sysex[--size] == 0xf7);
	for (unsigned i = sizeof(prefix); i < size;) {
		uint8_t mask = sysex[i++];
		for (unsigned b = 0; b < 7 && i < size; b++)
			decoded[count++] = sysex[i++] | (((mask >> b) & 1) << 7);
	}
	assert(count >= 7 && decoded[4] == opcode && decoded[5] == expected_status);
	assert(decoded[count - 1] == crc_cal(decoded, count - 1));
	if (opcode == 6) {
		assert(count == 20);
		for (unsigned i = 6; i < count - 1; i++)
			assert(decoded[i] == 0xa5);
	}
	if (opcode == 3 && expected_status == 0)
		assert(get32(decoded + 6) == MIDI_CHUNK);
}

int main(void)
{
	uint8_t request[MIDI_BUFFER] = {0};
	request[4] = 1;
	send_frame(request, 5, 0);
	check_ack(1, 0);

	request[4] = 6;
	send_frame(request, 5, 0);
	check_ack(6, 0);

	request[4] = 2;
	request[5] = 42;
	request[9] = 3;
	request[26] = 2;
	request[27] = 1;
	send_frame(request, 34, 0);
	check_ack(2, 0);
	assert(begin_count == 1);

	request[4] = 3;
	memset(request + 9, 0, 4);
	for (unsigned i = 0; i < MIDI_CHUNK; i++)
		request[13 + i] = i;
	send_frame(request, 13 + MIDI_CHUNK, 1);
	assert(chunk_count == 0 && !tx_busy);
	send_frame(request, 13 + MIDI_CHUNK, 0);
	check_ack(3, 0);
	assert(chunk_count == 1);

	usb_midi_reset();
	usb_midi_poll();
	assert(abort_count == 1);
	send_frame(request, 13 + MIDI_CHUNK, 0);
	check_ack(3, 1);
	assert(chunk_count == 1);
	puts("USB MIDI framing and acknowledgment checks passed");
	return 0;
}
