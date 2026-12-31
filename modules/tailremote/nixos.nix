{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.mymodule.apps.tailremote;
  dynamicLinker = pkgs.stdenv.cc.bintools.dynamicLinker;

  runtimeLibPath = "/run/opengl-driver/lib:${
    lib.makeLibraryPath [
      pkgs.cairo
      pkgs.curl.out
      pkgs.glib.out
      pkgs.libei
      pkgs.libgbm
      pkgs.libva
      pkgs.libxkbcommon
      pkgs.openssl
      pkgs.pango.out
      pkgs.pipewire
      pkgs.systemdLibs
      pkgs.wayland
      pkgs.x264
    ]
  }";

  runtimeBinPath = lib.makeBinPath [
    pkgs.curl
    pkgs.libnotify
    pkgs.wl-clipboard
    pkgs.xdg-utils
  ];

  # TailRemote Linux 版向けに以下 2 点をプロセス内 LD_PRELOAD で補う（上流の自己更新後も維持される）:
  # 1. /var/lib/dpkg/status の読取可否判定を通し、Web UI からのリモート更新を有効化する。
  # 2. TAILREMOTE_UINPUT_PINCH=1 時、magnify (Ctrl+連続スクロール) を /dev/uinput 仮想タッチパッドの
  #    2本指ピンチへ変換し、Wayland の zwp_pointer_gesture_pinch_v1 による滑らかなズームを送出する。
  dpkgShim =
    pkgs.runCommandCC "tailremote-dpkg-shim"
      {
        buildInputs = [ pkgs.wayland ];
        shimSrc = ''
          #define _GNU_SOURCE
          #include <dlfcn.h>
          #include <errno.h>
          #include <fcntl.h>
          #include <linux/input.h>
          #include <linux/uinput.h>
          #include <math.h>
          #include <pthread.h>
          #include <stdarg.h>
          #include <stdbool.h>
          #include <stdint.h>
          #include <stdlib.h>
          #include <string.h>
          #include <sys/ioctl.h>
          #include <unistd.h>
          #include <wayland-client-core.h>
          #include <wayland-util.h>

          int access(const char *pathname, int mode) {
            if (pathname && strcmp(pathname, "/var/lib/dpkg/status") == 0) {
              return 0;
            }
            int (*real_access)(const char *, int) = dlsym(RTLD_NEXT, "access");
            return real_access(pathname, mode);
          }

          int faccessat(int dirfd, const char *pathname, int mode, int flags) {
            if (pathname && strcmp(pathname, "/var/lib/dpkg/status") == 0) {
              return 0;
            }
            int (*real_faccessat)(int, const char *, int, int) = dlsym(RTLD_NEXT, "faccessat");
            return real_faccessat(dirfd, pathname, mode, flags);
          }

          enum {
            TP_MAX_X  = 16000,
            TP_MAX_Y  = 11500,
            TP_RES_MM = 100,
            TP_CX     = 8000,
            TP_CY     = 5750,
            TP_D_INIT = 2000,
            TP_D_BASE = 2250,
            TR_EVDEV_LEFTCTRL = 29,
          };

          static pthread_mutex_t g_pinch_lock = PTHREAD_MUTEX_INITIALIZER;
          static int g_uinput_fd = -1;
          static bool g_uinput_enabled = false;
          static bool g_tp_touching = false;
          static double g_tp_scale = 1.0;
          static int32_t g_tp_last_half_span = TP_D_BASE;
          static int32_t g_tp_tracking_seq = 10;

          static bool g_magnify_active = false;
          static bool g_suppress_modifiers = false;
          static bool g_suppress_motion_frame = false;
          static bool g_in_magnify_axis = false;
          static __thread const struct wl_display *tls_motion_display = NULL;

          static bool tp_setup_abs(int fd, uint16_t code, int32_t min_v, int32_t max_v, int32_t res) {
            if (ioctl(fd, UI_SET_ABSBIT, code) < 0) return false;
            struct uinput_abs_setup cfg;
            memset(&cfg, 0, sizeof(cfg));
            cfg.code = code;
            cfg.absinfo.minimum = min_v;
            cfg.absinfo.maximum = max_v;
            cfg.absinfo.resolution = res;
            return ioctl(fd, UI_ABS_SETUP, &cfg) == 0;
          }

          static void tp_push_ev(struct input_event *evs, size_t *n, uint16_t type, uint16_t code, int32_t val) {
            struct input_event *e = &evs[*n];
            memset(e, 0, sizeof(*e));
            e->type = type;
            e->code = code;
            e->value = val;
            (*n)++;
          }

          static bool tp_write_frame(const struct input_event *evs, size_t n) {
            if (g_uinput_fd < 0 || n == 0) return false;
            const uint8_t *p = (const uint8_t *)evs;
            size_t rem = n * sizeof(evs[0]);
            while (rem > 0) {
              ssize_t w = write(g_uinput_fd, p, rem);
              if (w > 0) {
                p += (size_t)w;
                rem -= (size_t)w;
              } else if (w < 0 && errno == EINTR) {
                continue;
              } else {
                return false;
              }
            }
            return true;
          }

          static bool tp_open_uinput_locked(void) {
            if (g_uinput_fd >= 0) return true;
            if (!g_uinput_enabled) return false;

            int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK | O_CLOEXEC);
            if (fd < 0) {
              g_uinput_enabled = false;
              return false;
            }

            bool ok =
              ioctl(fd, UI_SET_EVBIT, EV_SYN) == 0 &&
              ioctl(fd, UI_SET_EVBIT, EV_KEY) == 0 &&
              ioctl(fd, UI_SET_EVBIT, EV_ABS) == 0 &&
              ioctl(fd, UI_SET_KEYBIT, BTN_LEFT) == 0 &&
              ioctl(fd, UI_SET_KEYBIT, BTN_TOUCH) == 0 &&
              ioctl(fd, UI_SET_KEYBIT, BTN_TOOL_FINGER) == 0 &&
              ioctl(fd, UI_SET_KEYBIT, BTN_TOOL_DOUBLETAP) == 0 &&
              ioctl(fd, UI_SET_KEYBIT, BTN_TOOL_TRIPLETAP) == 0 &&
              ioctl(fd, UI_SET_PROPBIT, INPUT_PROP_POINTER) == 0 &&
              ioctl(fd, UI_SET_PROPBIT, INPUT_PROP_BUTTONPAD) == 0 &&
              tp_setup_abs(fd, ABS_X, 0, TP_MAX_X, TP_RES_MM) &&
              tp_setup_abs(fd, ABS_Y, 0, TP_MAX_Y, TP_RES_MM) &&
              tp_setup_abs(fd, ABS_MT_SLOT, 0, 4, 0) &&
              tp_setup_abs(fd, ABS_MT_TRACKING_ID, 0, 65535, 0) &&
              tp_setup_abs(fd, ABS_MT_POSITION_X, 0, TP_MAX_X, TP_RES_MM) &&
              tp_setup_abs(fd, ABS_MT_POSITION_Y, 0, TP_MAX_Y, TP_RES_MM);

            if (ok) {
              struct uinput_setup usetup;
              memset(&usetup, 0, sizeof(usetup));
              usetup.id.bustype = BUS_USB;
              usetup.id.vendor = 0x1d6b;
              usetup.id.product = 0x010a;
              usetup.id.version = 1;
              static const char k_name[] = "TailRemote Virtual Touchpad";
              memcpy(usetup.name, k_name, sizeof(k_name));
              ok = ioctl(fd, UI_DEV_SETUP, &usetup) == 0 &&
                   ioctl(fd, UI_DEV_CREATE) == 0;
            }

            if (!ok) {
              close(fd);
              g_uinput_enabled = false;
              return false;
            }

            g_uinput_fd = fd;
            return true;
          }

          static bool tp_emit_span_locked(int32_t half_span) {
            struct input_event evs[8];
            size_t n = 0;
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_SLOT, 0);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_POSITION_X, TP_CX - half_span);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_SLOT, 1);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_POSITION_X, TP_CX + half_span);
            tp_push_ev(evs, &n, EV_ABS, ABS_X, TP_CX - half_span);
            tp_push_ev(evs, &n, EV_SYN, SYN_REPORT, 0);
            return tp_write_frame(evs, n);
          }

          static bool tp_pinch_begin_locked(void) {
            if (g_tp_touching) return true;
            if (!tp_open_uinput_locked()) return false;

            g_tp_tracking_seq += 2;
            if (g_tp_tracking_seq > 30000) g_tp_tracking_seq = 10;
            const int32_t id0 = g_tp_tracking_seq;
            const int32_t id1 = g_tp_tracking_seq + 1;

            struct input_event evs[16];
            size_t n = 0;
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_SLOT, 0);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_TRACKING_ID, id0);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_POSITION_X, TP_CX - TP_D_INIT);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_POSITION_Y, TP_CY);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_SLOT, 1);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_TRACKING_ID, id1);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_POSITION_X, TP_CX + TP_D_INIT);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_POSITION_Y, TP_CY);
            tp_push_ev(evs, &n, EV_KEY, BTN_TOUCH, 1);
            tp_push_ev(evs, &n, EV_KEY, BTN_TOOL_DOUBLETAP, 1);
            tp_push_ev(evs, &n, EV_ABS, ABS_X, TP_CX - TP_D_INIT);
            tp_push_ev(evs, &n, EV_ABS, ABS_Y, TP_CY);
            tp_push_ev(evs, &n, EV_SYN, SYN_REPORT, 0);
            if (!tp_write_frame(evs, n)) return false;

            /* Disambiguate 2.5mm outward (>1.5mm pinch & >1.3mm tap threshold), then nudge +1 unit into GESTURE_STATE_PINCH. */
            if (!tp_emit_span_locked(TP_D_BASE)) return false;
            if (!tp_emit_span_locked(TP_D_BASE + 1)) return false;

            g_tp_touching = true;
            g_tp_scale = 1.0;
            g_tp_last_half_span = TP_D_BASE + 1;
            return true;
          }

          static void tp_pinch_end_locked(void) {
            if (!g_tp_touching || g_uinput_fd < 0) {
              g_tp_touching = false;
              g_tp_scale = 1.0;
              return;
            }
            struct input_event evs[8];
            size_t n = 0;
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_SLOT, 0);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_TRACKING_ID, -1);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_SLOT, 1);
            tp_push_ev(evs, &n, EV_ABS, ABS_MT_TRACKING_ID, -1);
            tp_push_ev(evs, &n, EV_KEY, BTN_TOUCH, 0);
            tp_push_ev(evs, &n, EV_KEY, BTN_TOOL_DOUBLETAP, 0);
            tp_push_ev(evs, &n, EV_SYN, SYN_REPORT, 0);
            (void)tp_write_frame(evs, n);
            g_tp_touching = false;
            g_tp_scale = 1.0;
          }

          static void tp_pinch_update_locked(double amount) {
            if (!isfinite(amount) || amount == 0.0) return;
            if (!g_tp_touching && !tp_pinch_begin_locked()) return;

            if (amount < -2.0) amount = -2.0;
            if (amount >  2.0) amount =  2.0;
            const double factor = (amount > -0.5 && amount < 0.5) ? (1.0 + amount) : exp(amount);
            double next = g_tp_scale * factor;

            if (next > 3.40 || next < 0.14) {
              tp_pinch_end_locked();
              if (!tp_pinch_begin_locked()) return;
              next = factor;
              if (next > 3.40) next = 3.40;
              if (next < 0.14) next = 0.14;
            }

            g_tp_scale = next;
            int32_t half_span = (int32_t)llround((double)TP_D_BASE * g_tp_scale);
            if (half_span < 250) half_span = 250;
            if (half_span > 7750) half_span = 7750;
            if (half_span != g_tp_last_half_span) {
              g_tp_last_half_span = half_span;
              (void)tp_emit_span_locked(half_span);
            }
          }

          __attribute__((constructor))
          static void tr_shim_init(void) {
            const char *env = getenv("TAILREMOTE_UINPUT_PINCH");
            if (env && strcmp(env, "1") == 0) {
              pthread_mutex_lock(&g_pinch_lock);
              g_uinput_enabled = true;
              (void)tp_open_uinput_locked();
              pthread_mutex_unlock(&g_pinch_lock);
            }
          }

          __attribute__((destructor))
          static void tr_shim_fini(void) {
            pthread_mutex_lock(&g_pinch_lock);
            tp_pinch_end_locked();
            if (g_uinput_fd >= 0) {
              (void)ioctl(g_uinput_fd, UI_DEV_DESTROY);
              close(g_uinput_fd);
              g_uinput_fd = -1;
            }
            pthread_mutex_unlock(&g_pinch_lock);
          }

          static void parse_wl_args(const char *sig, union wl_argument *args, va_list ap) {
            int idx = 0;
            if (!sig) return;
            for (const char *s = sig; *s && idx < 20; ++s) {
              switch (*s) {
                case 'i': args[idx++].i = va_arg(ap, int32_t); break;
                case 'u': args[idx++].u = va_arg(ap, uint32_t); break;
                case 'f': args[idx++].f = va_arg(ap, wl_fixed_t); break;
                case 's': args[idx++].s = va_arg(ap, const char *); break;
                case 'o': args[idx++].o = va_arg(ap, struct wl_object *); break;
                case 'n': args[idx++].o = va_arg(ap, struct wl_object *); break;
                case 'a': args[idx++].a = va_arg(ap, struct wl_array *); break;
                case 'h': args[idx++].h = va_arg(ap, int32_t); break;
                default: break;
              }
            }
          }

          typedef struct wl_proxy *(*pfn_marshal_array_flags_t)(
              struct wl_proxy *, uint32_t, const struct wl_interface *,
              uint32_t, uint32_t, union wl_argument *);
          typedef const char *(*pfn_get_class_t)(struct wl_proxy *);
          typedef const struct wl_interface *(*pfn_get_interface_t)(struct wl_proxy *);
          typedef struct wl_display *(*pfn_get_display_t)(struct wl_proxy *);
          typedef int (*pfn_display_flush_t)(struct wl_display *);

          int wl_display_flush(struct wl_display *display) {
            static pfn_display_flush_t real_flush = NULL;
            if (!real_flush) real_flush = (pfn_display_flush_t)dlsym(RTLD_NEXT, "wl_display_flush");
            if (tls_motion_display == display) {
              tls_motion_display = NULL;
            }
            return real_flush(display);
          }

          struct wl_proxy *wl_proxy_marshal_flags(
              struct wl_proxy *proxy, uint32_t opcode,
              const struct wl_interface *interface,
              uint32_t version, uint32_t flags, ...) {
            static pfn_marshal_array_flags_t real_marshal = NULL;
            static pfn_get_class_t real_get_class = NULL;
            static pfn_get_interface_t real_get_iface = NULL;
            static pfn_get_display_t real_get_display = NULL;
            if (!real_marshal) {
              real_marshal = (pfn_marshal_array_flags_t)dlsym(RTLD_NEXT, "wl_proxy_marshal_array_flags");
              real_get_class = (pfn_get_class_t)dlsym(RTLD_NEXT, "wl_proxy_get_class");
              real_get_iface = (pfn_get_interface_t)dlsym(RTLD_NEXT, "wl_proxy_get_interface");
              real_get_display = (pfn_get_display_t)dlsym(RTLD_NEXT, "wl_proxy_get_display");
            }

            union wl_argument args[20];
            memset(args, 0, sizeof(args));
            const struct wl_interface *proxy_iface = (proxy && real_get_iface) ? real_get_iface(proxy) : NULL;
            if (proxy_iface && (int)opcode < proxy_iface->method_count) {
              va_list ap;
              va_start(ap, flags);
              parse_wl_args(proxy_iface->methods[opcode].signature, args, ap);
              va_end(ap);
            }

            if (g_uinput_fd >= 0 && proxy && real_get_class) {
              const char *cls = real_get_class(proxy);
              const struct wl_display *disp = real_get_display ? real_get_display(proxy) : NULL;
              if (cls) {
                if (strcmp(cls, "zwlr_virtual_pointer_v1") == 0) {
                  if (opcode == 1u) { /* motion_absolute */
                    tls_motion_display = disp;
                    pthread_mutex_lock(&g_pinch_lock);
                    if (g_magnify_active) {
                      g_suppress_motion_frame = true;
                      pthread_mutex_unlock(&g_pinch_lock);
                      return proxy;
                    }
                    pthread_mutex_unlock(&g_pinch_lock);
                  } else if (opcode == 5u) { /* axis_source */
                    pthread_mutex_lock(&g_pinch_lock);
                    if (g_magnify_active || (disp && tls_motion_display == disp)) {
                      if (!g_magnify_active) {
                        g_magnify_active = tp_pinch_begin_locked();
                      }
                      if (g_magnify_active) {
                        g_in_magnify_axis = true;
                        pthread_mutex_unlock(&g_pinch_lock);
                        return proxy;
                      }
                    }
                    pthread_mutex_unlock(&g_pinch_lock);
                  } else if (opcode == 3u) { /* axis(time, axis, value) */
                    pthread_mutex_lock(&g_pinch_lock);
                    if (g_in_magnify_axis) {
                      if (args[1].u == 0u) { /* WL_POINTER_AXIS_VERTICAL_SCROLL */
                        const double dy = (double)args[2].f / 256.0;
                        tp_pinch_update_locked(-dy / 100.0);
                      }
                      pthread_mutex_unlock(&g_pinch_lock);
                      return proxy;
                    }
                    pthread_mutex_unlock(&g_pinch_lock);
                  } else if (opcode == 4u) { /* frame */
                    pthread_mutex_lock(&g_pinch_lock);
                    if (g_suppress_motion_frame) {
                      g_suppress_motion_frame = false;
                      pthread_mutex_unlock(&g_pinch_lock);
                      return proxy;
                    }
                    if (g_in_magnify_axis) {
                      g_in_magnify_axis = false;
                      pthread_mutex_unlock(&g_pinch_lock);
                      return proxy;
                    }
                    pthread_mutex_unlock(&g_pinch_lock);
                  }
                } else if (strcmp(cls, "zwp_virtual_keyboard_v1") == 0) {
                  if (opcode == 1u) { /* key(time, key, state) */
                    const uint32_t key = args[1].u;
                    const uint32_t state = args[2].u;
                    if (key == TR_EVDEV_LEFTCTRL) {
                      pthread_mutex_lock(&g_pinch_lock);
                      if (state == 1u && disp && tls_motion_display == disp) {
                        if (tp_pinch_begin_locked()) {
                          g_magnify_active = true;
                          g_suppress_modifiers = true;
                          pthread_mutex_unlock(&g_pinch_lock);
                          return proxy;
                        }
                      } else if (state == 0u && g_magnify_active) {
                        tp_pinch_end_locked();
                        g_magnify_active = false;
                        g_in_magnify_axis = false;
                        g_suppress_motion_frame = false;
                        g_suppress_modifiers = true;
                        pthread_mutex_unlock(&g_pinch_lock);
                        return proxy;
                      } else if (state == 1u && g_magnify_active) {
                        /* Real Ctrl key pressed while magnify was active. */
                        tp_pinch_end_locked();
                        g_magnify_active = false;
                        g_in_magnify_axis = false;
                        g_suppress_motion_frame = false;
                      }
                      pthread_mutex_unlock(&g_pinch_lock);
                    }
                  } else if (opcode == 2u) { /* modifiers(depressed, latched, locked, group) */
                    pthread_mutex_lock(&g_pinch_lock);
                    if (g_suppress_modifiers) {
                      g_suppress_modifiers = false;
                      pthread_mutex_unlock(&g_pinch_lock);
                      return proxy;
                    }
                    if (g_magnify_active) {
                      args[0].u &= ~4u; /* strip synthetic TR_XKB_MOD_CTRL */
                    }
                    pthread_mutex_unlock(&g_pinch_lock);
                  }
                }
              }
            }

            return real_marshal(proxy, opcode, interface, version, flags, args);
          }
        '';
        passAsFile = [ "shimSrc" ];
      }
      ''
        mkdir -p $out/lib
        $CC -shared -fPIC -O2 -Wall -Wextra -Werror -Wno-nonnull-compare -x c "$shimSrcPath" -o $out/lib/libtailremote-dpkg-shim.so -ldl -lm -lpthread
      '';

  # nix-collect-garbage 後に古い glibc / 共有ライブラリが消えても起動できるよう、
  # 現在の世代の dynamicLinker と runtimeLibPath へ atomic に張り替える（実行中 inode の ETXTBSY も回避）。
  tailremoteEnsurePatched = pkgs.writeShellApplication {
    name = "tailremote-ensure-patched";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.patchelf
    ];
    text = ''
      unset LD_PRELOAD
      bin="$1"
      [ -f "$bin" ] || exit 1
      expected_interp=${lib.escapeShellArg dynamicLinker}
      expected_rpath=${lib.escapeShellArg runtimeLibPath}
      cur_interp="$(patchelf --print-interpreter "$bin" 2>/dev/null || true)"
      cur_rpath="$(patchelf --print-rpath "$bin" 2>/dev/null || true)"
      if [ "$cur_interp" != "$expected_interp" ] || [ "$cur_rpath" != "$expected_rpath" ]; then
        tmp="$bin.patchelf.$$"
        cp -f "$bin" "$tmp"
        chmod 0755 "$tmp"
        patchelf --set-interpreter "$expected_interp" --set-rpath "$expected_rpath" "$tmp"
        mv -f "$tmp" "$bin"
      fi
    '';
  };

  # 公式マニフェスト（https://updates.tailremote.com/latest.json）から linux-deb-amd64 を取得し、
  # SHA-256 検証・展開・patchelf を行った上で ~/.local/share/tailremote/current を切り替える。
  tailremoteSelfUpdate = pkgs.writeShellApplication {
    name = "tailremote-self-update";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.dpkg
      pkgs.gnugrep
      pkgs.gawk
      pkgs.jq
      pkgs.patchelf
      pkgs.systemd
      pkgs.util-linux
    ];
    text = ''
      unset LD_PRELOAD
      ensure_only=0
      check_only=0
      do_restart=0
      force=0
      for arg in "$@"; do
        case "$arg" in
          --ensure) ensure_only=1 ;;
          --check|-c) check_only=1 ;;
          --restart) do_restart=1 ;;
          --force) force=1 ;;
          *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
        esac
      done

      data_home="''${XDG_DATA_HOME:-$HOME/.local/share}"
      state_dir="$data_home/tailremote"
      mkdir -p "$state_dir/versions"
      cur_bin="$state_dir/current/usr/bin/tailremote"

      if [ "$ensure_only" -eq 1 ] && [ -x "$cur_bin" ]; then
        exit 0
      fi

      exec 9>"$state_dir/update.lock"
      if [ "$ensure_only" -eq 1 ] || [ "$check_only" -eq 1 ]; then
        flock 9
      else
        flock -n 9 || exit 0
      fi

      if [ "$ensure_only" -eq 1 ] && [ -x "$cur_bin" ]; then
        exit 0
      fi

      cur_ver=""
      if [ -x "$cur_bin" ]; then
        ${lib.getExe tailremoteEnsurePatched} "$cur_bin" || true
        cur_ver="$("$cur_bin" --version 2>/dev/null | awk 'NR==1 {print $2}')"
      fi

      manifest_url="''${TAILREMOTE_UPDATE_URL:-https://updates.tailremote.com/latest.json}"
      manifest="$(curl -fsSL --max-time 15 --connect-timeout 5 -H 'Cache-Control: no-cache' "$manifest_url")"
      latest_ver="$(jq -r '.platforms["linux-deb-amd64"].version // .version // empty' <<<"$manifest")"
      pkg_url="$(jq -r '.platforms["linux-deb-amd64"].urls[0] // .platforms["linux-deb-amd64"].url // empty' <<<"$manifest")"
      sha256="$(jq -r '.platforms["linux-deb-amd64"].sha256 // empty' <<<"$manifest" | tr 'A-F' 'a-f')"

      if ! grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$' <<<"$latest_ver"; then
        echo "Invalid latest version in manifest: $latest_ver" >&2
        exit 1
      fi
      if [ -z "$pkg_url" ]; then
        pkg_url="https://github.com/LewisOrton/tailremote/releases/download/v$latest_ver/tailremote_''${latest_ver}_amd64.deb"
      fi
      if ! grep -Eq '^https://(github\.com/LewisOrton/tailremote/releases/download/|dl\.tailremote\.com/|updates\.tailremote\.com/)' <<<"$pkg_url"; then
        echo "Untrusted package URL: $pkg_url" >&2
        exit 1
      fi
      if ! grep -Eq '^[0-9a-f]{64}$' <<<"$sha256"; then
        echo "Missing or invalid SHA-256 in manifest" >&2
        exit 1
      fi

      if [ "$check_only" -eq 1 ]; then
        echo "Current:  ''${cur_ver:-none}"
        echo "Latest:   $latest_ver"
        echo "Package:  $pkg_url"
        exit 0
      fi

      if [ "$force" -eq 0 ] && [ -n "$cur_ver" ] && [ "$cur_ver" = "$latest_ver" ]; then
        echo "Up to date ($cur_ver)."
        exit 0
      fi

      echo "Updating TailRemote ''${cur_ver:-none} -> $latest_ver..."
      tmp="$(mktemp -d)"
      trap 'rm -rf "$tmp"' EXIT

      deb="$tmp/tailremote.deb"
      curl -fsSL --max-time 120 --connect-timeout 10 -o "$deb" "$pkg_url"
      printf '%s  %s\n' "$sha256" "$deb" | sha256sum -c - >/dev/null

      stage="$tmp/stage"
      mkdir -p "$stage"
      dpkg-deb -x "$deb" "$stage"
      ${lib.getExe tailremoteEnsurePatched} "$stage/usr/bin/tailremote"
      "$stage/usr/bin/tailremote" --version >/dev/null

      target="$state_dir/versions/$latest_ver"
      rm -rf "$target"
      mv "$stage" "$target"
      ln -sfn "versions/$latest_ver" "$state_dir/current.tmp"
      mv -Tf "$state_dir/current.tmp" "$state_dir/current"

      mkdir -p "$data_home/applications" "$data_home/icons/hicolor/scalable/apps"
      if [ -f "$state_dir/current/usr/share/applications/tailremote.desktop" ]; then
        sed 's|/usr/bin/tailremote|tailremote|g' \
          "$state_dir/current/usr/share/applications/tailremote.desktop" \
          >"$data_home/applications/tailremote.desktop.tmp"
        mv -f "$data_home/applications/tailremote.desktop.tmp" "$data_home/applications/tailremote.desktop"
      fi
      if [ -f "$state_dir/current/usr/share/tailremote/web/icon.svg" ]; then
        ln -sfn "$state_dir/current/usr/share/tailremote/web/icon.svg" \
          "$data_home/icons/hicolor/scalable/apps/tailremote.svg"
      fi

      for old in "$state_dir/versions"/*; do
        [ -d "$old" ] || continue
        base="$(basename "$old")"
        if [ "$base" != "$latest_ver" ] && [ "$base" != "$cur_ver" ]; then
          rm -rf "$old"
        fi
      done

      if [ "$do_restart" -eq 1 ]; then
        if systemctl --user is-active --quiet tailremote-host.service || \
           systemctl --user is-enabled --quiet tailremote-host.service; then
          systemctl --user restart tailremote-host.service
        fi
      fi
      echo "Updated TailRemote to $latest_ver."
    '';
  };

  # TailRemote の tr_update_launch_terminal が最優先で探すエントリ名。
  # tailremote プロセス専用の PATH にのみ入れ、ターミナル画面を開かず別 systemd unit で裏更新する。
  tailremoteUpdateHook = pkgs.writeShellApplication {
    name = "omarchy-launch-floating-terminal-with-presentation";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = ''
      unset LD_PRELOAD
      exec systemd-run --user --no-block --collect \
        --unit="tailremote-self-update-$(date +%s%N)" \
        ${lib.getExe tailremoteSelfUpdate} --restart
    '';
  };

  tailremoteCli = pkgs.writeShellApplication {
    name = "tailremote";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      if [ "''${1:-}" = "update" ]; then
        shift
        for arg in "$@"; do
          case "$arg" in
            --check|-c) exec ${lib.getExe tailremoteSelfUpdate} --check ;;
          esac
        done
        exec ${lib.getExe tailremoteSelfUpdate} --restart "$@"
      fi

      data_home="''${XDG_DATA_HOME:-$HOME/.local/share}"
      bin="$data_home/tailremote/current/usr/bin/tailremote"
      if [ ! -x "$bin" ]; then
        ${lib.getExe tailremoteSelfUpdate} --ensure
      fi
      ${lib.getExe tailremoteEnsurePatched} "$bin"
      export LD_PRELOAD="${dpkgShim}/lib/libtailremote-dpkg-shim.so"
      export PATH="${tailremoteUpdateHook}/bin:${runtimeBinPath}:$PATH"
      exec "$bin" "$@"
    '';
  };

  tailremoteStart = pkgs.writeShellApplication {
    name = "tailremote-host-start";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      # ブート直後は tailscaled より先に起動しうるため、最大 30 秒まで準備を待つ。
      for _ in $(seq 1 15); do
        if timeout 2 /usr/local/bin/tailscale status >/dev/null 2>&1; then
          break
        fi
        sleep 2
      done

      # WAYLAND_DISPLAY が未設定または無効な場合、$XDG_RUNTIME_DIR から最新のソケットを補完する。
      runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
      if [ -z "''${WAYLAND_DISPLAY:-}" ] || [ ! -S "$runtime_dir/$WAYLAND_DISPLAY" ]; then
        latest_socket=""
        latest_mtime=0
        for sock in "$runtime_dir"/wayland-[0-9]*; do
          [ -S "$sock" ] || continue
          name="$(basename "$sock")"
          suffix="''${name#wayland-}"
          case "$suffix" in
            *[!0-9]*|"") continue ;;
          esac
          mtime="$(stat -c %Y "$sock" 2>/dev/null || echo 0)"
          if [ "$mtime" -ge "$latest_mtime" ]; then
            latest_mtime="$mtime"
            latest_socket="$name"
          fi
        done
        if [ -n "$latest_socket" ]; then
          export WAYLAND_DISPLAY="$latest_socket"
        fi
      fi

      data_home="''${XDG_DATA_HOME:-$HOME/.local/share}"
      cur="$data_home/tailremote/current"
      bin="$cur/usr/bin/tailremote"
      if [ ! -x "$bin" ]; then
        ${lib.getExe tailremoteSelfUpdate} --ensure
      fi
      ${lib.getExe tailremoteEnsurePatched} "$bin"
      export TAILREMOTE_UINPUT_PINCH=1
      export LD_PRELOAD="${dpkgShim}/lib/libtailremote-dpkg-shim.so"
      export PATH="${tailremoteUpdateHook}/bin:${runtimeBinPath}:$PATH"
      exec "$bin" up --web-dir "$cur/usr/share/tailremote/web"
    '';
  };

  tailremoteWaylandRefresh = pkgs.writeShellApplication {
    name = "tailremote-host-wayland-refresh";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = ''
      # コンポジタの環境変数 publish 完了を待ってから最新のセッションへ切り替える。
      sleep 1
      runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
      for sock in "$runtime_dir"/wayland-[0-9]*; do
        [ -S "$sock" ] || continue
        name="$(basename "$sock")"
        suffix="''${name#wayland-}"
        case "$suffix" in
          *[!0-9]*|"") continue ;;
        esac
        exec systemctl --user restart tailremote-host.service
      done
    '';
  };

  tailremoteSingleDisplayScript = pkgs.writeText "tailremote-single-display.py" ''
    import glob
    import json
    import os
    import signal
    import socket
    import subprocess
    import sys
    import time
    import urllib.request

    HOST_PORT = int(os.environ.get("TAILREMOTE_HOST_PORT", "7442"))
    PRIMARY_OUTPUT = ${builtins.toJSON cfg.singleDisplayOnConnect.primaryOutput}
    PRIMARY_MODEL = ${builtins.toJSON cfg.singleDisplayOnConnect.primaryModel}
    RESTORE_DELAY_SEC = float(${toString cfg.singleDisplayOnConnect.restoreDelaySec})

    cached_key = ""
    cached_key_mtime = -1

    def read_local_key():
        global cached_key, cached_key_mtime
        cfg_home = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
        path = os.path.join(cfg_home, "tailremote", "local.key")
        try:
            st = os.stat(path)
            if st.st_mtime_ns != cached_key_mtime:
                with open(path, "r", encoding="utf-8") as f:
                    cached_key = f.read().strip()
                cached_key_mtime = st.st_mtime_ns
            return cached_key
        except OSError:
            return ""

    def fetch_connections():
        key = read_local_key()
        headers = {"X-TailRemote-Local": key} if key else {}
        req = urllib.request.Request(
            f"http://127.0.0.1:{HOST_PORT}/api/status",
            headers=headers,
        )
        try:
            with urllib.request.urlopen(req, timeout=2.0) as resp:
                raw = resp.read().decode("utf-8", "replace")
            data = json.loads(raw)
            conns = data.get("connections")
            if isinstance(conns, int):
                return conns
            sessions = data.get("sessions")
            if isinstance(sessions, list):
                return len(sessions)
            return None
        except Exception:
            return None

    def runtime_dir():
        return os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"

    def find_shojiwm_sockets():
        rdir = runtime_dir()
        candidates = []
        for path in glob.glob(os.path.join(rdir, "shojiwm-wayland-*.sock")):
            wl_name = os.path.basename(path)[len("shojiwm-"):-len(".sock")]
            if not os.path.exists(os.path.join(rdir, wl_name)):
                continue
            try:
                st = os.stat(path)
                candidates.append((st.st_mtime_ns, st.st_ino, path))
            except OSError:
                continue
        candidates.sort(reverse=True)
        return candidates

    def find_niri_sockets():
        rdir = runtime_dir()
        candidates = []
        for path in glob.glob(os.path.join(rdir, "niri.wayland-*.sock")):
            try:
                st = os.stat(path)
                candidates.append((st.st_mtime_ns, st.st_ino, path))
            except OSError:
                continue
        candidates.sort(reverse=True)
        return candidates

    def active_compositor_token():
        shoji = find_shojiwm_sockets()
        if shoji:
            return f"shojiwm:{shoji[0][1]}"
        niri = find_niri_sockets()
        if niri:
            return f"niri:{niri[0][1]}"
        return None

    def apply_shojiwm(enabled):
        for _, ino, sock_path in find_shojiwm_sockets():
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(2.0)
            try:
                s.connect(sock_path)
                payload = json.dumps({
                    "id": 1,
                    "method": "displays.setRemoteSingle",
                    "params": {"enabled": bool(enabled)},
                }) + "\n"
                s.sendall(payload.encode("utf-8"))
                buf = b""
                deadline = time.monotonic() + 2.0
                while time.monotonic() < deadline:
                    chunk = s.recv(65536)
                    if not chunk:
                        break
                    buf += chunk
                    while b"\n" in buf:
                        line, buf = buf.split(b"\n", 1)
                        if not line.strip():
                            continue
                        msg = json.loads(line.decode("utf-8", "replace"))
                        if msg.get("id") == 1:
                            if "error" in msg:
                                raise RuntimeError(str(msg["error"]))
                            return f"shojiwm:{ino}"
            except Exception as e:
                print(f"shojiwm IPC failed on {sock_path}: {e}", file=sys.stderr)
            finally:
                try:
                    s.close()
                except OSError:
                    pass
        return None

    def apply_niri(enabled):
        for _, ino, sock_path in find_niri_sockets():
            env = {**os.environ, "NIRI_SOCKET": sock_path}
            try:
                proc = subprocess.run(
                    ["niri", "msg", "--json", "outputs"],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=2.0,
                )
                if proc.returncode != 0:
                    continue
                outputs = json.loads(proc.stdout)
                if not isinstance(outputs, dict) or not outputs:
                    continue
                primaries = [
                    name for name, info in outputs.items()
                    if name == PRIMARY_OUTPUT or (isinstance(info, dict) and info.get("model") == PRIMARY_MODEL)
                ]
                secondaries = [name for name in outputs if name not in primaries]
                if enabled and not primaries:
                    return f"niri:{ino}"
                for sec in secondaries:
                    info = outputs.get(sec) or {}
                    is_on = info.get("current_mode") is not None
                    if enabled and is_on:
                        subprocess.run(
                            ["niri", "msg", "output", sec, "off"],
                            env=env,
                            capture_output=True,
                            timeout=2.0,
                        )
                    elif (not enabled) and (not is_on):
                        subprocess.run(
                            ["niri", "msg", "output", sec, "on"],
                            env=env,
                            capture_output=True,
                            timeout=2.0,
                        )
                return f"niri:{ino}"
            except Exception as e:
                print(f"niri output toggle failed on {sock_path}: {e}", file=sys.stderr)
        return None

    def apply_single_display(enabled):
        tok = apply_shojiwm(enabled)
        if tok:
            print(f"single-display={enabled} applied via {tok}")
            return tok
        tok = apply_niri(enabled)
        if tok:
            print(f"single-display={enabled} applied via {tok}")
            return tok
        return None

    def main():
        running = True

        def handle_stop(_signum, _frame):
            nonlocal running
            running = False

        signal.signal(signal.SIGTERM, handle_stop)
        signal.signal(signal.SIGINT, handle_stop)

        applied_single = False
        applied_token = None
        zero_since = None
        startup_healed = False

        try:
            while running:
                conns = fetch_connections()
                if conns is not None and not startup_healed:
                    startup_healed = True
                    if conns == 0:
                        apply_single_display(False)
                if conns is not None and conns > 0:
                    zero_since = None
                    cur_tok = active_compositor_token()
                    if (not applied_single) or (cur_tok and cur_tok != applied_token):
                        tok = apply_single_display(True)
                        if tok:
                            applied_single = True
                            applied_token = tok
                    time.sleep(1.0)
                else:
                    if applied_single:
                        now = time.monotonic()
                        if zero_since is None:
                            zero_since = now
                        elif now - zero_since >= RESTORE_DELAY_SEC:
                            if apply_single_display(False) is not None:
                                applied_single = False
                                applied_token = None
                                zero_since = None
                        time.sleep(0.5)
                    else:
                        time.sleep(0.4)
        finally:
            if applied_single:
                apply_single_display(False)

    if __name__ == "__main__":
        main()
  '';

  tailremoteSingleDisplay = pkgs.writeShellApplication {
    name = "tailremote-single-display";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.python3
    ] ++ lib.optional config.programs.niri.enable config.programs.niri.package;
    text = ''
      exec python3 -u ${tailremoteSingleDisplayScript}
    '';
  };
in
{
  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ tailremoteCli ];

    # Web UI は tailscale serve (tcp:7443)、WebRTC メディアは tailscale0 上のエフェメラル UDP を使う。
    networking.firewall.trustedInterfaces = [ "tailscale0" ];

    # tailremote は /usr/local/bin/tailscale 等の realpath と全親ディレクトリが root 所有かつ
    # グループ書込不可 (mode & 0022 == 0) か検証する。1775 (root:nixbld) の /nix/store への
    # symlink は弾かれるため、実体ファイルのラッパを配置する。
    system.activationScripts.tailremoteTailscaleWrapper.text = ''
      install -d -m 0755 -o root -g root /usr/local /usr/local/bin
      cat > /usr/local/bin/tailscale.tmp <<'EOF'
      #!/bin/sh
      exec /run/current-system/sw/bin/tailscale "$@"
      EOF
      chown root:root /usr/local/bin/tailscale.tmp
      chmod 0755 /usr/local/bin/tailscale.tmp
      mv -f /usr/local/bin/tailscale.tmp /usr/local/bin/tailscale
    '';

    # graphical-session.target を上げないコンポジタ（ShojiWM 等）やセッション切替でも
    # 止まらないよう default.target で常駐させ、リトライ上限を外して継続復帰させる。
    systemd.user.services.tailremote-host = {
      description = "TailRemote Host";
      documentation = [ "https://github.com/LewisOrton/tailremote" ];
      wantedBy = [ "default.target" ];
      after = [
        "pipewire.service"
        "wireplumber.service"
      ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        Type = "simple";
        ExecStart = lib.getExe tailremoteStart;
        Restart = "always";
        RestartSec = 5;
        TimeoutStopSec = 5;
        NoNewPrivileges = true;
      };
    };

    # コンポジタの起動・切替で Wayland ソケットが作成されたときに tailremote-host を再起動し、
    # 最新の WAYLAND_DISPLAY 環境変数を引き継ぐ。
    systemd.user.paths.tailremote-host-wayland = {
      description = "Watch Wayland sockets for TailRemote Host";
      wantedBy = [ "default.target" ];
      pathConfig = {
        PathChanged = [
          "%t/wayland-0"
          "%t/wayland-1"
          "%t/wayland-2"
        ];
        Unit = "tailremote-host-wayland-refresh.service";
      };
    };

    systemd.user.services.tailremote-host-wayland-refresh = {
      description = "Restart TailRemote Host when a Wayland session appears";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe tailremoteWaylandRefresh;
        NoNewPrivileges = true;
      };
    };

    systemd.user.services.tailremote-single-display = lib.mkIf cfg.singleDisplayOnConnect.enable {
      description = "Collapse secondary displays while TailRemote viewers are connected";
      wantedBy = [ "default.target" ];
      after = [ "tailremote-host.service" ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        Type = "simple";
        ExecStart = lib.getExe tailremoteSingleDisplay;
        Restart = "always";
        RestartSec = 2;
        TimeoutStopSec = 5;
        NoNewPrivileges = true;
      };
    };
  };
}
