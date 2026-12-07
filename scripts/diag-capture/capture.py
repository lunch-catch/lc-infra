"""
부하 시험 회차의 병목 화면을 Grafana 에서 찍는다(lc-infra #106, #187).

렌더러는 URL 을 열어 찍기만 하고 누르지 못한다. Call Tree 는 Drilldown 에서 눌러야 나오고 그 상태가 URL 에 남지 않아
브라우저 자동화로 찍는다. 트레이스 화면은 URL 로 열리지만 같은 브라우저로 함께 찍는다.

    GRAFANA_PASSWORD=<admin 비밀번호> python capture.py --grafana http://localhost:13000 --run <회차> --from <ms> --to <ms> \
        --out <폴더> [--trace <트레이스 ID> ...] [--expand <함수> ...]

--run 을 주지 않으면 측정 회차다. Call Tree 없이 트레이스와 그 로그만 찍는다.
--trace 를 주지 않으면 API 와 백그라운드 작업 대시보드가 기준을 넘었다고 판정한 줄마다 --trace-top 개 고른다(traces.py).
"""
import argparse
import base64
import datetime
import io
import json
import os
import re
import urllib.parse
import urllib.request
from pathlib import Path

from PIL import Image
from playwright.sync_api import sync_playwright

import traces

VIEWPORT = {"width": 1600, "height": 1200}
"""
Call Tree 를 사람이 병목을 찾듯 펼치는 기준이다(작성자가 2026-11-09 대화에서 정했다).
모두 측정에서 나온 값이 아니라 시작값이다. 실제 회차의 그림으로 확인한 뒤 고친다.
"""
# 자식의 Total 이 부모 Total 의 이 비율 이상이면 큰 갈래로 보고 펼친다. 고치면 부모가 눈에 띄게 빨라지는 갈래다
BRANCH_SHARE = 0.20
# 자식의 Total 이 기준을 넘은 진입점 Total 의 이 비율 이상일 때만 펼친다. 부모에 대한 비율만 보면 아주 작은 갈래 안에서도
# 계속 성립해 라이브러리 안쪽까지 수십 단계를 내려간다. 진입점 시간의 20분의 1 아래는 고쳐도 진입점이 거의 빨라지지 않는다
ENTRY_FLOOR_SHARE = 0.05
# 그 줄의 Self 가 자기 Total 의 이 비율 이상이면 그 함수를 병목으로 보고 더 내려가지 않는다
STOP_SELF_SHARE = 0.50
# Diff 의 Call Tree 는 몫이 큰 갈래가 아니라 몫이 많이 변한 갈래를 따라간다. 자식의 몫이 기준에서 비교로 변한 폭(%p)이
# 진입점 몫의 이 비율 이상이면 펼친다. 진입점을 그만큼 움직이지 못한 변화는 회차 사이의 흔들림과 가르기 어렵다(작성자가 2026-11-10 대화에서 정했다)
DIFF_FLOOR_SHARE = 0.05

# 프로파일의 서비스와 그 그림 이름 앞에 붙는 말이다(#204). API 서버는 calltree/api-wall.png, 배치는 calltree/batch-wall.png 다.
# API 서버의 앞말은 #217 부터 붙는다. 그 전의 회차 폴더는 calltree/wall.png 라 lunch-catch/lc-backend 의 진단 절이 두 이름을 다 찾는다
# 배치 서버의 프로파일링은 lunch-catch/lc-backend#1318 부터 붙는다. 그 회차에 그 서비스가 없으면 건너뛴다
# API 서버의 서비스 이름은 lunchcatch-api 다(#247). 그 전의 회차는 lunchcatch 라, 앞의 이름이 없으면 뒤의 이름을 쓴다
SERVICES = {"api-": ("lunchcatch-api", "lunchcatch"), "batch-": ("lunchcatch-batch",)}
PROFILES = {
    "wall": "wall:wall:nanoseconds:cpu:nanoseconds",
    "cpu": "process_cpu:cpu:nanoseconds:cpu:nanoseconds",
    # 메모리 할당이다. 값은 표본 수가 아니라 할당한 바이트다(#241)
    "alloc": "memory:alloc_in_new_tlab_bytes:bytes::",
}
# 할당은 #241 부터 뜬다. 그 전의 회차나 기준에는 없어 건너뛴다. cpu 와 wall 은 없으면 지금처럼 찍다 실패하게 둔다
OPTIONAL_PROFILES = {"alloc"}
# Call Tree 의 표는 보이는 높이만큼의 줄만 그린다(가상 목록). 높이 제한을 풀어도 나머지 줄은 그려지지 않는다.
# 그래서 표를 한 화면씩 내리며 찍어 한 장으로 잇는다. 표를 담은 상자에 표시를 달아 찾는다
# 표시는 달 때마다 앞의 것을 지운다. 스팬을 펼쳐 더 큰 상자가 생기면 표시가 두 상자에 붙어 찾지 못했다(#344)
MARK_TABLE = """() => {
  document.querySelectorAll('[data-capture=table]').forEach(e => e.removeAttribute('data-capture'));
  const boxes = Array.from(document.querySelectorAll('div')).filter(e => e.clientHeight > 200 && e.scrollHeight > e.clientHeight + 20);
  boxes.sort((a, b) => b.scrollHeight - a.scrollHeight);
  if (!boxes.length) return null;
  boxes[0].setAttribute('data-capture', 'table');
  boxes[0].scrollTop = 0;
  return [boxes[0].scrollHeight, boxes[0].clientHeight];
}"""
PERCENTS = re.compile(r"(\d+(?:\.\d+)?)%")


