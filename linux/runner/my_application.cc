#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"
#include "halcyon_channels.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  HalcyonChannels* channels;
  gchar* pending_open_file;
  HalcyonGpuChoice* gpu_choice;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView *view)
{
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "Halcyon");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "Halcyon");
  }

  gtk_window_set_default_size(window, 1280, 720);

  // Set the window icon. The icon is installed alongside the binary at
  // <bundle>/data/icons/halcyon.png (see linux/CMakeLists.txt); resolve it
  // relative to the running executable so it works both from the build
  // bundle and from a packaged install.
  {
    g_autoptr(GError) icon_error = nullptr;
    g_autofree gchar* exe_path = g_file_read_link("/proc/self/exe", &icon_error);
    if (exe_path != nullptr) {
      g_autofree gchar* exe_dir = g_path_get_dirname(exe_path);
      g_autofree gchar* icon_path =
          g_build_filename(exe_dir, "data", "icons", "halcyon.png", nullptr);
      g_autoptr(GError) load_error = nullptr;
      if (!gtk_window_set_icon_from_file(window, icon_path, &load_error) &&
          load_error != nullptr) {
        g_warning("Failed to load window icon from %s: %s", icon_path,
                   load_error->message);
      }
    } else if (icon_error != nullptr) {
      g_warning("Failed to resolve executable path for window icon: %s",
                icon_error->message);
    }
    // Also register the icon name so GTK/desktop environments that resolve
    // icons via the .desktop file's Icon= key (installed icon theme lookup)
    // can find it too.
    gtk_window_set_icon_name(window, "halcyon");
  }

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000 for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb), self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  // Halcyon's own channels live on the engine messenger, not in a plugin --
  // mirroring macos/Runner/AppDelegate.swift and
  // windows/runner/halcyon_channels.cpp:46-94.
  self->channels = halcyon_channels_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      self->gpu_choice);

  // Dart has certainly not registered its halcyon/open_with handler yet; the
  // channel is push-only precisely so Flutter buffers this until it does
  // (open_with_channel.dart:5-11).
  if (self->pending_open_file != nullptr) {
    halcyon_channels_push_open_file(self->channels, self->pending_open_file);
    g_clear_pointer(&self->pending_open_file, g_free);
  }

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application, gchar*** arguments, int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  // "Open With" from a file manager runs `halcyon <uri-or-path>` via the
  // .desktop Exec= field code. g_file_new_for_commandline_arg accepts both a
  // file:// URI (%U) and a plain path; a non-local URI yields no path and is
  // dropped rather than pushed (open_with_channel.dart:21-23 ignores paths
  // that do not exist, so dropping is safe).
  for (gchar** arg = *arguments + 1; *arg != nullptr; arg++) {
    if ((*arg)[0] == '-') continue;
    g_autoptr(GFile) file = g_file_new_for_commandline_arg(*arg);
    g_autofree gchar* local_path = g_file_get_path(file);
    if (local_path != nullptr) {
      g_clear_pointer(&self->pending_open_file, g_free);
      self->pending_open_file = g_steal_pointer(&local_path);
    }
    break;
  }

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
     g_warning("Failed to register: %s", error->message);
     *exit_status = 1;
     return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_pointer(&self->pending_open_file, g_free);
  if (self->channels != nullptr) {
    halcyon_channels_free(self->channels);
    self->channels = nullptr;
  }
  g_clear_pointer(&self->gpu_choice, halcyon_gpu_choice_free);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line = my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new(HalcyonGpuChoice* gpu_choice) {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  MyApplication* self = MY_APPLICATION(
      g_object_new(my_application_get_type(), "application-id", APPLICATION_ID,
                   "flags", G_APPLICATION_NON_UNIQUE, nullptr));
  self->gpu_choice = gpu_choice;
  return self;
}
