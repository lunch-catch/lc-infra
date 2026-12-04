#!/usr/bin/env bash
#
# 인스턴스 단위 롤링 배포. 절차는 docs/system-design/백엔드공통_무중단배포_롤링.md 6절이다.
#
# 신규를 먼저 띄우고 검증한 뒤 구 인스턴스를 지운다.
# 그래서 배포 중 용량이 100% 로 유지되고, 실패해도 구 버전이 계속 서비스한다.
#
# Terraform 이 하지 않는 일을 여기서 한다.
# SSM 값 갱신, desired 조정, 대상 등록 해제가 그것이다. 경계는 무중단배포 5절에 있다.
#
#   ./deploy.sh              lc-backend main 의 최신 커밋을 배포한다
#   ./deploy.sh <커밋 SHA>   그 커밋을 배포한다. 롤백도 이 형태다

set -euo pipefail

PROJECT="${PROJECT:-lunchcatch}"
REGION="${AWS_REGION:-ap-northeast-2}"

# 프로필을 빠뜨려도 default 자격증명(다른 계정)으로 가지 않게 한다.
# CI 는 OIDC 자격증명을 환경변수로 받으므로 프로필을 건드리지 않는다. 없는 프로필을 걸면 CLI 가 죽는다.
if [ -z "${AWS_PROFILE:-}" ] && [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
  export AWS_PROFILE=lunchcatch
fi
# 그래도 다른 계정을 가리키면 아무것도 하기 전에 멈춘다. envs/prod/versions.tf 의 allowed_account_ids 와 같은 장치다.
ACCOUNT_ID="${ACCOUNT_ID:-762794225116}"
current_account=$(aws sts get-caller-identity --query Account --output text)
if [ "$current_account" != "$ACCOUNT_ID" ]; then
  printf 'ERROR: 계정 %s 를 가리킨다. %s 여야 한다. AWS_PROFILE 을 확인한다\n' "$current_account" "$ACCOUNT_ID" >&2
  exit 1
fi

ASG="$PROJECT-app"
BACKEND_REPO="${BACKEND_REPO:-lunch-catch/lc-backend}"

# 신규가 healthy 가 될 때까지 기다리는 상한. 실측 기동이 약 160초라(2026-10-06) 두 배 넘게 둔다.
HEALTHY_TIMEOUT=360

# 내린 옛 인스턴스가 ASG 에서 사라질 때까지 기다리는 상한. 대상 그룹의 deregistration delay 30초와
# systemd 의 종료 상한(TimeoutStopSec) 60초에 여유를 더했다
TERMINATE_TIMEOUT=240

# 스모크로 찌를 경로다. 6번은 인스턴스 안에서, 7번은 ALB 를 거쳐 같은 경로를 본다.
# 호스트는 정하지 않는다. ALB 주소는 재구축마다 바뀌므로 7번에서 그때 조회한다.
# 기본값은 배포된 커밋을 돌려주는 버전 조회다(lc-backend #1411). 6번은 그 값이 배포한 SHA 와 같은지 본다.
# 예전에는 API 문서를 찔렀다. 서버마다 첫 요청에 문서를 만들어 부하 아래 10초를 넘겼고(2026-11-30 부하 시험 환경),
# 운영에서는 API 문서를 끈다(#268).
SMOKE_PATH="${SMOKE_PATH:-/v1/version}"
# 버전 조회가 없는 옛 이미지(401, 404)로 롤백할 때 대신 찌를 경로다. 그 이미지는 API 문서가 켜져 있다
LEGACY_SMOKE_PATH=/v3/api-docs

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# 인자를 주지 않으면 main 의 최신 커밋을 쓴다.
#
# 워크플로는 항상 SHA 를 넘기므로 이 경로는 사람이 손으로 돌릴 때만 탄다.
# 재구축 직후가 그렇다. 그때 필요한 것은 "지금 main 에 있는 것"이고,
# 그 값을 사람이 찾아 붙여넣게 하면 옛 커밋을 배포하는 실수가 생긴다.
#
# 로컬 클론이 아니라 GitHub 에 묻는다. 손에 있는 클론은 낡았을 수 있다.
SHA="${1:-}"
if [ -z "$SHA" ]; then
  SHA=$(gh api "repos/$BACKEND_REPO/commits/main" --jq .sha 2>/dev/null || true)
  [ -n "$SHA" ] || die "main 최신 커밋을 찾지 못했다. gh 로그인을 확인하거나 SHA 를 직접 넘겨라"
  log "인자가 없어 $BACKEND_REPO main 최신을 쓴다"
fi

tg_arn=$(aws elbv2 describe-target-groups --names "$PROJECT-app" \
  --region "$REGION" --query 'TargetGroups[0].TargetGroupArn' --output text)

healthy_count() {
  aws elbv2 describe-target-health --target-group-arn "$tg_arn" --region "$REGION" \
    --query 'length(TargetHealthDescriptions[?TargetHealth.State==`healthy`])' --output text
}

instance_ids() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --region "$REGION" --query 'AutoScalingGroups[0].Instances[].InstanceId' --output text
}

# 배치 서버다. 앱처럼 ASG 이지만 ALB 대상이 아니라 대상 그룹으로 준비를 볼 수 없다.
# 그래서 인스턴스 안에서 8081 의 readiness 를 SSM 으로 찌른다. 스케줄러는 앱이 준비된 뒤 돈다.
BATCH_ASG="$PROJECT-batch"

batch_desired() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$BATCH_ASG" \
    --region "$REGION" --query 'AutoScalingGroups[0].DesiredCapacity' --output text
}

# 서비스 중(InService)인 배치 인스턴스. 종료 중인 것은 세지 않는다
batch_in_service() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$BATCH_ASG" \
    --region "$REGION" --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId' --output text
}

