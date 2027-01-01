#include "CH58x_common.h"
#include "CH58x_sys.h"
#include "CH58xBLE_LIB.h"

#include "leddrv.h"
#include "button.h"
#include "bmlist.h"
#include "resource.h"
#include "animation.h"
#include "font.h"
#include "font3x5.h"
#include "res/boykisser_charging.h"
#if HW_KEY_COUNT == 4
#include "auxbtn.h"
#endif
#include "game.h"
#include "flappy.h"
#include "pong.h"

#include "power.h"
#include "data.h"
#include "indexed.h"
#include "config.h"
#include "debug.h"

#include "ble/setup.h"
#include "ble/profile.h"
#include "peer_sync.h"
#ifdef OTA_ENABLED
#include "ble/ota.h"
#endif

#include "usb/usb.h"
#include "legacyctrl.h"

#ifdef OTA_ENABLED
// Image validity marker — IAP checks this to confirm valid firmware
const uint32_t Address = 0xFFFFFFFF;
__attribute__((aligned(4))) uint32_t Image_Flag __attribute__((section(".ImageFlag"))) = (uint32_t)&Address;

// Current image slot tracker
unsigned char CurrImageFlag = 0xff;

// Whether ota_confirm_boot() has run this session, to avoid duplicate writes
static uint8_t ota_confirmed = 0;
static uint8_t ota_display_active = 0;

static void ReadImageFlag(void)
{
	OTADataFlashInfo_t p_image_flash;
	EEPROM_READ(OTA_DATAFLASH_ADD, &p_image_flash, 4);
	CurrImageFlag = p_image_flash.ImageFlag;
	if((CurrImageFlag != IMAGE_A_FLAG) && (CurrImageFlag != IMAGE_B_FLAG))
		CurrImageFlag = IMAGE_A_FLAG;
}

/*********************************************************************
 * @fn      ota_confirm_boot
 *
 * @brief   Marks the current boot as confirmed-good, per the direct-xip
 *          revert scheme (see src/ble/ota.h, modeled after MCUboot's
 *          revert mechanism: docs.mcuboot.com/design.html#direct-xip-ram-load-revert).
 *
 *          IAP sets BootPending before jumping into this slot. If APP
 *          never reaches this call before the next reset, IAP treats
 *          the previous boot as failed and reverts to the other slot.
 *
 *          Only writes to flash if not already confirmed, to avoid
 *          unnecessary EEPROM wear on every boot.
 *
 * @return  none
 *********************************************************************/
static void ota_confirm_boot(void)
{
	OTADataFlashInfo_t info;
	EEPROM_READ(OTA_DATAFLASH_ADD, (uint32_t *)&info, sizeof(info));

	if (info.BootOK == BOOT_MARK_CONFIRMED) {
		return; // already confirmed, nothing to do
	}

	uint8_t r_st, e_st, w_st;
	uint8_t block_buf[16];

	r_st = EEPROM_READ(OTA_DATAFLASH_ADD, (uint32_t *)&block_buf[0], 4);
	e_st = EEPROM_ERASE(OTA_DATAFLASH_ADD, EEPROM_PAGE_SIZE);

	info.BootOK      = BOOT_MARK_CONFIRMED;
	info.BootPending = BOOT_MARK_UNCONFIRMED; // clear pending flag too

	tmos_memcpy(block_buf, &info, sizeof(info));
	w_st = EEPROM_WRITE(OTA_DATAFLASH_ADD, (uint32_t *)&block_buf[0], 4);

	PRINT("ota_confirm_boot: flag=%02x ok=%02x r=%02x e=%02x w=%02x\n",
		info.ImageFlag, info.BootOK, r_st, e_st, w_st);
}
#endif // OTA_ENABLED

#define NEXT_STATE(v, min, max) \
				(v)++; \
				if ((v) >= (max)) \
					(v) = (min)

enum MODES {
	MENU = 0,
	NORMAL,
	DOWNLOAD,
	CLOCK,
	GAME,
	POWER_OFF,
	MODES_COUNT,
};

static int menu_cursor=0;
#define MENU_ITEMS_COUNT 5
static const char *menu_labels[] = {
	"ANIMATION",
	"BT-PAIRING",
	"CLOCK MODE",
	"GAMES",
	"OFF"
};
#define MENU_IDX_ANIMATION 0
#define MENU_IDX_BLE       1
#define MENU_IDX_CLOCK     2
#define MENU_IDX_GAMES     3
#define MENU_IDX_OFF       4

#define ANI_BASE_SPEED_T      (200000) // uS
#define ANI_MARQUE_SPEED_T    (100000) // uS
#define ANI_FLASH_SPEED_T     (500000) // uS
#define SCAN_BOOTLD_BTN_SPEED_T         (200000) // uS
#define ANI_SPEED_STRATEGY(speed_level) \
				(ANI_BASE_SPEED_T - ((speed_level) \
				* ANI_BASE_SPEED_T / 8))

#define ANI_NEXT_STEP       (1 << 0)
#define ANI_MARQUE          (1 << 1)
#define ANI_FLASH           (1 << 2)
#define SCAN_BOOTLD_BTN     (1 << 3)
#define BLE_NEXT_STEP       (1 << 4)
#define CLOCK_TICK          (1 << 5)
#define STOPWATCH_TICK  	(1 << 6)
#define BLE_OFF_DONE 		(1 << 7)
#define INDEXED_BLE_DISCONNECT (1 << 8)
#define INDEXED_RESTART (1 << 9)
#define USB_ENTER_ISP (1 << 10)

typedef enum {
	SW_STOPPED,
	SW_RUNNING,
} sw_state_t;

static sw_state_t sw_state = SW_STOPPED;
static uint32_t sw_centiseconds = 0;

static tmosTaskID common_taskid = INVALID_TASK_ID ;
static volatile uint8_t usb_isp_requested;

// Set when power-off waits for the boot key to be released
static uint8_t poweroff_pending;

volatile uint16_t fb[LED_COLS] = {0};
static uint16_t indexed_columns[2][INDEXED_MAX_DEPTH * LED_COLS];
static uint8_t indexed_scan_depth[2];
static volatile int indexed_scan = -1;
static volatile int indexed_pending = -1;
static uint32_t indexed_restart_deadline, indexed_epoch;
static uint8_t indexed_restart_pending, indexed_epoch_set;
static uint32_t indexed_last, indexed_frame, indexed_phase;
static uint32_t peer_position, peer_position_at;
static uint8_t indexed_playing, peer_position_pending;
volatile int mode, is_play_sequentially = 1;
static int clock_active = 0;

