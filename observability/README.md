# 관측 스택

모니터링 인스턴스에서 도는 것들이다. Terraform 이 기계를 만들고 여기가 그 위에서 무엇을 돌릴지 정한다.

## 왜 Terraform 이 아닌가

알람 임계값은 부하 시험 후에 여러 번 고칠 값이다. Terraform 에 넣으면 한 줄 고칠 때마다 `apply` 를 해야 한다.

`INF-32` 가 "알람 규칙과 설정을 Git 으로 관리하고 읽기 전용 마운트" 로, `OPS-2-18` 이 "설정을 Git 으로 변경 후 reload 로 반영되고 인스턴스 재생성 후에도 유지되는가" 로 이 분리를 요구한다.

```
설정 커밋  ->  인스턴스에서 git pull  ->  해당 컨테이너 재시작
```

**`reload` 만으로는 반영되지 않는다.** 설정 파일을 파일 단위로 바인드 마운트하는데, `git pull` 은 파일을 제자리에서 고치지 않고 새 파일로 갈아치운다. 컨테이너는 옛 파일을 계속 들고 있어 `POST /-/reload` 가 200 을 돌려주면서도 내용은 그대로다.

실제로 그렇게 놓쳤다. `rules.yml` 의 CPU 크레딧 알람을 고치고 reload 했는데 Prometheus 는 몇십 분 동안 옛 표현식을 평가하고 있었다. `curl` 의 응답 코드만 보면 성공으로 보인다.

```bash
cd /opt/lunchcatch/infra && git pull --ff-only
cd observability && docker compose restart prometheus       # 규칙과 스크레이프 설정
docker compose up -d --force-recreate cloudwatch-exporter   # 익스포터 설정
docker compose up -d --force-recreate grafana               # 대시보드 공급 설정과 환경 변수(홈 대시보드 같은 것)
```

반영됐는지는 파일이 아니라 **프로세스에 물어본다.**

```bash
curl -s localhost:9090/api/v1/rules | grep -o '"query":"[^"]*"'
```

## 포트

문서에 없어 여기서 정한다. 보안 그룹이 이 값을 참조한다.

| 프로세스 | 포트 | 어디서 도나 |
|---|---|---|
| Prometheus | 9090 | 모니터링 |
| Grafana | 3000 | 모니터링 |
| Loki | 3100 | 모니터링 |
| Pyroscope | 4040 | 모니터링(부하 시험 환경만) |
| Tempo | 3200(조회), 4317(스팬 받기) | 모니터링(부하 시험 환경과 운영) |
| Alertmanager | 9093 | 모니터링 |
| mysqld_exporter | 9104 | 모니터링 |
| redis_exporter | 9121 | 모니터링 |
| cloudwatch_exporter | 9106 | 모니터링 |
| **node_exporter** | **9100** | **모든 인스턴스** |
| **cAdvisor** | **8082** | **모든 인스턴스** |
| Alloy | 12345 | 모든 인스턴스 |

Alloy 는 로그를 **밀어 넣는다**. 지표 스크랩과 방향이 반대라 `SG-mon` 에 3100 인바운드가 필요하다.

**cAdvisor 기본값은 8080 인데 앱과 겹쳐 8082 로 옮겼다.**

앞의 일곱은 모니터링 인스턴스 안에서만 오가므로 보안 그룹을 열지 않는다. `node_exporter` 와 `cAdvisor` 는 API 서버와 배치 서버에도 떠서 모니터링이 긁어야 하므로 `SG-app` 과 `SG-batch` 에 규칙이 필요하다.

## 화면 보는 법

경로가 둘이다. 도메인이 없으면 첫 번째뿐이다.

### SSM 포트 포워딩 (도메인 없을 때)

Grafana 의 3000 은 인터넷에 열지 않는다.

```bash
aws ssm start-session --target <instance-id> \
  --document-name AWS-StartPortForwardingSession \
  --parameters '{"portNumber":["3000"],"localPortNumber":["3000"]}'
```

인스턴스 ID 는 태그로 찾는다.

```bash
aws ec2 describe-instances \
  --filters "Name=tag:Role,Values=monitoring" "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].InstanceId' --output text
```

Prometheus(9090)나 Alertmanager(9093)도 `portNumber` 만 바꾸면 같은 방식으로 본다.

### 브라우저 (도메인 없이, 임시)