# 그 인스턴스의 앱이 준비됐으면 0 을 돌려준다. SSM 에이전트가 아직 등록되지 않았으면 명령 자체가 실패해 1 이다
batch_ready() {
  local id="$1" cmd st
  cmd=$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript --region "$REGION" \
    --parameters 'commands=["curl -fsS --max-time 5 http://localhost:8081/actuator/health/readiness > /dev/null"]' \
    --query 'Command.CommandId' --output text 2>/dev/null) || return 1
  for _ in $(seq 1 10); do
    sleep 3
    st=$(aws ssm get-command-invocation --command-id "$cmd" --instance-id "$id" \
      --region "$REGION" --query 'Status' --output text 2>/dev/null || echo Pending)
    case "$st" in
      Success) return 0 ;;
      Failed|Cancelled|TimedOut) return 1 ;;
    esac
  done
  return 1
}

# 준비된 배치 서버 수
batch_ready_count() {
  local id n=0
  for id in $(batch_in_service); do
    batch_ready "$id" && n=$((n + 1))
  done
  echo "$n"
}

# 0. 사전 상태 점검. 실패하면 여기서 끝난다.
# 롤백은 SKIP_PREFLIGHT=1 로 건너뛴다. 배포가 반쯤 실패해 healthy < desired 인 바로 그 상태를 점검이 막기 때문이다.
if [ "${SKIP_PREFLIGHT:-0}" = 1 ]; then
  log "0. 사전 점검 건너뜀 (롤백)"
else
  log "0. 사전 점검"
  "$(dirname "$0")/preflight.sh" deploy
fi

# 0-1. 배치 서버가 모두 준비됐는지 본다. 10번은 새 배치 서버를 먼저 띄우고 옛 것을 내리지만,
#      시작할 때 이미 한 대가 내려가 있으면 그동안 준비된 서버가 한 대뿐이다. 그때는 아무것도 바꾸지 않고 멈춘다.
#      세션을 끝내 배치를 0대로 내린 환경은 볼 것이 없다. 롤백(SKIP_PREFLIGHT=1)은 0번처럼 건너뛴다.
if [ "${SKIP_PREFLIGHT:-0}" != 1 ]; then
  want=$(batch_desired)
  if [ "$want" -gt 0 ]; then
    ready=$(batch_ready_count)
    log "0-1. 배치 준비 $ready / $want"
    [ "$ready" -ge "$want" ] || die "배치 서버가 모두 준비되지 않았다($ready / $want). 배치를 먼저 살린 뒤 배포한다"
  fi
fi

# 1. 이미지는 워크플로가 이미 ECR 에 올렸다. 여기서는 존재만 전제한다.
log "1. 이미지 태그 $SHA"

# 실패하면 current-sha 를 앞 값으로 되돌린다. 9번 전까지는 구 버전이 서비스 중인데 SSM 만 새 SHA 면,
# ASG 가 교체로 띄우는 인스턴스가 검증 안 된 새 버전으로 뜬다.
# 9번부터는 앱이 이미 새 버전이라 되돌리지 않는다.
prev_sha=$(aws ssm get-parameter --name "/$PROJECT/current-sha" --region "$REGION" \
  --query 'Parameter.Value' --output text 2>/dev/null || true)
app_switched=0
# 옛 인스턴스의 종료 여부를 확인하지 못해 멈출 때 1. current-sha 를 되돌리지 않는다
sha_unknown=0
# 10번에서 늘린 배치. 비면 없고, pending 은 늘렸지만 새 인스턴스의 ID 를 아직 모르는 것이다.
# 옛 배치 종료가 받아들여지면 desired 가 원래대로 돌아와 비운다
batch_extra=""
alarm_suspended=0
batch_rebalance_suspended=0
app_rebalance_suspended=0
# 재개 요청이 실패하면 1. 배포를 마쳤어도 실패로 끝낸다
resume_failed=0
# 4번(API 서버)과 10번(배치 서버)에서 최대를 올렸으면 원래 값이다. 비어 있으면 올리지 않은 것이다
# restore_max 와 raise_max 가 변수 이름으로 읽고 쓴다(${!var}, printf -v)
# shellcheck disable=SC2034
app_max_restore=""
# shellcheck disable=SC2034
batch_max_restore=""
# 최대를 되돌리지 못했으면 1 이다. 배포가 나머지를 마쳐도 실패로 끝낸다
max_restore_failed=0

resume_alarms() {
  [ "$alarm_suspended" = 1 ] || return 0
  if aws autoscaling resume-processes --auto-scaling-group-name "$ASG" \
      --scaling-processes AlarmNotification AZRebalance --region "$REGION"; then
    alarm_suspended=0
    app_rebalance_suspended=0
  else
    log "스케일링 알람과 AZ 균형 재개 실패. 손으로 resume-processes 를 돌려라"
    resume_failed=1
  fi
}

# max 를 되돌리지 못해 알람을 멈춘 채 둘 때도 AZ 균형은 다시 켠다. 켜도 max 를 넘겨 늘리지 않는다
resume_app_rebalance() {
  [ "$app_rebalance_suspended" = 1 ] || return 0
  if aws autoscaling resume-processes --auto-scaling-group-name "$ASG" \
      --scaling-processes AZRebalance --region "$REGION"; then
    app_rebalance_suspended=0
  else
    log "$ASG 의 AZ 균형 재개 실패. 손으로 resume-processes 를 돌려라"
    resume_failed=1
  fi
}

