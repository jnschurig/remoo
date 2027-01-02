#include <SDL3/SDL.h>

typedef void (*remoo_sdl_log_fn)(int priority, const char *message);

typedef struct {
   Uint32 buttons;
   Sint16 axes[SDL_GAMEPAD_AXIS_COUNT];
} remoo_sdl_state;

#define MAX_BUTTONS 32
#define MAX_AXES 8
#define MAX_HATS 4

typedef struct {
   Uint32 buttons;
   Sint16 axes[MAX_AXES];
   Sint16 rest[MAX_AXES];
   Uint8 hats[MAX_HATS];
} remoo_sdl_joystick_state;

typedef struct {
   Uint8 type;
   Uint8 driver;
   Uint8 face[4];
   Uint8 buttons[SDL_GAMEPAD_BUTTON_COUNT];
   Uint8 left_trigger;
   Uint8 right_trigger;
} remoo_sdl_description;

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

void remoo_sdl_read_joystick(SDL_Joystick *joystick, remoo_sdl_joystick_state *state)
{
   SDL_zerop(state);
   for (int i = 0; i < SDL_min(SDL_GetNumJoystickButtons(joystick), MAX_BUTTONS); i++)
      if (SDL_GetJoystickButton(joystick, i))
         state->buttons |= 1U << i;
   for (int i = 0; i < SDL_min(SDL_GetNumJoystickAxes(joystick), MAX_AXES); i++)
      if (SDL_GetJoystickAxisInitialState(joystick, i, &state->rest[i]))
         state->axes[i] = SDL_GetJoystickAxis(joystick, i);
   for (int i = 0; i < SDL_min(SDL_GetNumJoystickHats(joystick), MAX_HATS); i++)
      state->hats[i] = SDL_GetJoystickHat(joystick, i);
}

static Uint8 *number_of(remoo_sdl_description *to, const SDL_GamepadBinding *binding)
{
   if (binding->output_type == SDL_GAMEPAD_BINDTYPE_BUTTON) {
      const int button = binding->output.button;
      return button >= 0 && button < SDL_GAMEPAD_BUTTON_COUNT ? &to->buttons[button] : NULL;
   }
   if (binding->output_type != SDL_GAMEPAD_BINDTYPE_AXIS)
      return NULL;
   switch (binding->output.axis.axis) {
   case SDL_GAMEPAD_AXIS_LEFT_TRIGGER:
      return &to->left_trigger;
   case SDL_GAMEPAD_AXIS_RIGHT_TRIGGER:
      return &to->right_trigger;
   default:
      return NULL;
   }
}

void remoo_sdl_describe(SDL_Gamepad *gamepad, remoo_sdl_description *to)
{
   SDL_zerop(to);
   to->type = (Uint8)SDL_GetGamepadType(gamepad);
   to->driver = SDL_GetJoystickGUID(SDL_GetGamepadJoystick(gamepad)).data[14];
   for (int i = 0; i < 4; i++)
      to->face[i] = (Uint8)SDL_GetGamepadButtonLabel(gamepad, (SDL_GamepadButton)(SDL_GAMEPAD_BUTTON_SOUTH + i));
   int count = 0;
   SDL_GamepadBinding **bindings = SDL_GetGamepadBindings(gamepad, &count);
   for (int i = 0; i < count; i++) {
      if (bindings[i]->input_type != SDL_GAMEPAD_BINDTYPE_BUTTON)
         continue;
      const int button = bindings[i]->input.button;
      Uint8 *number = number_of(to, bindings[i]);
      if (number && *number == 0 && button >= 0 && button < 255)
         *number = (Uint8)(button + 1);
   }
   SDL_free((void *)bindings);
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

SDL_JoystickID remoo_sdl_attach_virtual_joystick(const char *name, Uint16 vendor, Uint16 product, Uint16 buttons)
{
   SDL_VirtualJoystickDesc desc;
   SDL_INIT_INTERFACE(&desc);
   desc.type = SDL_JOYSTICK_TYPE_UNKNOWN;
   desc.name = name;
   desc.vendor_id = vendor;
   desc.product_id = product;
   desc.nbuttons = buttons;
   desc.naxes = MAX_AXES;
   desc.nhats = MAX_HATS;
   return SDL_AttachVirtualJoystick(&desc);
}
