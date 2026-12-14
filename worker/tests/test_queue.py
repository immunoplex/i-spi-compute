"""Tests of the two-queue routing and the automatic patterns job, on a real Redis.

    TEST_REDIS_PORT=6391 python -m unittest worker/tests/test_queue.py -v      (from the repository root)

Skipped when TEST_REDIS_PORT is not set. Use a THROWAWAY Redis (for example `docker run --rm -p
127.0.0.1:6391:6379 redis:7`): the tests flush database 15. Needs the packages of api/requirements.txt
and worker/requirements.txt (fastapi, pydantic, redis).
"""
import json
import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path

PORT = os.getenv("TEST_REDIS_PORT")
ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(PORT, "set TEST_REDIS_PORT to a throwaway Redis")
class QueueTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        os.environ.update(REDIS_HOST="127.0.0.1", REDIS_PORT=PORT, REDIS_DB="15", API_KEY="test-key")
        sys.path.insert(0, str(ROOT / "worker"))
        sys.path.insert(0, str(ROOT / "api"))
        import supervisor, app  # noqa: E401
        cls.sup, cls.api = supervisor, app
        supervisor.PROGRESS_POLL_INTERVAL = 0.05

    def setUp(self):
        import redis
        self.r = redis.Redis(host="127.0.0.1", port=int(PORT), db=15, decode_responses=True)
        self.r.flushdb()
        self.sup.AUTO_PATTERNS_AFTER_FIT = False

    def tearDown(self):
        self.r.flushdb()

    # ── the two keys ──────────────────────────────────────────────────────────
    def test_keys_are_distinct_and_shared_by_api_and_worker(self):
        self.assertNotEqual(self.sup.QUEUE_KEY, self.sup.LOW_QUEUE_KEY)
        self.assertEqual(self.sup.QUEUE_KEY, self.api.QUEUE_KEY)
        self.assertEqual(self.sup.LOW_QUEUE_KEY, self.api.LOW_QUEUE_KEY)
        self.assertEqual(self.sup.JOB_INDEX_KEY, self.api.JOB_INDEX_KEY)

    def test_pop_takes_fit_before_low_whatever_the_push_order(self):
        for first in ("low", "fit"):
            self.r.flushdb()
            pushes = [(self.sup.LOW_QUEUE_KEY, "L1"), (self.sup.QUEUE_KEY, "F1")]
            if first == "fit":
                pushes.reverse()
            for k, v in pushes:
                self.r.rpush(k, v)
            got = [self.sup.pop_job(self.r, 1)[1] for _ in range(2)]
            self.assertEqual(got, ["F1", "L1"], first)

    def test_pop_is_fifo_within_a_key_and_drains_fits_first(self):
        for i in range(4):
            self.r.rpush(self.sup.LOW_QUEUE_KEY, f"L{i}")
        for i in range(4):
            self.r.rpush(self.sup.QUEUE_KEY, f"F{i}")
        got = [self.sup.pop_job(self.r, 1)[1] for _ in range(8)]
        self.assertEqual(got, ["F0", "F1", "F2", "F3", "L0", "L1", "L2", "L3"])

    def test_pop_takes_a_lone_low_job_and_times_out_when_empty(self):
        self.r.rpush(self.sup.LOW_QUEUE_KEY, "L1")
        self.assertEqual(self.sup.pop_job(self.r, 1), (self.sup.LOW_QUEUE_KEY, "L1"))
        self.assertIsNone(self.sup.pop_job(self.r, 1))

    def test_two_consumers_never_take_low_while_a_fit_waits(self):
        # server-side order of pops, from list events (E = keyevent channel, l = list events)
        self.r.config_set("notify-keyspace-events", "El")
        try:
            for _ in range(10):
                self.r.flushdb()
                ps = self.r.pubsub()
                ps.psubscribe("__keyevent@15__:lpop")
                ps.get_message(timeout=1)
                for i in range(3):
                    self.r.rpush(self.sup.LOW_QUEUE_KEY, f"L{i}")
                for i in range(3):
                    self.r.rpush(self.sup.QUEUE_KEY, f"F{i}")
                barrier = threading.Barrier(2)

                def consumer():
                    import redis
                    c = redis.Redis(host="127.0.0.1", port=int(PORT), db=15, decode_responses=True)
                    barrier.wait()
                    while self.sup.pop_job(c, 1) is not None:
                        pass

                ts = [threading.Thread(target=consumer) for _ in range(2)]
                [t.start() for t in ts]
                [t.join() for t in ts]
                keys = []
                while (m := ps.get_message(timeout=0.3)) is not None:
                    if m["type"] == "pmessage":
                        keys.append(m["data"])
                ps.close()
                self.assertEqual(keys, [self.sup.QUEUE_KEY] * 3 + [self.sup.LOW_QUEUE_KEY] * 3)
        finally:
            self.r.config_set("notify-keyspace-events", "")

    # ── the API routes by script_type ─────────────────────────────────────────
    def submit(self, script_type, **kw):
        sub = self.api.JobSubmission(curve_ids=[1, 2, 3], script_type=script_type, **kw)
        return self.api.submit_job(sub, _key="test-key")

    def test_queue_for(self):
        self.assertEqual(self.api.queue_for("patterns"), (self.api.LOW_QUEUE_KEY, "low"))
        for st in ("bayesian", "frequentist", "weights_bayesian", "weights_frequentist"):
            self.assertEqual(self.api.queue_for(st), (self.api.QUEUE_KEY, "fit"), st)

    def test_submit_puts_patterns_on_the_low_key_and_fits_on_the_fit_key(self):
        p = self.submit("patterns", params={"trigger": "manual"})
        f = self.submit("frequentist")
        self.assertEqual(self.r.lrange(self.api.LOW_QUEUE_KEY, 0, -1), [p.job_id])
        self.assertEqual(self.r.lrange(self.api.QUEUE_KEY, 0, -1), [f.job_id])
        self.assertEqual((p.queue, f.queue), ("low", "fit"))
        self.assertEqual(self.r.hget(f"{self.api.JOB_PREFIX}{p.job_id}", "queue"), "low")

    def test_list_and_cancel_work_on_both_keys(self):
        p = self.submit("patterns")
        f = self.submit("bayesian")
        listed = self.api.list_jobs(status="queued", script_type=None, limit=50, offset=0, _key="test-key")
        self.assertEqual({j.job_id: j.queue for j in listed.jobs}, {p.job_id: "low", f.job_id: "fit"})
        only = self.api.list_jobs(status=None, script_type="patterns", limit=50, offset=0, _key="test-key")
        self.assertEqual([j.job_id for j in only.jobs], [p.job_id])
        out = self.api.cancel_job(p.job_id, _key="test-key")
        self.assertEqual((out["status"], out["previous_status"]), ("cancelled", "queued"))
        # the worker pops the id and sees "cancelled" in the hash, as for a fit job
        _, jid = self.sup.pop_job(self.r, 1)       # the fit job first
        self.assertEqual(jid, f.job_id)
        _, jid = self.sup.pop_job(self.r, 1)
        self.assertEqual(jid, p.job_id)
        self.assertEqual(self.r.hget(f"{self.api.JOB_PREFIX}{jid}", "status"), "cancelled")

    def test_a_job_without_a_queue_field_reads_as_fit(self):
        self.r.hset(f"{self.api.JOB_PREFIX}old", mapping={"job_id": "old", "status": "queued", "created_at": "x"})
        self.assertEqual(self.api.get_job("old", _key="test-key").queue, "fit")

    # ── the automatic patterns job ────────────────────────────────────────────
    def test_off_by_default_nothing_is_queued(self):
        self.assertFalse(self.sup.AUTO_PATTERNS_AFTER_FIT)
        self.assertIsNone(self.sup.enqueue_patterns_after_fit(self.r, "fit1", "frequentist", [1, 2]))
        self.assertEqual(self.r.dbsize(), 0)

    def test_on_queues_one_patterns_job_with_the_same_curves(self):
        self.sup.AUTO_PATTERNS_AFTER_FIT = True
        jid = self.sup.enqueue_patterns_after_fit(self.r, "fit1", "bayesian", [5, 6, 7])
        self.assertIsNotNone(jid)
        h = self.r.hgetall(f"{self.sup.JOB_PREFIX}{jid}")
        self.assertEqual((h["status"], h["script_type"], h["queue"]), ("queued", "patterns", "low"))
        self.assertEqual(json.loads(h["curve_ids"]), [5, 6, 7])
        self.assertEqual(json.loads(h["params"]), {"trigger": "after_fit", "source_job_id": "fit1"})
        self.assertEqual(self.r.lrange(self.sup.LOW_QUEUE_KEY, 0, -1), [jid])
        self.assertEqual(self.r.llen(self.sup.QUEUE_KEY), 0)
        self.assertIsNotNone(self.r.zscore(self.sup.JOB_INDEX_KEY, jid))
        # and the API reads it like any other job, and accepts its params
        st = self.api.get_job(jid, _key="test-key")
        self.assertEqual((st.script_type, st.queue, st.n_curves), ("patterns", "low", 3))
        self.api.JobSubmission(curve_ids=[5], script_type="patterns", params=json.loads(h["params"]))

    def test_only_fits_queue_one_and_never_for_nothing(self):
        self.sup.AUTO_PATTERNS_AFTER_FIT = True
        for st in ("weights_bayesian", "weights_frequentist", "patterns", "unknown"):
            self.assertIsNone(self.sup.enqueue_patterns_after_fit(self.r, "j", st, [1]), st)
        self.assertIsNone(self.sup.enqueue_patterns_after_fit(self.r, "j", "frequentist", []))
        self.assertEqual(self.r.dbsize(), 0)

    def test_a_redis_failure_never_raises(self):
        self.sup.AUTO_PATTERNS_AFTER_FIT = True

        class Broken:
            def pipeline(self):
                raise RuntimeError("boom")

        self.assertIsNone(self.sup.enqueue_patterns_after_fit(Broken(), "j", "frequentist", [1]))

    # ── run_job end to end with a stub worker process ────────────────────────
    def run_stub(self, exit_code, auto, status_after=None):
        self.sup.AUTO_PATTERNS_AFTER_FIT = auto
        d = Path(tempfile.mkdtemp())
        stub = d / "stub.py"
        stub.write_text("import sys; sys.exit(%d)\n" % exit_code)
        old = dict(self.sup.SCRIPT_REGISTRY), self.sup.PROGRESS_DIR
        self.sup.SCRIPT_REGISTRY["frequentist"] = (sys.executable, stub, None)
        self.sup.PROGRESS_DIR = d
        try:
            f = self.submit("frequentist")
            _, jid = self.sup.pop_job(self.r, 1)
            if status_after:
                self.r.hset(f"{self.sup.JOB_PREFIX}{jid}", "status", status_after)
            self.sup.run_job(self.r, jid, self.r.hgetall(f"{self.sup.JOB_PREFIX}{jid}"))
            return f.job_id
        finally:
            self.sup.SCRIPT_REGISTRY.clear(); self.sup.SCRIPT_REGISTRY.update(old[0]); self.sup.PROGRESS_DIR = old[1]

    def test_run_job_success_queues_a_patterns_job_when_on(self):
        fid = self.run_stub(0, True)
        self.assertEqual(self.r.hget(f"{self.sup.JOB_PREFIX}{fid}", "status"), "completed")
        ids = self.r.lrange(self.sup.LOW_QUEUE_KEY, 0, -1)
        self.assertEqual(len(ids), 1)
        h = self.r.hgetall(f"{self.sup.JOB_PREFIX}{ids[0]}")
        self.assertEqual(json.loads(h["params"])["source_job_id"], fid)
        self.assertEqual(json.loads(h["curve_ids"]), [1, 2, 3])

    def test_run_job_success_queues_nothing_when_off(self):
        fid = self.run_stub(0, False)
        self.assertEqual(self.r.hget(f"{self.sup.JOB_PREFIX}{fid}", "status"), "completed")
        self.assertEqual(self.r.llen(self.sup.LOW_QUEUE_KEY), 0)

    def test_run_job_failure_queues_nothing(self):
        fid = self.run_stub(1, True)
        self.assertEqual(self.r.hget(f"{self.sup.JOB_PREFIX}{fid}", "status"), "failed")
        self.assertEqual(self.r.llen(self.sup.LOW_QUEUE_KEY), 0)

    def test_run_job_cancelled_queues_nothing(self):
        # the cancel flag is set before the stub is polled, as DELETE /jobs/{id} does
        self.sup.AUTO_PATTERNS_AFTER_FIT = True
        d = Path(tempfile.mkdtemp())
        stub = d / "stub.py"
        stub.write_text("import time; time.sleep(5)\n")
        old = dict(self.sup.SCRIPT_REGISTRY), self.sup.PROGRESS_DIR
        self.sup.SCRIPT_REGISTRY["frequentist"] = (sys.executable, stub, None)
        self.sup.PROGRESS_DIR = d
        try:
            f = self.submit("frequentist")
            _, jid = self.sup.pop_job(self.r, 1)
            t = threading.Timer(0.5, lambda: self.api.cancel_job(jid, _key="test-key"))
            t.start()
            self.sup.run_job(self.r, jid, self.r.hgetall(f"{self.sup.JOB_PREFIX}{jid}"))
            t.join()
        finally:
            self.sup.SCRIPT_REGISTRY.clear(); self.sup.SCRIPT_REGISTRY.update(old[0]); self.sup.PROGRESS_DIR = old[1]
        self.assertEqual(self.r.hget(f"{self.sup.JOB_PREFIX}{jid}", "status"), "cancelled")
        self.assertEqual(self.r.llen(self.sup.LOW_QUEUE_KEY), 0)


if __name__ == "__main__":
    unittest.main()