# 10번에서 멈춘 배치 ASG 의 AZ 균형을 다시 켠다
resume_batch_rebalance() {
  [ "$batch_rebalance_suspended" = 1 ] || return 0
  if aws autoscaling resume-processes --auto-scaling-group-name "$BATCH_ASG" \
      --scaling-processes AZRebalance --region "$REGION"; then
    batch_rebalance_suspended=0
  else
    log "$BATCH_ASG 의 AZ 균형 재개 실패. 손으로 resume-processes 를 돌려라"
    resume_failed=1
  fi
}

# 그 인스턴스의 AZ. 조회가 실패하면 비운다. 비면 같은 AZ 를 고르지 못하고 첫 후보를 쓴다
instance_az() {
  aws autoscaling describe-auto-scaling-instances --instance-ids "$1" --region "$REGION" \
    --query 'AutoScalingInstances[0].AvailabilityZone' --output text 2>/dev/null || true
}

# 배포 동안 올린 ASG 의 최대를 되돌린다(#253, #255). desired 가 아직 원래 최대보다 크면 AWS 가 거절하므로 되돌리지 않는다.
# 되돌린 때만 원래 값을 비운다. 못 되돌리면 값을 남겨 EXIT 트랩이 다시 해 보고, 배포를 실패로 끝낸다.
# 스케일링 알람을 멈춘 채로 부른다. 알람이 먼저 살아나면 정책이 그 사이 desired 를 올려 되돌릴 수 없게 된다
restore_max() {
  local asg="$1" var="$2" orig now _
  orig="${!var}"
  [ -n "$orig" ] || return 0
  for _ in 1 2 3; do
    now=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg" \
      --region "$REGION" --query 'AutoScalingGroups[0].DesiredCapacity' --output text 2>/dev/null) || { sleep 5; continue; }
    if [ "$now" -gt "$orig" ]; then
      log "$asg 의 desired $now 가 원래 max $orig 보다 커 되돌리지 않았다. desired 가 줄면 손으로 max $orig 로 되돌려라"
      max_restore_failed=1
      return 0
    fi
    if aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$asg" \
        --max-size "$orig" --region "$REGION"; then
      log "   $asg max 를 $orig 로 되돌렸다"
      printf -v "$var" '%s' ""
      return 0
    fi
    sleep 5
  done
  log "$asg max 되돌리기 실패. 손으로 max $orig 로 되돌려라"
  max_restore_failed=1
}

# 그 ASG 의 최대가 need 보다 작으면 배포 동안만 need 로 올리고 원래 값을 var 에 남긴다
raise_max() {
  local asg="$1" var="$2" need="$3" max
  max=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg" \
    --region "$REGION" --query 'AutoScalingGroups[0].MaxSize' --output text)
  [ "$need" -gt "$max" ] || return 0
  log "   $asg 의 max $max 를 배포 동안만 $need 로 올린다"
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$asg" \
    --max-size "$need" --region "$REGION"
  printf -v "$var" '%s' "$max"
}

on_exit() {
  rc=$?
  restore_max "$ASG" app_max_restore
  # max 를 되돌리지 못했으면 알람을 재개하지 않는다. 정책이 올린 max 까지 늘려 상한을 넘긴 채 남는다
  if [ -z "$app_max_restore" ]; then
    resume_alarms
  else
    resume_app_rebalance
    log "$ASG 의 max 를 $app_max_restore 로 되돌린 뒤 손으로 resume-processes(AlarmNotification)를 돌려라"
  fi
  # 늘린 배치를 먼저 내린다. desired 가 원래 max 보다 크면 max 를 되돌릴 수 없다
  trim_batch_extra
  restore_max "$BATCH_ASG" batch_max_restore
  resume_batch_rebalance
  if [ "$rc" != 0 ] && [ "$app_switched" = 0 ] && [ "$sha_unknown" = 0 ] && [ -n "$prev_sha" ] && [ "$prev_sha" != "$SHA" ]; then
    log "current-sha 를 $prev_sha 로 되돌린다"
    aws ssm put-parameter --name "/$PROJECT/current-sha" --value "$prev_sha" \
      --type String --overwrite --region "$REGION" > /dev/null || log "되돌리기 실패. 손으로 고쳐라"
  fi
}
trap on_exit EXIT

# 2. SSM 을 먼저 갱신한다.
#    교체보다 먼저여야 신규 인스턴스가 새 버전으로 뜬다. 순서가 뒤바뀌면 구 버전이 올라온다.
log "2. SSM current-sha 갱신"
aws ssm put-parameter --name "/$PROJECT/current-sha" --value "$SHA" \
  --type String --overwrite --region "$REGION" > /dev/null

# 3. 구 인스턴스 목록을 기록한다. 나중에 이것만 지운다.
old_ids=$(instance_ids)
log "3. 구 인스턴스: $old_ids"

desired=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --region "$REGION" --query 'AutoScalingGroups[0].DesiredCapacity' --output text)

current_desired() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --region "$REGION" --query 'AutoScalingGroups[0].DesiredCapacity' --output text
}

# 그 인스턴스의 ASG 수명 상태. 정상 응답에 없으면(ASG 에서 빠졌으면) None, 조회가 실패하면 Unknown 이다.
# Unknown 을 None 으로 읽으면 아직 커넥션을 쥔 옛 인스턴스가 사라진 것으로 보고 다음 교체를 시작한다
asg_state() {
  local out _
  for _ in 1 2 3; do
    if out=$(aws autoscaling describe-auto-scaling-instances --instance-ids "$1" --region "$REGION" \
        --query 'AutoScalingInstances[0].LifecycleState' --output text 2>/dev/null); then
      [ -n "$out" ] || out=None
      echo "$out"
      return 0
    fi
    sleep 3
  done
  echo Unknown
}

