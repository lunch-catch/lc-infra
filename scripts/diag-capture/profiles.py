#!/usr/bin/env python3
#
# 진단 회차의 프로파일을 Pyroscope 에서 꺼내 파일 하나로 남기고, 그 파일을 다시 Pyroscope 에 올린다 (#199).
# 환경을 내리면 Pyroscope 와 함께 프로파일이 사라져, 다른 날 잰 다음 버전과 Diff 로 견줄 수 없어서다.
#
#   profiles.py export  --pyroscope <주소> --run <회차> --from <ms> --to <ms> --out <파일.tar.gz>
#   profiles.py restore --pyroscope <주소> --archive <파일.tar.gz>
#
# 주소는 Pyroscope 의 HTTP 주소다. 캡처는 그라파나의 데이터 소스 프록시(.../api/datasources/proxy/uid/pyroscope)를 준다.
# 다시 올릴 때도 같은 프록시를 준다. 1시간이 지난 회차는 기본 설정의 Pyroscope 가 거절해, scripts/loadtest-replay.sh 가 띄운 다시 보기용 구성에 올린다(#203).
# 그라파나 비밀번호는 환경변수 GRAFANA_PASSWORD 로 받는다. 없으면 인증 없이 묻는다.
#
# 앱은 10초씩 떠서 그 묶음을 시작 시각(초) 한 점으로 보낸다(lunch-catch/lc-backend 의 loadtest/lib/common.sh, PROFILE_SH).
# 그래서 묶음이 찍힌 초를 시계열 질의로 찾고, 그 초를 1ms 앞뒤로 걸친 창으로 물어 묶음 하나씩 꺼낸다. 애플리케이션 서버가 여럿이면 같은 초에 찍힌 묶음은 합쳐진다.
# 시계열이 돌려주는 시각은 시작 시각을 맞추는 방식에 따라 한 칸 어긋나, 그 앞뒤 한 초도 함께 묻는다. 빈 초는 버린다.
# 한 초 안에서 끝나는 창은 Pyroscope 가 경계를 초로 맞추며 "시작이 끝보다 늦다" 로 막기도 해서 초 경계를 걸친다.
# 옛 질의(/pyroscope/render)는 시각을 초와 밀리초로 어림해 읽어 쓰지 않는다.
# 받은 값은 나노초라 보낼 때의 표본 간격으로 나눠 표본 수로 되돌린다. 보낼 때와 같은 꼴(folded)이라 그대로 다시 올린다.
#
import argparse
import base64
import io
import json
import os
import sys
import tarfile
import time
import urllib.parse
import urllib.request

# 프로파일의 서비스다. 앱은 lunchcatch-api, 배치는 lunchcatch-batch 다(#204, #247). 배치 서버의 프로파일링은 lunch-catch/lc-backend#1318 부터 붙는다.
# 앱의 이름은 #247 전에 lunchcatch 였다. 그 회차도 보관하게 둘 다 묻는다
SERVICES = ("lunchcatch-api", "lunchcatch", "lunchcatch-batch")
# 다시 올릴 때 바꾸기 전의 앱 이름을 지금 이름으로 올린다. 비교 화면은 두 쪽에 서비스 이름 하나만 써, 이름이 다르면 두 회차를 견줄 수 없다
RENAMED = {"lunchcatch": "lunchcatch-api"}
# 종류마다 Pyroscope 의 프로파일 종류, 보낼 때의 초당 표본 수, 보낼 이름의 끝말, 단위다. PROFILE_SH 의 send 와 같아야 한다.
# 할당(#241)은 표본 수가 아니라 할당한 바이트라 초당 표본 수가 없다(None). 값을 바꾸지 않고 그대로 남긴다
KINDS = {
    "cpu": ("process_cpu:cpu:nanoseconds:cpu:nanoseconds", 100, "cpu", "samples"),
    "wall": ("wall:wall:nanoseconds:cpu:nanoseconds", 20, "wall", "samples"),
    "alloc": ("memory:alloc_in_new_tlab_bytes:bytes::", None, "alloc_in_new_tlab_bytes", "bytes"),
}


def request(base, path, body=None, content_type=None):
    req = urllib.request.Request(base.rstrip("/") + path, data=body)
    if content_type:
        req.add_header("Content-Type", content_type)
    password = os.environ.get("GRAFANA_PASSWORD")
    if password:
        req.add_header("Authorization", "Basic " + base64.b64encode(f"admin:{password}".encode()).decode())
    with urllib.request.urlopen(req, timeout=120) as r:
        return r.read()


