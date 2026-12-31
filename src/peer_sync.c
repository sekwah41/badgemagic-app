#include <stddef.h>
#include <string.h>

#include "CH58xBLE_LIB.h"
#include "ble/setup.h"
#include "debug.h"
#include "indexed.h"
#include "ISP583.h"
#include "peer_sync.h"

#define PEER_RETRY_EVENT 0x0001
#define PEER_POLL_EVENT 0x0002
#define PEER_TIMEOUT_EVENT 0x0004
#define PEER_RESTORE_EVENT 0x0008
#define PEER_RETRY_TICKS (1000u * 1000u / SYSTEM_TIME_MICROSEN)
#define PEER_TIMEOUT_TICKS (30u * 1000u * 1000u / SYSTEM_TIME_MICROSEN)
#define PEER_START_LEAD_TICKS (4000u * 1000u / SYSTEM_TIME_MICROSEN)
#define PEER_POLL_TICKS (100u * 1000u / SYSTEM_TIME_MICROSEN)
#define PEER_SYNC_TICKS (2000u * 1000u / SYSTEM_TIME_MICROSEN)
#define PEER_MAX_SYNC_RTT (200u * 1000u / SYSTEM_TIME_MICROSEN)
#define PEER_PLAYING 4

// The indexed/data animation region ends at 0x7000. Reserve the next page.
#define PEER_STORAGE_OFFSET 0x7000u
#define PEER_STORAGE_MAGIC 0x31504742u

typedef struct {
	uint32_t magic, session, animation_crc;
	uint8_t group_size, role, address[B_ADDR_LEN];
	uint32_t checksum;
} peer_record_t;
#define PEER_ROLE_LEADER 1
#define PEER_ROLE_FOLLOWER 2
#define PEER_WAITING 1
#define PEER_STARTING 2
#define PEER_FAILED 3

static tmosTaskID peer_task_id = INVALID_TASK_ID;
static uint8_t central_ready;
static uint8_t role;
static uint8_t state;
static uint8_t group_size;
static uint8_t peer_count;
static uint32_t session_id;
static uint32_t start_deadline;
static uint8_t leader_address[B_ADDR_LEN];
static uint16_t peer_connections[PERIPHERAL_MAX_CONNECTION];
static uint16_t central_handle = GAP_CONNHANDLE_INIT;
static uint16_t control_handle;
static uint32_t read_started_at;
static uint8_t discovery_complete;
static uint8_t peer_started;
static uint8_t recovering;
static uint8_t discovery_armed;
static gapBondCBs_t bond_managers;

static void on_central_event(gapRoleEvent_t *event);

static gapCentralRoleCB_t central_callbacks = {
	NULL,
	on_central_event,
	NULL
};

static uint32_t read_le32(const uint8_t *value)
{
	return BUILD_UINT32(value[0], value[1], value[2], value[3]);
}

static void write_le32(uint8_t *value, uint32_t number)
{
	for (unsigned i = 0; i < 4; i++)
		value[i] = number >> (i * 8);
}

static uint32_t record_checksum(const peer_record_t *record)
{
	const uint8_t *bytes = (const uint8_t *)record;
	uint32_t checksum = 2166136261u;
	for (unsigned i = 0; i < offsetof(peer_record_t, checksum); i++)
		checksum = (checksum ^ bytes[i]) * 16777619u;
	return checksum;
}

uint8_t peer_sync_forget_saved(void)
{
	uint32_t magic;
	return !EEPROM_READ(PEER_STORAGE_OFFSET, &magic, sizeof(magic)) &&
		(magic != PEER_STORAGE_MAGIC ||
		 !EEPROM_ERASE(PEER_STORAGE_OFFSET, EEPROM_PAGE_SIZE));
}

