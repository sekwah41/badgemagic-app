/* Host regression checks; no badge or BLE radio required.
 * Run from the repository root:
 * cc -std=c11 -I CH5xx_ble_firmware_library/BLE tools/peer_sync_test.c \
 *    -o /tmp/badgemagic-peer-sync-test && /tmp/badgemagic-peer-sync-test
 */
#include <assert.h>
#include <stdio.h>
#include "../src/peer_sync.c"

static uint32_t now = 1000;
static uint32_t scheduled;
static unsigned cancelled, terminated;
uint32_t TMOS_GetSystemClock(void) { return now; }
BOOL tmos_start_task(tmosTaskID id, tmosEvents event, tmosTimer delay) { return TRUE; }
bStatus_t tmos_stop_task(tmosTaskID id, tmosEvents event) { return SUCCESS; }
tmosTaskID TMOS_ProcessEventRegister(pTaskEventHandlerFn cb) { return 0; }
uint8_t *tmos_msg_receive(tmosTaskID id) { return NULL; }
bStatus_t tmos_msg_deallocate(uint8_t *msg) { return SUCCESS; }
void tmos_memcpy(void *dst, const void *src, uint32_t len) { memcpy(dst, src, len); }
bStatus_t GAPRole_CentralInit(void) { return SUCCESS; }
bStatus_t GAPRole_CentralStartDevice(uint8_t id, gapBondCBs_t *b, gapCentralRoleCB_t *c) { return SUCCESS; }
bStatus_t GAPRole_CentralEstablishLink(uint8_t duty, uint8_t white, uint8_t type, uint8_t *addr) { return SUCCESS; }
bStatus_t GAPRole_TerminateLink(uint16_t handle) { terminated++; return SUCCESS; }
void GATT_RegisterForInd(uint8_t id) {}
bStatus_t GATT_ReadCharValue(uint16_t handle, attReadReq_t *req, uint8_t id) { return SUCCESS; }
bStatus_t GATT_ReadUsingCharUUID(uint16_t handle, attReadByTypeReq_t *req, uint8_t id) { return SUCCESS; }
void ble_enable_advertise(void) {}
void ble_disable_advertise(void) {}
uint8_t indexed_peer_schedule_start(uint32_t session, uint32_t deadline) { scheduled = deadline; return 1; }
void indexed_cancel_scheduled_start(void) { cancelled++; scheduled = 0; }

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
    peer_sync_peripheral_connected(10);
    peer_task(peer_task_id, PEER_TIMEOUT_EVENT);
    assert(state == PEER_FAILED && scheduled == 0);
    puts("Peer synchronization regression checks passed");
    return 0;
}