def main():
    args = parse_args()
    if args.ours:
        OURS.update(line.strip() for line in open(args.ours, encoding="utf-8") if line.strip())
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    # 비밀번호는 인자로 받지 않는다. 인자는 도는 동안 호스트의 프로세스 목록에 보인다
    auth = "Basic " + base64.b64encode(f"admin:{os.environ['GRAFANA_PASSWORD']}".encode()).decode()
    with sync_playwright() as p:
        # 컨테이너 안의 localhost 는 호스트가 아니다. Grafana 의 root_url 이 localhost 라 페이지가 그 주소로 파일을 받으므로 호스트로 돌린다
        browser = p.chromium.launch(args=["--host-resolver-rules=MAP localhost host.docker.internal"])
        # 로캘을 주지 않으면 컨테이너 기본값이라 Grafana 가 Intl.NumberFormat 에서 멈춘다
        page = browser.new_page(viewport=dict(VIEWPORT), locale="ko-KR", timezone_id="Asia/Seoul",
                                extra_http_headers={"Authorization": auth})
        # 회차 폴더 안을 종류별로 나눈다(lc-infra #191). 트레이스는 하나마다 폴더를 두어 화면과 로그를 함께 둔다
        api_base = args.grafana.replace("//localhost", "//host.docker.internal")
        services = present_services(api_base, auth, args.run, args.frm, args.to) if args.run else {}
        if args.run and not args.diff_only:
            found = set()
            for prefix, service in services.items():
                # 받은 함수가 그 서비스의 진입점에 없으면 wall 이 큰 진입점을 펼친다(#221)
                fallback = top_entries(api_base, auth, service, args.run, args.frm, args.to)
                kinds = present_kinds(api_base, auth, service, args.run, args.frm, args.to)
                for kind, metric in PROFILES.items():
                    if kind in OPTIONAL_PROFILES and metric not in kinds:
                        print(f"calltree {service} {kind}: 이 회차에 없어 건너뛴다")
                        continue
                    path = out / "calltree" / f"{prefix}{kind}.png"
                    path.parent.mkdir(parents=True, exist_ok=True)
                    # wall 과 cpu 는 나란히 견주게 같은 진입점을 펼친다. alloc 은 그 진입점에 alloc 이 큰 진입점을 더한다.
                    # 느리지 않아도 메모리를 많이 만들어 GC 로 다른 요청을 늦추는 일을 놓치지 않으려는 것이다(작성자가 2026-11-29 대화에서 정했다)
                    extra = top_entries(api_base, auth, service, args.run, args.frm, args.to, kind="alloc") if kind == "alloc" else ()
                    found |= capture_call_tree(page, args.grafana, service, args.run, args.frm, args.to, metric, args.expand, fallback, path, extra)
                    print(f"calltree/{path.name}")
            missing = [name for name in args.expand if name not in found]
            if missing:
                print(f"calltree --expand 의 {', '.join(missing)} 는 어느 서비스의 진입점에도 없다. 함수 이름을 본다", flush=True)
        # 데이터 소스 프록시는 브라우저가 아니라 이 프로세스가 부른다. 컨테이너 안의 localhost 는 호스트가 아니라 호스트로 돌린다
        api = traces.Grafana(args.grafana.replace("//localhost", "//host.docker.internal"), auth)
        # 받은 트레이스는 대상을 모르므로 ID 앞 8자로 폴더 이름을 짓는다
        targets = [(trace_id, trace_id[:8]) for trace_id in args.trace]
        if not targets and args.trace_top > 0 and not args.diff_only:
            chosen, note = traces.select(api, args.frm, args.to, args.trace_top)
            traces.write_list(out / "traces.txt", chosen, note)
            print(f"traces.txt  {len(chosen)} 개" + (f"  {note}" if note else ""))
            targets = [(t["trace_id"], t["slug"]) for t in chosen]
        done = 0
        for n, (trace_id, slug) in enumerate(targets, start=1):
            folder = out / "traces" / f"{n:02d}-{slug}"
            folder.mkdir(parents=True, exist_ok=True)
            done += capture_trace_folder(page, api, args, trace_id, folder)
        # 한 장도 찍지 못했으면 화면이나 연결이 통째로 잘못된 것이라 캡처를 실패로 끝낸다
        if targets and not done:
            raise SystemExit(f"트레이스 {len(targets)} 개를 하나도 찍지 못했다. traces/*/failed.txt 를 본다")
        if args.baseline:
            # 기준 회차에도 그 서비스가 있어야 견준다. 배치 프로파일링 전에 잰 기준이면 앱만 견준다
            base_services = present_services(api_base, auth, args.baseline, args.baseline_from, args.baseline_to, keep_app=False)
            if not base_services:
                # 환경을 다시 띄웠거나 다른 날 잰 기준이다. 실패로 세지 않고 남긴 파일로 찍게 한다(loadtest-diff.sh)
                print(f"diff 기준 회차 {args.baseline} 의 프로파일이 이 Pyroscope 에 없어 건너뛴다. 두 회차의 보관 파일로 scripts/loadtest-diff.sh 가 찍는다")
            for prefix, service in (services.items() if base_services else []):
                if prefix not in base_services:
                    print(f"diff {service}: 기준 회차 {args.baseline} 에 없어 건너뛴다")
                    continue
                # 비교 화면은 두 쪽에 서비스 이름 하나만 쓴다. 기준 회차가 바꾸기 전의 이름이면 보관 파일로 이름을 맞춰 올리는 scripts/loadtest-diff.sh 가 찍는다
                if base_services[prefix] != service:
                    print(f"diff {service}: 기준 회차 {args.baseline} 는 서비스 이름이 {base_services[prefix]} 라 건너뛴다. scripts/loadtest-diff.sh 가 찍는다")
                    continue
                # 고친 함수를 주고 펼칠 함수를 주지 않았으면 그 서비스의 맨 위 진입점에서 wall 이 큰 것을 고른다(#209)
                expand = args.expand or (top_entries(api_base, auth, service, args.run, args.frm, args.to) if args.fixed else [])
                kinds = present_kinds(api_base, auth, service, args.run, args.frm, args.to) & \
                    present_kinds(api_base, auth, service, args.baseline, args.baseline_from, args.baseline_to)
                # 비교 회차에 그 서비스가 없으면 빈 화면을 기다리다 실패한다. 견줄 종류가 하나도 없으면 건너뛴다
                if not kinds:
                    print(f"diff {service}: 이 회차 {args.run} 나 기준 회차 {args.baseline} 에 프로파일이 없어 건너뛴다")
                    continue
                for kind, metric in PROFILES.items():
                    if kind in OPTIONAL_PROFILES and metric not in kinds:
                        print(f"diff {service} {kind}: 이 회차나 기준 회차 {args.baseline} 에 없어 건너뛴다")
                        continue
                    path = out / "diff" / f"{prefix}{kind}.png"
                    path.parent.mkdir(parents=True, exist_ok=True)
                    capture_diff(page, args.grafana, service, args.baseline, args.baseline_from, args.baseline_to,
                                 args.run, args.frm, args.to, metric, expand, args.fixed, path)
                    print(f"diff/{path.name}  {args.baseline} -> {args.run}")
        browser.close()


def parse_args():
    parser = argparse.ArgumentParser()
    parser.add_argument("--grafana", required=True)
    parser.add_argument("--run", help="진단 회차의 프로파일 run 라벨. 주지 않으면 측정 회차라 Call Tree 를 찍지 않는다")
    parser.add_argument("--from", dest="frm", required=True, help="유닉스 밀리초")
    parser.add_argument("--to", required=True, help="유닉스 밀리초")
    parser.add_argument("--out", required=True)
    parser.add_argument("--trace", action="append", default=[])
    # --trace 를 주지 않았을 때 기준을 넘은 줄(API, 릴레이, 워커, 작업)마다 고를 트레이스 수다. 0 이면 고르지 않는다. 기본 3 은 작성자가 2026-11-21 대화에서 정했다
    parser.add_argument("--trace-top", type=int, default=3)
    # 기준을 넘은 API 의 컨트롤러 메서드와 작업 메서드다. 판정(lc-backend #1365)이 넘긴다. 주지 않으면 wall 이 큰 진입점을 펼친다(#221)
    parser.add_argument("--expand", action="append", default=[])
    # 우리 코드의 클래스 이름이 한 줄에 하나씩 든 파일이다. 주면 그림에 우리 코드의 줄과 그 바로 아래의 첫 라이브러리 줄만 남긴다(#221).
    # 프로파일의 함수 이름은 패키지를 뗀 Class.method 라 이름만으로는 우리 코드인지 알 수 없다(lc-backend 의 TRIM_PY)
    parser.add_argument("--ours")
    # 고치기 전 진단 회차다. 주면 그 회차를 기준으로 이 회차를 견준 Diff flame graph 를 찍는다(lc-infra #115)
    parser.add_argument("--baseline", help="기준 회차의 run 라벨")
    parser.add_argument("--baseline-from", help="유닉스 밀리초")
    parser.add_argument("--baseline-to", help="유닉스 밀리초")
    # 그 버전에서 고친 함수다. Diff 의 Call Tree 에서 몫이 거의 변하지 않았어도 그 함수까지 가는 경로를 남긴다. 결과 문서(lc-backend #1128)가 넘긴다
    parser.add_argument("--fixed", action="append", default=[])
    # Diff 만 찍는다. 남긴 두 회차를 다시 올려 찍는 loadtest-diff.sh 가 쓴다(#209). Call Tree 와 트레이스는 찍지 않는다
    parser.add_argument("--diff-only", action="store_true")
    args = parser.parse_args()
    if args.baseline and not (args.baseline_from and args.baseline_to):
        parser.error("--baseline 은 --baseline-from 과 --baseline-to 와 함께 준다")
    if args.baseline and not args.run:
        parser.error("--baseline 은 --run 과 함께 준다")
    if args.fixed and not args.baseline:
        parser.error("--fixed 는 --baseline 과 함께 준다. --expand 를 주지 않으면 진입점을 고른다")
    if args.diff_only and not args.baseline:
        parser.error("--diff-only 는 --baseline 과 함께 준다")
    return args