# 새로 띄운 인스턴스만 desired 를 줄이며 내리고 배포를 멈춘다. 옛 인스턴스는 그대로 서비스한다
abort_new() {
  local asg="$1" id="$2" msg="$3"
  log "실패. $msg 신규 $id 만 종료하고 옛 인스턴스를 유지한다."
  if aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$id" \
      --should-decrement-desired-capacity --region "$REGION" > /dev/null; then
    [ "$id" != "$batch_extra" ] || batch_extra=""
  else
    log "신규 $id 종료 실패. 손으로 내리고 $asg 의 desired 를 되돌려라"
  fi
  exit 1
}

# 옛 인스턴스가 ASG 에서 사라질 때까지 기다린다. 조회가 실패하면 사라진 것으로 보지 않는다
# 6번이 새 인스턴스 안에서 돌릴 스모크 스크립트. 10초씩 세 번까지 찌른다.
# 버전 조회는 돌려준 version 이 배포한 SHA 와 같아야 하고, 경로가 없는 옛 이미지(401, 404)면 옛 경로로 대신 본다
instance_smoke_script() {
  cat <<SCRIPT
code=000
for i in 1 2 3; do
  code=\$(curl -sS -o /tmp/smoke.out -w '%{http_code}' --max-time 10 http://localhost:8080$SMOKE_PATH) || code=000
  case "\$code" in
    200)
      [ "$SMOKE_PATH" = /v1/version ] || exit 0
      grep -q '"version":"$SHA"' /tmp/smoke.out && exit 0
      echo "버전이 배포한 SHA($SHA) 와 다르다: \$(head -c 300 /tmp/smoke.out)" >&2
      exit 1 ;;
    401|404)
      exec curl -fsS -o /dev/null --max-time 10 --retry 2 --retry-delay 5 --retry-all-errors http://localhost:8080$LEGACY_SMOKE_PATH ;;
  esac
  [ "\$i" = 3 ] || sleep 5
done
echo "스모크 응답 \$code" >&2
exit 1
SCRIPT
}

# 7번 ALB 경유 스모크. 10초씩 세 번까지 찌른다. ALB 가 옛 인스턴스로 보낼 수 있어 SHA 는 대조하지 않는다
alb_smoke() {
  local i code=000
  for i in 1 2 3; do
    code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$smoke_url" 2>/dev/null) || code=000
    case "$code" in
      200) return 0 ;;
      401|404) curl -fsS -o /dev/null --max-time 10 --retry 2 --retry-delay 5 --retry-all-errors "$legacy_smoke_url"; return ;;
    esac
    [ "$i" = 3 ] || sleep 5
  done
  log "   ALB 경유 스모크 응답 $code"
  return 1
}

# 늘린 배치를 내려 desired 를 원래대로 돌린다. 옛 배치를 내리기 전이라 신규를 내려도 준비된 배치는 줄지 않는다
trim_batch_extra() {
  local _
  [ -n "$batch_extra" ] || return 0
  for _ in 1 2 3; do
    if [ "$batch_extra" = pending ]; then
      aws autoscaling set-desired-capacity --auto-scaling-group-name "$BATCH_ASG" \
        --desired-capacity "$want" --region "$REGION" && { log "   $BATCH_ASG 의 desired 를 $want 로 되돌렸다"; batch_extra=""; return 0; }
    else
      aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$batch_extra" \
        --should-decrement-desired-capacity --region "$REGION" > /dev/null \
        && { log "   늘린 배치 $batch_extra 를 내렸다"; batch_extra=""; return 0; }
    fi
    sleep 5
  done
  log "늘린 배치($batch_extra)를 정리하지 못했다. 손으로 $BATCH_ASG 의 desired 를 $want 로 되돌려라"
}

wait_gone() {
  local id="$1" deadline
  deadline=$(( $(date +%s) + TERMINATE_TIMEOUT ))
  while :; do
    case "$(asg_state "$id")" in None|Terminated) return 0 ;; esac
    [ "$(date +%s)" -lt "$deadline" ] || die "$id 가 ${TERMINATE_TIMEOUT}초 안에 사라졌는지 확인하지 못했다. 다음 교체를 시작하지 않는다"
    sleep 10
  done
}

# 대상 그룹에서 그 인스턴스가 healthy 인가
target_healthy() {
  [ "$(aws elbv2 describe-target-health --target-group-arn "$tg_arn" --targets "Id=$1" --region "$REGION" \
    --query 'TargetHealthDescriptions[0].TargetHealth.State' --output text 2>/dev/null)" = healthy ]
}

# ASG 에 남아 서비스 중인 구 인스턴스. 종료 대기(Terminating:Wait)는 대상 그룹에서 빠졌으므로 세지 않는다.
old_in_service() {
  local id
  for id in $old_ids; do
    # 조회가 실패하면(Unknown) 남은 것으로 센다. 확인하지 못한 채 완료로 보고하지 않는다
    case "$(asg_state "$id")" in None|Terminating*|Terminated) ;; *) echo "$id" ;; esac
  done
}

