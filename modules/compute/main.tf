/*
 * Ubuntu 24.04 LTS.
 * t3 와 t3a 는 x86, t4g 는 ARM 이라 이미지를 따로 찾는다.
 */
data "aws_ami" "ubuntu_x86" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

data "aws_ami" "ubuntu_arm" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-server-*"]
  }
}

/*
 * API 서버와 배치 서버는 같은 jar 를 쓰고 프로필로만 갈린다.
 * 앱에는 batch 가 절대 들어가면 안 된다 (INF-12-07).
 * 들어가면 API 서버 대수만큼 스케줄러가 함께 돌고, 분산 락이 없어 아무것도 막지 못한다.
 */
locals {
  common_bootstrap = file("${path.module}/templates/common-bootstrap.sh")
  # 상시로 붙이는 추적 에이전트의 판과 해시다(#177). 개발 서버와 함께 읽어 한곳에서 올린다
  otel_agent      = jsondecode(file("${path.module}/../../observability/otel-agent.json"))
  otel_jar_url    = local.otel_agent.url
  otel_jar_sha256 = local.otel_agent.sha256
  # 추적을 켠 환경만 스팬 수집을 뒤에 붙인다(lunch-catch/lc-infra#72). 부하 시험 환경과 운영이 켠다(#177)
  alloy_config = join("\n", concat(
    [file("${path.module}/../../observability/alloy/config.alloy")],
    var.tracing_enabled ? [file("${path.module}/../../observability/alloy/tracing.alloy")] : []
  ))

  # 최초 부팅과 재배포가 같은 코드를 쓴다
  refresh_env = templatefile("${path.module}/templates/refresh-env.sh.tftpl", {
    project         = var.project
    region          = var.region
    registry        = local.ecr_registry
    ecr_login       = local.image_from_ecr
    tracing_agent   = var.tracing_agent_enabled
    otel_jar_url    = local.otel_jar_url
    otel_jar_sha256 = local.otel_jar_sha256
  })

  # 모니터링도 같은 이유로 갱신 경로가 필요하다. 다만 읽는 값과 쓰는 자리가 달라 별도다
  refresh_monitoring_env = templatefile("${path.module}/templates/refresh-monitoring-env.sh.tftpl", {
    project           = var.project
    region            = var.region
    db_username       = var.db_username
    profiling_enabled = var.profiling_enabled
    tracing_enabled   = var.tracing_enabled
  })

  /*
   * ASG 밖 인스턴스용이다. Docker 와 AWS CLI 만 깔고 끝난다.
   * 모니터링은 관측 스택을, 부하 생성은 k6 를 컨테이너로 돌리지만 그것을 올리는 것은 이 스크립트가 아니다.
   */
  standalone_user_data = "#!/bin/bash\n${local.common_bootstrap}"

  /*
   * 부하 생성기다. 커널 튜닝과 k6 설치, 시나리오와 토큰 준비까지 한다.
   *
   * 시나리오는 lc-backend 가 갖는다 (loadtest/). 발급 경로와 상태 코드, 토큰 클레임,
   * 스키마에 묶여 있어 백엔드가 바뀌면 같이 바뀌어야 하는 것들이다.
   * 여기서는 받아 오기만 하고, 레포가 public 이라 토큰 없이 클론한다.
   */
  load_test_user_data = templatefile("${path.module}/templates/load-test-user-data.sh.tftpl", {
    common_bootstrap = local.common_bootstrap
    project          = var.project
    region           = var.region
    github_org       = var.github_org
    backend_repo     = var.github_backend_repo
    alb_dns_name     = var.alb_dns_name
    k6_version       = var.k6_version
    # compose.yaml 의 prom/node-exporter 태그와 같은 값을 쓴다
    node_exporter_version = var.node_exporter_version
  })

  monitoring_user_data = templatefile("${path.module}/templates/monitoring-user-data.sh.tftpl", {
    common_bootstrap = local.common_bootstrap
    project          = var.project
    region           = var.region
    github_org       = var.github_org
    infra_repo       = var.github_infra_repo
    db_username      = var.db_username
    refresh_env      = local.refresh_monitoring_env
  })

  /*
   * 이미지 주소다. aws_ecr_repository.app.repository_url 을 쓰지 않는다.
   *
   * 그 속성은 apply 전까지 모르는 값인데 templatefile() 은 plan 시점에 값을 요구한다.
   * 저장소를 처음 만드는 plan 이 그 자리에서 막힌다.
   *
   * 주소 형식은 AWS 가 정한 것이라 계정과 리전과 이름만 있으면 결정된다. 셋 다 알려진 값이다.
   */
  /*
   * 이미지가 ECR 에 있는지다. 운영은 이 계정의 ECR 을 쓴다.
   * 팀원 부하 시험 환경은 GHCR 공개 패키지를 받는다 (envs/lt, #52). 그때는 ECR 로그인과 pull 권한을 만들지 않는다.
   */
  image_from_ecr = var.app_image_repository == "" || strcontains(var.app_image_repository, ".dkr.ecr.")

  ecr_registry = var.app_image_repository != "" ? split("/", var.app_image_repository)[0] : "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.region}.amazonaws.com"
  app_image    = var.app_image_repository != "" ? var.app_image_repository : "${local.ecr_registry}/${var.project}"

  # 다른 계정의 저장소를 쓸 때 pull 권한이 가리킬 ARN 이다. 주소에서 계정과 이름을 뽑는다
  app_image_repository_arn = !local.image_from_ecr ? null : var.app_image_repository != "" ? format(
    "arn:aws:ecr:%s:%s:repository/%s",
    var.region,
    split(".", split("/", var.app_image_repository)[0])[0],
    join("/", slice(split("/", var.app_image_repository), 1, length(split("/", var.app_image_repository)))),
  ) : aws_ecr_repository.app.arn

  compose_args = {
    tracing_agent      = var.tracing_agent_enabled
    project            = var.project
    app_image          = local.app_image
    db_name            = var.db_name
    db_username        = var.db_username
    cors_origins       = join(",", var.frontend_origins)
    cookie_secure      = var.domain_enabled ? "true" : "false"
    kakao_redirect_uri = var.kakao_redirect_uri
    bedrock_model_id   = var.bedrock_model_id
    bedrock_region     = var.bedrock_region
    media_bucket       = var.media_bucket
    region             = var.region
  }

  app_user_data = templatefile("${path.module}/templates/app-user-data.sh.tftpl", {
    common_bootstrap = local.common_bootstrap
    project          = var.project
    region           = var.region
    github_org       = var.github_org
    refresh_env      = local.refresh_env
    alloy            = local.alloy_config
    compose          = templatefile("${path.module}/templates/compose.yaml.tftpl", merge(local.compose_args, { profiles = "prod", role = "app" }))
    unit             = templatefile("${path.module}/templates/systemd.service.tftpl", { project = var.project, profiles = "prod" })
  })

  batch_user_data = templatefile("${path.module}/templates/app-user-data.sh.tftpl", {
    common_bootstrap = local.common_bootstrap
    project          = var.project
    region           = var.region
    github_org       = var.github_org
    refresh_env      = local.refresh_env
    alloy            = local.alloy_config
    compose          = templatefile("${path.module}/templates/compose.yaml.tftpl", merge(local.compose_args, { profiles = "prod,batch", role = "batch" }))
    unit             = templatefile("${path.module}/templates/systemd.service.tftpl", { project = var.project, profiles = "prod,batch" })
  })
}