DuckDNS 이름 하나로 진짜 HTTPS 를 쓴다. ALB 와 ACM 을 거치지 않고 Caddy 가 직접 인증서를 받는다.
도메인을 사기 전까지의 임시 구성이다.

```
팀원 -> https://<이름>.duckdns.org -> Caddy (basic_auth) -> grafana:3000
```

`basic_auth` 가 인증 전 요청을 끊는다. Grafana 의 로그인 이전 단계 취약점이 나와도 이 문을 통과하지 못한다.
Grafana 의 3000 은 루프백에만 묶여 있어 밖에서 직접 닿을 수 없다.

**여는 순서**

```bash
# 1. duckdns.org 에서 서브도메인을 만든다. IP 는 인스턴스가 스스로 채운다.
#    화면 위쪽의 token 을 복사해 SSM 에 넣는다.
aws ssm put-parameter --name /lunchcatch/duckdns-token \
  --type SecureString --value '<토큰>' --region ap-northeast-2

# 2. basic auth 해시를 만들고 시크릿 둘을 넣는다.
docker run --rm caddy caddy hash-password --plaintext '<팀 공용 비밀번호>'

aws ssm put-parameter --name /lunchcatch/caddy-basic-auth-hash \
  --type SecureString --value '<위 해시>' --region ap-northeast-2
aws ssm put-parameter --name /lunchcatch/grafana-admin-password \
  --type SecureString --value '<Grafana admin 비밀번호>' --region ap-northeast-2

# 3. tfvars 에 호스트명을 넣고 apply 한다. EIP 가 생긴다.
#      duckdns_hostname = "<이름>.duckdns.org"
terraform apply
terraform output monitoring_public_ip

# 4. 최초 부팅이면 아무것도 안 해도 된다. 인스턴스가 뜨면서 스스로 등록한다.
#    이미 떠 있는 인스턴스에 적용하는 경우에만 아래를 돌린다.
cd /opt/lunchcatch/infra && git pull --ff-only
sudo /usr/local/bin/lunchcatch-refresh-monitoring-env
cd observability && docker compose up -d

# 5. 확인
dig +short A <이름>.duckdns.org
```

**DuckDNS 갱신은 인스턴스가 직접 한다.** `refresh-monitoring-env` 가 Caddy 를 띄우기 전에
`ip=` 를 비운 채로 DuckDNS 업데이트 API 를 호출하면, DuckDNS 가 호출한 쪽의 출발지 IP 를 기록한다.
EIP 값을 어디에도 넘겨줄 필요가 없고, 재구축으로 IP 가 바뀌어도 손댈 일이 없다.

순서 문제도 여기서 사라진다. 갱신이 Caddy 기동보다 먼저라 인증서가 첫 시도에 나온다.

토큰을 안 넣으면 갱신을 건너뛰고 진행한다. 그때는 DuckDNS 화면에서 손으로 맞춰야 하고,
맞추기 전에 Caddy 가 뜨면 발급이 실패한다. 실패해도 재시도하므로 고친 뒤
`docker compose restart caddy` 로 즉시 다시 시키면 된다.

**시크릿 둘은 필수다.** 하나라도 비면 `refresh-monitoring-env` 가 멈춘다.
인증 없이 인터넷에 열리는 상태를 만들지 않기 위해서다.

**인증서 볼륨을 지우지 않는다.** `caddy-data` 에 발급받은 인증서가 있다.
지우면 재기동마다 새로 받게 되고 Let's Encrypt 는 도메인당 주 5회 제한이 있어 금방 막힌다.

```bash
docker compose logs caddy | tail -20      # 발급이 됐는지 확인
```

**80 은 전체 공개다.** Let's Encrypt 검증이 전 세계 여러 IP 에서 와서 좁힐 수 없다.
챌린지 응답과 443 리다이렉트만 하고 Grafana 로 넘기지 않는다.
443 은 `grafana_https_allowed_cidrs` 로 좁힐 수 있다. 기본값은 전체 공개이며 `basic_auth` 가 문을 지킨다.

**도메인이 생기면** `duckdns_hostname` 을 비우고 `domain_name` 과 `grafana_oidc_client_id` 를 채운다.
Caddy 와 EIP 가 사라지고 ALB 경로로 넘어간다. 그때는 Google 로그인이라 공용 비밀번호가 필요 없다.

