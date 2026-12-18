#!/usr/bin/env python3
"""4D GitHub Issue workflow, web-form polish sync, and AI full-form validation CLI."""
from __future__ import annotations
import argparse, json, os, pwd, re, signal, subprocess, sys, tempfile
from pathlib import Path

REPO = "taozhe6/ProxyPulse"
REPO_ROOT = Path(__file__).resolve().parents[1]
PRIORITIES = ("P0", "P1", "P2", "P3")
TYPES = ("type:bug", "type:feature", "type:improvement", "type:task")
AREAS = ('area:probe', 'area:network', 'area:remote', 'area:uiux')
STATUSES = ("status:ready", "status:in-progress", "status:triage", "status:needs-decision", "status:blocked")
PRIORITY_RANK = {name: idx for idx, name in enumerate(PRIORITIES)}
SECTIONS = (("status:ready", "READY 可即刻领单"), ("status:in-progress", "IN-PROGRESS 开发中互斥锁"),
            ("status:triage", "TRIAGE 待分诊取证"), ("status:needs-decision", "DECISION 待拍板分岔"), ("status:blocked", "BLOCKED 外部挂起与实机留证"))
DECISION_RE = re.compile(r"^\s*(?:(?:[-*+]|\d+[.)])\s+)?(\*\*D\d+\b[^*\n]*\*\*|D\d+\b[^:：\n]*)(.*)$")
FORM_PRIO_RE = re.compile(r"###\s*初始优先级\s+([\s\S]*?)(?=\n###\s|\Z)")
FORM_AREA_SEC_RE = re.compile(r"###\s*所属模块域\s+([\s\S]*?)(?=\n###\s|\Z)")
FORM_AREA_TOKEN_RE = re.compile(r"\b(area:(?:probe|network|remote|uiux))\b")
LABEL_SPECS = (('P0', 'B60205', '紧急阻断：数据安全风险、凭据暴露或核心服务不可用'), ('P1', 'F97316', '高优排期：主链路受损或近期高频刚需'), ('P2', '2563EB', '常规迭代：标准功能演进、体验打磨与常规维护'), ('P3', '64748B', '远期储备：低频长尾优化或探索构想'), ('type:bug', 'D73A4A', '故障缺陷'), ('type:improvement', '006B75', '体验与架构调优'), ('type:feature', '0E8A16', '新能力立项'), ('type:task', '5319E7', '工程维护'), ('area:probe', '1D76DB', '异步探测代次校验、IPv4/IPv6 双源出口与断连基线'), ('area:network', '5319E7', '主代理 TUN 与辅助虚拟网卡只读识别分离'), ('area:remote', '006B75', '远端节点与跨机状态联动探测'), ('area:uiux', 'BFD4F2', 'NSPanel 菜单栏界面、Sheet 交互与零抢焦刷新'), ('status:triage', 'EDEDED', '待分诊'), ('status:needs-decision', 'FBCA04', '待拍板'), ('status:ready', '008672', '可开工'), ('status:in-progress', '1D76DB', '进行中'), ('status:blocked', 'D93F0B', '外部挂起'))
TPL_MAP = {"type:bug": "1-bug.yml", "type:improvement": "2-improvement.yml", "type:feature": "3-feature.yml", "type:task": "4-task.yml"}
TPL_FIELD_RE = re.compile(r"-\s*type:\s*(?:textarea|input)\s*\n\s*id:\s*([A-Za-z0-9_-]+)\s*\n\s*attributes:\s*\n\s*label:\s*\"([^\"]+)\"")
BAD_EVIDENCE_RE = re.compile(r"issue-evidence/(?:(?:tree|blob)/issue-evidence/)?(?:archives\b|[A-Za-z0-9_.-]+/(?:archives\b|\d{6,}))")
NO_RESPONSE_VALUES = ("_no response_", "*no response*", "no response")
EMPTY_SEC_RE = re.compile(r"\n*#{2,3}\s+[^\n]+\n+\s*(?:_No response_|\*No response\*)\s*(?=\n+#{2,3}\s|\Z)", re.IGNORECASE)


def strip_no_response_sections(body: str) -> str:
    return EMPTY_SEC_RE.sub("", body or "").strip()


