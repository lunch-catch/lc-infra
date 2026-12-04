# 배포

## 무엇이 어디 있나

| 것 | 어디 | 왜 |
|---|---|---|
| `scripts/preflight.sh` | 이 저장소 | G-RELEASE. 런타임 상태 조회라 LLM 이 판정할 수 없다 |
| `scripts/deploy.sh` | 이 저장소 | ASG 이름과 SSM 경로가 Terraform 이 정한 값이다 |
| `scripts/rollback.sh` | 이 저장소 | 이전 SHA 로 배포를 다시 하는 것뿐이다 |
| `scripts/apply.sh` | 이 저장소 | 올린다. bootstrap 순서와 시크릿 검사를 흡수한다 |
| `scripts/stop.sh` `start.sh` | 이 저장소 | 세션 단위로 껐다 켠다 |
| `scripts/destroy.sh` | 이 저장소 | 전부 지운다 |
| `backend-deploy-workflow.yml` | 이 저장소가 원본 | lc-backend 에 복사해서 쓴다 |

배포 절차가 인프라 결정에서 나오므로 원본을 여기 둔다. backend 워크플로가 `actions/checkout` 으로 받아 쓴다. `llm-verify` 가 형제 저장소를 받아 쓰는 것과 같은 방식이다.

## main 병합 시에만 배포한다

세 겹으로 걸린다.

```
1. git-convention   팀원은 develop 으로만 PR 을 연다. main 은 관리자의 릴리스 PR 뿐이다
2. 워크플로 트리거   on: push: branches: [main]
3. AWS 신뢰 정책     repo:lunch-catch/lc-backend:ref:refs/heads/main
```

**3번이 결정적이다.** 워크플로 파일을 고쳐 다른 브랜치에서 돌려도 STS 가 자격증명을 주지 않는다. 파일 수정으로 뚫리지 않는다.

**재구축 중에는 병합하지 않는다.** `apply` 가 도는 동안 main 에 병합하면 배포가 권한 오류로 죽는다.

```
AccessDenied ... lunchcatch-gha-deploy/GitHubActions is not authorized to perform:
elasticloadbalancing:DescribeTargetGroups
```

**정책에 그 동작이 없어서가 아니다.** `iam_github.tf` 가 이미 준다. Terraform 이 역할을 먼저
만들고 정책을 나중에 붙이는데, 그 사이에 배포가 역할을 맡아 호출한 것이다. 역할이 있으니
assume 은 되고 정책이 없으니 호출만 거절된다. **로그만 보면 권한 구멍처럼 읽힌다.**

2026-09-21 에 26초 차이로 이렇게 겹쳤다. 인프라가 다 올라온 뒤 `deploy.sh <SHA>` 로 다시
배포하면 된다.

## 배치는 앱 뒤에 새 서버를 먼저 띄워 한 대씩 바꾼다

