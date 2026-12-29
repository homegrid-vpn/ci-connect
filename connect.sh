#!/usr/bin/env bash
{ set +x; } 2>/dev/null
# Connect this job to the LAN devices allowed by a HomeGrid VPN access profile.
#
# Rules this script keeps:
#   - The WireGuard private key is created here and is never written to a file, an argument or the log.
#   - The GitHub OIDC token is used once and is never written to a file, an argument or an output.
#   - Only the /32 addresses of the allowed devices are routed. The default route and DNS are not touched.
#   - Everything that can fail locally is checked before the API call, because a workflow run
#     attempt can open only one session.
# Options can be inherited through SHELLOPTS. +a: it would put the secrets below into the environment of every program
# started here. +k: it breaks "local rc=$?" in on_exit and skips the cleanup.
set -eu +ak -o pipefail
# A variable that the job already has in its environment stays exported when a script gives it a new value.
export -n private_key token body answer
umask 077

API="https://api.homegrid-vpn.com"
AUDIENCE="homegrid-vpn-ci"
IFACE="hgci"
HANDSHAKE_WAIT_SEC=120

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STATE="${RUNNER_TEMP:?RUNNER_TEMP is not set}/homegrid-ci"
STARTED=0

log() { printf '%s\n' "$*"; }
# Some values are masked before the answer is checked. A line break or "::" could make a command for the runner, so such
# a value is not printed at all. The check of the answer refuses it later.
mask() { if [ -n "$1" ] && [[ "$1" != *[$'\r\n']* && "$1" != *::* ]]; then printf '::add-mask::%s\n' "$1"; fi; }
fail() { # $1: English, $2: Japanese
  printf '::error title=HomeGrid VPN::%s\n' "$1"
  printf '%s\n' "$2"
  exit 1
}
on_exit() {
  local rc=$?
  trap - EXIT
  # Never leave a half-open connection behind, even when the workflow has no disconnect step.
  if [ "$rc" -ne 0 ] && [ "$STARTED" = 1 ]; then
    # While the session is being opened, wait 4 seconds for the answer at most. The end of the job waits for the rest.
    bash "$HERE/disconnect/disconnect.sh" 4 || true
  fi
  exit "$rc"
}
trap on_exit EXIT
# When a job is cancelled, the runner sends SIGINT, then SIGTERM, and kills the step about 10 seconds later.
trap 'exit 143' INT TERM HUP

# ---- 1. Local checks (no API call yet) ----
PROFILE_ID=${HG_PROFILE_ID:-}
# The value in the examples (YOUR_PROFILE_ID_...) also has the form of an ID.
[[ "$PROFILE_ID" =~ ^[A-Za-z0-9_-]{22,64}$ && "$PROFILE_ID" != YOUR_PROFILE_ID* ]] || fail \
  "'profile-id' is missing or malformed. Copy the access profile ID from CI/CD Access in the HomeGrid VPN dashboard." \
  "profile-id が無いか、形が違います。HomeGrid VPN のダッシュボードの「CI/CD アクセス」から、アクセスプロファイル ID をコピーしてください。"

if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
  fail \
    "This job cannot get a GitHub OIDC token. Add 'permissions: { id-token: write, contents: read }' to this job. Pull requests from forks cannot get one." \
    "このジョブは GitHub の OIDC のトークンを取れません。このジョブに permissions: { id-token: write, contents: read } を付けてください。fork からの pull request では取れません。"
fi

if [ -e "$STATE" ] || ip link show "$IFACE" >/dev/null 2>&1; then
  fail \
    "This job is already connected to HomeGrid VPN. Use the connect action once per job." \
    "このジョブはすでに HomeGrid VPN に接続しています。接続の action は 1 つのジョブで 1 回だけ使ってください。"
fi

sudo -n true 2>/dev/null || fail \
  "This action needs passwordless sudo. Use a GitHub-hosted Ubuntu runner without 'container:'." \
  "この action にはパスワード無しの sudo が要ります。GitHub が用意する Ubuntu のランナーを、container: 無しで使ってください。"

