#include "halcyon_channels.h"

#include <gio/gio.h>

struct _HalcyonChannels {
  FlMethodChannel* trash;
  FlMethodChannel* open_with;
  FlMethodChannel* gpu;
  FlMethodChannel* window_channel;
  GtkWindow* window;
};

// trash_service.dart:7 — channel name.
static constexpr char kTrashChannel[] = "halcyon/trash";
// trash_service.dart:11 — method name and argument-map key.
static constexpr char kTrashMethod[] = "trashFile";
static constexpr char kPathKey[] = "path";
// open_with_channel.dart:30 (channel), :36 (method).
static constexpr char kOpenWithChannel[] = "halcyon/open_with";
static constexpr char kOpenFileMethod[] = "openFile";

static FlMethodResponse* handle_trash_file(FlValue* args) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "INVALID_ARGS", "Missing path", nullptr));
  }
  FlValue* path_value = fl_value_lookup_string(args, kPathKey);
  if (path_value == nullptr ||
      fl_value_get_type(path_value) != FL_VALUE_TYPE_STRING) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "INVALID_ARGS", "Missing path", nullptr));
  }
  const gchar* path = fl_value_get_string(path_value);
  if (path == nullptr || path[0] == '\0') {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "INVALID_ARGS", "Missing path", nullptr));
  }

  g_autoptr(GFile) file = g_file_new_for_path(path);
  g_autoptr(GError) error = nullptr;
  if (!g_file_trash(file, nullptr, &error)) {
    return FL_METHOD_RESPONSE(fl_method_error_response_new(
        "TRASH_FAILED",
        error != nullptr ? error->message : "Failed to move file to trash",
        nullptr));
  }
  // trash_service.dart:11 awaits invokeMethod<void>: success with a null result.
  return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
}

static void trash_method_call_cb(FlMethodChannel* channel,
                                 FlMethodCall* method_call,
                                 gpointer user_data) {
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(fl_method_call_get_name(method_call), kTrashMethod) == 0) {
    response = handle_trash_file(fl_method_call_get_args(method_call));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond on %s: %s", kTrashChannel, error->message);
  }
}

// gpu_choice_channel.dart — channel, methods and keys.
static constexpr char kGpuChannel[] = "halcyon/gpu";
static constexpr char kGpuStateMethod[] = "gpuState";
static constexpr char kRelaunchWithGpuMethod[] = "relaunchWithGpu";
static constexpr char kGpuIdentifierKey[] = "id";

static const HalcyonGpu* gpu_at(const HalcyonGpuChoice* choice, guint index) {
  return static_cast<const HalcyonGpu*>(g_ptr_array_index(choice->gpus, index));
}

// Same map shape as windows/runner/halcyon_channels.cpp GpuStateValue. There
// is no engine adapter API on Linux (flutter_linux 3.50.1), so engineId is
// null; the display plugin's GL_DEVICE_UUID check still fails loudly if the
// engine and the decoder disagree.
static FlValue* gpu_state_value(const HalcyonGpuChoice* choice) {
  FlValue* adapters = fl_value_new_list();
  for (guint index = 0; index < choice->gpus->len; ++index) {
    const HalcyonGpu* gpu = gpu_at(choice, index);
    FlValue* adapter = fl_value_new_map();
    fl_value_set_string_take(adapter, "id", fl_value_new_string(gpu->identifier));
    fl_value_set_string_take(adapter, "name", fl_value_new_string(gpu->name));
    fl_value_set_string_take(
        adapter, "dedicatedVideoMemoryBytes",
        gpu->dedicated_video_memory_bytes < 0
            ? fl_value_new_null()
            : fl_value_new_int(gpu->dedicated_video_memory_bytes));
    fl_value_append_take(adapters, adapter);
  }
  FlValue* state = fl_value_new_map();
  fl_value_set_string_take(state, "adapters", adapters);
  fl_value_set_string_take(
      state, "chosenId",
      choice->chosen_index < 0
          ? fl_value_new_null()
          : fl_value_new_string(
                gpu_at(choice, static_cast<guint>(choice->chosen_index))
                    ->identifier));
  fl_value_set_string_take(state, "engineId", fl_value_new_null());
  fl_value_set_string_take(state, "engineName", fl_value_new_null());
  fl_value_set_string_take(state, "savedMissingName",
                           choice->saved_missing_name == nullptr
                               ? fl_value_new_null()
                               : fl_value_new_string(choice->saved_missing_name));
  fl_value_set_string_take(state, "error", fl_value_new_null());
  return state;
}

