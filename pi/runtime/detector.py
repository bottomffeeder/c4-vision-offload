import hashlib
import json
from pathlib import Path
import time

import cv2
import ncnn
import numpy as np

SIZES = tuple(range(320, 641, 32))
FULL_SHAPES = ((640, 480), (480, 640))
CONFIDENCE, IOU, MAX_DET = 0.25, 0.7, 100
MANIFEST_REVISION = 'yolo008-ncnn-fp32-v1'
MODEL_SHA256 = '9b09cc8bf347f0fc8a5f7657480587f25db09b34bf33b0652110fb03a8ad4fef'


def input_size(box, full):

    if full:
        return 640
    longest = max(box[2]-box[0]+1, box[3]-box[1]+1)
    return next(size for size in SIZES if longest <= size)


def letterbox(image, size):

    W, H = size if isinstance(size, tuple) else (size, size)
    h, w = image.shape[:2]
    r = min(H/h, W/w)
    new_w, new_h = round(w*r), round(h*r)
    if (w, h) != (new_w, new_h):
        image = cv2.resize(image, (new_w, new_h), interpolation=cv2.INTER_LINEAR)
    dw, dh = (W-new_w)/2, (H-new_h)/2
    top, bottom, left, right = round(dh-0.1), round(dh+0.1), round(dw-0.1), round(dw+0.1)
    return cv2.copyMakeBorder(image, top, bottom, left, right, cv2.BORDER_CONSTANT, value=(114, 114, 114))


def nms(boxes, scores):

    order = np.argsort(-scores, kind='stable')
    x1, y1, x2, y2 = boxes.T
    areas = (x2-x1)*(y2-y1)
    keep = []
    while order.size:
        i = order[0]
        keep.append(i)
        rest = order[1:]
        w = np.maximum(np.float32(0), np.minimum(x2[i], x2[rest])-np.maximum(x1[i], x1[rest]))
        h = np.maximum(np.float32(0), np.minimum(y2[i], y2[rest])-np.maximum(y1[i], y1[rest]))
        inter = w*h
        order = rest[inter/(areas[i]+areas[rest]-inter) <= IOU]
    return np.array(keep, dtype=np.int64)


def postprocess(output, size, height, width):

    W, H = size if isinstance(size, tuple) else (size, size)
    scores = output[4:].max(0)
    x = output[:, scores > CONFIDENCE].T
    if not len(x):
        return []
    cls = x[:, 4:].argmax(1)
    conf = x[np.arange(len(x)), 4+cls]
    x, conf = x[cls == 0], conf[cls == 0]
    if not len(x):
        return []
    half = x[:, 2:4]/2
    boxes = np.concatenate([x[:, :2]-half, x[:, :2]+half], axis=1)
    keep = nms(boxes, conf)[:MAX_DET]
    boxes, conf = boxes[keep], conf[keep]
    gain = min(H/height, W/width)
    new_h, new_w = round(height*gain), round(width*gain)
    gain_x, gain_y = new_w/width, new_h/height
    pad_x, pad_y = round((W-new_w)/2-0.1), round((H-new_h)/2-0.1)
    boxes[:, [0, 2]] = ((boxes[:, [0, 2]]-pad_x)/gain_x).clip(0, width)
    boxes[:, [1, 3]] = ((boxes[:, [1, 3]]-pad_y)/gain_y).clip(0, height)
    return [(*map(float, b), float(c)) for b, c in zip(boxes, conf)]


def file_sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class Detector:
    def __init__(self, manifest, threads, precision, expected_manifest_sha256):
        manifest = Path(manifest).expanduser().resolve()
        if file_sha(manifest) != expected_manifest_sha256:
            raise ValueError('NCNN manifest differs from the one pinned in the runtime identity')
        record = json.loads(manifest.read_text())
        if record['revision'] != MANIFEST_REVISION or record['source_model_sha256'] != MODEL_SHA256:
            raise ValueError('NCNN manifest is not bound to the pinned YOLO26n weights')
        if precision not in ('fp32', 'fp16') or threads not in (1, 2, 3, 4):
            raise ValueError('Precision fp32/fp16 and 1..4 threads')
        cv2.setNumThreads(threads)
        self.threads, self.precision, self.nets = threads, precision, {}


        self.pools = (ncnn.UnlockedPoolAllocator(), ncnn.PoolAllocator())
        started = time.monotonic()
        for size in SIZES+FULL_SHAPES:
            entry = record['models'][str(size) if size in SIZES else '%dx%d' % size]
            folder = manifest.parent/entry['directory']
            for name in ('model.ncnn.param', 'model.ncnn.bin'):
                if file_sha(folder/name) != entry['files_sha256'][name]:
                    raise ValueError(f'NCNN file hash differs: {size}/{name}')
            net = ncnn.Net()

            o = net.opt
            o.num_threads, o.use_vulkan_compute, o.use_int8_inference = threads, False, False
            o.blob_allocator, o.workspace_allocator = self.pools
            o.use_fp16_packed = o.use_fp16_storage = o.use_fp16_arithmetic = precision == 'fp16'
            if hasattr(o, 'use_bf16_storage'):
                o.use_bf16_storage = False
            if net.load_param(str(folder/'model.ncnn.param')) or net.load_model(str(folder/'model.ncnn.bin')):
                raise ValueError(f'NCNN load failed for size {size}')
            self.nets[size] = net
            w, h = (size, size) if size in SIZES else size
            self.infer(np.zeros((h, w, 3), np.uint8), 640 if size in FULL_SHAPES else size)
        self.runtime = dict(backend='ncnn-direct', ncnn_version=ncnn.__version__, numpy_version=np.__version__,
                            opencv_version=cv2.__version__, threads=threads, precision=precision,
                            sizes=list(SIZES), full_shapes=[list(s) for s in FULL_SHAPES], manifest=str(manifest), manifest_sha256=expected_manifest_sha256,
                            warmup_seconds=time.monotonic()-started,
                            arguments=dict(conf=CONFIDENCE, iou=IOU, classes=[0], max_det=MAX_DET, rect=False))

    def __del__(self):
        self.__dict__.get('nets', {}).clear()

    def infer(self, image, size):

        shape = image.shape[1::-1]
        if size == 640 and shape in FULL_SHAPES:
            size = shape
        t0 = time.monotonic()
        blob = np.ascontiguousarray(letterbox(image, size).transpose(2, 0, 1), dtype=np.float32)/np.float32(255)
        t1 = time.monotonic()
        with self.nets[size].create_extractor() as ex:
            ex.input('in0', ncnn.Mat(blob))
            output = np.array(ex.extract('out0')[1])
        t2 = time.monotonic()
        boxes = postprocess(output, size, *image.shape[:2])
        t3 = time.monotonic()
        return boxes, dict(preprocess=1e3*(t1-t0), inference=1e3*(t2-t1), postprocess=1e3*(t3-t2),
                           input_wh=list(size) if isinstance(size, tuple) else [size, size])