def required_form_labels(full_type: str) -> list[str]:
    tpl_text = (Path(__file__).resolve().parents[1] / ".github/ISSUE_TEMPLATE" / TPL_MAP[full_type]).read_text(encoding="utf-8")
    return [lbl for fid, lbl in TPL_FIELD_RE.findall(tpl_text) if fid != "evidence_dir"]


def has_filled_section(body: str, label: str) -> bool:
    match = re.search(rf"(?ms)^#{{2,3}}\s*{re.escape(label)}\s*\n(.*?)(?=^#{{2,3}}\s|\Z)", body)
    val = match.group(1).strip() if match else ""
    return bool(val and val.lower() not in NO_RESPONSE_VALUES)


def validate_ai_form_body(full_type: str, body: str) -> None:
    missing = [f"### {lbl}" for lbl in required_form_labels(full_type) if not has_filled_section(body, lbl)]
    if missing:
        raise SystemExit(f"AI create 须填齐表单全部项目（证据文件夹按实际选填），缺失或为空: {', '.join(missing)}")
    if BAD_EVIDENCE_RE.search(body):
        raise SystemExit("证据目录须使用纯数字单号路径 issues/<单号>/，禁止日期或 archives 目录名。")


def run_gh(args: list[str], timeout: int = 30, input_text: str | None = None) -> str:
    env = {**os.environ, "HOME": pwd.getpwuid(os.getuid()).pw_dir, "GH_PROMPT_DISABLED": "1"}
    env["PATH"] = f"/opt/homebrew/bin:/usr/local/bin:{env.get('PATH', '/usr/bin:/bin')}"
    proc = subprocess.Popen(["gh", *args], env=env, stdin=subprocess.PIPE if input_text is not None else None,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
    try:
        out, _ = proc.communicate(input=input_text, timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
        raise
    if proc.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args)} failed ({proc.returncode}): {out.strip()}")
    return out.strip()


def split_dimensions(names: list[str]) -> dict[str, list[str]]:
    known = (*PRIORITIES, *TYPES, *AREAS, *STATUSES)
    return {"priority": [x for x in names if x in PRIORITIES], "type": [x for x in names if x in TYPES],
            "area": [x for x in names if x in AREAS], "status": [x for x in names if x in STATUSES], "unknown": [x for x in names if x not in known]}


def validate_open_issue(issue: dict) -> list[str]:
    d = split_dimensions([lbl["name"] for lbl in issue["labels"]])
    probs = [f"{k}={d[k]}" for k in ("priority", "type", "status") if len(d[k]) != 1]
    return probs + (["missing area:*"] if not d["area"] else []) + ([f"unknown={d['unknown']}"] if d["unknown"] else [])


def extract_decisions(body: str) -> list[str]:
    raw = [f"{m.group(1).strip('* ')}: {m.group(2).strip().lstrip('：:').strip()}".rstrip(": ") for ln in body.splitlines() if (m := DECISION_RE.match(ln))]
    return [s[:140] + ("..." if len(s) > 140 else "") for s in raw]


def sort_key(issue: dict) -> tuple[int, int]:
    return (min((PRIORITY_RANK[l["name"]] for l in issue["labels"] if l["name"] in PRIORITY_RANK), default=99), issue["number"])


def has_label(issue: dict, name: str) -> bool:
    return any(lbl["name"] == name for lbl in issue["labels"])


def fetch_open_issues() -> list[dict]:
    pages = json.loads(run_gh(["api", "--paginate", "--slurp", f"repos/{REPO}/issues?state=open&per_page=100"]))
    items = [{"number": x["number"], "title": x["title"], "labels": x["labels"], "body": x.get("body") or "",
              "url": x["html_url"], "updatedAt": x["updated_at"]} for page in pages for x in page if "pull_request" not in x]
    return sorted(items, key=sort_key)


def normalize_prefixed(val: str, prefix: str, allowed: tuple[str, ...]) -> str:
    full = val if val.startswith(f"{prefix}:") else f"{prefix}:{val}"
    if full not in allowed:
        raise SystemExit(f"Invalid {prefix}: {val} (allowed: {', '.join(allowed)})")
    return full


def normalize_areas(val: str) -> tuple[str, ...]:
    return tuple(normalize_prefixed(x.strip(), "area", AREAS) for x in val.split(",") if x.strip())