uint8_t peer_sync_save(uint32_t session, uint32_t animation_crc)
{
	if (!session || session != session_id || state != PEER_WAITING)
		return 0;
	peer_record_t record = {
		.magic = PEER_STORAGE_MAGIC,
		.session = session,
		.animation_crc = animation_crc,
		.group_size = group_size,
		.role = role,
	};
	memcpy(record.address, leader_address, sizeof(record.address));
	record.checksum = record_checksum(&record);

	peer_record_t previous;
	if (EEPROM_READ(PEER_STORAGE_OFFSET, &previous, sizeof(previous)))
		return 0;
	if (!memcmp(&record, &previous, sizeof(record)))
		return 1;
	return !EEPROM_ERASE(PEER_STORAGE_OFFSET, EEPROM_PAGE_SIZE) &&
		!EEPROM_WRITE(PEER_STORAGE_OFFSET, &record, sizeof(record));
}

uint32_t peer_sync_restore(uint32_t animation_crc)
{
	peer_record_t record;
	if (EEPROM_READ(PEER_STORAGE_OFFSET, &record, sizeof(record)) ||
	    record.magic != PEER_STORAGE_MAGIC || record.animation_crc != animation_crc ||
	    record.checksum != record_checksum(&record) ||
	    !peer_sync_configure(record.session, record.group_size, record.role, record.address))
		return 0;
	recovering = 1;
	if (!tmos_start_task(peer_task_id, PEER_RESTORE_EVENT, PEER_RETRY_TICKS)) {
		peer_sync_cancel();
		return 0;
	}
	return session_id;
}

static uint8_t follower_active(void)
{
	return role == PEER_ROLE_FOLLOWER &&
		(state == PEER_WAITING || state == PEER_STARTING);
}

static void schedule_follower_retry(void)
{
	if (follower_active() && peer_task_id != INVALID_TASK_ID)
		tmos_start_task(peer_task_id, PEER_RETRY_EVENT, PEER_RETRY_TICKS);
}

static void read_peer_status(void)
{
	if (central_handle == GAP_CONNHANDLE_INIT)
		return;

	read_started_at = TMOS_GetSystemClock();
	if (!discovery_complete) {
		attReadByTypeReq_t request = {
			.startHandle = 1,
			.endHandle = 0xFFFF,
			.type = {2, {0x5E, 0xF0}},
		};
		if (GATT_ReadUsingCharUUID(central_handle, &request, peer_task_id)
		    != SUCCESS)
			schedule_follower_retry();
		return;
	}

	attReadReq_t request = {.handle = control_handle};
	if (GATT_ReadCharValue(central_handle, &request, peer_task_id) != SUCCESS)
		schedule_follower_retry();
}

static void process_peer_status(const uint8_t *value, uint16_t length,
				uint32_t received_at)
{
	if (length != 13 || read_le32(value + 1) != session_id) {
		schedule_follower_retry();
		return;
	}

	uint32_t rtt = received_at - read_started_at;
	uint32_t timing = read_le32(value + 9);
	uint32_t poll_ticks = PEER_POLL_TICKS;

	switch (value[0]) {
	case PEER_PLAYING:
		if (rtt <= PEER_MAX_SYNC_RTT) {
			indexed_align_peer_playback(timing + rtt / 2, !peer_started);
			peer_started = recovering = 1;
			state = PEER_STARTING;
			tmos_stop_task(peer_task_id, PEER_TIMEOUT_EVENT);
			poll_ticks = PEER_SYNC_TICKS;
		}
		break;
	case PEER_STARTING:
		if (!peer_started && rtt <= PEER_MAX_SYNC_RTT) {
			uint32_t midpoint = read_started_at + rtt / 2;
			uint32_t local_deadline = timing - (read_le32(value + 5) - midpoint);
			if (indexed_peer_schedule_start(session_id, local_deadline)) {
				start_deadline = local_deadline;
				peer_started = 1;
				state = PEER_STARTING;
			}
		}
		break;
	case PEER_WAITING:
		if (state == PEER_STARTING) {
			indexed_cancel_scheduled_start();
			peer_started = 0;
			state = PEER_WAITING;
		}
		break;
	case PEER_FAILED:
		indexed_cancel_scheduled_start();
		if (recovering) {
			state = PEER_WAITING;
			peer_started = 0;
			GAPRole_TerminateLink(central_handle);
		} else {
			state = PEER_FAILED;
		}
		return;
	}
	tmos_start_task(peer_task_id, PEER_POLL_EVENT, poll_ticks);
}

