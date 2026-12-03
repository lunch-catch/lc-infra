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

# SSM 명령의 끝을 기다린다. 실패하면 서버가 남긴 이유(표준 오류)를 보이고 1 을, 한도 안에 끝나지 않으면 2 를 돌려준다.
# 롤백은 옛 버전이 멈춰 있으면 켜서 healthy 를 최대 5분 기다리고, 스모크와 전환 뒤 문제의 버전을 멈춘다(종료 유예 45초).
# 그래서 한도를 15분으로 둔다. 짧으면 서버는 넘겼는데 여기서 먼저 실패로 끝나 current-sha 를 못 맞춘다 (#306 리뷰)
run_on_server() {
  local cmd_id st=Pending limit="${2:-120}"
  cmd_id=$(aws ssm send-command --instance-ids "$instance_id" --region "$REGION" \
    --document-name AWS-RunShellScript --parameters "commands=[\"$1\"]" \
    --query 'Command.CommandId' --output text)
  for _ in $(seq 1 "$limit"); do
    st=$(aws ssm get-command-invocation --command-id "$cmd_id" --instance-id "$instance_id" --region "$REGION" \
      --query Status --output text 2> /dev/null || echo Pending)
    case "$st" in Success|Failed|Cancelled|TimedOut) break ;; esac
    sleep 5
  done
  aws ssm get-command-invocation --command-id "$cmd_id" --instance-id "$instance_id" --region "$REGION" \
    --query StandardOutputContent --output text 2> /dev/null || true
  # 성공해도 서버가 남긴 경고(문제의 버전을 멈추지 못함 등)를 보인다 (#306 리뷰)
  aws ssm get-command-invocation --command-id "$cmd_id" --instance-id "$instance_id" --region "$REGION" \
    --query StandardErrorContent --output text 2> /dev/null | sed '/^[[:space:]]*$/d' >&2 || true
  if [ "$st" != "Success" ]; then
    printf '서버 명령 %s 가 %s 다\n' "$cmd_id" "$st" >&2
    case "$st" in Failed|Cancelled|TimedOut) return 1 ;; *) return 2 ;; esac
  fi
}

active_sha() { printf '%s\n' "$1" | sed -n 's/^ACTIVE_SHA=//p' | tr -d '[:space:]'; }

log "1. 서버의 두 벌 ($instance_id)"
status=$(run_on_server "/usr/local/bin/$PROJECT-dev-refresh status" 24) || die "서버 상태를 읽지 못했다"
printf '%s\n' "$status" | sed 's/^/   /'
before_sha=$(active_sha "$status")
standby_sha=$(printf '%s\n' "$status" | sed -n 's/^STANDBY_SHA=//p' | tr -d '[:space:]')
[ -n "$standby_sha" ] || die "되돌릴 옛 버전이 서버에 없다. 이전 SHA 로 다시 배포한다"

log "2. 옛 버전($standby_sha)으로 넘긴다"
rc=0
out=$(run_on_server "/usr/local/bin/$PROJECT-dev-refresh rollback" 180) || rc=$?
printf '%s\n' "$out" | sed 's/^/   /'
# 끝나지 않은 채 상태를 보면, 그 뒤에 서버가 넘어가도 여기서는 "안 넘어갔다" 로 끝나 current-sha 를 못 맞춘다 (#306 리뷰).
# 그래서 결론을 내리지 않는다. 다음 배포는 서버가 롤백한 SHA 를 기록해 두어 막힌다
if [ "$rc" = 2 ]; then
  die "서버의 롤백이 아직 끝나지 않아 넘어갔는지 정하지 않는다. 끝난 뒤 이 둘로 맞춘다:
  aws ssm start-session --target $instance_id 로 들어가 sudo $PROJECT-dev-refresh status 의 ACTIVE_SHA 를 본다
  aws ssm put-parameter --region $REGION --name /$PROJECT/dev/current-sha --type String --value <ACTIVE_SHA> --overwrite"
fi

# 명령의 결과가 아니라 서버가 실제로 어느 버전에 요청을 보내는지로 판단한다
log "3. 넘어갔는지 확인한다"
after=$(run_on_server "/usr/local/bin/$PROJECT-dev-refresh status" 24) \
  || die "서버 상태를 읽지 못했다. 서버에서 $PROJECT-dev-refresh status 로 운영 중인 SHA 를 보고 dev/current-sha 를 그 값으로 맞춘다"
after_sha=$(active_sha "$after")
if [ "$after_sha" = "$before_sha" ]; then
  die "넘어가지 않았다. 요청은 그대로 $before_sha 로 간다. 위 서버 출력을 본다"
fi
[ "$after_sha" = "$standby_sha" ] || log "   예상($standby_sha)과 다른 $after_sha 로 넘어갔다. 그 값으로 맞춘다"

# 적고 나서 서버를 다시 읽어 맞는지 본다 (#306 리뷰). 다른 사람의 롤백이 읽기와 쓰기 사이에 끼어들면
# 나중에 쓴 쪽이 실제와 다른 SHA 를 남길 수 있다. 어긋나면 그때의 운영 SHA 로 다시 적고 알린다
want="$after_sha"
for _ in 1 2 3; do
  log "4. SSM /$PROJECT/dev/current-sha 를 $want 로 맞춘다"
  if ! aws ssm put-parameter --region "$REGION" --name "/$PROJECT/dev/current-sha" \
      --type String --value "$want" --overwrite > /dev/null; then
    die "요청은 $want 로 넘어갔지만 current-sha 를 못 적었다. 서버는 내린 $before_sha 를 다시 배포하지 않지만, 값을 직접 맞춘다:
  aws ssm put-parameter --region $REGION --name /$PROJECT/dev/current-sha --type String --value $want --overwrite"
  fi
  recheck=$(run_on_server "/usr/local/bin/$PROJECT-dev-refresh status" 24) \
    || die "적은 뒤 서버 상태를 다시 읽지 못했다. 서버의 ACTIVE_SHA 가 $want 인지 보고 다르면 그 값으로 다시 적는다"
  now=$(active_sha "$recheck")
  if [ "$now" = "$want" ]; then
    log "   끝났다. 다음 develop 병합은 새 버전을 다시 배포한다"
    exit 0
  fi
  log "   경고: 적는 사이 서버가 $now 로 바뀌었다. 다른 롤백이나 배포가 끼어든 것이다. $now 로 다시 적는다"
  want="$now"
done
die "서버의 운영 SHA 가 계속 바뀐다. 다른 배포나 롤백이 끝난 뒤 서버의 ACTIVE_SHA 로 current-sha 를 직접 맞춘다"
