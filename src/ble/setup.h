#ifndef __BLE_SETUP_H__
#define __BLE_SETUP_H__

#include <stdint.h>

#ifndef CENTRAL_MAX_CONNECTION
#define CENTRAL_MAX_CONNECTION 1
#endif

#ifndef PERIPHERAL_MAX_CONNECTION
#define PERIPHERAL_MAX_CONNECTION 3
#endif

void tmos_clockInit(void);
void ble_hardwareInit(void);
void peripheral_init(void);

void ble_enable_advertise();
void ble_disable_advertise();
void ble_stop_after_upload(void);
void ble_disconnect(void);
void ble_get_mac_address(uint8_t address[6]);

#endif /* __BLE_SETUP_H__ */
