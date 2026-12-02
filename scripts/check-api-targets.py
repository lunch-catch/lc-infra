#!/usr/bin/env python3
#
# lc-backend 의 API 목표와 이 저장소의 ALB 판정이 맞는지 본다(#299).
#
# 개발자는 API 목표를 lc-backend 의 Spring 설정(lunchcatch.observability.targets.api)에 적는다.
# 그 목표를 ALB 로 판정하려면 이 저장소의 네 곳이 같은 API 와 값을 가져야 한다.
#   modules/edge/alb.tf 의 api_target_groups            목표가 있는 API 마다 대상 그룹과 경로 규칙
#   observability/prometheus/rules.yml 의 ApiLatencyHigh  대상 그룹마다 그 목표의 목표 안 응답 비율(PR)
#   observability/cloudwatch/config.yml 의 대상 그룹 PR   그 목표 값의 PR 수집
#   observability/prometheus/rules.yml 의 AlbLatencyHigh  목표가 없는 API(대상 그룹 app)의 기본 목표(api-default)
# 하나라도 빠지면 그 목표는 판정에 쓰이지 않고 아무 오류도 나지 않는다. 그래서 어긋나면 실패한다.
#
#   python3 scripts/check-api-targets.py [application.yml 경로 또는 URL]
#
# 인자가 없으면 lc-backend develop 의 application.yml 을 받는다. 표준 라이브러리만 쓴다
#
import re
import sys
import urllib.request

ROOT = __file__.rsplit('/scripts/', 1)[0]
SOURCE = sys.argv[1] if len(sys.argv) > 1 else \
    'https://raw.githubusercontent.com/lunch-catch/lc-backend/develop/src/main/resources/application.yml'


def read(path):
    if path.startswith('http'):
        return urllib.request.urlopen(path, timeout=30).read().decode()
    return open(path, encoding='utf-8').read()


def seconds(text):
    m = re.fullmatch(r'(\d+(?:\.\d+)?)(ms|s|m)', text.strip())
    if not m:
        raise SystemExit('목표 값을 읽지 못했다: %s' % text)
    return float(m.group(1)) * {'ms': 0.001, 's': 1, 'm': 60}[m.group(2)]


# Spring 설정: targets 아래의 api-default 와 api 블록을 읽는다. YAML 파서 없이 들여쓰기로 읽는다
spring = read(SOURCE)
block = re.search(r'\n(\s*)targets:\n(.*?)(?=\n\1\S|\Z)', spring, re.S)
if not block:
    raise SystemExit('Spring 설정에서 targets 를 찾지 못했다')
targets = block.group(2)
default = seconds(re.search(r'^\s*api-default:\s*(\S+)', targets, re.M).group(1))
api_block = re.search(r'^(\s*)api:\n((?:\1\s+.*\n|\s*#.*\n)*)', targets + '\n', re.M)
spring_api = {k: seconds(v) for k, v in re.findall(r'"\[(\w+ [^\]]+)\]":\s*(\S+)', api_block.group(2) if api_block else '')}

# alb.tf: 대상 그룹 이름과 그 API
alb = read(ROOT + '/modules/edge/alb.tf')
groups = {name: '%s %s' % (method, path) for name, method, path in
          re.findall(r'^\s*(\w+)\s*=\s*\{\s*method\s*=\s*"(\w+)",\s*path\s*=\s*"([^"]+)"', alb, re.M)}

# rules.yml: ApiLatencyHigh 의 대상 그룹마다 PR 값, AlbLatencyHigh 의 기본 목표
rules = read(ROOT + '/observability/prometheus/rules.yml')
api_rule = re.search(r'alert: ApiLatencyHigh\n\s*expr: \|\n(.*?)\n\s*for:', rules, re.S).group(1)
rule_pr = {}
for value, names in re.findall(r'target_response_time_pr_:(\d+(?:_\d+)?)_\{target_group=~"targetgroup/\[\^/\]\+-\(?([\w|]+)\)?/', api_rule):
    for name in names.split('|'):
        rule_pr[name] = float(value.replace('_', '.'))
alb_rule = re.search(r'alert: AlbLatencyHigh\n\s*expr: \|\n(.*?)\n\s*for:', rules, re.S).group(1)
rule_default = float(re.search(r'-app/\.\+"\}\)\s*>\s*([\d.]+)', alb_rule).group(1))

# config.yml: 대상 그룹 단위 TargetResponseTime 의 PR 목록
cw = read(ROOT + '/observability/cloudwatch/config.yml')
tg_block = re.search(r'aws_metric_name: TargetResponseTime\n\s*aws_dimensions: \[TargetGroup, LoadBalancer\]\n\s*aws_extended_statistics: \[([^\]]*)\]', cw).group(1)
collected = {float(v) for v in re.findall(r'PR\(:([\d.]+)\)', tg_block)}

errors = []
by_api = {api: name for name, api in groups.items()}
for api, target in sorted(spring_api.items()):
    name = by_api.get(api)
    if name is None:
        errors.append('%s 는 Spring 에 목표(%gs)가 있는데 modules/edge/alb.tf 의 api_target_groups 에 대상 그룹이 없다' % (api, target))
        continue
    if rule_pr.get(name) != target:
        errors.append('%s(대상 그룹 %s)의 ApiLatencyHigh PR 값이 %s 인데 Spring 목표는 %gs 다' % (api, name, rule_pr.get(name), target))
    if target not in collected:
        errors.append('%s 의 목표 %gs 의 PR(:%g) 를 observability/cloudwatch/config.yml 이 모으지 않는다' % (api, target, target))
for name, api in sorted(groups.items()):
    if api not in spring_api:
        errors.append('대상 그룹 %s(%s)는 Spring 에 목표가 없다. 목표를 지웠으면 대상 그룹과 ApiLatencyHigh 의 줄도 지운다' % (name, api))
if rule_default != default:
    errors.append('AlbLatencyHigh 의 기준 %gs 와 Spring 의 api-default %gs 가 다르다' % (rule_default, default))

if errors:
    print('API 목표와 ALB 판정이 어긋났다. observability/README.md 의 "API 목표를 더할 때" 를 따라 고친다')
    for e in errors:
        print('  - ' + e)
    sys.exit(1)
print('API 목표 %d개와 기본 목표 %gs 가 대상 그룹, 경보, 수집과 맞다' % (len(spring_api), default))
