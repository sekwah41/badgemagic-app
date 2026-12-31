#include "utils.h"

#include "CH583SFR.h"

#include "../setup.h"
#include "../../power.h"
#include "../../ngctrl.h"
#include "../../indexed.h"
#include "../../legacyctrl.h"
#include "../../debug.h"
#include "../../peer_sync.h"

static const uint16_t ServiceUUID = 0xF055;
static const gattAttrType_t service = {2, (uint8_t *)&ServiceUUID};

static const uint16_t TxCharUUID = 0xF056;
static uint8_t TxCharProps = GATT_PROP_READ | GATT_PROP_NOTIFY;
static uint8_t TxCharVal[256];
static uint16_t TxLen;

static const uint16_t IndexedCharUUID = 0xF058;
static const uint16_t CapacityCharUUID = 0xF059;
static const uint16_t CapacityV2CharUUID = 0xF05A;
static const uint16_t CapacityV3CharUUID = 0xF05B;
static const uint16_t SessionCharUUID = 0xF05C;
static const uint16_t MacAddressCharUUID = 0xF05D;
static const uint16_t PeerStatusCharUUID = 0xF05E;
static uint8_t SessionCharVal[20];
static uint8_t CapacityCharProps = GATT_PROP_READ;
static uint8_t CapacityCharVal[4];
static uint8_t MacAddressCharProps = GATT_PROP_READ;
static uint8_t PeerStatusCharProps = GATT_PROP_READ | GATT_PROP_WRITE;
static const uint16_t RxCharUUID = 0xF057;
static uint8_t RxCharProps = GATT_PROP_WRITE;
#define RxCharVal TxCharVal
static gattCharCfg_t TxCCCD[1];

static gattAttribute_t attr_table[] = {
	ATTR_DECLAR(primaryServiceUUID, 2, GATT_PERMIT_READ, &service),

	CHAR_DECLAR(&RxCharProps),
	CHAR_VAL_DECLAR(&RxCharUUID, 2, GATT_PERMIT_WRITE, RxCharVal),

	CHAR_DECLAR(&TxCharProps),
	CHAR_VAL_DECLAR(&TxCharUUID, 2, GATT_PERMIT_READ, TxCharVal),
	ATTR_DECLAR(clientCharCfgUUID, 2, GATT_PERMIT_READ | GATT_PERMIT_WRITE, TxCCCD),

	CHAR_DECLAR(&RxCharProps),
	CHAR_VAL_DECLAR(&IndexedCharUUID, 2, GATT_PERMIT_WRITE, RxCharVal),
	CHAR_DECLAR(&CapacityCharProps),
	CHAR_VAL_DECLAR(&CapacityCharUUID, 2, GATT_PERMIT_READ, CapacityCharVal),
	CHAR_DECLAR(&CapacityCharProps),
	CHAR_VAL_DECLAR(&CapacityV2CharUUID, 2, GATT_PERMIT_READ, CapacityCharVal),
	CHAR_DECLAR(&CapacityCharProps),
	CHAR_VAL_DECLAR(&CapacityV3CharUUID, 2, GATT_PERMIT_READ, CapacityCharVal),
	CHAR_DECLAR(&CapacityCharProps),
	CHAR_VAL_DECLAR(&SessionCharUUID, 2, GATT_PERMIT_READ, SessionCharVal),
	CHAR_DECLAR(&MacAddressCharProps),
	CHAR_VAL_DECLAR(&MacAddressCharUUID, 2, GATT_PERMIT_READ, NULL),
	CHAR_DECLAR(&PeerStatusCharProps),
	CHAR_VAL_DECLAR(&PeerStatusCharUUID, 2, GATT_PERMIT_READ | GATT_PERMIT_WRITE, NULL),
};

#define notiAttr attr_table[4]


static bStatus_t write_handler(uint16 connHandle, gattAttribute_t *pAttr,
				uint8 *pValue, uint16 len, uint16 offset, uint8 method)
{
	PRINT("ble: write_handler(): connHandle: %04X\n", connHandle);

	if (!gattPermitWrite(pAttr->permissions)) {
		return ATT_ERR_WRITE_NOT_PERMITTED;
	}

	uint16_t uuid = BUILD_UINT16(pAttr->type.uuid[0], pAttr->type.uuid[1]);
	if(uuid == GATT_CLIENT_CHAR_CFG_UUID) {
		bStatus_t ret = GATTServApp_ProcessCCCWriteReq(connHandle, pAttr, pValue, len,
				offset, GATT_CLIENT_CFG_NOTIFY);
		PRINT("ble: CCCD changed: %02X\n", TxCCCD->value);
		return ret;
	}

	if (uuid == PeerStatusCharUUID)
		return !offset && peer_sync_join(connHandle, pValue, len) ? SUCCESS : ATT_ERR_UNLIKELY;

	if (uuid == IndexedCharUUID) {
		if (offset || indexed_usb_active() || !legacy_is_authorized())
			return ATT_ERR_UNLIKELY;
		return indexed_command(pValue, len) ? SUCCESS : ATT_ERR_UNLIKELY;
	}

	if (uuid == RxCharUUID) {
		return ng_parse(pValue, len);
	}

	return ATT_ERR_ATTR_NOT_FOUND;
}

