#include "indexed.h"
#include "ble/setup.h"
#include "peer_sync.h"

#include <string.h>
#include "ISP583.h"
#include "leddrv.h"
#include "CH58xBLE_LIB.h"

#define DATA_LIMIT 0x7000u
#define PLANE_BYTES 61u
#define MAX_FRAME_BYTES (PLANE_BYTES * INDEXED_MAX_DEPTH)
#define XOR_FLAG 0x8000u
#define HEADER_BYTES 20u
#define CHECKPOINT_INTERVAL 16u

#ifndef OTA_ENABLED
extern const uint8_t _indexed_flash_start[], _indexed_flash_end[];
#endif

static uint32_t program_start(void)
{
#ifdef OTA_ENABLED
	return 0;
#else
	return (uintptr_t)_indexed_flash_start;
#endif
}

static uint32_t program_capacity(void)
{
#ifdef OTA_ENABLED
	return 0;
#else
	return (uintptr_t)_indexed_flash_end - program_start();
#endif
}

uint32_t indexed_storage_capacity(void)
{
	return DATA_LIMIT;
}

uint32_t indexed_storage_capacity_v2(void)
{
	uint32_t capacity = program_capacity();
	return capacity ? capacity : DATA_LIMIT;
}

static uint32_t storage_read(int program, uint32_t offset, void *dest, uint32_t length)
{
	uint32_t capacity = program ? program_capacity() : DATA_LIMIT;
	if (offset > capacity || length > capacity - offset)
		return 1;
	if (!program)
		return EEPROM_READ(offset, dest, length);

	const uint8_t *source = (const uint8_t *)(uintptr_t)(program_start() + offset);
	memcpy(dest, source, length);
	return 0;
}

static uint32_t storage_write(int program, uint32_t offset, void *source, uint32_t length)
{
	uint32_t capacity = program ? program_capacity() : DATA_LIMIT;
	if (offset > capacity || length > capacity - offset)
		return 1;
	return program ? FLASH_ROM_WRITE(program_start() + offset, source, length)
	               : EEPROM_WRITE(offset, source, length);
}

static uint32_t storage_erase(int program, uint32_t offset)
{
	uint32_t block = program ? EEPROM_BLOCK_SIZE : EEPROM_PAGE_SIZE;
	uint32_t capacity = program ? program_capacity() : DATA_LIMIT;
	if (offset % block || offset >= capacity || block > capacity - offset)
		return 1;
	return program ? FLASH_ROM_ERASE(program_start() + offset, block)
	               : EEPROM_ERASE(offset, block);
}

typedef struct {
	uint8_t magic[4];
	uint16_t frames, unique, duration, frame_bytes;
	uint32_t length, crc;
} indexed_header_t;

_Static_assert(sizeof(indexed_header_t) == HEADER_BYTES, "Indexed header layout");

static indexed_header_t pending;
static indexed_header_t stored;
static int header_cached;
static int pending_version, pending_program, stored_program;
static uint16_t cached_index = UINT16_MAX;
static uint8_t cached_pixels[MAX_FRAME_BYTES] __attribute__((aligned(4)));
static uint16_t cached_columns[INDEXED_MAX_DEPTH * LED_COLS];
static uint8_t page[EEPROM_PAGE_SIZE] __attribute__((aligned(4)));
static uint32_t received;
static int receiving, validated;
static uint32_t session_id, restart_id, restart_deadline;
static uint8_t session_saved, session_finished, usb_active;

static uint32_t get_le(const uint8_t *bytes, unsigned count)
{
	uint32_t value = 0;
	for (unsigned i = 0; i < count; i++)
		value |= (uint32_t)bytes[i] << (8 * i);
	return value;
}

static uint32_t table_bytes(const indexed_header_t *header)
{
	return 4u * (header->unique + 1u);
}

static unsigned frame_bytes(const indexed_header_t *header)
{
	uint16_t bytes = header->frame_bytes & ~XOR_FLAG;
	return bytes ? bytes : PLANE_BYTES; // BMI2 uses zero for monochrome XOR.
}