__HIGH_CODE

static void mode_setup_normal();
static void disp_clock();
static void disp_menu();
static void menu_up();
static void menu_down();
static void enter_clock_submenu();
static void disp_stopwatch();
void return_to_menu();
static void enter_games_submenu(void);
static void enter_security_submenu();
static void bt_pairing_bypass();

__HIGH_CODE
static void bm_transition()
{
	if (is_play_sequentially) {
		is_play_sequentially = 0;
		bmlist_gohead();
		return;
	}

	bmlist_current()->anim_step = 0;
	bmlist_gonext();
	if (bmlist_current() == bmlist_head()) {
		is_play_sequentially = 1;
		return;
	}
}
void play_splash(xbm_t *xbm, int col, int row, int spT)
{
	while (ani_xbm_scrollup_pad(xbm, 11, 11, 11, fb, 0, 0) != 0) {
		DelayMs(spT);
	}
}

// Shown when no stored bitmap can be loaded. Static, so it is always there.
static uint16_t blank_cols[LED_COLS];

void load_bmlist()
{
	data_legacy_t header;
	data_get_header(&header);
	if (memcmp(header.header, "wang", 5))
		return; // no bitmap stored in flash

	bm_t *curr_bm = bmlist_current();
	int loaded = 0;

	// Give the memory of the current bitmap back before loading. Otherwise a
	// bitmap that fits on its own does not fit next to the one it replaces.
	// Nothing reads the list while this function runs.
	if (curr_bm->buf != blank_cols)
		free(curr_bm->buf);
	curr_bm->buf = NULL;

	for (int i=0; i<8; i++) {
		bm_t *bm = flash2newbm(i);
		if (bm == NULL)
			continue;
		bmlist_append(bm);
		loaded++;
	}

	if (!loaded) {
		// Nothing stored, or nothing that fits in RAM. Keep the current
		// entry with a blank bitmap, so that the list never becomes empty.
		curr_bm->buf = blank_cols;
		curr_bm->width = LED_COLS;
		curr_bm->modes = 0;
		curr_bm->is_flash = 0;
		curr_bm->is_marquee = 0;
		curr_bm->anim_step = 0;
		return;
	}
	bmlist_gonext();

	bmlist_drop(curr_bm); // its buffer is already released
}

static uint16_t common_tasks(tmosTaskID task_id, uint16_t events)
{
	static int marque_step, flash_step;

	if(events & SYS_EVENT_MSG) {
		uint8 *pMsg = tmos_msg_receive(common_taskid);
		if(pMsg != NULL)
		{
			tmos_msg_deallocate(pMsg);
		}
		return (events ^ SYS_EVENT_MSG);
	}

	if(events & ANI_NEXT_STEP) {

		static int (*animations[])(bm_t *bm, uint16_t *fb) = {
			ani_scroll_left,
			ani_scroll_right,
			ani_scroll_up,
			ani_scroll_down,
			ani_fixed,
			ani_animation,
			ani_snowflake,
			ani_picture,
			ani_laser
		};

		uint16_t duration = indexed_duration();
		if (duration) {
			bm_t *current = bmlist_current();
			uint32_t now = TMOS_GetSystemClock();
			uint32_t period = (uint32_t)duration * 8 / 5;
			if (peer_position_pending) {
				uint64_t elapsed = (uint32_t)(now - peer_position_at) + (uint64_t)peer_position;
				indexed_frame = elapsed / period;
				indexed_phase = elapsed % period;
				peer_position_pending = indexed_epoch_set = 0;
				current->anim_step = 1;
			} else if (!current->anim_step) {
				indexed_frame = indexed_phase = 0;
				if (indexed_epoch_set) {
					uint32_t elapsed = now - indexed_epoch;
					indexed_frame = elapsed / period;
					indexed_phase = elapsed % period;
					indexed_epoch_set = 0;
				}
				current->anim_step = 1;
			} else {
				uint64_t elapsed = (uint32_t)(now - indexed_last) + (uint64_t)indexed_phase;
				indexed_frame += elapsed / period;
				indexed_phase = elapsed % period;
			}
			indexed_frame %= indexed_frame_count();
			indexed_last = now;
			indexed_playing = 1;
			// Publish only complete frames. The scan ISR picks them up at column zero.
			if (indexed_pending < 0) {
				int next = indexed_scan == 0 ? 1 : 0;
				indexed_draw(indexed_frame, indexed_columns[next]);
				indexed_scan_depth[next] = indexed_depth();
				__asm__ volatile ("" ::: "memory");
				indexed_pending = next;
			}
			tmos_start_task(common_taskid, ANI_NEXT_STEP, period - indexed_phase);
			return events ^ ANI_NEXT_STEP;
		}
		indexed_pending = -1;
		indexed_scan = -1;

		bm_t *bm = bmlist_current();
		if (animations[LEGACY_GET_ANIMATION(bm->modes)])
			if (animations[LEGACY_GET_ANIMATION(bm->modes)](bm, fb) == 0
				&& is_play_sequentially) {
				bm->anim_step = 0;
				bmlist_gonext();
			}
		if (bm->is_flash) {
			ani_flash(bm, fb, flash_step);
		}
		if (bm->is_marquee) {
			ani_marque(bm, fb, marque_step);
		}

		uint32_t t = ANI_SPEED_STRATEGY(LEGACY_GET_SPEED(bm->modes));
		tmos_start_task(common_taskid, ANI_NEXT_STEP, t / 625);

		return events ^ ANI_NEXT_STEP;
	}

	if (events & ANI_MARQUE) {
		bm_t *bm = bmlist_current();
		marque_step++;
		if (bm->is_marquee) {
			ani_marque(bm, fb, marque_step);
		}

		return events ^ ANI_MARQUE;
	}

	if (events & USB_ENTER_ISP) {
		power_enter_isp();
		return events ^ USB_ENTER_ISP;
	}

	if (events & SCAN_BOOTLD_BTN) {
		static uint32_t hold;
		hold = isBootKeyPressed() ? hold + 1 : 0;
		if (hold > 10) {
			reset_jump();
		}
		if (poweroff_pending && hold == 0) {
			poweroff();
		}

		return events ^ SCAN_BOOTLD_BTN;
	}

	if (events & ANI_FLASH) {
		bm_t *bm = bmlist_current();
		flash_step++;

		if (bm->is_flash) {
			ani_flash(bm, fb, flash_step);
		}
		if (bm->is_marquee) {
			ani_marque(bm, fb, marque_step);
		}

		return events ^ ANI_FLASH;
	}

	if (events & BLE_NEXT_STEP) {
		ani_xbm_next_frame(&bluetooth, fb, 10, 0);

		return events ^ BLE_NEXT_STEP;
	}

	if (events & CLOCK_TICK) {
		disp_clock();
		return events ^ CLOCK_TICK;
	}

	if (events & STOPWATCH_TICK) {
		sw_centiseconds++;
		disp_stopwatch();
		return events ^ STOPWATCH_TICK;
	}

	if (events & BLE_OFF_DONE) {
		ble_disable_advertise();
		return_to_menu();
		return events ^ BLE_OFF_DONE;
	}

	if (events & INDEXED_BLE_DISCONNECT) {
		ble_disconnect();
		return events ^ INDEXED_BLE_DISCONNECT;
	}
	if (events & INDEXED_RESTART) {
		indexed_restart_pending = 0;
		indexed_start_connected();
		indexed_epoch = indexed_restart_deadline;
		indexed_epoch_set = 1;
		tmos_stop_task(common_taskid, ANI_NEXT_STEP);
		tmos_clear_event(common_taskid, ANI_NEXT_STEP);
		tmos_set_event(common_taskid, ANI_NEXT_STEP);
		return events ^ INDEXED_RESTART;
	}

	return 0;
}

