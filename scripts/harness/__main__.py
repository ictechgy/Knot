# SPDX-License-Identifier: GPL-3.0-only
"""CLI entry point for the Knot Native Engine lean verification harness."""
import argparse
import json
import sys

sys.dont_write_bytecode = True

from . import EXIT_ENV_OR_EVIDENCE, EXIT_FAIL, EXIT_LOOP_BREAK, EXIT_PASS, repo_root
from .checks import run_checks
from .doctor import run_doctor
from .drive import run_drive
from .evidence import record_and_check_loop, verify_evidence_dir


def _emit(payload):
    print(json.dumps(payload, indent=2, sort_keys=True, ensure_ascii=False))


def main(argv=None):
    parser = argparse.ArgumentParser(prog="python3 -B -m scripts.harness")
    parser.add_argument("--root", default=None, help="Repository root override")
    sub = parser.add_subparsers(dest="command", required=True)

    p_doc = sub.add_parser("doctor", help="Read-only environment & safety preflight")
    p_doc.add_argument("--strict-checkout", action="store_true")

    p_chk = sub.add_parser("check", help="Run fast deterministic Hard Gates")
    p_chk.add_argument("--only", default=None, help="Comma-separated subset of checks")
    p_chk.add_argument("--base", default=None, help="Base git ref for diff & anti-weakening")

    p_drv = sub.add_parser("drive", help="Run allowlisted synthetic test/sanitizer suite")
    p_drv.add_argument("--suite", required=True, choices=["fast", "cpp-sanitizers", "swift-focus", "package"])
    p_drv.add_argument("--run-id", default=None)
    p_drv.add_argument("--base", default=None)
    p_drv.add_argument("--filter", dest="test_filter", default=None)

    p_ev = sub.add_parser("evidence", help="Verify HEAD-bound evidence")
    ev_sub = p_ev.add_subparsers(dest="ev_cmd", required=True)
    p_ev_v = ev_sub.add_parser("verify", help="Verify evidence.json under a run directory")
    p_ev_v.add_argument("--run-dir", required=True)
    p_ev_v.add_argument("--require-clean", action="store_true")

    p_lb = sub.add_parser("loop-check", help="Record failure signature & evaluate Loop Break circuit breaker")
    p_lb.add_argument("--stage", required=True)
    p_lb.add_argument("--scenario", required=True)
    p_lb.add_argument("--invariant", default="")
    p_lb.add_argument("--error-code", default="fail")
    p_lb.add_argument("--symbol", default="")
    p_lb.add_argument("--detail", default="")
    p_lb.add_argument("--review-round", type=int, default=0)
    p_lb.add_argument("--tier", type=int, default=2)
    p_lb.add_argument("--net-prod-loc", type=int, default=0)
    p_lb.add_argument("--dry-run", action="store_true")

    args = parser.parse_args(argv)
    root = repo_root(args.root)

    try:
        if args.command == "doctor":
            res = run_doctor(root, strict_checkout=args.strict_checkout)
            _emit(res)
            return EXIT_PASS if res["status"] == "PASS" else EXIT_ENV_OR_EVIDENCE

        if args.command == "check":
            only = [x.strip() for x in args.only.split(",") if x.strip()] if args.only else None
            res = run_checks(root, only=only, base=args.base)
            _emit(res)
            return EXIT_PASS if res["status"] == "PASS" else EXIT_FAIL

        if args.command == "drive":
            res = run_drive(root, args.suite, run_id=args.run_id, base=args.base, test_filter=args.test_filter)
            _emit(res)
            verdict = res["record"]["verdict"]
            return EXIT_PASS if verdict in ("PASS", "PROVISIONAL") else EXIT_FAIL

        if args.command == "evidence" and args.ev_cmd == "verify":
            res = verify_evidence_dir(root, args.run_dir, require_clean=args.require_clean)
            _emit(res)
            return EXIT_PASS if res["status"] == "PASS" else EXIT_ENV_OR_EVIDENCE

        if args.command == "loop-check":
            res = record_and_check_loop(
                root,
                stage=args.stage,
                scenario=args.scenario,
                invariant=args.invariant,
                error_code=args.error_code,
                symbol=args.symbol,
                detail=args.detail,
                review_round=args.review_round,
                tier=args.tier,
                net_prod_loc=args.net_prod_loc,
                record=not args.dry_run,
            )
            _emit(res)
            return EXIT_LOOP_BREAK if res["tripped"] else EXIT_PASS
    except (ValueError, KeyError, OSError) as exc:
        _emit({"status": "ERROR", "error": str(exc)})
        return EXIT_ENV_OR_EVIDENCE
    return EXIT_ENV_OR_EVIDENCE


if __name__ == "__main__":
    raise SystemExit(main())