static void on_gatt_message(gattMsgEvent_t *message)
{
	if (message->connHandle != central_handle)
		return;
	if (message->hdr.status == bleTimeout) {
		GAPRole_TerminateLink(central_handle);
		return;
	}
	if (message->hdr.status != SUCCESS)
		return;

	if (message->method == ATT_READ_BY_TYPE_RSP) {
		attReadByTypeRsp_t *response = &message->msg.readByTypeRsp;
		if (response->numPairs && response->len >= 15) {
			control_handle = BUILD_UINT16(
				response->pDataList[0], response->pDataList[1]);
			discovery_complete = 1;
			process_peer_status(response->pDataList + 2,
					    response->len - 2,
					    TMOS_GetSystemClock());
		} else {
			schedule_follower_retry();
		}
		return;
	}

	if (message->method == ATT_READ_RSP) {
		attReadRsp_t *response = &message->msg.readRsp;
		process_peer_status(response->pValue, response->len,
				    TMOS_GetSystemClock());
		return;
	}

	if (message->method == ATT_ERROR_RSP) {
		schedule_follower_retry();
	}
}

static uint16_t peer_task(tmosTaskID task_id, uint16_t events)
{
	if (events & SYS_EVENT_MSG) {
		uint8_t *message = tmos_msg_receive(task_id);
		if (message) {
			tmos_event_hdr_t *header = (tmos_event_hdr_t *)message;
			if (header->event == GATT_MSG_EVENT) {
				gattMsgEvent_t *response = (gattMsgEvent_t *)message;
				on_gatt_message(response);
				if (response->hdr.status == SUCCESS)
					GATT_bm_free(&response->msg, response->method);
			}
			tmos_msg_deallocate(message);
		}
		return events ^ SYS_EVENT_MSG;
	}

	if (events & PEER_RESTORE_EVENT) {
		peer_sync_begin(session_id);
		return events ^ PEER_RESTORE_EVENT;
	}

	if (events & PEER_RETRY_EVENT) {
		if (follower_active()) {
			if (central_handle != GAP_CONNHANDLE_INIT) {
				read_peer_status();
			} else if (GAPRole_CentralEstablishLink(
				    FALSE, FALSE, ADDRTYPE_PUBLIC,
				    leader_address) != SUCCESS)
				schedule_follower_retry();
		}
		return events ^ PEER_RETRY_EVENT;
	}

	if (events & PEER_TIMEOUT_EVENT) {
		if (state == PEER_WAITING) {
			state = PEER_FAILED;
			tmos_stop_task(peer_task_id, PEER_RETRY_EVENT);
			tmos_stop_task(peer_task_id, PEER_POLL_EVENT);
			if (central_handle != GAP_CONNHANDLE_INIT)
				GAPRole_TerminateLink(central_handle);
			for (unsigned i = 0; i < sizeof(peer_connections) / sizeof(peer_connections[0]); i++)
				if (peer_connections[i] != GAP_CONNHANDLE_INIT)
					GAPRole_TerminateLink(peer_connections[i]);
			ble_disable_advertise();
		}
		return events ^ PEER_TIMEOUT_EVENT;
	}

	if (events & PEER_POLL_EVENT) {
		if (follower_active() && discovery_complete)
			read_peer_status();
		return events ^ PEER_POLL_EVENT;
	}

	return 0;
}

static void on_central_event(gapRoleEvent_t *event)
{
	if (event->gap.opcode == GAP_LINK_ESTABLISHED_EVENT) {
		if (event->linkCmpl.hdr.status != SUCCESS ||
		    !follower_active()) {
			if (event->linkCmpl.hdr.status == SUCCESS)
				GAPRole_TerminateLink(
					event->linkCmpl.connectionHandle);
			schedule_follower_retry();
			return;
		}
		central_handle = event->linkCmpl.connectionHandle;
		control_handle = 0;
		discovery_complete = 0;
		tmos_stop_task(peer_task_id, PEER_RETRY_EVENT);
		read_peer_status();
		return;
	}

	if (event->gap.opcode == GAP_LINK_TERMINATED_EVENT &&
	    event->linkTerminate.connectionHandle == central_handle) {
		central_handle = GAP_CONNHANDLE_INIT;
		control_handle = 0;
		discovery_complete = 0;
		if (state == PEER_STARTING) {
			uint8_t pending = indexed_start_pending();
			indexed_cancel_scheduled_start();
			if (!pending)
				recovering = 1;
			state = recovering ? PEER_WAITING : PEER_FAILED;
			peer_started = 0;
		}
		schedule_follower_retry();
	}
}

