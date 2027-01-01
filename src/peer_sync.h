#ifndef __PEER_SYNC_H__
#define __PEER_SYNC_H__

#include "CH58xBLE_LIB.h"

void peer_sync_init(void);
void peer_sync_diagnostics(uint8_t value[13]);
void peer_sync_require_roster(void);
uint8_t peer_sync_set_member(uint32_t session, uint8_t slot, const uint8_t *address);
uint8_t peer_sync_wait_for_join(void);
uint8_t peer_sync_register_candidate(uint16_t handle, const uint8_t *address);
uint8_t peer_sync_join(uint16_t handle, const uint8_t *value, uint16_t length);
uint8_t peer_sync_save(uint32_t session, uint32_t animation_crc);
uint8_t peer_sync_forget_saved(void);
uint32_t peer_sync_restore(uint32_t animation_crc);
uint8_t peer_sync_configure(uint32_t session, uint8_t group_size, uint8_t role,
			    const uint8_t leader_address[B_ADDR_LEN]);
uint8_t peer_sync_begin(uint32_t session);
uint8_t peer_sync_retry(void);
const char *peer_sync_wait_message(void);
void peer_sync_cancel(void);
uint8_t peer_sync_wait_before_commit(uint32_t session);
uint8_t peer_sync_accepting_connections(void);
uint8_t peer_sync_allow_status_connection(void);
uint8_t peer_sync_controls_advertising(void);
void peer_sync_peripheral_connected(uint16_t conn_handle);
void peer_sync_peripheral_disconnected(uint16_t conn_handle);
uint8_t peer_sync_read_status(uint8_t *value, uint16_t offset,
			      uint16_t max_len, uint16_t *length);

#endif