static int is_xor(const indexed_header_t *header)
{
	return header->frame_bytes == 0 || (header->frame_bytes & XOR_FLAG);
}

static int valid_header(const indexed_header_t *header, int version, int program)
{
	uint32_t capacity = program ? program_capacity() : DATA_LIMIT;
	if (!header->frames || !header->unique || header->unique > header->frames ||
	    header->duration < 20 || header->duration > 10000 ||
	    capacity < HEADER_BYTES || header->length > capacity - HEADER_BYTES)
		return 0;
	unsigned bytes = frame_bytes(header);
	if (version == 3) {
		if (bytes != 2 * PLANE_BYTES && bytes != 3 * PLANE_BYTES)
			return 0;
	} else if (header->frame_bytes != PLANE_BYTES &&
		   !(version == 2 && header->frame_bytes == 0)) {
		return 0;
	}
	if (!is_xor(header))
		return header->length == bytes * header->unique + 2u * header->frames;
	return header->length >= table_bytes(header) + header->unique + 2u * header->frames;
}

static int read_header(indexed_header_t *header, int program)
{
	if (storage_read(program, 0, header, sizeof(*header)) ||
	    memcmp(header->magic, "BMI", 3))
		return 0;
	int version = header->magic[3] - '0';
	return version >= 1 + program && version <= 3 &&
		valid_header(header, version, program);
}

uint32_t indexed_invalidate_program(void)
{
	indexed_header_t header;
	if (!read_header(&header, 1))
		return 0;
	uint32_t invalid = 0;
	header_cached = 0;
	cached_index = UINT16_MAX;
	return storage_write(1, 0, &invalid, sizeof(invalid));
}

static int read_record(const indexed_header_t *header, int program, unsigned index,
		       uint8_t *pixels)
{
	uint8_t offsets[8] __attribute__((aligned(4)));
	uint8_t delta[MAX_FRAME_BYTES] __attribute__((aligned(4)));
	unsigned bytes = frame_bytes(header);
	uint32_t table = table_bytes(header);
	uint32_t records = header->length - table - 2u * header->frames;
	if (storage_read(program, HEADER_BYTES + 4u * index, offsets, sizeof(offsets)))
		return 0;
	uint32_t start = get_le(offsets, 4), end = get_le(offsets + 4, 4);
	if (start >= end || end > records || end - start > bytes ||
	    (index == 0 && start != 0) || (index + 1 == header->unique && end != records))
		return 0;
	unsigned length = end - start;
	uint32_t address = HEADER_BYTES + table + start;
	if (length == bytes)
		return !storage_read(program, address, pixels, length);
	if (index % CHECKPOINT_INTERVAL == 0 ||
	    storage_read(program, address, delta, length))
		return 0;

	unsigned position = 0;
	for (unsigned cursor = 0; cursor < length;) {
		uint8_t token = delta[cursor++];
		unsigned run = (token & 0x7f) + 1u;
		if (run > bytes - position)
			return 0;
		if (token & 0x80) {
			if (run > length - cursor)
				return 0;
			for (unsigned i = 0; i < run; i++)
				pixels[position + i] ^= delta[cursor++];
		}
		position += run;
	}
	return position == bytes;
}

uint16_t indexed_duration(void)
{
	if (!header_cached) {
		stored_program = read_header(&stored, 1);
		if (!stored_program && !read_header(&stored, 0))
			stored.duration = 0;
		header_cached = 1;
	}
	return stored.duration;
}

uint16_t indexed_frame_count(void)
{
	return indexed_duration() ? stored.frames : 0;
}

void indexed_restore_peer_group(void)
{
	if (!indexed_duration())
		return;
	session_id = peer_sync_restore(stored.crc);
	session_saved = session_id != 0;
}

unsigned indexed_depth(void)
{
	return indexed_duration() ? frame_bytes(&stored) / PLANE_BYTES : 0;
}