`deploy.sh` 10번 단계다(#253). 앱처럼 늘리고 줄인다. 배치 ASG 는 스케일링 정책 없이 min, max, desired 모두 2 다(`INF-12-23`). 배포가 max 를 잠시 3 으로 올려 교체의 여유를 만들고, 끝나면 2 로 되돌린다. 되돌리지 못하면 배포를 실패로 끝낸다.

```
0-1. 배치 준비 점검        배치 서버가 모두 8081 readiness 를 통과해야 배포를 시작한다
9.   앱 구 인스턴스 종료
10.  배치 교체              옛 서버 수만큼 되풀이한다
                            desired 2 -> 3 -> 새 서버(새 SHA)의 8081 readiness 를 SSM 으로 확인
                            -> 같은 AZ 의 옛 서버를 desired 를 줄이며 종료 (3 -> 2) -> 사라질 때까지 대기
                            교체하는 동안 배치 ASG 의 AZ 균형 맞추기(AZRebalance)를 멈춘다. API 서버도 같다
11.  최종 확인
```

**배포 내내 준비된 배치 서버가 2대 아래로 내려가지 않는다.** 예전에는 떠 있는 두 대를 SSM 으로 한 대씩 다시 띄웠다. 서비스가 `Type=oneshot` 이라 `docker compose up -d` 가 컨테이너만 띄우고 끝나, 첫 서버의 앱이 뜨기 전에 둘째 서버를 내려 스케줄러가 도는 서버가 없는 구간이 있었다. 한 대를 다시 띄우는 동안 남은 한 대가 죽으면 0대였다. 0대인 동안 시작 시각이 걸린 하루 작업(쿠폰 발급 시작 등)은 아무도 시작하지 않아 이어받을 행도 없다. 00:00 묶음은 배치 서버가 뜬 뒤에야 시작해 그만큼 늦는다(lc-backend#1516).

**준비는 readiness 로 본다.** 배치는 ALB 대상이 아니라 대상 그룹으로 볼 수 없고, ASG 의 헬스 체크도 `EC2` 라 인스턴스가 켜졌는지만 본다. 그래서 인스턴스 안에서 `localhost:8081/actuator/health/readiness` 를 SSM 으로 찌른다.

**잠시 세 대가 함께 돈다.** DB 커넥션은 배치 풀(6) 하나만큼 는다. 그때 API 서버는 이미 원래 대수로 돌아와, API 서버 3대에서도 API 서버 24 + 배치 서버 18 + 관리 3 = 45 로 API 서버 교체 중의 최댓값(47)보다 작다.

**앱보다 뒤에 하는 이유는 스키마 확장 후 축소 때문이다.** 앱이 먼저 새 버전이 되어야 배치가 새 스키마를 전제해도 안전하다.

**`.env` 를 통째로 다시 만든다.** `GIT_SHA` 한 줄만 고치지 않는다. user-data 는 최초 부팅에만 돌아서 나머지 값이 부팅 시점에 굳는데, RDS 복원은 항상 새 인스턴스를 만들어 엔드포인트가 바뀐다(`INF-26`). 부분 수정으로는 배치가 그 변화를 영원히 따라가지 못한다.

`refresh-env` 는 `modules/compute/templates/refresh-env.sh.tftpl` 에서 나오고 user-data 가 부팅 때 인스턴스에 심는다. **부팅과 재배포가 같은 코드를 쓴다**(`MNT-3-01`).

**한 대씩 바꾼다.** 두 배치는 액티브-액티브라 옛 서버를 내리는 동안에도 다른 서버들이 작업을 맡는다. 잠시 구버전과 신버전 배치가 함께 돌지만, 같은 작업을 동시에 시도해도 `batch_execution_log` 의 유일 제약이 한쪽만 통과시킨다. 내린 옛 서버에서 끊긴 작업은 2분 뒤 다른 서버가 이어받는다. 근거는 `docs/system-design/백엔드공통_배치_설계.md` 2장이다.

새 배치 서버가 `HEALTHY_TIMEOUT` 안에 준비되지 않으면 **그 새 서버만 내리고** 종료 코드 1로 끝낸다. 새 서버의 ID 를 찾지도 못했으면 특정 서버를 내리지 않고 desired 만 원래대로 되돌린다. 옛 배치를 내렸을 때 남을 서버가 모두 준비되지 않았거나 옛 배치를 내리지 못해도 같다. 그 밖의 까닭(AWS 조회 실패 등)으로 옛 배치를 내리기 전에 멈춰도, 종료 처리가 늘린 한 대를 내리고 max 를 2 로 되돌린다. 옛 배치 종료 요청이 실패하면 그 서버의 상태를 본다. 종료로 들어갔으면 넘어가고, 상태를 조회하지 못하면 적용됐을 수 있어 새 배치도 그대로 두고 멈춘다. 이때는 세 대, max 3 이 남으니 손으로 인스턴스를 확인하고 desired 와 max 를 2 로 되돌린다. 이미 끝낸 차례는 되돌리지 않는다. 그래서 첫 차례에서 멈추면 옛 버전 두 대가, 둘째 차례에서 멈추면 새 버전 한 대와 옛 버전 한 대가 남는다. 앱은 이미 새 버전이고 배치 일부가 옛 버전인 구간이 남는다. 되돌리지 않는 이유는, 배치만 옛 버전인 상태가 앱까지 되돌리는 것보다 대개 덜 위험하기 때문이다.

## 장애가 나면 되돌린다

먼저 어느 쪽인지 가른다. 새 버전이 문제인가, 버전과 상관없이 연결이 상했는가.

| 증상 | 조치 |
|---|---|
| 배포 직후부터 5xx, 스모크 실패 | 이전 SHA 로 롤백한다 |
| 버전은 그대로인데 캐시나 DB 타임아웃이 이어진다 | 같은 SHA 로 다시 배포해 인스턴스를 새로 띄운다 |

**롤백.** SHA 는 40자 전체를 넘긴다. ECR 태그가 전체 SHA 다.

```bash
# 이전 버전 SHA. 지금 SSM 값이 문제 버전이면 GitHub 의 배포 이력에서 직전 성공 SHA 를 고른다
gh run list -R lunch-catch/lc-backend --workflow 배포 --status success --limit 3 --json headSha,displayTitle
./scripts/rollback.sh <이전 SHA>
```

`rollback.sh` 는 사전 점검(`preflight.sh`)을 건너뛴다(`SKIP_PREFLIGHT=1`). 배포가 반쯤 실패해 healthy 1 / desired 2 인 상태를 점검이 막아 롤백이 시작되지 않았기 때문이다. 대상 이미지가 ECR 에 없으면 바로 멈춘다.

**같은 SHA 로 다시 띄운다.** 10-25 카카오 로그인 장애(lc-backend #964)가 이 경우였다. 앱의 캐시 연결이 끊긴 것을 앱이 몰라 커맨드마다 1초 타임아웃이 났고, 헬스체크는 정상이라 ASG 가 교체하지 않았다.

```bash
# 마지막 운영 배포 실행을 그대로 다시 돌린다. 롤링이라 서비스는 끊기지 않는다
gh run rerun <배포 run id> -R lunch-catch/lc-backend
```

**시연 전후에는 main 에 병합하지 않는다.** 배포는 새 API 서버를 한 대씩 띄워 옛 서버를 한 대씩 바꾼다(`deploy.sh` 4~9번, #255). 정상 대수는 줄지 않지만, 차례마다 새 서버의 기동(약 160초)과 옛 서버의 종료(대상 그룹에서 빼는 30초와 앱 종료 최대 60초)를 기다려 2대면 약 7분, 3대면 약 10분 걸린다. 예전에는 새 서버를 한 대만 띄우고 옛 것을 모두 내려 약 3분 동안 1대였다.

## 배치 스케줄러를 끈다

장애 대응 중 자동 실행을 멈출 때 쓴다. 프로필은 그대로 두고 스위치만 내린다.

```bash
aws ssm put-parameter --name /lunchcatch/batch-scheduler-enabled --value false --overwrite
ids=$(aws ec2 describe-instances --filters "Name=tag:Role,Values=batch" "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].InstanceId' --output text)
aws ssm send-command --instance-ids $ids --document-name AWS-RunShellScript \
  --parameters 'commands=["set -e","/usr/local/bin/lunchcatch-refresh-env","systemctl restart lunchcatch.service"]'
```

되살릴 때는 값을 `true` 로 두고 같은 명령을 돌린다.

**SSM 값을 고쳐야 한다.** 인스턴스의 `.env` 를 손으로 고치면 다음 배포의 `refresh-env` 가 SSM 값으로 덮어써 스케줄러가 다시 켜진다. 새로 뜨는 인스턴스도 SSM 값을 읽으므로, ASG 가 교체한 배치도 꺼진 채로 뜬다.

**끄는 동안 `BatchNotRun` 이 울린다.** 스케줄러가 안 돌면 성공 시각이 낡는다. 의도한 것이니 Alertmanager 에서 침묵을 건다.

## Terraform 과 스크립트의 경계

| 대상 | 누가 |
|---|---|
| ASG, 시작 템플릿, 대상 그룹, 리스너 | Terraform |
| **SSM 파라미터 리소스** | Terraform (시크릿은 `apply.sh` 2단계가 만든다) |
| **SSM 파라미터의 값** | **스크립트**, 시크릿은 사람이 CLI 로 |
| **desired capacity** | **스크립트** |
| 대상 등록과 해제 | 스크립트 |

Terraform 이 값이나 desired 를 건드리면 배포가 깨진다. 그래서 `ignore_changes` 를 걸어 두었다.

## 처음부터 다시 세운다

세 줄이다. 인자를 붙이지 않는다.

```bash
./scripts/destroy.sh      # 계정 ID 를 입력하면 진행된다. 15분쯤
./scripts/apply.sh        # 15~25분. RDS 와 캐시 생성이 대부분이다
./scripts/deploy.sh       # main 최신을 배포한다. 6~8분
```

**운영 모드.** 기본은 `loadtest` 다. 스프링 프로필에 `loadtest` 가 붙어 결제를 토스 대신 앱 안의 목(lc-backend #715)이 받고, 토스 키가 비어 있어도 올라간다. 실결제는 `./scripts/apply.sh --mode live` 로 올린다. 이때만 토스 키를 검사한다.

| 모드 | 앱 / 배치 프로필 | 결제 |
|---|---|---|
| `loadtest` (기본) | `prod,loadtest` / `prod,batch,loadtest` | 목. 승인 지연 200ms |
| `live` | `prod` / `prod,batch` | 토스 |

모드는 SSM `/lunchcatch/run-mode` 에 남고, 서버는 배포와 재부팅 때마다 이 값을 읽는다 (`refresh-env`). `apply.sh` 와 `deploy.sh` 가 끝날 때 `운영 모드` 줄로 보여 준다. `live` 로 돌던 것을 `--mode` 없이 다시 apply 하면 목으로 바뀌어 실결제가 끊기므로 `apply.sh` 가 멈춘다. 그때는 `--mode live` 나 `--mode loadtest` 를 준다.

중간에 **확인 메일의 링크를 눌러야 한다.** SNS 구독이 파괴되고 다시 만들어지므로 그렇고, AWS 가 사람 확인을 요구해 자동화할 수 없다. 재구축마다 남는 유일한 수동 작업이다.

`apply.sh` 는 오래 걸린다. **중간에 끊으면 상태 잠금과 고아 리소스가 남는다.** 그때는 이렇게 푼다.

```bash
terraform -chdir=envs/prod force-unlock -force <잠금ID>     # 먼저 terraform 프로세스가 죽었는지 확인한다
terraform -chdir=envs/prod import <주소> <실제ID>           # AWS 에는 있는데 상태에 없는 것
```

## 처음 적용할 때

```bash
./scripts/apply.sh
```

`bootstrap` 을 먼저 돌리고, 시크릿 자리를 만들고, 다 찼는지 본 뒤, 본 구성을 올리고, 엔드포인트를 SSM 에 싣는다. **순서를 기억할 필요가 없다.**

마지막 단계가 필요한 이유는 Terraform 이 `db-endpoint` 와 `cache-endpoint` 를 **만들기만 하고 채우지 않기** 때문이다. `ignore_changes = [value]` 가 걸려 있어서인데, RDS 복원이 항상 새 인스턴스를 만들어 주소가 바뀌므로(`INF-26`) 스크립트가 갱신한 값을 다음 `apply` 가 되돌리면 안 되기 때문이다. 그 대가로 **최초 1회를 채울 주체가 없었다.** 두 값이 `unset` 으로 남으면 앱이 `jdbc:mysql://unset:3306` 으로 붙으려 한다.

두 구성이 갈라져 있어 Terraform 이 순서를 세워 주지 못한다. 시크릿을 `bootstrap/` 에 둔 것은 `destroy.sh` 를 견디게 하려는 것이고(표준 파라미터라 유지 비용이 0 이다), 그 대가로 생긴 의존을 스크립트가 흡수한다.

시크릿이 비어 있으면 **과금이 시작되기 전에** 멈추고 이름과 명령어를 찍는다.

```
아직 값이 없는 시크릿이 있다.

  /lunchcatch/db-password
  /lunchcatch/jwt-signing-key
  ...
```

값을 넣고 다시 실행하면 된다. `bootstrap apply` 는 멱등해서 몇 번을 돌려도 no-op 이다.

| 이름 | 출처 |
|---|---|
| `db-password` | 직접 정한다. RDS 마스터 |
| `db-exporter-password` | **`db-password` 와 같은 값.** 아래를 보라 |
| `jwt-signing-key` | `openssl rand -base64 48` |
| `github-token` | PAT. `lc-infra` **Contents Read-only.** 모니터링이 클론만 한다 |
| `slack-webhook-*` | Incoming Webhook 3개. 채널이 달라야 의미가 있다 |

**`mysqld_exporter` 는 마스터 계정으로 붙는다.** 그래서 `db-exporter-password` 는 `db-password` 와 같아야 한다.

전용 계정(`exporter`)을 쓰는 편이 권한상 옳지만, RDS 는 `CREATE USER` 를 자동으로 해 주지 않는다. 전용 계정을 쓰려면 재구축할 때마다 사람이 DB 에 붙어 계정을 만들어야 하는데, 그 절차가 어디에도 없으면 잊힌다. 그 대가로 **감시 도구가 DB 전권을 갖는다.**

전용 계정으로 되돌리려면 RDS 기동 후 아래를 실행하고 `observability/compose.yaml` 의 `--mysqld.username` 을 `exporter` 로 고정한다. 이름은 환경변수가 아니라 플래그로만 들어간다. 익스포터가 환경변수로 읽는 것은 `MYSQLD_EXPORTER_PASSWORD` 하나뿐이다.

```sql
CREATE USER 'exporter'@'%' IDENTIFIED BY '<db-exporter-password>';
GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'exporter'@'%';
```

**`db-password` 만 Terraform 이 따로 막는다**(`modules/data/rds.tf` 의 postcondition). 나머지는 `unset` 이어도 apply 가 통과하고 인스턴스가 뜬 뒤에야 드러난다. `JWT_SECRET` 이 없어 앱이 기동을 못 하거나, Slack 알림이 조용히 안 가는 식이다. 그래서 스크립트가 전부를 한 번에 본다.

**이미지 레지스트리 자격증명은 목록에 없다.** ECR 은 인스턴스 프로파일이 곧 pull 권한이라 넣을 것이 없다. 2026-09-23 이전에는 `ghcr-token` 이 여기 있었다.

**다른 기계에서 클론했다면** `bootstrap/terraform.tfstate` 가 없다. gitignore 되어 따라오지 않는다. 그대로 돌리면 이미 있는 버킷을 다시 만들려다 죽으므로, 스크립트가 그 상황을 먼저 감지해 `terraform import` 명령을 알려 준다.

### 최초 1회만 하는 것

```bash
# 배포 역할은 bootstrap 이 갖는다. destroy 를 견뎌야 하기 때문이다 (iam_github.tf 머리 참고)
cd bootstrap
terraform output github_role_arns   # deploy 값을 lc-backend 의 AWS_DEPLOY_ROLE_ARN 변수로
cd ..

cp docs/deploy/backend-deploy-workflow.yml ../backend/.github/workflows/deploy.yml
```

역할 이름이 `lunchcatch-gha-deploy` 로 결정적이라 ARN 이 재구축에도 변하지 않는다. **한 번 넣으면 다시 넣지 않는다.**

CDN 도메인과 ALB 주소는 재구축마다 바뀌지만 **손댈 것이 없다.** 앞의 것은 `apply.sh` 5단계가 SSM `cdn-domain` 에 실어 앱 컨테이너까지 보내고, 뒤의 것은 `deploy.sh` 가 스모크 직전에 직접 조회한다.

### 서비스 도메인

`lunchcatch.com` 을 Route 53 에서 등록했다 (2026-10-07, 자동 갱신). 백엔드 API 는 `api.lunchcatch.com` 이다.

| 무엇 | 어디 | destroy 때 |
|---|---|---|
| 호스팅 영역 | `bootstrap/dns.tf` (`zone_name`) | **남는다.** 지우면 네임서버가 바뀌어 도메인이 끊긴다 |
| ACM 인증서, HTTPS 리스너, `api` 별칭, 외부 헬스체크 | `modules/edge/dns.tf`, `alb.tf` (`domain_name`) | 지워지고 재구축 때 다시 만들어진다 |

호스팅 영역은 등록할 때 Route 53 이 자동으로 만든 것을 import 했다. 새로 만들지 않는다.

```bash
cd bootstrap && terraform import 'aws_route53_zone.main[0]' Z03486202JHZN5I319GON
```

도메인 등록 정보의 네임서버와 영역의 네임서버가 같은지는 이렇게 본다. 다르면 도메인이 응답하지 않는다.

```bash
aws route53domains get-domain-detail --region us-east-1 --domain-name lunchcatch.com --query 'Nameservers[].Name'
cd bootstrap && terraform output name_servers
```

**`terraform` 을 손으로 돌릴 때는 `AWS_PROFILE=lunchcatch` 를 붙인다.** 리소스는 tfvars 의 프로필을 쓰지만 S3 백엔드는 기본 자격증명으로 가서 상태 잠금에서 실패한다. 스크립트는 프로필을 스스로 건다.

### AMI 는 자동으로 안 올라간다

`aws_instance.monitoring` 에 `ignore_changes = [ami]`, 배치 시작 템플릿에 `ignore_changes = [image_id]` 가 걸려 있다.

**모니터링은 걸지 않으면 apply 가 통째로 막힌다.** `data.aws_ami` 가 `most_recent` 라 Canonical 이 새
Ubuntu 를 올리면 교체 대상이 되는데, 종료 보호(`disable_api_termination`)가 있어 AWS 가 거부한다. 그러면 **무관한 변경 하나를 넣으려 해도 못 넣는다.** 2026-09-23 에
부하 생성기를 내리려다 이것에 막혔고 `-target` 으로 우회해야 했다.

대가는 **커널이 자동으로 안 올라간다**는 것이다. 보안 패치가 필요하면 사람이 판단해서
교체한다. 모니터링은 EBS 에 관측 데이터가 있으니 먼저 챙긴다.

**배치는 걸지 않으면 고친 것이 없는데도 다음 배포가 배치를 새 AMI 로 갈아엎는다.** 배치 ASG 는 instance refresh 를 두지 않고 배포가 교체하는데, AMI 가 바뀔 때마다 새 템플릿 버전이 생긴다. user-data 를 고친 새 버전은 의도한 것이라 다음 배포가 그대로 반영한다(#253).

API 서버 ASG 는 해당 없다. 시작 템플릿은 제자리 갱신되고 **다음에 뜨는 인스턴스가 새 AMI 를
받는다.** 그래서 롤링 배포를 한 번 돌리면 자연히 최신이 된다.

### 재구축마다 남는 수동 작업

**SNS 이메일 구독 확인 하나뿐이다.** 구독 리소스가 파괴되고 다시 만들어지므로 확인 메일이 다시 오고, 링크를 눌러야 CloudWatch 알람이 갈 곳이 생긴다. AWS 가 사람 확인을 요구해 자동화할 수 없다.

첫 인스턴스는 `current-sha` 가 `bootstrap` 인 채로 떠서 이미지를 못 받고 unhealthy 가 된다. **이것은 손댈 필요가 없다.** 사전 점검이 healthy 0 을 지킬 용량 없음으로 보고 통과시키고, 배포가 새 인스턴스를 띄운 뒤 그 인스턴스를 종료한다.

### apply 가 중간에 끊겼다면

**`apply.sh` 는 한 번만 돌리면 된다.**

**엔드포인트는 이제 Terraform 이 넣는다** (2026-09-23). `db-endpoint`, `cache-endpoint`,
`cdn-domain` 의 `value` 가 각각 RDS, 캐시, CloudFront 의 실제 속성이다. 한때 `"unset"` 으로
태어나 `apply.sh` 5단계가 채웠는데, **그 스크립트를 건너뛰고 `terraform apply` 만 돌리면
`unset` 인 채로 앱이 떴다.** Flyway 가 `UnknownHostException: unset` 으로 죽고 원인이
앱처럼 보인다. 실제로 그렇게 헤맸다.

**5단계는 그대로 남는다.** RDS 복원은 새 인스턴스를 만들어 엔드포인트가 바뀌는데(`INF-26`),
`ignore_changes = [value]` 때문에 Terraform 이 그것을 못 따라간다. 그때 채우는 것이 5단계다.
평소에는 값이 같아 "그대로" 로 지나간다.

**그런데 도중에 죽으면 세 가지가 한꺼번에 남는다.** 2026-09-20 에 실제로 겪었다. 증상이 서로 달라 보여도 뿌리가 하나다.

| 증상 | 무엇이 남았나 |
|---|---|
| 다음 `apply` 가 `Error acquiring the state lock` 으로 멈춘다 | terraform 이 락을 못 풀고 죽었다 |
| RDS 나 캐시가 `AlreadyExists` 로 실패한다 | AWS 에는 만들어졌는데 상태 파일에 안 들어갔다 |
| 앱이 `UnknownHostException: unset` 으로 재시작을 반복한다 | **2026-09-23 이후로는 안 난다.** Terraform 이 값을 넣는다 |
| SSM 파라미터가 `ParameterAlreadyExists` 로 실패한다 | 앞의 것과 같은 뿌리다. Terraform 이 만들었는데 상태에 안 들어갔다 |
| **인스턴스는 떠 있는데 `lunchcatch.service` 유닛이 없다** | **그 창에 뜬 인스턴스의 user-data 가 끊겼다. 아래를 보라** |

순서대로 푼다. **앞의 둘을 풀어야 `apply` 가 5단계까지 간다.**

#### 그 창에 뜬 인스턴스는 반쪽으로 남는다

가장 늦게 드러나는 증상이다. **`apply` 가 죽는 동안 이미 부팅한 인스턴스가 있으면 그것의
user-data 가 중간에 끊긴다.** SSM 파라미터가 아직 없어 `refresh-env` 가 실패하고, user-data 는
`set -e` 라 거기서 멈춘다. `/opt/{project}/` 에 `.env` 만 있고 `compose.yaml` 도 systemd
유닛도 안 만들어진다.

**인스턴스는 `running` 이고 SSM 도 붙는다.** 그래서 눈에 안 띈다. API 서버 ASG 는 healthy 가 안 되어
스스로 교체하지만, **배치 ASG 는 EC2 상태 검사만 보므로 그대로 남는다.** 인스턴스 자체는 정상이기 때문이다.

2026-09-24 에 그렇게 당했다(배치가 ASG 밖 단독일 때). `deploy.sh` 10단계가 `배치 교체 실패` 를 찍어서 알았다.
지금은 `BatchDegraded` 가 먼저 운다. 앱이 안 떠 수집 대상이 내려가 있기 때문이다.

```bash
# 진단: 유닛이 있어야 한다
aws ssm send-command --instance-ids <id> --document-name AWS-RunShellScript \
  --parameters 'commands=["systemctl is-active lunchcatch","ls /opt/lunchcatch/"]'

# 조치: user-data 를 다시 돌리려면 인스턴스를 갈아야 한다. ASG 가 새로 띄운다
aws autoscaling terminate-instance-in-auto-scaling-group --instance-id <id> --no-should-decrement-desired-capacity
```

**고친 뒤 다시 돌리지 않는다.** user-data 는 최초 부팅에만 돈다. 재부팅해도 안 돈다.

**1. 락을 푼다.** 먼저 정말 죽었는지 본다. 도는 `apply` 를 풀면 상태가 깨진다.

```bash
ps -ax | grep [t]erraform          # 아무것도 없어야 한다
```

락 정보에 찍힌 `Who` 가 자기 기계이고 프로세스가 없으면 죽은 락이다.

```bash
cd envs/prod
terraform force-unlock <락 ID>     # ID 는 오류 메시지의 Lock Info 에 있다
```

**2. 상태에서 빠진 자원을 붙인다.** `terraform state list` 로 무엇이 없는지 먼저 확인한다.

```bash
terraform import module.data.aws_db_instance.main lunchcatch-db
terraform import module.data.aws_elasticache_replication_group.main lunchcatch-cache
```

**지우고 다시 만들면 안 된다.** RDS 를 지우면 그 안의 데이터가 같이 간다.

**3. 다시 돌린다.**

```bash
./scripts/apply.sh
```

이제 5단계가 돌아 `db-endpoint` 와 `cache-endpoint` 와 `cdn-domain` 이 채워진다. 값이 들어갔는지 눈으로 본다.

```bash
for p in db-endpoint cache-endpoint cdn-domain; do
  aws ssm get-parameter --name "/lunchcatch/$p" --query 'Parameter.Value' --output text
done
```

**4. 배포를 다시 돌린다.** 엔드포인트가 비어 있던 동안 뜬 인스턴스는 그 값을 들고 있다. 새 값은 인스턴스를 갈아야 들어간다.

```bash
./scripts/deploy.sh
```

**배포 실패가 이 증상의 유일한 신호는 아니다.** 엔드포인트가 비어 있으면 ASG 가 헬스체크 실패로 6분마다 인스턴스를 교체하므로, 고치기 전까지 과금이 계속 샌다.

## 세션 단위로 껐다 켠다

상시 가동이 필요 없을 때 쓴다.

```bash
./scripts/stop.sh     # API 서버 ASG desired 0 -> 모니터링 중지, 배치 ASG desired 0 -> RDS 중지
./scripts/start.sh    # RDS 와 모니터링 시작 -> 엔드포인트 갱신 -> API 서버와 배치 서버의 ASG min 2 회복 -> healthy 대기
```

**재가동에 502초가 든다** (`OPS-1-14` 실측, 2026-09-24). 그중 492초가 RDS 가 `available` 이
되기를 기다리는 시간이다. 나머지는 초 단위다. **줄이려면 RDS 를 손봐야 하고 스크립트는 관계없다.**

**`start.sh` 는 `min` 을 2 로 되돌린다.** Terraform 의 `min_size` 와 같은 값이어야 한다.
한때 1 이었고, 그대로 두면 stop/start 를 한 번 거칠 때마다 이중화가 조용히 풀렸다.
`terraform plan` 을 돌리기 전까지 안 드러난다.

**중지 중에는 `healthy-host-count` 알람이 울린다.** 앱이 0대라 `HealthyHostCount` 지표가
아예 안 나오고, 누락 데이터를 `Breaching` 으로 치기 때문이다. `stop.sh` 0단계가 알림을 끄고
`start.sh` 5단계가 되살리므로 Slack 으로는 안 간다. **콘솔에서 빨간 것을 보면 이것부터 의심한다.**
재가동 뒤 한 평가 주기(1분)면 `OK` 로 돌아온다.

**재개했는데 앱이 안 뜨는 경우가 하나 있다.** 인프라를 내려둔 동안 `main` 에 머지하면
이미지는 ECR 에 올라가지만 `deploy.sh` 가 사전 점검에서 멈춰 `current-sha` 를 못 채운다.

`start.sh` 가 그 상태를 알아보고 ASG 를 올리지 않는다. 배치도 같은 이미지를 받으므로 올리지 않는다. RDS 와 모니터링까지만 올리고
배포를 돌리라고 안내한 뒤 끝난다. 그대로 올렸다면 없는 태그를 받으려는 인스턴스가
교체를 반복하다 10분 뒤에야 실패했을 것이다.

```bash
./scripts/start.sh              # 인프라만 올라온다
./scripts/deploy.sh <커밋 SHA>   # current-sha 를 채우고 인스턴스를 띄운다
```

두 번째는 GitHub Actions 에서 실패한 배포 워크플로를 다시 실행해도 된다.

**중지로는 절반밖에 못 줄인다.** ALB 와 ElastiCache 는 중지라는 개념이 없어 이 둘만으로 월 약 41 USD 가 계속 나간다.
캐시를 2노드로 올린 뒤(`INF-37`) 이 금액이 12 USD 늘었다. 중지 방식의 절감폭이 그만큼 줄어든 것이다.

`stop.sh` 가 앱부터 내리는 것은 의존 방향 때문이다. RDS 를 먼저 내리면 커넥션 오류가 마지막 구간의 지표를 오염시킨다. 모니터링은 ASG 밖이라 `stop-instances` 로 다룬다. 앱과 배치는 ASG 라 `min` 과 `desired` 를 0 으로 내린다. `stop-instances` 로 내리면 ASG 가 비정상으로 보고 교체해 세션이 끝나지 않는다(`INF-23`). 배치는 디스크에 상태가 없어 지워도 된다.

**RDS 중지는 최대 7일이다.** 그 뒤 자동으로 다시 시작되므로 주 1회 이상 다시 내려야 한다.

## 부하 생성기

`scripts/loadtest-box.sh` 가 띄우고 내린다.

```bash
./scripts/loadtest-box.sh up       # 띄우고 토큰까지 준비될 때까지 기다린다
./scripts/loadtest-box.sh status   # 가동 시간과 누적 비용
./scripts/loadtest-box.sh down     # 지운다. 과금이 멈춘다
```

**`load_test_enabled` 를 tfvars 에 두지 않는다.** `true` 로 적어 두면 다른 이유로 apply 할
때마다 되살아난다. 시간당 과금이라 켜져 있는 것을 알아채는 데 며칠이 걸린다.
스크립트가 `-var` 로 넘기므로 이걸로 켠 동안만 존재한다.

대가는 시험 중에 누가 apply 를 돌리면 인스턴스가 사라진다는 것이다. `up` 을 다시 부르면 되고,
반대쪽 실수보다 싸다.

**공짜가 아니다.** `m7i-flex.large` 가 free-tier-eligible 로 나오는 것은 프리 티어 계정이
띄울 수 있는 타입이라는 뜻이지 무료라는 뜻이 아니다. 무료 할당은 `t3.micro` 계열 월 750시간뿐이다.

**20,000 VU 가 이 상자의 상한에 붙어 있다.** `m7i-flex.large` 는 8GB 인데 k6 가 20,000 VU 에
7.4GB 를 쓴다. 정상 회차는 끝까지 돌지만 **오류 응답이 많은 회차는 OOM 으로 죽는다.**
2026-09-21 에 DB 를 막고 돌린 두 회차가 87% 부근에서 그렇게 끝났다.

```
Out of memory: Killed process 2839 (k6) total-vm:8803444kB, anon-rss:7464780kB
```

죽으면 `--summary-export` 가 안 써지고 HOLD 구간이 통째로 날아간다. **회수가 돌 시간이 없어
결번이 실제보다 커 보인다.** 장애 주입 회차를 잴 때는 `sudo dmesg | grep -i "killed process"` 로
먼저 확인하고 읽어야 한다.

| | |
|---|---:|
| 시간당 | 0.1177 USD |
| 하루 | 2.83 USD |
| 한 달 | 85.93 USD |

프리 티어 크레딧에서 차감된다.

```
m7i.xlarge   4 vCPU / 16 GB
```

ramp-up 을 "동시 사용자 수가 60초에 걸쳐 2만에 도달" 로 읽었으므로 VU 가 2만 개 뜬다.
목 서버 상대로 실제로 돌려 5.0 GB 를 썼다.

**버스터블도 flex 도 쓰지 않는다.** 크레딧 때문이 아니라 측정 안정성 때문이다.
회차마다 크레딧 상태가 다르면 같은 코드가 다른 숫자를 낸다.

**크기는 실측으로 정했다.** k6 1.7.1 로 목 서버를 상대로 VU 를 올려가며 쟀다 (2026-08-28).

```
VU     1      49.5 MiB     기준선. SharedArray 토큰 5 MB 포함
VU   100      72.7 MiB
VU   500     218.7 MiB
VU  1000     489.3 MiB
VU  3000    1119.2 MiB
VU  6000    1967.1 MiB     한계 비용 0.28 MiB/VU 로 안정
VU 20000    5076.0 MiB     60초 램프 전 구간
```

k6 문서가 드는 VU 당 1~5 MB 보다 훨씬 낮다. 스크립트가 POST 하나뿐이고
토큰을 `SharedArray` 로 공유하기 때문이다. **평범한 배열로 두면 VU 마다 사본이 생겨
2만 VU 에서 감당할 수 없다.**

### 이 표는 램프 끝까지의 값이다

**위 5,076 MiB 로 8 GB 의 63% 라고 읽으면 안 된다.** 표의 마지막 줄이 "60초 램프 전 구간" 이고
회차는 그 뒤로 30초를 더 돈다. **메모리는 램프가 끝난 뒤에도 계속 오른다.**

2026-09-26 실측 곡선이다. 회차 시작을 0초로 둔다.

```
+58초   5,227 MB   램프 끝. 위 표의 5,076 MiB 와 같다
+78초   6,473 MB
+103초  7,667 MB   커널이 k6 를 죽였다
```

**목 서버 측정이 틀린 것이 아니다.** 실제 서버의 램프 끝 값(5,227 MB)이 목 서버 값(5,076 MiB)과
같다. **틀린 것은 측정 구간이다.** 램프까지만 재고 회차 전체를 판단했다.

**램프 끝부터 45초 동안 2,440 MB 가 늘었다.** 그 구간의 VU 는 모두 응답을 받은 뒤라 아래 갈래만
돈다. 요청을 보내지 않는다.

```javascript
if (settled) { sleep(1); return; }
```

**원인은 반복 횟수다.** k6 는 `default()` 가 `return` 할 때마다 반복 하나를 세고 그때마다 남는
것이 있다. `sleep(1)` 이면 VU 하나가 45초에 45번 돌고 2만 VU 면 90만 번이다. 실측
`iterations` 가 1,103,564 였고 반복당 약 2.7 KB 다.

```
sleep(1)            VU 당 45회   2만 VU -> 90만 회   약 2,440 MB
남은 시간만큼 한 번   VU 당  1회   2만 VU ->  2만 회   약 54 MB
```

**in-flight 버퍼는 원인이 아니다.** VU 가 초당 333개 생기고 응답이 약 600ms 이므로 어느 순간에도
in-flight 는 약 200건이고 22 MB 급이다.

**그 위에 오류 응답이 얹힌다.** k6 는 오류 경로가 늘면 더 쓴다
(freshmarket 선착순 쿠폰 시험의 실측이다).

```
램프 끝      5,227 MB   67%
회차 끝      7,667 MB   99%
+ 오류 응답   MemTotal 7,776 MiB 초과   죽는다
```

**그래서 정상 회차는 간신히 넘고 오류가 많은 회차는 OOM 이다.** 2026-09-27 회차는 열두 번 중
열한 번 죽었고 살아남은 하나도 임계 셋을 깬 회차였다.

**`m7i.xlarge`(16 GB)를 고른 근거가 5,076 MiB 였는데 그 값으로 8 GB 도 들어간다고 판단한 것이
이 사고의 뿌리다.** 램프 끝 값으로 회차 전체를 판단했다. **다음에 인스턴스를 고를 때는 회차가
끝날 때까지의 최고점으로 정한다.** 시연 한 번을 날리는 값이 인스턴스 차액보다 크다.

**CPU 는 실측하지 못했다.** 목 서버가 먼저 막혀 k6 가 한계까지 안 갔다.
첫 실행에서 아래 셋을 보고 다음 회차에 조정한다.

| 확인 | 어긋나면 |
|---|---|
| 램프 끝에 `20000/20000 VUs` 에 도달했는가 | VU 생성이 CPU 를 못 따라갔다. `m7i.2xlarge` |
| `dropped_iterations == 0` 인가 | 부하를 다 못 보냈다. VU 상한이나 인스턴스를 올린다 |
| 연결 실패가 0 인가 | 요청이 앱까지 닿지 못했다. ALB 연결 한도, 포트 고갈, accept 큐 |

**시나리오와 토큰과 씨딩은 백엔드 저장소가 갖는다** (`lc-backend/loadtest/`).
API 계약과 스키마에 붙어 있어 코드와 함께 바뀌기 때문이다.
이 저장소는 그것을 돌릴 환경만 갖는다.

**토큰을 `SharedArray` 로 넣어야 한다.** 1인 1매라 VU 마다 다른 회원의 JWT 가 필요한데,
평범하게 `open()` 으로 읽으면 VU 마다 배열 전체가 복제된다. 2만 개면 VU 당 16 MB 라
어떤 인스턴스로도 감당하지 못한다. 위 실측치는 `SharedArray` 를 쓴 값이다.

### 커널 값은 user-data 가 올린다

2만 연결을 짧은 창에 열고 닫으므로 기본값으로는 임시 포트와 파일 디스크립터가 먼저 마른다.
`ip_local_port_range`, `tcp_tw_reuse`, `nofile 250000` 을 부팅 때 건다.

**k6 는 컨테이너로 안 돌린다.** user-data 가 apt 로 직접 깐다. 2만 연결을 만드는 것이 일이라
호스트의 `nofile` 과 포트 범위를 그대로 써야 하는데, 컨테이너로 두면 위 설정이 안 먹어
`--ulimit` 와 `--network host` 를 또 맞춰야 하고 네트워크 네임스페이스가 한 겹 더 낀다.

### 시나리오와 토큰은 부팅 때 준비된다

`user_data` 가 `lc-backend` 의 `loadtest/` 를 받고 토큰을 찍어 둔다.
**레포가 public 이라 자격증명 없이 클론한다.** SSM 에서 읽는 것은 `jwt-signing-key` 하나다.

```
/opt/loadtest/
├── lc-backend/loadtest/    시나리오 (k6 스크립트, mint-tokens.py)
│   └── tokens.csv          토큰 2만 장
├── refresh.sh              다시 받고 다시 찍는다
├── mint.out                관리자 토큰 (0600)
├── k6-version.txt          이 회차에 쓴 k6 버전
└── env                     BASE_URL=http://<alb-dns>
```

**시험 직전에 `refresh.sh` 를 한 번 돌려라.**

```bash
sudo /opt/loadtest/refresh.sh
```

토큰이 6시간짜리다 (`mint-tokens.py` 의 `VALIDITY_SECONDS`). 인스턴스를 아침에 띄우고
오후에 시험하면 전부 만료된 채로 시작하고, **401 이 쏟아지는 모양이 앱 장애로 보인다.**

### 돌린다

```bash
cd /opt/loadtest/lc-backend/loadtest
set -a; source /opt/loadtest/env; set +a
k6 run -o experimental-prometheus-rw -e BASE_URL="$BASE_URL" <시나리오>.js
```

`set -a` 로 감싸는 것은 `K6_PROMETHEUS_RW_*` 가 환경 변수로 나가야 k6 가 읽기 때문이다.

**출력 이름이 `experimental-prometheus-rw` 다.** 1.7.1 기준이고 `prometheus-rw` 는 없다.
버전을 올릴 때 이 이름이 바뀔 수 있으니 `k6 run -o bogus x.js` 로 목록을 먼저 본다.

### Grafana 에서 본다

Grafana 의 **부하 시험** 대시보드다. 도는 중에 실시간으로 보인다.

**이 화면만 보면 안 된다.** 같은 시간대로 **애플리케이션 서버 자원**, **RDB**, **인메모리 DB** 를 함께 열어야
p99 가 튄 이유를 읽을 수 있다. 부하 시험에서 알고 싶은 것은 지연 그 자체가 아니라
그것이 튈 때 힙과 커넥션 풀과 락 대기가 무엇을 하고 있었나이기 때문이다.

지표 이름은 k6 1.7.1 로 실제 확인했다. 트렌드는 **초 단위**다 (요약 출력의 ms 와 다르다).
`dropped_iterations` 하나만 확인하지 못했다. 드롭이 있을 때만 나오는 값이라 확인 회차에서 안 났다.

CSV 도 함께 남기려면 `--out csv=result.csv` 를 붙인다. 둘 다 된다.

### 함께 뽑는 대시보드

```bash
./scripts/loadtest-snapshot.sh --label v4-1차 --minutes 5
```

**수치만 남기면 그림은 되살릴 수 없다.** Prometheus 는 모니터링 인스턴스의 도커 볼륨에 담기고
밖으로 내보내는 설정이 없어서, `destroy.sh` 가 그 볼륨을 지우면 그 회차의 대시보드는 영영 없다.
**2026-09-30 장애 회차가 그렇게 잃었다.**

대시보드 다섯 장을 `loadtest-runs/<시각>_<이름>/grafana/` 에 넣는다. **`destroy.sh` 는 그다음이다.**
최근 6시간 안에 뽑은 것이 없으면 `destroy.sh` 가 알려 준다.

대시보드 그림은 **로컬 Docker 의 브라우저가 그린다**(lc-infra #284). 스크립트가 `scripts/diag-capture` 이미지를 짓고,
그 안의 `dashboards.py` 가 SSM 터널로 그라파나를 키오스크 모드로 열어 대시보드마다 한 장씩 차례로 찍는다.
모니터링 서버는 패널의 질의에만 답한다. 예전에는 그라파나 렌더 API 로 모니터링 서버의 `renderer` 가 그렸는데,
렌더링 동안 그 서버(t4g.small)의 1분 부하가 8 을 넘고 남은 메모리가 바닥나 캡처가 실패하거나 터널과 SSM 이
멈췄다(#83, #284). 그래서 이 Mac 에 Docker 가 떠 있어야 한다. 렌더 API 를 부르는 곳이 없어져 `renderer` 컨테이너는 뺐다.

`meta.json` 에 커밋 SHA, 인스턴스 타입, ASG 대수를 함께 적는다. 회차를 비교할 때
무엇이 달라서 숫자가 다른지 읽으려면 이것이 있어야 한다.

**그림이 아니라 데이터를 남기는 이유가 있다.**

그라파나 스냅샷은 `grafana-data` 도커 볼륨에 저장된다. destroy 하면 함께 사라지는데
이 프로젝트는 재구축을 반복하므로 회차 기록으로 못 쓴다. PNG 는 로컬 브라우저로 그린다. 모니터링 박스는 관측 스택으로 2 GB 를 이미 쓰고 있어
헤드리스 크로미움을 돌릴 자리가 없다(#284).

데이터로 남기면 destroy 해도 남고, 대시보드 JSON 이 Git 에 있으므로 같은 그림을 언제든
다시 만들 수 있다. **Prometheus 보존이 15일이라 그 전에 내려야 한다.**

화면으로 볼 때는 SSM 포트 포워딩으로 터널을 열고 `localhost:3000` 에서 캡처한다.
모니터링이 사설 서브넷이라 웹 주소로는 못 본다 (2026-09-23).

```
aws ssm start-session --target <monitoring-id> \
  --document-name AWS-StartPortForwardingSession \
  --parameters '{"portNumber":["3000"],"localPortNumber":["3000"]}'
```
`loadtest-runs/` 는 gitignore 대상이다. 보관할 회차만 골라 문서에 붙인다.

**k6 버전을 회차 기록에 함께 적어라.** 아래 메모리 실측이 1.7.1 기준이고 apt 는 최신을 깐다.

## 기본 세계와 기본 계정

lc-backend 의 기본 세계(`db/base`, lc-backend #741)는 기본 계정과 시나리오 데이터를 마이그레이션으로 넣는다. 점주 500명과 가게가 강남구에 있고 강남역, 역삼역, 선릉역 둘레에 각 100개, 역마다 진행 중 캠페인 70개다 (lc-backend #858). 인프라는 스위치와 기준일, 비밀번호 해시만 넘긴다 (lc-infra #29).

| 파라미터 | 운영 | 개발 | 값 |
|---|---|---|---|
| 스위치 | `/lunchcatch/base-enabled` | `/lunchcatch/dev/base-enabled` | `true` 면 넣는다. 없거나 다른 값이면 넣지 않는다. `apply.sh` 가 운영에 `false` 로 만든다 |
| 기준일 | `/lunchcatch/base-date` | `/lunchcatch/dev/base-date` | `YYYY-MM-DD`. 없으면 앱이 도는 날(KST)이다 |
| 비밀번호 | `/lunchcatch/account-<계정>-password` | `/lunchcatch/dev/account-<계정>-password` | 사람이 로그인에 쓰는 평문. SecureString |
| 해시 | `...-password-hash` | `...-password-hash` | 위 평문의 BCrypt 해시. 서버가 `.env` 로 앱에 넘긴다 |

계정은 `superadmin`, `demo-admin`, `demo-owner`(시연 점주), `scenario`(시나리오 점주와 관리자) 넷이다. 비밀번호는 `scripts/account-passwords.sh` 가 없을 때만 무작위로 만든다. 운영은 `apply.sh`, 개발은 `dev-up.sh` 가 부른다.

```bash
aws ssm get-parameter --name /lunchcatch/account-demo-owner-password --with-decryption --query Parameter.Value --output text
```

**켜면 한 번만 돈다.** 버전 마이그레이션이라 그 DB 에 한 번 들어가면 다시 돌지 않는다. 날짜도 그때의 기준일로 고정된다. 다른 날 기준으로 다시 넣으려면 아래 정리를 돌리고 다시 배포한다.

**기준일은 모든 환경에서 비워 둔다 (2026-10-23 결정).** 비우면 켠 날(KST) 기준으로 들어가고, 그 뒤로는 날마다 00:00 배치가 그날 예산, 후보, 쿠폰을 만든다. 개발과 운영이 같은 방식이어야 한다. 처음에 운영을 시연일(`2026-10-28`)로 고정했더니 기본 세계가 그날까지의 배치를 성공으로 넣어 두어 그 사이 배치가 건너뛰고 피드가 비었다.

```bash
aws ssm put-parameter --name /lunchcatch/base-enabled --value true --type String --overwrite
aws ssm delete-parameter --name /lunchcatch/base-date     # 넣어 두었다면 지운다
./scripts/deploy.sh <main 의 SHA>     # 서버가 refresh-env 로 새 값을 읽고 다시 뜬다
```

**시연 층(`R__demo.sql`)은 기준일이 바뀌면 다시 돈다.** 기준일을 비우면 날짜가 바뀐 뒤 앱이 다시 뜰 때마다 시연 계정의 데이터를 그날 기준으로 되돌린다. 계정 행과 비밀번호는 그대로다.

**기본 세계 파일(V2 ~ V8)을 고친 코드로 올릴 때는 먼저 정리한다 (lc-backend #858).** 이미 적용된 V 파일의 체크섬이 어긋나 새 코드가 뜨지 못한다. 정리는 계정(관리자, 점주, 회원)을 남기고 기본 세계와 시연 층의 나머지 행과 이력을 지운다. 그다음 새 코드를 배포하면 그날 기준으로 다시 들어간다.

```bash
./scripts/reset-base-world.sh dev  <lc-backend>/scripts/reset_base_world.sql   # 개발. 그다음 develop 배포
./scripts/reset-base-world.sh prod <lc-backend>/scripts/reset_base_world.sql   # 운영. prod 를 입력해 확인한다. 그다음 릴리스 배포
```

정리 SQL 은 배포할 코드와 같은 커밋의 것을 쓴다. 정리 전에 새 코드가 먼저 배포되면 체크섬이 어긋나 새 앱이 뜨지 못한다. 개발은 무중단 배포라 돌던 앱이 그대로 남으므로, 정리한 뒤 그 배포를 다시 돌리면 된다.

**기본 세계 번호를 차지한 실제 행은 옮긴다 (lc-backend #879).** 기본 세계를 키우는 사이 실제로 등록된 가게와 그 메뉴, 이미지, 영업시간이 자동 증가로 새 기본 세계가 쓸 번호(1,000만 대역)를 받은 경우가 있다. 개발의 가게 `10000301` 이 그랬다. 정리는 이런 행을 지우지 않고 번호에 4,000만을 더해 5,000만 대역으로 옮긴다. 캠페인, 쿠폰, 결제, 리포트, 환불, 포인트 원장은 옮기지 않으며, 이 표에 그런 행이 있으면 아무것도 지우기 전에 오류로 멈춘다. 그때는 그 행을 먼저 따로 옮긴다.

**정리로 함께 지워지는 실제 데이터가 있다.** 날짜로만 묶인 전체 분석 표 5개(퍼널, 정산, 가게, 회원, 세그먼트)와 배치 실행 기록의 최근 61일, 실제 회원이 기본 세계와 시연 캠페인에 남긴 쿠폰, 찜, 노출, 스와이프다. 기본 세계가 분석 표와 배치 기록을 다시 채운다.

**템플릿과 포스터는 반복 마이그레이션(`R__templates_posters.sql`)이 넣는다.** 파일이 바뀌면 다시 돌아 기본 세계와 시연 캠페인 7개의 포스터만 다시 만든다. 팀원이 만든 템플릿과 실제 캠페인의 포스터는 건드리지 않는다.

**이미 있는 계정은 건너뛴다.** 예전 `seed-admin.sh` 가 넣은 `superadmin` 이 그렇다. 새 값으로 맞추는 법은 아래 "첫 최고 관리자" 에 있다.

**사진은 미리 올려 둔다.** 기본 세계 사진(`world/stores/...` 가게 로고, 매장, 메뉴 사진과 `world/campaigns/<캠페인>/poster.jpg` 포스터)과 시연 층 사진(`demo/...`)은 개발과 운영 미디어 버킷에 같은 키로 있다(lc-infra #29 댓글에 출처와 만드는 법). 포스터는 지금 임시 이미지이고, 프론트가 만든 포스터와 로고를 받으면 같은 키에 덮어쓴다 (lc-backend #886).

**운영을 destroy 하면 DB 와 미디어가 모두 지워진다.** `destroy.sh` 는 RDS 를 최종 스냅샷 없이 지우고 미디어 버킷을 내용째 지운다. 다시 세웠을 때 돌아오는 것과 돌아오지 않는 것은 이렇다.

| 무엇 | 다시 세우면 |
|---|---|
| 기본 세계와 시연 층(가게, 메뉴 이름, 전단지 템플릿 10종, 포스터 행) | 앱이 처음 뜰 때 V2 ~ V8 과 반복 마이그레이션이 그날 기준으로 다시 넣는다 |
| 기본 계정 비밀번호 | SSM 에 남아 그대로 쓴다 |
| 운영에서 직접 만든 템플릿, 캠페인, 포스터, 실제 가입자 | 돌아오지 않는다. 남겨야 하면 destroy 전에 RDS 스냅샷을 손으로 뜬다 |
| 미디어 사진 | 돌아오지 않는다. 아래로 개발 버킷에서 복사한다 |

다시 세운 뒤 기본 세계와 시연 사진을 개발 버킷에서 복사하고 CDN 캐시를 비운다. 개발 버킷의 팀원 업로드(`stores/`, `campaigns/`)와 지운 시드 사진(`seed/`)은 복사하지 않는다.

```bash
export AWS_PROFILE=lunchcatch
aws s3 sync s3://lunchcatch-dev-media/world/ s3://lunchcatch-media/world/ --cache-control "public, max-age=86400"
aws s3 sync s3://lunchcatch-dev-media/demo/  s3://lunchcatch-media/demo/  --cache-control "public, max-age=86400"
dist=$(aws cloudfront list-distributions --query "DistributionList.Items[?Aliases.Items[0]=='cdn.lunchcatch.com'].Id" --output text)
aws cloudfront create-invalidation --distribution-id "$dist" --paths "/world/*" "/demo/*"
```

복사한 뒤 개수를 맞춰 본다. 두 버킷의 `world/`, `demo/` 개수가 같아야 한다.

```bash
for b in lunchcatch-dev-media lunchcatch-media; do
  echo "$b world $(aws s3 ls s3://$b/world/ --recursive | wc -l) demo $(aws s3 ls s3://$b/demo/ --recursive | wc -l)"
done
```

## 첫 최고 관리자

관리자는 최고 관리자(SUPER_ADMIN)가 `POST /v1/admin/admins` 로 발급한다. 첫 `superadmin` 은 기본 세계가 넣는다(위 "기본 세계와 기본 계정"). 빈 DB 로 다시 세우면 앱이 기동하며 SSM `account-superadmin-password-hash` 로 넣는다.

**이미 있는 superadmin 은 기본 세계가 건너뛴다.** 예전 `seed-admin.sh` 가 넣은 행이 그렇다. 그때는 아래로 비밀번호를 SSM 값에 맞춘다. 비밀번호를 바꿀 때도 같다. 관리자 비밀번호를 바꾸는 API 는 없다.

```bash
./scripts/superadmin-password.sh prod    # 배치 서버에서 RDS 의 superadmin 을 고친다
./scripts/superadmin-password.sh dev     # 개발 서버 MySQL 에서 고친다
```

바꾸기 전에 SSM 의 평문과 해시를 함께 바꾼다. 해시는 `htpasswd -nbBC 10 "" '<비밀번호>' | tr -d ':\n' | sed 's/^\$2y\$/$2a$/'` 로 만든다. 스크립트는 토큰 발급 세대를 올려 이전 비밀번호로 받은 관리자 토큰을 끊는다.

## 전부 지운다

오래 안 쓸 때 쓴다.

```bash
./scripts/destroy.sh            # 계정 ID 를 직접 입력해야 진행된다
./scripts/destroy.sh --yes      # 확인을 건너뛴다. 터미널이 없을 때만 쓴다
```

`terraform destroy` 만으로는 되지 않는다. 두 겹이 막는다.

| 막는 것 | 어디서 거부되나 |
|---|---|
| `envs/prod` 의 `terraform_data.destroy_guard` (`prevent_destroy`) | Terraform 이 plan 단계에서 destroy 전체를 |
| `deletion_protection` 변수 하나 (기본 `true`) | AWS 가 API 호출을. RDS 와 ALB 삭제 보호, RDS 최종 스냅샷, 모니터링 종료 보호와 볼륨 보존, 비어 있지 않은 S3 와 ECR |

`prevent_destroy` 는 변수로 바꿀 수 없어 모듈 안에 두면 부하 시험 환경까지 묶인다. 그래서 모듈 안의 리소스에는 AWS 쪽 보호만 걸고, plan 단계 가드는 운영 루트에 하나만 둔다.

그래서 스크립트가 **`-var deletion_protection=false` 로 apply 를 한 번 돌리고, 가드를 상태에서 뺀 뒤에야** destroy 한다. 삭제 보호는 변수만 바꿔서는 안 꺼지고 AWS 에 반영되어야 한다.

코드는 고치지 않는다. 가드는 `terraform state rm` 으로 상태에서만 빼고, 다음 apply 가 변수 기본값으로 보호를 되살리고 가드를 다시 만든다. 중간에 실패해도 되돌릴 파일이 없다.

**모니터링 루트 볼륨은 보호가 켜진 동안 인스턴스와 함께 지워지지 않는다.** 관측 데이터를 지키려는 설정이다. 위 apply 가 이것도 끄므로 보통은 남지 않지만, 남은 볼륨은 스크립트가 따로 찾아 지운다.

남는 것들은 정상이다.

- **`bootstrap/` 이 갖는 것 전부.** tfstate 버킷과 **SecureString 시크릿**이다. 대상이 아니라 그대로 살아남는다
- **KMS 키 3개** (`aws/ebs`, `aws/rds`, `aws/ssm`). AWS 관리형이라 무료이고 삭제할 수 없다
- **IAM 역할이 0 이 아니면** Terraform 밖에서 만든 것이다. 콘솔 활동의 잔재일 수 있다

**시크릿을 남기는 것이 의도다.** SSM 표준 파라미터는 무료라 지워도 아끼는 것이 없는데, 지우면 재구축 때 전부를 손으로 다시 넣어야 한다. 그래서 Terraform 밖에 둔다. 파괴하고 다시 올려도 **비밀 재입력이 없다.**

마지막에 `terraform state` 가 아니라 **AWS 에 직접 조회해** 잔여를 센다. 상태와 실제가 어긋날 수 있다.

### destroy 가 중간에 실패했다면

**다시 돌리기 전에 무엇이 남았는지부터 센다.** 앞의 apply 때문이다. 상태가 이미 비어 있으면 그 apply 는 가드를 반영하는 대신 **전부를 새로 만든다.** 뒤이은 destroy 가 방금 만든 것을 도로 지우므로 결과는 같지만, RDS 와 캐시 생성이 각각 10분대라 왕복에 30분 넘게 걸리고 그동안 과금된다.

```bash
aws ec2 describe-instances --filters Name=instance-state-name,Values=running,pending \
  --query 'length(Reservations[].Instances[])' --output text
aws rds describe-db-instances --query 'length(DBInstances)' --output text
aws elasticache describe-replication-groups --query 'length(ReplicationGroups)' --output text
aws ec2 describe-vpcs --filters Name=isDefault,Values=false --query 'length(Vpcs)' --output text
```

넷이 모두 0 이면 비싼 자원은 이미 다 지워진 것이다. 그때도 셋이 남는다. **상태 밖의 CloudFront 배포와 고아 EBS 볼륨과 상태 파일의 유령 항목이다.** 아래 순서로 그것만 손으로 치운다.

**`OriginAccessControlInUse` 로 끝났다면 상태 밖에 배포가 남은 것이다.** OAC 자체는 죄가 없다. CloudFront 배포 하나가 그것을 물고 있어서 삭제가 409 로 막힌다. 그 배포는 Terraform 이 모르는 자원이라 `terraform state list` 에 안 나오고, 그래서 destroy 를 아무리 다시 돌려도 사라지지 않는다.

**강제 종료된 apply 가 이것을 만든다.** apply 가 `SIGKILL` 로 죽으면 Terraform 은 방금 만든 자원을 상태 파일에 못 적는다. AWS 에는 있고 상태에는 없는 자원이 그렇게 생긴다. `Ctrl+C` 는 다르다. Terraform 이 받아서 하던 작업을 마치고 상태를 쓰고 끝낸다. **그래서 apply 를 멈출 때는 `kill -9` 를 쓰지 않는다.**

배포를 먼저 지워야 OAC 가 풀린다. 비활성화하고 전파를 기다린 뒤 지우는 순서이고, 전파에 5분에서 15분이 걸린다.

```bash
aws cloudfront list-distributions \
  --query 'DistributionList.Items[].{Id:Id,Comment:Comment,Enabled:Enabled}' --output table

aws cloudfront get-distribution-config --id <배포ID> > cf.json
python3 -c "import json;d=json.load(open('cf.json'))['DistributionConfig'];d['Enabled']=False;json.dump(d,open('cf-off.json','w'))"
aws cloudfront update-distribution --id <배포ID> \
  --distribution-config file://cf-off.json --if-match <ETag>

# Status 가 Deployed 로 돌아올 때까지 기다린 뒤에 지운다
aws cloudfront delete-distribution --id <배포ID> --if-match <새 ETag>
aws cloudfront delete-origin-access-control --id <OAC ID> --if-match <ETag>
```

**고아 EBS 볼륨도 남는다.** 스크립트의 마지막 단계가 그것을 지우는데, destroy 가 실패하면 `set -e` 가 거기 도달하기 전에 멈춘다. 손으로 지운다.

```bash
aws ec2 describe-volumes --filters Name=status,Values=available \
  --query 'Volumes[].VolumeId' --output text | xargs -n1 aws ec2 delete-volume --volume-id
```

**정리가 끝나면 상태에 남은 유령을 뺀다.** 실패한 자원은 AWS 에서 사라진 뒤에도 상태 파일에 남는다.

```bash
terraform state list                 # 비어 있어야 한다
terraform state rm <주소>            # 남아 있으면 뺀다
```
