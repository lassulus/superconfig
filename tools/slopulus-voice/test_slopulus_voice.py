"""Tests of slopulus-voice's tasks against a fake Hermes API server.

Run: python3 -m unittest test_slopulus_voice (from this directory).

The fake runs the turns of one session one after the other, like Hermes's
session authority does, so delegations that share a session wait for each
other there.
"""

import json
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from websockets.exceptions import ConnectionClosed
from websockets.sync.server import serve

import slopulus_voice as voice

TIMEOUT = 5


class FakeRun:
    def __init__(self, run_id, body):
        self.id = run_id
        self.session = body["session_id"]
        self.input = body["input"]
        self.instructions = body["instructions"]
        self.model = body.get("model")
        self.output = None
        self.error = None
        self.approval = None
        self.answer = None
        self.stopped = False
        self.finished = False


class FakeHermes:
    """Sessions, forks, runs (one at a time per session), webhook routes and
    OpenAI's Decisions API under /openai/v1 (decisions: the user's words ->
    (choice, confidence); other words fail with 500)."""

    def __init__(self):
        self.cond = threading.Condition()
        self.sessions = {}
        self.forks = []
        self.runs = []
        self.stops = []
        self.posts = []
        self.decisions = {}
        self.decision_requests = []
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def reply(self, status, payload):
                body = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def body(self):
                length = int(self.headers.get("Content-Length") or 0)
                return json.loads(self.rfile.read(length)) if length else {}

            def do_POST(self):
                body = self.body()
                parts = self.path.strip("/").split("/")
                with fake.cond:
                    if self.path == "/openai/v1/live/sessions":
                        live = {"session": {"id": "live_u1_test"}, "transport": {"sdp": "answer"}}
                        return self.reply(200, live)
                    if self.path == "/openai/v1/decisions":
                        fake.decision_requests.append((self.headers["Authorization"], body))
                        said = body["input"].split('The user then said: "', 1)[1][:-1]
                        if said not in fake.decisions:
                            return self.reply(500, {"error": "server error"})
                        choice, confidence = fake.decisions[said]
                        answer = {"name": "answer", "choice": choice, "confidence": confidence}
                        return self.reply(200, {"answers": [answer]})
                    if self.path.startswith("/webhooks/"):
                        fake.posts.append((parts[1], body))
                        fake.cond.notify_all()
                        return self.reply(200, {"status": "delivered"})
                    if parts == ["api", "sessions"]:
                        if body["id"] in fake.sessions:
                            return self.reply(409, {"error": "exists"})
                        fake.sessions[body["id"]] = None
                        return self.reply(201, {"session": {"id": body["id"]}})
                    if parts[:2] == ["api", "sessions"] and parts[3:] == ["fork"]:
                        if parts[2] not in fake.sessions:
                            return self.reply(404, {"error": "no session"})
                        if body["id"] in fake.sessions:
                            return self.reply(409, {"error": "exists"})
                        fake.sessions[body["id"]] = parts[2]
                        fake.forks.append((parts[2], body["id"], body.get("title")))
                        return self.reply(201, {"session": {"id": body["id"]}})
                    if parts == ["v1", "runs"]:
                        run = FakeRun(f"run_{len(fake.runs) + 1}", body)
                        fake.runs.append(run)
                        fake.cond.notify_all()
                        return self.reply(202, {"run_id": run.id, "status": "started"})
                    run = fake.run(parts[2])
                    if parts[3] == "stop":
                        fake.stops.append(run.id)
                        run.stopped = True
                    elif parts[3] == "approval":
                        run.answer = body
                    fake.cond.notify_all()
                    return self.reply(200, {"status": "ok"})

            def do_GET(self):
                parts = self.path.strip("/").split("/")
                run = fake.run(parts[2])
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()

                def event(payload):
                    self.wfile.write(f"data: {json.dumps(payload)}\n\n".encode())
                    self.wfile.flush()

                with fake.cond:
                    # Hermes: one turn of a session at a time.
                    fake.cond.wait_for(lambda: fake.first_unfinished(run.session) is run or run.stopped)
                if not run.stopped:
                    event({"event": "tool.started", "tool": "terminal", "preview": run.id})
                with fake.cond:
                    fake.cond.wait_for(lambda: run.stopped or run.output is not None or run.approval)
                    approval = run.approval
                if approval and not run.stopped:
                    event({"event": "approval.request", **approval})
                    with fake.cond:
                        fake.cond.wait_for(lambda: run.stopped or run.output is not None)
                with fake.cond:
                    run.finished = True
                    fake.cond.notify_all()
                if run.stopped:
                    event({"event": "run.cancelled"})
                elif run.error:
                    event({"event": "run.failed", "error": run.error})
                else:
                    event({"event": "run.completed", "output": run.output})

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def run(self, run_id):
        return next(run for run in self.runs if run.id == run_id)

    def first_unfinished(self, session):
        return next((run for run in self.runs if run.session == session and not run.finished), None)

    def finish(self, run, output):
        with self.cond:
            run.output = output
            self.cond.notify_all()

    def fail(self, run, error):
        with self.cond:
            run.error = error
            run.output = ""
            self.cond.notify_all()

    def ask_approval(self, run, command):
        with self.cond:
            run.approval = {"request_id": "req1", "command": command, "description": "delete"}
            self.cond.notify_all()

    def wait_runs(self, count):
        with self.cond:
            self.cond.wait_for(lambda: len(self.runs) >= count, TIMEOUT)
            return list(self.runs)

    def wait_post(self, predicate):
        with self.cond:
            self.cond.wait_for(lambda: any(predicate(route, body) for route, body in self.posts), TIMEOUT)
            return [(route, body) for route, body in self.posts if predicate(route, body)]


