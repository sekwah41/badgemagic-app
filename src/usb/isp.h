#ifndef BADGE_USB_ISP_H
#define BADGE_USB_ISP_H

#include <stdint.h>

#define BADGE_USB_ISP_REQUEST 0x52
#define BADGE_USB_ISP_VALUE 0x424d
#define BADGE_USB_ISP_INDEX 0x4953
#define BADGE_USB_ISP_INFO_SIZE 16

enum badge_usb_isp_request {
	BADGE_USB_ISP_INVALID,
	BADGE_USB_ISP_QUERY,
	BADGE_USB_ISP_ENTER,
};

/* Device-recipient vendor requests only; never interpret bitmap data as ISP. */
static inline enum badge_usb_isp_request badge_usb_isp_request(
	uint8_t type, uint8_t request, uint16_t value, uint16_t index, uint16_t length)
{
	if (request != BADGE_USB_ISP_REQUEST || value != BADGE_USB_ISP_VALUE ||
	    index != BADGE_USB_ISP_INDEX)
		return BADGE_USB_ISP_INVALID;
	if (type == 0xc0 && length == BADGE_USB_ISP_INFO_SIZE)
		return BADGE_USB_ISP_QUERY;
	if (type == 0x40 && length == 0)
		return BADGE_USB_ISP_ENTER;
	return BADGE_USB_ISP_INVALID;
}

#endif