def present_services(api_base, auth, run, frm, to, keep_app=True):
    # 그 회차(run 꼬리표)에 프로파일이 있는 서비스만 고른다. 앱이 없으면 지금처럼 앱을 찍다 실패하게 앱은 늘 남긴다.
    # 기준 회차는 keep_app=False 로 묻는다. 다른 날 잰 기준은 이 Pyroscope 에 없어, 앱까지 빠지면 Diff 를 건너뛴다
    body = json.dumps({"name": "service_name", "matchers": ['{run="%s"}' % run], "start": int(frm), "end": int(to)}).encode()
    req = urllib.request.Request(api_base.rstrip("/") + "/api/datasources/proxy/uid/pyroscope/querier.v1.QuerierService/LabelValues",
                                 data=body, headers={"Authorization": auth, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as res:
        names = set(json.load(res).get("names", []))
    found = {}
    for prefix, candidates in SERVICES.items():
        name = next((c for c in candidates if c in names), None)
        if name:
            found[prefix] = name
        elif keep_app and prefix == "api-":
            found[prefix] = candidates[0]
    return found


def present_kinds(api_base, auth, service, run, frm, to):
    # 그 회차의 그 서비스에 있는 프로파일 종류(profileTypeID)다. 할당처럼 회차에 따라 없는 종류를 가른다
    body = json.dumps({"name": "__profile_type__", "matchers": ['{service_name="%s",run="%s"}' % (service, run)],
                       "start": int(frm), "end": int(to)}).encode()
    req = urllib.request.Request(api_base.rstrip("/") + "/api/datasources/proxy/uid/pyroscope/querier.v1.QuerierService/LabelValues",
                                 data=body, headers={"Authorization": auth, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as res:
        return set(json.load(res).get("names", []))


# 펼칠 진입점의 수다. Call Tree 맨 위(진입점)에서 wall 이 큰 순으로 고른다. Diff 는 고친 함수를 찾을 때(#209), Call Tree 는 펼칠 함수를 받지 못했을 때(#221) 쓴다
TOP_ENTRIES = 3


def top_entries(api_base, auth, service, run, frm, to, n=TOP_ENTRIES, kind="wall"):
    # 그 회차 그 종류의 맨 위 줄(전체 바로 아래)이 진입점이다. TRIM_PY 가 우리 코드가 일을 시작한 자리부터 남긴다
    body = json.dumps({"profileTypeID": PROFILES[kind], "labelSelector": '{service_name="%s",run="%s"}' % (service, run),
                       "start": int(frm), "end": int(to)}).encode()
    req = urllib.request.Request(api_base.rstrip("/") + "/api/datasources/proxy/uid/pyroscope/querier.v1.QuerierService/SelectMergeStacktraces",
                                 data=body, headers={"Authorization": auth, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as res:
        graph = json.load(res).get("flamegraph") or {}
    levels = graph.get("levels") or []
    if len(levels) < 2:
        return []
    values = [int(v) for v in levels[1].get("values", [])]
    nodes = [(graph["names"][values[i + 3]], values[i + 1]) for i in range(0, len(values), 4)]
    return [name for name, _ in sorted(nodes, key=lambda kv: -kv[1])[:n]]


# 펼친 진입점의 이름을 돌려준다. 받은 함수 가운데 이 Call Tree 의 진입점에 있는 것을 펼치고, 하나도 없으면 fallback 을 펼친다.
# extra 는 그 뒤에 더 펼칠 진입점이다. 이미 펼친 것은 빼고 더한다
def capture_call_tree(page, grafana, service, run, frm, to, metric, expand, fallback, path, extra=()):
    page.set_viewport_size(dict(VIEWPORT))
    query = {"explorationType": "flame-graph", "var-dataSource": "pyroscope", "var-serviceName": service,
             "var-profileMetricId": metric, "from": frm, "to": to, "var-filters": f"run|=|{run}"}
    page.goto(f"{grafana}/a/grafana-pyroscope-app/explore?{urllib.parse.urlencode(query)}",
              wait_until="networkidle", timeout=60000)
    # 라디오 입력이 글자 위를 덮어 글자를 누르면 막힌다. 입력을 직접 누른다
    page.locator("input[id^=option-single]").first.click(force=True)
    page.locator("input[id^=option-callTree]").first.click(force=True)
    page.wait_for_load_state("networkidle")
    hide_menu(page)
    _, texts = read_rows(page)
    entries = {function_name(text) for text in texts}
    given = [name for name in expand if name in entries]
    names = given or [name for name in fallback if name in entries]
    print(f"  {service} 펼친 진입점: {', '.join(names) or '없음'}" + ("" if given else " (wall 이 큰 순)"), flush=True)
    more = [name for name in extra if name in entries and name not in names]
    if more:
        print(f"  {service} 더 펼친 진입점: {', '.join(more)} (alloc 이 큰 순)", flush=True)
        names = names + more
    for name in names:
        expand_hot_branches(page, name)
    page.evaluate("window.scrollTo(0, 0)")
    if names:
        stitch_rows(page, path, names)
    else:
        stitch_table(page, path)
    return set(given)


def expand_hot_branches(page, name):
    """
    기준을 넘은 함수의 줄에서 시작해 사람이 병목을 찾는 순서로 펼친다(작성자가 2026-11-09 대화에서 정했다).
    - 자식 가운데 부모 Total 의 BRANCH_SHARE 이상인 것을 모두 펼친다. 가장 큰 자식 하나만 따라가면 둘째로 큰 갈래가 접힌다
    - 그 자식의 Total 이 진입점 Total 의 ENTRY_FLOOR_SHARE 이상일 때만 펼친다
    - 그 줄의 Self 가 자기 Total 의 STOP_SELF_SHARE 이상이면 더 내려가지 않는다. 시간 대부분이 그 함수 몸에서 나온다
    줄의 함수 이름을 누르면 한 단계 펼쳐지고, 자식이 하나뿐인 사슬은 Grafana 가 이어서 펼친다.
    """
    _, texts = read_rows(page)
    start = next((i for i, text in enumerate(texts) if function_name(text) == name), None)
    if start is None:
        print(f"  {name} 줄이 없다. 그 회차에 그 함수의 표본이 없다", flush=True)
        return
    expand_node(page, start, shares(texts[start])[1] * ENTRY_FLOOR_SHARE)


# 우리 코드의 클래스 이름이다. main 이 --ours 로 채운다. 비어 있으면 어디까지 우리 코드인지 가리지 않는다
OURS = set()


# 함수 이름(Class.method, Outer$Inner.method)의 바깥 클래스가 우리 코드인가
def is_ours(name):
    return not OURS or name.rsplit(".", 1)[0].split("$", 1)[0] in OURS


# 한 줄을 펼치고 큰 갈래의 자식을 차례로 펼친다. 앞의 줄은 펼쳐도 뒤로만 줄이 늘어 그 줄의 자리는 그대로다
def expand_node(page, index, floor):
    rows, texts = read_rows(page)
    self_share, total = shares(texts[index])
    if total == 0 or self_share / total >= STOP_SELF_SHARE:
        return
    if has_children(texts[index]) and not is_expanded(texts, index):
        click_name(rows[index], texts[index])
    ordinal = 0
    while True:
        _, texts = read_rows(page)
        hot = [i for i in direct_children(texts, index)
               if shares(texts[i])[1] >= max(total * BRANCH_SHARE, floor)]
        if ordinal >= len(hot):
            return
        expand_node(page, hot[ordinal], floor)
        ordinal += 1


# 줄마다 브라우저를 오가면 줄이 수백 개일 때 한 단계에 몇 초씩 걸린다. 글자는 한 번에 읽는다.
# scope 를 주지 않으면 문서의 모든 줄에서 첫 줄(표 머리)을 뺀다. 주면 그 표의 줄이고, 머리는 다른 표에 있다
def read_rows(page, scope=""):
    selector, skip = (f"{scope} [role=row]", 0) if scope else ("[role=row]", 1)
    texts = page.evaluate("([s, k]) => Array.from(document.querySelectorAll(s)).slice(k).map(r => r.innerText.replace(/\\n/g, ' '))",
                          [selector, skip])
    rows = page.locator(selector)
    return [rows.nth(i + skip) for i in range(len(texts))], texts


def function_name(text):
    parts = text.lstrip(" \t│├└─").split()
    return parts[0] if parts else ""


def has_children(text):
    return "child" in text


# 줄 끝의 두 비율이 Self 와 Total 이다. 둘 다 프로파일 전체에 대한 비율이다
def shares(text):
    found = [float(value) for value in PERCENTS.findall(text)]
    return (found[-2], found[-1]) if len(found) >= 2 else (0.0, 0.0)



# 바로 아래 줄이 더 깊으면 펼쳐진 줄이다
def is_expanded(texts, index):
    return index + 1 < len(texts) and depth(texts[index + 1]) > depth(texts[index])


# 그 줄 바로 아래 단계의 줄들이다. 그 줄보다 깊은 줄이 이어지는 동안 가장 얕은 깊이의 줄을 고른다
def direct_children(texts, index):
    base = depth(texts[index])
    below = []
    for i in range(index + 1, len(texts)):
        if depth(texts[i]) <= base:
            break
        below.append(i)
    if not below:
        return []
    nearest = min(depth(texts[i]) for i in below)
    return [i for i in below if depth(texts[i]) == nearest]


# 칸이 버튼을 덮어 보통으로 누르면 막힌다. 함수 이름을 단 버튼을 직접 누른다
def click_name(row, text):
    row.get_by_role("button", name=function_name(text), exact=True).first.click(force=True)
    row.page.wait_for_timeout(300)


# 함수 이름 앞의 나무 기호와 빈칸의 길이가 줄의 깊이다
def depth(text):
    return len(text) - len(text.lstrip(" \t│├└─"))


# 왼쪽 메뉴가 화면의 한쪽을 차지한다. 닫아 표가 넓어지게 한다(작성자가 2026-11-09 대화에서 정했다)
def hide_menu(page):
    close = page.get_by_role("button", name="Close menu")
    if close.count():
        close.first.click()
        page.wait_for_timeout(500)


# 그려진 줄마다 표 안에서의 위치, 높이, 글자를 읽는다. 위치는 내린 만큼을 더해 표 맨 위에서 잰다
ROW_SPANS = """(e, scoped) => {
  const top = e.getBoundingClientRect().top;
  const all = scoped ? Array.from(e.querySelectorAll('[role=row]')) : Array.from(document.querySelectorAll('[role=row]')).slice(1);
  return all.map(r => {
    const box = r.getBoundingClientRect();
    return [Math.round(box.top - top + e.scrollTop), Math.round(box.height), r.innerText.replace(/\\n/g, ' ')];
  });
}"""


def stitch_rows(page, path, expand):
    """
    펼친 표에서 볼 줄만 골라 한 장으로 잇는다(작성자가 2026-11-09 대화에서 정했다).
    큰 갈래를 펼치면 Grafana 는 그 아래 자식을 모두 보여 주어, 0.01% 짜리 형제 줄이 그림의 절반을 넘는다.
    그래서 맨 위 total 줄과, 펼친 진입점 안에서 진입점 Total 의 ENTRY_FLOOR_SHARE 이상인 줄만 남긴다.
    표가 스크롤할 때 줄을 다시 그려 화면에서 숨길 수 없으므로, 표를 한 화면씩 내리며 찍은 그림에서 줄을 오려 잇는다.
    """
    sizes = page.evaluate(MARK_TABLE)
    if not sizes:
        page.screenshot(path=str(path), full_page=True)
        return
    bottom = page.locator("[data-capture=table]").bounding_box()
    page.set_viewport_size({"width": VIEWPORT["width"], "height": int(bottom["y"] + bottom["height"]) + 40})
    page.evaluate("window.scrollTo(0, 0)")
    page.evaluate(MARK_TABLE)
    page.wait_for_timeout(500)
    table = page.locator("[data-capture=table]")
    box = table.bounding_box()
    # 펼치며 누른 줄로 표가 내려가 있으면 첫 화면에 표 머리 대신 중간 줄이 찍힌다. 맨 위로 올리고 찍는다
    table.evaluate("e => { e.scrollTop = 0; }")
    page.wait_for_timeout(300)
    first = Image.open(io.BytesIO(page.screenshot(full_page=True)))
    rows = crop_rows(page, table, box, False)
    ordered = [rows[top] for top in sorted(rows)]
    kept = kept_rows([text for text, _ in ordered], expand)
    first_top = int(box["y"] + min(rows) if rows else box["y"])
    pieces = [first.crop((0, 0, first.width, first_top))] + [ordered[i][1] for i in kept]
    canvas = Image.new("RGB", (first.width, sum(piece.height for piece in pieces)), (17, 18, 23))
    y = 0
    for index, piece in enumerate(pieces):
        canvas.paste(piece, (0 if index == 0 else int(box["x"]), y))
        y += piece.height
    canvas.save(path)
    print(f"  {len(ordered) - len(kept)} 줄을 뺐다(진입점 Total 의 {ENTRY_FLOOR_SHARE:.0%} 미만이거나 진입점 바깥)", flush=True)


# 표를 한 화면씩 내리며 찍어 줄마다 그림을 오린다. 표 맨 위에서 잰 줄의 위치를 열쇠로 (글자, 그림) 을 돌려준다
def crop_rows(page, table, box, scoped):
    rows = {}
    # 펼치며 누른 줄로 상자가 내려가 있을 수 있다. 맨 위로 올리고 실제 위치를 읽는다
    scrolled = table.evaluate("e => { e.scrollTop = 0; return e.scrollTop; }")
    page.wait_for_timeout(300)
    while True:
        shot = Image.open(io.BytesIO(page.screenshot(clip=box)))
        scale = shot.height / box["height"]
        for top, height, text in table.evaluate(ROW_SPANS, scoped):
            shown = top - scrolled
            if top not in rows and shown >= 0 and shown + height <= box["height"]:
                rows[top] = (text, shot.crop((0, int(shown * scale), shot.width, int((shown + height) * scale))))
        visible, total = table.evaluate("e => [e.clientHeight, e.scrollHeight]")
        if scrolled + visible >= total:
            return rows
        # 화면 끝에 걸쳐 잘린 줄을 다음 화면에서 온전히 찍도록 한 줄 높이만큼 덜 내린다
        before = scrolled
        scrolled += max(visible - 40, 20)
        # 표 끝에서는 브라우저가 내릴 수 있는 만큼만 내린다. 실제로 내린 위치를 읽어 줄의 자리를 잰다
        scrolled = table.evaluate("(e, y) => { e.scrollTop = y; return e.scrollTop; }", scrolled)
        # 더 내려가지 않았으면 끝이다. 높이를 반올림해 위의 판정이 1px 모자라면 같은 자리를 끝없이 찍었다(#221)
        if scrolled <= before:
            return rows
        page.wait_for_timeout(300)


# 맨 위 total 줄과, 펼친 진입점마다 그 진입점 안에서 진입점 Total 의 ENTRY_FLOOR_SHARE 이상인 줄의 순번이다.
# 우리 코드의 클래스(OURS)를 알면 우리 코드의 줄과 그 바로 아래의 첫 라이브러리 줄만 남긴다. 라이브러리 안쪽은 고칠 수 없어서다.
# 라이브러리를 지나 다시 나온 우리 코드(스프링 프록시 아래의 구현 등)는 남긴다(작성자가 2026-11-26 대화에서 정했다)
def kept_rows(texts, expand):
    kept = {0}
    for start, text in enumerate(texts):
        if function_name(text) not in expand:
            continue
        floor = shares(text)[1] * ENTRY_FLOOR_SHARE
        kept.add(start)
        # 부모 줄을 깊이로 쌓는다. 줄마다 그 줄이 우리 코드인지 함께 둔다
        parents = [(depth(text), True)]
        for i in range(start + 1, len(texts)):
            level = depth(texts[i])
            if level <= depth(text):
                break
            while parents and parents[-1][0] >= level:
                parents.pop()
            ours = is_ours(function_name(texts[i]))
            if shares(texts[i])[1] >= floor and (ours or parents[-1][1]):
                kept.add(i)
            parents.append((level, ours))
    return sorted(kept)


def stitch_table(page, path):
    """
    페이지 위쪽(그래프와 표의 첫 화면)을 찍고, 표를 한 화면씩 내려 그 상자만 찍어 아래에 잇는다.
    마지막 화면은 앞 화면과 겹치는 만큼 잘라 같은 줄이 두 번 나오지 않게 한다.
    """
    sizes = page.evaluate(MARK_TABLE)
    if sizes:
        # 표가 창 아래로 넘치면 그 부분은 찍히지 않고 검게 나온다. 창을 표 아래까지 늘린다
        bottom = page.locator("[data-capture=table]").bounding_box()
        page.set_viewport_size({"width": VIEWPORT["width"], "height": int(bottom["y"] + bottom["height"]) + 40})
        page.evaluate("window.scrollTo(0, 0)")
        sizes = page.evaluate(MARK_TABLE)
    page.wait_for_timeout(500)
    first = Image.open(io.BytesIO(page.screenshot(full_page=True)))
    if not sizes:
        first.save(path)
        return
    total, visible = sizes
    table = page.locator("[data-capture=table]")
    box = table.bounding_box()
    top = int(box["y"] + box["height"])
    pieces = [first.crop((0, 0, first.width, top))]
    scrolled = 0
    # 트레이스의 스팬 목록은 내려가며 줄을 그릴 때마다 상자가 길어진다. 높이를 단계마다 다시 읽는다
    while scrolled + visible < (total := table.evaluate("e => e.scrollHeight")):
        step = min(visible, total - visible - scrolled)
        scrolled += step
        table.evaluate("(e, y) => { e.scrollTop = y; }", scrolled)
        page.wait_for_timeout(300)
        shot = Image.open(io.BytesIO(page.screenshot(clip=box)))
        pieces.append(shot.crop((0, shot.height - step, shot.width, shot.height)).resize((int(box["width"]), step)) if shot.width != int(box["width"]) else shot.crop((0, shot.height - step, shot.width, shot.height)))
    height = sum(piece.height for piece in pieces)
    canvas = Image.new("RGB", (first.width, height), (17, 18, 23))
    y = 0
    for index, piece in enumerate(pieces):
        canvas.paste(piece, (0 if index == 0 else int(box["x"]), y))
        y += piece.height
    canvas.save(path)


# 비교 쪽의 시간 범위는 밀리초를 받지 않고 지난 6시간으로 남는다. 두 쪽 모두 ISO 시각으로 준다
def iso(ms):
    return datetime.datetime.fromtimestamp(int(ms) / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def capture_diff(page, grafana, service, base_run, base_from, base_to, run, frm, to, metric, expand, fixed, path):
    """
    고치기 전 회차(기준)와 고친 뒤 회차(비교)의 Diff flame graph 를 찍는다. 늘어난 함수는 빨강, 줄어든 함수는 초록이다.
    두 쪽의 회차와 구간, 견줄 구간을 모두 URL 로 준다. 견줄 구간은 두 회차의 구간 전체다.
    화면의 Auto-select 는 기준 회차의 앞 1/4 과 비교 회차의 뒤 1/4 만 골라, 회차 끝에 돈 작업이 그림에서 빠졌다(#347).
    두 회차의 조건(부하, 데이터 규모, 구간 길이)이 같아야 견줄 수 있다. 비율로 견주므로 전체 크기보다 몫의 변화를 본다.
    expand 를 주면 나눈 보기 대신 Single 보기(전체 폭)의 Call Tree 를 그 함수부터 몫이 많이 변한 갈래만 펼쳐 찍는다.
    나눈 보기의 반쪽 폭에서는 깊은 줄의 함수 이름이 들여쓰기에 밀려 잘리고, 펼친 Call Tree 가 오른쪽 반의 내용을 모두 담는다.
    expand 가 없으면 나눈 보기의 첫 화면을 찍는다(작성자가 2026-11-10 대화에서 정했다).
    fixed 의 함수는 몫이 거의 변하지 않았어도 그 함수까지 가는 경로를 펼쳐 남긴다. 고쳤는데 몫이 그대로인 것도 보이게 하려는 것이다.
    """
    page.set_viewport_size(dict(VIEWPORT))
    query = {"explorationType": "diff-flame-graph", "var-dataSource": "pyroscope", "var-serviceName": service,
             "var-profileMetricId": metric,
             "from": iso(base_from), "to": iso(base_to), "var-filtersBaseline": f"run|=|{base_run}",
             "comparisonFrom": iso(frm), "comparisonTo": iso(to), "var-filtersComparison": f"run|=|{run}",
             "diffFrom": iso(base_from), "diffTo": iso(base_to), "diffFrom-2": iso(frm), "diffTo-2": iso(to)}
    page.goto(f"{grafana}/a/grafana-pyroscope-app/explore?{urllib.parse.urlencode(query)}",
              wait_until="networkidle", timeout=60000)
    page.wait_for_function("() => (document.body.innerText.match(/avg = /g) || []).length >= 2", timeout=60000)
    hide_menu(page)
    page.wait_for_function("() => !document.body.innerText.includes('Select both the baseline')", timeout=60000)
    page.wait_for_load_state("networkidle")
    # 두 쪽으로 나뉜 보기의 오른쪽을 Call Tree 로 둔다. 왼쪽 표는 함수마다 기준과 비교의 몫을, 오른쪽은 그 차이를 호출 경로로 보여 준다(작성자가 2026-11-09 대화에서 정했다).
    # 그래프를 다시 그리는 동안 누르면 Flame Graph 로 돌아가므로 표가 뜰 때까지 다시 누른다
    for _ in range(10):
        page.locator("input[id^=option-callTree]").nth(1).click(force=True)
        page.wait_for_timeout(1000)
        if page.evaluate("() => Array.from(document.querySelectorAll('table')).some(t => t.getBoundingClientRect().x > innerWidth / 2)"):
            break
    else:
        print("  오른쪽 Call Tree 가 뜨지 않아 보이는 그대로 찍는다", flush=True)
    if not expand:
        page.screenshot(path=str(path), full_page=True)
        return
    # Single 로 바꾸면 오른쪽에서 고른 Call Tree 가 전체 폭으로 남는다
    page.locator("input[id^=option-single]").first.click(force=True)
    for _ in range(10):
        page.wait_for_timeout(1000)
        if page.evaluate(MARK_DIFF_TREE):
            break
    else:
        print("  Single 보기의 Call Tree 가 뜨지 않아 보이는 그대로 찍는다", flush=True)
        page.screenshot(path=str(path), full_page=True)
        return
    # 검색을 비우면 펼친 줄이 모두 접혀, 고친 함수의 경로는 변한 갈래를 펼치기 전에 읽는다
    paths = [(name, names) for name in expand for function in fixed for names in fixed_paths(page, name, function)]
    for name in expand:
        expand_changes(page, name)
    for name, names in paths:
        expand_path(page, name, names)
    stitch_diff_tree(page, path, expand, fixed)


DIFF_TREE = "[data-capture=diff-tree]"
# Single 보기의 Call Tree 표와 그 표를 내리는 상자에 표시를 단다. 표 머리는 줄이 하나인 다른 표라 줄이 가장 많은 표를 고른다
MARK_DIFF_TREE = """() => {
  const tables = Array.from(document.querySelectorAll('table'));
  if (!tables.length) return false;
  tables.sort((a, b) => b.querySelectorAll('[role=row]').length - a.querySelectorAll('[role=row]').length);
  tables[0].setAttribute('data-capture', 'diff-tree');
  let box = tables[0].parentElement;
  while (box && !['auto', 'scroll'].includes(getComputedStyle(box).overflowY)) box = box.parentElement;
  (box || tables[0]).setAttribute('data-capture-box', 'diff-tree');
  return true;
}"""


# 줄의 이름 뒤 두 비율이 기준과 비교의 몫이다. 그 차이(%p)의 크기와, 둘 가운데 큰 몫을 돌려준다
def diff_change(text):
    found = [float(value) for value in PERCENTS.findall(text)]
    return (abs(found[1] - found[0]), max(found[0], found[1])) if len(found) >= 2 else (0.0, 0.0)


def expand_changes(page, name):
    """
    Diff 의 Call Tree 를 기준을 넘은 함수의 줄에서 시작해 몫이 많이 변한 갈래를 따라 펼친다(작성자가 2026-11-10 대화에서 정했다).
    자식의 변한 폭이 진입점 몫의 DIFF_FLOOR_SHARE 이상이면 펼치고, 그런 자식이 없으면 멈춘다. 이 표에는 Self 가 없어 Self 로는 멈추지 않는다.
    크지만 변하지 않은 갈래는 열지 않고, 새로 생긴 작은 갈래는 변한 폭이 크면 연다.
    """
    _, texts = read_rows(page, DIFF_TREE)
    start = next((i for i, text in enumerate(texts) if function_name(text) == name), None)
    if start is None:
        print(f"  {name} 줄이 없다. 두 회차에 그 함수의 표본이 없다", flush=True)
        return
    expand_change(page, start, diff_change(texts[start])[1] * DIFF_FLOOR_SHARE)


def expand_change(page, index, floor):
    rows, texts = read_rows(page, DIFF_TREE)
    if has_children(texts[index]) and not is_expanded(texts, index):
        click_name(rows[index], texts[index])
    ordinal = 0
    while True:
        _, texts = read_rows(page, DIFF_TREE)
        changed = [i for i in direct_children(texts, index) if diff_change(texts[i])[0] >= floor]
        if ordinal >= len(changed):
            return
        expand_change(page, changed[ordinal], floor)
        ordinal += 1


def fixed_paths(page, entry, function):
    """
    검색 칸에 함수 이름을 넣으면 Grafana 가 그 함수까지 가는 경로를 모두 펼친다. 진입점 아래에서 그 함수까지의 함수 이름을 차례로 돌려준다.
    그 함수가 진입점 아래 여러 곳에서 불리면 경로도 여럿이다. 읽은 뒤 검색을 비운다.
    """
    search = page.get_by_placeholder("Search...").first
    search.fill(function)
    page.wait_for_timeout(2000)
    page.evaluate(MARK_DIFF_TREE)
    _, texts = read_rows(page, DIFF_TREE)
    search.fill("")
    page.wait_for_timeout(2000)
    page.evaluate(MARK_DIFF_TREE)
    paths, stack = [], []
    for text in texts:
        while stack and depth(stack[-1]) >= depth(text):
            stack.pop()
        stack.append(text)
        names = [function_name(row) for row in stack]
        if names[-1] == function and entry in names[:-1]:
            paths.append(names[names.index(entry) + 1:])
    if not paths:
        print(f"  {function} 이 {entry} 아래에 없다. 두 회차에 그 경로의 표본이 없다", flush=True)
    return paths


# 진입점에서 함수 이름을 차례로 따라 내려가며 접힌 줄을 누른다
def expand_path(page, entry, names):
    _, texts = read_rows(page, DIFF_TREE)
    index = next((i for i, text in enumerate(texts) if function_name(text) == entry), None)
    for name in names:
        if index is None:
            return
        rows, texts = read_rows(page, DIFF_TREE)
        if has_children(texts[index]) and not is_expanded(texts, index):
            click_name(rows[index], texts[index])
            _, texts = read_rows(page, DIFF_TREE)
        index = next((i for i in direct_children(texts, index) if function_name(texts[i]) == name), None)


# 맨 위 total 줄, 펼친 진입점, 그 안에서 변한 폭이 하한 이상인 줄과 고친 함수, 그 줄까지 가는 경로의 줄이다.
# 자식이 하나뿐이고 몫이 같은 줄이 이어지는 사슬은 첫 줄과 끝 줄만 남긴다(작성자가 2026-11-10 대화에서 정했다).
# 변화가 잎에서 나면 위의 모든 줄이 같은 변화를 이어받아 Lettuce 의 대기 사슬처럼 수십 줄이 남는다
def kept_changes(texts, expand, fixed):
    kept = {0}
    for start, text in enumerate(texts):
        if function_name(text) not in expand:
            continue
        floor = diff_change(text)[1] * DIFF_FLOOR_SHARE
        kept.add(start)
        path = {depth(text): start}
        for i in range(start + 1, len(texts)):
            if depth(texts[i]) <= depth(text):
                break
            path = {d: row for d, row in path.items() if d < depth(texts[i])}
            path[depth(texts[i])] = i
            if diff_change(texts[i])[0] >= floor or function_name(texts[i]) in fixed:
                kept.update(path.values())
    # 고친 함수와, 바로 아래 줄이 남지 않는 줄은 사슬의 끝이라 뺄 수 없다
    return [i for i in sorted(kept)
            if not (chain_middle(texts, i) and i + 1 in kept and function_name(texts[i]) not in fixed)]


# 위 줄과 이 줄이 모두 자식이 하나뿐이고, 위 줄, 이 줄, 아래 줄의 기준과 비교의 몫이 같으면 사슬의 가운데다
def chain_middle(texts, index):
    if index < 1 or index + 1 >= len(texts):
        return False
    above, row, below = texts[index - 1], texts[index], texts[index + 1]
    if not (depth(above) < depth(row) < depth(below) and ONE_CHILD in above and ONE_CHILD in row):
        return False
    return PERCENTS.findall(above)[:2] == PERCENTS.findall(row)[:2] == PERCENTS.findall(below)[:2]


ONE_CHILD = "1 child,"


def stitch_diff_tree(page, path, expand, fixed):
    """
    펼친 Call Tree 에서 볼 줄만 골라 표 자리에 길게 잇는다. 오려 잇는 방법은 진단의 Call Tree(stitch_rows)와 같다.
    """
    holder = page.locator("[data-capture-box=diff-tree]")
    # 창을 늘리면 위쪽 그래프가 다시 배치되어 상자가 더 내려간다. 상자 바닥이 창 안에 들 때까지 늘린다.
    # 창 밖으로 나간 부분은 찍히지 않아 줄의 높이와 그림의 높이가 어긋난다
    for _ in range(5):
        bottom = holder.bounding_box()
        need = int(bottom["y"] + bottom["height"]) + 40
        if need <= page.viewport_size["height"]:
            break
        page.set_viewport_size({"width": VIEWPORT["width"], "height": need})
        page.evaluate("window.scrollTo(0, 0)")
        # 창 크기를 바꾸면 표를 다시 그려 표시가 사라진다. 다시 단다
        page.evaluate(MARK_DIFF_TREE)
        page.wait_for_timeout(500)
    box = holder.bounding_box()
    # 전체 페이지로 찍으면 Grafana 가 표를 다시 그려 펼친 줄이 접힌다. 창을 표 아래까지 늘려 두었으니 창만 찍는다
    first = Image.open(io.BytesIO(page.screenshot()))
    rows = crop_rows(page, holder, box, True)
    if not rows:
        first.save(path)
        return
    ordered = [rows[top] for top in sorted(rows)]
    kept = kept_changes([text for text, _ in ordered], expand, fixed)
    pieces = [ordered[i][1] for i in kept]
    top = int(box["y"] + min(rows))
    canvas = Image.new("RGB", (first.width, max(first.height, top + sum(piece.height for piece in pieces))), (17, 18, 23))
    canvas.paste(first, (0, 0))
    # 표의 첫 화면을 지우고 고른 줄을 그 자리부터 잇는다
    canvas.paste((17, 18, 23), (int(box["x"]), top, int(box["x"] + box["width"]), canvas.height))
    y = top
    for piece in pieces:
        canvas.paste(piece, (int(box["x"]), y))
        y += piece.height
    canvas.save(path)
    print(f"  {len(ordered) - len(kept)} 줄을 뺐다(변한 폭이 진입점 몫의 {DIFF_FLOOR_SHARE:.0%} 미만, 진입점 바깥, 사슬의 가운데)", flush=True)


def capture_trace_folder(page, api, args, trace_id, folder):
    """
    트레이스 하나의 화면, 로그 화면, 로그 글을 그 폴더에 찍고 찍었으면 1, 건너뛰었으면 0 을 돌려준다(#344).
    한 장이 실패해도 회차의 나머지는 쓸 수 있어 캡처 전체를 실패로 만들지 않는다. 실패하면 한 번 다시 연다.
    두 번 다 실패하면 그 순간의 화면(failed.png)과 까닭(failed.txt)을 남긴다. 결과 문서는 없는 그림을 - 로 적는다.
    """
    for attempt in (1, 2):
        try:
            capture_trace(page, args.grafana, trace_id, args.frm, args.to, folder / "trace.png")
            capture_logs(page, args.grafana, trace_id, args.frm, args.to, folder / "logs.png")
            lines = traces.write_logs(folder / "logs.txt", api, trace_id, args.frm, args.to)
            print(f"traces/{folder.name}  {trace_id}  로그 {lines} 줄")
            return 1
        except Exception as e:
            reason = str(e).splitlines()[0][:300] if str(e) else type(e).__name__
            if attempt == 1:
                print(f"traces/{folder.name}  {trace_id}  화면 실패, 다시 연다: {reason}", flush=True)
                continue
            # 다시 연 그림이 반쯤 남지 않게 지운다. 이 트레이스의 칸은 비고 failed.txt 가 까닭을 갖는다
            for name in ("trace.png", "logs.png", "logs.txt"):
                (folder / name).unlink(missing_ok=True)
            failed_evidence(page, folder, reason)
            print(f"traces/{folder.name}  {trace_id}  화면 실패(건너뜀): {reason}", flush=True)
    return 0


def failed_evidence(page, folder, reason):
    # 실패한 순간에 화면이 무엇을 보였는지 남긴다. 트레이스를 찾지 못했는지, 늦게 그렸는지를 다음에 가른다
    text = ""
    try:
        page.screenshot(path=str(folder / "failed.png"), full_page=True)
        text = page.evaluate("() => document.body.innerText")[:4000]
    except Exception as e:
        text = f"화면을 남기지 못했다: {str(e).splitlines()[0][:200]}"
    (folder / "failed.txt").write_text(f"{reason}\n\n{text}\n", encoding="utf-8")


# 트레이스 화면의 패널이다. 이것이 뜨기 전에는 Critical path 단추도 없다
TRACE_PANEL = '[data-testid="data-testid Panel header Trace"]'


def wait_trace_panel(page):
    """
    트레이스 패널이 뜰 때까지 기다린다. 뜨지 않으면 화면의 경고 글을 까닭에 담아 실패로 넘긴다(#344).
    전에는 Critical path 단추를 30초 기다리다 끝나 화면이 무엇을 보였는지 알 수 없었다.
    """
    try:
        page.locator(TRACE_PANEL).first.wait_for(state="visible", timeout=60000)
    except Exception:
        alerts = [t.strip() for t in page.get_by_role("alert").all_inner_texts() if t.strip()]
        raise RuntimeError("트레이스 패널이 60초 안에 뜨지 않았다" + (f": {' / '.join(alerts)[:200]}" if alerts else ""))


def capture_trace(page, grafana, trace_id, frm, to, path):
    page.set_viewport_size(dict(VIEWPORT))
    panes = {"a": {"datasource": "tempo", "queries": [{"refId": "A", "datasource": {"type": "tempo", "uid": "tempo"},
                                                         "queryType": "traceql", "query": trace_id}],
                   "range": {"from": frm, "to": to}}}
    page.goto(f"{grafana}/explore?schemaVersion=1&orgId=1&panes={urllib.parse.quote(json.dumps(panes))}",
              wait_until="networkidle", timeout=60000)
    page.wait_for_timeout(1500)
    hide_menu(page)
    wait_trace_panel(page)
    page.get_by_test_id("data-testid explore-toolbar-content-outline-button").click()
    page.evaluate(HIDE_ABOVE_TRACE)
    # 임계 경로는 끝나는 시각을 실제로 늦춘 스팬의 사슬이다. 사람이 처음 보는 자리라 강조한다. 다른 스팬은 숨기지 않는다
    page.get_by_text("Critical path", exact=True).click()
    page.wait_for_timeout(500)
    open_slowest_critical_leaf(page)
    clear_tooltip(page)
    stitch_table(page, path)


def clear_tooltip(page):
    """
    누른 버튼 위에 마우스가 남으면 그라파나가 버튼 설명 말풍선을 띄워 스팬 목록의 첫 줄을 가린다(lc-infra #193).
    마우스를 화면 왼쪽 위 끝으로 옮겨 말풍선이 사라진 뒤에 찍는다. 말풍선이 없으면 기다리지 않는다.
    """
    page.mouse.move(0, 0)
    tooltip = page.get_by_role("tooltip")
    if tooltip.count():
        tooltip.first.wait_for(state="hidden", timeout=5000)
    page.wait_for_timeout(300)


def capture_logs(page, grafana, trace_id, frm, to, path):
    """
    그 트레이스 ID 가 든 로그를 Explore 의 Loki 로 열어 찍는다. Grafana 의 트레이스 -> 로그 연결과 같은 쿼리다.
    로그 목록도 보이는 만큼만 그려 트레이스 화면처럼 한 화면씩 내려 잇는다.
    """
    page.set_viewport_size(dict(VIEWPORT))
    panes = {"a": {"datasource": "loki", "queries": [{"refId": "A", "datasource": {"type": "loki", "uid": "loki"},
                                                        "expr": traces.LOG_QUERY.format(trace_id=trace_id)}],
                   "range": {"from": frm, "to": to}}}
    page.goto(f"{grafana}/explore?schemaVersion=1&orgId=1&panes={urllib.parse.quote(json.dumps(panes))}",
              wait_until="networkidle", timeout=60000)
    page.wait_for_timeout(1500)
    hide_menu(page)
    stitch_table(page, path)


"""
쿼리 편집기와 노드 그래프는 트레이스 위에서 한 화면의 절반을 차지한다. 트레이스 패널만 남기고 숨긴다.
쿼리 편집기는 트레이스 패널과 함께 담은 가장 가까운 상자를 찾아, 그 아래에서 트레이스 패널을 담지 않은 것을 숨긴다.
노드 그래프는 트레이스 패널을 담지 않는 가장 큰 바깥 상자까지 올라가 숨긴다.
"""
HIDE_ABOVE_TRACE = """() => {
  const trace = document.querySelector('[data-testid="data-testid Panel header Trace"]');
  const query = document.querySelector('[data-testid="query-editor-rows"]');
  if (!trace || !query) return;
  let common = query;
  while (!common.contains(trace)) common = common.parentElement;
  for (const child of common.children) if (!child.contains(trace)) child.style.display = 'none';
  let graph = document.querySelector('[data-testid="data-testid Panel header Node graph"]');
  while (graph && graph.parentElement && !graph.parentElement.contains(trace)) graph = graph.parentElement;
  if (graph && !graph.contains(trace)) graph.style.display = 'none';
}"""
# 그려진 스팬 줄마다 키, 이름 칸의 글자, 자식이 있는지, 임계 경로에 드는지를 읽는다
SPAN_ROWS = """() => Array.from(document.querySelectorAll('[data-item-key$="--bar"]')).map(r => {
  const name = r.querySelector('button[title]');
  return [r.getAttribute('data-item-key'), name ? name.innerText.replace(/\\n/g, ' ') : '',
          !!r.querySelector('[data-testid="icon-arrow-down"], [data-testid="icon-arrow-right"]'),
          !!r.querySelector('[data-testid="SpanBar--criticalPath"]')];
})"""
DURATION = re.compile(r"\(([\d.]+)(μs|ms|s)\)\s*$")
UNIT_MS = {"μs": 0.001, "ms": 1.0, "s": 1000.0}


def open_slowest_critical_leaf(page):
    """
    임계 경로에서 자식이 없는 스팬 가운데 가장 오래 걸린 것을 펼쳐 속성(쿼리문, 키 등)이 보이게 한다(작성자가 2026-11-09 대화에서 정했다).
    자식이 있는 스팬은 그 시간이 자식에게서 나오므로 실제로 일한 끝 스팬을 고른다.
    스팬 줄도 보이는 만큼만 그려지므로 상자를 한 화면씩 내리며 모든 줄을 읽는다.
    """
    sizes = page.evaluate(MARK_TABLE)
    if not sizes:
        return
    total, visible = sizes
    box = page.locator("[data-capture=table]")
    spans, scrolled = {}, 0
    while True:
        for key, name, has_children, critical in page.evaluate(SPAN_ROWS):
            match = DURATION.search(name)
            if critical and not has_children and match:
                spans[key] = float(match.group(1)) * UNIT_MS[match.group(2)]
        if scrolled + visible >= (total := box.evaluate("e => e.scrollHeight")):
            break
        scrolled += visible
        box.evaluate("(e, y) => { e.scrollTop = y; }", scrolled)
        page.wait_for_timeout(300)
    if not spans:
        return
    slowest = max(spans, key=spans.get)
    for y in range(0, total, visible):
        box.evaluate("(e, y) => { e.scrollTop = y; }", y)
        page.wait_for_timeout(300)
        row = page.locator(f'[data-item-key="{slowest}"] button[title]')
        if row.count():
            row.first.click(force=True)
            page.wait_for_timeout(500)
            return


if __name__ == "__main__":
    main()
