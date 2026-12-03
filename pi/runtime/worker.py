import ctypes
import multiprocessing as mp
import os
import queue
import threading
import time

PAYLOAD_BYTES = 614400


FIELDS = 13


def _process(config, payload, slot, taken, lock, ready, finishing, results):
    try:
        os.environ['OMP_NUM_THREADS'] = str(config['threads'])
        from detector import Detector
        import image
        detector = Detector(config['manifest'], config['threads'], config['precision'], config['manifest_sha256'])
        results.put(('ready', detector.runtime), timeout=5)
        rotation, preview = config['rotation'], config.get('preview_path')
        previews = preview_errors = 0
        preview_at = -1e9
        while True:
            ready.wait(.25)
            with lock:
                d = slot[:]
                if d[0] <= taken.value:
                    ready.clear()
                    if finishing.is_set():
                        break
                    continue
                taken.value = d[0]
                raw = ctypes.string_at(ctypes.addressof(payload), int(d[1]))
                ready.clear()
            started = time.monotonic()
            width, height, size, host_crop = int(d[2]), int(d[3]), int(d[8]), bool(d[9])
            box = [int(v) for v in d[4:8]]
            picture = image.rgb(raw, width, height)
            if host_crop:
                picture = picture[box[1]:box[3]+1, box[0]:box[2]+1]
            picture = image.rotate(picture, rotation)
            converted = time.monotonic()
            boxes, speed = detector.infer(picture, size)
            predicted = time.monotonic()
            h, w = picture.shape[:2]
            detections = []
            for x1, y1, x2, y2, confidence in boxes:
                if not 0 <= x1 <= x2 <= w or not 0 <= y1 <= y2 <= h:
                    raise ValueError('Detection outside the image given to YOLO')
                detections.append(dict(class_id=0, confidence=confidence,
                                       **image.detection_spaces([x1, y1, x2, y2], box, rotation)))
            result = dict(event='inference', received_index=int(d[10]), frame_id=int(d[11]), skipped=False,
                          box=box, imgsz_used=size, host_crop_performed=host_crop, model_raster_shape=[h, w, 3],
                          conversion_seconds=converted-started, yolo_seconds=predicted-converted, speed_ms=speed,
                          detections=detections, queue_age_seconds=started-d[12],
                          completed_at_monotonic=predicted, validation_to_result_seconds=predicted-d[12])
            if preview and any(x['confidence'] >= .5 for x in detections) and predicted-preview_at >= 1/config['preview_hz']:
                preview_at = predicted
                try:
                    kind = 'FULL' if (width, height) == (640, 480) else 'CROP'
                    image.replace_png(preview, raw, dict(frame_id=result['frame_id'], kind=kind, width=width,
                                                         height=height, box=box, raw_crc32=None), rotation)
                    previews += 1
                except Exception:
                    preview_errors += 1
            results.put(('result', result), timeout=5)
        results.put(('done', dict(live_preview_writes=previews, live_preview_errors=preview_errors)), timeout=5)
    except Exception as exc:
        try:
            results.put(('error', f'{type(exc).__name__}: {exc}'), timeout=2)
        except queue.Full:
            pass


class Worker:
    def __init__(self, config, on_result):
        ctx = mp.get_context('spawn')
        self.lock, self.ready, self.finishing = ctx.Lock(), ctx.Event(), ctx.Event()
        self.payload = ctx.RawArray('B', PAYLOAD_BYTES)
        self.slot = ctx.RawArray('d', FIELDS)
        self.taken = ctx.RawValue('d', 0)
        self.results = ctx.Queue(maxsize=4)
        self.on_result, self.runtime, self.error, self.done = on_result, None, None, None
        self.sequence = self.replaced = self.lock_drops = 0
        self.started = threading.Event()
        self.process = ctx.Process(target=_process, name='mantis-yolo', daemon=True,
                                   args=(config, self.payload, self.slot, self.taken, self.lock, self.ready,
                                         self.finishing, self.results))
        self.process.start()
        self.collector = threading.Thread(target=self._collect, daemon=True)
        self.collector.start()
        if not self.started.wait(120) or self.error or self.runtime is None:
            self.finish(3)
            raise ValueError(self.error or 'YOLO warm-up deadline')

    def _collect(self):
        while True:
            try:
                kind, value = self.results.get(timeout=.25)
            except queue.Empty:
                if not self.process.is_alive():
                    self.error = self.error or 'YOLO process exited'
                    self.started.set()
                    return
                continue
            if kind == 'ready':
                self.runtime = value
                self.started.set()
            elif kind == 'result':
                try:
                    self.on_result(value)
                except Exception as exc:
                    self.error = f'Result handler: {type(exc).__name__}: {exc}'
                    return
            elif kind == 'error':
                self.error = value
                self.started.set()
                return
            else:
                self.done = value
                return

    def offer(self, raw, record):

        if self.error or not self.process.is_alive():
            raise ValueError(self.error or 'YOLO process unavailable')
        if not self.lock.acquire(False):
            self.lock_drops += 1
            return False
        try:
            self.replaced += self.slot[0] > self.taken.value
            self.sequence += 1
            ctypes.memmove(ctypes.addressof(self.payload), raw, len(raw))
            self.slot[:] = (self.sequence, len(raw), record['width'], record['height'], *record['box'],
                            record['imgsz_used'], record['host_crop'], record['received_index'],
                            record['frame_id'], record['receive_timestamp_monotonic'])
        finally:
            self.lock.release()
        self.ready.set()
        return True

    def clear(self):

        if self.lock.acquire(False):
            try:
                if self.slot[0] > self.taken.value:
                    self.replaced += 1
                    self.slot[0] = self.taken.value
            finally:
                self.lock.release()

    def finish(self, timeout=45):
        self.finishing.set()
        self.ready.set()
        self.process.join(timeout)
        if self.process.is_alive():
            self.process.terminate()
            self.process.join(3)
            self.error = self.error or 'YOLO drain deadline'
        self.collector.join(3)
        if self.done is None:
            self.error = self.error or 'YOLO completion missing'
        return dict(runtime=self.runtime, error=self.error, completion=self.done, exitcode=self.process.exitcode,
                    replaced_pending_frames=self.replaced, mailbox_lock_drops=self.lock_drops)