# 4. 새 인스턴스를 한 대씩 띄워 옛 인스턴스를 한 대씩 바꾼다(#255).
#
#    차례마다 desired 를 하나 올려 새 인스턴스를 띄우고(2번에서 갱신한 SHA 로 뜬다), healthy 와 스모크를 본 뒤
#    옛 인스턴스 하나를 desired 를 줄이며 내린다. 그래서 배포 내내 healthy 가 원래 대수 아래로 내려가지 않는다.
#    예전에는 새 인스턴스를 한 대만 띄우고 옛 것을 모두 내려, 마지막 옛 것을 min 때문에 줄이지 않고 내린 뒤
#    ASG 가 채우는 약 3분 동안 healthy 가 1대였다. 3대에서 배포하면 3대가 1대로 줄었다.
#
#    옛 인스턴스를 내리면 대상 그룹에서 빠진 뒤(deregistration delay 30초) 앱이 graceful shutdown 하는 동안에도 DB 커넥션을 쥔다.
#    그래서 그 인스턴스가 ASG 에서 사라진 뒤 다음 차례로 간다. 앱 프로세스는 어느 때든 원래 대수 + 1 을 넘지 않아,
#    3대에서도 커넥션이 앱 32 + 배치 12 + 관리 3 = 47 로 안전선 48 안이다. 대신 차례마다 기동(약 160초)과 종료를 기다린다.
#
#    그 전에 스케일링 알람을 멈춘다. 트래픽이 적으면 대상 추적의 스케일 인 알람이 늘 ALARM 이라,
#    올린 desired 를 정책이 곧바로 min 으로 되돌려 신규가 뜨지 않는다 (2026-10-08 실제로 그랬다).
#    끝나면 재개한다. 실패로 끝나도 on_exit 가 재개한다.
#
#    AZ 균형 맞추기(AZRebalance)도 멈춘다. 옛 인스턴스를 내려 한 AZ 에 몰리면 ASG 가 다른 AZ 에 인스턴스를 띄우고
#    스모크를 통과한 새 인스턴스를 내린다. 그러면 스모크를 거치지 않은 인스턴스가 서비스하고, 잠시 원래 대수 + 2 가 떠
#    커넥션이 안전선을 넘을 수 있다(2026-11-30 부하 시험 환경에서 실제로 그랬다). 옛 인스턴스는 9번이 새 인스턴스와
#    같은 AZ 의 것을 골라 내린다. 같은 AZ 에 남은 옛 것이 없으면 다른 AZ 의 것을 내린다. 3대에서는 둘째 차례가 늘 그렇다.
#    ASG 가 새 인스턴스를 적은 AZ 에 띄우므로 AZ 간 차이는 대개 1 이다. 두 AZ 가 같은 수일 때 ASG 가 옛 것이 없는 AZ 에
#    띄우면 차이가 2 가 되고, 배포가 끝나 균형 맞추기를 다시 켜면 ASG 가 한 대를 더 띄웠다 내려 맞춘다
aws autoscaling suspend-processes --auto-scaling-group-name "$ASG" \
  --scaling-processes AlarmNotification AZRebalance --region "$REGION"
alarm_suspended=1
app_rebalance_suspended=1

# 알람을 멈추기 전에 정책이 desired 를 바꿨을 수 있어 멈춘 뒤 다시 읽는다. 교체 대수와 max 는 이 값으로 정한다
desired=$(current_desired)

# 트래픽으로 최대(3)까지 늘어 있으면 새 인스턴스가 설 자리가 없다. 배포 동안만 최대를 하나 올린다(#255).
# 평소 오토 스케일링의 상한은 3 그대로다(INF-39). 스케일링 알람을 멈췄으므로 그동안 정책이 4 까지 늘리지 않는다.
raise_max "$ASG" app_max_restore "$((desired + 1))"

# 7번 스모크(ALB 경유)에 쓸 주소다.
#
# 주소를 밖에서 받지 않고 여기서 조회한다.
# ALB 를 다시 만들면 DNS 이름이 바뀌는데, 그 값을 GitHub 변수에 박아 두면
# 재구축마다 사람이 고쳐야 하고 안 고치면 여기서 호스트가 풀리지 않아 배포가 죽는다.
# 배포 역할에 elasticloadbalancing:DescribeLoadBalancers 가 이미 있어 그냥 물어보면 된다.
#
# 도메인이 있으면 그 주소로 HTTPS 를 찌른다. 그때 80 은 443 으로 리다이렉트하는데, curl -f 는
# 301 을 성공으로 본다. ALB 주소로 계속 찌르면 앱이 죽어 있어도 스모크가 통과한다.
# 도메인은 사전 점검(preflight PRE-1-05)과 같은 방법으로 ACM 인증서에서 찾는다. 배포 역할에 권한이 있다.
smoke_host=$(aws acm list-certificates --region "$REGION" \
  --query "CertificateSummaryList[?contains(DomainName, '$PROJECT')].DomainName | [0]" --output text 2>/dev/null || echo None)
if [ "$smoke_host" != "None" ] && [ -n "$smoke_host" ]; then
  smoke_url="https://$smoke_host$SMOKE_PATH"
  legacy_smoke_url="https://$smoke_host$LEGACY_SMOKE_PATH"
else
  alb_dns=$(aws elbv2 describe-load-balancers --names "$PROJECT-alb" \
    --region "$REGION" --query 'LoadBalancers[0].DNSName' --output text)
  smoke_url="http://$alb_dns$SMOKE_PATH"
  legacy_smoke_url="http://$alb_dns$LEGACY_SMOKE_PATH"
fi