void ble_setup()
{
	ble_hardwareInit();
	tmos_clockInit();
	peripheral_init();

	if (! badge_cfg.ble_always_on) {
		ble_disable_advertise();
	}

	devInfo_registerService();
	legacy_registerService();
	batt_registerService();
	ng_registerService();
}

static void spawn_tasks()
{
	common_taskid = TMOS_ProcessEventRegister(common_tasks);

	tmos_start_reload_task(common_taskid, ANI_MARQUE, ANI_MARQUE_SPEED_T / 625);
	tmos_start_reload_task(common_taskid, ANI_FLASH, ANI_FLASH_SPEED_T / 625);
	tmos_start_reload_task(common_taskid, SCAN_BOOTLD_BTN,
				SCAN_BOOTLD_BTN_SPEED_T / 625);
	tmos_start_task(common_taskid, ANI_NEXT_STEP, 500000 / 625);
}

static void start_ble_animation()
{
	indexed_pending = -1;
	indexed_scan = -1;
	tmos_stop_task(common_taskid, ANI_NEXT_STEP);
	tmos_stop_task(common_taskid, ANI_MARQUE);
	tmos_stop_task(common_taskid, ANI_FLASH);
	memset(fb, 0, sizeof(fb));

	tmos_start_reload_task(common_taskid, BLE_NEXT_STEP, 500000 / 625);
}

static void start_normal_animation()
{
	tmos_start_reload_task(common_taskid, ANI_MARQUE, ANI_MARQUE_SPEED_T / 625);
	tmos_start_reload_task(common_taskid, ANI_FLASH, ANI_FLASH_SPEED_T / 625);
	tmos_start_task(common_taskid, ANI_NEXT_STEP, 500000 / 625);
	tmos_stop_task(common_taskid, BLE_NEXT_STEP);
}

static void resume_from_streaming()
{
	if (badge_cfg.ble_always_on) {
		start_normal_animation();
	} else {
		start_ble_animation();
	}
}

static void stop_all_animation()
{
	indexed_playing = peer_position_pending = 0;
	indexed_pending = -1;
	indexed_scan = -1;
	tmos_stop_task(common_taskid, ANI_NEXT_STEP);
	tmos_stop_task(common_taskid, ANI_MARQUE);
	tmos_stop_task(common_taskid, ANI_FLASH);
	tmos_stop_task(common_taskid, BLE_NEXT_STEP);
	memset(fb, 0, sizeof(fb));
}

int streaming_enabled;

uint8_t streaming_setting(uint8_t *params, uint16_t len)
{
	if (params[0] == 0x00) { // enter streaming mode
		stop_all_animation();
		streaming_enabled = 1;
	} else if (params[0] == 0x01) { // return to normal mode
		resume_from_streaming();
		streaming_enabled = 0;
	}
	return 0;
}

uint8_t stream_bitmap(uint8_t *params, uint16_t len)
{
	if (! streaming_enabled) {
		return -1;
	}

	tmos_memcpy(fb, params, min(LED_COLS * 2, len));
	return 0;
}

static void debug_init()
{
	GPIOA_SetBits(GPIO_Pin_9);
	GPIOA_ModeCfg(GPIO_Pin_8, GPIO_ModeIN_PU);
	GPIOA_ModeCfg(GPIO_Pin_9, GPIO_ModeOut_PP_5mA);
	UART1_DefInit();
	UART1_BaudRateCfg(921600);
}

static void disp_bat_stt(int bat_percent, int col, int row)
{
	if (bat_percent < 0) {
		xbm2fb(&batwarn_xbm, fb, col, row);
		return;
	}

	xbm2fb(&bat_xbm, fb, col, row);
	bat_percent /= 10;
	for (int i=1; i <= bat_percent; i++) {
		fb[col + i] = fb[col];
	}
}

static void fb_putchar(char c, int col, int row)
{
	for (int i=0; i < 6; i++) {
		if (col + i >= LED_COLS) break;
		fb[col + i] = (fb[col + i] & ~(0x7f << row))
				| (font5x7[c - ' '][i] << row);
	}
}

static void fb_puts(char *s, int len, int col, int row)
{
	while (*s && len--) {
		fb_putchar(*s, col, row);
		col += 6;
		s++;
	}
}

static void fb_putchar_small(char c, int col, int row)
{
	for (int i = 0; i < 4; i++) {
		if (col + i >= LED_COLS) break;
		fb[col + i] = (fb[col + i] & ~(0x1f << row)) | (font3x5[c - ' '][i] << row);
	}
}

