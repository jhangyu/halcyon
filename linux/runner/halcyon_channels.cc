#include "halcyon_channels.h"

#include <gio/gio.h>

struct _HalcyonChannels {
  FlMethodChannel* trash;
  FlMethodChannel* open_with;
  FlMethodChannel* gpu;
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

HalcyonChannels* halcyon_channels_new(FlBinaryMessenger* messenger,
                                      const HalcyonGpuChoice* gpu_choice) {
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
  g_free(self);
}