round=0
# 아직 내리지 않은 옛 인스턴스다. 차례마다 9번이 그중 하나를 골라 뺀다
pending_old="$old_ids"
for _ in $old_ids; do
  round=$((round + 1))

  # 그새 ASG 가 옛 인스턴스를 먼저 바꿨으면(구 버전이 unhealthy 인 채로 배포를 시작한 경우) 채운 것은 이미 새 SHA 다
  left=""
  for id in $pending_old; do
    case "$(asg_state "$id")" in
      None|Terminating*|Terminated) log "4. [$round] $id 이미 없다. ASG 가 먼저 교체했다" ;;
      Unknown) die "$id 의 상태를 확인하지 못했다. 교체를 시작하지 않는다" ;;
      *) left="$left $id" ;;
    esac
  done
  pending_old="$left"
  [ -n "$pending_old" ] || break

  before_ids=$(instance_ids)
  log "4. [$round] desired $desired -> $((desired + 1))"
  aws autoscaling set-desired-capacity --auto-scaling-group-name "$ASG" \
    --desired-capacity "$((desired + 1))" --region "$REGION"

  # 5. 새 인스턴스가 대상 그룹에서 healthy 가 될 때까지 기다린다.
  log "5. [$round] healthy 대기 (상한 ${HEALTHY_TIMEOUT}초)"
  deadline=$(( $(date +%s) + HEALTHY_TIMEOUT ))
  new_id=""
  while :; do
    [ -n "$new_id" ] || new_id=$(comm -13 <(echo "$before_ids" | tr '\t' '\n' | sort) <(instance_ids | tr '\t' '\n' | sort) | head -1)
    if [ -n "$new_id" ] && target_healthy "$new_id"; then
      break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      log "실패. 새 인스턴스가 healthy 가 되지 않았다. 옛 인스턴스는 그대로 서비스 중이다."
      if [ -n "$new_id" ]; then
        aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$new_id" \
          --should-decrement-desired-capacity --region "$REGION" > /dev/null
      else
        aws autoscaling set-desired-capacity --auto-scaling-group-name "$ASG" \
          --desired-capacity "$desired" --region "$REGION"
      fi
      exit 1
    fi
    sleep 10
  done
  log "   healthy $new_id"

  # 6. 스모크(인스턴스 안에서).
  #    신규 인스턴스를 지목해 찌른다. ALB 를 거치면 어느 인스턴스가 답했는지 알 수 없기 때문이다.
  #
  #    인스턴스 안에서 돌린다. 이 스크립트는 GitHub Actions 러너에서 도는데
  #    러너는 VPC 밖이라 사설 IP 에 닿지 못하고, 보안 그룹도 8081 을 ALB 와 모니터링에만 연다.
  #    밖에서 찌를 방법이 없으므로 SSM 으로 명령을 보내 localhost 를 찌르게 한다.
  #
  #    8080 을 본다. 8081 readiness 는 ALB 헬스체크가 이미 보고 있어(5번이 그것을 기다린다)
  #    같은 것을 두 번 확인하는 셈이고, 실제로 요청을 받는 포트는 8080 이다.
  #
  #    10초씩 세 번까지 본다. 세 번 다 실패하면 앱이 느린 것이 아니라 고장으로 본다.
  #    버전 조회면 돌려준 version 이 배포한 SHA 와 같아야 한다. 다르면 새 버전이 뜨지 않은 것이다.
  #    스크립트는 base64 로 실어 보낸다. 따옴표가 섞이면 SSM 매개변수의 JSON 이 깨진다
  log "6. [$round] 스모크 (인스턴스 안에서) $new_id"
  smoke_cmd=$(aws ssm send-command \
    --instance-ids "$new_id" \
    --document-name AWS-RunShellScript \
    --region "$REGION" \
    --parameters "commands=[\"echo $(instance_smoke_script | base64 | tr -d '\n') | base64 -d | bash\"]" \
    --query 'Command.CommandId' --output text) || abort_new "$ASG" "$new_id" "스모크 명령을 보내지 못했다."

  # 버전 조회 세 번과 옛 경로 세 번까지 기다릴 수 있게 2분을 둔다
  smoke_status=Pending
  for _ in $(seq 1 40); do
    sleep 3
    smoke_status=$(aws ssm get-command-invocation --command-id "$smoke_cmd" \
      --instance-id "$new_id" --region "$REGION" --query 'Status' --output text 2>/dev/null || echo Pending)
    case "$smoke_status" in Success|Failed|TimedOut|Cancelled) break ;; esac
  done

  if [ "$smoke_status" != "Success" ]; then
    aws ssm get-command-invocation --command-id "$smoke_cmd" --instance-id "$new_id" \
      --region "$REGION" --query 'StandardErrorContent' --output text 2>/dev/null || true
    abort_new "$ASG" "$new_id" "스모크($smoke_status)."
  fi

  # 7. ALB 를 경유해 한 번 더 찌른다. 6번이 인스턴스 직접이라 경로 전체를 보지 못한다. 첫 차례에만 본다
  if [ "$round" = 1 ]; then
    log "7. 스모크 (ALB 경유) $smoke_url"
    alb_smoke || abort_new "$ASG" "$new_id" "ALB 경유 스모크."
  fi

  # 9. 옛 인스턴스 하나를 desired 를 줄이며 내린다. desired 는 원래 대수로 돌아온다.
  #    새 인스턴스와 같은 AZ 의 것을 먼저 고른다. 다른 AZ 의 것을 내리면 한 AZ 에 몰린다(4번의 AZ 균형 설명)
  new_az=$(instance_az "$new_id")
  old=""
  for id in $pending_old; do
    [ -n "$old" ] || old="$id"
    if [ -n "$new_az" ] && [ "$(instance_az "$id")" = "$new_az" ]; then old="$id"; break; fi
  done
  pending_old=$(for id in $pending_old; do [ "$id" = "$old" ] || printf '%s ' "$id"; done)
  #    첫 옛 인스턴스를 내리는 순간부터는 앱이 새 버전으로 넘어간 것이라 실패해도 current-sha 를 되돌리지 않는다
  #    종료 요청이 받아들여진 뒤에만 전환으로 본다. 요청이 실패하면 옛 인스턴스의 상태로 판단한다.
  #    종료로 들어갔으면 받아들여진 것이고, 아니면 신규만 desired 를 줄이며 내리고 멈춘다
  log "9. [$round] 옛 인스턴스 종료 $old (desired -1)"
  if ! aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$old" \
      --should-decrement-desired-capacity --region "$REGION" > /dev/null; then
    case "$(asg_state "$old")" in
      None|Terminating*|Terminated) log "   종료 요청의 응답은 실패였지만 $old 는 종료로 들어갔다" ;;
      # 상태를 모르면 종료가 적용됐을 수 있다. 신규를 내리면 둘 다 내려가고, current-sha 를 되돌리면 실제와 어긋난다
      Unknown)
        sha_unknown=1
        die "$old 의 종료가 적용됐는지 알 수 없다. 신규 $new_id 와 current-sha 는 그대로 둔다. 손으로 $ASG 의 인스턴스와 desired 를 확인해라" ;;
      *) abort_new "$ASG" "$new_id" "옛 인스턴스 $old 를 내리지 못했다." ;;
    esac
  fi
  app_switched=1

  # 종료하는 동안 앱이 커넥션을 쥐므로 ASG 에서 사라질 때까지 기다린 뒤 다음 차례로 간다
  log "   $old 가 사라지기를 기다린다 (상한 ${TERMINATE_TIMEOUT}초)"
  wait_gone "$old"
