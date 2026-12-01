"""
부하 시험 회차의 대시보드를 로컬 브라우저로 찍어 PNG 로 남긴다(lc-infra #284).

예전에는 Grafana 렌더 API(/render/d/<uid>)를 불러 모니터링 서버의 렌더러(Chromium)가 그렸다. 모니터링 서버(t4g.small)는
렌더링 동안 1분 부하가 8 을 넘고 남은 메모리가 바닥나 캡처가 실패하거나 SSM 이 멈췄다(#83, #284). 그래서 그리는 일은
이 컨테이너의 브라우저가 맡고, 모니터링 서버는 패널의 질의에만 답한다.

    GRAFANA_PASSWORD=<admin 비밀번호> python dashboards.py --grafana http://localhost:13000 --from <ms> --to <ms> \
        --out <폴더> --width 1600 --item <uid>=<폴더 안의 경로>=<높이> ...

대시보드 하나에 한 장이다. 하나씩 차례로 찍는다. 동시에 열면 모니터링 서버에 질의가 한꺼번에 몰린다.
한 줄에 하나씩 "ok <uid> <너비>x<높이> <바이트>" 나 "fail <uid> <까닭>" 을 내고, 하나라도 실패하면 1 로 끝난다.
"""
import argparse
import base64
import os
import sys
import time
import urllib.parse
from pathlib import Path

from playwright.sync_api import sync_playwright

# 패널이 질의 중이면 Grafana 가 이 표시를 띄운다. 모두 사라져야 그래프가 다 그려진 것이다
LOADING = '[aria-label="Panel loading bar"], [data-testid="data-testid Panel loading bar"]'
# 패널마다의 질의 상한이 120 초라 그보다 조금 길게 기다린다
LOAD_TIMEOUT_MS = 150_000
# 패널이 하나라도 그려졌는지 본다. 대시보드가 뜨기 전에 로딩 표시가 0 이라 그것만 보면 빈 화면을 찍는다
PANEL = '[data-viz-panel-key], [data-testid="data-testid panel content"], .react-grid-item'
# 키오스크의 아래 띠 높이보다 넉넉한 여유다
FOOTER_PX = 120
# 질의가 끝난 뒤 그래프를 그리는 시간이다
SETTLE_MS = 1_500


def main():
    args = parse_args()
    out = Path(args.out)
    # 비밀번호는 인자로 받지 않는다. 인자는 도는 동안 호스트의 프로세스 목록에 보인다
    auth = "Basic " + base64.b64encode(f"admin:{os.environ['GRAFANA_PASSWORD']}".encode()).decode()
    failed = 0
    with sync_playwright() as p:
        # 컨테이너 안의 localhost 는 호스트가 아니다. Grafana 의 root_url 이 localhost 라 그 주소를 호스트로 돌린다(capture.py 와 같다)
        browser = p.chromium.launch(args=["--host-resolver-rules=MAP localhost host.docker.internal"])
        # 로캘을 주지 않으면 컨테이너 기본값이라 Grafana 가 Intl.NumberFormat 에서 멈춘다
        page = browser.new_page(viewport={"width": args.width, "height": 900}, locale="ko-KR",
                                timezone_id="Asia/Seoul", extra_http_headers={"Authorization": auth})
        for item in args.item:
            uid, rel, height = item.split("=", 2)
            path = out / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            started = time.time()
            try:
                shoot(page, args, uid, int(height), path)
                print(f"ok {uid} {args.width}x{height} {path.stat().st_size} {time.time() - started:.0f}s", flush=True)
            except Exception as e:  # 한 장이 실패해도 나머지는 찍는다
                failed += 1
                path.unlink(missing_ok=True)
                print(f"fail {uid} {type(e).__name__}: {str(e).splitlines()[0][:200]}", flush=True)
        browser.close()
    sys.exit(1 if failed else 0)


def shoot(page, args, uid, height, path):
    # 대시보드 전체가 한 화면에 들어오게 높이를 맞춘다. 높이는 패널 배치로 잰 값이다(loadtest-snapshot.sh 의 dash_height)
    # 키오스크의 "Powered by Grafana" 띠가 화면 아래에 붙어 있어, 딱 맞추면 마지막 패널을 가린다. 여유를 두어 띠를 패널 밑으로 보낸다
    page.set_viewport_size({"width": args.width, "height": height + FOOTER_PX})
    # kiosk 는 값 없이 붙여야 메뉴와 머리가 빠진다. kiosk= 로 넘기면 키오스크로 보지 않아 패널 폭이 줄고 아래가 잘린다
    query = urllib.parse.urlencode({"orgId": 1, "from": args.frm, "to": args.to, "tz": "Asia/Seoul"}) + "&kiosk"
    # 대시보드는 실시간 연결과 자동 새로 고침으로 네트워크가 잠잠해지지 않을 수 있다. 문서가 뜨면 패널을 기다린다
    page.goto(f"{args.grafana}/d/{uid}/x?{query}", wait_until="domcontentloaded", timeout=LOAD_TIMEOUT_MS)
    page.wait_for_selector(PANEL, timeout=LOAD_TIMEOUT_MS)
    # 로딩 표시가 잠깐 사라졌다 다시 뜰 수 있어, 표시가 없는 상태가 이어지는지 두 번 본다
    for _ in range(2):
        page.wait_for_timeout(SETTLE_MS)
        page.wait_for_function(f"() => document.querySelectorAll('{LOADING}').length === 0", timeout=LOAD_TIMEOUT_MS)
    page.screenshot(path=str(path), full_page=True)


def parse_args():
    parser = argparse.ArgumentParser()
    parser.add_argument("--grafana", required=True)
    parser.add_argument("--from", dest="frm", required=True, help="유닉스 밀리초")
    parser.add_argument("--to", required=True, help="유닉스 밀리초")
    parser.add_argument("--out", required=True)
    parser.add_argument("--width", type=int, default=1600)
    parser.add_argument("--item", action="append", default=[], help="<uid>=<폴더 안의 경로>=<높이>")
    return parser.parse_args()


if __name__ == "__main__":
    main()