static void fb_puts_small(char *s, int len, int col, int row)
{
	while (*s && len--) {
		fb_putchar_small(*s, col, row);
		col += 4;
		s++;
	}
}

static void disp_auth_code(uint16_t code)
{
	memset(fb, 0, sizeof(fb));
	char buf[5];
	buf[0] = '0' + (code / 1000) % 10;
	buf[1] = '0' + (code / 100)  % 10;
	buf[2] = '0' + (code / 10)   % 10;
	buf[3] = '0' + (code)        % 10;
	buf[4] = '\0';
	fb_puts(buf, 4, 8, 2);   // centered on 44-col display, row 2
}

#ifdef OTA_ENABLED
void disp_ota_progress(uint8_t percent)
{
	if (!ota_display_active) {
		stop_all_animation();
		ota_display_active = 1;
	}
	if (percent > 100) percent = 100;

	memset((void *)fb, 0, sizeof(fb));
	fb_puts_small("UPDATING", 8, 6, 0);

	char buf[5];
	int len = 0;
	if (percent >= 100) { buf[len++]='1'; buf[len++]='0'; buf[len++]='0'; }
	else if (percent >= 10) { buf[len++]='0'+(percent/10); buf[len++]='0'+(percent%10); }
	else { buf[len++]='0'+percent; }
	buf[len++] = '%'; buf[len] = '\0';
	fb_puts_small(buf, len, (LED_COLS - len * 4) / 2, 6);
}

void disp_ota_cancel(void)
{
	if (!ota_display_active) return;
	ota_display_active = 0;
	return_to_menu();
}
#endif // OTA_ENABLED

static void disp_clock()
{
	uint16_t year, month, day, hour, minute, second;
	RTC_GetTime(&year, &month, &day, &hour, &minute, &second);
	memset(fb, 0, sizeof(fb));

	char buf[6];
	buf[0] = '0' + hour / 10;
	buf[1] = '0' + hour % 10;
	buf[2] = ':';
	buf[3] = '0' + minute / 10;
	buf[4] = '0' + minute % 10;
	buf[5] = '\0';

	fb_puts(buf, 5, 2, 2);
}

static void disp_menu()
{
	memset(fb, 0, sizeof(fb));

	int page = menu_cursor / 2;
	int item0 = page * 2;
	int item1 = page * 2 + 1;

	// top item
	if (menu_cursor == item0)
		fb_putchar_small('>', 0, 0);
	fb_puts_small((char *)menu_labels[item0],
				  strlen(menu_labels[item0]), 4, 0);

	// bottom item
	if (item1 < MENU_ITEMS_COUNT) {
		if (menu_cursor == item1)
			fb_putchar_small('>', 0, 6);
		fb_puts_small((char *)menu_labels[item1],
					  strlen(menu_labels[item1]), 4, 6);
	}
}

static void menu_up(){
	menu_cursor--;
	if (menu_cursor < 0) menu_cursor = MENU_ITEMS_COUNT - 1;
	disp_menu();
}

static void menu_down(){
	menu_cursor++;
	if(menu_cursor > MENU_ITEMS_COUNT - 1) menu_cursor = 0;
	disp_menu();
}

static void menu_select(){
	switch (menu_cursor) {
		case MENU_IDX_ANIMATION: {
			const char *sync_message = peer_sync_wait_message();
			if (sync_message) {
				indexed_show_sync_status(sync_message);
				break;
			}
			mode = NORMAL;
			btn_onOnePress(KEY1, NULL);
			btn_onOnePress(KEY2, bm_transition);
			mode_setup_normal();
			break;
		}
		case MENU_IDX_BLE:
			mode = DOWNLOAD;
			btn_onOnePress(KEY2, NULL);
			btn_onLongPress(KEY1, NULL);
			btn_onLongPress(KEY2, return_to_menu);
			if (badge_cfg.ble_security) {
				uint16_t auth_code = tmos_rand() % 10000;
				legacy_set_auth_code(auth_code);
				ble_enable_advertise();
		#if HW_KEY_COUNT == 4
				auxbtn_onOnePress(KEY4, bt_pairing_bypass);
		#else
				btn_onLongPress(KEY1, bt_pairing_bypass);
		#endif
				disp_auth_code(auth_code);
			} else {
				ble_enable_advertise();
				start_ble_animation();
		#if HW_KEY_COUNT == 4
				auxbtn_onOnePress(KEY4, return_to_menu);
		#else
				btn_onLongPress(KEY1, return_to_menu);
		#endif
			}
			break;
		case MENU_IDX_CLOCK:
			enter_clock_submenu();
			break;
		case MENU_IDX_GAMES:
			enter_games_submenu();
			break;
		/*case MENU_IDX_SECURITY:
			enter_security_submenu();
			break; */
		case MENU_IDX_OFF:
			mode = POWER_OFF;
			// When OFF is selected with the boot key, wait for its release:
			// a longer hold enters the bootloader instead.
			if (isBootKeyPressed())
				poweroff_pending = 1;
			else
				poweroff();
			break;
	}
}

static void disp_stopwatch()
{
	uint32_t cs = sw_centiseconds;
	uint32_t minutes = cs / 6000;
	uint32_t seconds = (cs % 6000) / 100;
	uint32_t centis  = cs % 100;

	char buf[8];
	buf[0] = '0' + minutes % 10;  // M:SS:cs - to be able to fit it on the badge at the usual font size 5x7
	buf[1] = ':';
	buf[2] = '0' + seconds / 10;
	buf[3] = '0' + seconds % 10;
	buf[4] = ':';
	buf[5] = '0' + centis / 10;
	buf[6] = '0' + centis % 10;
	buf[7] = '\0';

	memset(fb, 0, sizeof(fb));
	fb_puts(buf, 7, 2, 2);
}

static void sw_startstop()
{
	if (sw_state == SW_STOPPED) {
		sw_state = SW_RUNNING;
		tmos_start_reload_task(common_taskid, STOPWATCH_TICK, 10000 / 625);
	} else {
		sw_state = SW_STOPPED;
		tmos_stop_task(common_taskid, STOPWATCH_TICK);
	}
}

