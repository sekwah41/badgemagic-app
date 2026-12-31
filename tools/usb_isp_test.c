/* cc -std=c11 tools/usb_isp_test.c -o /tmp/usb-isp-test && /tmp/usb-isp-test */
#include <assert.h>
#include <stdio.h>
#include "../src/usb/isp.h"

int main(void)
{
	assert(badge_usb_isp_request(0xc0, 0x52, 0x424d, 0x4953, 16) == BADGE_USB_ISP_QUERY);
	assert(badge_usb_isp_request(0x40, 0x52, 0x424d, 0x4953, 0) == BADGE_USB_ISP_ENTER);
	/* Wrong direction, recipient, request, magic, or payload must never erase. */
	assert(badge_usb_isp_request(0x00, 0x52, 0x424d, 0x4953, 0) == BADGE_USB_ISP_INVALID);
	assert(badge_usb_isp_request(0x41, 0x52, 0x424d, 0x4953, 0) == BADGE_USB_ISP_INVALID);
	assert(badge_usb_isp_request(0x40, 0x51, 0x424d, 0x4953, 0) == BADGE_USB_ISP_INVALID);
	assert(badge_usb_isp_request(0x40, 0x52, 0x424c, 0x4953, 0) == BADGE_USB_ISP_INVALID);
	assert(badge_usb_isp_request(0x40, 0x52, 0x424d, 0x4952, 0) == BADGE_USB_ISP_INVALID);
	assert(badge_usb_isp_request(0x40, 0x52, 0x424d, 0x4953, 1) == BADGE_USB_ISP_INVALID);
	assert(badge_usb_isp_request(0xc0, 0x52, 0x424d, 0x4953, 0) == BADGE_USB_ISP_INVALID);
	puts("USB ISP request checks passed");
}