if ! command -v wg >/dev/null 2>&1; then
  # The upstream version is pinned per Ubuntu release. The package comes from Ubuntu's signed archive.
  # shellcheck disable=SC1091
  case "$(. /etc/os-release && echo "${ID}-${VERSION_ID}")" in
    ubuntu-22.04 | ubuntu-24.04) wg_version='1.0.20210914-*' ;;
    ubuntu-26.04) wg_version='1.0.20250521-*' ;;
    *) fail \
      "WireGuard tools are not installed and this OS is not supported. Set 'runs-on: ubuntu-24.04'." \
      "wireguard-tools が無く、この OS には対応していません。runs-on を ubuntu-24.04 にしてください。" ;;
  esac
  log "Installing wireguard-tools ${wg_version} ..."
  install_wg() {
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      "wireguard-tools=${wg_version}" >/dev/null 2>&1
  }
  install_wg || { sudo apt-get update -qq >/dev/null 2>&1 && install_wg; } || fail \
    "Could not install wireguard-tools. This is usually a temporary package server problem. Re-run the job." \
    "wireguard-tools を入れられませんでした。多くは配布元の一時の不調です。ジョブを流し直してください。"
fi

STARTED=1
mkdir "$STATE"
sudo ip link add "$IFACE" type wireguard 2>/dev/null || fail \
  "This runner cannot create a WireGuard interface. Use a GitHub-hosted Ubuntu runner without 'container:'." \
  "このランナーでは WireGuard のインターフェースを作れません。GitHub が用意する Ubuntu のランナーを、container: 無しで使ってください。"

# ---- 2. GitHub OIDC token ----
# -q must come first: do not read ~/.curlrc. Its options could print the request, or send it elsewhere.
https() { curl -q -sS --proto '=https' --connect-timeout 10 --max-time 30 --max-filesize 65536 "$@"; }

token=$(printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
  | https --fail -H @- "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=${AUDIENCE}" \
  | jq -er '.value | strings | select(. != "")') || fail \
  "GitHub did not return an OIDC token. Re-run the job. If it keeps failing, check https://www.githubstatus.com/." \
  "GitHub から OIDC のトークンを受け取れませんでした。ジョブを流し直してください。続くときは https://www.githubstatus.com/ を見てください。"
mask "$token"

# ---- 3. Open a session ----
private_key=$(wg genkey)
public_key=$(printf '%s\n' "$private_key" | wg pubkey)