static void sw_reset()
{
	sw_centiseconds = 0;
	disp_stopwatch();
}

static void sw_back()
{
	sw_state = SW_STOPPED;
	tmos_stop_task(common_taskid, STOPWATCH_TICK);
	enter_clock_submenu();
}

// Clock submenu: 0 = Time, 1 = Stopwatch
static int clock_submenu_sel = 0;

static void disp_clock_submenu()
{
	memset(fb, 0, sizeof(fb));
	if (clock_submenu_sel == 0)
		fb_putchar_small('>', 0, 0);
	else
		fb_putchar_small('>', 0, 6);

	fb_puts_small("TIME", 4, 4, 0);
	fb_puts_small("STOPWATCH", 9, 4, 6);
}

static void clock_submenu_nav()
{
	clock_submenu_sel ^= 1;
	disp_clock_submenu();
}

static void clock_submenu_select()
{
	if (clock_submenu_sel == 0) {
		// Enter Time mode
		clock_active = 1;
		tmos_start_reload_task(common_taskid, CLOCK_TICK, 1000000 / 625);
		btn_onOnePress(KEY1, NULL);
		btn_onOnePress(KEY2, NULL);
		btn_onLongPress(KEY1, NULL);
		btn_onLongPress(KEY2, enter_clock_submenu);
	} else {
		// Enter Stopwatch mode
		sw_state = SW_STOPPED;
		sw_centiseconds = 0;
		disp_stopwatch();
		btn_onOnePress(KEY1, sw_startstop);
		btn_onOnePress(KEY2, sw_reset);
		btn_onLongPress(KEY1, NULL);
		btn_onLongPress(KEY2, sw_back);
	}
}

static int security_submenu_sel = 0;  // 0 = ENABLE, 1 = DISABLE

static void disp_security_submenu()
{
	memset(fb, 0, sizeof(fb));
	if (security_submenu_sel == 0)
		fb_putchar_small('>', 0, 0);
	else
		fb_putchar_small('>', 0, 6);

	fb_puts_small("ENABLE", 6, 4, 0);
	fb_puts_small("DISABLE", 7, 4, 6);
}

static void security_submenu_nav()
{
	security_submenu_sel ^= 1;
	disp_security_submenu();
}

static void security_submenu_select()
{
	badge_cfg.ble_security = (security_submenu_sel == 0) ? 1 : 0;
	cfg_writeflash_def(&badge_cfg);
	return_to_menu();
}

static void bt_pairing_bypass()
{
	legacy_bypass_auth();       // skip auth for this session
#if HW_KEY_COUNT == 4
	auxbtn_onOnePress(KEY4, return_to_menu);  // restore KEY4 to normal
#else
	btn_onLongPress(KEY1, return_to_menu);    // restore KEY1 long-press to normal
#endif
	start_ble_animation();      // drop PIN display, show BT animation
}

static void enter_security_submenu()
{
	stop_all_animation();
	// cursor starts on current state
	security_submenu_sel = badge_cfg.ble_security ? 0 : 1;
	btn_onOnePress(KEY1, security_submenu_nav);   // navigate up/down
	btn_onOnePress(KEY2, security_submenu_nav);   // navigate up/down
#if HW_KEY_COUNT == 4
	auxbtn_onOnePress(KEY3, security_submenu_select);  // confirm
	auxbtn_onOnePress(KEY4, return_to_menu);           // cancel
#else
	btn_onLongPress(KEY1, security_submenu_select);    // confirm
	btn_onLongPress(KEY2, return_to_menu);              // cancel
#endif
	disp_security_submenu();
}

static void enter_clock_submenu()
{
	clock_active = 0;
	tmos_stop_task(common_taskid, CLOCK_TICK);
	stop_all_animation();
	clock_submenu_sel = 0;

	btn_onOnePress(KEY1, clock_submenu_nav);
	btn_onOnePress(KEY2, clock_submenu_nav);
#if HW_KEY_COUNT == 4
	btn_onLongPress(KEY1, NULL);
	btn_onLongPress(KEY2, NULL);
	auxbtn_onOnePress(KEY3, clock_submenu_select);
	auxbtn_onOnePress(KEY4, return_to_menu);
#else
	btn_onLongPress(KEY1, clock_submenu_select);
	btn_onLongPress(KEY2, return_to_menu);
#endif

	disp_clock_submenu();
}

// Games submenu: 0 = Snake, 1 = Flappy, 2 = Pong
#define GAMES_COUNT 3
static int games_submenu_sel = 0;

static void disp_games_submenu(void)
{
	memset(fb, 0, sizeof(fb));
	static const char *labels[] = { "SNAKE", "FLAPPY", "PONG" };

	int page  = games_submenu_sel / 2;
	int item0 = page * 2;
	int item1 = page * 2 + 1;

	if (games_submenu_sel == item0)
		fb_putchar_small('>', 0, 0);
	fb_puts_small((char *)labels[item0], strlen(labels[item0]), 4, 0);

	if (item1 < GAMES_COUNT) {
		if (games_submenu_sel == item1)
			fb_putchar_small('>', 0, 6);
		fb_puts_small((char *)labels[item1], strlen(labels[item1]), 4, 6);
	}
}

static void games_submenu_nav(void)
{
	games_submenu_sel = (games_submenu_sel + 1) % GAMES_COUNT;
	disp_games_submenu();
}

static void games_submenu_select(void)
{
	mode = GAME;
	stop_all_animation();
	switch (games_submenu_sel) {
		case 0:
			game_start((uint16_t *)fb);
			break;
		case 1:
			flappy_start((uint16_t *)fb);
			break;
		case 2:
			pong_start((uint16_t *)fb);
			break;
	}
}

static void enter_games_submenu(void)
{
	games_submenu_sel = 0;
	stop_all_animation();

	btn_onOnePress(KEY1, games_submenu_nav);
	btn_onOnePress(KEY2, games_submenu_nav);
#if HW_KEY_COUNT == 4
	auxbtn_onOnePress(KEY3, games_submenu_select);
	auxbtn_onOnePress(KEY4, return_to_menu);
#else
	btn_onLongPress(KEY1, games_submenu_select);
	btn_onLongPress(KEY2, return_to_menu);
#endif

	disp_games_submenu();
}

