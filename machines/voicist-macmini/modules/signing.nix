{ pkgs, ... }:
let
  name = "Voicist Mini Development";
  dir = "/usr/local/share/voicist-signing";
  # 守るものの無いパスワード。p12 とキーチェーンの形式が空のパスワードを嫌うので付けている。
  password = "voicist";

  # 自分のキーチェーンに署名用の証明書を入れ、解錠する。build の前に毎回呼んでよい。
  setup = pkgs.writeShellScriptBin "voicist-signing-setup" ''
    set -euo pipefail
    kc="$HOME/Library/Keychains/voicist-signing.keychain-db"
    if [ ! -f "$kc" ]; then
      /usr/bin/security create-keychain -p ${password} "$kc"
      # 時間経過とスリープで施錠しない。
      /usr/bin/security set-keychain-settings "$kc"
      /usr/bin/security unlock-keychain -p ${password} "$kc"
      /usr/bin/security import ${dir}/cert.p12 -k "$kc" -P ${password} -T /usr/bin/codesign
      /usr/bin/security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k ${password} "$kc" >/dev/null
      # shellcheck disable=SC2046
      /usr/bin/security list-keychains -d user -s "$kc" $(/usr/bin/security list-keychains -d user | /usr/bin/tr -d '"')
    fi
    /usr/bin/security unlock-keychain -p ${password} "$kc"
  '';
in
{
  # Debug の署名に使う、この機械だけの自己署名の証明書。
  #
  # アクセシビリティなどの許可は bundle ID と証明書に結び付くので、全ユーザーが同じ証明書で署名すれば、
  # 許可は build とユーザーをまたいで残る。作り直すと許可が外れるので、無いときだけ作る。
  # 全ユーザーが読める場所に秘密鍵ごと置く。この証明書を信頼するのはこの機械の許可だけで、外では通用しない。
  system.activationScripts.postActivation.text = ''
    if [ ! -f ${dir}/cert.p12 ]; then
      mkdir -p ${dir}
      cat > ${dir}/openssl.cnf <<'CNF'
    [req]
    distinguished_name = dn
    x509_extensions = ext
    prompt = no
    [dn]
    CN = ${name}
    [ext]
    basicConstraints = critical,CA:false
    keyUsage = critical,digitalSignature
    extendedKeyUsage = critical,codeSigning
    CNF
      /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config ${dir}/openssl.cnf \
        -keyout ${dir}/key.pem -out ${dir}/cert.pem
      /usr/bin/openssl pkcs12 -export -inkey ${dir}/key.pem -in ${dir}/cert.pem -name "${name}" \
        -out ${dir}/cert.p12 -passout pass:${password}
      rm ${dir}/key.pem
      chmod 644 ${dir}/cert.p12 ${dir}/cert.pem
    fi
  '';

  environment.systemPackages = [ setup ];

  # キーチェーンの解錠は SSH の接続ごとに分かれているため、接続のたびに署名用のキーチェーンを解錠する。施錠されたまま署名すると、パスワードの入力画面が出て build が止まる。
  programs.zsh.shellInit = ''
    if [ -n "''${SSH_CONNECTION-}" ] && [ -f "$HOME/Library/Keychains/voicist-signing.keychain-db" ]; then
      /usr/bin/security unlock-keychain -p ${password} "$HOME/Library/Keychains/voicist-signing.keychain-db" 2>/dev/null
    fi
  '';

  # 署名用のキーチェーンは再起動で施錠されるので、ログインのたびに解錠する。
  launchd.agents.voicist-signing-setup.serviceConfig = {
    ProgramArguments = [ "${setup}/bin/voicist-signing-setup" ];
    RunAtLoad = true;
    LimitLoadToSessionType = "Aqua";
  };
}
