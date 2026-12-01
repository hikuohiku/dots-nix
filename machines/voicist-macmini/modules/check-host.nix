{ pkgs, ... }:
let
  # herdr の server を子として起動して待つだけのプログラム。
  #
  # アクセシビリティと画面収録の許可は、起動元のプログラムのパスと署名に結び付く。herdr は ad-hoc 署名で、
  # brew が更新するたびにパスも署名も変わるので、herdr 自体に許可を与えると更新のたびに外れる。
  # 中身の変わらないこのプログラムを起動元にして、許可をこちらへ与える。exec すると起動元が herdr に
  # 置き換わるので、子として起動する。
  source = pkgs.writeText "voicist-check-host.c" ''
    #include <signal.h>
    #include <spawn.h>
    #include <sys/wait.h>
    #include <unistd.h>

    extern char **environ;
    static pid_t child;

    static void forward(int sig) { if (child > 0) kill(child, sig); }

    int main(void) {
      char *argv[] = {"/opt/homebrew/bin/herdr", "--session", "voicist-check", "server", NULL};
      if (posix_spawn(&child, argv[0], NULL, NULL, argv, environ) != 0) return 1;
      signal(SIGTERM, forward);
      signal(SIGINT, forward);
      int status;
      while (waitpid(child, &status, 0) < 0) {}
      return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
    }
  '';
  host = "/usr/local/libexec/voicist-check-host";
in
{
  # 作り直すと署名が変わって許可が外れるので、無いときだけ作る。nix store に置かないのも同じ理由。
  system.activationScripts.postActivation.text = ''
    if [ ! -x ${host} ]; then
      mkdir -p "$(dirname ${host})"
      /usr/bin/cc -O2 -o ${host} -x c ${source}
    fi
  '';

  # ログインした全ユーザーの画面のセッションで、確認用の herdr の server を動かす。
  launchd.agents.herdr-voicist-check.serviceConfig = {
    ProgramArguments = [ host ];
    EnvironmentVariables.PATH = "/opt/homebrew/bin:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    RunAtLoad = true;
    KeepAlive = true;
    LimitLoadToSessionType = "Aqua";
  };
}