void return_to_menu()
{
	stop_all_animation();
	tmos_stop_task(common_taskid, CLOCK_TICK);
	tmos_stop_task(common_taskid, STOPWATCH_TICK);
	sw_state = SW_STOPPED;
	clock_active = 0;

	mode = MENU;
	btn_onOnePress(KEY1, menu_up);
	btn_onOnePress(KEY2, menu_down);
#if HW_KEY_COUNT == 4
	btn_onLongPress(KEY1, NULL);
	btn_onLongPress(KEY2, NULL);
	auxbtn_onOnePress(KEY3, menu_select);
	auxbtn_onOnePress(KEY4, return_to_menu);
#else
	btn_onLongPress(KEY1, menu_select);
	btn_onLongPress(KEY2, NULL);
#endif
	disp_menu();
}

static void disp_charging()
{
	uint32_t elapsed_ms = 0;
	uint16_t frame_elapsed_ms = 0;
	unsigned int frame = 0;
	int percent = batt_raw2percent(batt_raw());

	while (1) {
		btn_tick();

#ifdef OTA_ENABLED
		if (!ota_confirmed && elapsed_ms >= OTA_BOOT_CONFIRM_TIMEOUT_MS) {
			ota_confirm_boot();
			ota_confirmed = 1;
		}
#endif

		if (charging_status()) {
			uint16_t charging_fb[LED_COLS] = {0};
			// Draw the animation at its native 26x11 resolution.
			for (int y = 0; y < LED_ROWS; y++) {
				for (int x = 0; x < boykisser_charging_width; x++) {
					int byte = y * ((boykisser_charging_width + 7) / 8) + x / 8;
					if (boykisser_charging_bits[frame][byte] & (1u << (x % 8)))
						charging_fb[x] |= 1u << y;
				}
			}
			if (percent >= 0) {
				char buf[5];
				int len = 0;
				if (percent >= 100) buf[len++] = '1';
				if (percent >= 10) buf[len++] = '0' + (percent / 10) % 10;
				buf[len++] = '0' + percent % 10;
				buf[len++] = '%';
				buf[len] = '\0';
				for (int i = 0; i < len; i++)
					for (int x = 0; x < 4; x++)
						charging_fb[28 + i * 4 + x] = font3x5[buf[i] - ' '][x] << 3;
			} else {
				int stride = (batwarn_xbm.w + 7) / 8;
				for (int y = 0; y < batwarn_xbm.h; y++)
					for (int x = 0; x < batwarn_xbm.w; x++)
						if (batwarn_xbm.bits[y * stride + x / 8] & (1u << (x % 8)))
							charging_fb[29 + x] |= 1u << (y + 2);
			}
			for (int x = 0; x < LED_COLS; x++)
				fb[x] = charging_fb[x];
			DelayMs(10);
			elapsed_ms += 10;
			frame_elapsed_ms += 10;
			// Play at twice the supplied speed, using the 10 ms update interval.
			if (frame_elapsed_ms * 2 >= boykisser_charging_frame_ms[frame]) {
				frame_elapsed_ms = 0;
				frame = (frame + 1) % boykisser_charging_frame_count;
			}
			if (elapsed_ms % 500 == 0)
				percent = batt_raw2percent(batt_raw());
		} else {
			memset((void *)fb, 0, sizeof(fb));
			disp_bat_stt(percent, 7, 2);
			DelayMs(500);
			elapsed_ms += 500;
			return;
		}
	}
}

void clean_bmlist()
{
	bm_t *curr_bm = bmlist_current();
	while (curr_bm->next != curr_bm)
		bmlist_drop(curr_bm->next);
}

void reload_bmlist()
{
	clean_bmlist();
	load_bmlist();
}

static void mode_setup_normal()
{
	btn_onOnePress(KEY2, bm_transition);
	btn_onLongPress(KEY1, NULL);
	btn_onLongPress(KEY2, return_to_menu);
	reload_bmlist();
	start_normal_animation();
}

void indexed_start_playback(void)
{
	// Suppress reconnects immediately, but allow the commit write response to
	// reach the phone before terminating the active connection.
	indexed_finish_session();
	indexed_start_connected();
}

void indexed_finish_session(void)
{
	ble_stop_after_upload();
	tmos_start_task(common_taskid, INDEXED_BLE_DISCONNECT, 500000 / 625);
}

void indexed_open_session(void)
{
	tmos_stop_task(common_taskid, INDEXED_BLE_DISCONNECT);
	tmos_clear_event(common_taskid, INDEXED_BLE_DISCONNECT);
	tmos_stop_task(common_taskid, INDEXED_RESTART);
	tmos_clear_event(common_taskid, INDEXED_RESTART);
	indexed_restart_pending = indexed_epoch_set = 0;
	ble_enable_advertise();
}

void indexed_schedule_start(uint32_t deadline)
{
	indexed_restart_deadline = deadline;
	indexed_restart_pending = 1;
	tmos_stop_task(common_taskid, INDEXED_RESTART);
	tmos_clear_event(common_taskid, INDEXED_RESTART);
	tmos_start_task(common_taskid, INDEXED_RESTART, deadline - TMOS_GetSystemClock());
}

void indexed_cancel_scheduled_start(void)
{
	tmos_stop_task(common_taskid, INDEXED_RESTART);
	tmos_clear_event(common_taskid, INDEXED_RESTART);
	indexed_restart_pending = 0;
}

uint8_t indexed_start_pending(void)
{
	return indexed_restart_pending;
}

uint8_t indexed_playback_position(uint32_t now, uint32_t *position)
{
	if (!indexed_playing)
		return 0;
	uint32_t period = (uint32_t)indexed_duration() * 8 / 5;
	uint32_t cycle = period * indexed_frame_count();
	if (!cycle)
		return 0;
	uint64_t elapsed = indexed_frame * period + (uint64_t)indexed_phase +
		(uint32_t)(now - indexed_last);
	*position = elapsed % cycle;
	return 1;
}

void indexed_align_peer_playback(uint32_t position, uint8_t start)
{
	if (start && !indexed_playing)
		indexed_start_connected();
	if (!start && !indexed_playing)
		return;
	indexed_cancel_scheduled_start();
	peer_position = position;
	peer_position_at = TMOS_GetSystemClock();
	peer_position_pending = 1;
	if (start) {
		tmos_stop_task(common_taskid, ANI_NEXT_STEP);
		tmos_set_event(common_taskid, ANI_NEXT_STEP);
	}
}