void peer_sync_init(void)
{
	peer_task_id = TMOS_ProcessEventRegister(peer_task);
	if (GAPRole_CentralInit() != SUCCESS || peer_task_id == INVALID_TASK_ID)
		return;
	if (GAPRole_CentralStartDevice(peer_task_id, &bond_managers,
				       &central_callbacks) == SUCCESS) {
		central_ready = 1;
		GATT_RegisterForInd(peer_task_id);
	}
}

uint8_t peer_sync_configure(uint32_t session, uint8_t new_group_size,
			    uint8_t new_role,
			    const uint8_t address[B_ADDR_LEN])
{
	if (peer_task_id == INVALID_TASK_ID || !session || new_group_size < 2 ||
	    new_group_size > PERIPHERAL_MAX_CONNECTION + 1 ||
	    (new_role != PEER_ROLE_LEADER && new_role != PEER_ROLE_FOLLOWER) ||
	    (new_role == PEER_ROLE_FOLLOWER && !address))
		return 0;
	if (new_role == PEER_ROLE_FOLLOWER && !central_ready)
		return 0;

	peer_sync_cancel();
	role = new_role;
	state = PEER_WAITING;
	group_size = new_group_size;
	session_id = session;
	start_deadline = 0;
	if (address)
		memcpy(leader_address, address, B_ADDR_LEN);
	return 1;
}

uint8_t peer_sync_begin(uint32_t session)
{
	if (!session || session != session_id || state != PEER_WAITING)
		return 0;
	if (discovery_armed)
		return 1;
	discovery_armed = 1;
	if (role == PEER_ROLE_LEADER) {
		peer_count = 0;
		for (unsigned i = 0; i < sizeof(peer_connections) / sizeof(peer_connections[0]); i++)
			peer_connections[i] = GAP_CONNHANDLE_INIT;
		ble_enable_advertise();
		if (!recovering)
			tmos_start_task(peer_task_id, PEER_TIMEOUT_EVENT, PEER_TIMEOUT_TICKS);
		return 1;
	}
	if (role == PEER_ROLE_FOLLOWER && central_ready) {
		if (GAPRole_CentralEstablishLink(FALSE, FALSE, ADDRTYPE_PUBLIC,
						 leader_address) != SUCCESS)
			schedule_follower_retry();
		tmos_start_task(peer_task_id, PEER_RETRY_EVENT,
				PEER_RETRY_TICKS);
		if (!recovering)
			tmos_start_task(peer_task_id, PEER_TIMEOUT_EVENT, PEER_TIMEOUT_TICKS);
		return 1;
	}
	return 0;
}

void peer_sync_cancel(void)
{
	if (peer_task_id != INVALID_TASK_ID) {
		tmos_stop_task(peer_task_id, PEER_RETRY_EVENT);
		tmos_stop_task(peer_task_id, PEER_POLL_EVENT);
		tmos_stop_task(peer_task_id, PEER_TIMEOUT_EVENT);
		tmos_stop_task(peer_task_id, PEER_RESTORE_EVENT);
	}
	if (central_handle != GAP_CONNHANDLE_INIT)
		GAPRole_TerminateLink(central_handle);
	for (unsigned i = 0; role == PEER_ROLE_LEADER && i < PERIPHERAL_MAX_CONNECTION; i++)
		if (peer_connections[i] != GAP_CONNHANDLE_INIT)
			GAPRole_TerminateLink(peer_connections[i]);
	role = 0;
	state = 0;
	recovering = discovery_armed = 0;
	group_size = 0;
	peer_count = 0;
	session_id = 0;
	start_deadline = 0;
	central_handle = GAP_CONNHANDLE_INIT;
	control_handle = 0;
	discovery_complete = 0;
	peer_started = 0;
	for (unsigned i = 0; i < sizeof(peer_connections) / sizeof(peer_connections[0]); i++)
		peer_connections[i] = GAP_CONNHANDLE_INIT;
	memset(leader_address, 0, sizeof(leader_address));
}

