#include "indexed.h"

#include <string.h>
#include "ISP583.h"
#include "leddrv.h"

#define FLASH_LIMIT 0x7000u
#define FRAME_BYTES 61u
#define HEADER_BYTES 20u

typedef struct {
	uint8_t magic[4];
	uint16_t frames, unique, duration, frame_bytes;
	uint32_t length, crc;
} indexed_header_t;

_Static_assert(sizeof(indexed_header_t) == HEADER_BYTES, "Indexed header layout");

static indexed_header_t pending;
static indexed_header_t stored;
static int header_cached;
static uint16_t cached_index = UINT16_MAX;
static uint16_t cached_columns[LED_COLS];
static uint8_t page[EEPROM_PAGE_SIZE] __attribute__((aligned(4)));
static uint32_t received;
static int receiving, validated;

static int valid_header(const indexed_header_t *header)
{
	return header->frames && header->unique && header->unique <= header->frames &&
		header->duration >= 20 && header->duration <= 10000 &&
		header->frame_bytes == FRAME_BYTES &&
		header->length == FRAME_BYTES * header->unique + 2u * header->frames &&
		header->length <= FLASH_LIMIT - HEADER_BYTES;
}

static int read_header(indexed_header_t *header)
{
	return !EEPROM_READ(0, header, sizeof(*header)) &&
		!memcmp(header->magic, "BMI1", 4) && valid_header(header);
}

uint16_t indexed_duration(void)
{
	if (!header_cached) {
		if (!read_header(&stored))
			stored.duration = 0;
		header_cached = 1;
	}
	return stored.duration;
}

void indexed_draw(uint32_t frame, uint16_t *columns)
{
	uint32_t index_word = 0;
	uint8_t pixels[64] __attribute__((aligned(4)));
	if (!indexed_duration())
		goto blank;

	uint32_t index_address = HEADER_BYTES + FRAME_BYTES * stored.unique +
		2u * (frame % stored.frames);
	if (EEPROM_READ(index_address, &index_word, 2))
		goto blank;
	uint16_t index = index_word & 0xffff;
	if (index >= stored.unique)
		goto blank;
	if (index == cached_index) {
		memcpy(columns, cached_columns, sizeof(cached_columns));
		return;
	}
	if (EEPROM_READ(HEADER_BYTES + FRAME_BYTES * index, pixels, FRAME_BYTES))
		goto blank;

	memset(columns, 0, sizeof(cached_columns));
	for (unsigned row = 0; row < LED_ROWS; row++)
		for (unsigned col = 0; col < LED_COLS; col++) {
			unsigned bit = row * LED_COLS + col;
			if (pixels[bit / 8] & (0x80 >> (bit % 8)))
				columns[col] |= 1u << row;
		}
	memcpy(cached_columns, columns, sizeof(cached_columns));
	cached_index = index;
	return;

blank:
	memset(columns, 0, sizeof(cached_columns));
}

void indexed_cancel(void)
{
	receiving = validated = 0;
	header_cached = 0;
	cached_index = UINT16_MAX;
}

static int begin(const uint8_t *data, uint16_t length)
{
	indexed_cancel();
	if (length != sizeof(pending) - 4)
		return 0;
	memset(&pending, 0, sizeof(pending));
	memcpy((uint8_t *)&pending + 4, data, length);
	if (!valid_header(&pending) || EEPROM_ERASE(0, EEPROM_PAGE_SIZE))
		return 0;
	memset(page, 0xff, sizeof(page));
	memcpy(page + 4, (uint8_t *)&pending + 4, length);
	received = 0;
	receiving = 1;
	return 1;
}

static int append(const uint8_t *data, uint16_t length)
{
	if (!receiving || length < 3 || length > 18 ||
	    (data[0] | ((uint32_t)data[1] << 8)) != received ||
	    length - 2u > pending.length - received)
		return 0;
	for (unsigned i = 2; i < length; i++) {
		uint32_t address = HEADER_BYTES + received++;
		unsigned offset = address % sizeof(page);
		page[offset] = data[i];
		if (offset == sizeof(page) - 1 || received == pending.length) {
			uint32_t base = address - offset;
			if ((base && EEPROM_ERASE(base, EEPROM_PAGE_SIZE)) ||
			    EEPROM_WRITE(base, page, sizeof(page))) {
				indexed_cancel();
				return 0;
			}
			memset(page, 0xff, sizeof(page));
		}
	}
	return 1;
}

static int validate(void)
{
	if (!receiving || received != pending.length)
		return 0;
	receiving = 0;
	uint32_t crc = 0xffffffff;
	uint32_t refs = FRAME_BYTES * pending.unique;
	uint16_t index = 0;
	for (uint32_t offset = 0; offset < pending.length;) {
		unsigned count = pending.length - offset;
		if (count > sizeof(page))
			count = sizeof(page);
		if (EEPROM_READ(HEADER_BYTES + offset, page, count))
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
	validated = (crc ^ 0xffffffff) == pending.crc;
	return validated;
}

uint8_t indexed_command(const uint8_t *data, uint16_t length)
{
	if (!length)
		return 0;
	switch (data[0]) {
	case 1: return begin(data + 1, length - 1);
	case 2: return append(data + 1, length - 1);
	case 3: return length == 1 && validate();
	case 4:
		if (length != 1 || !validated)
			return 0;
		indexed_cancel();
		memcpy(pending.magic, "BMI1", 4);
		if (EEPROM_WRITE(0, &pending, 4))
			return 0;
		indexed_start_playback();
		return 1;
	case 5:
		if (length != 1)
			return 0;
		indexed_cancel();
		return 1;
	default: return 0;
	}
}