static void retry_failed_peer_sync(void)
{
	peer_sync_retry();
}

void indexed_show_sync_status(const char *message)
{
	streaming_enabled = 0;
	return_to_menu();
	memset(fb, 0, sizeof(fb));
	int length = strlen(message);
	fb_puts_small((char *)message, length, (LED_COLS - length * 4) / 2, 3);
	if (!strcmp(message, "SYNC FAILED")) {
		// On the two-key USB-C badges KEY1 maps to the top physical button.
		btn_onOnePress(KEY1, retry_failed_peer_sync);
		btn_onLongPress(KEY1, NULL);
	}
}

void indexed_pause_for_usb_upload(void)
{
	streaming_enabled = 0;
	return_to_menu();
}

void indexed_start_connected(void)
{
	indexed_epoch_set = 0;
	stop_all_animation();
	streaming_enabled = 0;
	mode = NORMAL;
	bmlist_current()->anim_step = 0;
	mode_setup_normal();
}

static void disp_ble_off()
{
	memset(fb, 0, sizeof(fb));
	fb_puts_small("BLUETOOTH", 9, 4, 0);
	fb_puts_small("OFF", 3, 4, 6);
}

void handle_after_rx()
{
	if (badge_cfg.reset_rx) {
		SYS_ResetExecute();
	} else {
		tmos_stop_task(common_taskid, CLOCK_TICK);
		tmos_stop_task(common_taskid, STOPWATCH_TICK);
		sw_state = SW_STOPPED;
		clock_active = 0;
		stop_all_animation();
		disp_ble_off();
		tmos_start_task(common_taskid, BLE_OFF_DONE, 1500000 / 625);
	}
}

uint8_t usb_request_isp(void)
{
	if (common_taskid == INVALID_TASK_ID)
		return 0;
	// Keep timer allocation and flash operations out of the USB ISR.
	usb_isp_requested = 1;
	return 1;
}

static void legacy_usb_rx_cb(uint8_t *buf, uint16_t len)
{
    (void)legacy_usb_rx(buf, len);
}

int main()
{
#ifdef OTA_ENABLED
	ReadImageFlag();
#endif
	SetSysClock(CLK_SOURCE_PLL_60MHz);

	debug_init();
	PRINT("\nDebug console is on UART%d\n", DEBUG);

	cdc_onWrite(legacy_usb_rx_cb);
	hiddev_onWrite(legacy_usb_rx_cb);
	usb_start();

	led_init();
	TMR0_TimerInit((FREQ_SYS / 2000) / 2);
	TMR0_ITCfg(ENABLE, TMR0_3_IT_CYC_END);
	PFIC_SetPriority(TMR0_IRQn, 0x00);
	PFIC_SetPriority(TMR3_IRQn, 0x80);
	PFIC_SetPriority(USB_IRQn, 0x80);
	PFIC_EnableIRQ(TMR0_IRQn);

	bmlist_init(LED_COLS * 4);

	btn_init();
	btn_onOnePress(KEY1, menu_up);
	btn_onOnePress(KEY2, menu_down);
	btn_onLongPress(KEY1, menu_select);

#if HW_KEY_COUNT == 4
	auxbtn_init();
	auxbtn_onOnePress(KEY3, menu_select);
	auxbtn_onOnePress(KEY4, return_to_menu);
#endif

	power_init();
	disp_charging();
#ifdef OTA_ENABLED
	if (!ota_confirmed) {
		ota_confirm_boot();
		ota_confirmed = 1;
	}
#endif
	cfg_init();
	xbm_t spl = {
		.bits = badge_cfg.splash_bm_bits,
		.w = badge_cfg.splash_bm_w,
		.h = badge_cfg.splash_bm_h,
		.fh = badge_cfg.splash_bm_fh,
	};
	play_splash(&spl, 0, 0, badge_cfg.splash_speedT);

	load_bmlist();

	ble_setup();

	spawn_tasks();
	btn_init_task();
#if HW_KEY_COUNT == 4
	auxbtn_init_task();
#endif
	game_init();
	flappy_init();
	pong_init();
	stop_all_animation();

	mode = MENU;
	disp_menu();
	indexed_restore_peer_group();
	while (1) {
		if (usb_isp_requested) {
			usb_isp_requested = 0;
			// Finish EP0's status reply before invalidating the running image.
			tmos_start_task(common_taskid, USB_ENTER_ISP,
					100000 / SYSTEM_TIME_MICROSEN);
		}
		usb_midi_poll();
		TMOS_SystemProcess();
	}
}