uint8_t peer_sync_wait_before_commit(uint32_t session)
{
	return session && session == session_id &&
		role != 0 && state == PEER_WAITING;
}

uint8_t peer_sync_accepting_connections(void)
{
	return role == PEER_ROLE_LEADER && discovery_armed &&
		(state == PEER_WAITING || state == PEER_STARTING) &&
		peer_count < group_size - 1;
}

uint8_t peer_sync_controls_advertising(void)
{
	return role == PEER_ROLE_LEADER && state != 0;
}

void peer_sync_peripheral_connected(uint16_t conn_handle)
{
	if (!peer_sync_accepting_connections())
		return;
	int free_slot = -1;
	for (unsigned i = 0; i < PERIPHERAL_MAX_CONNECTION; i++) {
		if (peer_connections[i] == conn_handle)
			return;
		if (free_slot < 0 && peer_connections[i] == GAP_CONNHANDLE_INIT)
			free_slot = i;
	}
	if (free_slot < 0)
		return;
	peer_connections[free_slot] = conn_handle;
	peer_count++;

	if (state == PEER_WAITING && peer_count >= group_size - 1) {
		state = PEER_STARTING;
		start_deadline = TMOS_GetSystemClock() + PEER_START_LEAD_TICKS;
		if (!indexed_peer_schedule_start(session_id, start_deadline)) {
			state = PEER_FAILED;
			ble_disable_advertise();
		}
		tmos_stop_task(peer_task_id, PEER_TIMEOUT_EVENT);
		tmos_stop_task(peer_task_id, PEER_RETRY_EVENT);
	}
}

void peer_sync_peripheral_disconnected(uint16_t conn_handle)
{
	if (role != PEER_ROLE_LEADER)
		return;
	// The phone also disconnects after beginning discovery. Only a lost
	// follower can invalidate the scheduled group start.
	uint8_t is_peer = 0;
	for (unsigned i = 0; i < sizeof(peer_connections) / sizeof(peer_connections[0]); i++)
		if (peer_connections[i] == conn_handle) {
			is_peer = 1;
			break;
		}
	if (!is_peer)
		return;
	if (state == PEER_STARTING && indexed_start_pending()) {
		indexed_cancel_scheduled_start();
		state = recovering ? PEER_WAITING : PEER_FAILED;
		if (!recovering) {
			for (unsigned i = 0; i < PERIPHERAL_MAX_CONNECTION; i++)
				if (peer_connections[i] != conn_handle &&
				    peer_connections[i] != GAP_CONNHANDLE_INIT)
					GAPRole_TerminateLink(peer_connections[i]);
			ble_disable_advertise();
		}
	}
	for (unsigned i = 0; i < sizeof(peer_connections) / sizeof(peer_connections[0]); i++) {
		if (peer_connections[i] == conn_handle) {
			peer_connections[i] = GAP_CONNHANDLE_INIT;
			if (peer_count)
				peer_count--;
			break;
		}
	}
}

uint8_t peer_sync_read_status(uint8_t *value, uint16_t offset,
			      uint16_t max_len, uint16_t *length)
{
	uint8_t status[13] = {0};
	uint32_t now = TMOS_GetSystemClock();
	uint32_t timing = start_deadline;
	status[0] = state;
	if (role == PEER_ROLE_LEADER && state == PEER_STARTING &&
	    !indexed_start_pending() && indexed_playback_position(now, &timing))
		status[0] = PEER_PLAYING;
	write_le32(status + 1, session_id);
	write_le32(status + 5, now);
	write_le32(status + 9, timing);
	if (offset > sizeof(status))
		return ATT_ERR_INVALID_OFFSET;
	*length = MIN(sizeof(status) - offset, max_len);
	tmos_memcpy(value, status + offset, *length);
	return SUCCESS;
}
