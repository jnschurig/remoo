#include "SDL_internal.h"

#include "events/SDL_keyboard_c.h"
#include "events/SDL_keymap_c.h"
#include "events/SDL_mouse_c.h"
#include "events/SDL_pen_c.h"
#include "events/SDL_windowevents_c.h"
#include "filesystem/SDL_sysfilesystem.h"
#include "io/SDL_asyncio_c.h"
#include "joystick/SDL_sysjoystick.h"
#include "sensor/SDL_sensor_c.h"
#include "tray/SDL_tray_utils.h"
#include "video/SDL_pixels_c.h"
#include "video/SDL_surface_c.h"
#include "video/SDL_sysvideo.h"

#ifndef SDL_PLATFORM_WINDOWS
#include "core/unix/SDL_gtk.h"
#endif
#ifdef SDL_PLATFORM_LINUX
#include "core/linux/SDL_evdev.h"
#endif

bool SDL_ShowMessageBox(const SDL_MessageBoxData *messageboxdata, int *buttonid)
{
   (void)messageboxdata;
   (void)buttonid;
   return SDL_Unsupported();
}

void SDL_AddKeyboard(SDL_KeyboardID keyboardID, const char *name)
{
   (void)keyboardID;
   (void)name;
}

void SDL_RemoveKeyboard(SDL_KeyboardID keyboardID)
{
   (void)keyboardID;
}

bool SDL_SendKeyboardKey(Uint64 timestamp, SDL_KeyboardID keyboardID, int rawcode, SDL_Scancode scancode, bool down)
{
   (void)timestamp;
   (void)keyboardID;
   (void)rawcode;
   (void)scancode;
   (void)down;
   return false;
}

void SDL_SendKeyboardText(const char *text)
{
   (void)text;
}

void SDL_ReleaseAutoReleaseKeys(void)
{
}

SDL_Window *SDL_GetKeyboardFocus(void)
{
   return NULL;
}

SDL_Keycode SDL_GetKeymapKeycode(SDL_Keymap *keymap, SDL_Scancode scancode, SDL_Keymod modstate)
{
   (void)keymap;
   (void)scancode;
   (void)modstate;
   return SDLK_UNKNOWN;
}

void SDL_UpdateCursorAnimation(void)
{
}

void SDL_SendPendingPenProximity(void)
{
}

void SDL_InitWindowEventWatch(void)
{
}

void SDL_QuitWindowEventWatch(void)
{
}

void SDL_QuitAsyncIO(void)
{
}

SDL_SensorID *SDL_GetSensors(int *count)
{
   if (count)
      *count = 0;
   return NULL;
}

SDL_SensorType SDL_GetSensorTypeForID(SDL_SensorID instance_id)
{
   (void)instance_id;
   return SDL_SENSOR_INVALID;
}

const char *SDL_GetSensorNameForID(SDL_SensorID instance_id)
{
   (void)instance_id;
   return NULL;
}

SDL_Sensor *SDL_OpenSensor(SDL_SensorID instance_id)
{
   (void)instance_id;
   return NULL;
}

void SDL_CloseSensor(SDL_Sensor *sensor)
{
   (void)sensor;
}

bool SDL_HasActiveTrays(void)
{
   return false;
}

void SDL_UpdateTrays(void)
{
}

void SDL_CleanupTrays(void)
{
}

void SDL_QuitPixelFormatDetails(void)
{
}

SDL_Surface *SDL_ConvertSurface(SDL_Surface *surface, SDL_PixelFormat format)
{
   (void)surface;
   (void)format;
   return NULL;
}

void SDL_DestroySurface(SDL_Surface *surface)
{
   (void)surface;
}

SDL_VideoDevice *SDL_GetVideoDevice(void)
{
   return NULL;
}

bool SDL_HasWindows(void)
{
   return false;
}

SDL_Window *SDL_GetToplevelForKeyboardFocus(void)
{
   return NULL;
}

void SDL_ToggleDragAndDropSupport(void)
{
}

bool SDL_MinimizeWindow(SDL_Window *window)
{
   (void)window;
   return SDL_Unsupported();
}

bool SDL_RestoreWindow(SDL_Window *window)
{
   (void)window;
   return SDL_Unsupported();
}

SDL_DisplayID SDL_GetPrimaryDisplay(void)
{
   return 0;
}

SDL_DisplayOrientation SDL_GetNaturalDisplayOrientation(SDL_DisplayID displayID)
{
   (void)displayID;
   return SDL_ORIENTATION_UNKNOWN;
}

SDL_SystemTheme SDL_GetSystemTheme(void)
{
   return SDL_SYSTEM_THEME_UNKNOWN;
}

#ifndef SDL_PLATFORM_WINDOWS
void SDL_Gtk_Quit(void)
{
}

char *SDL_SYS_GetBasePath(void)
{
   return NULL;
}

char *SDL_SYS_GetExeName(void)
{
   return NULL;
}

char *SDL_SYS_GetPrefPath(const char *org, const char *app)
{
   (void)org;
   (void)app;
   return NULL;
}

char *SDL_SYS_GetUserFolder(SDL_Folder folder)
{
   (void)folder;
   return NULL;
}
#endif

#ifdef SDL_PLATFORM_LINUX
Uint64 SDL_EVDEV_GetEventTimestamp(struct input_event *event)
{
   (void)event;
   return SDL_GetTicksNS();
}
#endif

#ifdef SDL_PLATFORM_MACOS
static bool no_joysticks_init(void)
{
   return true;
}

static int no_joysticks_count(void)
{
   return 0;
}

static void no_joysticks_detect(void)
{
}

static bool no_joysticks_present(Uint16 vendor_id, Uint16 product_id, Uint16 version, const char *name)
{
   (void)vendor_id;
   (void)product_id;
   (void)version;
   (void)name;
   return false;
}

static void no_joysticks_quit(void)
{
}

SDL_JoystickDriver SDL_IOS_JoystickDriver = {
   .Init = no_joysticks_init,
   .GetCount = no_joysticks_count,
   .Detect = no_joysticks_detect,
   .IsDevicePresent = no_joysticks_present,
   .Quit = no_joysticks_quit,
};
#endif