class Stream:
    """One /delegate request read in the background, like a page does.

    The fake sees a run before the server has registered its task (that
    happens when POST /v1/runs returned); the stream's first item, the task,
    comes after the registration, so tests wait for it (wait_items) before
    they look the task up."""

    def __init__(self, url, session, said, replace=False, voice=None):
        self.items = []
        self.cond = threading.Condition()
        self.done = threading.Event()
        body = {
            "hermes_session": session,
            "lines": ([{"speaker": "assistant", "text": voice}] if voice else [])
            + [{"speaker": "user", "text": said}],
            "replace": replace,
        }
        request = urllib.request.Request(
            f"{url}/delegate",
            data=json.dumps(body).encode(),
            method="POST",
            headers={"Content-Type": "application/json"},
        )
        threading.Thread(target=self.read, args=(request,), daemon=True).start()

    def read(self, request):
        with urllib.request.urlopen(request, timeout=30) as response:
            for line in response:
                if line.strip():
                    with self.cond:
                        self.items.append(json.loads(line))
                        self.cond.notify_all()
        self.done.set()
        with self.cond:
            self.cond.notify_all()

    def wait_items(self, count):
        """Wait for `count` items (1: the task is registered, 2: it runs)."""
        with self.cond:
            if not self.cond.wait_for(lambda: len(self.items) >= count or self.done.is_set(), TIMEOUT):
                raise AssertionError(f"no {count} items from /delegate: {self.items}")

    def answer(self):
        self.done.wait(TIMEOUT)
        return "".join(item["text"] for item in self.items if item["type"] == "delta")

    def last(self):
        self.done.wait(TIMEOUT)
        return self.items[-1] if self.items else None