static FlMethodResponse* handle_relaunch_with_gpu(
    const HalcyonGpuChoice* choice, FlValue* args) {
  FlValue* identifier =
      args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP
          ? fl_value_lookup_string(args, kGpuIdentifierKey)
          : nullptr;
  const gchar* wanted =
      identifier != nullptr &&
              fl_value_get_type(identifier) == FL_VALUE_TYPE_STRING
          ? fl_value_get_string(identifier)
          : "";
  for (guint index = 0; index < choice->gpus->len; ++index) {
    const HalcyonGpu* gpu = gpu_at(choice, index);
    if (g_strcmp0(gpu->identifier, wanted) != 0) continue;
    g_autofree gchar* failure = halcyon_gpu_choice_save_and_relaunch(gpu);
    if (failure != nullptr) {
      return FL_METHOD_RESPONSE(
          fl_method_error_response_new("RELAUNCH_FAILED", failure, nullptr));
    }
    // The new instance is running; this one quits.
    g_application_quit(g_application_get_default());
    return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  }
  g_autofree gchar* message = g_strdup_printf("No GPU with id '%s'", wanted);
  return FL_METHOD_RESPONSE(
      fl_method_error_response_new("UNKNOWN_GPU", message, nullptr));
}

static void gpu_method_call_cb(FlMethodChannel* channel,
                               FlMethodCall* method_call, gpointer user_data) {
  const HalcyonGpuChoice* choice =
      static_cast<const HalcyonGpuChoice*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, kGpuStateMethod) == 0) {
    g_autoptr(FlValue) state = gpu_state_value(choice);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(state));
  } else if (g_strcmp0(method, kRelaunchWithGpuMethod) == 0) {
    response =
        handle_relaunch_with_gpu(choice, fl_method_call_get_args(method_call));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond on %s: %s", kGpuChannel, error->message);
  }
}

// window_geometry_service.dart: halcyon/window, the same methods and
// argument shapes as the macOS (MainFlutterWindow.swift) and Windows
// (halcyon_channels.cpp) runners. GDK positions and sizes are application
// pixels, which already include the monitor scale, so every display reports
// scale 1 (one GDK pixel per Flutter logical pixel).
static constexpr char kWindowChannel[] = "halcyon/window";

static FlValue* rectangle_value(double left, double top, double width,
                                double height) {
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "left", fl_value_new_float(left));
  fl_value_set_string_take(map, "top", fl_value_new_float(top));
  fl_value_set_string_take(map, "width", fl_value_new_float(width));
  fl_value_set_string_take(map, "height", fl_value_new_float(height));
  return map;
}

// Reads the float `key` of map `args` into `out`; FALSE when missing.
static gboolean float_argument(FlValue* args, const char* key, double* out) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return FALSE;
  }
  FlValue* value = fl_value_lookup_string(args, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_FLOAT) {
    return FALSE;
  }
  *out = fl_value_get_float(value);
  return TRUE;
}

static FlValue* window_frame_value(GtkWindow* window) {
  gint left = 0, top = 0, width = 0, height = 0;
  gtk_window_get_position(window, &left, &top);
  gtk_window_get_size(window, &width, &height);
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  // A window that was never shown has no GdkWindow and no state yet.
  const GdkWindowState state =
      gdk_window == nullptr ? static_cast<GdkWindowState>(0)
                            : gdk_window_get_state(gdk_window);
  FlValue* frame = rectangle_value(left, top, width, height);
  fl_value_set_string_take(frame, "maximized",
                           fl_value_new_bool(gtk_window_is_maximized(window)));
  fl_value_set_string_take(
      frame, "minimized",
      fl_value_new_bool((state & GDK_WINDOW_STATE_ICONIFIED) != 0));
  fl_value_set_string_take(
      frame, "fullScreen",
      fl_value_new_bool((state & GDK_WINDOW_STATE_FULLSCREEN) != 0));
  return frame;
}

static FlValue* displays_value(GtkWindow* window) {
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  const int count = gdk_display_get_n_monitors(display);
  GdkMonitor* primary = gdk_display_get_primary_monitor(display);
  FlValue* list = fl_value_new_list();
  for (int index = 0; index < count; index++) {
    GdkMonitor* monitor = gdk_display_get_monitor(display, index);
    GdkRectangle area;
    gdk_monitor_get_workarea(monitor, &area);
    FlValue* entry = rectangle_value(area.x, area.y, area.width, area.height);
    const char* model = gdk_monitor_get_model(monitor);
    g_autofree gchar* id = model != nullptr
                               ? g_strdup(model)
                               : g_strdup_printf("monitor-%d", index);
    fl_value_set_string_take(entry, "id", fl_value_new_string(id));
    fl_value_set_string_take(entry, "scale", fl_value_new_float(1.0));
    // Wayland reports no primary monitor; the first one stands in for it.
    const gboolean is_primary =
        primary != nullptr ? monitor == primary : index == 0;
    fl_value_set_string_take(entry, "primary", fl_value_new_bool(is_primary));
    fl_value_append_take(list, entry);
  }
  return list;
}