__INTERRUPT
__HIGH_CODE
void TMR0_IRQHandler(void)
{
	typedef struct {
		uint16_t c1;
		uint16_t c2;
		uint32_t cycles;
	} scan_run_t;

	// Gamma-shaped cumulative on-time tables (out of 255) for 1-, 2-, and 3-bit depths.
	static const uint8_t curve1[2] = { 0, 255 };
	static const uint8_t curve2[4] = { 0, 5, 52, 255 };
	static const uint8_t curve3[8] = { 0, 1, 3, 11, 29, 61, 113, 255 };
	static unsigned pair = LED_COLS / 2 - 1;
	static unsigned run_idx, run_count;
	static uint32_t pair_elapsed;
	static uint8_t blank_pending;
	static scan_run_t runs[(1u << INDEXED_MAX_DEPTH) - 1];
	const unsigned pair_cycles = FREQ_SYS / 1500;       // 667 us (~68.2 Hz full scan)
	const unsigned short_slot_cycles = FREQ_SYS / 25000; // 40 us
	const unsigned max_burst_cycles = FREQ_SYS / 15000;  // 66.7 us

	if (!TMR0_GetITFlag(TMR0_3_IT_CYC_END))
		return;
	TMR0_ClearITFlag(TMR0_3_IT_CYC_END);

	// Cut off the previous slot immediately so ISR overhead never inflates dim levels.
	leds_blank_fast();

	for (;;) {
		if (blank_pending) {
			blank_pending = 0;
			run_idx = run_count = 0;
		}

		if (run_idx >= run_count) {
			if (pair_elapsed) {
				unsigned rem = (pair_cycles > pair_elapsed) ? (pair_cycles - pair_elapsed) : 0;
				pair_elapsed = 0;
				if (rem >= 16) {
					blank_pending = 1;
					R32_TMR0_CNT_END = rem;
					R8_TMR0_CTRL_MOD = RB_TMR_ALL_CLEAR;
					R8_TMR0_CTRL_MOD = RB_TMR_COUNT_EN;
					return;
				}
			}

			if (++pair >= LED_COLS / 2) {
				pair = 0;
				if (indexed_pending >= 0) {
					indexed_scan = indexed_pending;
					indexed_pending = -1;
				}
			}
			int bank = indexed_scan;
			unsigned depth = bank < 0 ? 1 : indexed_scan_depth[bank];
			if (!depth)
				depth = 1;
			if (depth > INDEXED_MAX_DEPTH)
				depth = INDEXED_MAX_DEPTH;

			uint16_t slot_c1[1u << INDEXED_MAX_DEPTH];
			uint16_t slot_c2[1u << INDEXED_MAX_DEPTH];
			unsigned c1_idx = 2 * pair;
			unsigned c2_idx = c1_idx + 1;
			if (bank < 0) {
				slot_c1[1] = fb[c1_idx];
				slot_c2[1] = fb[c2_idx];
			} else {
				const volatile uint16_t *cols = indexed_columns[bank];
				uint16_t p0_1 = cols[c1_idx], p0_2 = cols[c2_idx];
				if (depth == 1) {
					slot_c1[1] = p0_1;
					slot_c2[1] = p0_2;
				} else if (depth == 2) {
					uint16_t p1_1 = cols[LED_COLS + c1_idx];
					uint16_t p1_2 = cols[LED_COLS + c2_idx];
					slot_c1[1] = p1_1 | p0_1;
					slot_c2[1] = p1_2 | p0_2;
					slot_c1[2] = p1_1;
					slot_c2[2] = p1_2;
					slot_c1[3] = p1_1 & p0_1;
					slot_c2[3] = p1_2 & p0_2;
				} else {
					uint16_t p1_1 = cols[LED_COLS + c1_idx];
					uint16_t p1_2 = cols[LED_COLS + c2_idx];
					uint16_t p2_1 = cols[2 * LED_COLS + c1_idx];
					uint16_t p2_2 = cols[2 * LED_COLS + c2_idx];
					slot_c1[1] = p2_1 | p1_1 | p0_1;
					slot_c2[1] = p2_2 | p1_2 | p0_2;
					slot_c1[2] = p2_1 | p1_1;
					slot_c2[2] = p2_2 | p1_2;
					slot_c1[3] = p2_1 | (p1_1 & p0_1);
					slot_c2[3] = p2_2 | (p1_2 & p0_2);
					slot_c1[4] = p2_1;
					slot_c2[4] = p2_2;
					slot_c1[5] = p2_1 & (p1_1 | p0_1);
					slot_c2[5] = p2_2 & (p1_2 | p0_2);
					slot_c1[6] = p2_1 & p1_1;
					slot_c2[6] = p2_2 & p1_2;
					slot_c1[7] = p2_1 & p1_1 & p0_1;
					slot_c2[7] = p2_2 & p1_2 & p0_2;
				}
			}

			// Build merged runs from dimmest to brightest so short dim levels can
			// execute together without interrupt latency.
			unsigned on_cycles = pair_cycles * ((badge_cfg.led_brightness & 3) + 1) / 4;
			const uint8_t *curve = depth == 1 ? curve1 : (depth == 2 ? curve2 : curve3);
			unsigned max_level = (1u << depth) - 1;
			unsigned prev_edge = 0;
			run_idx = 0;
			run_count = 0;
			for (unsigned lv = 1; lv <= max_level;) {
				uint16_t c1 = slot_c1[lv];
				uint16_t c2 = slot_c2[lv];
				unsigned end_lv = lv;
				while (end_lv < max_level && slot_c1[end_lv + 1] == c1 && slot_c2[end_lv + 1] == c2)
					end_lv++;
				unsigned edge = on_cycles * curve[end_lv] / 255;
				unsigned c = edge - prev_edge;
				prev_edge = edge;
				lv = end_lv + 1;
				if (!c || (!c1 && !c2))
					continue;
				runs[run_count].c1 = c1;
				runs[run_count].c2 = c2;
				runs[run_count].cycles = c;
				run_count++;
			}

			if (!run_count) {
				pair_elapsed = 0;
				blank_pending = 1;
				R32_TMR0_CNT_END = pair_cycles;
				R8_TMR0_CTRL_MOD = RB_TMR_ALL_CLEAR;
				R8_TMR0_CTRL_MOD = RB_TMR_COUNT_EN;
				return;
			}
			pair_elapsed = 0;
		}

		// Run consecutive short dim slots in one uninterrupted burst.
		uint32_t burst_cycles = 0;
		int timer_running = 0;
		while (run_idx < run_count) {
			uint32_t c = runs[run_idx].cycles;
			if (c < short_slot_cycles && burst_cycles + c <= max_burst_cycles) {
				if (!timer_running) {
					R32_TMR0_CNT_END = pair_cycles;
					R8_TMR0_CTRL_MOD = RB_TMR_ALL_CLEAR;
					R8_TMR0_CTRL_MOD = RB_TMR_COUNT_EN;
					timer_running = 1;
				}
				led_write2dcol(pair, runs[run_idx].c1, runs[run_idx].c2);
				uint32_t start = R32_TMR0_COUNT;
				while (R32_TMR0_COUNT - start < c)
					;
				burst_cycles += c;
				run_idx++;
				continue;
			}
			break;
		}
		if (timer_running) {
			pair_elapsed += R32_TMR0_COUNT;
			if (run_idx >= run_count) {
				leds_blank_fast();
				continue;
			}
		}

		uint32_t c = runs[run_idx].cycles;
		led_write2dcol(pair, runs[run_idx].c1, runs[run_idx].c2);
		pair_elapsed += c;
		run_idx++;
		R32_TMR0_CNT_END = c;
		R8_TMR0_CTRL_MOD = RB_TMR_ALL_CLEAR;
		R8_TMR0_CTRL_MOD = RB_TMR_COUNT_EN;
		return;
	}
}
