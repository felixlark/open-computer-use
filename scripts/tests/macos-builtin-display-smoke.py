#!/usr/bin/env python3

"""Live macOS builtin_display acceptance.

This intentionally runs outside XCTest because it creates and moves real
AppKit windows. Pass the already-built OpenComputerUse executable and the
OpenComputerUseFixture executable. The test launches task-owned fixture windows
directly on the built-in display, verifies the actual MCP namespace schema,
places/restores exact window IDs, and checks that frontmost app, keyboard focus,
pointer and active Space stay unchanged.
"""

import argparse
import json
import os
import pathlib
import plistlib
import re
import shutil
import signal
import subprocess
import tempfile
import time
import uuid


SWIFT_LIVE_STATE = r"""
import AppKit
import CoreGraphics
import Darwin
let front = NSWorkspace.shared.frontmostApplication
let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)!
typealias Connection = @convention(c) () -> UInt32
typealias Space = @convention(c) (UInt32) -> UInt64
let connection = unsafeBitCast(dlsym(handle, "CGSMainConnectionID"), to: Connection.self)
let activeSpace = unsafeBitCast(dlsym(handle, "CGSGetActiveSpace"), to: Space.self)
let pointer = CGEvent(source: nil)!.location
let object: [String: Any] = [
  "front_pid": Int(front?.processIdentifier ?? -1),
  "pointer_x": pointer.x,
  "pointer_y": pointer.y,
  "space": activeSpace(connection())
]
print(String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
"""

SWIFT_BUILTIN = r"""
import AppKit
import Foundation
import CoreGraphics
var count: UInt32 = 0
CGGetOnlineDisplayList(0, nil, &count)
var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
CGGetOnlineDisplayList(count, &ids, &count)
let matches = ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) != 0 }
if matches.count == 1 {
  let rect = CGDisplayBounds(matches[0])
  func number(_ screen: NSScreen) -> CGDirectDisplayID? {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
  }
  let screens = NSScreen.screens.filter { number($0) == matches[0] }
  let primaries = NSScreen.screens.filter { number($0) == CGMainDisplayID() }
  guard screens.count == 1, primaries.count == 1, let screen = screens.first, let primary = primaries.first,
        primary.frame.origin == .zero else { exit(3) }
  let visible = screen.visibleFrame
  let visibleQuartz = CGRect(x: visible.minX, y: primary.frame.maxY - visible.maxY, width: visible.width, height: visible.height)
  guard rect.contains(visibleQuartz) else { exit(4) }
  let object: [String: Any] = [
    "id": Int(matches[0]),
    "x": rect.minX,
    "y": rect.minY,
    "width": rect.width,
    "height": rect.height,
    "visible": [
      "x": visibleQuartz.minX,
      "y": visibleQuartz.minY,
      "width": visibleQuartz.width,
      "height": visibleQuartz.height
    ]
  ]
  print(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
} else {
  exit(2)
}
"""

SWIFT_RUNNING = r"""
import AppKit
let bundle = ProcessInfo.processInfo.environment["OCU_TEST_BUNDLE"]!
for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) {
  let object: [String: Any] = ["pid": Int(app.processIdentifier), "launch": app.launchDate?.timeIntervalSince1970 ?? -1]
  print(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
}
"""

SWIFT_WINDOWS = r"""
import Foundation
import CoreGraphics
let pid = Int32(ProcessInfo.processInfo.environment["OCU_TEST_PID"]!)!
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
for window in windows where (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid {
  guard let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
        let dictionary = window[kCGWindowBounds as String] as? NSDictionary,
        let rect = CGRect(dictionaryRepresentation: dictionary) else { continue }
  let object: [String: Any] = [
    "window_id": Int(id),
    "title": window[kCGWindowName as String] as? String ?? "",
    "x": rect.minX,
    "y": rect.minY,
    "width": rect.width,
    "height": rect.height
  ]
  print(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
}
"""


def swift_json(source, environment=None):
    result = subprocess.check_output(
        ["swift", "-e", source],
        text=True,
        env={**os.environ, **(environment or {})},
    )
    lines = [line for line in result.splitlines() if line.strip()]
    if not lines:
        raise RuntimeError("Swift probe returned no output")
    return json.loads(lines[-1])


