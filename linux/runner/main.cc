#include "gpu_choice.h"
#include "my_application.h"

int main(int argc, char** argv) {
  // Before GTK and EGL load: the driver reads these variables once.
  HalcyonGpuChoice* gpu_choice = halcyon_gpu_choice_resolve_and_apply();
  g_autoptr(MyApplication) app = my_application_new(gpu_choice);
  return g_application_run(G_APPLICATION(app), argc, argv);
}