### 브라우저 (도메인이 있을 때)

`https://grafana.<도메인>` 이다. ALB 가 Google 로 인증을 끝낸 뒤에만 뒤로 넘긴다.
Grafana 의 3000 은 여전히 안 열린다. `SG-mon` 에 ALB 출처로만 규칙이 하나 생길 뿐이다.

팀원은 Grafana 계정을 따로 만들지 않는다. ALB 가 넘겨준 이메일로 Viewer 가 자동 생성된다.

여는 순서는 이렇다.

```bash
# 1. Google Cloud Console 에서 OAuth 2.0 클라이언트 ID 를 만든다 (유형: 웹 애플리케이션).
#    승인된 리디렉션 URI 에 아래를 넣는다. ALB 가 고정으로 쓰는 경로다.
#      https://grafana.<도메인>/oauth2/idpresponse

# 2. 클라이언트 보안 비밀번호를 SSM 에 넣는다.
#    apply.sh 의 시크릿 목록에는 없다. 넣으면 Grafana 를 안 쓰는 동안에도 apply 가 막힌다.
aws ssm put-parameter --name /lunchcatch/grafana-oidc-client-secret \
  --type SecureString --value '<client secret>' --region ap-northeast-2

# 3. tfvars 에 클라이언트 ID 와 도메인을 채우고 apply 한다.
#      domain_name            = "api.example.com"
#      grafana_oidc_client_id = "....apps.googleusercontent.com"

# 4. 모니터링 인스턴스에서 .env 를 다시 만들고 Grafana 를 재시작한다.
#    ROOT_URL 과 인증 프록시 설정이 여기서 들어간다.
sudo /usr/local/bin/lunchcatch-refresh-monitoring-env
cd /opt/lunchcatch/infra/observability && docker compose up -d grafana
```

`terraform output grafana_url` 이 주소를 알려준다. 비어 있으면 아직 1~3 단계가 안 끝난 것이다.

#### 이미 떠 있는 모니터링 인스턴스에는 4단계 전에 한 걸음이 더 있다

`refresh-monitoring-env` 는 user-data 가 최초 부팅에 한 번만 설치한다.
모니터링은 EBS 에 관측 데이터가 있어 재생성하지 않으므로 (`INF-24`), 템플릿을 고쳐도 떠 있는 인스턴스의 스크립트는 옛 것이다.
`apply` 는 성공하는데 `.env` 에 `GRAFANA_` 두 줄이 안 들어가고, Grafana 는 인증 프록시가 꺼진 채로 뜬다.
막히지는 않고 팀원이 Grafana 로그인 화면을 보게 되는 형태로 어긋난다.

박스에서 스크립트를 다시 깐다. 템플릿이 쓰는 값은 셋뿐이라 치환으로 끝난다.

```bash
cd /opt/lunchcatch/infra && git pull --ff-only
sed -e 's/${project}/lunchcatch/g' \
    -e 's/${region}/ap-northeast-2/g' \
    -e 's/${db_username}/lunchcatch/g' \
    modules/compute/templates/refresh-monitoring-env.sh.tftpl \
  | sudo tee /usr/local/bin/lunchcatch-refresh-monitoring-env > /dev/null
sudo chmod 755 /usr/local/bin/lunchcatch-refresh-monitoring-env
```

이 템플릿을 고칠 때마다 같은 일이 필요하다. 재구축으로 인스턴스가 새로 뜨는 경우에는 필요 없다.

## 대시보드