def apply_atomic_labels(num: int, priority: str = "", issue_type: str = "", status: str = "", areas: tuple[str, ...] = ()) -> list[str]:
    if priority and priority not in PRIORITIES:
        raise SystemExit(f"Invalid priority: {priority} (allowed: {', '.join(PRIORITIES)})")
    nt, ns = (normalize_prefixed(issue_type, "type", TYPES) if issue_type else ""), (normalize_prefixed(status, "status", STATUSES) if status else "")
    cur = {lbl["name"] for lbl in json.loads(run_gh(["issue", "view", str(num), "--repo", REPO, "--json", "labels"]))["labels"]}
    tgt = set(cur)
    tgt = ((tgt - set(PRIORITIES)) | {priority}) if priority else tgt
    tgt = ((tgt - set(TYPES)) | {nt}) if nt else tgt
    tgt = ((tgt - set(STATUSES)) | {ns}) if ns else tgt
    tgt = ((tgt - set(AREAS)) | set(areas)) if areas else tgt
    add, rem = sorted(tgt - cur), sorted(cur - tgt)
    if add or rem:
        run_gh(["issue", "edit", str(num), "--repo", REPO, *[x for l in add for x in ("--add-label", l)], *[x for l in rem for x in ("--remove-label", l)]])
    return sorted(tgt)


def cmd_init_labels(_args: argparse.Namespace) -> None:
    for name, color, desc in LABEL_SPECS:
        run_gh(["label", "create", name, "--repo", REPO, "--color", color, "--description", desc, "--force"])
    print(f"已同步 {len(LABEL_SPECS)} 个四维正交标签至 {REPO}。")


def print_bucket(status_lbl: str, header: str, bucket: list[dict]) -> None:
    print(f"\n[{header}] ({len(bucket)})")
    for i in bucket:
        d = split_dimensions([l["name"] for l in i["labels"]])
        print(f"  #{i['number']:<3} [{(d['priority'] or ['P?'])[0]}][{(d['type'] or ['?'])[0].removeprefix('type:')}][{','.join(a.removeprefix('area:') for a in d['area'])}] {i['title']}")
        for dl in extract_decisions(i["body"]) if status_lbl == "status:needs-decision" else ():
            print(f"       -> {dl}")


def cmd_board(args: argparse.Namespace) -> None:
    issues = fetch_open_issues()
    bad = {i["number"]: v for i in issues if (v := validate_open_issue(i))}
    if args.json:
        print(json.dumps({"repo": REPO, "issues": issues, "violations": bad}, ensure_ascii=False, indent=2))
        return
    print(f"{REPO} Open Issues: {len(issues)} | 4D Schema Audit: {'PASS' if not bad else f'WARN ({bad})'}")
    for st, hdr in SECTIONS:
        if bucket := [i for i in issues if has_label(i, st)]:
            print_bucket(st, hdr, bucket)


def cmd_decisions(_args: argparse.Namespace) -> None:
    for i in [x for x in fetch_open_issues() if has_label(x, "status:needs-decision")]:
        print(f"#{i['number']} {i['title']} ({i['url']})")
        for dl in extract_decisions(i["body"]):
            print(f"  - {dl}")


def cmd_decide(args: argparse.Namespace) -> None:
    run_gh(["issue", "comment", str(args.number), "--repo", REPO, "--body", args.comment])
    print(f"已更新 #{args.number} -> {apply_atomic_labels(args.number, status=args.status)}")


def cmd_next(args: argparse.Namespace) -> None:
    ready = [i for i in fetch_open_issues() if has_label(i, "status:ready") and sort_key(i)[0] <= PRIORITY_RANK[args.max_priority]]
    if not ready:
        print("当前无满足条件的 status:ready 工单。")
        return
    if args.claim:
        apply_atomic_labels(ready[0]["number"], status="status:in-progress")
    print(run_gh(["issue", "view", str(ready[0]["number"]), "--repo", REPO, "--comments"]))


