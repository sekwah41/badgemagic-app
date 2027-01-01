/* Host regression checks; no badge or BLE radio required.
 * Run from the repository root:
 * cc -std=c11 -I CH5xx_ble_firmware_library/BLE \
 *    -I CH5xx_ble_firmware_library/StdPeriphDriver/inc tools/peer_sync_test.c \
 *    -o /tmp/badgemagic-peer-sync-test && /tmp/badgemagic-peer-sync-test
 */
#include <assert.h>
#include <stdio.h>
#include "../src/peer_sync.c"

static uint32_t now = 1000;
static uint32_t scheduled, position;
static uint8_t started_from_position, playing;
static const char *displayed_status;
static uint8_t saved_page[EEPROM_PAGE_SIZE];
static unsigned flash_writes, active_events;

uint32_t FLASH_EEPROM_CMD(uint8_t cmd, uint32_t offset, void *buffer, uint32_t length)
{
    assert(offset == PEER_STORAGE_OFFSET && length <= sizeof(saved_page));
    switch (cmd) {
    case CMD_EEPROM_READ: memcpy(buffer, saved_page, length); return 0;
    case CMD_EEPROM_ERASE: memset(saved_page, 0xff, sizeof(saved_page)); return 0;
    case CMD_EEPROM_WRITE: flash_writes++; memcpy(saved_page, buffer, length); return 0;
    default: return 1;
    }
}
static unsigned cancelled, terminated;
static uint8_t gatt_client_ready;
uint32_t TMOS_GetSystemClock(void) { return now; }
BOOL tmos_start_task(tmosTaskID id, tmosEvents event, tmosTimer delay) { active_events |= event; return TRUE; }
bStatus_t tmos_stop_task(tmosTaskID id, tmosEvents event) { active_events &= ~event; return SUCCESS; }
tmosTaskID TMOS_ProcessEventRegister(pTaskEventHandlerFn cb) { return 0; }
uint8_t *tmos_msg_receive(tmosTaskID id) { return NULL; }
bStatus_t tmos_msg_deallocate(uint8_t *msg) { return SUCCESS; }
void tmos_memcpy(void *dst, const void *src, uint32_t len) { memcpy(dst, src, len); }
bStatus_t GAPRole_CentralInit(void) { return SUCCESS; }
bStatus_t GAPRole_CentralStartDevice(uint8_t id, gapBondCBs_t *b, gapCentralRoleCB_t *c)
{
    assert(gatt_client_ready);
    return SUCCESS;
}
bStatus_t GAPRole_CentralEstablishLink(uint8_t duty, uint8_t white, uint8_t type, uint8_t *addr) { return SUCCESS; }
bStatus_t GAPRole_TerminateLink(uint16_t handle) { terminated++; return SUCCESS; }
bStatus_t GATT_InitClient(void)
{
    gatt_client_ready = 1;
    return SUCCESS;
}
void GATT_RegisterForInd(uint8_t id) { assert(gatt_client_ready); }
void GATT_bm_free(gattMsg_t *message, uint8_t method) {}
bStatus_t GATT_ReadCharValue(uint16_t handle, attReadReq_t *req, uint8_t id) { return SUCCESS; }
bStatus_t GATT_ReadUsingCharUUID(uint16_t handle, attReadByTypeReq_t *req, uint8_t id) { return SUCCESS; }
static const uint8_t badge_address[6] = {1,2,3,4,5,6};
void ble_get_mac_address(uint8_t out[6]) { memcpy(out, badge_address, 6); }
void *GATT_bm_alloc(uint16_t handle, uint8_t op, uint16_t size, uint16_t *actual, uint8_t flags)
{ static uint8_t payload[8]; return payload; }
bStatus_t GATT_WriteCharValue(uint16_t handle, attWriteReq_t *req, uint8_t task)
{ return SUCCESS; }
void indexed_show_sync_status(const char *message) { displayed_status = message; }
void ble_enable_advertise(void) {}
void ble_disable_advertise(void) {}
uint8_t indexed_peer_schedule_start(uint32_t session, uint32_t deadline) { scheduled = deadline; return 1; }
void indexed_cancel_scheduled_start(void) { cancelled++; scheduled = 0; }

