#include "gpu_choice.h"

#include <stdlib.h>
#include <string.h>

// PCI vendor identifiers that select the driver environment variables.
static constexpr guint kVendorNvidia = 0x10de;
static constexpr guint kVendorAmd = 0x1002;
static constexpr guint kVendorIntel = 0x8086;

static constexpr char kDrmClassPath[] = "/sys/class/drm";

static void gpu_free(gpointer data) {
  HalcyonGpu* gpu = static_cast<HalcyonGpu*>(data);
  g_free(gpu->identifier);
  g_free(gpu->name);
  g_free(gpu);
}

// Reads a sysfs file and returns its trimmed contents, or NULL.
static gchar* read_trimmed(const gchar* path) {
  gchar* contents = nullptr;
  if (!g_file_get_contents(path, &contents, nullptr, nullptr)) {
    return nullptr;
  }
  return g_strstrip(contents);
}

static gchar* choice_file_path(void) {
  return g_build_filename(g_get_user_config_dir(), "halcyon", "gpu_choice.txt",
                          nullptr);
}

static const gchar* vendor_name(guint vendor) {
  switch (vendor) {
    case kVendorNvidia:
      return "NVIDIA";
    case kVendorAmd:
      return "AMD";
    case kVendorIntel:
      return "Intel";
    default:
      return "GPU";
  }
}

static GPtrArray* enumerate_gpus(void) {
  GPtrArray* gpus = g_ptr_array_new_with_free_func(gpu_free);
  GDir* directory = g_dir_open(kDrmClassPath, 0, nullptr);
  if (directory == nullptr) {
    return gpus;
  }
  const gchar* entry;
  while ((entry = g_dir_read_name(directory)) != nullptr) {
    // card0, card1, ... (connectors are card0-HDMI-A-1 and are skipped).
    if (!g_str_has_prefix(entry, "card") || strchr(entry, '-') != nullptr) {
      continue;
    }
    g_autofree gchar* device =
        g_build_filename(kDrmClassPath, entry, "device", nullptr);
    g_autofree gchar* vendor_path = g_build_filename(device, "vendor", nullptr);
    g_autofree gchar* device_path = g_build_filename(device, "device", nullptr);
    g_autofree gchar* uevent_path = g_build_filename(device, "uevent", nullptr);
    g_autofree gchar* memory_path =
        g_build_filename(device, "mem_info_vram_total", nullptr);
    g_autofree gchar* vendor_text = read_trimmed(vendor_path);
    g_autofree gchar* device_text = read_trimmed(device_path);
    g_autofree gchar* uevent = read_trimmed(uevent_path);
    const gchar* slot = uevent == nullptr ? nullptr
                                          : strstr(uevent, "PCI_SLOT_NAME=");
    if (vendor_text == nullptr || device_text == nullptr || slot == nullptr) {
      continue;  // not a PCI GPU (for example a virtual display device)
    }
    slot += strlen("PCI_SLOT_NAME=");
    HalcyonGpu* gpu = g_new0(HalcyonGpu, 1);
    gpu->identifier = g_strndup(slot, strcspn(slot, "\n"));
    gpu->vendor_identifier =
        static_cast<guint>(g_ascii_strtoull(vendor_text, nullptr, 16));
    gpu->name = g_strdup_printf("%s %s (%s)", vendor_name(gpu->vendor_identifier),
                                device_text, gpu->identifier);
    g_autofree gchar* memory_text = read_trimmed(memory_path);
    gpu->dedicated_video_memory_bytes =
        memory_text == nullptr ? -1 : g_ascii_strtoll(memory_text, nullptr, 10);
    g_ptr_array_add(gpus, gpu);
  }
  g_dir_close(directory);
  return gpus;
}

