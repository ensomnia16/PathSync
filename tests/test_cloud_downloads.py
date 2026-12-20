import contextlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import cloud_downloads as downloads
import pathsync_cli as cli


class DownloadQueueTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.local = self.root/'local'; self.local.mkdir()
        self.drive = self.root/'OneDrive'
        self.cloud = self.drive/'Documents/Research'; self.cloud.mkdir(parents=True)
        self.config = self.root/'config.json'
        self.rules = self.drive/'PathSync-Exclusions.json'
        self.queue = self.root/'queue'
        self.pair = str(uuid.uuid4())
        self.settings = {'oneDriveRoot': str(self.drive), 'pairs': [{'id':self.pair,'name':'Test',
            'enabled':True,'scheduledDirection':'merge','localPath':str(self.local),
            'cloudPath':str(self.cloud),'cloudOnlyPaths':[]}]}
        self.document = {'version':1,'excludeLatexIntermediates':False,'pairs':{'Documents/Research':{
            'excludeRules':'.venv/\n*.pyc','syncCodexFiles':True,'syncClaudeFiles':True,'syncTemporaryFiles':True}}}
        self.save()
        (self.cloud/'paper.txt').write_text('fixture')

    def save(self):
        self.config.write_text(json.dumps(self.settings));self.rules.write_text(json.dumps(self.document))

    def enqueue(self, name='paper.txt', **kwargs):
        return downloads.enqueue(self.config,self.pair,self.local,self.cloud,name,
                                 queue=self.queue,start=False,**kwargs)

    def job(self, identity):
        with contextlib.closing(downloads._connect(self.queue)) as db:
            return dict(db.execute('SELECT * FROM jobs WHERE id=?',(identity,)).fetchone())

    def test_duplicate_requests_preserve_one_active_job(self):
        first=self.enqueue();second=self.enqueue()
        self.assertEqual(first,second)
        with contextlib.closing(downloads._connect(self.queue)) as db, db:
            db.execute("UPDATE jobs SET state='downloading',attempts=2 WHERE id=?",(first,))
        self.enqueue()
        self.assertEqual(self.job(first)['attempts'],2)
        self.assertEqual(downloads.status(self.queue)['downloading'],1)

    def test_real_policy_changes_are_checked_again(self):
        identity=self.enqueue()
        self.assertEqual(downloads.validate(self.job(identity))[1],'paper.txt')
        for mutation in ('excluded','cloud_only','disabled','moved'):
            with self.subTest(mutation=mutation):
                old=json.dumps(self.settings);old_rules=json.dumps(self.document)
                if mutation=='excluded': self.document['pairs']['Documents/Research']['excludeRules']='paper.txt'
                if mutation=='cloud_only': self.settings['pairs'][0]['cloudOnlyPaths']=['paper.txt']
                if mutation=='disabled': self.settings['pairs'][0]['enabled']=False
                if mutation=='moved': self.settings['pairs'][0]['localPath']=str(self.root/'other')
                self.save()
                with self.assertRaises(ValueError):downloads.validate(self.job(identity))
                self.settings=json.loads(old);self.document=json.loads(old_rules);self.save()

    def test_links_and_traversal_are_rejected(self):
        for name in ('../outside','/absolute',''):
            with self.assertRaises(ValueError):self.enqueue(name)
        (self.cloud/'alias.txt').symlink_to(self.cloud/'paper.txt')
        with self.assertRaises(ValueError):downloads.validate(self.job(self.enqueue('alias.txt')))

    def test_unsupported_or_missing_root_rules_fail_closed(self):
        identity=self.enqueue();self.rules.unlink()
        with self.assertRaises(OSError):downloads.validate(self.job(identity))

    def test_cancel_is_scoped_before_new_requests(self):
        first=self.enqueue();self.assertEqual(downloads.cancel_all(self.queue),1)
        self.assertEqual(self.job(first)['state'],'cancelled')
        self.enqueue()
        with contextlib.closing(downloads._connect(self.queue)) as db:
            self.assertFalse(downloads._stopped(db,self.job(first)))
        self.assertEqual(downloads.status(self.queue)['queued'],1)

    def test_status_without_queue_does_not_create_files(self):
        self.assertEqual(downloads.status(self.queue)['queued'],0)
        self.assertFalse(self.queue.exists())

    def test_worker_process_drains_ready_files_without_touching_working_copy(self):
        identity=self.enqueue()
        self.assertTrue(downloads.ensure_worker(self.queue))
        self.assertFalse(downloads.ensure_worker(self.queue),'only one worker may own the queue')
        deadline=time.monotonic()+10
        while time.monotonic()<deadline and self.job(identity)['state']!='complete': time.sleep(.05)
        self.assertEqual(self.job(identity)['state'],'complete')
        self.assertFalse((self.local/'paper.txt').exists(),'background workers only prepare OneDrive cache')
        self.assertEqual((self.cloud/'paper.txt').read_text(),'fixture')
        # Wait for the worker's idle exit before cleaning up its private directory.
        while time.monotonic()<deadline:
            fd=downloads._lock(self.queue)
            if fd is not None:
                import os;os.close(fd);break
            time.sleep(.05)

    def test_reader_uses_validated_cloud_path(self):
        identity=self.enqueue()
        downloads._read_file(self.job(identity))
        self.assertFalse((self.local/'paper.txt').exists())

    def test_worker_rejects_newly_excluded_requests_without_starting_reader(self):
        identity=self.enqueue();self.document['pairs']['Documents/Research']['excludeRules']='paper.txt';self.save()
        with mock.patch.object(downloads.subprocess,'Popen',side_effect=AssertionError('reader started')):
            downloads.worker(self.queue)
        self.assertEqual(self.job(identity)['state'],'cancelled')

    def test_worker_bounds_readers_and_stop_cancels_owned_requests(self):
        for i in range(8):
            name=f'file-{i}.txt';(self.cloud/name).write_text('fixture');self.enqueue(name)
        processes=[]
        class Reader:
            returncode=None
            def __init__(inner,*args,**kwargs):
                processes.append(inner)
                if len(processes)==4:downloads.cancel_all(self.queue)
            def poll(inner):return inner.returncode
            def terminate(inner):inner.returncode=-15
            def communicate(inner):return None,b''
            def wait(inner,**kwargs):return inner.returncode
        with mock.patch.object(downloads,'is_placeholder',return_value=True), \
                mock.patch.object(downloads.subprocess,'Popen',side_effect=Reader):
            downloads.worker(self.queue)
        self.assertEqual(len(processes),4)
        self.assertEqual(downloads.status(self.queue)['queued'],0)
        self.assertEqual(downloads.status(self.queue)['downloading'],0)
        self.assertTrue(all(p.returncode==-15 for p in processes))

    def test_new_request_is_not_cancelled_by_an_older_run_stop_file(self):
        stop=self.root/'stop.json'
        identity=self.enqueue(run_id='old',stop_file=stop)
        stop.write_text(json.dumps({'runID':'old'}))
        self.enqueue(run_id='new',stop_file=stop)
        with contextlib.closing(downloads._connect(self.queue)) as db:
            self.assertFalse(downloads._stopped(db,self.job(identity)))

    def test_active_download_stops_when_policy_changes(self):
        identity=self.enqueue();processes=[]
        class Reader:
            returncode=None
            def __init__(inner,*args,**kwargs):
                processes.append(inner)
                self.settings['pairs'][0]['cloudOnlyPaths']=['paper.txt'];self.save()
            def poll(inner):return inner.returncode
            def terminate(inner):inner.returncode=-15
            def communicate(inner):return None,b''
            def wait(inner,**kwargs):return inner.returncode
        tick=[0]
        def clock():tick[0]+=3;return tick[0]
        with mock.patch.object(downloads,'is_placeholder',return_value=True), \
                mock.patch.object(downloads.subprocess,'Popen',side_effect=Reader), \
                mock.patch.object(downloads.time,'monotonic',side_effect=clock), \
                mock.patch.object(downloads.time,'sleep'):
            downloads.worker(self.queue)
        self.assertEqual(self.job(identity)['state'],'cancelled')
        self.assertEqual(processes[0].returncode,-15)

    def ready(self, name='paper.txt', direction='download'):
        identity = self.enqueue(name, direction=direction)
        with contextlib.closing(downloads._connect(self.queue)) as db, db:
            db.execute("UPDATE jobs SET state='complete' WHERE id=?", (identity,))
        return identity

    def test_resume_coalesces_files_preserves_direction_and_retries_busy_lock(self):
        first = self.ready()
        (self.cloud/'second.txt').write_text('fixture')
        second = self.ready('second.txt')
        process = mock.Mock(pid=12345)
        process.poll.return_value = 75
        with contextlib.closing(downloads._connect(self.queue)) as db, \
                mock.patch.object(cli, 'sync_running', return_value=True) as busy, \
                mock.patch.object(downloads.subprocess, 'Popen', return_value=process) as launch:
            self.assertIsNone(downloads._resume_tick(db, self.queue, None))
            launch.assert_not_called()
            busy.return_value = False
            running = downloads._resume_tick(db, self.queue, None)
            self.assertEqual(len(running[1]), 2)
            arguments = launch.call_args.args[0]
            self.assertEqual(arguments[1], '--pull')
            self.assertEqual(arguments[arguments.index('--pair')+1], self.pair.lower())
            self.assertEqual(arguments[arguments.index('--config')+1], str(self.config))
            self.assertTrue(running[2].is_file())
            self.assertEqual(downloads.status(self.queue)['resuming'], 2)
            self.assertIsNone(downloads._resume_tick(db, self.queue, running))
            self.assertEqual(self.job(first)['resume_state'], 'waiting')
            running = downloads._resume_tick(db, self.queue, None)
            process.poll.return_value = 0
            self.assertIsNone(downloads._resume_tick(db, self.queue, running))
            self.assertEqual(self.job(second)['resume_state'], 'done')
            self.assertIsNone(downloads._resume_tick(db, self.queue, None))
            self.assertEqual(launch.call_count, 2, 'completed continuations never loop')

    def test_ready_files_resume_while_other_downloads_are_still_pending(self):
        first = self.ready(direction='merge')
        (self.cloud/'second.txt').write_text('fixture'); second = self.enqueue('second.txt', direction='merge')
        with contextlib.closing(downloads._connect(self.queue)) as db, \
                mock.patch.object(cli, 'sync_running', return_value=False), \
                mock.patch.object(downloads.subprocess, 'Popen') as launch:
            running = downloads._resume_tick(db, self.queue, None)
            self.assertEqual([job['id'] for job in running[1]], [first])
            self.assertIn('--merge', launch.call_args.args[0])
            self.assertEqual(self.job(second)['state'], 'queued', 'a slow file cannot hold up ready files')
            launch.return_value.poll.return_value = 0
            downloads._resume_tick(db, self.queue, running)

    def test_stop_cancels_queued_continuation_and_cooperatively_stops_own_core(self):
        identity = self.ready()
        process = mock.Mock(pid=12345); process.poll.return_value = None
        with contextlib.closing(downloads._connect(self.queue)) as db, \
                mock.patch.object(cli, 'SUPPORT', self.root), \
                mock.patch.object(cli, 'sync_running', return_value=False), \
                mock.patch.object(downloads.subprocess, 'Popen', return_value=process):
            running = downloads._resume_tick(db, self.queue, None)
            active = {'pid': process.pid, 'runID': str(uuid.uuid4())}
            (self.root/'active-sync.json').write_text(json.dumps(active))
            self.assertEqual(downloads.cancel_all(self.queue), 1)
            self.assertFalse(running[2].exists(), 'cancel removes the start token')
            downloads._resume_tick(db, self.queue, running)
            self.assertEqual(json.loads((self.root/'stop-sync.json').read_text()), active)
            process.terminate.assert_not_called()
            process.poll.return_value = 130
            downloads._resume_tick(db, self.queue, running)
            self.assertEqual(self.job(identity)['resume_state'], 'cancelled')
            self.assertIsNone(downloads._resume_tick(db, self.queue, None))

    def test_changed_policy_cancels_completed_cache_before_resume(self):
        identity = self.ready()
        self.settings['pairs'][0]['cloudOnlyPaths']=['paper.txt']; self.save()
        with contextlib.closing(downloads._connect(self.queue)) as db, \
                mock.patch.object(cli, 'sync_running', return_value=False), \
                mock.patch.object(downloads.subprocess, 'Popen') as launch:
            self.assertIsNone(downloads._resume_tick(db, self.queue, None))
            launch.assert_not_called()
        self.assertEqual(self.job(identity)['resume_state'], 'cancelled')

    def test_new_explicit_direction_supersedes_unstarted_old_direction(self):
        first = self.ready(direction='merge')
        (self.cloud/'second.txt').write_text('fixture')
        second = self.enqueue('second.txt', direction='download')
        self.assertEqual(self.job(first)['resume_state'], 'cancelled')
        self.assertEqual(self.job(second)['direction'], 'download')