resource "aws_launch_template" "app" {
  name_prefix   = "${var.project}-app-"
  image_id      = data.aws_ami.ubuntu_x86.id
  instance_type = var.instance_types["app"]

  /*
   * 상세 모니터링(EC2 지표 1분 간격)을 켠다. 기본은 5분 간격이다.
   * API 서버 오토스케일링에 요청 수 정책과 함께 CPU 정책을 둔다(오토스케일링 설계 문서).
   * AWS 는 CPU 처럼 EC2 가 내는 지표로 대상 추적을 하면 상세 모니터링을 켜라고 한다. 5분 간격이면 늦게 반응한다
   */
  monitoring {
    enabled = true
  }

  iam_instance_profile {
    name = aws_iam_instance_profile.instance["app"].name
  }

  vpc_security_group_ids = [var.security_group_ids["app"]]
  /*
   * EC2 는 user-data 를 16KB 까지만 받는다.
   * 한글 주석이 많아 넘으므로 gzip 으로 줄인다.
   * cloud-init 이 풀어서 돈다
   */
  user_data = base64gzip(local.app_user_data)

  block_device_mappings {
    device_name = "/dev/sda1"

    ebs {
      volume_size           = 30
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  /*
   * 토큰을 요구한다.
   * SSRF 로 자격증명이 새는 경로를 막는다.
   */
  metadata_options {
    http_tokens                 = "required"
    http_endpoint               = "enabled"
    http_put_response_hop_limit = 2
  }

  tag_specifications {
    resource_type = "instance"

    tags = {
      Name = "${var.project}-app"
      Role = "app"
    }
  }

  /*
   * AMI 변경을 무시한다. 배치 템플릿과 같은 이유다.
   * 무관한 apply 가 새 AMI 로 템플릿 버전을 만들면 다음 배포와 확장, 교체가 검증 안 된 AMI 로 뜬다.
   */
  lifecycle {
    create_before_destroy = true
    ignore_changes        = [image_id]

    precondition {
      condition     = !var.tracing_agent_enabled || var.tracing_enabled
      error_message = "tracing_agent_enabled 를 켜려면 tracing_enabled 도 켠다. 스팬을 받을 Alloy 설정과 Tempo 가 없다"
    }
  }
}

/*
 * 트래픽에 따라 2~3 대로 움직인다.
 *
 * min_size 가 2 다. 1 이었을 때는 한산한 구간에서 앱이 단일 장애점이었다. ASG 가 죽은
 * 인스턴스를 다시 만들지만 기동에 약 160초(실측)가 걸리고 그동안 서비스가 멈춘다. 자가 치유는
 * 이중화가 아니다. 두 대가 서로 다른 AZ 에 떠 있어야 AZ 하나를 잃어도 버틴다 (2026-09-23).
 *
 * 0 으로 두지 않는 이유는 그대로다. 정책이 스케일 인으로 0 까지 내려 서비스가 사라진다.
 * 세션을 끝낼 때는 stop.sh 가 min 을 0 으로 내린 뒤 desired 를 0 으로 준다.
 *
 * desired_capacity 를 고쳐도 ignore_changes 때문에 이미 있는 ASG 에는 안 먹는다.
 * 실제로 대수를 끌어올리는 것은 min_size 다.
 *
 * max_size 3 은 오토 스케일링의 상한이다 (INF-39). 커넥션이 아니라 정한 상한이다.
 * deploy.sh 가 desired + 1 로 신규를 띄우므로, 3 대까지 늘어 있으면 배포 동안만 max 를 4 로 올렸다가
 * 되돌린다 (#255). 그동안 스케일링 알람을 멈춰 정책이 4 까지 늘리지 않는다.
 * 4 대일 때 커넥션은 앱 32 + 배치 12 + 관리 3 = 47 로 안전선 48 안이다 (lc-backend 의 application-batch.yml).
 * Terraform 은 max 를 3 으로 되돌리지만, 배포가 끝나면 이미 3 이라 어긋나지 않는다.
 *
 * desired_capacity 는 배포 스크립트와 정책이 조절한다. Terraform 이 되돌리면 배포가 깨진다.
 */
resource "aws_autoscaling_group" "app" {
  name                = "${var.project}-app"
  vpc_zone_identifier = values(var.private_subnet_ids)

  min_size         = 2
  desired_capacity = 2
  max_size         = 3

  /*
   * ELB 헬스체크를 본다.
   * 프로세스는 살아 있는데 응답을 못 하는 경우를 잡는다.
   */
  health_check_type = "ELB"

  /*
   * 기동 시간 실측값 (2026-10-06 첫 배포, 두 대)
   *
   *   인스턴스 시작 -> 컨테이너 시작    92, 103초   부팅, Docker 와 AWS CLI 설치, 이미지 pull
   *   컨테이너 시작 -> 앱 기동 완료     43, 36초    JVM 과 Flyway
   *   앱 기동 -> ALB healthy           24, 21초    헬스체크 10초 간격 2회 연속
   *   합계                            약 160초
   *
   * 전에는 4~6분으로 가정했다. 실제는 그 절반이다.
   *
   * grace 는 300 으로 둔다. 너무 짧으면 부팅 중인 인스턴스를 비정상으로 보고 죽여 교체가 돈다.
   * 표본이 둘뿐이고 Docker 설치가 네트워크에 따라 흔들리므로 실측의 두 배 가까이 남긴다.
   * 줄여서 얻는 것은 정말 고장 난 신규를 2분쯤 일찍 아는 것뿐이다.
   */
  health_check_grace_period = 300

  /*
   * 새로 띄운 인스턴스가 제 몫을 하기까지 ASG 가 기다려 주는 시간이다.
   *
   * 이게 없으면 부팅 중인 대수를 계산에 안 넣어 정책이 같은 부하를 두 번 센다.
   * 1대에서 분당 12000 이 오면 2대로 늘리는데, 신규가 뜨는 동안 지표가 그대로라
   * 3분 뒤 재판정에서 ceil(2 x 12000/6000) = 4 가 나온다. max 3 에서 잘려도 한 대를 더 띄운다.
   *
   * 실측 기동 160초에 여유 20초를 더한 180 이다. 300 이던 때는 신규가 이미 요청을 받는데도
   * 2분 동안 계산에서 빠져 정당한 추가 확장이 늦었다.
   */
  default_instance_warmup = 180

  target_group_arns = concat([
    var.app_target_group_arn,
    var.liveness_target_group_arn,
  ], var.api_target_group_arns)

  launch_template {
    id      = aws_launch_template.app.id
    version = "$Latest"
  }

  tag {
    key                 = "Project"
    value               = var.project
    propagate_at_launch = true
  }

  lifecycle {
    ignore_changes = [desired_capacity]
  }

  /*
   * 인스턴스가 읽을 SSM 값이 먼저 있어야 한다. 근거는 aws_autoscaling_group.batch 에 있다.
   *
   * ASG 는 apply 도중에 인스턴스를 띄우므로 이 순서가 없으면 첫 대수가 값 없이 뜬다.
   * 그 인스턴스는 헬스체크에 실패해 ASG 가 교체하므로 스스로 낫지만, 교체가 도는 동안
   * 배포의 healthy 대기가 헛돈다.
   */
  depends_on = [
    aws_ssm_parameter.current_sha,
    aws_ssm_parameter.db_endpoint,
    aws_ssm_parameter.cache_endpoint,
    aws_ssm_parameter.cdn_domain,
    aws_ssm_parameter.batch_scheduler_enabled,
    aws_ssm_parameter.loki_endpoint,
  ]
}

/*
 * 트래픽으로 앱을 늘린다.
 *
 * 스케일 인을 막지 않는다. 상시 서비스라 부하가 빠지면 내려가는 것이 맞다.
 *
 * 이 정책이 CloudWatch 알람 2개를 자동으로 만든다. 다른 알람과 합친 수는 modules/observability/main.tf 머리에 있다.
 */
resource "aws_autoscaling_policy" "app_requests" {
  name                   = "${var.project}-app-requests"
  autoscaling_group_name = aws_autoscaling_group.app.name
  policy_type            = "TargetTrackingScaling"

  /*
   * 대상 그룹마다의 RequestCountPerTarget(대상 그룹의 요청 / 그 그룹의 healthy 대상 수)을 더한다(lc-infra #299).
   * API 마다 대상 그룹을 나눠도 모든 그룹에 같은 서버가 등록돼, 합은 지금처럼 "서버 한 대가 받은 분당 요청" 이다.
   * 미리 정의된 ALBRequestCountPerTarget 은 대상 그룹 하나만 봐 나눈 뒤에는 요청의 대부분을 놓친다.
   * 목표값과 뜻은 그대로다. 대상 추적 정책은 metric math 의 결과가 대수에 반비례해야 하는데 이 합이 그렇다.
   * RequestCountPerTarget 은 요청이 없어도 늘 보고돼(AWS 문서의 Reporting criteria) 빈 칸을 채우지 않는다
   */
  target_tracking_configuration {
    customized_metric_specification {
      dynamic "metrics" {
        for_each = concat([var.app_target_group_arn_suffix], var.api_target_group_arn_suffixes)

        content {
          id          = "m${metrics.key}"
          return_data = false

          metric_stat {
            metric {
              namespace   = "AWS/ApplicationELB"
              metric_name = "RequestCountPerTarget"

              dimensions {
                name  = "TargetGroup"
                value = metrics.value
              }
            }

            stat = "Sum"
          }
        }
      }

      metrics {
        # AWS 는 label 에 ASCII 만 받는다. 한글이면 PutScalingPolicy 가 ValidationError 로 거절한다
        id          = "requests_per_target"
        label       = "requests per target (sum of target groups)"
        expression  = join(" + ", [for i, _ in concat([var.app_target_group_arn_suffix], var.api_target_group_arn_suffixes) : "m${i}"])
        return_data = true
      }
    }

    target_value = var.app_target_requests_per_instance
  }
}

/*
 * 배치 서버다. 앱과 같은 jar 를 prod,batch 프로필로 띄운다. ALB 에 붙지 않는다.
 *
 * AMI 가 x86 인 것은 앱과 같은 컨테이너 이미지를 받기 때문이다.
 * 빌드가 러너(x86_64)에서 단일 아키텍처로 나오므로 앱이 x86 인 한 배치도 x86 이어야 한다.
 * arm 으로 두었을 때 컨테이너가 exec format error 로 계속 재시작했다.
 */
resource "aws_launch_template" "batch" {
  name_prefix   = "${var.project}-batch-"
  image_id      = data.aws_ami.ubuntu_x86.id
  instance_type = var.instance_types["batch"]

  iam_instance_profile {
    name = aws_iam_instance_profile.instance["batch"].name
  }

  vpc_security_group_ids = [var.security_group_ids["batch"]]
  /*
   * EC2 는 user-data 를 16KB 까지만 받는다.
   * 한글 주석이 많아 넘으므로 gzip 으로 줄인다.
   * cloud-init 이 풀어서 돈다
   */
  user_data = base64gzip(local.batch_user_data)

  block_device_mappings {
    device_name = "/dev/sda1"

    ebs {
      volume_size           = 20
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  metadata_options {
    http_tokens                 = "required"
    http_endpoint               = "enabled"
    http_put_response_hop_limit = 2
  }

  tag_specifications {
    resource_type = "instance"

    tags = {
      Name = "${var.project}-batch"
      Role = "batch"
    }
  }

  /*
   * AMI 변경을 무시한다.
   *
   * image_id 는 most_recent 라, 무시하지 않으면 Canonical 이 새 AMI 를 올릴 때마다 무관한 apply 가 새 템플릿 버전을
   * 만든다. 배치 ASG 는 버전을 숫자로 걸어, 우리가 고친 것이 없는데도 다음 배포가 새 AMI 로 갈아엎게 된다.
   * 템플릿(user-data)을 고친 새 버전은 의도한 것이라 다음 배포가 그대로 반영한다(#253).
   */
  lifecycle {
    create_before_destroy = true
    ignore_changes        = [image_id]
  }
}

/*
 * 두 대를 AZ 마다 하나씩 둔다. 둘 다 스케줄러를 켠 액티브-액티브다 (백엔드 배치 운영 문서 2장).
 * 한 대만 두면 00:00 에 장애가 났을 때 사람이 넘겨야 한다. 같은 작업을 동시에 시도해도
 * batch_execution_log 의 유일 제약이 한쪽만 통과시키고, 멈춘 쪽의 작업은 2분 뒤 다른 쪽이 이어받는다.
 *
 * ASG 에 두는 것은 자가 치유 때문이다. 처음에는 "프로세스는 항상 하나" 라 롤링 대상이 아니라는
 * 이유로 단독 인스턴스였는데, 액티브-액티브가 되면서 그 근거가 사라졌다. 단독 인스턴스는
 * 종료되거나 AZ 를 잃으면 사람이 apply 할 때까지 돌아오지 않는다. ASG 는 남은 AZ 에 다시 띄운다.
 *
 * 대수는 고정이다. 스케일링 정책이 없다. 배치는 부하에 따라 늘릴 일이 없고, 늘려도 점유 경쟁만 는다.
 * 세션을 끝낼 때는 stop.sh 가 min 과 desired 를 0 으로 내리고 start.sh 가 2 로 되돌린다.
 *
 * 교체는 배포(deploy.sh 10번)만 한다(#253). 배포가 max 를 잠시 3 으로 올려 새 인스턴스를 먼저 띄우고,
 * 8081 readiness 를 본 뒤 옛 것을 내리고 max 를 2 로 되돌린다. 그래서 교체 중에도 준비된 배치 서버가 2대 아래로
 * 내려가지 않고, 그 사이 한 대가 죽어도 0대가 되지 않는다.
 *
 * ASG 의 instance refresh 는 두지 않는다. EC2 헬스 체크만 보고 옛 것을 내려 앱이 뜨지 않은 채 준비된 서버가
 * 1대가 될 수 있고, max 2 에서는 새 것을 먼저 띄울 자리도 없다. 시작 템플릿(user-data)을 고치면 새 버전은
 * 다음 배포가 교체하며 반영한다. 기다릴 수 없으면 deploy.sh 를 같은 SHA 로 다시 돌린다.
 */
resource "aws_autoscaling_group" "batch" {
  name                = "${var.project}-batch"
  vpc_zone_identifier = values(var.private_subnet_ids)

  min_size         = 2
  desired_capacity = 2
  max_size         = 2

  /*
   * EC2 상태 검사만 본다. ALB 대상이 아니라 ELB 헬스체크가 없다.
   * 컨테이너가 죽은 것은 Docker 의 restart 가 되살리고, 반복되면 ContainerRestartLoop 이 운다.
   */
  health_check_type         = "EC2"
  health_check_grace_period = 300

  launch_template {
    id      = aws_launch_template.batch.id
    version = aws_launch_template.batch.latest_version
  }

  /*
   * CloudWatch 의 batch-capacity 알람이 본다.
   * 1분 단위 그룹 지표는 무료다.
   */
  enabled_metrics = ["GroupInServiceInstances"]

  tag {
    key                 = "Project"
    value               = var.project
    propagate_at_launch = true
  }

  /*
   * stop.sh 와 start.sh 가 세션마다 바꾼다.
   * apply 가 되돌리면 세션 중에 배치가 뜬다.
   */
  lifecycle {
    ignore_changes = [desired_capacity, min_size]
  }

  /*
   * 인스턴스가 읽을 SSM 값이 먼저 있어야 한다.
   *
   * Terraform 은 user-data 안의 문자열을 읽지 않으므로 이 의존을 스스로 세우지 못한다.
   * 2026-09-26 에 배치가 RDS 보다 16분 먼저 떠서 db-endpoint 가 없었고, refresh-env 가
   * 거기서 죽어 systemd 유닛조차 안 쓰였다. 인스턴스는 살아 있는데 아무것도 안 돌았다.
   *
   * refresh-env 에도 대기를 넣었지만 그것은 나중 기동을 위한 안전망이다. apply 를 10분
   * 기다리게 둘 이유가 없으므로 순서는 여기서 못 박는다.
   */
  depends_on = [
    aws_ssm_parameter.current_sha,
    aws_ssm_parameter.db_endpoint,
    aws_ssm_parameter.cache_endpoint,
    aws_ssm_parameter.cdn_domain,
    aws_ssm_parameter.batch_scheduler_enabled,
    aws_ssm_parameter.loki_endpoint,
  ]
}
