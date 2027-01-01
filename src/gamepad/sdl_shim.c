#include <SDL3/SDL.h>

typedef void (*remoo_sdl_log_fn)(int priority, const char *message);

typedef struct {
   Uint32 buttons;
   Sint16 axes[SDL_GAMEPAD_AXIS_COUNT];
} remoo_sdl_state;

typedef struct {
   const char *name;
   const char *value;
} remoo_sdl_hint;

static const remoo_sdl_hint always[] = {
   {SDL_HINT_NO_SIGNAL_HANDLERS, "1"},
   {SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS, "1"},
   {SDL_HINT_JOYSTICK_ENHANCED_REPORTS, "0"},
#ifdef SDL_PLATFORM_MACOS
   {SDL_HINT_JOYSTICK_HIDAPI_GIP, "0"},
#endif
};

static const char *const hardware_drivers[] = {
   SDL_HINT_JOYSTICK_HIDAPI,
   SDL_HINT_JOYSTICK_IOKIT,
   SDL_HINT_JOYSTICK_DIRECTINPUT,
   SDL_HINT_XINPUT_ENABLED,
};

static remoo_sdl_log_fn log_sink;

static void SDLCALL on_log(void *userdata, int category, SDL_LogPriority priority, const char *message)
{
   (void)userdata;
   (void)category;
   log_sink((int)priority, message);
}

static SDL_AssertState SDLCALL on_assert(const SDL_AssertData *data, void *userdata)
{
   (void)userdata;
   SDL_LogError(SDL_LOG_CATEGORY_ASSERT, "%s:%d: assertion failed: %s", data->filename, data->linenum, data->condition);
   return SDL_ASSERTION_ALWAYS_IGNORE;
}

bool remoo_sdl_start(remoo_sdl_log_fn log, bool hardware)
{
   log_sink = log;
   SDL_SetLogOutputFunction(on_log, NULL);
   SDL_SetLogPriorities(SDL_LOG_PRIORITY_WARN);
   SDL_SetAssertionHandler(on_assert, NULL);
   for (size_t i = 0; i < SDL_arraysize(always); i++)
      SDL_SetHintWithPriority(always[i].name, always[i].value, SDL_HINT_OVERRIDE);
   for (size_t i = 0; i < SDL_arraysize(hardware_drivers); i++)
      SDL_SetHintWithPriority(hardware_drivers[i], hardware ? "1" : "0", SDL_HINT_OVERRIDE);
   return SDL_InitSubSystem(SDL_INIT_GAMEPAD);
}

void remoo_sdl_poll(void)
{
   SDL_UpdateGamepads();
   SDL_FlushEvents(SDL_EVENT_FIRST, SDL_EVENT_LAST);
}

void remoo_sdl_read(SDL_Gamepad *gamepad, remoo_sdl_state *state)
{
   state->buttons = 0;
   for (int i = 0; i < SDL_GAMEPAD_BUTTON_COUNT; i++)
      if (SDL_GetGamepadButton(gamepad, (SDL_GamepadButton)i))
         state->buttons |= 1U << i;
   for (int i = 0; i < SDL_GAMEPAD_AXIS_COUNT; i++)
      state->axes[i] = SDL_GetGamepadAxis(gamepad, (SDL_GamepadAxis)i);
}

SDL_JoystickID remoo_sdl_attach_virtual(const char *name, Uint16 vendor, Uint16 product)
{
   SDL_VirtualJoystickDesc desc;
   SDL_INIT_INTERFACE(&desc);
   desc.type = SDL_JOYSTICK_TYPE_GAMEPAD;
   desc.name = name;
   desc.vendor_id = vendor;
   desc.product_id = product;
   desc.nbuttons = SDL_GAMEPAD_BUTTON_COUNT;
   desc.naxes = SDL_GAMEPAD_AXIS_COUNT;
   return SDL_AttachVirtualJoystick(&desc);
}