void indexed_draw(uint32_t frame, uint16_t *columns)
{
	uint8_t reference[4] __attribute__((aligned(4)));
	unsigned depth = indexed_depth();
	unsigned bytes = depth * PLANE_BYTES;
	unsigned column_bytes = depth * LED_COLS * sizeof(*columns);
	if (!depth)
		goto blank;

	uint32_t index_address = HEADER_BYTES + stored.length - 2u * stored.frames +
		2u * (frame % stored.frames);
	if (storage_read(stored_program, index_address, reference, 2))
		goto blank;
	unsigned index = get_le(reference, 2);
	if (index >= stored.unique)
		goto blank;
	if (index == cached_index) {
		memcpy(columns, cached_columns, column_bytes);
		return;
	}
	if (!is_xor(&stored)) {
		if (storage_read(stored_program, HEADER_BYTES + bytes * index,
				 cached_pixels, bytes))
			goto blank;
	} else {
		unsigned start = index - index % CHECKPOINT_INTERVAL;
		if (cached_index >= start && cached_index < index)
			start = cached_index + 1;
		for (unsigned i = start; i <= index; i++)
			if (!read_record(&stored, stored_program, i, cached_pixels))
				goto blank;
	}

	memset(columns, 0, column_bytes);
	for (unsigned plane = 0; plane < depth; plane++)
		for (unsigned row = 0; row < LED_ROWS; row++)
			for (unsigned col = 0; col < LED_COLS; col++) {
				unsigned bit = row * LED_COLS + col;
				if (cached_pixels[plane * PLANE_BYTES + bit / 8] & (0x80 >> (bit % 8)))
					columns[plane * LED_COLS + col] |= 1u << row;
			}
	memcpy(cached_columns, columns, column_bytes);
	cached_index = index;
	return;

blank:
	cached_index = UINT16_MAX;
	memset(columns, 0, column_bytes);
}

void indexed_cancel(void)
{
	receiving = validated = 0;
	header_cached = 0;
	cached_index = UINT16_MAX;
}

static int begin(const uint8_t *data, uint16_t length, int version)
{
	indexed_cancel();
	session_saved = session_finished = 0;
	if (length != sizeof(pending) - 4)
		return 0;
	memset(&pending, 0, sizeof(pending));
	memcpy((uint8_t *)&pending + 4, data, length);
	pending_version = version;
	pending_program = version >= 2 && program_capacity();
	if (!valid_header(&pending, version, pending_program) ||
	    !peer_sync_forget_saved() || storage_erase(pending_program, 0))
		return 0;
	memset(page, 0xff, sizeof(page));
	memcpy(page + 4, (uint8_t *)&pending + 4, length);
	received = 0;
	receiving = 1;
	return 1;
}

static int append_data(const uint8_t *data, uint16_t length, uint32_t offset)
{
	unsigned block = pending_program ? EEPROM_BLOCK_SIZE : EEPROM_PAGE_SIZE;
	if (!receiving || offset != received || !length || length > pending.length - received)
		return 0;
	for (unsigned i = 0; i < length; i++) {
		uint32_t address = HEADER_BYTES + received++;
		unsigned offset = address % sizeof(page);
		page[offset] = data[i];
		if (offset == sizeof(page) - 1 || received == pending.length) {
			uint32_t base = address - offset;
			if ((base && base % block == 0 && storage_erase(pending_program, base)) ||
			    storage_write(pending_program, base, page, sizeof(page))) {
				indexed_cancel();
				return 0;
			}
			memset(page, 0xff, sizeof(page));
		}
	}
	return 1;
}

static int append(const uint8_t *data, uint16_t length, int v2)
{
	unsigned offset_bytes = v2 ? 4 : 2;
	unsigned max_chunk = v2 ? 15 : 16;
	return v2 == (pending_version >= 2) && length > offset_bytes &&
		length <= offset_bytes + max_chunk &&
		append_data(data + offset_bytes, length - offset_bytes, get_le(data, offset_bytes));
}

