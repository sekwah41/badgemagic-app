/* Host regression checks for the actual USB control/descriptor code.
 * cc -std=c11 -fsanitize=address,undefined \
 *   -I CH5xx_ble_firmware_library/StdPeriphDriver/inc \
 *   tools/usb_control_test.c -o /tmp/usb-control-test && /tmp/usb-control-test
 */
#include <assert.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include "CH583SFR.h"

/* Use real SDK packet layouts but replace hardware registers with RAM. */
#define __CH58x_COMM_H__
#define __INTERRUPT
#define __HIGH_CODE
#define VERSION "v0.2-test0"
static uint8_t test_ctrl[8], test_tx_len[8];
static uint8_t test_int_st, test_int_fg, test_rx_len, test_address, test_mis_st;
#undef R8_USB_INT_ST
#define R8_USB_INT_ST test_int_st
#undef R8_USB_INT_FG
#define R8_USB_INT_FG test_int_fg
#undef R8_USB_RX_LEN
#define R8_USB_RX_LEN test_rx_len
#undef R8_USB_DEV_AD
#define R8_USB_DEV_AD test_address
#undef R8_USB_MIS_ST
#define R8_USB_MIS_ST test_mis_st
#undef R8_UEP0_CTRL
#define R8_UEP0_CTRL test_ctrl[0]
#undef R8_UEP0_T_LEN
#define R8_UEP0_T_LEN test_tx_len[0]
#undef R8_UEP1_CTRL
#define R8_UEP1_CTRL test_ctrl[1]
#undef R8_UEP1_T_LEN
#define R8_UEP1_T_LEN test_tx_len[1]
#undef R8_UEP2_CTRL
#define R8_UEP2_CTRL test_ctrl[2]
#undef R8_UEP2_T_LEN
#define R8_UEP2_T_LEN test_tx_len[2]
#undef R8_UEP3_CTRL
#define R8_UEP3_CTRL test_ctrl[3]
#undef R8_UEP3_T_LEN
#define R8_UEP3_T_LEN test_tx_len[3]
#undef R8_UEP4_CTRL
#define R8_UEP4_CTRL test_ctrl[4]
#undef R8_UEP4_T_LEN
#define R8_UEP4_T_LEN test_tx_len[4]
#undef R8_UEP5_CTRL
#define R8_UEP5_CTRL test_ctrl[5]
#undef R8_UEP5_T_LEN
#define R8_UEP5_T_LEN test_tx_len[5]
#undef R8_UEP6_CTRL
#define R8_UEP6_CTRL test_ctrl[6]
#undef R8_UEP6_T_LEN
#define R8_UEP6_T_LEN test_tx_len[6]
#undef R8_UEP7_CTRL
#define R8_UEP7_CTRL test_ctrl[7]
#undef R8_UEP7_T_LEN
#define R8_UEP7_T_LEN test_tx_len[7]

static uint32_t test_unique_id(void *buffer) {
    const uint8_t uid[8] = {1, 2, 3, 4, 5, 6, 7, 8};
    memcpy(buffer, uid, sizeof(uid));
    return 0;
}
#define GET_UNIQUE_ID(buffer) test_unique_id(buffer)

void (*if_handlers[256])(USB_SETUP_REQ *request);
void (*ep_handlers[8])(void);
static USB_CFG_DESCR test_config = {.bLength = 9, .wTotalLength = 9};
uint8_t *cfg_desc = (uint8_t *)&test_config;
static unsigned isp_requests, interface_requests;
void usb_midi_reset(void) {}
uint8_t usb_request_isp(void) { isp_requests++; return 1; }
void print_setuppk(USB_SETUP_REQ *request) {}
void print_status_reg(void) {}
void print_intflag_reg(void) {}
int ep_cb_register(int ep, void (*cb)(void)) { ep_handlers[ep] = cb; return 0; }
void dma_register(uint8_t ep, void *buf) {}

#include "../src/usb/utils.c"
#include "../src/usb/dev.c"
#include "../src/usb/ctrl.c"

static void setup(uint8_t type, uint8_t req, uint16_t value, uint16_t index, uint16_t length)
{
    USB_SETUP_REQ request = {type, req, value, index, length};
    memcpy(ep0buf, &request, sizeof(request));
    test_int_st = UIS_TOKEN_SETUP;
    route_enpoints();
}

static void interface_query(USB_SETUP_REQ *request)
{
    static uint8_t payload = 1; // Would be misread as an interface recipient.
    interface_requests++;
    ctrl_start_load_block(&payload, 1);
}

int main(void)
{
    ctrl_init();
    setup(0x80, USB_GET_DESCRIPTOR, USB_DESCR_TYP_DEVICE << 8, 0, 8);
    assert(test_tx_len[0] == 8);
    assert(memcmp(ep0buf, &dev_desc, 8) == 0);

    setup(0x80, USB_GET_DESCRIPTOR, USB_DESCR_TYP_CONFIG << 8, 0, 255);
    assert(test_tx_len[0] == sizeof(test_config));
    assert(memcmp(ep0buf, &test_config, sizeof(test_config)) == 0);

    setup(0x80, USB_GET_DESCRIPTOR, (USB_DESCR_TYP_STRING << 8) | 3, 0, 255);
    assert(test_tx_len[0] == sizeof(serial_number));
    assert(ep0buf[0] == sizeof(serial_number));

    setup(0x80, USB_GET_DESCRIPTOR, (USB_DESCR_TYP_STRING << 8) | 255, 0, 255);
    assert((test_ctrl[0] & MASK_UEP_T_RES) == UEP_T_RES_STALL);

    setup(0xc0, 0x52, 0x424d, 0x4953, 16);
    assert(test_tx_len[0] == 16);
    assert(memcmp(ep0buf, "BMISP\1\1\0", 8) == 0);
    assert(ep0buf[8] == 1 && ep0buf[15] == 8);
    setup(0x40, 0x52, 0x424d, 0x4953, 0);
    assert(isp_requests == 1); // Each SETUP is dispatched once.

    if_handlers[0] = interface_query;
    setup(0x81, USB_GET_DESCRIPTOR, 0, 0, 1);
    assert(interface_requests == 1);
    test_int_st = UIS_TOKEN_IN;
    route_enpoints();
    assert(interface_requests == 1); // Reply data is not another SETUP.
    assert((test_ctrl[0] & MASK_UEP_T_RES) == UEP_T_RES_NAK);

    address = 7;
    test_address = 0x55;
    test_rx_len = 0;
    test_int_st = UIS_TOKEN_OUT;
    route_enpoints();
    assert(test_address == 0x55); // OUT status does not apply a pending address.

    handle_busReset();
    test_int_st = UIS_TOKEN_IN;
    route_enpoints();
    assert(test_address == 0 && address == 0);
    puts("USB enumeration and ISP control checks passed");
    return 0;
}
