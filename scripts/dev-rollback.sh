#!/usr/bin/env bash
#
# 개발 서버 앱을 직전 버전으로 되돌린다 (docs/system-design/런치캐치_개발서버.md 6장, lc-infra #305).
# 다시 배포하지 않는다. 서버에 남겨 둔 옛 버전으로 요청을 넘긴다.
#
#   ./dev-rollback.sh
#
# 배포 뒤 30분 안이면 옛 버전이 켜진 채 대기 중이라 요청만 넘겨 몇 초에 끝난다.
# 그 뒤면 멈춰 둔 옛 버전을 켜서 검증한 뒤 넘겨 2분 남짓 걸린다. 옛 버전이 정상이 아니면 넘기지 않는다.
#
# 되돌린 SHA 를 SSM dev/current-sha 에도 적는다. 안 적으면 다음 dev-up.sh 가 문제의 버전을 다시 띄운다.
# 서버 역할은 그 값을 읽기만 해서 이 스크립트가 실행한 사람의 자격 증명으로 적는다.
# 다음 develop 병합은 그대로 새 버전을 배포한다. 고쳐서 병합하거나, 그 전까지 병합을 미룬다.
set -euo pipefail

PROJECT="${PROJECT:-lunchcatch}"
REGION="${AWS_REGION:-ap-northeast-2}"

# 프로필을 빠뜨려도 default 자격증명(다른 계정)으로 가지 않게 한다. dev-up.sh 와 같다
if [ -z "${AWS_PROFILE:-}" ] && [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
  export AWS_PROFILE=lunchcatch
fi

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

instance_id=$(aws ec2 describe-instances --region "$REGION" \
  --filters "Name=tag:Role,Values=dev-server" "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
[ -n "$instance_id" ] && [ "$instance_id" != "None" ] || die "떠 있는 개발 서버가 없다"

# SSM 명령의 끝을 기다린다. 실패하면 서버가 남긴 이유(표준 오류)를 그대로 보인다
run_on_server() {
  local cmd_id st
  cmd_id=$(aws ssm send-command --instance-ids "$instance_id" --region "$REGION" \
    --document-name AWS-RunShellScript --parameters "commands=[\"$1\"]" \
    --query 'Command.CommandId' --output text)
  for _ in $(seq 1 60); do
    st=$(aws ssm get-command-invocation --command-id "$cmd_id" --instance-id "$instance_id" --region "$REGION" \
      --query Status --output text 2> /dev/null || echo Pending)
    case "$st" in Success|Failed|Cancelled|TimedOut) break ;; esac
    sleep 5
  done
  if [ "$st" != "Success" ]; then
    aws ssm get-command-invocation --command-id "$cmd_id" --instance-id "$instance_id" --region "$REGION" \
      --query StandardErrorContent --output text >&2 || true
    die "서버 명령이 실패했다 ($st). 요청은 그대로 지금 버전으로 간다"
  fi
  aws ssm get-command-invocation --command-id "$cmd_id" --instance-id "$instance_id" --region "$REGION" \
    --query StandardOutputContent --output text
}

log "1. 서버의 두 벌 ($instance_id)"
status=$(run_on_server "/usr/local/bin/$PROJECT-dev-refresh status")
printf '%s\n' "$status" | sed 's/^/   /'
standby_sha=$(printf '%s\n' "$status" | sed -n 's/^STANDBY_SHA=//p' | tr -d '[:space:]')
[ -n "$standby_sha" ] || die "되돌릴 옛 버전이 서버에 없다. 이전 SHA 로 다시 배포한다"

log "2. 옛 버전($standby_sha)으로 넘긴다"
out=$(run_on_server "/usr/local/bin/$PROJECT-dev-refresh rollback")
printf '%s\n' "$out" | sed 's/^/   /'
sha=$(printf '%s\n' "$out" | sed -n 's/^ROLLED_BACK_SHA=//p' | tr -d '[:space:]')
[ -n "$sha" ] || die "서버가 되돌린 SHA 를 알려 주지 않았다. 위 출력을 본다"

log "3. SSM /$PROJECT/dev/current-sha 를 $sha 로 맞춘다"
aws ssm put-parameter --region "$REGION" --name "/$PROJECT/dev/current-sha" \
  --type String --value "$sha" --overwrite > /dev/null
log "   끝났다. 다음 develop 병합은 새 버전을 다시 배포한다"
