#!/usr/bin/env python3
"""Compare native raster RTL with the canonical SRR and check fragment II1.

Run with Python 3, a C++17 compiler and Icarus Verilog. Tool discovery follows
rtl-check.py, including NANO_GPU_RTL_TOOLS and tools available on PATH. These
are renderer unit tests; texture-cache, SDRAM, full-device fit and clock timing
require their separate integration and qualification checks.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
HDL = runpy.run_path(str(ROOT / "scripts/rtl-check.py"))


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build/rtl-renderer")
    args = parser.parse_args()
    build = args.build_dir.resolve()
    build.mkdir(parents=True, exist_ok=True)
    report_path = build / "results.json"
    # Failure must not leave a passing report from an earlier source revision.
    report_path.unlink(missing_ok=True)

    rtl = [ROOT / name for name in (
        "rtl/gpu/nano_sdp16.sv", "rtl/uv_mult.v", "rtl/uv_pipeline.v",
        "rtl/gpu/nano_fragment_pipeline.sv", "rtl/gpu/nano_tile_renderer.sv",
        "rtl/gpu/nano_sdp32.sv", "rtl/gpu/nano_sdp36.sv", "rtl/gpu/nano_record_setup.sv")]
    benches = {top: ROOT / "rtl/tests" / name for top, name in (
        ("nano_tile_testbench", "tile_renderer_tb.sv"),
        ("nano_record_setup_tb", "record_setup_tb.sv"),
        ("nano_tile_fault_tb", "tile_renderer_fault_tb.sv"),
        ("nano_fragment_throughput_tb", "fragment_throughput_tb.sv"),
        ("nano_tile_quantize_tb", "tile_quantize_tb.sv"),
        ("nano_sdp32_tb", "sdp32_tb.sv"),
        ("nano_tile_coefficient_throughput_tb", "tile_coefficient_throughput_tb.sv"),
        ("nano_fragment_coordinate_skid_tb", "fragment_coordinate_skid_tb.sv"),
        ("nano_fragment_conservative_ready_tb", "fragment_conservative_ready_tb.sv"),
        ("nano_tile_attachment_pair_tb", "tile_attachment_pair_tb.sv"),
        ("nano_tile_rectangle_pair_tb", "tile_rectangle_pair_tb.sv"))}
    generator_source = ROOT / "rtl/tests/generate_tile_vectors.cpp"
    draw_unit = ROOT / "rtl/tests/tile_draw_unit.sv"
    tests = [generator_source, draw_unit] + list(benches.values())
    oracle = [ROOT / "reference/src" / name for name in (
        "setup.cpp", "renderer.cpp", "hw_protocol.cpp", "hw_walker2d.cpp")]
    inputs = rtl + tests + oracle + [ROOT / "scripts" / name for name in (
        "rtl-renderer-check.py", "rtl-check.py", "rtl-generate-rom.py")]
    inputs += sorted((ROOT / "reference/include").rglob("*.hpp"))
    inputs += sorted((ROOT / "rtl/generated").glob("reciprocal_seed_*.hex"))
    hashes = {str(path.relative_to(ROOT)): digest(path) for path in inputs}

    seed = build / "seed_rom.v"
    HDL["run"]([sys.executable, str(ROOT / "scripts/rtl-generate-rom.py"), str(seed)],
               build / "rom-generation.log")
    generator = build / ("generate-tile-vectors.exe" if os.name == "nt" else "generate-tile-vectors")
    compiler = shlex.split(os.environ.get("CXX", "c++"))
    # ORACLE_ONLY excludes every C++ GPU hardware-block implementation from
    # this executable; the expected pixels come from RenderMode::Monolithic.
    HDL["run"](compiler + ["-std=c++17", "-O2", "-Wall", "-Wextra",
        "-DNANO_GPU_ORACLE_ONLY", "-I" + str(ROOT / "reference/include"),
        str(generator_source)] + list(map(str, oracle)) + ["-o", str(generator)],
        build / "oracle-compile.log")
    vectors = build / "tile-vectors.txt"
    setups = build / "setup-vectors.txt"
    print(HDL["run"]([str(generator), str(vectors), str(setups)], build / "oracle-generation.log").strip())
    sources = [rtl[0], rtl[1], seed] + rtl[2:]
    results = []

    def compile_bench(top):
        HDL["run"](HDL["tool"]("iverilog") + ["-g2012", "-s", top, "-o", str(build / (top + ".vvp"))] +
                   list(map(str, sources + [draw_unit, benches[top]])), build / (top + "-compile.log"))

    def simulate(job):
        top, name, arguments = job
        return HDL["run"](HDL["tool"]("vvp") + [str(build / (top + ".vvp"))] + arguments, build / (name + ".log"))

    # Independent single-threaded simulations: the long tile comparison runs
    # as slices of its vector file, everything side by side.
    slices = 4
    jobs = [("nano_tile_testbench", f"nano_tile_testbench-{i}",
             ["+vectors=" + str(vectors), f"+shard={i}", f"+shards={slices}"]) for i in range(slices)]
    jobs += [(top, top, ["+vectors=" + str(setups)] if top == "nano_record_setup_tb" else [])
             for top in benches if top != "nano_tile_testbench"]
    with ThreadPoolExecutor(max_workers=max(1, min(8, (os.cpu_count() or 2) - 1))) as pool:
        list(pool.map(compile_bench, benches))
        outputs = list(pool.map(simulate, jobs))
    logs = {}
    for (top, _, _), output in zip(jobs, outputs):
        logs[top] = logs.get(top, "") + output
    for top, output in logs.items():
        if top == "nano_tile_testbench":
            passed = [int(count) for count in re.findall(r"^(\d+) tile oracle cases passed", output, re.M)]
            paths = re.findall(r"PASS raster paths: records(\d+) draws(\d+) skips(\d+) row_exits(\d+) strips(\d+)", output)
            expected = int(vectors.read_text().split(None, 1)[0])
            if len(passed) != slices or len(paths) != slices or sum(passed) != expected or expected < 203:
                raise RuntimeError("canonical tile test did not report all cases passing")
            records, draws, skips, row_exits, strips = (sum(map(int, column)) for column in zip(*paths))
            result = {"top": top, "passed": True, "tile_cases": expected,
                      "attachment_samples_compared": 1024 * expected, "records": records, "draws": draws,
                      "uncovered_batches": skips, "row_exits": row_exits, "strip_second_triangles": strips}
            print(f"{expected} tile oracle cases passed: {records} records, {strips} strips", flush=True)
        elif top == "nano_record_setup_tb":
            match = re.search(r"PASS record setup: records(\d+) malformed(\d+) draws(\d+) second(\d+) dropped(\d+) "
                              r"uncovered(\d+) abandoned(\d+) planes(\d+) longest(\d+) mean(\d+)", output)
            if not match or int(match[1]) < 6000 or int(match[2]) < 1000 or int(match[4]) < 500 or int(match[7]) < 500:
                raise RuntimeError("record setup did not match the reference for every record")
            names = ("records", "malformed_records", "draws", "strip_second_triangles", "dropped_triangles",
                     "uncovered_rejections", "abandoned_records", "plane_words_compared", "longest_setup_clocks",
                     "mean_setup_clocks")
            result = {"top": top, "passed": True, "reference": "reference/src/setup.cpp and decode_record",
                      **{name: int(value) for name, value in zip(names, match.groups())}}
            print(match[0], flush=True)
        elif top == "nano_tile_fault_tb":
            match = re.search(r"PASS renderer faults: malformed(\d+) held(\d+) pixels_before_fault(\d+)", output)
            if not match or int(match[1]) != 9 or int(match[2]) != 9:
                raise RuntimeError("fault test did not report all cases")
            result = {"top": top, "passed": True, "malformed_records": int(match[1]),
                      "held_configuration_edges": int(match[2]),
                      "texture_fault_stops_writes": True, "reset_preserves_attachments": True}
            print(match[0], flush=True)
        elif top == "nano_fragment_throughput_tb":
            matches = re.findall(r"PASS\s+(sprite|triangle):1024 consecutive accepts and commits, elapsed(\d+)", output)
            if {name for name, _ in matches} != {"sprite", "triangle"}:
                raise RuntimeError("fragment test did not prove both II1 cases")
            result = {"top": top, "passed": True,
                      "fragment_streams": [{"kind": name, "accepted_consecutively": 1024,
                          "retired_consecutively": 1024, "elapsed_edges": int(edges)}
                          for name, edges in matches]}
            for name, edges in matches:
                print(f"{name}: 1024 consecutive accepts and commits in {edges} edges", flush=True)
        elif top == "nano_tile_quantize_tb":
            match = re.search(r"PASS (\d+) plane-width/RNE quantizer vectors", output)
            if not match or int(match[1]) < 1000000:
                raise RuntimeError("narrow quantizer equivalence cases did not all pass")
            result = {"top": top, "passed": True,
                      "quantizer_vectors": int(match[1]),
                      "converters": ["RGB8", "D24"],
                      "reference": "Signed saturation of the kept plane bits and ties-to-even rounding"}
            print(match[0], flush=True)
        elif top == "nano_sdp32_tb":
            if "PASS native SDPB512x32 timing, enables, endpoints and reset retention" not in output:
                raise RuntimeError("native 32-bit coefficient RAM contract test failed")
            result = {"top": top, "passed": True, "native_mode": "SDPB512x32",
                      "independent_clocks": True, "reset_preserves_memory": True}
            print("Native SDPB512x32 timing, enables and reset cases passed", flush=True)
        elif top == "nano_tile_coefficient_throughput_tb":
            matches = re.findall(r"PASS tile\s+(sprite|triangle):1024 consecutive accepts and commits, elapsed(\d+)", output)
            if {name for name, _ in matches} != {"sprite", "triangle"}:
                raise RuntimeError("tile coefficient lookahead did not prove all II1/seed cases")
            result = {"top": top, "passed": True,
                      "coefficient_streams": [{"kind": name, "accepted_consecutively": 1024,
                          "retired_consecutively": 1024, "elapsed_edges": int(edges)}
                          for name, edges in matches]}
            for name, edges in matches:
                print(f"Tile {name}: 1024 consecutive accepts and commits in {edges} edges", flush=True)
        elif top == "nano_fragment_coordinate_skid_tb":
            matches = re.findall(r"PASS coordinate skid bits(16|32):(\d+) ordered requests/commits", output)
            if {bits for bits, _ in matches} != {"16", "32"} or any(int(count) < 1088 for _, count in matches):
                raise RuntimeError("coordinate skid did not preserve both signed coordinate contracts under stalls")
            result = {"top": top, "passed": True,
                      "coordinate_contracts": [{"bits": int(bits), "ordered_requests_and_commits": int(count)}
                                               for bits, count in matches],
                      "registered_upstream_credit": True, "signed_endpoints": True,
                      "held_request_identity": True, "factor_tag_order": True,
                      "reset_cancels_full_skid": True}
            print("Full32/tile16 coordinate skid stalls, identities, factors and reset cases passed", flush=True)
        elif top == "nano_fragment_conservative_ready_tb":
            matches = re.findall(r"PASS conservative ready bits(16|32):(\d+) cases,.*checks(\d+)/(\d+)/(\d+)/(\d+)", output)
            if ({bits for bits, *_ in matches} != {"16", "32"} or
                    any(int(cases) != 9 or int(safe) < 200 or int(isolation) != 10 or int(holds) != 10 or int(ordered) != 80
                        for _, cases, safe, isolation, holds, ordered in matches)):
                raise RuntimeError("conservative fragment readiness did not preserve both coordinate contracts")
            result = {"top": top, "passed": True,
                      "coordinate_contracts": [{"bits": int(bits), "cases": int(cases),
                          "safe_occupied_stage_acceptance_checks": int(safe), "compare_isolation_checks": int(isolation),
                          "blocked_payload_hold_checks": int(holds), "blocked_head_order_checks": int(ordered)}
                          for bits, cases, safe, isolation, holds, ordered in matches],
                      "warm_consecutive_accepts_and_retirements_per_stream": 128,
                      "passing_and_rejecting_sprites_and_triangles": True,
                      "texture_requests_may_reorder_by_tag": True, "retirement_is_ordered": True,
                      "blocked_rejection_cannot_overwrite_depth_stage": True}
            print("Conservative readiness: full32/tile16 warm II1, blocked holds and ordered rejection cases passed", flush=True)
        elif top == "nano_tile_attachment_pair_tb":
            match = re.search(r"PASS paired attachments: pairs(\d+) single_color(\d+) single_depth(\d+) reads(\d+) clearback(\d+) held(\d+)", output)
            if not match or tuple(map(int, match.groups())) != (512, 1024, 1024, 3585, 512, 16):
                raise RuntimeError("paired attachment port did not preserve complete tile pixels and held read lanes")
            result = {"top": top, "passed": True, "paired_color_depth_writes": int(match[1]),
                      "single_color_writes": int(match[2]), "single_depth_writes": int(match[3]),
                      "paired_color_and_selected_depth_reads": int(match[4]),
                      "streamed_pair_clearbacks": int(match[5]), "held_read_edges": int(match[6]),
                      "all_tile_pixels_and_boundaries": True, "reset_preserves_attachment_contents": True,
                      "single_writes_preserve_other_lane_and_attachment": True}
            print(match[0], flush=True)
        elif top == "nano_tile_rectangle_pair_tb":
            match = re.search(
                r"PASS rectangle pairs: cases(\d+) pixels(\d+) paired(\d+) reset1 malformed1", output)
            if not match or tuple(map(int, match.groups())) != (72, 75776, 1043):
                raise RuntimeError("rectangle pairs did not preserve exact attachment values or raster issue counts")
            result = {"top": top, "passed": True, "rectangle_cases": int(match[1]),
                      "checked_attachment_pixels": int(match[2]), "paired_raster_issues": int(match[3]),
                      "all_clipped_widths_for_both_start_parities": True,
                      "independent_d24_tests_and_write_enables": True,
                      "pending_pair_reset_and_malformed_record_checked": True}
            print(match[0], flush=True)
        else:
            raise RuntimeError("no result check for " + top)
        results.append(result)

    if any(digest(path) != hashes[str(path.relative_to(ROOT))] for path in inputs):
        raise RuntimeError("renderer test inputs changed during the run; rerun against one source revision")
    report = {"schema": "N20K-RENDERER-RTL-TESTS-1",
              "scope": "Native renderer unit regressions; not whole-GPU timing or fit proof",
              "oracle": "Canonical SRR RenderMode::Monolithic; software hardware-block renderer excluded",
              "texture_boundary": "Ready/valid test responders; cache and SDRAM require separate integration tests",
              "tests": results, "source_sha256": hashes,
              "generated_sha256": {path.name: digest(path) for path in (seed, vectors, setups)}}
    report_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print("Renderer RTL results: " + str(report_path))


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print("rtl-renderer-check: " + str(error), file=sys.stderr)
        sys.exit(1)