def live_state():
    return swift_json(SWIFT_LIVE_STATE)


def focus_state():
    script = """tell application "System Events"
set frontProcess to first application process whose frontmost is true
set processName to name of frontProcess
set focusedElement to value of attribute "AXFocusedUIElement" of frontProcess
return processName & "|" & (role of focusedElement) & "|" & (name of focusedElement)
end tell"""
    last = None
    for _ in range(3):
        last = subprocess.run(
            ["osascript", "-e", script],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        if last.returncode == 0:
            return last.stdout.strip()
        time.sleep(0.2)
    raise RuntimeError("System Events could not read the current frontmost keyboard focus: " + last.stdout.strip())


def user_state_unchanged(before, after):
    return (
        before["front_pid"] == after["front_pid"]
        and abs(before["pointer_x"] - after["pointer_x"]) < 0.5
        and abs(before["pointer_y"] - after["pointer_y"]) < 0.5
        and before["space"] == after["space"]
    )


def frame_same(left, right):
    return all(abs(left[key] - right[key]) <= 1 for key in ("x", "y", "width", "height"))


def frame_inside_visible(frame, builtin):
    visible = builtin["visible"]
    return (
        frame["x"] >= visible["x"]
        and frame["y"] >= visible["y"]
        and frame["x"] + frame["width"] <= visible["x"] + visible["width"]
        and frame["y"] + frame["height"] <= visible["y"] + visible["height"]
    )


def frame_inside_bounds(frame, builtin):
    return (
        frame["x"] >= builtin["x"]
        and frame["y"] >= builtin["y"]
        and frame["x"] + frame["width"] <= builtin["x"] + builtin["width"]
        and frame["y"] + frame["height"] <= builtin["y"] + builtin["height"]
    )


class Fixture:
    def __init__(self, bundle, bundle_id, title, namespace, frame, *, match_title=True):
        self.bundle = bundle
        self.bundle_id = bundle_id
        self.title = title
        self.namespace = namespace
        self.pid = None
        self.window = None
        self.state_path = pathlib.Path(os.environ["TMPDIR"]) / f"open-computer-use-fixture-{namespace}" / "state.json"
        command = [
            "open",
            "-n",
            "-g",
            "--env",
            f"OPEN_COMPUTER_USE_FIXTURE_NAMESPACE={namespace}",
            "--env",
            "OPEN_COMPUTER_USE_FIXTURE_INITIAL_FRAME=" + ",".join(str(value) for value in frame),
            "--env",
            "OPEN_COMPUTER_USE_FIXTURE_NO_ACTIVATION=1",
            "--env",
            f"OPEN_COMPUTER_USE_FIXTURE_TITLE={title}",
        ]
        command.append(str(bundle))
        subprocess.run(command, check=True)
        deadline = time.time() + 10
        while time.time() < deadline:
            candidates = self._running()
            for candidate in candidates:
                window = self._window(candidate["pid"])
                if window and (not match_title or window["title"] == title):
                    self.pid = candidate["pid"]
                    self.window = window
                    break
            if self.pid and self.state_path.exists():
                time.sleep(0.4)
                self.refresh()
                return
            time.sleep(0.15)
        raise RuntimeError(f"fixture {title} did not create its directed window")

    def _running(self):
        result = subprocess.check_output(
            ["swift", "-e", SWIFT_RUNNING],
            text=True,
            env={**os.environ, "OCU_TEST_BUNDLE": self.bundle_id},
        )
        return [json.loads(line) for line in result.splitlines() if line.strip()]

    def _window(self, pid):
        result = subprocess.check_output(
            ["swift", "-e", SWIFT_WINDOWS],
            text=True,
            env={**os.environ, "OCU_TEST_PID": str(pid)},
        )
        lines = [line for line in result.splitlines() if line.strip()]
        return json.loads(lines[-1]) if lines else None

    def refresh(self):
        self.window = self._window(self.pid)
        return self.window

    def frame(self):
        return {key: self.window[key] for key in ("x", "y", "width", "height")}

    def terminate(self):
        if self.pid:
            try:
                os.kill(self.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            deadline = time.time() + 2
            while time.time() < deadline:
                try:
                    os.kill(self.pid, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.05)
            else:
                try:
                    os.kill(self.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        shutil.rmtree(self.state_path.parent, ignore_errors=True)


class McpSession:
    def __init__(self, binary, namespace, task, next_id=1):
        self.next_id = next_id
        self.process = subprocess.Popen(
            [str(binary), "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env={
                **os.environ,
                "OPEN_COMPUTER_USE_AGENT_SOCKET_NAMESPACE": namespace,
                "OPEN_COMPUTER_USE_TASK_ID": task,
                "OPEN_COMPUTER_USE_ACTION_READ_BACK": "0",
                "OPEN_COMPUTER_USE_VISUAL_CURSOR": "0",
            },
        )
        self.request(
            "initialize",
            {
                "protocolVersion": "2025-03-26",
                "clientInfo": {"name": "builtin-display-smoke", "version": "1"},
                "capabilities": {},
            },
        )
        self._write({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})

    def _write(self, object):
        self.process.stdin.write(json.dumps(object, separators=(",", ":")) + "\n")
        self.process.stdin.flush()

    def _read(self):
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError("MCP closed: " + self.process.stderr.read())
        return json.loads(line)

    def request(self, method, params):
        request_id = self.next_id
        self.next_id += 1
        self._write({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params})
        reply = self._read()
        if "error" in reply:
            raise RuntimeError(reply["error"])
        return reply["result"]

    def call(self, name, arguments):
        return self.request("tools/call", {"name": name, "arguments": arguments})

    def close(self):
        try:
            self.process.stdin.close()
        except Exception:
            pass
        try:
            self.process.wait(timeout=3)
        except Exception:
            self.process.kill()


def receipt_of(result):
    for content in result.get("content", []):
        text = content.get("text", "")
        marker = '"schema":"open-computer-use.builtin-display-receipt/v1"'
        if marker not in text:
            continue
        start = text.find("{", text.find("receipt=") + len("receipt=")) if "receipt=" in text else 0
        return json.loads(text[start:])
    return None


def require_success(result, label):
    if result.get("isError"):
        raise RuntimeError(label + ": " + json.dumps(result, ensure_ascii=False))
    receipt = receipt_of(result)
    if not receipt:
        raise RuntimeError(label + " returned no builtin_display receipt")
    return receipt


def assert_schema(session):
    tools = session.request("tools/list", {})["tools"]
    state = next(tool for tool in tools if tool["name"] == "get_app_state")
    properties = state["inputSchema"]["properties"]
    values = properties["window_placement"]["enum"]
    if "builtin_display" not in values or "window_id" not in properties:
        raise AssertionError("actual namespace does not expose builtin_display with exact window_id")
    return values


def make_bundle(fixture_binary, directory):
    bundle_id = "ocu.fixture.builtin." + uuid.uuid4().hex
    bundle = directory / f"{bundle_id}.app"
    executable_dir = bundle / "Contents" / "MacOS"
    executable_dir.mkdir(parents=True)
    executable = executable_dir / "BuiltinDisplayFixture"
    shutil.copy2(fixture_binary, executable)
    with open(bundle / "Contents" / "Info.plist", "wb") as handle:
        plistlib.dump(
            {
                "CFBundleExecutable": executable.name,
                "CFBundleIdentifier": bundle_id,
                "CFBundleName": "BuiltinDisplayFixture",
                "CFBundlePackageType": "APPL",
                "LSUIElement": True,
                "NSHighResolutionCapable": True,
            },
            handle,
        )
    subprocess.run(
        ["codesign", "--force", "--sign", "-", str(bundle)],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return bundle, bundle_id


def initial_frame(builtin, x_offset=40, y_offset=20, width=640, height=520):
    return (
        builtin["x"] + x_offset,
        builtin["y"] + y_offset,
        min(width, builtin["width"] - x_offset),
        min(height, builtin["height"] - y_offset),
    )


def place_and_verify(session, fixture, builtin):
    baseline = live_state()
    baseline_focus = focus_state()
    before = fixture.frame()
    if not frame_inside_bounds(before, builtin):
        raise AssertionError("fixture first draw was not fully inside the built-in bounds")
    result = session.call(
        "get_app_state",
        {
            "app": str(fixture.pid),
            "window_id": fixture.window["window_id"],
            "window_placement": "builtin_display",
            "include_screenshot": False,
            "include_ax": True,
        },
    )
    receipt = require_success(result, "place")
    if receipt["result"] != "placed":
        raise AssertionError(f"place did not move the window: {receipt['result']}")
    time.sleep(0.4)
    fixture.refresh()
    placed = fixture.frame()
    if frame_same(before, placed):
        raise AssertionError("place reported success without changing the initial frame")
    if not frame_inside_visible(placed, builtin):
        raise AssertionError("placed frame is not inside the built-in visible area")
    if not user_state_unchanged(baseline, live_state()) or baseline_focus != focus_state():
        raise AssertionError("placement changed frontmost app, keyboard focus, pointer or Space")
    record = pathlib.Path.home() / "Library/Application Support/open-computer-use/builtin-display-recovery" / f"{receipt['window_id']}.json"
    if not record.exists():
        raise AssertionError("placement recovery record is missing before restore")
    return baseline, baseline_focus, before, placed, receipt, record, result


def restore_and_verify(session, fixture, baseline, baseline_focus, before, receipt, record):
    result = session.call(
        "get_app_state",
        {
            "app": str(fixture.pid),
            "window_id": receipt["window_id"],
            "window_placement": "restore",
            "include_screenshot": False,
            "include_ax": True,
        },
    )
    restored = require_success(result, "restore")
    if restored["result"] != "restored":
        raise AssertionError(f"restore did not restore geometry: {restored['result']}")
    time.sleep(0.4)
    fixture.refresh()
    if not frame_same(before, fixture.frame()):
        raise AssertionError("restore did not return the exact original frame")
    if not user_state_unchanged(baseline, live_state()) or baseline_focus != focus_state():
        raise AssertionError("restore changed frontmost app, keyboard focus, pointer or Space")
    if record.exists():
        raise AssertionError("restore did not remove the recovery record after read-back")
    return restored


def cleanup_task_records(binary, namespace, tasks):
    record_root = pathlib.Path.home() / "Library/Application Support/open-computer-use/builtin-display-recovery"
    for path in record_root.glob("*.json"):
        record = json.loads(path.read_text())
        owner = record["owner"]
        if owner["kind"] != "task" or owner["id"] not in tasks:
            continue
        session = McpSession(binary, namespace + "-cleanup-" + uuid.uuid4().hex, owner["id"])
        try:
            session.call(
                "get_app_state",
                {
                    "app": str(record["pid"]),
                    "window_id": record["window_id"],
                    "window_placement": "release",
                    "include_screenshot": False,
                },
            )
        finally:
            session.close()


def run_single(binary, bundle, bundle_id, builtin):
    namespace = str(uuid.uuid4())
    task = "builtin-smoke-task-" + uuid.uuid4().hex
    title = "BuiltinSmokeSingle-" + uuid.uuid4().hex[:6]
    fixture = Fixture(
        bundle,
        bundle_id,
        title,
        namespace,
        initial_frame(builtin),
    )
    session = McpSession(binary, namespace, task)
    try:
        schema = assert_schema(session)
        baseline, baseline_focus, before, placed, receipt, record, result = place_and_verify(
            session, fixture, builtin
        )
        snapshot = next(
            content["text"]
            for content in result["content"]
            if content.get("type") == "text" and not content.get("text", "").startswith("{")
        )
        match = re.search(r"(?m)^\s*(\d+)\s+text field[^\n]*ID: fixture-input", snapshot)
        if not match:
            raise AssertionError("fixture input field was not present in the exact window snapshot")
        action = session.call(
            "set_value",
            {"app": str(fixture.pid), "element_index": match.group(1), "value": "builtin-smoke"},
        )
        if action.get("isError"):
            raise AssertionError("background AX set_value failed: " + json.dumps(action, ensure_ascii=False))
        time.sleep(0.4)
        state = json.loads(fixture.state_path.read_text())
        value = next(element["value"] for element in state["elements"] if element["identifier"] == "fixture-input")
        if value != "builtin-smoke":
            raise AssertionError("fixture did not observe the background AX value")
        readback = session.call(
            "get_app_state",
            {
                "app": str(fixture.pid),
                "window_id": receipt["window_id"],
                "window_placement": "keep",
                "include_screenshot": False,
                "include_ax": True,
            },
        )
        if readback.get("isError"):
            raise AssertionError("exact AX read-back failed")
        restored = restore_and_verify(
            session, fixture, baseline, baseline_focus, before, receipt, record
        )
        return {
            "schema_placement": schema,
            "window_id": fixture.window["window_id"],
            "pid": fixture.pid,
            "before": before,
            "placed": placed,
            "place_result": receipt["result"],
            "restore_result": restored["result"],
            "background_ax_value": value,
            "user_state_unchanged": True,
            "record_removed": True,
        }
    finally:
        session.close()
        fixture.terminate()
        time.sleep(0.2)
        cleanup_task_records(binary, namespace, {task})


def run_two_owner(binary, bundle, bundle_id, builtin):
    namespace = str(uuid.uuid4())
    task_a = namespace + "-task-a"
    task_b = namespace + "-task-b"
    first = Fixture(
        bundle,
        bundle_id,
        "BuiltinSmokeA-" + uuid.uuid4().hex[:6],
        str(uuid.uuid4()),
        initial_frame(builtin),
    )
    second = Fixture(
        bundle,
        bundle_id,
        "BuiltinSmokeB-" + uuid.uuid4().hex[:6],
        str(uuid.uuid4()),
        initial_frame(builtin, x_offset=80, y_offset=20, width=620, height=480),
    )
    session_a = McpSession(binary, namespace, task_a)
    session_b = McpSession(binary, namespace, task_b)
    try:
        baseline = live_state()
        baseline_focus = focus_state()
        before_a = first.frame()
        before_b = second.frame()
        receipt_a_result = session_a.call(
            "get_app_state",
            {
                "app": str(first.pid),
                "window_id": first.window["window_id"],
                "window_placement": "builtin_display",
                "include_screenshot": False,
                "include_ax": True,
            },
        )
        receipt_b_result = session_b.call(
            "get_app_state",
            {
                "app": str(second.pid),
                "window_id": second.window["window_id"],
                "window_placement": "builtin_display",
                "include_screenshot": False,
                "include_ax": True,
            },
        )
        receipt_a = require_success(receipt_a_result, "owner A place")
        receipt_b = require_success(receipt_b_result, "owner B place")
        if receipt_a["result"] != "placed" or receipt_b["result"] != "placed":
            raise AssertionError("two-owner placement did not move both windows")
        time.sleep(0.4)
        first.refresh()
        second.refresh()
        placed_a = first.frame()
        placed_b = second.frame()
        if frame_same(before_a, placed_a) or frame_same(before_b, placed_b):
            raise AssertionError("two-owner placement reported success without changing both frames")
        if not frame_inside_visible(placed_a, builtin) or not frame_inside_visible(placed_b, builtin):
            raise AssertionError("two-owner placement was not fully inside the built-in display")
        foreign = session_a.call(
            "get_app_state",
            {
                "app": str(second.pid),
                "window_id": second.window["window_id"],
                "window_placement": "restore",
                "include_screenshot": False,
                "include_ax": True,
            },
        )
        if not foreign.get("isError") or (receipt_of(foreign) or {}).get("result") != "foreign_owner":
            raise AssertionError("foreign owner restore was not rejected")
        time.sleep(0.3)
        first.refresh()
        second.refresh()
        if not frame_same(placed_a, first.frame()) or not frame_same(placed_b, second.frame()):
            raise AssertionError("foreign-owner rejection moved or restored another window")

        record_a = pathlib.Path.home() / "Library/Application Support/open-computer-use/builtin-display-recovery" / f"{receipt_a['window_id']}.json"
        record_b = pathlib.Path.home() / "Library/Application Support/open-computer-use/builtin-display-recovery" / f"{receipt_b['window_id']}.json"
        restore_a = require_success(
            session_a.call(
                "get_app_state",
                {
                    "app": str(first.pid),
                    "window_id": receipt_a["window_id"],
                    "window_placement": "restore",
                    "include_screenshot": False,
                    "include_ax": True,
                },
            ),
            "owner A restore",
        )
        second.refresh()
        if not frame_same(placed_b, second.frame()) or not record_b.exists():
            raise AssertionError("owner A restore changed owner B's window or record")
        restore_b = require_success(
            session_b.call(
                "get_app_state",
                {
                    "app": str(second.pid),
                    "window_id": receipt_b["window_id"],
                    "window_placement": "restore",
                    "include_screenshot": False,
                    "include_ax": True,
                },
            ),
            "owner B restore",
        )
        if restore_a["result"] != "restored" or restore_b["result"] != "restored":
            raise AssertionError("two-owner restore did not restore both exact windows")
        first.refresh()
        second.refresh()
        if not frame_same(before_a, first.frame()) or not frame_same(before_b, second.frame()):
            raise AssertionError("two-owner restore did not return both original frames")
        if record_a.exists() or record_b.exists():
            raise AssertionError("two-owner restore left a recovery record")
        if not user_state_unchanged(baseline, live_state()) or baseline_focus != focus_state():
            raise AssertionError("two-owner flow changed frontmost app, keyboard focus, pointer or Space")
        return {
            "owner_a": receipt_a["owner"],
            "owner_b": receipt_b["owner"],
            "window_a": receipt_a["window_id"],
            "window_b": receipt_b["window_id"],
            "place_a": receipt_a["result"],
            "place_b": receipt_b["result"],
            "foreign_owner_rejected": True,
            "restore_a": restore_a["result"],
            "restore_b": restore_b["result"],
            "both_original_frames_restored": True,
            "records_removed": True,
        }
    finally:
        session_a.close()
        session_b.close()
        first.terminate()
        second.terminate()
        time.sleep(0.2)
        cleanup_task_records(binary, namespace, {task_a, task_b})


def validate_installed_binary(binary):
    expected = pathlib.Path("/Applications/Open Computer Use (Dev).app/Contents/MacOS/OpenComputerUse")
    if binary.resolve() != expected.resolve():
        raise RuntimeError(f"--ocu-bin must be the installed development executable at {expected}")
    bundle = expected.parents[2]
    with open(bundle / "Contents" / "Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    if info.get("CFBundleIdentifier") != "com.ifuryst.opencomputeruse.dev":
        raise RuntimeError("installed development bundle identifier does not match")
    if info.get("CFBundleExecutable") != "OpenComputerUse":
        raise RuntimeError("installed development bundle executable does not match")
    subprocess.run(
        ["codesign", "--verify", "--deep", "--strict", str(bundle)],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    details = subprocess.run(
        ["codesign", "-dv", "--verbose=4", str(bundle)],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    ).stdout
    cdhash = re.search(r"^CDHash=(.+)$", details, re.MULTILINE)
    team = re.search(r"^TeamIdentifier=(.+)$", details, re.MULTILINE)
    if not cdhash or not team:
        raise RuntimeError("installed development app is missing its CodeDirectory hash or Team ID")
    return {
        "path": str(bundle),
        "bundle_id": info.get("CFBundleIdentifier"),
        "version": info.get("CFBundleShortVersionString"),
        "build_id": info.get("OpenComputerUseBuildIdentifier"),
        "cdhash": cdhash.group(1),
        "team_id": team.group(1),
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ocu-bin", required=True, type=pathlib.Path)
    parser.add_argument("--fixture-bin", required=True, type=pathlib.Path)
    parser.add_argument("--evidence", type=pathlib.Path)
    args = parser.parse_args()

    if not args.ocu_bin.is_file() or not args.fixture_bin.is_file():
        parser.error("--ocu-bin and --fixture-bin must point to executables")
    installed = validate_installed_binary(args.ocu_bin)
    builtin = swift_json(SWIFT_BUILTIN)
    with tempfile.TemporaryDirectory(prefix="ocu-builtin-display-smoke.") as temporary:
        root = pathlib.Path(temporary)
        bundle, bundle_id = make_bundle(args.fixture_bin, root)
        try:
            single = run_single(args.ocu_bin, bundle, bundle_id, builtin)
            two = run_two_owner(args.ocu_bin, bundle, bundle_id, builtin)
            report = {
                "installed": installed,
                "builtin_display": builtin,
                "single": single,
                "two_owner": two,
            }
            text = json.dumps(report, indent=2, sort_keys=True)
            print(text)
            if args.evidence:
                args.evidence.parent.mkdir(parents=True, exist_ok=True)
                args.evidence.write_text(text + "\n")
        finally:
            shutil.rmtree(bundle, ignore_errors=True)


if __name__ == "__main__":
    main()