# Stopping before the answer is saved would leave a session that nothing on this runner can end. So the request
# runs detached from this step, ignores the signals, and saves the answer even after the step was stopped.
# "opening" tells disconnect.sh that an answer will come. "answer" appears when everything is saved.
open_session() {
  local answer
  trap '' INT TERM HUP
  # Values reach jq through the environment and curl through stdin, not through arguments.
  answer=$(T="$token" R="$PROFILE_ID" K="$public_key" \
    jq -n '{oidc_token: env.T, rule_id: env.R, public_key: env.K}' \
    | https -w '\n%{http_code}' -X POST -H 'content-type: application/json' --data-binary @- "$API/ci/session") || answer=$'\n000'
  jq -e '{device_id, session_token} | select(.device_id and .session_token)' <<<"${answer%$'\n'*}" \
    > "$STATE/session.json" 2>/dev/null || true
  printf '%s' "$answer" > "$STATE/answer.part"
  mv "$STATE/answer.part" "$STATE/answer"
}
: > "$STATE/opening"
(open_session </dev/null >/dev/null 2>"$STATE/error" &)
unset token
deadline=$((SECONDS + 35)) # curl gives up after 30 seconds
until [ -e "$STATE/answer" ] || [ "$SECONDS" -ge "$deadline" ]; do sleep 0.2; done
answer=$(cat "$STATE/answer" 2>/dev/null) || answer=$'\n000'
cat "$STATE/error" >&2
rm -f "$STATE/opening" "$STATE/answer" "$STATE/error"
code=${answer##*$'\n'}
body=${answer%$'\n'*}
# No answer came, or the server failed on the way (502, 503, 504). The request may still have opened a session, which
# nothing on this runner can end.
unsure_en='' unsure_ja=''
if [[ "$code" =~ ^(000|50[234])$ ]]; then
  unsure_en=' We could not confirm whether a connection was opened. If it was, it ends by itself at the maximum connection time. You can check and disconnect it under "Active sessions" in the dashboard.'
  unsure_ja='接続が開いたかどうかは、確かめられていません。開いていても、最大接続時間で自動的に切れます。ダッシュボードの「アクティブセッション」で確かめて、切断できます。'
fi

# Something in front of the API can also answer 403. Only this body means that HomeGrid VPN refused the connection.
refused=$code
if [ "$code" = 403 ] && ! jq -e '.issued == false' <<<"$body" >/dev/null 2>&1; then refused=other; fi

case "$refused" in
  200) ;;
  403) fail \
    "HomeGrid VPN did not allow this connection. Check in the dashboard: (1) CI/CD Access is enabled, and this access profile is allowed and not paused, (2) the repository, branch or tag, trigger event, environment and workflow file match the access profile, (3) the maximum concurrent connections and the maximum connections per day. A new access profile cannot connect until you allow it in the dashboard. After some changes to the access profile, or to the Grid or Site Link it goes through, you need to allow it again. The connection history in the dashboard may show the reason. One workflow run can connect only once, so a second job in the same run is rejected." \
    "HomeGrid VPN がこの接続を許可しませんでした。ダッシュボードで次を確かめてください：(1) CI/CD アクセスが有効で、このアクセスプロファイルの許可が済んでいて、一時停止中でない、(2) リポジトリ・ブランチかタグ・トリガーイベント・環境（environment）・ワークフローファイルがアクセスプロファイルと合っている、(3) 最大同時接続数と 1 日あたりの最大接続数。新しいアクセスプロファイルは、ダッシュボードで許可するまで接続できません。アクセスプロファイルや、通る Grid・Site Link を変えた後は、もう一度の許可が要ることがあります。理由がダッシュボードの接続履歴に出ることがあります。1 回のワークフローの実行で接続できるのは 1 回だけなので、同じ実行の 2 つ目のジョブは断られます。" ;;
  429) fail \
    "HomeGrid VPN is receiving too many requests. Wait a minute and re-run the job." \
    "HomeGrid VPN への要求が多すぎます。1 分ほど待って、ジョブを流し直してください。" ;;
  50[234]) fail \
    "HomeGrid VPN could not process this request because of a temporary problem on our side (HTTP ${code}). Wait a few minutes and re-run the job.${unsure_en}" \
    "HomeGrid VPN の側の一時的な不調で、この要求を処理できませんでした（HTTP ${code}）。数分待ってから、ジョブを流し直してください。${unsure_ja}" ;;
  *) fail \
    "Could not reach the HomeGrid VPN API (HTTP ${code}). Wait a few minutes and re-run the job.${unsure_en}" \
    "HomeGrid VPN の API につながりませんでした（HTTP ${code}）。数分待って、ジョブを流し直してください。${unsure_ja}" ;;
esac

mask "$(jq -r '.session_token? // empty' <<<"$body" 2>/dev/null || true)"
mask "$(jq -r '.device_id? // empty' <<<"$body" 2>/dev/null || true)"

