#!/usr/bin/env bash
# Автообновление из GitHub. Для первого включения: --prepare <commit>.
set -euo pipefail
umask 077
APP=/opt/dg
DATA=/var/lib/dg
RELEASES=/var/backups/dg/releases
prepare=false
if [[ ${1:-} == --prepare ]]; then
  prepare=true
  test "$#" = 2
elif [[ "$#" != 0 ]]; then
  exit 2
fi
cd "$APP"
install -d -m 700 "$RELEASES"
exec 9>"$RELEASES/update.lock"
flock -n 9 || exit 0
git_dg() { sudo -H -u dg git -C "$APP" "$@"; }
healthy() { [[ "$(curl -fsS --max-time 2 http://127.0.0.1:3000/health 2>/dev/null)" == ok ]]; }
wait_healthy() {
  for attempt in $(seq 1 30); do
    if systemctl is-active --quiet dg.service && healthy; then return 0; fi
    sleep 1
  done
  return 1
}

OLD=$(git_dg rev-parse HEAD)
if $prepare; then
  NEW=$(git_dg rev-parse --verify "$2^{commit}")
else
  git_dg fetch -q origin
  NEW=$(git_dg rev-parse '@{u}')
fi
if [[ "$OLD" == "$NEW" ]]; then
  if ! $prepare && [[ ! -d /etc/letsencrypt/live/${DOMAIN:-crm.fedset.ru} ]] && [[ 10#$(date +%M) -lt 2 ]]; then
    bash "$APP/deploy/https.sh"
  fi
  exit 0
fi
if ! $prepare && [[ -f "$RELEASES/failed" ]] && [[ "$(cat "$RELEASES/failed")" == "$NEW" ]]; then
  exit 0
fi
test -z "$(git_dg status --porcelain)"
git_dg merge-base --is-ancestor "$OLD" "$NEW"
# Изменения схемы и инфраструктуры требуют отдельной проверки и процедуры установки.
changed=$(git_dg diff --name-only "$OLD" "$NEW")
if $prepare; then
  blocked=$(grep -E '^deploy/|^src/db\.js$' <<< "$changed" | grep -vE '^deploy/(update\.sh|release-check\.cjs)$' || true)
else
  blocked=$(grep -E '^deploy/|^src/db\.js$' <<< "$changed" || true)
fi
if [[ -n "$blocked" ]]; then
  echo "RELEASE_MANUAL_REVIEW $NEW" >&2
  exit 1
fi
systemctl is-active --quiet dg.service
healthy

backup=$(mktemp -d "$RELEASES/release-XXXXXXXX")
work=$(mktemp -d /var/tmp/dg-rehearsal-XXXXXXXX)
stopped=false
switched=false
success=false
finish() {
  local status=$?
  trap - EXIT
  if ! $success; then
    if $switched; then
      systemctl stop dg.service || true
      if ! git_dg reset -q --hard "$OLD"; then
        echo "ROLLBACK_FAILED $OLD" >&2
        status=1
      fi
    fi
    if $stopped; then
      if systemctl start dg.service && wait_healthy; then
        echo "SERVICE_RESTORED $OLD"
      else
        echo "SERVICE_RESTORE_FAILED $OLD" >&2
        status=1
      fi
    fi
    if ! $prepare; then printf '%s\n' "$NEW" > "$RELEASES/failed"; fi
    echo "RELEASE_FAILED $NEW" >&2
  fi
  rm -rf -- "$work"
  exit "$status"
}
trap finish EXIT

# Согласованная копия базы и файлов, включая фоновые записи телефонии.
stopped=true
systemctl stop dg.service
printf '%s\n' "$OLD" > "$backup/code-revision.txt"
sqlite3 "$DATA/dg.sqlite" ".timeout 10000" ".backup '$backup/db.sqlite'"
tar -C "$DATA" -cf "$backup/files.tar" files
(cd "$backup"; sha256sum code-revision.txt db.sqlite files.tar > SHA256SUMS; sha256sum -c SHA256SUMS)
mkdir "$work/base" "$work/candidate"
sqlite3 "$work/restored.sqlite" ".restore '$backup/db.sqlite'"
test "$(sqlite3 -readonly "$work/restored.sqlite" 'PRAGMA integrity_check;')" = ok
tar -C "$work" -xf "$backup/files.tar"
diff -qr "$DATA/files" "$work/files"
echo "BACKUP_RESTORE_OK $backup"
cp "$work/restored.sqlite" "$work/smoke.sqlite"
git_dg archive "$OLD" | tar -x -C "$work/base"
git_dg archive "$NEW" | tar -x -C "$work/candidate"
chown -R dg:dg "$work"
# Явная среда и выключенные интеграции; никакие тестовые записи не попадут в боевую БД.
timeout 90s sudo -H -u dg env -i PATH=/usr/bin:/bin NODE_ENV=production HOST=127.0.0.1 PORT=0 \
  DB_FILE="$work/smoke.sqlite" FILES_DIR="$work/files" DG_RELEASE="$NEW" \
  /usr/bin/node --experimental-sqlite "$work/candidate/deploy/release-check.cjs" "$work/base" "$work/candidate" "$work/restored.sqlite"
if $prepare; then
  systemctl start dg.service
  wait_healthy
  echo "BOOTSTRAP_READY $NEW"
else
  switched=true
  git_dg reset -q --hard "$NEW"
  systemctl start dg.service
  wait_healthy
  release=$(curl -fsSI --max-time 5 http://127.0.0.1:3000/health | awk 'tolower($1)=="x-dg-release:" {gsub(/\r/,"",$2); print $2}')
  test "$release" = "$NEW"
  rm -f "$RELEASES/failed"
  echo "DEPLOY_OK $NEW"
fi
success=true
# Сохранить последние 30 дней успешных и неудачных копий релизов.
find "$RELEASES" -mindepth 1 -maxdepth 1 -type d -name 'release-*' -mtime +30 -exec rm -rf -- {} +