class FakeSideband:
    """OpenAI's sideband WebSocket: records each attach (path, Authorization),
    the events the server sends and how many connections closed."""

    def __init__(self):
        self.cond = threading.Condition()
        self.attaches = []
        self.events = []
        self.closes = 0
        fake = self

        def handler(connection):
            with fake.cond:
                fake.attaches.append((connection.request.path, connection.request.headers["Authorization"]))
                fake.cond.notify_all()
            connection.send(json.dumps({"type": "session.started", "event_id": "event_1"}))
            try:
                for message in connection:
                    with fake.cond:
                        fake.events.append(json.loads(message))
                        fake.cond.notify_all()
            except ConnectionClosed:
                pass
            with fake.cond:
                fake.closes += 1
                fake.cond.notify_all()

        self.server = serve(handler, "127.0.0.1", 0)
        port = self.server.socket.getsockname()[1]
        self.url = f"ws://127.0.0.1:{port}/v1/live/sessions/{{}}/attach"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def wait(self, predicate):
        with self.cond:
            if not self.cond.wait_for(predicate, TIMEOUT):
                raise AssertionError(f"sideband: {self.attaches} {self.events} {self.closes} closes")


class TasksTest(unittest.TestCase):
    def setUp(self):
        self.hermes = FakeHermes()
        config = voice.Config(
            {},
            openai_key="openai",
            hermes_url=self.hermes.url,
            hermes_key="key",
            matrix_webhook=f"{self.hermes.url}/webhooks/voice-approval",
            transcript_webhook=f"{self.hermes.url}/webhooks/voice-transcript",
        )
        config.task_webhook = f"{self.hermes.url}/webhooks/voice-task"
        handler = type("Handler", (voice.Handler,), {"config": config, "access_token": None})
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self.server.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.openai_base_url = voice.OPENAI_BASE_URL
        voice.OPENAI_BASE_URL = f"{self.hermes.url}/openai/v1"
        self.call = f"voice-test-{id(self)}"
        self.sideband = FakeSideband()
        self.sideband_url = voice.SIDEBAND_URL
        voice.SIDEBAND_URL = self.sideband.url

    def tearDown(self):
        call = voice.CALLS.get(self.call)
        if call and call.sideband:
            call.sideband.close()
        # Let the tasks' followers end before the fake goes away.
        for run in self.hermes.runs:
            if not run.finished:
                self.hermes.finish(run, "cleanup")
        self.server.shutdown()
        self.server.server_close()
        self.hermes.server.shutdown()
        self.hermes.server.server_close()
        self.sideband.server.shutdown()
        voice.OPENAI_BASE_URL = self.openai_base_url
        voice.SIDEBAND_URL = self.sideband_url

    def get(self, path):
        with urllib.request.urlopen(f"{self.url}{path}", timeout=TIMEOUT) as response:
            return json.load(response)

    def post(self, path, payload):
        request = urllib.request.Request(
            f"{self.url}{path}",
            data=json.dumps(payload).encode(),
            method="POST",
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
            return json.load(response)

    def tasks(self):
        return {task["task"]: task for task in self.get(f"/tasks?call={self.call}")["tasks"]}

    def wait_state(self, task, state):
        deadline = time.monotonic() + TIMEOUT
        while time.monotonic() < deadline:
            if self.tasks()[task]["state"] == state:
                return
            time.sleep(0.05)
        self.fail(f"{task} never got {state}: {self.tasks()[task]}")

    def test_quick_request_answers_while_a_long_one_runs(self):
        long = Stream(self.url, self.call, "dispatch a coding agent for the CI failure")
        long_run = self.hermes.wait_runs(1)[0]
        quick = Stream(self.url, self.call, "turn the lights off")
        quick_run = self.hermes.wait_runs(2)[1]
        self.hermes.finish(quick_run, "The lights are off.")
        self.assertEqual(quick.answer(), "The lights are off.")
        self.assertFalse(long.done.is_set(), "the long task ended with the quick one")
        self.assertNotEqual(long_run.session, quick_run.session)
        # Both are forks of the call's session, so they see the conversation.
        self.assertEqual(
            {(source, session) for source, session, _ in self.hermes.forks},
            {(self.call, long_run.session), (self.call, quick_run.session)},
        )
        self.hermes.finish(long_run, "The agent is on it.")
        self.assertEqual(long.answer(), "The agent is on it.")

    def test_replace_stops_no_other_task_and_stop_ends_only_its_own(self):
        first = Stream(self.url, self.call, "book a table for Friday")
        first.wait_items(1)
        second = Stream(self.url, self.call, "what is the weather")
        second.wait_items(1)
        # Both clients send replace whenever another delegation still runs.
        correction = Stream(self.url, self.call, "no, make it Thursday", replace=True)
        correction.wait_items(1)
        runs = self.hermes.wait_runs(3)
        self.assertEqual(self.hermes.stops, [])
        self.wait_state("t3", "running")
        # The correcting task knows what it may correct.
        self.assertIn('t1 "book a table for Friday": running', runs[2].instructions)
        self.assertIn('t2 "what is the weather": running', runs[2].instructions)

        # What its voice_task_stop does: stop exactly t1.
        stopped = self.post("/tasks/stop", {"call": self.call, "task": "t1"})
        self.assertEqual(stopped["task"], "t1")
        self.assertEqual(self.hermes.stops, [runs[0].id])
        self.assertEqual(first.last()["finish_reason"], "cancelled")
        self.wait_state("t1", "stopped")
        self.assertEqual(self.tasks()["t2"]["state"], "running")
        self.assertFalse(second.done.is_set())

        self.hermes.finish(runs[2], "Thursday it is.")
        self.assertEqual(correction.answer(), "Thursday it is.")
        self.hermes.finish(runs[1], "Sunny.")
        self.assertEqual(second.answer(), "Sunny.")
        with self.assertRaises(urllib.error.HTTPError) as again:
            self.post("/tasks/stop", {"call": self.call, "task": "t1"})
        self.assertEqual(again.exception.code, 409)
        again.exception.close()

    def test_backend_model_and_instructions(self):
        Stream(self.url, self.call, "lights off")
        self.assertIsNone(self.hermes.wait_runs(1)[0].model)
        config = self.server.RequestHandlerClass.config
        config.backend_model = "fast-model"
        config.backend_instructions = "Mail fast path."
        Stream(self.url, self.call, "read")
        run = self.hermes.wait_runs(2)[1]
        self.assertEqual(run.model, "fast-model")
        self.assertIn("Mail fast path.", run.instructions)

    def test_task_list(self):
        stream = Stream(self.url, self.call, "check the backups")
        run = self.hermes.wait_runs(1)[0]
        # The task item, then the run's first tool step.
        stream.wait_items(2)
        self.wait_state("t1", "running")
        task = self.tasks()["t1"]
        self.assertEqual(task["title"], "check the backups")
        self.assertEqual(task["session"], run.session)
        self.assertEqual(task["progress"], "terminal: run_1")
        self.assertEqual(stream.items[0], {"type": "task", "task": "t1", "title": "check the backups", "session": run.session})
        self.hermes.finish(run, "All backups are fine.")
        stream.answer()
        self.wait_state("t1", "done")
        self.assertEqual(self.tasks()["t1"]["result"], "All backups are fine.")
        # A later task hears about the finished one.
        Stream(self.url, self.call, "and the disks?")
        later = self.hermes.wait_runs(2)[1]
        self.assertIn('t1 "check the backups": done', later.instructions)
        self.assertIn("result: All backups are fine.", later.instructions)

    def test_result_and_unheard_approval_go_to_the_task_thread(self):
        stream = Stream(self.url, self.call, "clean up the tmp dir")
        stream.wait_items(1)
        run = self.hermes.wait_runs(1)[0]
        self.post("/tasks/thread", {"session": run.session, "thread_id": "$root"})
        # The call ends before slopulus asks.
        self.post("/hangup", {"hermes_session": self.call, "lines": [], "call": []})
        self.hermes.ask_approval(run, "rm -rf /tmp/x")
        [(_, asked)] = self.hermes.wait_post(lambda route, body: "approval" in body["text"])
        self.assertEqual(asked["thread_id"], "$root")
        code = asked["text"].split("/assist approve ")[1][:4]
        self.post("/approve", {"code": code, "choice": "once"})
        self.assertEqual(run.answer["choice"], "once")
        self.hermes.finish(run, "Cleaned up.")
        [(route, result)] = self.hermes.wait_post(lambda route, body: body["text"] == "Cleaned up.")
        self.assertEqual((route, result["thread_id"]), ("voice-task", "$root"))

    def test_hang_up_keeps_tasks_and_delegates_the_rest(self):
        stream = Stream(self.url, self.call, "deploy coaxmetal")
        stream.wait_items(1)
        running = self.hermes.wait_runs(1)[0]
        hangup = self.post(
            "/hangup",
            {
                "hermes_session": self.call,
                "lines": [{"speaker": "user", "text": "and send me the log in Matrix"}],
                "call": [{"speaker": "user", "text": "deploy coaxmetal"}],
            },
        )
        self.assertEqual(hangup["task"], "t2")
        late = self.hermes.wait_runs(2)[1]
        self.assertIn("already hung up", late.instructions)
        self.assertFalse(running.stopped)
        [(_, transcript)] = self.hermes.wait_post(lambda route, body: route == "voice-transcript")
        self.assertIn("t1: deploy coaxmetal (running)", transcript["text"])
        self.hermes.finish(running, "Deployed.")
        self.assertEqual(stream.answer(), "Deployed.")

    def start_list(self):
        """A walk-through task that hands the call LIST and speaks its first item."""
        walk = Stream(self.url, self.call, "go through my mails")
        walk.wait_items(1)
        run = self.hermes.wait_runs(1)[0]
        self.assertEqual(self.post("/list", {"session": run.session, **LIST})["items"], 3)
        self.hermes.finish(run, "Here come your mails.")
        self.assertEqual(walk.answer(), f"Here come your mails.\n\n{MAILS[0]['text']}")

    def test_list_decisions_are_answered_at_once_and_run_in_the_background(self):
        self.start_list()
        self.hermes.decisions = {
            "Okay, mark it read.": ("read", 0.9),
            "Yes.": ("unread", 1.0),
            "Say that again.": ("repeat", 1.0),
            "Next one.": ("next", 1.0),
        }
        read = Stream(self.url, self.call, "Okay, mark it read.")
        # Answered without waiting for any run: the step below never finishes here.
        self.assertEqual(read.answer(), MAILS[1]["text"])
        self.assertEqual([item["type"] for item in read.items], ["delta", "done"])
        step = self.hermes.wait_runs(2)[1]
        self.assertEqual(step.input, "Run bulk read 1")
        self.assertTrue(step.session.endswith("-t2-list"), step.session)
        self.assertIn("nobody waits for or hears your reply", step.instructions)
        [(auth, request)] = self.hermes.decision_requests
        self.assertEqual((auth, request["model"]), ("Bearer openai", "gpt-6-luna"))
        self.assertEqual(
            request["input"],
            f"The voice assistant just read out: {MAILS[0]['text']}. "
            'The user then said: "Okay, mark it read."',
        )
        [question] = request["questions"]
        self.assertEqual(
            [choice["value"] for choice in question["choices"]],
            ["read", "unread", "next", "repeat", "task", "other"],
        )

        # A bare "yes" answers the voice's own question, so that is context too.
        yes = Stream(self.url, self.call, "Yes.", voice="Shall I keep it?")
        self.assertEqual(yes.answer(), MAILS[2]["text"])
        self.assertEqual(self.hermes.wait_runs(3)[2].input, "Run bulk unread 2")
        self.assertIn(
            'Then it said: "Shall I keep it?". The user then said: "Yes."',
            self.hermes.decision_requests[-1][1]["input"],
        )
        self.assertEqual(Stream(self.url, self.call, "Say that again.").answer(), MAILS[2]["text"])

        # The end of the list: no step for "next", the list's more step.
        self.assertEqual(Stream(self.url, self.call, "Next one.").answer(), voice.LIST_END)
        more = self.hermes.wait_runs(4)[3]
        self.assertEqual(more.input, "Fetch more mails")
        # More items from that step: nobody heard the first one yet, so the
        # next decision reads it without a step.
        more_mail = {"id": "4", "text": "Mail 4: from Dora, subject Invoice."}
        self.post("/list", {"session": more.session, **LIST, "items": [more_mail]})
        self.assertEqual(Stream(self.url, self.call, "Next one.").answer(), more_mail["text"])
        self.assertEqual(len(self.hermes.runs), 4)

        # An empty list ends list mode.
        self.assertEqual(self.post("/list", {"session": more.session, "items": []})["items"], 0)
        Stream(self.url, self.call, "Next one.")
        self.assertIn("User: Next one.", self.hermes.wait_runs(5)[4].input)
        self.assertEqual(len(self.hermes.decision_requests), 5)

    def test_list_questions_are_tasks_and_other_requests_run_in_the_background(self):
        self.start_list()
        self.hermes.decisions = {"What does it say?": ("other", 1.0), "Maybe later.": ("read", 0.5)}
        # The fake fails unknown words with 500.
        for said in ["What does it say?", "Maybe later.", "Hm, and what else?"]:
            stream = Stream(self.url, self.call, said)
            stream.wait_items(1)
            run = self.hermes.runs[-1]
            self.assertIn(f"User: {said}", run.input)
            self.assertIn("Your reply will be spoken aloud", run.instructions)
            self.hermes.finish(run, "Something.")
            self.assertEqual(stream.answer(), "Something.")
        # Anything else to be done with the item: a background task with a
        # thread of its own, and the next item at once.
        self.hermes.decisions["Unsubscribe"] = ("task", 0.94)
        self.assertEqual(Stream(self.url, self.call, "Unsubscribe").answer(), MAILS[1]["text"])
        task = self.hermes.wait_runs(5)[4]
        self.assertEqual(
            task.input, f'About item 1 of the list ("{MAILS[0]["text"]}") the user said: Unsubscribe'
        )
        self.assertFalse(task.session.endswith("-list"), task.session)
        self.hermes.finish(task, "Unsubscribed.")
        [(route, _)] = self.hermes.wait_post(lambda route, body: body["text"] == "Unsubscribed.")
        self.assertEqual(route, "voice-task")

    def start_call(self):
        """The page's POST /session: the server attaches its sideband."""
        answer = self.post("/session", {"sdp": "offer", "hermes_session": self.call})
        self.assertEqual(answer, {"session_id": "live_u1_test", "sdp": "answer"})
        self.sideband.wait(lambda: self.sideband.attaches)
        self.assertEqual(
            self.sideband.attaches, [("/v1/live/sessions/live_u1_test/attach", "Bearer openai")]
        )
        # The server's end of the attach is ready a moment after the fake's.
        deadline = time.monotonic() + TIMEOUT
        while voice.CALLS[self.call].sideband.connection is None:
            self.assertLess(time.monotonic(), deadline, "the sideband never attached")
            time.sleep(0.01)

    def unsubscribe_in_the_background(self):
        """A list's "task" decision about the item just read: its run and title."""
        self.hermes.decisions["Unsubscribe"] = ("task", 0.9)
        Stream(self.url, self.call, "Unsubscribe").answer()
        run = self.hermes.runs[-1]
        self.assertIn("the user said: Unsubscribe", run.input)
        return run, self.tasks()[run.session.rsplit("-", 1)[1]]["title"]

    def test_background_result_is_spoken_once_in_the_live_call(self):
        self.start_list()
        self.start_call()
        self.hermes.decisions = {"Next.": ("next", 1.0)}
        self.assertEqual(Stream(self.url, self.call, "Next.").answer(), MAILS[1]["text"])
        run, title = self.unsubscribe_in_the_background()
        self.assertEqual(title, f"Unsubscribe: {MAILS[1]['text']}")
        self.hermes.finish(run, "Unsubscribed from Bob's CI mails.")
        # Spoken before the Matrix post, which stays.
        self.hermes.wait_post(lambda route, body: body["text"] == "Unsubscribed from Bob's CI mails.")
        [event] = self.sideband.events
        self.assertEqual(event["type"], "session.commentary.append")
        self.assertIsNone(event["delegation_id"])
        self.assertEqual(
            event["content"], f'Background task "{title}" finished: Unsubscribed from Bob\'s CI mails.'
        )
        self.assertTrue(event["event_id"])

    def test_successful_list_step_is_silent_and_a_failed_one_spoken(self):
        self.start_list()
        self.start_call()
        self.hermes.decisions = {"Mark it read.": ("read", 0.9), "Keep it unread.": ("unread", 0.9)}
        self.assertEqual(Stream(self.url, self.call, "Mark it read.").answer(), MAILS[1]["text"])
        read = self.hermes.wait_runs(2)[1]
        self.hermes.finish(read, "Marked as read.")
        self.wait_state("t2", "done")
        self.assertEqual(Stream(self.url, self.call, "Keep it unread.").answer(), MAILS[2]["text"])
        unread = self.hermes.wait_runs(3)[2]
        self.hermes.fail(unread, "IMAP is down")
        self.hermes.wait_post(lambda route, body: "IMAP is down" in body["text"])
        [event] = self.sideband.events
        self.assertEqual(
            event["content"], f'Background task "unread: {MAILS[1]["text"]}" failed: IMAP is down'
        )

    def test_no_sideband_traffic_after_hang_up(self):
        self.start_list()
        self.start_call()
        run, _ = self.unsubscribe_in_the_background()
        self.post("/hangup", {"hermes_session": self.call, "lines": [], "call": []})
        self.sideband.wait(lambda: self.sideband.closes == 1)
        self.hermes.finish(run, "Unsubscribed.")
        self.hermes.wait_post(lambda route, body: body["text"] == "Unsubscribed.")
        self.assertEqual(self.sideband.events, [])
        self.assertEqual(len(self.sideband.attaches), 1, "reattached after the hang-up")

    def test_answer_to_a_background_question_reaches_the_next_task(self):
        self.start_list()
        self.start_call()
        run, title = self.unsubscribe_in_the_background()
        question = "Bob's mail has two unsubscribe links: only CI mails, or everything from Bob?"
        self.hermes.finish(run, question)
        self.sideband.wait(lambda: self.sideband.events)
        self.assertIn(question, self.sideband.events[0]["content"])
        # The answer is no list decision (the fake fails it): a task of its own.
        answer = Stream(self.url, self.call, "Only the CI mails.")
        answer.wait_items(1)
        task = self.hermes.runs[-1]
        self.assertIn("User: Only the CI mails.", task.input)
        self.assertIn("when the newest request answers a question in one of them", task.instructions)
        self.assertIn(f'- {run.session.rsplit("-", 1)[1]} "{title}": {question}', task.instructions)


MAILS = [
    {"id": "1", "text": 'Mail 1: from Ann, 9:12, subject "Lunch on Friday".'},
    {"id": "2", "text": 'Mail 2: from Bob, 10:40, subject "CI failed".'},
    {"id": 3, "text": 'Mail 3: from Carl, yesterday, subject "Invoice".'},
]
LIST = {
    "items": MAILS,
    "answers": {"read": "Run bulk read {id}", "unread": "Run bulk unread {id}"},
    "more": "Fetch more mails",
}


if __name__ == "__main__":
    unittest.main()
