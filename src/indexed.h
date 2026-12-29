#ifndef BADGE_INDEXED_H
#define BADGE_INDEXED_H

#include <stdint.h>

uint16_t indexed_duration(void);
void indexed_draw(uint32_t frame, uint16_t *columns);
uint8_t indexed_command(const uint8_t *data, uint16_t length);
void indexed_cancel(void);
void indexed_start_playback(void);

#endif