// Exports the driver variables that route GL/EGL to |gpu|.
static void apply_environment(const HalcyonGpu* gpu) {
  unsetenv("DRI_PRIME");
  unsetenv("__NV_PRIME_RENDER_OFFLOAD");
  unsetenv("__GLX_VENDOR_LIBRARY_NAME");
  if (gpu->vendor_identifier == kVendorNvidia) {
    setenv("__NV_PRIME_RENDER_OFFLOAD", "1", 1);
    setenv("__GLX_VENDOR_LIBRARY_NAME", "nvidia", 1);
    return;
  }
  // Mesa's DRI_PRIME accepts "pci-<domain>_<bus>_<device>_<function>".
  g_autofree gchar* tag = g_strdup_printf("pci-%s", gpu->identifier);
  g_strdelimit(tag, ":.", '_');
  setenv("DRI_PRIME", tag, 1);
}

HalcyonGpuChoice* halcyon_gpu_choice_resolve_and_apply(void) {
  HalcyonGpuChoice* choice = g_new0(HalcyonGpuChoice, 1);
  choice->gpus = enumerate_gpus();
  choice->chosen_index = -1;

  // File format: line 1 the PCI slot, line 2 the name.
  g_autofree gchar* path = choice_file_path();
  g_autofree gchar* contents = nullptr;
  if (!g_file_get_contents(path, &contents, nullptr, nullptr)) {
    return choice;
  }
  g_auto(GStrv) lines = g_strsplit(contents, "\n", 3);
  if (lines[0] == nullptr || lines[0][0] == '\0') {
    return choice;
  }
  for (guint index = 0; index < choice->gpus->len; ++index) {
    const HalcyonGpu* gpu =
        static_cast<const HalcyonGpu*>(g_ptr_array_index(choice->gpus, index));
    if (g_strcmp0(gpu->identifier, lines[0]) == 0) {
      choice->chosen_index = static_cast<gint>(index);
      apply_environment(gpu);
      return choice;
    }
  }
  choice->saved_missing_name =
      g_strdup(lines[1] != nullptr && lines[1][0] != '\0' ? lines[1] : lines[0]);
  return choice;
}

gchar* halcyon_gpu_choice_save_and_relaunch(const HalcyonGpu* gpu) {
  g_autofree gchar* path = choice_file_path();
  g_autofree gchar* folder = g_path_get_dirname(path);
  g_mkdir_with_parents(folder, 0700);
  g_autofree gchar* contents =
      g_strdup_printf("%s\n%s\n", gpu->identifier, gpu->name);
  g_autoptr(GError) error = nullptr;
  if (!g_file_set_contents(path, contents, -1, &error)) {
    return g_strdup_printf("cannot write %s: %s", path, error->message);
  }

  // Same executable, same arguments; the new process applies the saved GPU.
  g_autofree gchar* command_line = nullptr;
  gsize length = 0;
  if (!g_file_get_contents("/proc/self/cmdline", &command_line, &length,
                           &error)) {
    return g_strdup_printf("cannot read /proc/self/cmdline: %s",
                           error->message);
  }
  g_autoptr(GPtrArray) arguments = g_ptr_array_new();
  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", &error);
  if (executable == nullptr) {
    return g_strdup_printf("cannot read /proc/self/exe: %s", error->message);
  }
  g_ptr_array_add(arguments, executable);
  // cmdline is NUL-separated; argument 0 is replaced by the resolved path.
  for (gsize offset = strlen(command_line) + 1; offset < length;
       offset += strlen(command_line + offset) + 1) {
    g_ptr_array_add(arguments, command_line + offset);
  }
  g_ptr_array_add(arguments, nullptr);
  if (!g_spawn_async(nullptr, reinterpret_cast<gchar**>(arguments->pdata),
                     nullptr, G_SPAWN_DEFAULT, nullptr, nullptr, nullptr,
                     &error)) {
    return g_strdup_printf("cannot start %s: %s", executable, error->message);
  }
  return nullptr;
}

void halcyon_gpu_choice_free(HalcyonGpuChoice* choice) {
  if (choice == nullptr) return;
  g_ptr_array_unref(choice->gpus);
  g_free(choice->saved_missing_name);
  g_free(choice);
}