uint8_t indexed_start_pending(void) { return scheduled != 0; }
uint8_t indexed_playback_position(uint32_t tick, uint32_t *out)
{
    *out = position;
    return playing;
}
void indexed_align_peer_playback(uint32_t sample, uint8_t start)
{
    position = sample;
    started_from_position = start;
}

int main(void) {
    const uint8_t address[6] = {1,2,3,4,5,6};
    peer_sync_init();
    assert(peer_sync_configure(42, 2, PEER_ROLE_FOLLOWER, address));
    central_handle = 7;
    read_started_at = now;
    uint8_t status[13] = {PEER_STARTING};
    write_le32(status + 1, 42);
    write_le32(status + 5, 5000);
    write_le32(status + 9, 11000);
    process_peer_status(status, sizeof(status), now);
    assert(state == PEER_STARTING && scheduled == 7000);
    gapRoleEvent_t event = {0};
    event.linkTerminate.opcode = GAP_LINK_TERMINATED_EVENT;
    event.linkTerminate.connectionHandle = 7;
    on_central_event(&event);
    assert(state == PEER_FAILED && scheduled == 0 && cancelled == 1);

    assert(peer_sync_configure(43, 3, PEER_ROLE_LEADER, address));
    assert(peer_sync_begin(43));
    peer_sync_peripheral_connected(10);
    assert(state == PEER_WAITING && scheduled == 0);
    peer_sync_peripheral_connected(11);
    assert(state == PEER_STARTING && scheduled > now);
    cancelled = terminated = 0;
    peer_sync_peripheral_disconnected(99); // phone is not a follower
    assert(state == PEER_STARTING && scheduled > now && cancelled == 0 && terminated == 0);
    peer_sync_peripheral_disconnected(10); // actual follower is lost
    assert(state == PEER_FAILED && scheduled == 0 && cancelled == 1 && terminated == 1);

    assert(peer_sync_configure(44, 3, PEER_ROLE_LEADER, address));
    assert(peer_sync_begin(44));
    assert(!strcmp(displayed_status, "SYNC WAIT"));
    peer_sync_peripheral_connected(10);
    peer_task(peer_task_id, PEER_TIMEOUT_EVENT);
    assert(state == PEER_FAILED && scheduled == 0);
    assert(!strcmp(displayed_status, "SYNC FAILED"));
    assert(peer_sync_configure(45, 3, PEER_ROLE_LEADER, address));
    assert(peer_sync_save(45, 0xa1b2));
    assert(peer_sync_save(45, 0xa1b2) && flash_writes == 1);
    peer_sync_cancel();
    assert(peer_sync_restore(0x1111) == 0);
    assert(peer_sync_restore(0xa1b2) == 45);
    peer_task(peer_task_id, PEER_RESTORE_EVENT);
    assert(!(active_events & PEER_TIMEOUT_EVENT));
    peer_sync_peripheral_connected(10);
    assert(state == PEER_WAITING && scheduled == 0);
    peer_sync_peripheral_connected(11);
    assert(state == PEER_STARTING && scheduled != 0);
    scheduled = 0;
    playing = 1;
    position = 9876;
    uint16_t status_len;
    assert(peer_sync_read_status(status, 0, sizeof(status), &status_len) == SUCCESS);
    assert(status_len == sizeof(status) && status[0] == PEER_PLAYING);
    assert(read_le32(status + 9) == position);
    peer_sync_peripheral_disconnected(10);
    assert(peer_sync_accepting_connections());
    peer_sync_peripheral_connected(11);
    assert(peer_sync_accepting_connections()); // Existing link cannot fill the free slot.
    peer_sync_peripheral_connected(12);
    assert(!peer_sync_accepting_connections() && scheduled == 0);

    assert(peer_sync_configure(45, 3, PEER_ROLE_FOLLOWER, address));
    assert(peer_sync_save(45, 0xc345));
    peer_sync_cancel();
    assert(peer_sync_restore(0xc345) == 45);
    peer_task(peer_task_id, PEER_RESTORE_EVENT);
    central_handle = 7;
    displayed_status = NULL;
    read_started_at = now - 20;
    process_peer_status(status, sizeof(status), now);
    assert(position == 9886 && started_from_position);
    process_peer_status(status, sizeof(status), now);
    assert(position == 9886 && !started_from_position);
    on_central_event(&event);
    assert(state == PEER_STARTING && peer_started);
    assert(displayed_status == NULL);
    write_le32(status + 9, 42);
    read_started_at = now - PEER_MAX_SYNC_RTT - 1;
    process_peer_status(status, sizeof(status), now);
    assert(position == 9886 && peer_started);

    // Losing the leader link after playback has begun must not replace the
    // animation with SYNC WAIT or reset the follower to its waiting state.
    assert(peer_sync_configure(47, 2, PEER_ROLE_FOLLOWER, address));
    assert(peer_sync_begin(47));
    central_handle = 7;
    playing = 1;
    scheduled = 0;
    displayed_status = NULL;
    memset(status, 0, sizeof(status));
    status[0] = PEER_PLAYING;
    write_le32(status + 1, 47);
    write_le32(status + 9, position);
    read_started_at = now - 20;
    process_peer_status(status, sizeof(status), now);
    assert(state == PEER_STARTING && peer_started && recovering);
    event.linkTerminate.connectionHandle = 7;
    on_central_event(&event);
    assert(state == PEER_STARTING && peer_started);
    assert(displayed_status == NULL);
    status[0] = PEER_WAITING;
    process_peer_status(status, sizeof(status), now);
    assert(state == PEER_STARTING && peer_started);
    status[0] = PEER_FAILED;
    process_peer_status(status, sizeof(status), now);
    assert(state == PEER_STARTING && peer_started);
    assert(displayed_status == NULL);

    assert(peer_sync_forget_saved());
    peer_sync_cancel();
    assert(peer_sync_restore(0xc345) == 0);
    const uint8_t follower1[6] = {1,2,3,4,5,7};
    const uint8_t follower2[6] = {1,2,3,4,5,8};
    const uint8_t wrong[6] = {9,9,9,9,9,9};
    const uint8_t join[] = {46, 0, 0, 0};
    assert(peer_sync_configure(46, 3, PEER_ROLE_LEADER, address));
    peer_sync_require_roster();
    assert(!strcmp(peer_sync_wait_message(), "SYNC SETUP"));
    assert(!peer_sync_controls_advertising());
    assert(!peer_sync_accepting_connections());
    assert(peer_sync_register_candidate(99, wrong)); // provisioning phone
    peer_sync_peripheral_disconnected(99);
    assert(!peer_sync_controls_advertising()); // advertise again for the phone
    assert(!peer_sync_begin(46));
    assert(peer_sync_set_member(46, 0, badge_address));
    assert(!peer_sync_set_member(46, 1, badge_address));
    assert(peer_sync_set_member(46, 1, follower1));
    assert(peer_sync_set_member(46, 2, follower2));
    assert(!peer_sync_controls_advertising());
    assert(peer_sync_save(46, 0x321));
    peer_sync_cancel();
    assert(peer_sync_restore(0x321) == 46);
    peer_task(peer_task_id, PEER_RESTORE_EVENT);
    assert(peer_sync_controls_advertising());
    assert(peer_sync_accepting_connections());
    assert(!peer_sync_register_candidate(99, wrong));
    assert(peer_sync_register_candidate(10, follower1));
    assert(!peer_sync_register_candidate(12, follower1));
    assert(peer_sync_register_candidate(11, follower2));
    assert(!peer_sync_join(10, join, 3));
    assert(!peer_sync_join(99, join, 4));
    assert(peer_sync_join(10, join, 4));
    assert(scheduled == 0);
    assert(!peer_sync_allow_status_connection());
    assert(peer_sync_join(11, join, 4));
    assert(scheduled == now + PEER_START_LEAD_TICKS);
    assert(!strcmp(peer_sync_wait_message(), "SYNC WAIT"));
    assert(peer_sync_allow_status_connection());
    unsigned peers_before_status_read = peer_count;
    assert(peer_sync_register_candidate(13, wrong));
    assert(peer_count == peers_before_status_read);
    puts("Peer synchronization regression checks passed");
    return 0;
}