done

# 최대를 먼저 되돌리고 알람을 재개한다. 알람이 먼저 살아나면 정책이 desired 를 올려 되돌릴 수 없게 된다.
# 되돌리지 못했으면 배치를 늘리기 전에 멈춘다. 알람 재개는 EXIT 트랩이 max 를 되돌린 뒤에만 한다
restore_max "$ASG" app_max_restore
[ -z "$app_max_restore" ] || die "$ASG 의 max 를 $app_max_restore 로 되돌리지 못해 배치 교체 전에 멈춘다"
resume_alarms

# 10. 배치 서버를 교체한다(#253).
#
#     앱처럼 늘리고 줄인다. 새 버전 인스턴스를 하나 띄워 앱이 준비된 것을 본 뒤 옛 인스턴스를 하나 내리고,
#     이것을 옛 인스턴스 수만큼 한다. 그래서 배포 내내 준비된 배치 서버가 2대 아래로 내려가지 않고,
#     그 사이 한 대가 죽어도 0대가 되지 않는다. 0대인 동안 시작 시각이 걸린 하루 작업(쿠폰 발급 시작 등)은
#     아무도 시작하지 않아 이어받을 행도 없다. 00:00 묶음은 배치 서버가 뜬 뒤에야 시작해 그만큼 늦는다(lc-backend#1516).
#
#     예전에는 떠 있는 두 대를 SSM 으로 한 대씩 다시 띄웠다. 서비스가 oneshot 이라 docker compose up -d 가
#     컨테이너만 띄우고 끝나, 첫 서버의 앱이 뜨기 전에 둘째 서버를 내려 스케줄러가 도는 서버가 없는 구간이 있었다.
#
#     잠시 세 대가 함께 돈다. 같은 작업을 동시에 시도해도 batch_execution_log 의 유일 제약이 한쪽만 통과시켜
#     중복 실행은 없다(백엔드 배치 운영 문서 2장). 새 인스턴스는 2번에서 갱신한 SHA 로 뜬다.
#     배치 ASG 의 max 3 이 이 여유다(modules/compute 의 배치 ASG 주석).
#
#     앱보다 뒤에 하는 이유는 스키마 확장 후 축소 때문이다.
#     앱이 먼저 새 버전이 되어야 배치가 새 스키마를 전제해도 안전하다.
#
#     옛 인스턴스를 내리면 OS 종료가 systemd 의 ExecStop(docker compose down)을 불러 돌던 작업을 마무리한다.
#     끊긴 작업은 2분 뒤 다른 서버가 이어받는다.
want=$(batch_desired)
old_batch=$(batch_in_service)
if [ "$want" = 0 ] || [ -z "$old_batch" ]; then
  # stop.sh 가 0 으로 내린 직후라 InService 가 남아 있어도 desired 를 다시 올리지 않는다
  log "10. 배치 인스턴스가 없다. 건너뛴다"
  old_batch=""
else
  # 배치 ASG 는 평소 max 2 다(INF-12-23). 새 서버를 먼저 띄울 자리를 배포 동안만 만든다
  raise_max "$BATCH_ASG" batch_max_restore "$((want + 1))"
  # API 서버와 같은 까닭으로 AZ 균형 맞추기를 멈춘다. 옛 배치는 새 배치와 같은 AZ 의 것을 골라 내린다
  aws autoscaling suspend-processes --auto-scaling-group-name "$BATCH_ASG" \
    --scaling-processes AZRebalance --region "$REGION"
  batch_rebalance_suspended=1
fi