# The answer is used as root below. Accept only the exact expected shape.
jq -e '
  def ipv4: type == "string" and test("\\A((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])(\\.(?!\\z)|\\z)){4}\\z");
  def str($re): type == "string" and test($re);
  def int($lo; $hi): type == "number" and . == floor and . >= $lo and . <= $hi;
  .issued == true
  and (.device_id | str("\\A[A-Za-z0-9-]{1,64}\\z"))
  and (.session_token | str("\\A[A-Za-z0-9_-]{16,256}\\z"))
  and (.address | str("/32\\z") and (rtrimstr("/32") | ipv4))
  and (.hub_public_key | str("\\A[A-Za-z0-9+/]{43}=\\z"))
  and (.hub_endpoint | str("\\A[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?:[0-9]{1,5}\\z"))
  and (.persistent_keepalive | int(1; 65535))
  and (.expires_at | int(1; 99999999999))
  and (.targets | type == "array" and length >= 1)
  and all(.targets[];
    (.ip | ipv4) and (.port | int(1; 65535)) and .protocol == "tcp"
    and (.ssh_host_keys // [] | type == "array"
      and all(.[]; str("\\A(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/]+={0,2}\\z"))))
  and (.allowed_ips | type == "array")
  and ((.allowed_ips | unique) == ([.targets[].ip + "/32"] | unique))
' <<<"$body" >/dev/null 2>&1 || fail \
  "HomeGrid VPN returned an unexpected answer, so the connection was not made. Use the latest version of this action. If it keeps failing, contact HomeGrid VPN support." \
  "HomeGrid VPN の応答が決まった形と違うため、接続しませんでした。この action を最新の版にしてください。続くときは HomeGrid VPN のサポートへ連絡してください。"

get() { jq -r "$1" <<<"$body"; }
address=$(get .address)
endpoint=$(get .hub_endpoint)
mapfile -t targets < <(get '.targets[] | "\(.ip) \(.port)"')

# The log of a public repository is public. Hide where the devices are.
mask "${address%/32}"
mask "${endpoint%:*}"
for target in "${targets[@]}"; do mask "${target% *}"; done

# ---- 4. WireGuard ----
# A /32 route to the runner's own gateway, address or DNS server would cut the runner off.
runner_ips=$({
  ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "via") print $(i + 1)}'
  ip -4 -o addr show | awk '{split($4, a, "/"); print a[1]}'
  awk '$1 == "nameserver" {print $2}' /etc/resolv.conf /run/systemd/resolve/resolv.conf 2>/dev/null || true
})
for target in "${targets[@]}"; do
  if grep -qxF "${target% *}" <<<"$runner_ips"; then
    fail \
      "An allowed device has the same IP address as this runner's gateway, DNS server or own address. Re-run all jobs to get another runner. If it keeps failing, change the device's LAN address." \
      "許可された機器の IP アドレスが、このランナーのゲートウェイ・DNS サーバー・自分のアドレスのどれかと同じです。すべてのジョブを流し直して、別のランナーにしてください。続くときは、機器の LAN のアドレスを変えてください。"
  fi
done

setup_wireguard() {
  local cidr
  # Ubuntu 26.04 confines wg with AppArmor: it can read a pipe made by root, but not one made by
  # this user. "cat" in the root shell makes such a pipe, so the key still needs no file.
  # shellcheck disable=SC2016
  printf '%s\n' "$private_key" | sudo sh -c 'cat | wg set "$@"' sh "$IFACE" private-key /dev/stdin \
    peer "$(get .hub_public_key)" endpoint "$endpoint" \
    allowed-ips "$(get '.allowed_ips | unique | join(",")')" \
    persistent-keepalive "$(get .persistent_keepalive)" || return 1
  sudo ip -4 addr add "$address" dev "$IFACE" || return 1
  sudo ip link set "$IFACE" up || return 1
  while IFS= read -r cidr; do
    sudo ip -4 route add "$cidr" dev "$IFACE" || return 1
  done < <(get '.allowed_ips | unique[]')
}
setup_wireguard >/dev/null 2>&1 || fail \
  "Could not set up the WireGuard connection on this runner. Re-run all jobs." \
  "このランナーで WireGuard の接続を作れませんでした。すべてのジョブを流し直してください。"
unset private_key