static void window_method_call_cb(FlMethodChannel* channel,
                                  FlMethodCall* method_call,
                                  gpointer user_data) {
  HalcyonChannels* self = static_cast<HalcyonChannels*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, "frame") == 0) {
    g_autoptr(FlValue) frame = window_frame_value(self->window);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(frame));
  } else if (g_strcmp0(method, "displays") == 0) {
    g_autoptr(FlValue) displays = displays_value(self->window);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(displays));
  } else if (g_strcmp0(method, "setFrame") == 0) {
    double left = 0, top = 0, width = 0, height = 0;
    if (!float_argument(args, "left", &left) ||
        !float_argument(args, "top", &top) ||
        !float_argument(args, "width", &width) ||
        !float_argument(args, "height", &height)) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "INVALID_ARGS", "setFrame needs left, top, width, height", nullptr));
    } else {
      gtk_window_move(self->window, static_cast<gint>(left),
                      static_cast<gint>(top));
      gtk_window_resize(self->window, static_cast<gint>(width),
                        static_cast<gint>(height));
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    }
  } else if (g_strcmp0(method, "setMinimumSize") == 0) {
    double width = 0, height = 0;
    if (!float_argument(args, "width", &width) ||
        !float_argument(args, "height", &height)) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "INVALID_ARGS", "setMinimumSize needs width, height", nullptr));
    } else {
      GdkGeometry geometry = {};
      geometry.min_width = static_cast<gint>(width);
      geometry.min_height = static_cast<gint>(height);
      gtk_window_set_geometry_hints(self->window, nullptr, &geometry,
                                    GDK_HINT_MIN_SIZE);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    }
  } else if (g_strcmp0(method, "maximize") == 0) {
    gtk_window_maximize(self->window);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "show") == 0) {
    gtk_widget_show(GTK_WIDGET(self->window));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond on %s: %s", kWindowChannel, error->message);
  }
}

// configure-event and window-state-event: tell Dart the frame changed.
static gboolean window_changed_cb(GtkWidget* widget, GdkEvent* event,
                                  gpointer user_data) {
  HalcyonChannels* self = static_cast<HalcyonChannels*>(user_data);
  fl_method_channel_invoke_method(self->window_channel, "frameChanged",
                                  nullptr, nullptr, nullptr, nullptr);
  return FALSE;
}

HalcyonChannels* halcyon_channels_new(FlBinaryMessenger* messenger,
                                      const HalcyonGpuChoice* gpu_choice,
                                      GtkWindow* window) {
  HalcyonChannels* self = g_new0(HalcyonChannels, 1);

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();

  self->trash = fl_method_channel_new(messenger, kTrashChannel,
                                      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->trash, trash_method_call_cb,
                                            nullptr, nullptr);

  self->gpu =
      fl_method_channel_new(messenger, kGpuChannel, FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->gpu, gpu_method_call_cb,
      const_cast<HalcyonGpuChoice*>(gpu_choice), nullptr);

  // Push-only, no handler: open_with_channel.dart:5-11 explains why a
  // Dart -> platform call loses the cold-start race.
  self->open_with = fl_method_channel_new(messenger, kOpenWithChannel,
                                          FL_METHOD_CODEC(codec));
  self->window = window;
  self->window_channel =
      fl_method_channel_new(messenger, kWindowChannel, FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->window_channel, window_method_call_cb, self, nullptr);
  g_signal_connect(window, "configure-event", G_CALLBACK(window_changed_cb),
                   self);
  g_signal_connect(window, "window-state-event",
                   G_CALLBACK(window_changed_cb), self);

  return self;
}

void halcyon_channels_push_open_file(HalcyonChannels* self,
                                     const gchar* path) {
  if (self == nullptr || path == nullptr || path[0] == '\0') return;
  g_autoptr(FlValue) argument = fl_value_new_string(path);
  fl_method_channel_invoke_method(self->open_with, kOpenFileMethod, argument,
                                  nullptr, nullptr, nullptr);
}

void halcyon_channels_free(HalcyonChannels* self) {
  if (self == nullptr) return;
  g_clear_object(&self->trash);
  g_clear_object(&self->gpu);
  g_clear_object(&self->open_with);
  // No signal disconnect: the application window is destroyed before the
  // application disposes these channels, and its handlers go with it.
  g_clear_object(&self->window_channel);
  g_free(self);
}