for _ in $old_batch; do
  before=$(batch_in_service)
  # 남은 옛 인스턴스가 없으면 끝이다. ASG 가 그새 먼저 교체했으면 새 버전으로 떴다
  left_old=""
  for id in $old_batch; do
    case " $(echo "$before" | tr '\t' ' ') " in *" $id "*) left_old="$left_old $id" ;; esac
  done
  [ -n "$left_old" ] || break
  log "10. 배치 desired $want -> $((want + 1))"
  batch_extra=pending
  aws autoscaling set-desired-capacity --auto-scaling-group-name "$BATCH_ASG" \
    --desired-capacity "$((want + 1))" --region "$REGION"

  # 새 인스턴스가 서비스에 들어오고 앱이 준비될 때까지 기다린다
  log "    새 배치 준비 대기 (상한 ${HEALTHY_TIMEOUT}초)"
  deadline=$(( $(date +%s) + HEALTHY_TIMEOUT ))
  new_batch=""
  while :; do
    new_batch=$(comm -13 <(echo "$before" | tr '\t' '\n' | sort) <(batch_in_service | tr '\t' '\n' | sort) | head -1)
    [ -z "$new_batch" ] || batch_extra="$new_batch"
    if [ -n "$new_batch" ] && batch_ready "$new_batch"; then
      break
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      # 늘린 한 대는 EXIT 트랩이 내린다(trim_batch_extra). ID 를 모르면 desired 만 되돌린다
      log "    실패. 새 배치가 준비되지 않았다. 옛 배치는 그대로 돈다. 앱은 이미 새 버전이다"
      exit 1
    fi
    sleep 10
  done
  log "    새 배치 준비 $new_batch"

  # 내릴 옛 인스턴스는 새 인스턴스와 같은 AZ 의 것을 먼저 고른다. 다른 AZ 의 것을 내리면 한 AZ 에 몰려
  # ASG 의 AZ 균형 맞추기가 또 교체를 일으킨다
  new_az=$(aws autoscaling describe-auto-scaling-instances --instance-ids "$new_batch" --region "$REGION" \
    --query 'AutoScalingInstances[0].AvailabilityZone' --output text)
  # 후보는 지금도 InService 인 옛 인스턴스만이다. 새 배치를 기다리는 동안 ASG 가 먼저 바꿨을 수 있다
  now_in=" $(batch_in_service | tr '\t' ' ') "
  victim=""
  for id in $left_old; do
    case "$now_in" in *" $id "*) ;; *) continue ;; esac
    az=$(aws autoscaling describe-auto-scaling-instances --instance-ids "$id" --region "$REGION" \
      --query 'AutoScalingInstances[0].AvailabilityZone' --output text)
    [ -n "$victim" ] || victim="$id"
    [ "$az" = "$new_az" ] && { victim="$id"; break; }
  done
  if [ -z "$victim" ]; then
    # 옛 배치가 모두 그새 사라졌다(ASG 가 먼저 바꿨고 그것은 새 SHA 로 떴다). 늘린 한 대를 내려 원래 대수로 돌린다
    log "    옛 배치가 이미 없다. 늘린 $new_batch 를 내려 desired 를 $want 로 되돌린다"
    aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$new_batch" \
      --should-decrement-desired-capacity --region "$REGION" > /dev/null \
      || die "늘린 $new_batch 를 내리지 못했다. 손으로 $BATCH_ASG 의 desired 를 $want 로 되돌려라"
    batch_extra=""
    wait_gone "$new_batch"
    break
  fi
  # 옛 배치를 내린 뒤 남을 서버(새 배치 포함)가 want 대 모두 준비됐는지 본다. 모자라면 내리지 않고 늘린 것만 정리한다
  remain_ready=0
  for id in $(batch_in_service); do
    [ "$id" = "$victim" ] && continue
    batch_ready "$id" && remain_ready=$((remain_ready + 1))
  done
  [ "$remain_ready" -ge "$want" ] || abort_new "$BATCH_ASG" "$new_batch" "$victim 를 내리면 준비된 배치가 $remain_ready 대뿐이다."

  log "    옛 배치 종료 $victim (desired -1)"
  # 요청이 실패하면 옛 배치의 상태로 판단한다. API 서버의 9번과 같다
  if ! aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$victim" \
      --should-decrement-desired-capacity --region "$REGION" > /dev/null; then
    case "$(asg_state "$victim")" in
      None|Terminating*|Terminated) log "    종료 요청의 응답은 실패였지만 $victim 는 종료로 들어갔다" ;;
      # 상태를 모르면 종료가 적용됐을 수 있다. 새 배치까지 내리면 준비된 배치가 한 대가 된다
      Unknown)
        batch_extra=""
        die "$victim 의 종료가 적용됐는지 알 수 없다. 새 배치 $new_batch 는 그대로 둔다. 손으로 $BATCH_ASG 의 인스턴스와 desired($want), max 를 확인해라" ;;
      *) abort_new "$BATCH_ASG" "$new_batch" "옛 배치 $victim 를 내리지 못했다." ;;
    esac
  fi
  batch_extra=""

  # 옛 배치가 종료하는 동안 커넥션을 쥐므로 사라진 뒤 다음 차례로 간다. 겹치면 배치 풀이 네 대분(24)이 된다
  log "    $victim 가 사라지기를 기다린다 (상한 ${TERMINATE_TIMEOUT}초)"
  wait_gone "$victim"
done

restore_max "$BATCH_ASG" batch_max_restore
resume_batch_rebalance

[ -z "$old_batch" ] || log "10. 배치 준비 $(batch_ready_count) / $(batch_desired)"

# 11. 최종 확인. 서비스 중인 구 인스턴스가 하나라도 있으면 완료가 아니다.
#     3번 뒤에 뜬 인스턴스는 모두 2번에서 갱신한 SHA 로 부팅했으므로, 구 인스턴스만 없으면 전부 새 버전이다.
left=$(old_in_service)
[ -z "$left" ] || die "구 버전 인스턴스가 서비스 중이다: $left"
log "11. 최종 healthy $(healthy_count) / desired $(current_desired). 구 버전 0대"
[ "$max_restore_failed" = 0 ] || die "배포는 마쳤지만 ASG max 를 되돌리지 못했다. 위 로그대로 손으로 되돌려라"
[ "$resume_failed" = 0 ] || die "배포는 마쳤지만 멈춘 ASG 프로세스를 다시 켜지 못했다. 위 로그대로 손으로 resume-processes 를 돌려라"
log "배포 완료 $SHA"
# 서버가 방금 읽은 운영 모드다. 바꾸는 것은 scripts/apply.sh --mode 다
mode=$(aws ssm get-parameter --name "/$PROJECT/run-mode" --region "$REGION" --query 'Parameter.Value' --output text 2> /dev/null || echo loadtest)
[ "$mode" = "live" ] && log "운영 모드 live (결제는 토스)" || log "운영 모드 loadtest (부하 시험, 결제는 목)"