static int validate(void)
{
	if (!receiving || received != pending.length)
		return 0;
	receiving = 0;
	uint32_t crc = 0xffffffff;
	uint32_t refs = pending.length - 2u * pending.frames;
	uint16_t index = 0;
	for (uint32_t offset = 0; offset < pending.length;) {
		unsigned count = pending.length - offset;
		if (count > sizeof(page))
			count = sizeof(page);
		if (storage_read(pending_program, HEADER_BYTES + offset, page, count))
			return 0;
		for (unsigned i = 0; i < count; i++, offset++) {
			crc ^= page[i];
			for (unsigned bit = 0; bit < 8; bit++)
				crc = (crc >> 1) ^ ((crc & 1) ? 0xedb88320u : 0);
			if (offset >= refs) {
				if ((offset - refs) & 1) {
					index |= (uint16_t)page[i] << 8;
					if (index >= pending.unique)
						return 0;
				} else {
					index = page[i];
				}
			}
		}
	}
	if ((crc ^ 0xffffffff) != pending.crc)
		return 0;
	if (is_xor(&pending)) {
		uint8_t pixels[MAX_FRAME_BYTES] __attribute__((aligned(4)));
		for (unsigned i = 0; i < pending.unique; i++)
			if (!read_record(&pending, pending_program, i, pixels))
				return 0;
	}
	validated = 1;
	return 1;
}

void indexed_session_status(uint8_t status[20])
{
	uint32_t fields[] = { TMOS_GetSystemClock(), session_id, restart_id, restart_deadline };
	memset(status, 0, 20);
	status[0] = 1;
	status[1] = (receiving ? 1 : 0) | (validated ? 2 : 0) |
		(session_saved ? 4 : 0) | (indexed_start_pending() ? 8 : 0) |
		(session_finished ? 16 : 0);
	for (unsigned field = 0; field < 4; field++)
		for (unsigned byte = 0; byte < 4; byte++)
			status[4 + field * 4 + byte] = fields[field] >> (8 * byte);
}

