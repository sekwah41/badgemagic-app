#ifndef BADGE_INDEXED_H
#define BADGE_INDEXED_H

#include <stdint.h>

#define INDEXED_MAX_DEPTH 3

unsigned indexed_depth(void);
uint16_t indexed_duration(void);
uint16_t indexed_frame_count(void);
void indexed_restore_peer_group(void);
uint8_t indexed_playback_position(uint32_t now, uint32_t *position);
void indexed_align_peer_playback(uint32_t position, uint8_t start);
void indexed_draw(uint32_t frame, uint16_t *columns);
uint8_t indexed_command(const uint8_t *data, uint16_t length);
void indexed_cancel(void);
uint8_t indexed_usb_begin(uint32_t session, uint8_t version, const uint8_t *header,
                          uint8_t count, uint8_t role, const uint8_t *leader);
uint8_t indexed_usb_append(uint32_t offset, const uint8_t *data, uint16_t length);
uint8_t indexed_usb_commit(uint32_t session);
void indexed_usb_abort(void);
void indexed_pause_for_usb_upload(void);
void indexed_show_sync_status(const char *message);
uint8_t indexed_usb_active(void);
void indexed_start_playback(void);
void indexed_start_connected(void);
void indexed_open_session(void);
void indexed_finish_session(void);
void indexed_schedule_start(uint32_t deadline);
void indexed_cancel_scheduled_start(void);
uint8_t indexed_peer_schedule_start(uint32_t session, uint32_t deadline);
uint8_t indexed_start_pending(void);
void indexed_session_status(uint8_t status[20]);
uint32_t indexed_storage_capacity(void);
uint32_t indexed_storage_capacity_v2(void);
uint32_t indexed_invalidate_program(void);

#endif