`grafana/dashboards/{계층}/*.json` 이 Git 에 있고 프로비저닝으로 올라간다.
화면에서 고친 것은 저장되지 않는다 (`allowUiUpdates: false`). 데이터소스를 코드로 넣은 것과 같은 이유다 (`OPS-2-18`).
대시보드는 계층마다 폴더 하나에 묶는다(lc-infra #169). 디렉터리는 영어이고, 화면의 폴더 이름은 `grafana/provisioning/dashboards/dashboards.yml` 이 디렉터리마다 붙인다. 폴더와 폴더 안의 대시보드는 계층 순서로 둔다. Grafana 는 이름순으로만 놓아, 폴더 이름과 대시보드 제목 앞에 "1." 꼴의 순번을 붙인다. 대시보드가 하나뿐인 폴더는 붙이지 않고, 파일 이름과 uid 에는 붙이지 않는다. 대시보드마다 `lunchcatch` 와 계층 태그(순번을 뺀 폴더 이름)를 달고, 위쪽 링크는 그 태그로 거른 계층마다의 드롭다운 일곱 개다.

| 파일 | 폴더 | 화면 | 무엇을 보나 |
|---|---|---|---|
| `overview/overview.json` | 1. 개요 | 시스템 개요 | 지금 울리는 경보와 선택한 기간에 울린 경보, 로드밸런서가 받은 요청 수, 요청 성공 비율, API 응답 시간 p99, 목표 시간을 가장 못 지킨 API 카드, 도메인 업무 결과, 뒤에서 처리하는 일과 외부 연동, 서버와 DB, 캐시의 여유(누르면 그 영역의 대시보드로 넘어간다). Grafana 의 홈 대시보드다 |
| `service/sli.json` | 2. 서비스 | 1. SLI | ALB 가 잰 요청 수, 성공 비율, 목표 시간 안에 응답한 비율, API(대상 그룹)마다의 두 비율, 5xx 응답 비율과 경보 기준 |
| `service/api.json` | 2. 서비스 | 2. API | ALB 가 잰 API별 요청 수, 5xx, 응답 시간 p99(목표는 점선), ALB 가 직접 낸 5xx, ALB 헬스체크로 본 API 서버 수(대상 그룹 app), 서버 측에서 잰 엔드포인트별 요청 수, 5xx 비율, 처리 시간 p99, 요청 결과별 처리 시간 |
| `service/background.json` | 2. 서비스 | 3. 백그라운드 작업 | 아웃박스 릴레이, 비동기 워커, cron 작업의 발행 지연과 대기 시간과 실행 시간(기준은 점선), 워커별 대기열 사용률, 예약 작업의 실패 로그와 실패한 채 남은 구간, 마지막 성공(기한 대비) |
| `domain/adserving.json` | 3. 도메인 | 1. 광고 서빙 | 노출 유실률, serve 기록 읽기와 쓰기 실패, 정산하지 못하고 남은 노출 수, 피드 요청당 카드 수, 노출이 과금된 비율, 무효 노출 수, 노출 저장과 정산, 피드 후보에서 빠진 캠페인 수, 캐시 장애로 피드 규칙을 건너뛴 횟수, 피드 캐시 히트율, 서빙 로그 유실률, 경고와 오류 로그 |
| `domain/billing.json` | 3. 도메인 | 2. 정산 | 결제 승인, 재조회, 웹훅, PG 대사, 노출 차감 |
| `domain/analytics.json` | 3. 도메인 | 3. 분석 | 일 집계, 정합성, 퍼널 이벤트 |
| `runtime/app-jvm.json` | 4. 런타임 | 애플리케이션 서버 자원 | 첫 행에 톰캣 스레드와 기다리는 요청, DB 커넥션 풀, CPU, GC 뒤에 남은 힙, GC 멈춤. 아래에 커넥션 얻기와 트랜잭션 시간, 힙과 힙 밖 메모리, 열린 파일, 모든 스레드. 서버 종류(`job`)를 고른다 |
| `dependency/rdb.json` | 5. 의존 시스템 | 1. RDB | MySQL(RDS)의 CPU, 연결 수, 거절한 연결 수, 느린 쿼리, 쿼리, 행 잠금 대기, 여유 메모리, 남은 저장 공간 |
| `dependency/in-memory-db.json` | 5. 의존 시스템 | 2. 인메모리 DB | Valkey(ElastiCache)의 명령 지연, 엔진 CPU, 메모리, 메모리가 차서 거절한 쓰기, 명령 수, 연결 수. 캐시 히트율은 그 캐시를 쓰는 도메인 대시보드가 갖는다 |
| `dependency/external.json` | 5. 의존 시스템 | 3. 외부 연동 | 외부 HTTP 호출과 AWS SDK 호출의 호출 수, 실패율, p99 |
| `infra/hosts.json` | 6. 인프라 | 1. 호스트 | 기계마다 CPU, 메모리, 코어당 부하, 디스크, 빌려 쓴 CPU 크레딧, 컨테이너별 CPU 와 메모리, 컨테이너 재시작 |
| `infra/monitoring.json` | 6. 인프라 | 2. 모니터링 상태 | API 서버와 배치 서버의 지표 수집 시간과 수집 실패 횟수, 모니터링 구성 요소(Prometheus, Alertmanager, Loki, Alloy, 익스포터)의 수집 상태, 규칙 평가 실패 |
| `test/loadtest.json` | 7. 테스트 | 부하 시험 | k6 가 보낸 것과 목표 부하를 다 보냈는지 |

**모든 대시보드에 배포 주석을 건다.** 앱과 배치 프로세스가 뜬 시각에 세로 선을 긋고, 앱 지표의 `version` 꼬리표(배포가 넘기는 `APP_VERSION`)를 적는다. 배포 직후 지표가 바뀌었는지 그 선과 견준다. `version` 꼬리표는 lc-backend 가 지표에 다는 것이라(`management.metrics.tags.version`), 그 설정이 든 이미지부터 버전이 찍힌다. 그 전 이미지는 기동 시각만 찍히고 버전이 빈다.

**임계값이 있는 패널에는 선을 그어 두었다.** `rules.yml` 의 값과 같은 값이다.
디스크 80%, Hikari 대기 9, 컨테이너 재기동 3회,
5xx 비율의 1시간 전의 2배, 배치 서버 2대, GC 뒤에 남은 힙 70%, Valkey 메모리 상한의 70%, 노출과 서빙 로그 유실률 1%, 분석의 밀린 날짜 3일,
기계 메모리 90%, RDS CPU 90%, MySQL 연결 상한의 90%, RDS 여유 메모리 64MiB, RDS 남은 저장 공간 2GiB 다.
경보가 0 보다 크면 울리는 값(OOM 거절, 커넥션 시간 제한, 실행 실패 같은 것)은 선을 긋지 않고 0 이 정상이라고 패널 설명에 적는다.
**API 의 응답 시간은 ALB 가 잰 값으로 판정한다.** 앱이 잰 시간은 톰캣 대기열에서 기다린 시간이 빠져 서버가 밀릴수록 짧게 나온다. 그래서 SLI, 경보, 목표 점선이 있는 패널은 ALB 값만 쓰고, 기준을 넘은 API 는 트레이스로 원인을 본다. ALB 는 경로로 가르지 못해 API 마다 대상 그룹을 두고, 대상 그룹이 없는 엔드포인트를 좁혀 볼 때만 앱 값을 쓴다. 그런 패널은 제목에 `(서버 측)` 을 붙이고, 판정에 쓰지 않는다는 것과 빠지는 구간을 설명에 적는다. 기준선은 긋지 않는다.
**ALB 지표는 로드밸런서 전체 시계열과 대상 그룹 시계열이 같은 이름으로 들어온다.** 로드밸런서 전체 값은 `target_group=""` 로 골라 읽는다.

배치 작업은 작업마다 BatchNotRun 기준이 달라(300초, 1800초, 90000초, 180000초) 선 하나를 긋지 않는다. 기준은 `prometheus/thresholds.yml` 의 `batch_job_not_run_threshold_seconds` 가 작업마다 갖고, 경보와 백그라운드 작업 대시보드의 예약 작업 표(기한 대비 열)가 같은 값을 읽는다. 표의 작업 이름과 성공 기한은 값 매핑으로 한글로 보인다. 작업이나 기한을 더하면 매핑도 더한다. 없으면 코드 이름과 초를 환산한 값이 그대로 나온다. `작업별 실패한 채 남은 구간` 도 작업마다 표시 이름을 갖는다.
알람이 울리기 전에 어디쯤 와 있는지 화면에서 먼저 보라고 맞춰 둔 것이다.

**API 목표를 더할 때.** API 목표는 lc-backend 의 Spring 설정(`lunchcatch.observability.targets.api`)에 적는다. 목표가 있는 API 는 ALB 가 그 API 만의 값을 재도록 대상 그룹을 하나씩 둔다. ALB 지표는 경로로 나뉘지 않아서다. 목표를 더하거나 바꾸면 이 저장소의 아래를 함께 고친다. 빠뜨리면 그 목표는 판정에 쓰이지 않는다.

| 자리 | 고칠 것 |
|---|---|
| `modules/edge/alb.tf` 의 `api_target_groups` | 대상 그룹 이름, 메서드, 경로, 규칙 순서 한 줄 |
| `observability/cloudwatch/config.yml` 의 대상 그룹 `TargetResponseTime` | 그 목표의 `PR(:목표 초)` 가 없으면 더한다 |
| `observability/prometheus/rules.yml` 의 `ApiLatencyHigh` | 그 대상 그룹을 목표 값의 PR 줄에 넣는다. 규칙 시험도 고친다 |
| `observability/grafana/dashboards/service/api.json` 의 `API별 응답 시간 p99`, `service/sli.json` 과 `overview/overview.json` 의 목표 안 응답 비율 | 그 API 의 목표 값으로 판정하는 줄. `API별 응답 시간 p99` 에는 목표 점선과 그 색도 더한다 |
| `observability/cloudwatch/config.yml` 의 대상 그룹 `RequestCount`, `HTTPCode_Target_5XX_Count`, `service/sli.json` 의 성공 비율(API별), `service/api.json` 의 API별 요청 수와 5xx 와 응답 시간 p99 | 대상 그룹 이름의 목록 |
| `observability/alloy/tracing.alloy` | 기준을 넘은 요청의 트레이스를 고르는 값 |

앞의 셋은 `scripts/check-api-targets.py` 가 lc-backend develop 의 Spring 설정과 견준다. PR 과 매일 09:00 에 `API 목표 검사` 워크플로가 돌고, 어긋나면 실패한다. 부하 시험은 대상 그룹의 API 를 떠 있는 ALB 의 리스너 규칙에서 읽어 따로 고칠 것이 없다.

**"No data" 는 수집이 끊겼을 때만 뜨게 한다(#243).** 비어 있는 패널이 수집이 끊긴 것인지, 일이 없었던 것인지 가르기 위해서다.

| 비는 까닭 | 패널이 보이는 것 | 예 |
|---|---|---|
| 일이 없었다 | 0. 그 지표를 내는 앱 수집 대상이 모두 정상일 때만 보여, 한 대라도 끊기면 여전히 No data 다. 호출이 있다가 멎은 구간(카운터는 있고 증가량이 0)의 실패율과 p99 도 0 이다 | 외부 HTTP 와 AWS SDK 호출, 개요의 외부 연동 카드, 버린 반복 |
| 요청이 없었다 | 안내 문구(`요청 없음`, `정상 응답 없음`, `판정한 노출 없음`, `피드 요청 없음`, `부하 시험 중이 아님`). | 5xx 와 SLI 비율, 유실률과 과금된 비율, 피드 요청당 카드 수, 피드 캐시 히트율, 부하 시험 패널 |
| 이 환경에 없다 | `CloudWatch 지표 없음 (로컬에는 없다)` | ALB, RDS, ElastiCache, EC2 잉여 크레딧 |
| 오래 걸리는 일 | `일 집계가 돈 뒤에 나온다` | 분석의 집계 결과의 정합성 위반 수, 일 집계 단계별 데이터를 모은 시간 |

안내 문구는 수집이 끊겨도 같이 뜬다. 수집이 끊겼는지는 문구에 기대지 않고 모니터링 상태 대시보드의 지표 수집 실패와 수집 대상 경보로 본다.

**`(미정)` 을 채울 값을 읽는 자리도 표시해 두었다.** 톰캣 스레드 사용률과 502 발생률이 그것이고, 아래 표에 있다. 부하 시험 뒤 이 화면에서 읽어 `rules.yml` 에 넣는다.
API 의 지연은 API 마다의 목표로 경보(`ApiLatencyHigh`)를 건다. 목표가 있는 API 는 ALB 대상 그룹이 따로라(#299) ALB 의 목표 안 응답 비율로 본다.

**서비스 전체 SLI 와 사용자 영향 경보는 ALB 에서 잰 값으로 둔다(#297).** 앱의 `http_server_requests` 는 작업 스레드가 요청을 잡은 뒤부터 재, Tomcat 대기열의 대기와 앱에 닿지 못한 요청(ALB 의 502, 504)이 빠진다. 서버가 밀릴수록 좋게 나온다(2026-12-02 부하 시험 v1: 앱 p99 9.0초, ALB 11.7초). 로드 밸런서 지표를 SLI 로 쓰는 것은 Google SRE Workbook(Implementing SLOs)의 예시와 같다.

| 무엇 | 값 | 목표 |
|---|---|---|
| ALB 성공 비율 | 1 - (`HTTPCode_ELB_5XX_Count` + `HTTPCode_Target_5XX_Count`) / (`RequestCount` + `HTTPCode_ELB_5XX_Count`). `RequestCount` 는 대상을 고르기 전에 거절된 요청을 세지 않아(AWS ALB 지표 문서) ALB 가 낸 5xx 를 분모에 더한다. 대상을 고른 뒤 난 502, 504 는 분모에 두 번 들어가 그만큼 좋게 나온다 | 99.9%(명세서 NFR-017 의 가용성 목표를 요청 성공 비율의 목표로도 쓴다) |
| ALB 성공 비율(API별) | 1 - 대상 그룹별 `HTTPCode_Target_5XX_Count` / `RequestCount`. ALB 가 직접 낸 5xx 는 대상 그룹으로 나뉘지 않아 들지 않는다 | 패널에 전체 성공 비율의 목표 99.9% 를 함께 그린다. 경보는 없다 |
| ALB 서버 응답 시간 p99(API별) | 대상 그룹별 `TargetResponseTime` p99. 경보 `AlbLatencyHigh` 는 목표가 없는 나머지 API(대상 그룹 app)만 | API 목표, app 은 500ms |
| ALB 목표 안 응답 비율(API별) | 대상 그룹별 `TargetResponseTime` 의 Percentile rank `PR(:0.3)`, `PR(:0.5)` 가운데 그 API 목표의 것. 이름은 `aws_applicationelb_target_response_time_pr_:0_5_` 꼴이다. 경보 `ApiLatencyHigh` | 99% |
| ALB 목표 안 응답 비율(전체) | API 별 목표 안 응답 비율을 분마다 그 API 의 `RequestCount` 로 가중해 합친다. 목표가 API 마다 달라 ALB 전체의 `PR` 하나로 재지 않는다. 경보는 없다 | 99% |
| 5xx 급증 경보 `HighFiveXXRate` | ALB 성공 비율의 반대(오류율)가 1시간 전의 2배, 5분 | |

목표값 300ms, 500ms 는 서버 응답 시간(ALB 에서 잼, 사용자 망 시간 제외)이다. ALB 는 대상 그룹 단위로만 나뉘어, 목표가 있는 API(피드, 위시리스트, 스와이프, 노출, 쿠폰)마다 대상 그룹을 나눴다(#299, `modules/edge/alb.tf`). 목표는 lc-backend 앱 설정, `tracing.alloy`, 대상 그룹 표, CloudWatch 의 `PR` 목록이 같은 값을 가져 하나를 바꾸면 함께 바꾼다. CloudWatch 를 거쳐 2~3분 늦게 들어온다.

고치는 절차는 설정 파일과 같다.

```bash
cd /opt/lunchcatch/infra && git pull --ff-only
# 대시보드 JSON 만 바뀌었으면 프로비저닝이 30초마다 파일을 다시 읽어 재시작이 필요 없다.
# 공급 설정(grafana/provisioning/dashboards/dashboards.yml)이 바뀌었으면 Grafana 가 뜰 때만 읽으므로 다시 띄운다.
docker restart grafana
```

### CloudWatch 지표 이름 확인

`cloudwatch_exporter` 는 CloudWatch 이름을 자기 규칙으로 바꿔 내보낸다.
`aws_ec2_cpucredit_balance_average` 와 `aws_ec2_cpusurplus_credit_balance_average` 는 확인된 이름이지만,
ALB 와 RDS 쪽 이름은 첫 기동 때 한 번 맞춰 보는 것이 빠르다.

```bash
curl -s localhost:9106/metrics | grep -o '^aws_[a-z_0-9]*' | sort -u
```

다르면 `infra/hosts.json` 과 `dependency/rdb.json`, `dependency/in-memory-db.json` 의 해당 패널 `expr` 을 고친다.

## 아직 채우지 못한 임계값

문서가 `(미정)` 으로 둔 것들이다. 부하 시험 전에는 값을 지어내지 않는다.

| 알람 | 무엇이 필요한가 |
|---|---|
| 502 발생 | 정상 구간의 502 발생률 |
| 톰캣 스레드 사용률 | 정상 구간의 사용률 |
| 정합성 검증 실패 | 검증 쿼리와 그 결과를 내보내는 경로 |

`rules.yml` 하단에 자리만 주석으로 남겨 두었다.