def sync_single_form_issue(i: dict, apply_changes: bool) -> None:
    d, body = split_dimensions([l["name"] for l in i["labels"]]), i["body"] or ""
    pm, am = FORM_PRIO_RE.search(body), FORM_AREA_SEC_RE.search(body)
    ph = re.search(r"\b(P[0-3])\b", pm.group(1)) if pm else None
    prio = ph.group(1) if (ph and not d["priority"]) else ""
    areas = tuple(dict.fromkeys(FORM_AREA_TOKEN_RE.findall(am.group(1)))) if (am and not d["area"]) else ()
    cleaned = strip_no_response_sections(body)
    body_dirty = bool(cleaned and cleaned != body.strip())
    if not (prio or areas or body_dirty) or not apply_changes:
        return
    if prio or areas:
        print(f"Form Sync #{i['number']} -> {apply_atomic_labels(i['number'], priority=prio, areas=areas)}")
    if body_dirty:
        with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False, encoding="utf-8") as tf:
            tf.write(cleaned + "\n")
            tmp_p = Path(tf.name)
        try:
            run_gh(["issue", "edit", str(i["number"]), "--repo", REPO, "--body-file", str(tmp_p)])
        finally:
            tmp_p.unlink(missing_ok=True)


def cmd_patrol(args: argparse.Namespace) -> None:
    for i in fetch_open_issues():
        sync_single_form_issue(i, args.apply)


def cmd_set(args: argparse.Namespace) -> None:
    print(f"#{args.number} -> {apply_atomic_labels(args.number, priority=args.priority, issue_type=args.type, status=args.status, areas=normalize_areas(args.area) if args.area else ())}")


def cmd_create(args: argparse.Namespace) -> None:
    ft, fs, fa = normalize_prefixed(args.type, "type", TYPES), normalize_prefixed(args.status, "status", STATUSES), normalize_areas(args.area)
    from_stdin = args.body_file == "-"
    body_text = sys.stdin.read() if from_stdin else (Path(args.body_file).read_text(encoding="utf-8") if args.body_file else args.body)
    validate_ai_form_body(ft, body_text)
    body_arg = ["--body-file", "-" if from_stdin else str(Path(args.body_file))] if args.body_file else ["--body", args.body]
    cmd = ["issue", "create", "--repo", REPO, "--title", args.title, "--label", ",".join([args.priority, ft, *fa, fs]), *body_arg]
    print(run_gh(cmd, input_text=body_text) if from_stdin else run_gh(cmd))


def cmd_close(args: argparse.Namespace) -> None:
    cur = json.loads(run_gh(["issue", "view", str(args.number), "--repo", REPO, "--json", "labels"]))["labels"]
    if st := [l["name"] for l in cur if l["name"] in STATUSES]:
        run_gh(["issue", "edit", str(args.number), "--repo", REPO, *[x for s in st for x in ("--remove-label", s)]])
    print(run_gh(["issue", "close", str(args.number), "--repo", REPO, "--reason", args.reason, *(["--comment", args.comment] if args.comment else [])]))


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("init-labels").set_defaults(func=cmd_init_labels)
    b = sub.add_parser("board"); b.add_argument("--json", action="store_true"); b.set_defaults(func=cmd_board)
    sub.add_parser("decisions").set_defaults(func=cmd_decisions)
    dc = sub.add_parser("decide"); dc.add_argument("number", type=int); dc.add_argument("--comment", required=True); dc.add_argument("--status", default="ready"); dc.set_defaults(func=cmd_decide)
    nx = sub.add_parser("next"); nx.add_argument("--claim", action="store_true"); nx.add_argument("--max-priority", default="P3", choices=PRIORITIES); nx.set_defaults(func=cmd_next)
    pt = sub.add_parser("patrol"); pt.add_argument("--apply", action="store_true"); pt.set_defaults(func=cmd_patrol)
    st = sub.add_parser("set"); st.add_argument("number", type=int); st.add_argument("--priority", default="", choices=("", *PRIORITIES)); st.add_argument("--type", default=""); st.add_argument("--status", default=""); st.add_argument("--area", default=""); st.set_defaults(func=cmd_set)
    cr = sub.add_parser("create"); cr.add_argument("--title", required=True); cr.add_argument("--priority", required=True, choices=PRIORITIES); cr.add_argument("--type", required=True); cr.add_argument("--area", required=True); cr.add_argument("--status", required=True)
    bg = cr.add_mutually_exclusive_group(required=True); bg.add_argument("--body", default=""); bg.add_argument("--body-file", default=""); cr.set_defaults(func=cmd_create)
    cl = sub.add_parser("close"); cl.add_argument("number", type=int); cl.add_argument("--reason", default="completed", choices=("completed", "not planned")); cl.add_argument("--comment", default=""); cl.set_defaults(func=cmd_close)
    return p


if __name__ == "__main__":
    a = build_parser().parse_args()
    a.func(a)