uint8_t indexed_command(const uint8_t *data, uint16_t length)
{
	if (!length)
		return 0;
	switch (data[0]) {
	case 1: return begin(data + 1, length - 1, 1);
	case 6: return begin(data + 1, length - 1, 2);
	case 8: return begin(data + 1, length - 1, 3);
	case 2: return append(data + 1, length - 1, 0);
	case 7: return append(data + 1, length - 1, 1);
	case 3: return length == 1 && validate();
	case 4:
	case 10: // Commit a session upload, retaining the phone connection.
		if (data[0] == 10) {
			if (length != 5 || !session_id || get_le(data + 1, 4) != session_id || session_finished)
				return 0;
			if (session_saved)
				return 1;
		} else if (length != 1) {
			return 0;
		}
		if (!validated)
			return 0;
		indexed_cancel();
		memcpy(pending.magic, "BMI", 3);
		pending.magic[3] = '0' + pending_version;
		if ((!pending_program && indexed_invalidate_program()) ||
		    storage_write(pending_program, 0, &pending, 4))
			return 0;
		if (data[0] == 10) {
			session_saved = 1;
			if (!peer_sync_wait_before_commit(session_id))
				indexed_start_connected();
		} else {
			indexed_start_playback();
		}
		return 1;
	case 5:
		if (length != 1)
			return 0;
		indexed_cancel();
		return 1;
	case 9: // Open an explicitly negotiated upload session.
		if (length != 5 || !get_le(data + 1, 4))
			return 0;
		if (session_id != get_le(data + 1, 4)) {
			peer_sync_cancel();
			indexed_cancel_scheduled_start();
			indexed_cancel();
			session_id = get_le(data + 1, 4);
			restart_id = restart_deadline = 0;
			session_saved = session_finished = 0;
			indexed_open_session();
		}
		return !session_finished;
	case 11: { // Restart this saved animation at an absolute local clock tick.
		if (length != 13 || !session_id || get_le(data + 1, 4) != session_id ||
		    !session_saved || session_finished)
			return 0;
		uint32_t id = get_le(data + 5, 4), deadline = get_le(data + 9, 4);
		if (id == restart_id)
			return id && deadline == restart_deadline;
		int32_t delay = (int32_t)(deadline - TMOS_GetSystemClock());
		if (!id || id < restart_id || delay < 80 || delay > 16000)
			return 0;
		restart_id = id;
		restart_deadline = deadline;
		indexed_schedule_start(deadline);
		return 1;
	}
	case 12: // Only an explicit all-ready signal shuts down session Bluetooth.
		if (length != 9 || !session_id || get_le(data + 1, 4) != session_id ||
		    !session_saved || !restart_id || get_le(data + 5, 4) != restart_id ||
		    indexed_start_pending() || (int32_t)(TMOS_GetSystemClock() - restart_deadline) < 0)
			return 0;
		if (!session_finished) {
			session_finished = 1;
			indexed_finish_session();
		}
		return 1;
	case 13: // Configure this saved session for leader/follower playback.
		if (length != 13 || !session_id ||
		    get_le(data + 1, 4) != session_id || session_saved)
			return 0;
		return peer_sync_configure(
			session_id, data[5], data[6], data + 7);
	case 14: // Begin peer discovery after every badge has been staged.
		if (length != 5 || !session_id || !session_saved ||
		    get_le(data + 1, 4) != session_id)
			return 0;
		return indexed_duration() && peer_sync_save(session_id, stored.crc) &&
			peer_sync_begin(session_id);
	case 15: // Add one MAC to the roster without requiring a larger ATT MTU.
		return length == 12 && session_saved &&
			get_le(data + 1, 4) == session_id &&
			peer_sync_set_member(session_id, data[5], data + 6);
	default: return 0;
	}
}

uint8_t indexed_usb_active(void)
{
	return usb_active;
}

uint8_t indexed_usb_begin(uint32_t session, uint8_t version, const uint8_t *header,
                          uint8_t count, uint8_t role, const uint8_t *leader)
{
	if (!session || version < 2 || version > 3 || count < 2 || count > 4 ||
	    (role != 1 && role != 2))
		return 0;
	uint8_t open[] = {9, session, session >> 8, session >> 16, session >> 24};
	peer_sync_cancel();
	indexed_cancel_scheduled_start();
	if (!indexed_command(open, sizeof(open)) ||
	    !peer_sync_configure(session, count, role, leader) ||
	    !begin(header, HEADER_BYTES - 4, version)) {
		indexed_usb_abort();
		return 0;
	}
	peer_sync_require_roster();
	indexed_pause_for_usb_upload();
	usb_active = 1;
	return 1;
}

uint8_t indexed_usb_append(uint32_t offset, const uint8_t *data, uint16_t length)
{
	return usb_active && append_data(data, length, offset);
}

uint8_t indexed_usb_commit(uint32_t session)
{
	uint8_t commit[] = {10, session, session >> 8, session >> 16, session >> 24};
	if (!usb_active || !validate() || !indexed_command(commit, sizeof(commit)))
		return 0;
	usb_active = 0;
	// The phone still needs to discover this badge and send the group roster.
	ble_enable_advertise();
	indexed_show_sync_status(peer_sync_wait_message());
	return 1;
}

void indexed_usb_abort(void)
{
	usb_active = 0;
	indexed_cancel();
	peer_sync_cancel();
}

uint8_t indexed_peer_schedule_start(uint32_t session, uint32_t deadline)
{
	if (!session || session != session_id || !session_saved ||
	    session_finished)
		return 0;
	int32_t delay = (int32_t)(deadline - TMOS_GetSystemClock());
	if (delay < 80 || delay > 16000)
		return 0;
	indexed_schedule_start(deadline);
	return 1;
}