def selector(service, run):
    return '{service_name="%s",run="%s"}' % (service, run)


def query(base, service, kind, run, start_ms, end_ms, path, **extra):
    body = dict({"profileTypeID": KINDS[kind][0], "labelSelector": selector(service, run), "start": start_ms, "end": end_ms}, **extra)
    return json.loads(request(base, "/querier.v1.QuerierService/" + path, json.dumps(body).encode(), "application/json"))


def candidate_seconds(base, service, kind, run, start_ms, end_ms):
    data = query(base, service, kind, run, start_ms, end_ms, "SelectSeries", step=1)
    seen = {int(p["timestamp"]) // 1000 for s in data.get("series", []) for p in s.get("points", []) if float(p.get("value", 0)) > 0}
    # 앞뒤 한 초를 더하면 회차 구간 밖의 묶음도 들어와 회차 전체의 합과 어긋난다. 구간 안의 초만 남긴다
    return sorted(t for t in {t + d for t in seen for d in (-1, 0, 1)} if start_ms <= t * 1000 <= end_ms)


def stacks(base, service, kind, run, start_ms, end_ms):
    graph = query(base, service, kind, run, start_ms, end_ms, "SelectMergeStacktraces").get("flamegraph")
    if not graph:
        return {}
    return folded({"names": graph["names"], "levels": [[int(v) for v in lv.get("values", [])] for lv in graph["levels"]]})


def folded(fb):
    # flamebearer 의 층마다 [x 의 차, 합, 자기 몫, 이름] 이 넷씩 놓인다. 자식은 부모의 x 구간 안에 있다
    names, spans, out = fb["names"], [], {}
    for depth, level in enumerate(fb["levels"]):
        row, x = [], 0
        for i in range(0, len(level), 4):
            x += level[i]
            total, own, name = level[i + 1], level[i + 2], level[i + 3]
            if depth == 0:
                path = []
            else:
                parent = next(p for p in spans[depth - 1] if p[0] <= x < p[1] or p[0] == x == p[1])
                path = parent[2] + [names[name]]
            row.append((x, x + total, path))
            if own and path:
                key = ";".join(path)
                out[key] = out.get(key, 0) + own
            x += total
        spans.append(row)
    return out


def to_samples(stacks, rate):
    if rate is None:
        return {k: v for k, v in stacks.items() if v > 0}
    period = 1e9 / rate
    return {k: round(v / period) for k, v in stacks.items() if round(v / period) > 0}


def settled_total(base, service, kind, run, start_ms, end_ms, rate, wait=15, tries=8):
    # 회차가 막 끝나면 마지막 묶음이 아직 보이지 않을 수 있다. 회차 전체의 합이 두 번 연달아 같아질 때까지 기다린다
    last = None
    for _ in range(tries):
        now = sum(to_samples(stacks(base, service, kind, run, start_ms, end_ms), rate).values())
        if now == last:
            return now
        last = now
        time.sleep(wait)
    return last


def read_batches(path):
    # 앱이 Pyroscope 로 묶음을 보낼 때 남긴 줄이다(lunch-catch/lc-backend#1343). "batch <서비스> <종류> <from> <until>" 이다.
    # Pyroscope 는 묶음을 from 한 점에 찍고 until 은 돌려주지 않아, 원래 until 은 이 파일에서만 안다.
    # 애플리케이션 서버 여럿이 같은 초에 보낸 묶음은 Pyroscope 안에서 합쳐져 그 가운데 가장 늦은 until 을 쓴다
    until = {}
    try:
        lines = open(path, encoding="utf-8").read().splitlines()
    except OSError:
        return until
    for line in lines:
        parts = line.split()
        if len(parts) == 5 and parts[0] == "batch" and parts[3].isdigit() and parts[4].isdigit():
            key = (parts[1], parts[2], int(parts[3]))
            until[key] = max(until.get(key, 0), int(parts[4]))
    return until


def export(args):
    # 서비스마다 <서비스>/<종류>/<초>.folded 로 나눠 둔다(#204). 프로파일이 없는 서비스(배치를 뜨지 않은 회차)는 넣지 않는다
    files, manifest = {}, {"run": args.run, "from": args.from_ms, "to": args.to_ms, "services": {}}
    # 회차 폴더(--out 의 폴더)에 앱이 남긴 묶음 목록이 있으면 묶음마다 원래 until 을 적는다
    until = read_batches(os.path.join(os.path.dirname(os.path.abspath(args.out)), "profile-batches.txt"))
    for service in SERVICES:
        kinds = {}
        for kind, (_, rate, _, _) in KINDS.items():
            seconds = candidate_seconds(args.pyroscope, service, kind, args.run, args.from_ms, args.to_ms)
            if not seconds:
                continue
            whole = settled_total(args.pyroscope, service, kind, args.run, args.from_ms, args.to_ms, rate)
            batches, total = [], 0
            for t in seconds:
                batch = to_samples(stacks(args.pyroscope, service, kind, args.run, t * 1000 - 1, t * 1000 + 1), rate)
                if not batch:
                    continue
                files[f"{service}/{kind}/{t}.folded"] = "".join(f"{k} {v}\n" for k, v in sorted(batch.items())).encode()
                n = sum(batch.values())
                batch_meta = {"at": t, "samples": n}
                if (service, kind, t) in until:
                    batch_meta["until"] = until[(service, kind, t)]
                batches.append(batch_meta)
                total += n
            # 묶음의 합이 회차 전체를 한 번에 물은 합과 같아야 빠진 묶음이 없다. 반올림 탓의 작은 차이는 남는다
            kinds[kind] = {"sample_rate": rate, "batches": batches, "samples": total, "whole_samples": whole}
            unit = "표본" if rate else "바이트"
            print(f"profile {service} {kind} {len(batches)} 묶음 {total} {unit} (회차 전체 {whole})")
        if kinds:
            manifest["services"][service] = {"kinds": kinds}
    if not files:
        print("profile 이 회차의 프로파일이 없다. 프로파일링을 붙이지 않은 회차면 그대로 둔다")
        return 2
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        for name, data in [("manifest.json", json.dumps(manifest, ensure_ascii=False, indent=1).encode())] + sorted(files.items()):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    # 다 쓴 뒤에 바꿔 끼운다. 쓰다 멈추면 같은 경로의 앞 파일이 그대로 남는다
    tmp = args.out + ".tmp"
    with open(tmp, "wb") as f:
        f.write(buf.getvalue())
    os.replace(tmp, args.out)
    print(f"profile {args.out} {len(buf.getvalue())} 바이트")
    return 0


def restore(args):
    with tarfile.open(args.archive) as tar:
        manifest = json.load(tar.extractfile("manifest.json"))
        run = manifest["run"]
        # 서비스가 나뉘기 전(#204 전)의 파일은 앱(lunchcatch) 하나이고 <종류>/<초>.folded 로 놓였다
        if "services" in manifest:
            layout = {service: (meta["kinds"], f"{service}/") for service, meta in manifest["services"].items()}
        else:
            layout = {"lunchcatch": (manifest["kinds"], "")}
        for service, (kinds, prefix) in layout.items():
            name = RENAMED.get(service, service)
            for kind, meta in kinds.items():
                for b in meta["batches"]:
                    data = tar.extractfile(f"{prefix}{kind}/{b['at']}.folded").read()
                    # 할당은 초당 표본 수가 없다. 이름의 끝말과 단위로 Pyroscope 가 메모리 할당으로 받는다
                    _, _, suffix, units = KINDS[kind]
                    q = urllib.parse.urlencode({"name": f"{name}.{suffix}{{run={run}}}", "from": b["at"], "until": b.get("until", b["at"] + 10),
                                                "format": "folded", "sampleRate": meta["sample_rate"] or 100, "spyName": "javaspy",
                                                "units": units, "aggregationType": "sum"})
                    request(args.pyroscope, "/ingest?" + q, data)
                print(f"restore {run} {name} {kind} {len(meta['batches'])} 묶음 {meta['samples']} {'표본' if meta['sample_rate'] else '바이트'}")
    return 0


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    e = sub.add_parser("export")
    e.add_argument("--pyroscope", required=True)
    e.add_argument("--run", required=True)
    e.add_argument("--from", dest="from_ms", type=int, required=True)
    e.add_argument("--to", dest="to_ms", type=int, required=True)
    e.add_argument("--out", required=True)
    r = sub.add_parser("restore")
    r.add_argument("--pyroscope", required=True)
    r.add_argument("--archive", required=True)
    args = p.parse_args()
    sys.exit(export(args) if args.cmd == "export" else restore(args))


if __name__ == "__main__":
    main()
