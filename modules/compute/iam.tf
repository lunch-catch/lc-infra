/*
 * 인스턴스에는 액세스 키를 두지 않는다 (INF-11-07).
 * 전부 인스턴스 프로파일로 받고, 운영 접근도 22번이 아니라 SSM Session Manager 로 한다 (INF-12).
 *
 * GitHub Actions 에도 장기 키를 두지 않는다. OIDC 로 역할을 맡는다.
 */

data "aws_caller_identity" "current" {}

locals {
  # 역할별로 필요한 것이 달라 하나로 묶지 않는다
  instance_roles = {
    app        = "app. read parameters, access media bucket, invoke bedrock"
    monitoring = "monitoring. read parameters and CloudWatch metrics"
    batch      = "batch. read parameters"
    loadtest   = "load test. read parameters"
  }
}

resource "aws_iam_role" "instance" {
  for_each = local.instance_roles

  name        = "${var.project}-${each.key}"
  description = each.value

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

# SSM Session Manager 접속과 에이전트 동작에 필요하다.
resource "aws_iam_role_policy_attachment" "ssm_core" {
  for_each = local.instance_roles

  role       = aws_iam_role.instance[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "instance" {
  for_each = local.instance_roles

  name = "${var.project}-${each.key}"
  role = aws_iam_role.instance[each.key].name
}

/*
 * user-data 가 current-sha 와 db-endpoint 를 읽는다.
 * SecureString 은 복호화가 필요해 기본 KMS 키 사용 권한을 함께 준다.
 */
data "aws_iam_policy_document" "read_params" {
  statement {
    effect    = "Allow"
    actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
    resources = ["arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${local.ssm_prefix}/*"]
  }

  statement {
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = ["arn:aws:kms:${var.region}:${data.aws_caller_identity.current.account_id}:key/*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.region}.amazonaws.com"]
    }
  }
}

/*
 * 부하 생성기만 범위를 좁힌다. 파라미터 세 개만 읽는다.
 *
 *   jwt-signing-key       앱과 같은 키로 시험 토큰을 서명한다
 *   prometheus-endpoint   결과를 remote write 로 밀 주소다
 *   current-sha           떠 있는 앱의 커밋이다. 같은 커밋의 시나리오를 받는다 (#42). 시크릿이 아니다
 *
 * 시나리오를 받는 데는 자격증명이 필요 없다. lc-backend 가 public 이라 그냥 클론된다.
 *
 * 토큰을 밖에서 만들어 넣지 않는 이유는 그것이 3.7 MB 이고 실제 서명된 자격증명이기 때문이다.
 * 현장에서 찍으면 네트워크를 건너지 않고 시험이 끝나면 인스턴스와 함께 사라진다.
 *
 * 전에는 이 역할도 /project/* 를 통째로 읽었고, 좁히지 않는 근거를 "어차피 jwt-signing-key 를
 * 줘야 하니 나머지를 막아 버는 것이 크지 않다" 로 적어 두었다. 그 논리는 db-password 에만 맞다.
 * 그것은 SG 가 RDS 3306 을 막아 못 쓰지만, github-token 과 kakao-admin-key 는
 * 인터넷만 있으면 쓰이므로 SG 가 아무것도 막지 못한다.
 *
 * 부하 생성기는 설계상 2만 명을 사칭하는 기계다. 거기에 조직 레포 쓰기 권한과 카카오 관리 키를
 * 함께 두는 것과, 서명 키 하나만 두는 것은 사고가 났을 때 크기가 다르다.
 */
data "aws_iam_policy_document" "read_params_loadtest" {
  statement {
    effect  = "Allow"
    actions = ["ssm:GetParameter", "ssm:GetParameters"]

    resources = [
      for n in ["jwt-signing-key", "prometheus-endpoint", "current-sha"] :
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${local.ssm_prefix}/${n}"
    ]
  }

  # jwt-signing-key 가 SecureString 이라 이것 없이는 못 읽는다.
  statement {
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = ["arn:aws:kms:${var.region}:${data.aws_caller_identity.current.account_id}:key/*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.region}.amazonaws.com"]
    }
  }
}

/*
 * 나머지 셋은 값 목록이 자주 늘어 통째로 준다. 앱은 12개를 거의 다 읽고,
 * 하나 추가할 때마다 정책을 고치면 빠뜨려서 기동이 막히는 쪽이 더 잦다.
 */
resource "aws_iam_role_policy" "read_params" {
  for_each = {
    app        = data.aws_iam_policy_document.read_params.json
    monitoring = data.aws_iam_policy_document.read_params.json
    batch      = data.aws_iam_policy_document.read_params.json
    loadtest   = data.aws_iam_policy_document.read_params_loadtest.json
  }

  name   = "read-params"
  role   = aws_iam_role.instance[each.key].id
  policy = each.value
}

/*
 * 앱 이미지를 ECR 에서 받는다. GHCR 일 때는 SSM 에 둔 토큰으로 docker login 을 했는데,
 * 여기서는 인스턴스 프로파일이 곧 권한이라 호스트에 장기 자격증명이 남지 않는다.
 *
 * GetAuthorizationToken 만 리소스를 못 좁힌다. 계정 단위로 토큰을 발급하는 호출이라
 * AWS 가 저장소 ARN 을 안 받는다. 실제로 무엇을 받을 수 있는지는 아래 둘이 정한다.
 *
 * 배치도 같은 이미지를 쓴다. 프로파일만 달리 띄우므로 pull 대상이 같다.
 * 모니터링과 부하 생성기는 공개 이미지만 쓰므로 주지 않는다.
 */
data "aws_iam_policy_document" "pull_image" {
  count = local.image_from_ecr ? 1 : 0

  statement {
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = [local.app_image_repository_arn]
  }
}

resource "aws_iam_role_policy" "pull_image" {
  for_each = local.image_from_ecr ? toset(["app", "batch"]) : toset([])

  name   = "pull-image"
  role   = aws_iam_role.instance[each.value].id
  policy = data.aws_iam_policy_document.pull_image[0].json
}

/*
 * presigned URL 발급과 이미지 삭제에 쓴다.
 * 버킷 전체를 나열할 이유는 없다.
 */
data "aws_iam_policy_document" "media" {
  statement {
    effect    = "Allow"
    actions   = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"]
    resources = ["arn:aws:s3:::${var.media_bucket}/*"]
  }
}

resource "aws_iam_role_policy" "media" {
  name   = "media-bucket"
  role   = aws_iam_role.instance["app"].id
  policy = data.aws_iam_policy_document.media.json
}

/*
 * 포스터 자동 검수가 업로드 이미지 속 글자 영역을 잰다 (명세서 57행, lc-backend #535).
 * 검수는 캠페인 활성화 API 에서 돌아 API 서버에만 준다. 이미지는 위 media 권한으로 읽힌다.
 * DetectText 는 리소스로 좁힐 수 없어 "*" 로 두고 리전으로 좁힌다.
 */
data "aws_iam_policy_document" "moderation" {
  statement {
    effect    = "Allow"
    actions   = ["rekognition:DetectText"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.region]
    }
  }
}

