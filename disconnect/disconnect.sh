#!/usr/bin/env bash
{ set +x; } 2>/dev/null
# Disconnect the job from HomeGrid VPN. Always exits 0, so a cleanup problem never fails a deployment.
# Options can be inherited through SHELLOPTS. Turn off those that could stop this script halfway, and +a, which would put
# the variables into the environment of every program started here.
set +aeuC -o pipefail
umask 077

API="https://api.homegrid-vpn.com"
IFACE="hgci"
STATE="${RUNNER_TEMP:?RUNNER_TEMP is not set}/homegrid-ci"

warn() { # $1: English, $2: Japanese
  printf '::warning title=HomeGrid VPN::%s\n' "$1"
  printf '%s\n' "$2"
}
has_iface() { ip link show "$IFACE" >/dev/null 2>&1; }

if [ ! -e "$STATE" ] && ! has_iface; then
  echo "This runner has no connection to HomeGrid VPN. / このランナーに、HomeGrid VPN への接続はありません"
  exit 0
fi

# 1. Close the tunnel first. This does not depend on the API.
if has_iface && ! sudo -n ip link del "$IFACE" 2>/dev/null; then
  warn "Could not remove the WireGuard interface. The session still expires by itself." \
    "WireGuard のインターフェースを消せませんでした。接続は期限で自動的に切れます。"
fi

# 2. End the session on the server.
# The connect action may have been stopped while it was opening the session. Its request goes on for 30 seconds at
# most, so wait for the answer. $1: a shorter limit, for a caller that leaves the rest to the end of the job.
end=$((SECONDS + ${1:-35}))
while [ -e "$STATE/opening" ] && [ ! -e "$STATE/answer" ]; do
  if [ "$SECONDS" -ge "$end" ]; then
    [ -z "${1:-}" ] || exit 0
    break
  fi
  sleep 0.2
done
done_message="Cleaned up. / 後始末をしました" # no session was opened, for example because it was refused
# The connect action was stopped while opening, and the answer does not say whether a session was opened: none came, or
# the server failed on the way. connect.sh has the same text for these answers, but it was stopped before it could say so.
if [ -e "$STATE/opening" ] && [ ! -s "$STATE/session.json" ] \
  && { [ ! -e "$STATE/answer" ] || [[ "$(tail -n 1 "$STATE/answer")" =~ ^(000|50[234])$ ]]; }; then
  done_message='We could not confirm whether a connection was opened. If it was, it ends by itself at the maximum connection time. You can check and disconnect it under "Active sessions" in the dashboard. / 接続が開いたかどうかは、確かめられていません。開いていても、最大接続時間で自動的に切れます。ダッシュボードの「アクティブセッション」で確かめて、切断できます。'
fi
confirmed=yes # "no" while HomeGrid VPN has not said that the session is over
if [ -s "$STATE/session.json" ]; then
  confirmed=no
  for try in 1 2 3; do
    # -q must come first: do not read ~/.curlrc.
    answer=$(curl -q -sS --proto '=https' --connect-timeout 10 --max-time 20 --max-filesize 65536 -w '\n%{http_code}' \
      -X DELETE -H 'content-type: application/json' --data-binary @"$STATE/session.json" \
      "$API/ci/session" 2>/dev/null) || answer=$'\n000'
    code=${answer##*$'\n'}
    # Something in front of the API can also answer 200 or 403. Only these bodies mean that the session is over.
    if [ "$code" = 200 ] && jq -e '.ended == true' <<<"${answer%$'\n'*}" >/dev/null 2>&1; then confirmed=yes; break; fi
    if [ "$code" = 403 ] && jq -e '.ended == false' <<<"${answer%$'\n'*}" >/dev/null 2>&1; then
      confirmed=yes
      echo "The session had already ended or expired. / 接続は、もう終わっているか、期限が切れていました"
      break
    fi
    [ "$try" = 3 ] || sleep 3
  done
  if [ "$confirmed" = yes ]; then
    done_message="Disconnected from HomeGrid VPN. / HomeGrid VPN から切断しました"
  else
    warn "Could not tell HomeGrid VPN to end the session (HTTP ${code}). It expires by itself. You can also disconnect it in the dashboard." \
      "HomeGrid VPN へ接続の終わりを伝えられませんでした（HTTP ${code}）。接続は期限で自動的に切れます。ダッシュボードからも切断できます。"
    done_message="HomeGrid VPN has not confirmed the end of the session. / HomeGrid VPN の側で接続が終わったことを、確かめられていません"
  fi
fi
# The session is over, but the tunnel could not be closed above. The end of the job tries again.
if [ "$confirmed" = yes ] && has_iface; then
  done_message="The WireGuard interface is still on this runner. / WireGuard のインターフェースが、このランナーに残っています"
fi

# 3. Remove the SSH host keys added by the connect action, and only those.
known_hosts="$HOME/.ssh/known_hosts"
if [ -s "$STATE/added_hosts" ] && [ -f "$known_hosts" ]; then
  # -a and the C locale: a line that is not UTF-8 is text too. grep ends with 1 when no line is kept, and with 2 when it
  # could not read a file. Then leave known_hosts as it is.
  if ! {
    { kept=$(LC_ALL=C grep -avxFf "$STATE/added_hosts" "$known_hosts" 2>/dev/null) || [ $? = 1 ]; } \
      && if [ -n "$kept" ]; then printf '%s\n' "$kept"; fi > "$known_hosts"
  }; then
    warn "Could not remove the added SSH host keys from ~/.ssh/known_hosts." \
      "足したホスト鍵を ~/.ssh/known_hosts から消せませんでした。"
  fi
fi

# 4. Delete the files of the connect action by name. While the end is not confirmed, keep session.json, so that the
# end of the job can try again.
rm -f "$STATE/added_hosts" "$STATE/opening" "$STATE/answer" "$STATE/answer.part" "$STATE/error"
[ "$confirmed" = no ] || rm -f "$STATE/session.json"
if [ "$confirmed" = yes ] && [ -e "$STATE" ] && ! rmdir "$STATE" 2>/dev/null; then
  warn "Could not delete the temporary files of this action." "この action の一時のファイルを消せませんでした。"
fi
echo "$done_message"
exit 0