static bStatus_t read_handler(uint16_t connHandle, gattAttribute_t *pAttr,
				uint8_t *pValue, uint16_t *pLen, uint16_t offset,
				uint16_t maxLen, uint8_t method)
{
	if (!gattPermitRead(pAttr->permissions)) {
		return ATT_ERR_READ_NOT_PERMITTED;
	}

	uint16_t uuid = BUILD_UINT16(pAttr->type.uuid[0], pAttr->type.uuid[1]);
	if (uuid == SessionCharUUID) {
		if (!legacy_is_authorized())
			return ATT_ERR_UNLIKELY;
		if (offset > sizeof(SessionCharVal))
			return ATT_ERR_INVALID_OFFSET;
		indexed_session_status(SessionCharVal);
		*pLen = MIN(sizeof(SessionCharVal) - offset, maxLen);
		tmos_memcpy(pValue, SessionCharVal + offset, *pLen);
		return SUCCESS;
	}
	if (uuid == MacAddressCharUUID) {
		uint8_t address[6];
		if (offset > sizeof(address))
			return ATT_ERR_INVALID_OFFSET;
		ble_get_mac_address(address);
		*pLen = MIN(sizeof(address) - offset, maxLen);
		tmos_memcpy(pValue, address + offset, *pLen);
		return SUCCESS;
	}
	if (uuid == PeerStatusCharUUID)
		return peer_sync_read_status(pValue, offset, maxLen, pLen);
	if (uuid == CapacityCharUUID || uuid == CapacityV2CharUUID || uuid == CapacityV3CharUUID) {
		uint32_t capacity = uuid == CapacityCharUUID ?
			indexed_storage_capacity() : indexed_storage_capacity_v2();
		if (offset > 4)
			return ATT_ERR_INVALID_OFFSET;
		*pLen = MIN(4 - offset, maxLen);
		for (uint16_t i = 0; i < *pLen; i++)
			pValue[i] = capacity >> (8 * (offset + i));
		return SUCCESS;
	}
	if(uuid == GATT_CLIENT_CHAR_CFG_UUID) {
		*pLen = 2;
		tmos_memcpy(pValue, pAttr->pValue, *pLen);
		return SUCCESS;
	}

	if (uuid == TxCharUUID) {
		*pLen = MIN(TxLen-offset, maxLen);
		tmos_memcpy(pValue, &pAttr->pValue[offset], *pLen);
		return SUCCESS;
	}

	return ATT_ERR_ATTR_NOT_FOUND;
}

static gattServiceCBs_t service_handlers = {
	read_handler,
	write_handler,
	NULL
};

static void connStatus_handler(uint16 connHandle, uint8 changeType)
{
	if(connHandle == LOOPBACK_CONNHANDLE)
		return;

	// Reset ClientCharConfig if connection has dropped
	if((changeType == LINKDB_STATUS_UPDATE_REMOVED)
				|| ((changeType == LINKDB_STATUS_UPDATE_STATEFLAGS)
				&& (!linkDB_Up(connHandle)))) {
		if (!indexed_usb_active())
			indexed_cancel();
		GATTServApp_InitCharCfg(connHandle, TxCCCD);
	}
}

int ng_registerService()
{
	uint8 status = SUCCESS;
	GATTServApp_InitCharCfg(INVALID_CONNHANDLE, TxCCCD);
	linkDB_Register(connStatus_handler);

	status = GATTServApp_RegisterService(attr_table,
				GATT_NUM_ATTRS(attr_table),
				GATT_MAX_ENCRYPT_KEY_SIZE,
				&service_handlers);
	return (status);
}

static uint8 isNotifyEnabled(uint16 connHandle)
{
	uint16_t val = GATTServApp_ReadCharCfg(connHandle, TxCCCD);
	return val & GATT_CLIENT_CFG_NOTIFY;
}
/**
 * @brief   Send notify to client. Currently support one client connection
 *          only.
 *
 * @param	val Value to be sent
 * @param	len length of val. This should not be larger than MTU.
 * @return	bStatus_t
 */
bStatus_t ng_notify(uint8_t *val, uint8_t len)
{
	if(!isNotifyEnabled(TxCCCD->connHandle)) {
		PRINT("ble: ng_notify() notify is not enabled\n");
		return bleIncorrectMode;
	}
	if(len > ATT_GetMTU(TxCCCD->connHandle)) {
		return bleInvalidRange;
	}

	attHandleValueNoti_t noti = {
		.handle = notiAttr.handle,
		.len = len
	};
	noti.pValue = GATT_bm_alloc(TxCCCD->connHandle, ATT_HANDLE_VALUE_NOTI,
				len, NULL, 0);
	if (noti.pValue == NULL) {
		return bleMemAllocError;
	}

	tmos_memcpy(noti.pValue, val, len);

	bStatus_t ret = GATT_Notification(TxCCCD->connHandle, &noti, FALSE);
	GATT_bm_free((gattMsg_t *)&noti, ATT_HANDLE_VALUE_NOTI);
	if (ret != SUCCESS) {
		PRINT("ble: noti sending failed\n");
		return ret;
	}

	PRINT("ble: noti sent\n");
	return SUCCESS;
}