resource "aws_iam_role_policy" "moderation" {
  name   = "poster-moderation"
  role   = aws_iam_role.instance["app"].id
  policy = data.aws_iam_policy_document.moderation.json
}

/*
 * cloudwatch_exporter 가 관리형 서비스의 호스트 지표를 긁는다.
 * RDS 와 ElastiCache 는 OS 레벨 접근이 안 되므로 이 경로가 유일하다.
 */
data "aws_iam_policy_document" "cloudwatch_read" {
  statement {
    effect = "Allow"

    actions = [
      "cloudwatch:GetMetricData",
      "cloudwatch:GetMetricStatistics",
      "cloudwatch:ListMetrics",
      "tag:GetResources",
    ]

    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "cloudwatch_read" {
  name   = "cloudwatch-read"
  role   = aws_iam_role.instance["monitoring"].id
  policy = data.aws_iam_policy_document.cloudwatch_read.json
}

/*
 * Prometheus 가 스크레이프 대상을 EC2 에서 찾는다 (prometheus.yml 의 ec2_sd_configs).
 * 인스턴스는 ASG 가 교체할 때마다 바뀌므로 주소를 고정해 둘 수 없다.
 *
 * 이 권한이 없으면 app, batch, node, cadvisor 잡이 통째로 죽는다.
 * 조용히 죽는다는 것이 문제다. 대상이 0개인 잡은 경보를 내지 않고,
 * 그 지표에 걸린 알람은 발동 조건을 영영 만족하지 못한다.
 * HikariPendingHigh, HighFiveXXRate, CpuCreditLow, ContainerRestartLoop 이 그렇게 죽어 있었다.
 *
 * DescribeInstances 는 리소스 단위 제한을 지원하지 않아 * 로 둔다.
 * 읽기 전용이고 반환값은 이 계정의 인스턴스 목록뿐이다.
 */
data "aws_iam_policy_document" "ec2_discovery" {
  statement {
    effect    = "Allow"
    actions   = ["ec2:DescribeInstances", "ec2:DescribeAvailabilityZones"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "ec2_discovery" {
  name   = "ec2-discovery"
  role   = aws_iam_role.instance["monitoring"].id
  policy = data.aws_iam_policy_document.ec2_discovery.json
}

/*
 * 관리자 템플릿 생성이 LLM 을 부른다 (LLM 문서 4.1절). 템플릿 API 는 API 서버만 받아 배치에는 주지 않는다.
 * 추론 프로필과 그것이 가리키는 모델 둘(리전 없는 global, 리전별)을 모두 적어야 호출이 통과한다.
 * 모델을 넓히지 않는다. 서버가 털려도 정한 모델 하나만 부를 수 있다.
 */
locals {
  bedrock_base_model = replace(var.bedrock_model_id, "/^(global|apac|us|eu|jp|au|ca)\\./", "")
}

data "aws_iam_policy_document" "bedrock" {
  statement {
    effect  = "Allow"
    actions = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
    resources = concat(
      # 추론 프로필(global., apac. 등)로 부를 때만 프로필 ARN 이 필요하다
      local.bedrock_base_model == var.bedrock_model_id ? [] : [
        "arn:aws:bedrock:${var.bedrock_region}:${data.aws_caller_identity.current.account_id}:inference-profile/${var.bedrock_model_id}",
      ],
      [
        "arn:aws:bedrock:::foundation-model/${local.bedrock_base_model}",
        "arn:aws:bedrock:*::foundation-model/${local.bedrock_base_model}",
      ],
    )
  }
}

resource "aws_iam_role_policy" "bedrock" {
  name   = "bedrock-invoke"
  role   = aws_iam_role.instance["app"].id
  policy = data.aws_iam_policy_document.bedrock.json
}