# ---- 5. Wait until the tunnel and the devices answer ----
# The limit: 120 seconds for the tunnel, 33 for each of up to 3 targets, and 10 to read the host keys.
log "Session opened. Preparing the connection. This usually takes about a minute, and up to about 4 minutes."
log "接続を準備しています。ふつうは 1 分ほど、長いときは約 4 分かかります"
deadline=$((SECONDS + HANDSHAKE_WAIT_SEC))
until [ "$(sudo wg show "$IFACE" latest-handshakes | awk '{print $2; exit}')" -gt 0 ]; do
  [ "$SECONDS" -lt "$deadline" ] || fail \
    "The session was opened, but the tunnel did not come up within ${HANDSHAKE_WAIT_SEC} seconds. Re-run all jobs. If it keeps failing, contact HomeGrid VPN support." \
    "接続は許可されましたが、${HANDSHAKE_WAIT_SEC} 秒たってもトンネルがつながりませんでした。すべてのジョブを流し直してください。続くときは HomeGrid VPN のサポートへ連絡してください。"
  sleep 2
done

reachable() { # $1: ip, $2: port
  local try
  for try in 1 2 3 4 5; do
    # shellcheck disable=SC2016
    timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$1" "$2" 2>/dev/null && return 0
    [ "$try" = 5 ] || sleep 2
  done
  return 1
}
n=0
allowed_en='' allowed_ja=''
for target in "${targets[@]}"; do
  n=$((n + 1))
  port=${target#* }
  reachable "${target% *}" "$port" || fail \
    "The tunnel is up, but device ${n} of this access profile (TCP port ${port}) did not answer. Check that the device is on, the service listens on that port, and its firewall allows the connection. For a LAN device, also check that your Grid or Site Link is online. For a Linux device on HomeGrid VPN, also check that its VPN is connected." \
    "トンネルはつながりましたが、このアクセスプロファイルの ${n} 番目の機器（TCP ポート ${port}）から返事がありません。機器の電源、そのポートで待ち受けているか、機器のファイアウォールが接続を許しているかを確かめてください。LAN の機器のときは、Grid か Site Link がオンラインかも確かめてください。HomeGrid VPN につないだ Linux の端末のときは、その端末の VPN がつながっているかも確かめてください。"
  log "Device ${n} (TCP port ${port}) is reachable. / ${n} 番目の機器（TCP ポート ${port}）から返事がありました"
  allowed_en+="${allowed_en:+, }Device ${n} (TCP port ${port})"
  allowed_ja+="${allowed_ja:+、}${n} 番目の機器（TCP ポート ${port}）"
done

# ---- 6. SSH host keys registered in the dashboard ----
known_hosts="$HOME/.ssh/known_hosts"
ssh_target=0
# shellcheck disable=SC2016
host_lines=$(get '.targets[] | (if .port == 22 then .ip else "[\(.ip)]:\(.port)" end) as $host
  | (.ssh_host_keys // [])[] | "\($host) \(.)"')
if [ -n "$host_lines" ]; then
  mkdir -p "$HOME/.ssh"
  # End an existing last line before appending.
  if [ -s "$known_hosts" ] && [ -n "$(tail -c 1 "$known_hosts")" ]; then echo >> "$known_hosts"; fi
  # Remember only the lines added here, so that disconnecting removes nothing else.
  while IFS= read -r line; do
    grep -qxF -- "$line" "$known_hosts" 2>/dev/null && continue
    printf '%s\n' "$line" >> "$STATE/added_hosts"
    printf '%s\n' "$line" >> "$known_hosts"
  done <<<"$host_lines"
  ssh_target=1
  log "SSH host keys were added to ~/.ssh/known_hosts. / 登録したホスト鍵を ~/.ssh/known_hosts に足しました"
fi

# For a target without a registered key, show the public key it presents now, so that it can be registered.
# The device chooses this text: print a line only when it has the exact form of a public key.
seen_key() { # $1: number, $2: ip, $3: port. Prints "number type base64", or nothing when it is not an SSH server.
  local key
  key=$(printf '%s\n' "$2" | timeout 10 ssh-keyscan -T 5 -p "$3" -t ed25519,ecdsa,rsa -f - 2>/dev/null \
    | awk '{rank = $2 == "ssh-ed25519" ? 1 : $2 ~ /^ecdsa-/ ? 2 : $2 == "ssh-rsa" ? 3 : 0}
      rank && (!best || rank < best) {best = rank; key = $2 " " $3}
      END {print key}') || true
  [[ "$key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))\ [A-Za-z0-9+/]+={0,2}$ ]] || return 0
  printf '%s\n' "$1 $key"
}
mapfile -t no_key < <(get '.targets | to_entries[] | select(((.value.ssh_host_keys // []) | length) == 0)
  | "\(.key + 1) \(.value.ip) \(.value.port)"')
# All at once, because a port that is not SSH takes 5 seconds.
seen=$(for target in "${no_key[@]}"; do
  read -r n ip port <<<"$target"
  seen_key "$n" "$ip" "$port" &
done; wait)
for target in "${no_key[@]}"; do
  read -r n _ port <<<"$target"
  key=$(sed -n "s/^${n} //p" <<<"$seen")
  if [ -z "$key" ] && [ "$port" != 22 ]; then continue; fi
  ssh_target=1
  printf '::notice title=HomeGrid VPN::%s\n' \
    "Device ${n} (TCP port ${port}) has no registered SSH host key. With StrictHostKeyChecking=accept-new, ssh trusts the first key it sees, every time it connects. With StrictHostKeyChecking=yes, ssh fails."
  log "${n} 番目の機器（TCP ポート ${port}）に、「接続先のホスト鍵（公開鍵）」が登録されていません。StrictHostKeyChecking=accept-new の ssh は、毎回、最初に見た鍵を信じて接続します。StrictHostKeyChecking=yes の ssh は失敗します。"
  if [ -n "$key" ]; then
    log "The host key seen now / 今見えたホスト鍵："
    log "$key"
    log "Fingerprint / 指紋：$(ssh-keygen -lf - <<<"$key" 2>/dev/null | awk '{print $2}')"
    case "$key" in ssh-ed25519*) file=ed25519 ;; ssh-rsa*) file=rsa ;; *) file=ecdsa ;; esac
    log "Before you register it, run \"ssh-keygen -lf /etc/ssh/ssh_host_${file}_key.pub\" on the device and check that the fingerprint is the same."
    log "登録する前に、機器で「ssh-keygen -lf /etc/ssh/ssh_host_${file}_key.pub」を実行し、指紋が同じことを確かめてください。"
    log "Register this value as the \"Target's host key (public key)\" in the dashboard, and ssh checks against it from the next time."
    log "この値をダッシュボードの「接続先のホスト鍵（公開鍵）」に登録すると、次から確かめます。"
  fi
done

# ssh itself does not say what to correct, or points to known_hosts on the runner, which is gone after the job.
if [ "$ssh_target" = 1 ]; then
  log "If ssh says \"Permission denied\": add the public key for login (.pub) to ~/.ssh/authorized_keys of the user you log in as on the device. For the steps, see \"Commands to paste on the device\" for the target in the dashboard."
  log "ssh が「Permission denied」で止まるとき：ログイン用の公開鍵（.pub）を、機器でログインするユーザーの ~/.ssh/authorized_keys に足してください。手順は、ダッシュボードの接続先の「機器に貼るコマンド」にあります。"
fi
if [ -n "$host_lines" ]; then
  log "If ssh says \"Host key verification failed\": check the host key on the device itself. If the device is right, correct the \"Target's host key (public key)\" in the dashboard, not known_hosts on this runner."
  log "ssh が「Host key verification failed」で止まるとき：機器のホスト鍵を、機器の側で確かめてください。機器が正しければ、直すのはこのランナーの known_hosts ではなく、ダッシュボードの「接続先のホスト鍵（公開鍵）」です。"
fi

minutes=$((($(get .expires_at) - $(date +%s)) / 60))
log "Connected. The session ends automatically after about ${minutes} minutes. / 接続しました。約 ${minutes} 分後に自動で切れます"
# A connection to any other port only times out, so end the log with the ports that are allowed.
log "Allowed targets: ${allowed_en}. Ports not listed here cannot be reached."
log "許可した接続先：${allowed_ja}。ここに無いポートへは接続できません"
